import Foundation

/// Persists StoreKit transaction IDs that the server has permanently skipped so
/// unfinished transactions are not re-submitted on every launch while preserving
/// the rule that `Transaction.finish()` is only called after `synced == true`.
protocol KMStoreKitSkippedTransactionStoring: Sendable {
    func contains(transactionID: UInt64) -> Bool
    func record(transactionID: UInt64)
    func remove(transactionID: UInt64)
}

final class KMUserDefaultsStoreKitSkippedTransactionStore: KMStoreKitSkippedTransactionStoring, @unchecked Sendable {
    static let defaultsKey = "km.storeKit.permanentlySkippedTransactions.v1"
    static let defaultMaxEntries = 100

    private let defaults: UserDefaults
    private let key: String
    private let maxEntries: Int
    private let lock = NSLock()

    init(
        defaults: UserDefaults = .standard,
        key: String = KMUserDefaultsStoreKitSkippedTransactionStore.defaultsKey,
        maxEntries: Int = KMUserDefaultsStoreKitSkippedTransactionStore.defaultMaxEntries
    ) {
        self.defaults = defaults
        self.key = key
        self.maxEntries = max(1, maxEntries)
    }

    func contains(transactionID: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return loadIDsLocked().contains(transactionID)
    }

    func record(transactionID: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        var ids = loadIDsLocked()
        ids.removeAll { $0 == transactionID }
        ids.append(transactionID)
        if ids.count > maxEntries {
            ids.removeFirst(ids.count - maxEntries)
        }
        saveIDsLocked(ids)
    }

    func remove(transactionID: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        var ids = loadIDsLocked()
        let beforeCount = ids.count
        ids.removeAll { $0 == transactionID }
        if ids.count != beforeCount {
            saveIDsLocked(ids)
        }
    }

    private func loadIDsLocked() -> [UInt64] {
        // Store as decimal strings so full 64-bit unsigned IDs round-trip without
        // property-list signed-integer conversion or float precision loss.
        guard let rawValues = defaults.stringArray(forKey: key) else {
            return []
        }
        return rawValues.compactMap { UInt64($0) }
    }

    private func saveIDsLocked(_ ids: [UInt64]) {
        if ids.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(ids.map(String.init), forKey: key)
        }
    }
}

final class KMInMemoryStoreKitSkippedTransactionStore: KMStoreKitSkippedTransactionStoring, @unchecked Sendable {
    private let maxEntries: Int
    private let lock = NSLock()
    private var ids: [UInt64] = []

    init(maxEntries: Int = KMUserDefaultsStoreKitSkippedTransactionStore.defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
    }

    func contains(transactionID: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ids.contains(transactionID)
    }

    func record(transactionID: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        ids.removeAll { $0 == transactionID }
        ids.append(transactionID)
        if ids.count > maxEntries {
            ids.removeFirst(ids.count - maxEntries)
        }
    }

    func remove(transactionID: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        ids.removeAll { $0 == transactionID }
    }
}
