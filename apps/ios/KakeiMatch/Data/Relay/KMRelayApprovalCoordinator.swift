import Foundation
import Observation

/// リレー経由の承認キュー・自動適用・Face ID バッチ承認・キルスイッチ・同意撤回を統括するコーディネーター
@MainActor
@Observable
final class KMRelayApprovalCoordinator {
    static let shared = KMRelayApprovalCoordinator()
    static let pendingTTLSeconds: TimeInterval = 7 * 24 * 60 * 60

    private(set) var pendingItems: [KMRelayPendingItem] = []
    private(set) var isLoading = false
    private(set) var lastErrorMessage: String?
    private(set) var activeCommandId: String?
    var isApprovalSheetPresented = false
    var pendingPairDeepLink: (relayURL: URL, token: String, tokenId: String?)?
    var isSetupWizardPresented = false

    /// 書き込み適用後に AppShell へ再描画を通知するフック
    @ObservationIgnored var onDataApplied: (@MainActor () -> Void)?

    @ObservationIgnored private let apiClient: any KMRelayAPIClientProtocol
    @ObservationIgnored private let permissionStore: KMRelayPermissionStore
    @ObservationIgnored private let configStore: KMRelayConfigurationStore
    @ObservationIgnored private let snapshotPusher: KMRelaySnapshotPusher
    @ObservationIgnored private let idempotencyStore: KMRelayIdempotencyStore
    @ObservationIgnored private let trashService: KMRelayTrashRetentionService
    @ObservationIgnored private let auditLog: KMRelayAuditLogStore
    @ObservationIgnored private let biometricAuth: any KMRelayBiometricAuthenticating

    init(
        apiClient: any KMRelayAPIClientProtocol = KMRelayAPIClient.shared,
        permissionStore: KMRelayPermissionStore = .shared,
        configStore: KMRelayConfigurationStore = .shared,
        snapshotPusher: KMRelaySnapshotPusher = .shared,
        idempotencyStore: KMRelayIdempotencyStore = .shared,
        trashService: KMRelayTrashRetentionService = .shared,
        auditLog: KMRelayAuditLogStore = .shared,
        biometricAuth: any KMRelayBiometricAuthenticating = KMRelayBiometricAuthenticator()
    ) {
        self.apiClient = apiClient
        self.permissionStore = permissionStore
        self.configStore = configStore
        self.snapshotPusher = snapshotPusher
        self.idempotencyStore = idempotencyStore
        self.trashService = trashService
        self.auditLog = auditLog
        self.biometricAuth = biometricAuth
    }

    // MARK: - Deep Link Routing

    func handleDeepLink(_ url: URL, repositories: KMRepositories?) async {
        guard let deepLink = KMRelayDeepLink.parse(url) else { return }
        switch deepLink {
        case .pair(let relayURL, let token, let tokenId):
            pendingPairDeepLink = (relayURL: relayURL, token: token, tokenId: tokenId)
            isSetupWizardPresented = true
        case .approve(let commandId):
            activeCommandId = commandId
            if let repositories {
                await refreshPendingCommands(repositories: repositories)
            }
            if !pendingItems.isEmpty {
                isApprovalSheetPresented = true
            }
        }
    }

    // MARK: - Refresh Pending Commands

    func refreshPendingCommands(
        repositories: KMRepositories,
        now: Date = Date()
    ) async {
        guard permissionStore.consentEnabled,
              configStore.isPaired,
              let baseURL = configStore.validatedRelayBaseURL
        else {
            pendingItems = []
            activeCommandId = nil
            lastErrorMessage = nil
            return
        }

        if permissionStore.killSwitchEnabled {
            await denyAllPendingForKillSwitch(baseURL: baseURL, now: now)
            return
        }

        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        let authToken = configStore.readAuthToken()
        let fetched: [KMRelayPendingItem]
        do {
            fetched = try await apiClient.fetchPendingCommands(baseURL: baseURL, authToken: authToken)
        } catch {
            lastErrorMessage = error.localizedDescription
            return
        }

        let applier = KMRelayCommandApplier(
            repositories: repositories,
            idempotencyStore: idempotencyStore,
            trashService: trashService,
            pendingEnvelopes: fetched.map(\.envelope)
        )

        var nextPending: [KMRelayPendingItem] = []
        var resultsToSubmit: [KMRelayCommandResult] = []
        var seenEntityKeys: Set<String> = []
        var didAutoApply = false
        let processedAt = KMRelayCommandApplier.formatISO8601(now)

        for pending in fetched {
            let envelope = pending.envelope

            // 1. 7日 TTL 超過チェック
            if Self.isExpired(pending, now: now) {
                resultsToSubmit.append(KMRelayCommandResult(
                    commandId: envelope.commandId,
                    idempotencyKey: envelope.idempotencyKey,
                    type: envelope.type,
                    status: .expired,
                    processedAt: processedAt,
                    error: KMRelayErrorObject(
                        code: .EXPIRED,
                        message: "承認有効期限（7日）を超過したため失効しました。"
                    )
                ))
                auditLog.record(
                    action: "command.expired",
                    commandId: envelope.commandId,
                    commandType: envelope.type,
                    status: KMRelayCommandStatus.expired.rawValue,
                    summary: "有効期限超過によりコマンドを失効処理しました（\(envelope.type)）",
                    at: now
                )
                continue
            }

            // 2. 能力解決・権限チェック
            guard let capability = envelope.capability else {
                resultsToSubmit.append(KMRelayCommandResult(
                    commandId: envelope.commandId,
                    idempotencyKey: envelope.idempotencyKey,
                    type: envelope.type,
                    status: .error,
                    processedAt: processedAt,
                    error: KMRelayErrorObject(
                        code: .UNSUPPORTED_COMMAND,
                        message: "未対応のコマンド種別です（\(envelope.type)）。"
                    )
                ))
                continue
            }

            switch permissionStore.effectiveLevel(for: capability) {
            case .denied:
                resultsToSubmit.append(KMRelayCommandResult(
                    commandId: envelope.commandId,
                    idempotencyKey: envelope.idempotencyKey,
                    type: envelope.type,
                    status: .denied,
                    processedAt: processedAt,
                    error: KMRelayErrorObject(
                        code: .PERMISSION_DENIED,
                        message: "\(capability.displayName) は権限設定で「不可」になっています。"
                    )
                ))
                auditLog.record(
                    action: "command.denied",
                    commandId: envelope.commandId,
                    commandType: envelope.type,
                    status: KMRelayCommandStatus.denied.rawValue,
                    summary: "権限「不可」のため自動拒否しました（\(capability.displayName)）",
                    at: now
                )

            case .allowed:
                let appliedResult = await applier.apply(envelope, now: now)
                resultsToSubmit.append(appliedResult)
                if appliedResult.status == .applied {
                    didAutoApply = true
                }
                auditLog.record(
                    action: "command.auto_applied",
                    commandId: envelope.commandId,
                    commandType: envelope.type,
                    status: appliedResult.status.rawValue,
                    summary: "権限「許可」により自動適用しました（\(capability.displayName): \(appliedResult.status.rawValue)）",
                    at: now
                )

            case .approvalRequired:
                if let entityKey = Self.targetEntityKey(for: envelope) {
                    if seenEntityKeys.contains(entityKey) {
                        resultsToSubmit.append(KMRelayCommandResult(
                            commandId: envelope.commandId,
                            idempotencyKey: envelope.idempotencyKey,
                            type: envelope.type,
                            status: .conflict,
                            processedAt: processedAt,
                            error: KMRelayErrorObject(
                                code: .CONFLICT,
                                message: "同一対象に対する承認待ちコマンドが既に存在するため競合しました。"
                            )
                        ))
                        continue
                    }
                    seenEntityKeys.insert(entityKey)
                }
                nextPending.append(pending)
            }
        }

        pendingItems = nextPending
        if let activeCommandId, !nextPending.contains(where: { $0.id == activeCommandId }) {
            self.activeCommandId = nil
        }

        if !resultsToSubmit.isEmpty {
            do {
                try await submitResults(resultsToSubmit, baseURL: baseURL, authToken: authToken)
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }

        if didAutoApply {
            onDataApplied?()
            _ = await snapshotPusher.pushIfNeeded(repositories: repositories, force: true, now: now)
        }
    }

    // MARK: - Single / Batch Approve (with Face ID)

    @discardableResult
    func approve(
        commandIds: [String],
        repositories: KMRepositories,
        now: Date = Date()
    ) async -> [KMRelayCommandResult] {
        let targetIdSet = Set(commandIds)
        let targets = pendingItems.filter { targetIdSet.contains($0.id) }
        guard !targets.isEmpty else { return [] }

        guard permissionStore.consentEnabled, !permissionStore.killSwitchEnabled else {
            lastErrorMessage = "外部連携が無効またはキルスイッチがオンのため承認できません。"
            return []
        }

        let reason: String
        if targets.count == 1, let only = targets.first {
            let label = only.envelope.capability?.displayName ?? only.envelope.type
            reason = "AI からの操作「\(label)」を承認するために認証してください。"
        } else {
            reason = "AI からの \(targets.count) 件の操作を一括承認するために認証してください。"
        }

        let authenticated = await biometricAuth.authenticate(reason: reason)
        guard authenticated else {
            lastErrorMessage = "生体認証がキャンセルまたは失敗したため、操作は適用されませんでした。"
            auditLog.record(
                action: "command.auth_failed",
                commandId: targets.count == 1 ? targets.first?.id : nil,
                commandType: targets.count == 1 ? targets.first?.envelope.type : "batch",
                status: "cancelled",
                summary: "生体認証に失敗したため \(targets.count) 件の承認を中止しました",
                at: now
            )
            return []
        }

        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        let applier = KMRelayCommandApplier(
            repositories: repositories,
            idempotencyStore: idempotencyStore,
            trashService: trashService,
            pendingEnvelopes: pendingItems.map(\.envelope)
        )
        let processedAt = KMRelayCommandApplier.formatISO8601(now)
        var results: [KMRelayCommandResult] = []
        var didApplyAny = false

        for pending in targets {
            let envelope = pending.envelope
            let result: KMRelayCommandResult
            if let capability = envelope.capability,
               permissionStore.effectiveLevel(for: capability) == .denied {
                result = KMRelayCommandResult(
                    commandId: envelope.commandId,
                    idempotencyKey: envelope.idempotencyKey,
                    type: envelope.type,
                    status: .denied,
                    processedAt: processedAt,
                    error: KMRelayErrorObject(
                        code: .PERMISSION_DENIED,
                        message: "\(capability.displayName) の権限が「不可」に変更されたため拒否されました。"
                    )
                )
            } else {
                result = await applier.apply(envelope, now: now)
            }
            if result.status == .applied {
                didApplyAny = true
            }
            results.append(result)
            auditLog.record(
                action: "command.approved",
                commandId: envelope.commandId,
                commandType: envelope.type,
                status: result.status.rawValue,
                summary: "承認シートで適用しました（\(envelope.capability?.displayName ?? envelope.type): \(result.status.rawValue)）",
                at: now
            )
        }

        pendingItems.removeAll { targetIdSet.contains($0.id) }
        if pendingItems.isEmpty {
            isApprovalSheetPresented = false
        }

        if let baseURL = configStore.validatedRelayBaseURL {
            do {
                try await submitResults(results, baseURL: baseURL, authToken: configStore.readAuthToken())
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }

        if didApplyAny {
            onDataApplied?()
            _ = await snapshotPusher.pushIfNeeded(repositories: repositories, force: true, now: now)
        }

        return results
    }

    // MARK: - Reject

    @discardableResult
    func reject(commandIds: [String], now: Date = Date()) async -> [KMRelayCommandResult] {
        let targetIdSet = Set(commandIds)
        let targets = pendingItems.filter { targetIdSet.contains($0.id) }
        guard !targets.isEmpty else { return [] }

        let processedAt = KMRelayCommandApplier.formatISO8601(now)
        let results = targets.map { pending -> KMRelayCommandResult in
            auditLog.record(
                action: "command.rejected",
                commandId: pending.envelope.commandId,
                commandType: pending.envelope.type,
                status: KMRelayCommandStatus.rejected.rawValue,
                summary: "ユーザーが承認シートで却下しました（\(pending.envelope.capability?.displayName ?? pending.envelope.type)）",
                at: now
            )
            return KMRelayCommandResult(
                commandId: pending.envelope.commandId,
                idempotencyKey: pending.envelope.idempotencyKey,
                type: pending.envelope.type,
                status: .rejected,
                processedAt: processedAt,
                error: KMRelayErrorObject(
                    code: .PERMISSION_DENIED,
                    message: "ユーザーが承認シートで操作を却下しました。"
                )
            )
        }

        pendingItems.removeAll { targetIdSet.contains($0.id) }
        if pendingItems.isEmpty {
            isApprovalSheetPresented = false
        }

        if let baseURL = configStore.validatedRelayBaseURL {
            do {
                try await submitResults(results, baseURL: baseURL, authToken: configStore.readAuthToken())
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }

        return results
    }

    // MARK: - Kill Switch & Consent Revocation

    /// キルスイッチ発動時：ローカル設定 ON ＋ 滞留中コマンドを一括 denied 確定 ＋ リレーへ同期
    func activateKillSwitch(now: Date = Date()) async {
        permissionStore.setKillSwitch(true)
        isApprovalSheetPresented = false

        guard let baseURL = configStore.validatedRelayBaseURL else {
            pendingItems = []
            return
        }
        let authToken = configStore.readAuthToken()

        await denyAllPendingForKillSwitch(baseURL: baseURL, now: now)
        do {
            try await apiClient.setKillSwitch(baseURL: baseURL, authToken: authToken, enabled: true)
            try await apiClient.syncPermissions(
                baseURL: baseURL,
                authToken: authToken,
                consentEnabled: permissionStore.consentEnabled,
                killSwitch: true,
                permissions: permissionStore.permissionsPayloadForRelay()
            )
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// 同意撤回時：即時停止 ＋ 滞留中を一括 denied ＋ DELETE relay-data ＋ 全能力 denied リセット ＋ ペアリング情報消去
    func revokeConsentAndDeleteRelayData(now: Date = Date()) async {
        let baseURL = configStore.validatedRelayBaseURL
        let authToken = configStore.readAuthToken()

        // まずローカルを即時停止・全能力 denied リセット
        permissionStore.revokeConsent()
        isApprovalSheetPresented = false

        if let baseURL {
            await denyAllPendingForKillSwitch(baseURL: baseURL, now: now)
            do {
                try await apiClient.deleteRelayData(baseURL: baseURL, authToken: authToken)
                auditLog.record(
                    action: "relay_data.deleted",
                    status: "deleted",
                    summary: "同意撤回に伴いリレー上のキャッシュ・コマンド・結果データを削除しました",
                    at: now
                )
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }

        pendingItems = []
        activeCommandId = nil
        configStore.clearPairingAndSecrets()
    }

    // MARK: - Private Helpers

    private func denyAllPendingForKillSwitch(baseURL: URL, now: Date) async {
        let authToken = configStore.readAuthToken()
        var targets = pendingItems
        if targets.isEmpty, let fetched = try? await apiClient.fetchPendingCommands(baseURL: baseURL, authToken: authToken) {
            targets = fetched
        }
        guard !targets.isEmpty else { return }

        let processedAt = KMRelayCommandApplier.formatISO8601(now)
        let deniedResults = targets.map { pending in
            KMRelayCommandResult(
                commandId: pending.envelope.commandId,
                idempotencyKey: pending.envelope.idempotencyKey,
                type: pending.envelope.type,
                status: .denied,
                processedAt: processedAt,
                error: KMRelayErrorObject(
                    code: .PERMISSION_DENIED,
                    message: "キルスイッチ発動または同意撤回により承認待ちコマンドを一括拒否しました。"
                )
            )
        }
        pendingItems = []
        do {
            try await submitResults(deniedResults, baseURL: baseURL, authToken: authToken)
            auditLog.record(
                action: "command.batch_denied",
                status: KMRelayCommandStatus.denied.rawValue,
                summary: "滞留中の \(deniedResults.count) 件のコマンドを一括拒否（denied）しました",
                at: now
            )
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func submitResults(
        _ results: [KMRelayCommandResult],
        baseURL: URL,
        authToken: String?
    ) async throws {
        if results.count == 1, let only = results.first {
            try await apiClient.submitCommandResult(baseURL: baseURL, authToken: authToken, result: only)
        } else if results.count > 1 {
            try await apiClient.submitBatchResults(baseURL: baseURL, authToken: authToken, results: results)
        }
    }

    static func isExpired(_ pending: KMRelayPendingItem, now: Date) -> Bool {
        if !pending.expiresAt.isEmpty,
           let expiresDate = KMRelayCommandApplier.parseISO8601(pending.expiresAt) {
            return now > expiresDate
        }
        if let issuedDate = KMRelayCommandApplier.parseISO8601(pending.envelope.issuedAt) {
            return now.timeIntervalSince(issuedDate) > pendingTTLSeconds
        }
        return false
    }

    static func targetEntityKey(for envelope: KMRelayCommandEnvelope) -> String? {
        switch envelope.capability {
        case .transactionUpdate, .transactionDelete:
            return envelope.payload["id"]?.stringValue.map { "tx:\($0)" }
        case .categoryRename:
            return envelope.payload["categoryId"]?.stringValue.map { "cat:\($0)" }
        case .budgetSet:
            if let month = envelope.payload["month"]?.stringValue,
               let catId = envelope.payload["categoryId"]?.stringValue {
                return "budget:\(month):\(catId)"
            }
            return nil
        default:
            return nil
        }
    }
}
