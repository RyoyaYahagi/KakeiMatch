import Foundation

enum KMRelaySnapshotPushResult: Equatable, Sendable {
    case pushed(transactionCount: Int, revision: String)
    case skipped
    case failed(String)
}

/// 最小化スナップショット v1 をデータ更新時に自動プッシュするサービス（fingerprint 変更時のみ送信＋fail-closed）
@MainActor
final class KMRelaySnapshotPusher {
    static let shared = KMRelaySnapshotPusher()

    private let apiClient: any KMRelayAPIClientProtocol
    private let permissionStore: KMRelayPermissionStore
    private let configStore: KMRelayConfigurationStore

    init(
        apiClient: any KMRelayAPIClientProtocol = KMRelayAPIClient.shared,
        permissionStore: KMRelayPermissionStore = .shared,
        configStore: KMRelayConfigurationStore = .shared
    ) {
        self.apiClient = apiClient
        self.permissionStore = permissionStore
        self.configStore = configStore
    }

    @discardableResult
    func pushIfNeeded(
        repositories: KMRepositories,
        force: Bool = false,
        now: Date = Date()
    ) async -> KMRelaySnapshotPushResult {
        guard permissionStore.consentEnabled,
              !permissionStore.killSwitchEnabled,
              configStore.isPaired,
              let baseURL = configStore.validatedRelayBaseURL
        else {
            return .skipped
        }

        if configStore.deploymentMode.requiresE2EE && !configStore.hasValidE2EEKey {
            return .skipped
        }

        let accounts: [KMAccount]
        let categories: [KMCategory]
        let transactions: [KMTransaction]
        do {
            accounts = try await repositories.accounts.accounts(includeClosed: true)
            categories = try await repositories.categories.categories(includeHidden: true)
            transactions = try await repositories.transactions.transactions(
                matching: KMTransactionQuery(limit: nil, includeIncomingTransfers: true)
            )
        } catch {
            return .failed(error.localizedDescription)
        }

        return await pushIfNeeded(
            accounts: accounts,
            categories: categories,
            transactions: transactions,
            baseURL: baseURL,
            force: force,
            now: now
        )
    }

    @discardableResult
    func pushIfNeeded(
        accounts: [KMAccount],
        categories: [KMCategory],
        transactions: [KMTransaction],
        baseURL: URL? = nil,
        force: Bool = false,
        now: Date = Date()
    ) async -> KMRelaySnapshotPushResult {
        let resolvedURL = baseURL ?? configStore.validatedRelayBaseURL
        let hasValidKey = configStore.hasValidE2EEKey

        let fingerprint = KMRelaySnapshotBuilder.computeFingerprint(
            accounts: accounts,
            categories: categories,
            transactions: transactions
        )

        guard let resolvedURL,
              KMRelaySnapshotPushPolicy.shouldPush(
                consentEnabled: permissionStore.consentEnabled,
                killSwitchEnabled: permissionStore.killSwitchEnabled,
                isPaired: configStore.isPaired,
                baseURL: resolvedURL,
                deploymentMode: configStore.deploymentMode,
                hasE2EEKey: hasValidKey,
                fingerprint: fingerprint,
                lastPushedFingerprint: configStore.lastSnapshotFingerprint,
                force: force
              )
        else {
            return .skipped
        }

        let snapshot: KMRelaySnapshotDocument
        let payloadData: Data
        do {
            snapshot = try KMRelaySnapshotBuilder.makeSnapshot(
                accounts: accounts,
                categories: categories,
                transactions: transactions,
                generatedAt: now
            )
            let plainData = try KMRelaySnapshotBuilder.encodeJSONData(snapshot)
            if configStore.deploymentMode.requiresE2EE {
                guard let keyBase64 = configStore.readE2EEKey() else {
                    return .failed(KMRelayCryptoError.e2eeKeyRequired.localizedDescription)
                }
                let envelope = try KMRelayCrypto.encrypt(
                    plaintext: plainData,
                    keyBase64: keyBase64,
                    aad: "kakeimatch:snapshot:v1"
                )
                payloadData = try JSONEncoder().encode(envelope)
            } else {
                payloadData = plainData
            }
        } catch {
            return .failed(error.localizedDescription)
        }

        do {
            try await apiClient.pushSnapshot(
                baseURL: resolvedURL,
                authToken: configStore.readAuthToken(),
                data: payloadData
            )
            configStore.lastSnapshotPushedAt = now
            configStore.lastSnapshotFingerprint = fingerprint
            return .pushed(transactionCount: snapshot.transactions.count, revision: snapshot.revision)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
