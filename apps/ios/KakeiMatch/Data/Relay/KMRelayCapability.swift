import Foundation

/// リレー連携における各能力の3段階権限レベル（契約 §2.4 英語固定値）
enum KMRelayPermissionLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case denied = "denied"
    case approvalRequired = "approval_required"
    case allowed = "allowed"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .denied: return "不可"
        case .approvalRequired: return "承認制"
        case .allowed: return "許可"
        }
    }
}

/// 能力の読み取り／書き込み種別
enum KMRelayCapabilityKind: String, Codable, Sendable {
    case read
    case write
}

/// KakeiMatch 能力カタログ全13種（read 6種 + write 7種、契約 §2.4）
enum KMRelayCapability: String, Codable, CaseIterable, Identifiable, Sendable {
    // 読み取り 6種
    case readSummary = "read.summary"
    case readBalances = "read.balances"
    case readTransactions = "read.transactions"
    case readMonthly = "read.monthly"
    case readValidate = "read.validate"
    case readCategories = "read.categories"

    // 書き込み 7種
    case transactionAdd = "transaction.add"
    case transactionUpdate = "transaction.update"
    case transactionDelete = "transaction.delete"
    case categoryAdd = "category.add"
    case categoryRename = "category.rename"
    case accountAdd = "account.add"
    case budgetSet = "budget.set"

    var id: String { rawValue }

    var kind: KMRelayCapabilityKind {
        switch self {
        case .readSummary, .readBalances, .readTransactions,
             .readMonthly, .readValidate, .readCategories:
            return .read
        case .transactionAdd, .transactionUpdate, .transactionDelete,
             .categoryAdd, .categoryRename, .accountAdd, .budgetSet:
            return .write
        }
    }

    /// 破壊的操作（削除系のみ true、MCP destructiveHint 対応）
    var isDestructive: Bool {
        self == .transactionDelete
    }

    /// D1 上限適用対象（編集系・削除系は allowed 禁止、最大 approval_required）
    var isD1Capped: Bool {
        switch self {
        case .transactionUpdate, .transactionDelete:
            return true
        default:
            return false
        }
    }

    /// 設定可能な最大権限レベル（D1 適用対象は approvalRequired 固定）
    var maxAllowedLevel: KMRelayPermissionLevel {
        isD1Capped ? .approvalRequired : .allowed
    }

    /// UI で選択可能な権限レベル一覧
    var selectableLevels: [KMRelayPermissionLevel] {
        switch kind {
        case .read:
            return [.denied, .allowed]
        case .write:
            if isD1Capped {
                return [.denied, .approvalRequired]
            }
            return [.denied, .approvalRequired, .allowed]
        }
    }

    /// 全13能力の初期値は denied（契約 C-9）
    var defaultLevel: KMRelayPermissionLevel { .denied }

    var displayName: String {
        switch self {
        case .readSummary: return "サマリー参照"
        case .readBalances: return "口座残高参照"
        case .readTransactions: return "取引一覧参照"
        case .readMonthly: return "月次集計参照"
        case .readValidate: return "整合性チェック"
        case .readCategories: return "カテゴリ一覧参照"
        case .transactionAdd: return "取引の追加"
        case .transactionUpdate: return "取引の編集"
        case .transactionDelete: return "取引の削除"
        case .categoryAdd: return "カテゴリの追加"
        case .categoryRename: return "カテゴリ名の変更"
        case .accountAdd: return "口座の追加"
        case .budgetSet: return "予算の設定"
        }
    }

    var summary: String {
        switch self {
        case .readSummary: return "対象期間や口座数・取引件数などの概要を読み取ります。"
        case .readBalances: return "各口座の現在残高と合計残高を読み取ります。"
        case .readTransactions: return "期間・口座・カテゴリ別の取引一覧を読み取ります。"
        case .readMonthly: return "月ごとの収入・支出・カテゴリ別集計を読み取ります。"
        case .readValidate: return "スナップショットのスキーマ整合性を検証します。"
        case .readCategories: return "取引の有無にかかわらず全カテゴリ一覧を読み取ります。"
        case .transactionAdd: return "支出・収入・口座間振替の取引を新規追加します。"
        case .transactionUpdate: return "既存取引の内容を編集します（上限：承認制）。"
        case .transactionDelete: return "既存取引を30日間復元可能なゴミ箱へ移動します（上限：承認制）。"
        case .categoryAdd: return "新しいカテゴリを作成します。"
        case .categoryRename: return "既存カテゴリの名称を変更します。"
        case .accountAdd: return "新しい口座（支払元）を作成します。"
        case .budgetSet: return "指定月・カテゴリの予算額を設定・更新します。"
        }
    }

    /// 契約上の制約（読み取りは承認制不可、D1対象は許可不可）に従って権限レベルを強制クランプする
    func clamped(_ level: KMRelayPermissionLevel) -> KMRelayPermissionLevel {
        switch kind {
        case .read:
            return level == .approvalRequired ? .denied : level
        case .write:
            if isD1Capped && level == .allowed {
                return .approvalRequired
            }
            return level
        }
    }

    static var readCapabilities: [KMRelayCapability] {
        allCases.filter { $0.kind == .read }
    }

    static var writeCapabilities: [KMRelayCapability] {
        allCases.filter { $0.kind == .write }
    }
}
