import Foundation
import Observation

@MainActor
@Observable
final class KMRelayConfigurationStore {
    static let shared = KMRelayConfigurationStore()

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let secrets: any KMRelaySecretStorage
    @ObservationIgnored private let keyPrefix: String

    var relayBaseURLString: String {
        didSet { userDefaults.set(relayBaseURLString, forKey: storageKey("relayBaseURLString")) }
    }

    var deploymentMode: KMRelayDeploymentMode {
        didSet { userDefaults.set(deploymentMode.rawValue, forKey: storageKey("deploymentMode")) }
    }

    var isPaired: Bool {
        didSet { userDefaults.set(isPaired, forKey: storageKey("isPaired")) }
    }

    var pairedAt: Date? {
        didSet { persistDate(pairedAt, for: "pairedAt") }
    }

    var pairedTokenId: String? {
        didSet { persistOptionalString(pairedTokenId, for: "pairedTokenId") }
    }

    var notificationTransport: KMRelayNotificationTransport {
        didSet { userDefaults.set(notificationTransport.rawValue, forKey: storageKey("notificationTransport")) }
    }

    var ntfyBaseURLString: String {
        didSet { userDefaults.set(ntfyBaseURLString, forKey: storageKey("ntfyBaseURLString")) }
    }

    var ntfyTopic: String {
        didSet { userDefaults.set(ntfyTopic, forKey: storageKey("ntfyTopic")) }
    }

    var lastDiagnosticsAt: Date? {
        didSet { persistDate(lastDiagnosticsAt, for: "lastDiagnosticsAt") }
    }

    var lastSnapshotPushedAt: Date? {
        didSet { persistDate(lastSnapshotPushedAt, for: "lastSnapshotPushedAt") }
    }

    var lastSnapshotFingerprint: String? {
        didSet { persistOptionalString(lastSnapshotFingerprint, for: "lastSnapshotFingerprint") }
    }

    var pendingRemoteDeletion: Bool {
        didSet { userDefaults.set(pendingRemoteDeletion, forKey: storageKey("pendingRemoteDeletion")) }
    }

    var pendingRemoteDeletionURLString: String? {
        didSet { persistOptionalString(pendingRemoteDeletionURLString, for: "pendingRemoteDeletionURLString") }
    }

    var pendingRemoteDeletionError: String? {
        didSet { persistOptionalString(pendingRemoteDeletionError, for: "pendingRemoteDeletionError") }
    }

    var pendingRemoteDeletionSince: Date? {
        didSet { persistDate(pendingRemoteDeletionSince, for: "pendingRemoteDeletionSince") }
    }

    static let minimumHMACSecretLength = 16

    var validatedRelayBaseURL: URL? {
        KMRelayURLValidator.validate(relayBaseURLString)
    }

    var validatedPendingRemoteDeletionURL: URL? {
        if let raw = pendingRemoteDeletionURLString, let url = KMRelayURLValidator.validate(raw) {
            return url
        }
        return validatedRelayBaseURL
    }

    var hasValidE2EEKey: Bool {
        guard let key = readE2EEKey() else { return false }
        return (try? KMRelayCrypto.parseKey(base64: key)) != nil
    }

    var hasValidHMACSecret: Bool {
        guard let secret = readHMACSecret() else { return false }
        return secret.count >= Self.minimumHMACSecretLength
    }

    /// 連携を有効化・実行する前のセキュリティ前提チェック（fail-closed）
    func securityReadinessError() -> String? {
        if pendingRemoteDeletion {
            return "前回のリレー側データ削除が完了していません。削除を再試行してください。"
        }
        guard isPaired, validatedRelayBaseURL != nil else {
            return "リレーとのペアリングが完了していません。"
        }
        guard readAuthToken() != nil else {
            return "認証トークンが未設定です。セットアップ画面で再ペアリングしてください。"
        }
        guard hasValidHMACSecret else {
            return "HMAC署名シークレット（\(Self.minimumHMACSecretLength)文字以上）が未設定です。セットアップ画面で設定してください。"
        }
        if deploymentMode == .cloudflareWorkers && !hasValidE2EEKey {
            return "Cloudflare Workers + D1 モードでは有効な E2EE 鍵（Base64 32バイト）が必須です。"
        }
        return nil
    }

    var canEnableRelay: Bool {
        securityReadinessError() == nil
    }

    init(
        userDefaults: UserDefaults = .standard,
        secrets: any KMRelaySecretStorage = KMRelayKeychainStore.shared,
        keyPrefix: String = "km.relay.config.v1"
    ) {
        self.userDefaults = userDefaults
        self.secrets = secrets
        self.keyPrefix = keyPrefix

        let key = { (suffix: String) in "\(keyPrefix).\(suffix)" }

        self.relayBaseURLString = userDefaults.string(forKey: key("relayBaseURLString")) ?? ""
        if let rawMode = userDefaults.string(forKey: key("deploymentMode")),
           let mode = KMRelayDeploymentMode(rawValue: rawMode) {
            self.deploymentMode = mode
        } else {
            self.deploymentMode = .homeHost
        }
        self.isPaired = userDefaults.bool(forKey: key("isPaired"))
        self.pairedAt = userDefaults.object(forKey: key("pairedAt")) as? Date
        self.pairedTokenId = userDefaults.string(forKey: key("pairedTokenId"))

        if let rawTransport = userDefaults.string(forKey: key("notificationTransport")),
           let transport = KMRelayNotificationTransport(rawValue: rawTransport) {
            self.notificationTransport = transport
        } else {
            self.notificationTransport = .ntfy
        }

        self.ntfyBaseURLString = userDefaults.string(forKey: key("ntfyBaseURLString")) ?? "https://ntfy.sh"
        self.ntfyTopic = userDefaults.string(forKey: key("ntfyTopic")) ?? ""
        self.lastDiagnosticsAt = userDefaults.object(forKey: key("lastDiagnosticsAt")) as? Date
        self.lastSnapshotPushedAt = userDefaults.object(forKey: key("lastSnapshotPushedAt")) as? Date
        self.lastSnapshotFingerprint = userDefaults.string(forKey: key("lastSnapshotFingerprint"))
        self.pendingRemoteDeletion = userDefaults.bool(forKey: key("pendingRemoteDeletion"))
        self.pendingRemoteDeletionURLString = userDefaults.string(forKey: key("pendingRemoteDeletionURLString"))
        self.pendingRemoteDeletionError = userDefaults.string(forKey: key("pendingRemoteDeletionError"))
        self.pendingRemoteDeletionSince = userDefaults.object(forKey: key("pendingRemoteDeletionSince")) as? Date
    }

    func saveAuthToken(_ token: String) {
        saveSecret(token, for: .relayAuthToken)
    }

    func readAuthToken() -> String? {
        readSecret(for: .relayAuthToken)
    }

    func saveAPNsDeviceToken(_ token: String) {
        saveSecret(token, for: .apnsDeviceToken)
    }

    func readAPNsDeviceToken() -> String? {
        readSecret(for: .apnsDeviceToken)
    }

    func saveE2EEKey(_ keyBase64: String) {
        saveSecret(keyBase64, for: .e2eeKey)
    }

    func readE2EEKey() -> String? {
        readSecret(for: .e2eeKey)
    }

    func saveHMACSecret(_ secret: String) {
        saveSecret(secret, for: .hmacSecret)
    }

    func readHMACSecret() -> String? {
        readSecret(for: .hmacSecret)
    }

    func markPaired(
        relayURL: URL,
        tokenId: String?,
        authToken: String?,
        hmacSecret: String? = nil,
        e2eeKey: String? = nil,
        deploymentMode: KMRelayDeploymentMode? = nil,
        notificationTransport: KMRelayNotificationTransport? = nil,
        ntfyBaseURLString: String? = nil,
        ntfyTopic: String? = nil,
        updateSecrets: Bool = false,
        at date: Date = Date()
    ) {
        let originChanged = !KMRelayURLValidator.isSameOrigin(validatedRelayBaseURL, relayURL)
        // ホスト変更時または明示的な資格情報更新時は、旧ホストに紐づく秘密情報を必ず破棄してから書き込む
        if originChanged || updateSecrets {
            clearHostBoundSecrets()
        }

        pendingRemoteDeletion = false
        pendingRemoteDeletionURLString = nil
        pendingRemoteDeletionError = nil
        pendingRemoteDeletionSince = nil

        relayBaseURLString = relayURL.absoluteString
        isPaired = true
        pairedAt = date
        pairedTokenId = tokenId

        if let deploymentMode {
            self.deploymentMode = deploymentMode
        }
        if let notificationTransport {
            self.notificationTransport = notificationTransport
        }
        if let ntfyBaseURLString {
            self.ntfyBaseURLString = ntfyBaseURLString
        }
        if let ntfyTopic {
            self.ntfyTopic = ntfyTopic
        }
        if let authToken {
            saveAuthToken(authToken)
        }
        if let hmacSecret {
            saveHMACSecret(hmacSecret)
        }
        if let e2eeKey {
            saveE2EEKey(e2eeKey)
        }
    }

    /// 接続先オリジンに紐づく資格情報と同期メタデータのみを破棄する
    func clearHostBoundSecrets() {
        secrets.delete(for: .relayAuthToken)
        secrets.delete(for: .e2eeKey)
        secrets.delete(for: .hmacSecret)
        secrets.delete(for: .apnsDeviceToken)
        lastDiagnosticsAt = nil
        lastSnapshotPushedAt = nil
        lastSnapshotFingerprint = nil
    }

    /// リレー側データ削除が失敗した際に再試行可能状態を永続化する（認証トークンとHMAC鍵は再試行用に保持）
    func markPendingRemoteDeletion(relayURL: URL, errorMessage: String, at date: Date = Date()) {
        pendingRemoteDeletion = true
        pendingRemoteDeletionURLString = relayURL.absoluteString
        pendingRemoteDeletionError = errorMessage
        if pendingRemoteDeletionSince == nil {
            pendingRemoteDeletionSince = date
        }
        isPaired = false
        pairedAt = nil
        pairedTokenId = nil
        lastDiagnosticsAt = nil
        lastSnapshotPushedAt = nil
        lastSnapshotFingerprint = nil
        // 削除APIに不要な鍵・デバイストークンは即座に破棄する
        secrets.delete(for: .e2eeKey)
        secrets.delete(for: .apnsDeviceToken)
    }

    /// リレー側データ削除が完了（または401等でローカル破棄確定）した後に全資格情報と削除待ち状態を消去する
    func completePendingRemoteDeletion() {
        clearPairingAndSecrets()
    }

    func clearPairingAndSecrets() {
        isPaired = false
        pairedAt = nil
        pairedTokenId = nil
        lastDiagnosticsAt = nil
        lastSnapshotPushedAt = nil
        lastSnapshotFingerprint = nil
        pendingRemoteDeletion = false
        pendingRemoteDeletionURLString = nil
        pendingRemoteDeletionError = nil
        pendingRemoteDeletionSince = nil
        secrets.deleteAll()
    }

    private func saveSecret(_ value: String, for key: KMRelaySecretKey) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            secrets.delete(for: key)
        } else {
            secrets.save(trimmed, for: key)
        }
    }

    private func readSecret(for key: KMRelaySecretKey) -> String? {
        guard let raw = secrets.read(for: key) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func storageKey(_ suffix: String) -> String {
        "\(keyPrefix).\(suffix)"
    }

    private func persistDate(_ value: Date?, for suffix: String) {
        let key = storageKey(suffix)
        if let value {
            userDefaults.set(value, forKey: key)
        } else {
            userDefaults.removeObject(forKey: key)
        }
    }

    private func persistOptionalString(_ value: String?, for suffix: String) {
        let key = storageKey(suffix)
        if let value {
            userDefaults.set(value, forKey: key)
        } else {
            userDefaults.removeObject(forKey: key)
        }
    }
}
