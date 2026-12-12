import Foundation
import Observation

/// リレー削除（transaction.delete）により30日間ゴミ箱へ退避された取引エントリ
struct KMRelayTrashedTransaction: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    /// 単一取引なら1件、振替ペアなら出金側・入金側の2件を保持する
    let transactions: [KMTransaction]
    let deletedAt: Date
    let expiresAt: Date
    var restoredAt: Date?

    var primaryTransaction: KMTransaction? {
        transactions.first
    }

    var isRestored: Bool {
        restoredAt != nil
    }

    func isExpired(now: Date = Date()) -> Bool {
        now >= expiresAt
    }
}

/// 30日ゴミ箱保持・アプリ内復元・期限切れパージサービス（契約 §4.3）
@MainActor
@Observable
final class KMRelayTrashRetentionService {
    static let shared = KMRelayTrashRetentionService()
    static let retentionDays = 30
    static let retentionInterval: TimeInterval = TimeInterval(retentionDays * 24 * 60 * 60)

    private(set) var items: [KMRelayTrashedTransaction]

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let storageKey: String

    init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = "km.relay.trash.v1"
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.items = Self.loadItems(from: userDefaults, key: storageKey)
    }

    func activeItems(now: Date = Date()) -> [KMRelayTrashedTransaction] {
        items.filter { !$0.isRestored && !$0.isExpired(now: now) }
    }

    @discardableResult
    func moveToTrash(transactions: [KMTransaction], at now: Date = Date()) -> KMRelayTrashedTransaction {
        let entry = KMRelayTrashedTransaction(
            id: UUID(),
            transactions: transactions,
            deletedAt: now,
            expiresAt: now.addingTimeInterval(Self.retentionInterval),
            restoredAt: nil
        )
        items.insert(entry, at: 0)
        persist()
        return entry
    }

    func restore(
        id: UUID,
        into repository: any TransactionRepository,
        at now: Date = Date()
    ) async throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            throw KMDataError.notFound("ゴミ箱に該当する取引が見つかりません。")
        }
        let entry = items[index]
        guard !entry.isRestored else {
            throw KMDataError.invalidData("この取引はすでに復元されています。")
        }
        guard !entry.isExpired(now: now) else {
            throw KMDataError.invalidData("30日の保持期限を過ぎているため復元できません。")
        }
        try await repository.restoreRelayTransactions(entry.transactions)
        items[index].restoredAt = now
        persist()
    }

    @discardableResult
    func purgeExpired(now: Date = Date()) -> Int {
        let before = items.count
        items.removeAll { $0.isExpired(now: now) }
        let removed = before - items.count
        if removed > 0 {
            persist()
        }
        return removed
    }

    func clearAll() {
        items = []
        userDefaults.removeObject(forKey: storageKey)
    }

    private func persist() {
        let encoder = KMJSON.encoder()
        if let data = try? encoder.encode(items) {
            userDefaults.set(data, forKey: storageKey)
        }
    }

    private static func loadItems(from userDefaults: UserDefaults, key: String) -> [KMRelayTrashedTransaction] {
        guard let data = userDefaults.data(forKey: key) else { return [] }
        return (try? KMJSON.decoder().decode([KMRelayTrashedTransaction].self, from: data)) ?? []
    }
}
