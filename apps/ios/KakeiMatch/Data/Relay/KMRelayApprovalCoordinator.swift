import Foundation
import Observation

/// 同意撤回・リレーデータ削除の実行結果
enum KMRelayRevocationOutcome: Equatable, Sendable {
    case completed
    case remoteDeletionPending(reason: String, isUnauthorized: Bool)
}

/// リレー経由の承認キュー・自動適用・Face ID バッチ承認・キルスイッチ・同意撤回を統括するコーディネーター
@MainActor
@Observable
final class KMRelayApprovalCoordinator {
    static let shared = KMRelayApprovalCoordinator()
    static let pendingTTLSeconds: TimeInterval = 7 * 24 * 60 * 60

    private(set) var pendingItems: [KMRelayPendingItem] = []
    private(set) var activeApprovalSession: KMRelayApprovalSession?
    private(set) var isLoading = false
    private(set) var isAuthenticating = false
    private(set) var lastErrorMessage: String?
    private(set) var activeCommandId: String?
    var isApprovalSheetPresented = false
    var pendingPairDeepLink: KMRelayPairRequest?
    var isSetupWizardPresented = false

    /// 承認シート表示中にバックグラウンドで新着したコマンド件数（自動選択はしない）
    var newlyArrivedCountDuringSession: Int {
        guard let session = activeApprovalSession else { return 0 }
        let pinnedIds = Set(session.items.map(\.id))
        return pendingItems.filter { !pinnedIds.contains($0.id) }.count
    }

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

    // MARK: - Approval Session Lifecycle

    func openApprovalSheet(highlightCommandId: String? = nil) {
        guard !configStore.pendingRemoteDeletion,
              permissionStore.consentEnabled,
              !permissionStore.killSwitchEnabled,
              !pendingItems.isEmpty
        else {
            return
        }
        if let highlightCommandId {
            activeCommandId = highlightCommandId
        }
        activeApprovalSession = KMRelayApprovalSession(items: pendingItems)
        isApprovalSheetPresented = true
    }

    func reloadApprovalSession() {
        if pendingItems.isEmpty {
            closeApprovalSheet()
        } else {
            activeApprovalSession = KMRelayApprovalSession(items: pendingItems)
        }
    }

    func closeApprovalSheet() {
        isApprovalSheetPresented = false
        activeApprovalSession = nil
    }

    // MARK: - Deep Link Routing

    func handleDeepLink(_ url: URL, repositories: KMRepositories?) async {
        guard let deepLink = KMRelayDeepLink.parse(url) else { return }
        if configStore.pendingRemoteDeletion {
            lastErrorMessage = "前回のリレー側データ削除が完了していません。削除を再試行してください。"
            return
        }
        switch deepLink {
        case .pair(let relayURL, let token, let tokenId):
            pendingPairDeepLink = KMRelayPairRequest(
                relayURL: relayURL,
                token: token,
                tokenId: tokenId
            )
            isSetupWizardPresented = true
        case .approve(let commandId):
            activeCommandId = commandId
            if let repositories {
                await refreshPendingCommands(repositories: repositories)
            }
            if !pendingItems.isEmpty {
                openApprovalSheet(highlightCommandId: commandId)
            }
        }
    }

    // MARK: - Refresh Pending Commands

    func refreshPendingCommands(
        repositories: KMRepositories,
        now: Date = Date()
    ) async {
        // 生体認証中は pendingItems を書き換えず TOCTOU を防ぐ
        guard !isAuthenticating else { return }

        guard !configStore.pendingRemoteDeletion,
              permissionStore.consentEnabled,
              configStore.isPaired,
              let baseURL = configStore.validatedRelayBaseURL
        else {
            pendingItems = []
            activeCommandId = nil
            closeApprovalSheet()
            if !configStore.pendingRemoteDeletion {
                lastErrorMessage = nil
            }
            return
        }

        if permissionStore.killSwitchEnabled {
            await denyAllPendingForKillSwitch(baseURL: baseURL, now: now)
            return
        }

        if let securityError = configStore.securityReadinessError() {
            pendingItems = []
            activeCommandId = nil
            closeApprovalSheet()
            lastErrorMessage = securityError
            return
        }

        guard let hmacSecret = configStore.readHMACSecret() else {
            pendingItems = []
            activeCommandId = nil
            closeApprovalSheet()
            lastErrorMessage = "HMAC署名シークレットが未設定のためコマンドを取得できません。"
            return
        }

        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        let authToken = configStore.readAuthToken()
        let fetched: [KMRelayPendingItem]
        do {
            fetched = try await apiClient.fetchPendingCommands(
                baseURL: baseURL,
                authToken: authToken,
                hmacSecret: hmacSecret
            )
        } catch {
            lastErrorMessage = error.localizedDescription
            return
        }

        let processedAt = KMRelayCommandApplier.formatISO8601(now)
        var verifiedItems: [KMRelayPendingItem] = []
        var resultsToSubmit: [KMRelayCommandResult] = []

        // 0. HMAC 署名検証 ＋ E2EE 復号（fail-closed: 未検証・復号不能コマンドは一切キューに入れない）
        for rawPending in fetched {
            switch verifyAndUnwrap(rawPending, hmacSecret: hmacSecret, now: now, processedAt: processedAt) {
            case .verified(let verified):
                verifiedItems.append(verified)
            case .rejected(let rejectionResult):
                resultsToSubmit.append(rejectionResult)
            }
        }

        let applier = KMRelayCommandApplier(
            repositories: repositories,
            idempotencyStore: idempotencyStore,
            trashService: trashService,
            pendingEnvelopes: verifiedItems.map(\.envelope)
        )

        var nextPending: [KMRelayPendingItem] = []
        var seenEntityKeys: Set<String> = []
        var didAutoApply = false

        for pending in verifiedItems {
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

    // MARK: - Single / Batch Approve (with Face ID & TOCTOU Protection)

    @discardableResult
    func approve(
        sessionId: UUID,
        selectedDigests: [String: String],
        repositories: KMRepositories,
        now: Date = Date()
    ) async -> [KMRelayCommandResult] {
        guard !selectedDigests.isEmpty else {
            lastErrorMessage = "承認する項目を1件以上選択してください。"
            return []
        }
        guard !isAuthenticating, !isLoading else {
            return []
        }
        guard let session = activeApprovalSession, session.id == sessionId else {
            lastErrorMessage = "承認画面の表示セッションが古くなっています。一覧を更新してから再度お試しください。"
            return []
        }

        // セッションに固定されたアイテムのみを選択対象とし、ダイジェスト完全一致を検証する
        var pinnedTargets: [KMRelayPendingItem] = []
        for item in session.items where selectedDigests[item.id] != nil {
            guard let expectedDigest = selectedDigests[item.id],
                  session.digestsByCommandId[item.id] == expectedDigest
            else {
                lastErrorMessage = "承認対象の内容が変更されています。一覧を確認してから再度承認してください。"
                return []
            }
            pinnedTargets.append(item)
        }
        guard pinnedTargets.count == selectedDigests.count else {
            lastErrorMessage = "選択された項目の一部が表示セッションに存在しません。"
            return []
        }

        return await executeVerifiedApproval(
            targets: pinnedTargets,
            expectedDigests: selectedDigests,
            requiredSessionId: sessionId,
            repositories: repositories,
            now: now
        )
    }

    @discardableResult
    func approve(
        commandIds: [String],
        repositories: KMRepositories,
        now: Date = Date()
    ) async -> [KMRelayCommandResult] {
        let uniqueIds = Set(commandIds)
        guard !uniqueIds.isEmpty else {
            lastErrorMessage = "承認する項目を1件以上選択してください。"
            return []
        }
        guard !isAuthenticating, !isLoading else {
            return []
        }

        let targets = pendingItems.filter { uniqueIds.contains($0.id) }
        guard !targets.isEmpty else { return [] }

        let digests = Dictionary(
            uniqueKeysWithValues: targets.map { ($0.id, KMRelayApprovalDigest.digest(for: $0)) }
        )
        return await executeVerifiedApproval(
            targets: targets,
            expectedDigests: digests,
            requiredSessionId: nil,
            repositories: repositories,
            now: now
        )
    }

    private func executeVerifiedApproval(
        targets: [KMRelayPendingItem],
        expectedDigests: [String: String],
        requiredSessionId: UUID?,
        repositories: KMRepositories,
        now: Date
    ) async -> [KMRelayCommandResult] {
        guard !configStore.pendingRemoteDeletion,
              permissionStore.consentEnabled,
              !permissionStore.killSwitchEnabled
        else {
            lastErrorMessage = "外部連携が無効またはキルスイッチがオンのため承認できません。"
            return []
        }

        if let securityError = configStore.securityReadinessError() {
            lastErrorMessage = securityError
            return []
        }

        // 生体認証前の最新キュー一致・TTL 検証
        guard verifyLiveQueueMatches(expectedDigests: expectedDigests, now: now) else {
            lastErrorMessage = "承認対象の内容が変更または失効しています。一覧を更新してから再度承認してください。"
            return []
        }

        let reason: String
        if targets.count == 1, let only = targets.first {
            let label = only.envelope.capability?.displayName ?? only.envelope.type
            reason = "AI からの操作「\(label)」を承認するために認証してください。"
        } else {
            reason = "AI からの \(targets.count) 件の操作を一括承認するために認証してください。"
        }

        isAuthenticating = true
        let authenticated = await biometricAuth.authenticate(reason: reason)
        isAuthenticating = false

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

        // 生体認証後の TOCTOU 再検証（認証待機中のキルスイッチ・同意撤回・セッション変更・ペイロード改変・失効を遮断）
        guard !configStore.pendingRemoteDeletion,
              permissionStore.consentEnabled,
              !permissionStore.killSwitchEnabled,
              configStore.securityReadinessError() == nil,
              (requiredSessionId == nil || activeApprovalSession?.id == requiredSessionId),
              verifyLiveQueueMatches(expectedDigests: expectedDigests, now: now)
        else {
            lastErrorMessage = "認証中に承認対象または連携状態が変更されたため、適用を中止しました。"
            auditLog.record(
                action: "command.toctou_rejected",
                commandId: targets.count == 1 ? targets.first?.id : nil,
                commandType: targets.count == 1 ? targets.first?.envelope.type : "batch",
                status: "rejected",
                summary: "認証中の状態変化または改変を検知し \(targets.count) 件の適用を中止しました",
                at: now
            )
            return []
        }

        let targetIdSet = Set(targets.map(\.id))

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
        if let session = activeApprovalSession {
            let remaining = session.items.filter { !targetIdSet.contains($0.id) }
            if remaining.isEmpty {
                closeApprovalSheet()
            } else {
                activeApprovalSession = KMRelayApprovalSession(
                    id: session.id,
                    createdAt: session.createdAt,
                    items: remaining
                )
            }
        } else if pendingItems.isEmpty {
            closeApprovalSheet()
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

    private func verifyLiveQueueMatches(
        expectedDigests: [String: String],
        now: Date
    ) -> Bool {
        let liveById = Dictionary(uniqueKeysWithValues: pendingItems.map { ($0.id, $0) })
        for (commandId, expectedDigest) in expectedDigests {
            guard let liveItem = liveById[commandId],
                  !Self.isExpired(liveItem, now: now),
                  KMRelayApprovalDigest.digest(for: liveItem) == expectedDigest
            else {
                return false
            }
        }
        return true
    }

    // MARK: - Reject

    @discardableResult
    func reject(
        sessionId: UUID,
        selectedDigests: [String: String],
        now: Date = Date()
    ) async -> [KMRelayCommandResult] {
        guard !selectedDigests.isEmpty else {
            lastErrorMessage = "却下する項目を1件以上選択してください。"
            return []
        }
        guard let session = activeApprovalSession, session.id == sessionId else {
            lastErrorMessage = "承認画面の表示セッションが古くなっています。一覧を更新してから再度お試しください。"
            return []
        }
        let targets = session.items.filter { item in
            guard let expected = selectedDigests[item.id] else { return false }
            return session.digestsByCommandId[item.id] == expected
        }
        guard targets.count == selectedDigests.count else {
            lastErrorMessage = "却下対象の内容が変更されています。一覧を更新してから再度お試しください。"
            return []
        }
        return await executeReject(targets: targets, now: now)
    }

    @discardableResult
    func reject(commandIds: [String], now: Date = Date()) async -> [KMRelayCommandResult] {
        let targetIdSet = Set(commandIds)
        guard !targetIdSet.isEmpty else {
            lastErrorMessage = "却下する項目を1件以上選択してください。"
            return []
        }
        let targets = pendingItems.filter { targetIdSet.contains($0.id) }
        guard !targets.isEmpty else { return [] }
        return await executeReject(targets: targets, now: now)
    }

    private func executeReject(targets: [KMRelayPendingItem], now: Date) async -> [KMRelayCommandResult] {
        let targetIdSet = Set(targets.map(\.id))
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
        if let session = activeApprovalSession {
            let remaining = session.items.filter { !targetIdSet.contains($0.id) }
            if remaining.isEmpty {
                closeApprovalSheet()
            } else {
                activeApprovalSession = KMRelayApprovalSession(
                    id: session.id,
                    createdAt: session.createdAt,
                    items: remaining
                )
            }
        } else if pendingItems.isEmpty {
            closeApprovalSheet()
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
        closeApprovalSheet()

        guard let baseURL = configStore.validatedRelayBaseURL else {
            pendingItems = []
            return
        }
        let authToken = configStore.readAuthToken()
        let hmacSecret = configStore.readHMACSecret()

        await denyAllPendingForKillSwitch(baseURL: baseURL, now: now)
        do {
            try await apiClient.setKillSwitch(
                baseURL: baseURL,
                authToken: authToken,
                enabled: true,
                hmacSecret: hmacSecret
            )
            try await apiClient.syncPermissions(
                baseURL: baseURL,
                authToken: authToken,
                consentEnabled: permissionStore.consentEnabled,
                killSwitch: true,
                permissions: permissionStore.permissionsPayloadForRelay(),
                hmacSecret: hmacSecret
            )
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// 同意撤回時：即時停止 ＋ 滞留中を一括 denied ＋ DELETE relay-data。
    /// 削除失敗時は認証情報を保持したまま pendingRemoteDeletion に移行し、完了扱いにはしない。
    @discardableResult
    func revokeConsentAndDeleteRelayData(now: Date = Date()) async -> KMRelayRevocationOutcome {
        let baseURL = configStore.validatedPendingRemoteDeletionURL ?? configStore.validatedRelayBaseURL
        let authToken = configStore.readAuthToken()
        let hmacSecret = configStore.readHMACSecret()

        // まずローカルを即時停止・全能力 denied リセット
        permissionStore.revokeConsent()
        closeApprovalSheet()
        pendingItems = []
        activeCommandId = nil
        lastErrorMessage = nil

        guard let baseURL else {
            configStore.completePendingRemoteDeletion()
            return .completed
        }

        await denyAllPendingForKillSwitch(baseURL: baseURL, now: now)
        do {
            try await apiClient.deleteRelayData(
                baseURL: baseURL,
                authToken: authToken,
                hmacSecret: hmacSecret
            )
            auditLog.record(
                action: "relay_data.deleted",
                status: "deleted",
                summary: "同意撤回に伴いリレー上のキャッシュ・コマンド・結果データを削除しました",
                at: now
            )
            configStore.completePendingRemoteDeletion()
            return .completed
        } catch {
            let isUnauthorized: Bool
            if case KMRelayAPIError.unauthorized = error {
                isUnauthorized = true
            } else {
                isUnauthorized = false
            }
            let message = error.localizedDescription
            lastErrorMessage = message
            configStore.markPendingRemoteDeletion(relayURL: baseURL, errorMessage: message, at: now)
            auditLog.record(
                action: "relay_data.delete_failed",
                status: "failed",
                summary: "リレー側データ削除に失敗しました（再試行待ち）: \(message)",
                at: now
            )
            return .remoteDeletionPending(reason: message, isUnauthorized: isUnauthorized)
        }
    }

    /// 未完了のリレー側データ削除を再試行する
    @discardableResult
    func retryPendingRemoteDeletion(now: Date = Date()) async -> KMRelayRevocationOutcome {
        guard configStore.pendingRemoteDeletion else {
            return .completed
        }
        guard let baseURL = configStore.validatedPendingRemoteDeletionURL else {
            configStore.completePendingRemoteDeletion()
            return .completed
        }

        let authToken = configStore.readAuthToken()
        let hmacSecret = configStore.readHMACSecret()

        do {
            try await apiClient.deleteRelayData(
                baseURL: baseURL,
                authToken: authToken,
                hmacSecret: hmacSecret
            )
            lastErrorMessage = nil
            auditLog.record(
                action: "relay_data.deleted",
                status: "deleted",
                summary: "再試行によりリレー上のキャッシュ・コマンド・結果データを削除しました",
                at: now
            )
            configStore.completePendingRemoteDeletion()
            return .completed
        } catch {
            let isUnauthorized: Bool
            if case KMRelayAPIError.unauthorized = error {
                isUnauthorized = true
            } else {
                isUnauthorized = false
            }
            let message = error.localizedDescription
            lastErrorMessage = message
            configStore.markPendingRemoteDeletion(relayURL: baseURL, errorMessage: message, at: now)
            auditLog.record(
                action: "relay_data.delete_failed",
                status: "failed",
                summary: "リレー側データ削除の再試行に失敗しました: \(message)",
                at: now
            )
            return .remoteDeletionPending(reason: message, isUnauthorized: isUnauthorized)
        }
    }

    /// サーバー廃止やトークン失効（401）などでリモート削除が不可能な場合にローカル資格情報を確定破棄する
    func abandonPendingRemoteDeletionLocally(now: Date = Date()) {
        auditLog.record(
            action: "relay_data.delete_abandoned",
            status: "abandoned",
            summary: "リレー側削除を再試行不可と判断し、ローカルの資格情報と削除待ち状態を破棄しました",
            at: now
        )
        configStore.completePendingRemoteDeletion()
        lastErrorMessage = nil
    }

    // MARK: - Private Helpers (Verification, Crypto, Submission)

    private enum VerifyUnwrapOutcome {
        case verified(KMRelayPendingItem)
        case rejected(KMRelayCommandResult)
    }

    private func verifyAndUnwrap(
        _ rawPending: KMRelayPendingItem,
        hmacSecret: String,
        now: Date,
        processedAt: String
    ) -> VerifyUnwrapOutcome {
        let outerId = rawPending.outerCommandId ?? rawPending.envelope.commandId

        // 1. HMAC-SHA256 署名検証（必須・fail-closed）
        let canonicalSignedBody: Data
        if let signedBody = rawPending.signedBodyData {
            canonicalSignedBody = signedBody
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let encrypted = rawPending.encryptedEnvelope,
               let data = try? encoder.encode(encrypted) {
                canonicalSignedBody = data
            } else if let data = try? encoder.encode(rawPending.envelope) {
                canonicalSignedBody = data
            } else {
                canonicalSignedBody = Data()
            }
        }

        guard let signature = rawPending.signature,
              !signature.isEmpty,
              let signatureTimestamp = rawPending.signatureTimestamp,
              !signatureTimestamp.isEmpty,
              KMRelayCrypto.verifyHMACSHA256(
                timestamp: signatureTimestamp,
                body: canonicalSignedBody,
                signatureHex: signature,
                secret: hmacSecret,
                now: now
              )
        else {
            auditLog.record(
                action: "command.signature_rejected",
                commandId: outerId,
                commandType: rawPending.envelope.type,
                status: KMRelayCommandStatus.denied.rawValue,
                summary: "HMAC署名検証に失敗したためコマンドを拒否しました（\(outerId)）",
                at: now
            )
            return .rejected(KMRelayCommandResult(
                commandId: outerId,
                idempotencyKey: rawPending.envelope.idempotencyKey,
                type: rawPending.envelope.type,
                status: .denied,
                processedAt: processedAt,
                error: KMRelayErrorObject(
                    code: .UNAUTHORIZED,
                    message: "コマンドのHMAC署名検証に失敗しました。"
                )
            ))
        }

        // 2. E2EE 復号（Cloudflare Workers モードでは暗号化必須・平文ダウングレード拒否）
        if let encrypted = rawPending.encryptedEnvelope {
            guard let e2eeKey = configStore.readE2EEKey() else {
                auditLog.record(
                    action: "command.decrypt_rejected",
                    commandId: outerId,
                    commandType: rawPending.envelope.type,
                    status: KMRelayCommandStatus.denied.rawValue,
                    summary: "E2EE鍵が未設定のため暗号化コマンドを拒否しました（\(outerId)）",
                    at: now
                )
                return .rejected(KMRelayCommandResult(
                    commandId: outerId,
                    idempotencyKey: nil,
                    type: rawPending.envelope.type,
                    status: .denied,
                    processedAt: processedAt,
                    error: KMRelayErrorObject(
                        code: .UNAUTHORIZED,
                        message: "E2EE鍵が未設定のためコマンドを復号できません。"
                    )
                ))
            }

            do {
                let plaintext = try KMRelayCrypto.decrypt(
                    payload: encrypted,
                    keyBase64: e2eeKey,
                    aad: "kakeimatch:command:v1:\(outerId)"
                )
                let decryptedEnvelope = try JSONDecoder().decode(KMRelayCommandEnvelope.self, from: plaintext)
                guard decryptedEnvelope.commandId == outerId else {
                    throw KMRelayCryptoError.decryptionFailed
                }
                let unwrapped = KMRelayPendingItem(
                    envelope: decryptedEnvelope,
                    expiresAt: rawPending.expiresAt,
                    state: rawPending.state,
                    signature: rawPending.signature,
                    signatureTimestamp: rawPending.signatureTimestamp,
                    encryptedEnvelope: rawPending.encryptedEnvelope,
                    outerCommandId: outerId,
                    signedBodyData: canonicalSignedBody
                )
                return .verified(unwrapped)
            } catch {
                auditLog.record(
                    action: "command.decrypt_rejected",
                    commandId: outerId,
                    commandType: rawPending.envelope.type,
                    status: KMRelayCommandStatus.denied.rawValue,
                    summary: "E2EE復号またはcommandId照合に失敗したためコマンドを拒否しました（\(outerId)）",
                    at: now
                )
                return .rejected(KMRelayCommandResult(
                    commandId: outerId,
                    idempotencyKey: nil,
                    type: rawPending.envelope.type,
                    status: .denied,
                    processedAt: processedAt,
                    error: KMRelayErrorObject(
                        code: .UNAUTHORIZED,
                        message: "暗号化コマンドの復号または検証に失敗しました。"
                    )
                ))
            }
        }

        if configStore.deploymentMode.requiresE2EE {
            auditLog.record(
                action: "command.plaintext_rejected",
                commandId: outerId,
                commandType: rawPending.envelope.type,
                status: KMRelayCommandStatus.denied.rawValue,
                summary: "Cloudflare Workers モードで未暗号化コマンドを受信したため拒否しました（\(outerId)）",
                at: now
            )
            return .rejected(KMRelayCommandResult(
                commandId: outerId,
                idempotencyKey: rawPending.envelope.idempotencyKey,
                type: rawPending.envelope.type,
                status: .denied,
                processedAt: processedAt,
                error: KMRelayErrorObject(
                    code: .UNAUTHORIZED,
                    message: "Cloudflare Workers + D1 モードでは暗号化されていないコマンドを拒否します。"
                )
            ))
        }

        return .verified(rawPending)
    }

    private func denyAllPendingForKillSwitch(baseURL: URL, now: Date) async {
        let authToken = configStore.readAuthToken()
        let hmacSecret = configStore.readHMACSecret()
        var targets = pendingItems
        if targets.isEmpty,
           let fetched = try? await apiClient.fetchPendingCommands(
               baseURL: baseURL,
               authToken: authToken,
               hmacSecret: hmacSecret
           ) {
            targets = fetched
        }
        guard !targets.isEmpty else { return }

        let processedAt = KMRelayCommandApplier.formatISO8601(now)
        let deniedResults = targets.map { pending in
            KMRelayCommandResult(
                commandId: pending.outerCommandId ?? pending.envelope.commandId,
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
        closeApprovalSheet()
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
        guard !results.isEmpty else { return }
        let hmacSecret = configStore.readHMACSecret()

        if configStore.deploymentMode.requiresE2EE {
            guard let keyBase64 = configStore.readE2EEKey() else {
                throw KMRelayCryptoError.e2eeKeyRequired
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let encryptedResults = try results.map { result -> KMRelayEncryptedCommandResultWire in
                let plain = try encoder.encode(result)
                let encrypted = try KMRelayCrypto.encrypt(
                    plaintext: plain,
                    keyBase64: keyBase64,
                    aad: "kakeimatch:result:v1:\(result.commandId)"
                )
                return KMRelayEncryptedCommandResultWire(
                    commandId: result.commandId,
                    status: result.status,
                    encryptedResult: encrypted
                )
            }
            if encryptedResults.count == 1, let only = encryptedResults.first {
                try await apiClient.submitEncryptedCommandResult(
                    baseURL: baseURL,
                    authToken: authToken,
                    encryptedResult: only,
                    hmacSecret: hmacSecret
                )
            } else {
                try await apiClient.submitEncryptedBatchResults(
                    baseURL: baseURL,
                    authToken: authToken,
                    results: encryptedResults,
                    hmacSecret: hmacSecret
                )
            }
            return
        }

        if results.count == 1, let only = results.first {
            try await apiClient.submitCommandResult(
                baseURL: baseURL,
                authToken: authToken,
                result: only,
                hmacSecret: hmacSecret
            )
        } else if results.count > 1 {
            try await apiClient.submitBatchResults(
                baseURL: baseURL,
                authToken: authToken,
                results: results,
                hmacSecret: hmacSecret
            )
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
