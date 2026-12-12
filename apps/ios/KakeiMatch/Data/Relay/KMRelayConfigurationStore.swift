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

    var validatedRelayBaseURL: URL? {
        KMRelayURLValidator.validate(relayBaseURLString)
    }

    var hasValidE2EEKey: Bool {
        guard let key = readE2EEKey() else { return false }
        return (try? KMRelayCrypto.parseKey(base64: key)) != nil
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

    func markPaired(relayURL: URL, tokenId: String?, authToken: String?, at date: Date = Date()) {
        relayBaseURLString = relayURL.absoluteString
        isPaired = true
        pairedAt = date
        pairedTokenId = tokenId
        if let authToken {
            saveAuthToken(authToken)
        }
    }

    func clearPairingAndSecrets() {
        isPaired = false
        pairedAt = nil
        pairedTokenId = nil
        lastDiagnosticsAt = nil
        lastSnapshotPushedAt = nil
        lastSnapshotFingerprint = nil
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
