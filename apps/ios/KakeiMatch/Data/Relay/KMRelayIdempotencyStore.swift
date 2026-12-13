import Foundation

/// 処理済みコマンドの冪等キャッシュ1件（C-12: 取引削除後も重複防止可能）
struct KMRelayIdempotencyRecord: Codable, Equatable, Sendable {
    let key: String
    let payloadHash: String
    let result: KMRelayCommandResult
    let recordedAt: Date
}

/// 冪等キー照会結果
enum KMRelayIdempotencyLookup: Equatable, Sendable {
    case notFound
    case replay(KMRelayCommandResult)
    case conflict
}

/// 専用冪等性ストア（C-12 / K8: 取引削除後も重複防止し、ペイロードハッシュ不一致で IDEMPOTENCY_CONFLICT を検知する）
@MainActor
final class KMRelayIdempotencyStore {
    static let shared = KMRelayIdempotencyStore()
    static let maxRecords = 2000

    private let userDefaults: UserDefaults
    private let storageKey: String
    private var records: [KMRelayIdempotencyRecord]

    init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = "km.relay.idempotency.v1"
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.records = Self.loadRecords(from: userDefaults, key: storageKey)
    }

    var count: Int { records.count }

    func lookup(key: String, payloadHash: String) -> KMRelayIdempotencyLookup {
        guard let existing = records.first(where: { $0.key == key }) else {
            return .notFound
        }
        if existing.payloadHash == payloadHash {
            var replayed = existing.result
            replayed.idempotentReplay = true
            return .replay(replayed)
        }
        return .conflict
    }

    func record(
        key: String,
        payloadHash: String,
        result: KMRelayCommandResult,
        at date: Date = Date()
    ) {
        records.removeAll { $0.key == key }
        let entry = KMRelayIdempotencyRecord(
            key: key,
            payloadHash: payloadHash,
            result: result,
            recordedAt: date
        )
        records.insert(entry, at: 0)
        if records.count > Self.maxRecords {
            records = Array(records.prefix(Self.maxRecords))
        }
        persist()
    }

    func clear() {
        records = []
        userDefaults.removeObject(forKey: storageKey)
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(records) {
            userDefaults.set(data, forKey: storageKey)
        }
    }

    private static func loadRecords(
        from userDefaults: UserDefaults,
        key: String
    ) -> [KMRelayIdempotencyRecord] {
        guard let data = userDefaults.data(forKey: key) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([KMRelayIdempotencyRecord].self, from: data) else {
            return []
        }
        return Array(decoded.prefix(maxRecords))
    }
}
