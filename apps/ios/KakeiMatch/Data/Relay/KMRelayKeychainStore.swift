import Foundation
import Security

enum KMRelaySecretKey: String, CaseIterable, Sendable {
    case relayAuthToken = "km.relay.auth_token"
    case apnsDeviceToken = "km.relay.apns_device_token"
    case e2eeKey = "km.relay.e2ee_key"
    case hmacSecret = "km.relay.hmac_secret"
}

protocol KMRelaySecretStorage: Sendable {
    func save(_ value: String, for key: KMRelaySecretKey)
    func read(for key: KMRelaySecretKey) -> String?
    func delete(for key: KMRelaySecretKey)
    func deleteAll()
}

final class KMRelayKeychainStore: KMRelaySecretStorage, @unchecked Sendable {
    static let shared = KMRelayKeychainStore()

    private let service: String

    init(service: String = "jp.kakeimatch.ios.relay") {
        self.service = service
    }

    func save(_ value: String, for key: KMRelaySecretKey) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    func read(for key: KMRelaySecretKey) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func delete(for key: KMRelaySecretKey) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue
        ]
        SecItemDelete(query as CFDictionary)
    }

    func deleteAll() {
        for key in KMRelaySecretKey.allCases {
            delete(for: key)
        }
    }
}

final class KMRelayInMemorySecretStorage: KMRelaySecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [KMRelaySecretKey: String] = [:]

    init(initial: [KMRelaySecretKey: String] = [:]) {
        self.values = initial
    }

    func save(_ value: String, for key: KMRelaySecretKey) {
        lock.lock(); defer { lock.unlock() }
        values[key] = value
    }

    func read(for key: KMRelaySecretKey) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }

    func delete(for key: KMRelaySecretKey) {
        lock.lock(); defer { lock.unlock() }
        values.removeValue(forKey: key)
    }

    func deleteAll() {
        lock.lock(); defer { lock.unlock() }
        values.removeAll()
    }
}
