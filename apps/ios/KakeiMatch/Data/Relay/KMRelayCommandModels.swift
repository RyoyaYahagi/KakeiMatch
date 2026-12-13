import CryptoKit
import Foundation

/// 契約 §2.2 共通エラーコード
enum KMRelayErrorCode: String, Codable, Sendable {
    case INVALID_ARGUMENT
    case SNAPSHOT_INVALID
    case STRICT_WARNING
    case PERMISSION_DENIED
    case APPROVAL_REQUIRED
    case NOT_FOUND
    case CONFLICT
    case IDEMPOTENCY_CONFLICT
    case EXPIRED
    case UNAUTHORIZED
    case UNSUPPORTED_COMMAND
    case INTERNAL_ERROR

    var exitCode: Int {
        switch self {
        case .INVALID_ARGUMENT: return 1
        case .SNAPSHOT_INVALID: return 2
        case .STRICT_WARNING: return 3
        case .PERMISSION_DENIED: return 10
        case .APPROVAL_REQUIRED: return 11
        case .NOT_FOUND: return 12
        case .CONFLICT: return 13
        case .IDEMPOTENCY_CONFLICT: return 14
        case .EXPIRED: return 15
        case .UNAUTHORIZED: return 16
        case .UNSUPPORTED_COMMAND: return 17
        case .INTERNAL_ERROR: return 99
        }
    }

    var defaultRetryable: Bool {
        self == .INTERNAL_ERROR
    }
}

/// 契約 §2.1 共通エラーオブジェクト
struct KMRelayErrorObject: Codable, Equatable, Sendable, Error, LocalizedError {
    let code: KMRelayErrorCode
    let message: String
    let retryable: Bool
    let details: [String: String]?

    var errorDescription: String? { message }

    init(
        code: KMRelayErrorCode,
        message: String,
        retryable: Bool? = nil,
        details: [String: String]? = nil
    ) {
        self.code = code
        self.message = message
        self.retryable = retryable ?? code.defaultRetryable
        self.details = details
    }
}

/// 契約 §4.1 (K7) 警告コード
enum KMRelayWarningCode: String, Codable, Sendable {
    case POSSIBLE_DUPLICATE
}

/// 警告の機械可読詳細
struct KMRelayWarningDetails: Codable, Equatable, Sendable {
    var matchedTransactionIds: [String]?
    var matchedPendingCommandIds: [String]?
    var payeeNameMatched: Bool?

    init(
        matchedTransactionIds: [String]? = nil,
        matchedPendingCommandIds: [String]? = nil,
        payeeNameMatched: Bool? = nil
    ) {
        self.matchedTransactionIds = matchedTransactionIds
        self.matchedPendingCommandIds = matchedPendingCommandIds
        self.payeeNameMatched = payeeNameMatched
    }
}

/// 契約 §4.1 (K7) 警告オブジェクト（適用を止めずに返却する）
struct KMRelayWarningObject: Codable, Equatable, Sendable {
    let code: KMRelayWarningCode
    let message: String
    let details: KMRelayWarningDetails?

    init(
        code: KMRelayWarningCode = .POSSIBLE_DUPLICATE,
        message: String,
        details: KMRelayWarningDetails? = nil
    ) {
        self.code = code
        self.message = message
        self.details = details
    }
}

/// コマンド処理結果ステータス（7種）
enum KMRelayCommandStatus: String, Codable, Sendable {
    case applied
    case pendingApproval = "pending_approval"
    case rejected
    case denied
    case conflict
    case expired
    case error
}

/// リレー配置モード（自宅ホストは E2EE 任意、Workers + D1 は E2EE 必須）
enum KMRelayDeploymentMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case homeHost = "home_host"
    case cloudflareWorkers = "cloudflare_workers"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .homeHost: return "自宅の常時起動ホスト"
        case .cloudflareWorkers: return "Cloudflare Workers + D1"
        }
    }

    var requiresE2EE: Bool {
        self == .cloudflareWorkers
    }
}

/// 通知方式（個人利用は APNs、配布・軽量通知は ntfy + URL Scheme）
enum KMRelayNotificationTransport: String, Codable, CaseIterable, Identifiable, Sendable {
    case apns
    case ntfy

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .apns: return "個人利用 (APNs)"
        case .ntfy: return "配布・軽量通知 (ntfy + URL Scheme)"
        }
    }
}

/// JSON の任意値を表現し、決定論的な正規化 JSON 文字列を生成できる Codable 型
enum KMRelayJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([KMRelayJSONValue])
    case object([String: KMRelayJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([KMRelayJSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: KMRelayJSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        case .array(let values): try container.encode(values)
        case .object(let dict): try container.encode(dict)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [KMRelayJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: KMRelayJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// キーを辞書順ソートした決定論的な正規化 JSON 文字列を生成する
    func canonicalJSONString() -> String {
        switch self {
        case .null: return "null"
        case .bool(let value): return value ? "true" : "false"
        case .int(let value): return String(value)
        case .double(let value): return value.isFinite ? String(value) : "null"
        case .string(let value): return Self.escapeJSONString(value)
        case .array(let elements):
            return "[\(elements.map { $0.canonicalJSONString() }.joined(separator: ","))]"
        case .object(let dictionary):
            let body = dictionary.keys.sorted().compactMap { key -> String? in
                guard let val = dictionary[key] else { return nil }
                return "\(Self.escapeJSONString(key)):\(val.canonicalJSONString())"
            }.joined(separator: ",")
            return "{\(body)}"
        }
    }

    private static func escapeJSONString(_ input: String) -> String {
        var result = "\""
        result.reserveCapacity(input.count + 2)
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x08: result += "\\b"
            case 0x0C: result += "\\f"
            case 0x0A: result += "\\n"
            case 0x0D: result += "\\r"
            case 0x09: result += "\\t"
            case 0x00...0x1F: result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        result += "\""
        return result
    }
}

/// 契約 §2.5 コマンド封筒
struct KMRelayCommandEnvelope: Codable, Equatable, Identifiable, Sendable {
    let commandId: String
    let issuedAt: String
    let origin: String
    let type: String
    let payload: [String: KMRelayJSONValue]
    let baseUpdatedAt: String?
    var idempotencyKey: String?

    var id: String { commandId }

    var capability: KMRelayCapability? {
        KMRelayCapability(rawValue: type)
    }

    init(
        commandId: String,
        issuedAt: String,
        origin: String,
        type: String,
        payload: [String: KMRelayJSONValue],
        baseUpdatedAt: String? = nil,
        idempotencyKey: String? = nil
    ) {
        self.commandId = commandId
        self.issuedAt = issuedAt
        self.origin = origin
        self.type = type
        self.payload = payload
        self.baseUpdatedAt = baseUpdatedAt
        self.idempotencyKey = idempotencyKey
    }

    /// ソート済み payload・type・baseUpdatedAt から決定論的な SHA-256 ハッシュ（小文字 hex）を生成する
    func canonicalPayloadHash() -> String {
        let canonicalObject: KMRelayJSONValue = .object([
            "baseUpdatedAt": baseUpdatedAt.map { .string($0) } ?? .null,
            "payload": .object(payload),
            "type": .string(type)
        ])
        let digest = SHA256.hash(data: Data(canonicalObject.canonicalJSONString().utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Read-Your-Writes 返却用の分割明細スナップショット（amountYen は正の整数）
struct KMRelayTransactionSplitSnapshot: Codable, Equatable, Sendable {
    let amountYen: Int
    let categoryId: String?
    let payeeName: String?
    let memo: String?
}

/// Read-Your-Writes 返却用の取引スナップショット（契約 §4.1〜4.3）
struct KMRelayTransactionSnapshot: Codable, Equatable, Sendable {
    let id: String
    let type: String
    let date: String
    let amountYen: Int
    let accountId: String
    let transferAccountId: String?
    let categoryId: String?
    let payeeName: String?
    let memo: String?
    let excludedFromSpending: Bool
    let updatedAt: String
    let deletedAt: String?
    let splits: [KMRelayTransactionSplitSnapshot]?

    init(
        id: String,
        type: String,
        date: String,
        amountYen: Int,
        accountId: String,
        transferAccountId: String? = nil,
        categoryId: String? = nil,
        payeeName: String? = nil,
        memo: String? = nil,
        excludedFromSpending: Bool = false,
        updatedAt: String,
        deletedAt: String? = nil,
        splits: [KMRelayTransactionSplitSnapshot]? = nil
    ) {
        self.id = id
        self.type = type
        self.date = date
        self.amountYen = amountYen
        self.accountId = accountId
        self.transferAccountId = transferAccountId
        self.categoryId = categoryId
        self.payeeName = payeeName
        self.memo = memo
        self.excludedFromSpending = excludedFromSpending
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.splits = splits
    }
}

/// Read-Your-Writes 返却用のカテゴリスナップショット（契約 §4.4〜4.5）
struct KMRelayCategorySnapshot: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let isIncome: Bool
    let hidden: Bool
    let groupId: String?
    let groupName: String
    let sortOrder: Int
    let updatedAt: String
}

/// Read-Your-Writes 返却用の口座スナップショット（契約 §4.6）
struct KMRelayAccountSnapshot: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let offBudget: Bool
    let closed: Bool
    let balanceYen: Int
    let updatedAt: String
}

/// Read-Your-Writes 返却用の予算スナップショット（契約 §4.7）
struct KMRelayBudgetSnapshot: Codable, Equatable, Sendable {
    let month: String
    let categoryId: String
    let amountYen: Int
    let updatedAt: String
}

/// コマンド実行結果（リレー書き戻し・冪等キャッシュ用）
struct KMRelayCommandResult: Codable, Equatable, Sendable {
    let commandId: String
    let idempotencyKey: String?
    let type: String
    let status: KMRelayCommandStatus
    let processedAt: String
    var idempotentReplay: Bool
    var affectedId: String?
    var transaction: KMRelayTransactionSnapshot?
    var category: KMRelayCategorySnapshot?
    var account: KMRelayAccountSnapshot?
    var budget: KMRelayBudgetSnapshot?
    var warnings: [KMRelayWarningObject]
    var error: KMRelayErrorObject?

    init(
        commandId: String,
        idempotencyKey: String? = nil,
        type: String,
        status: KMRelayCommandStatus,
        processedAt: String,
        idempotentReplay: Bool = false,
        affectedId: String? = nil,
        transaction: KMRelayTransactionSnapshot? = nil,
        category: KMRelayCategorySnapshot? = nil,
        account: KMRelayAccountSnapshot? = nil,
        budget: KMRelayBudgetSnapshot? = nil,
        warnings: [KMRelayWarningObject] = [],
        error: KMRelayErrorObject? = nil
    ) {
        self.commandId = commandId
        self.idempotencyKey = idempotencyKey
        self.type = type
        self.status = status
        self.processedAt = processedAt
        self.idempotentReplay = idempotentReplay
        self.affectedId = affectedId
        self.transaction = transaction
        self.category = category
        self.account = account
        self.budget = budget
        self.warnings = warnings
        self.error = error
    }
}

/// 承認キューに滞留中のコマンド項目
struct KMRelayPendingItem: Codable, Equatable, Identifiable, Sendable {
    let envelope: KMRelayCommandEnvelope
    let expiresAt: String
    let state: KMRelayCommandStatus
    let signature: String?
    let signatureTimestamp: String?
    let encryptedEnvelope: KMRelayEncryptedEnvelope?
    let outerCommandId: String?
    let signedBodyData: Data?

    var id: String { envelope.commandId }

    init(
        envelope: KMRelayCommandEnvelope,
        expiresAt: String,
        state: KMRelayCommandStatus = .pendingApproval,
        signature: String? = nil,
        signatureTimestamp: String? = nil,
        encryptedEnvelope: KMRelayEncryptedEnvelope? = nil,
        outerCommandId: String? = nil,
        signedBodyData: Data? = nil
    ) {
        self.envelope = envelope
        self.expiresAt = expiresAt
        self.state = state
        self.signature = signature
        self.signatureTimestamp = signatureTimestamp
        self.encryptedEnvelope = encryptedEnvelope
        self.outerCommandId = outerCommandId
        self.signedBodyData = signedBodyData
    }
}

/// 承認シート表示時点のコマンド指紋（TOCTOU 防止用：ID だけでなく内容・冪等キー・期限を固定）
struct KMRelayApprovalDigest: Equatable, Hashable, Sendable {
    let commandId: String
    let payloadHash: String
    let idempotencyKey: String?
    let expiresAt: String

    init(item: KMRelayPendingItem) {
        self.commandId = item.envelope.commandId
        self.payloadHash = item.envelope.canonicalPayloadHash()
        self.idempotencyKey = item.envelope.idempotencyKey
        self.expiresAt = item.expiresAt
    }

    init(commandId: String, payloadHash: String, idempotencyKey: String?, expiresAt: String) {
        self.commandId = commandId
        self.payloadHash = payloadHash
        self.idempotencyKey = idempotencyKey
        self.expiresAt = expiresAt
    }

    static func digest(for item: KMRelayPendingItem) -> KMRelayApprovalDigest {
        KMRelayApprovalDigest(item: item)
    }
}

/// 承認シート表示時点のコマンド集合を固定する不変セッション
struct KMRelayApprovalSession: Equatable, Sendable {
    let id: UUID
    let capturedAt: Date
    let items: [KMRelayPendingItem]
    let digestsByCommandId: [String: KMRelayApprovalDigest]
    let highlightedCommandId: String?

    init(
        id: UUID = UUID(),
        capturedAt: Date = Date(),
        items: [KMRelayPendingItem],
        highlightedCommandId: String? = nil
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.items = items
        self.digestsByCommandId = Dictionary(
            uniqueKeysWithValues: items.map { ($0.id, KMRelayApprovalDigest(item: $0)) }
        )
        self.highlightedCommandId = highlightedCommandId
    }

    func removing(commandIds: Set<String>) -> KMRelayApprovalSession {
        KMRelayApprovalSession(
            id: id,
            capturedAt: capturedAt,
            items: items.filter { !commandIds.contains($0.id) },
            highlightedCommandId: highlightedCommandId.flatMap { commandIds.contains($0) ? nil : $0 }
        )
    }
}

/// Workers+D1 E2EE 送信用の暗号化済みコマンド結果ワイヤ DTO（平文ペイロードをリレーに残さない）
struct KMRelayEncryptedCommandResultWire: Codable, Equatable, Sendable {
    let commandId: String
    let idempotencyKey: String?
    let status: KMRelayCommandStatus
    let processedAt: String
    let encryptedEnvelope: KMRelayEncryptedEnvelope
}

/// 監査ログ1件
struct KMRelayAuditEntry: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let action: String
    let commandId: String?
    let commandType: String?
    let status: String
    let summary: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        action: String,
        commandId: String? = nil,
        commandType: String? = nil,
        status: String,
        summary: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.action = action
        self.commandId = commandId
        self.commandType = commandType
        self.status = status
        self.summary = summary
    }
}
