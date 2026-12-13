import Foundation

/// 承認シートに表示する 1 フィールドの変更差分
struct KMRelayDiffChange: Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let before: String?
    let after: String?

    init(label: String, before: String?, after: String?) {
        self.id = "\(label):\(before ?? "")->\(after ?? "")"
        self.label = label
        self.before = before
        self.after = after
    }
}

/// 分割明細プレビュー行
struct KMRelayDiffSplitRow: Equatable, Identifiable, Sendable {
    let id: String
    let categoryLabel: String
    let amountLabel: String
    let memo: String?
}

/// 承認シート 1 コマンド分の実差分モデル
struct KMRelayDiffSummary: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let isDestructive: Bool
    let changes: [KMRelayDiffChange]
    let splits: [KMRelayDiffSplitRow]
    let duplicateWarning: KMRelayWarningObject?
    let notes: [String]
}

/// 全7書込操作の実差分モデルを生成する純粋ビルダー（変更前/変更後・分割明細・重複警告プレビュー）
enum KMRelayDiffBuilder {
    static func build(
        envelope: KMRelayCommandEnvelope,
        transactions: [KMTransaction],
        accounts: [KMAccount],
        categories: [KMCategory],
        budgetSettings: KMMonthlyBudgetSettings? = nil,
        pendingEnvelopes: [KMRelayCommandEnvelope] = []
    ) -> KMRelayDiffSummary {
        let accountNameById = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.name) })
        let categoryNameById = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })
        let capability = envelope.capability
        let title = capability?.displayName ?? envelope.type
        let isDestructive = capability?.isDestructive ?? false

        switch capability {
        case .transactionAdd:
            return buildTransactionAdd(
                envelope: envelope,
                title: title,
                transactions: transactions,
                accountNameById: accountNameById,
                categoryNameById: categoryNameById,
                pendingEnvelopes: pendingEnvelopes
            )
        case .transactionUpdate:
            return buildTransactionUpdate(
                envelope: envelope,
                title: title,
                accounts: accounts,
                categories: categories,
                transactions: transactions,
                accountNameById: accountNameById,
                categoryNameById: categoryNameById,
                pendingEnvelopes: pendingEnvelopes
            )
        case .transactionDelete:
            return buildTransactionDelete(
                envelope: envelope,
                title: title,
                transactions: transactions,
                accountNameById: accountNameById,
                categoryNameById: categoryNameById
            )
        case .categoryAdd:
            return buildCategoryAdd(envelope: envelope, title: title)
        case .categoryRename:
            return buildCategoryRename(envelope: envelope, title: title, categoryNameById: categoryNameById)
        case .accountAdd:
            return buildAccountAdd(envelope: envelope, title: title)
        case .budgetSet:
            return buildBudgetSet(
                envelope: envelope,
                title: title,
                categoryNameById: categoryNameById,
                budgetSettings: budgetSettings
            )
        default:
            return KMRelayDiffSummary(
                id: envelope.commandId,
                title: title,
                subtitle: "コマンド: \(envelope.type)",
                isDestructive: isDestructive,
                changes: [],
                splits: [],
                duplicateWarning: nil,
                notes: ["未対応のコマンド種別です。"]
            )
        }
    }

    // MARK: - Duplicate Detection Preview (K7)

    static func detectDuplicateWarning(
        type: String,
        date: String,
        amountYen: Int,
        accountId: String,
        payeeName: String?,
        excludingTransactionId: String? = nil,
        excludingCommandId: String? = nil,
        transactions: [KMTransaction],
        pendingEnvelopes: [KMRelayCommandEnvelope]
    ) -> KMRelayWarningObject? {
        let expectedKind = KMTransactionKind(rawValue: type)
        var matchedTxIds: [String] = []
        var matchedPendingIds: [String] = []
        var payeeMatched = false

        let normalizedIncomingPayee = payeeName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let expectedKind {
            let expectedSignedAmount: Int = {
                switch expectedKind {
                case .expense, .transfer: return -abs(amountYen)
                case .income: return abs(amountYen)
                }
            }()
            for tx in transactions {
                if let excludingTransactionId, tx.id == excludingTransactionId { continue }
                guard tx.kind == expectedKind,
                      tx.date.rawValue == date,
                      tx.accountId == accountId,
                      tx.amountYen == expectedSignedAmount
                else { continue }
                matchedTxIds.append(tx.id)
                if let normalizedIncomingPayee, !normalizedIncomingPayee.isEmpty,
                   tx.payeeName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedIncomingPayee {
                    payeeMatched = true
                }
            }
        }

        for pending in pendingEnvelopes {
            if let excludingCommandId, pending.commandId == excludingCommandId { continue }
            guard pending.type == KMRelayCapability.transactionAdd.rawValue else { continue }
            guard pending.payload["type"]?.stringValue == type,
                  pending.payload["date"]?.stringValue == date,
                  pending.payload["accountId"]?.stringValue == accountId,
                  pending.payload["amountYen"]?.intValue == amountYen
            else { continue }
            matchedPendingIds.append(pending.commandId)
            if let normalizedIncomingPayee, !normalizedIncomingPayee.isEmpty,
               pending.payload["payeeName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedIncomingPayee {
                payeeMatched = true
            }
        }

        guard !matchedTxIds.isEmpty || !matchedPendingIds.isEmpty else { return nil }

        return KMRelayWarningObject(
            code: .POSSIBLE_DUPLICATE,
            message: "同日・同金額・同口座の既存または承認待ち取引が見つかりました（適用は継続できます）。",
            details: KMRelayWarningDetails(
                matchedTransactionIds: matchedTxIds.isEmpty ? nil : matchedTxIds,
                matchedPendingCommandIds: matchedPendingIds.isEmpty ? nil : matchedPendingIds,
                payeeNameMatched: payeeMatched
            )
        )
    }

    // MARK: - Per-Command Builders

    private static func buildTransactionAdd(
        envelope: KMRelayCommandEnvelope,
        title: String,
        transactions: [KMTransaction],
        accountNameById: [String: String],
        categoryNameById: [String: String],
        pendingEnvelopes: [KMRelayCommandEnvelope]
    ) -> KMRelayDiffSummary {
        let p = envelope.payload
        let type = p["type"]?.stringValue ?? ""
        let date = p["date"]?.stringValue ?? "-"
        let amount = p["amountYen"]?.intValue
        let accountId = p["accountId"]?.stringValue ?? ""
        let transferAccountId = p["transferAccountId"]?.stringValue
        let categoryId = p["categoryId"]?.stringValue
        let payeeName = p["payeeName"]?.stringValue
        let memo = p["memo"]?.stringValue
        let excluded = p["excludedFromSpending"]?.boolValue ?? false

        var changes: [KMRelayDiffChange] = [
            KMRelayDiffChange(label: "種別", before: nil, after: typeLabel(type)),
            KMRelayDiffChange(label: "日付", before: nil, after: date),
            KMRelayDiffChange(label: "金額", before: nil, after: amount.map(formatYen) ?? "-"),
            KMRelayDiffChange(label: "口座", before: nil, after: accountNameById[accountId] ?? accountId)
        ]
        if let transferAccountId {
            changes.append(KMRelayDiffChange(label: "振替先口座", before: nil, after: accountNameById[transferAccountId] ?? transferAccountId))
        }
        if let payeeName {
            changes.append(KMRelayDiffChange(label: "支払先", before: nil, after: payeeName))
        }
        if let categoryId {
            changes.append(KMRelayDiffChange(label: "カテゴリ", before: nil, after: categoryNameById[categoryId] ?? categoryId))
        }
        if let memo, !memo.isEmpty {
            changes.append(KMRelayDiffChange(label: "メモ", before: nil, after: memo))
        }
        if excluded {
            changes.append(KMRelayDiffChange(label: "支出集計除外", before: nil, after: "除外する"))
        }

        let splits = parseSplitRows(p["splits"]?.arrayValue, categoryNameById: categoryNameById)
        let warning: KMRelayWarningObject? = amount.flatMap { amt in
            detectDuplicateWarning(
                type: type,
                date: date,
                amountYen: amt,
                accountId: accountId,
                payeeName: payeeName,
                excludingCommandId: envelope.commandId,
                transactions: transactions,
                pendingEnvelopes: pendingEnvelopes
            )
        }

        var notes: [String] = []
        if type == "transfer" {
            notes.append("振替は出金側・入金側の2行ペアとして登録されます。")
        }

        let subtitle = "\(date) ・ \(amount.map(formatYen) ?? "-") ・ \(payeeName ?? accountNameById[accountId] ?? accountId)"
        return KMRelayDiffSummary(
            id: envelope.commandId,
            title: title,
            subtitle: subtitle,
            isDestructive: false,
            changes: changes,
            splits: splits,
            duplicateWarning: warning,
            notes: notes
        )
    }

    private static func buildTransactionUpdate(
        envelope: KMRelayCommandEnvelope,
        title: String,
        accounts: [KMAccount],
        categories: [KMCategory],
        transactions: [KMTransaction],
        accountNameById: [String: String],
        categoryNameById: [String: String],
        pendingEnvelopes: [KMRelayCommandEnvelope]
    ) -> KMRelayDiffSummary {
        let p = envelope.payload
        let txId = p["id"]?.stringValue ?? ""
        let existing = transactions.first { $0.id == txId }
        let subtitle = existing.map { "\($0.date.rawValue) ・ \(formatYen(abs($0.amountYen))) ・ \($0.payeeName ?? txId)" } ?? "取引 ID: \(txId)"

        let planResult = KMRelayTransactionUpdatePlanner.plan(
            envelope: envelope,
            accounts: accounts,
            categories: categories,
            existingTransactions: transactions,
            now: Date(),
            requireOptimisticLock: false
        )

        switch planResult {
        case .failure(let err):
            return KMRelayDiffSummary(
                id: envelope.commandId,
                title: title,
                subtitle: subtitle,
                isDestructive: false,
                changes: [],
                splits: existingSplitRows(existing?.splits, categoryNameById: categoryNameById),
                duplicateWarning: nil,
                notes: ["適用不可（\(err.code.rawValue)）: \(err.message)"]
            )
        case .success(let plan):
            let after = plan.after
            let effectivePayee = p.keys.contains("payeeName") ? after.payeeName : existing?.payeeName
            let warning: KMRelayWarningObject? = abs(after.amountYen) > 0 ? detectDuplicateWarning(
                type: after.kind.rawValue,
                date: after.date.rawValue,
                amountYen: abs(after.amountYen),
                accountId: after.accountId,
                payeeName: effectivePayee,
                excludingTransactionId: txId,
                excludingCommandId: envelope.commandId,
                transactions: transactions,
                pendingEnvelopes: pendingEnvelopes
            ) : nil

            let displaySplits = existingSplitRows(after.splits, categoryNameById: categoryNameById)
            return KMRelayDiffSummary(
                id: envelope.commandId,
                title: title,
                subtitle: subtitle,
                isDestructive: false,
                changes: plan.changes,
                splits: displaySplits,
                duplicateWarning: warning,
                notes: plan.notes
            )
        }
    }

    private static func buildTransactionDelete(
        envelope: KMRelayCommandEnvelope,
        title: String,
        transactions: [KMTransaction],
        accountNameById: [String: String],
        categoryNameById: [String: String]
    ) -> KMRelayDiffSummary {
        let txId = envelope.payload["id"]?.stringValue ?? ""
        let existing = transactions.first { $0.id == txId }
        var changes: [KMRelayDiffChange] = []
        var notes = ["削除した取引は30日間ゴミ箱に保持され、アプリ内から復元できます。"]

        if let existing {
            changes.append(KMRelayDiffChange(label: "種別", before: typeLabel(existing.kind.rawValue), after: "ゴミ箱へ移動"))
            changes.append(KMRelayDiffChange(label: "日付", before: existing.date.rawValue, after: nil))
            changes.append(KMRelayDiffChange(label: "金額", before: formatYen(abs(existing.amountYen)), after: nil))
            changes.append(KMRelayDiffChange(label: "口座", before: accountNameById[existing.accountId] ?? existing.accountId, after: nil))
            if let payee = existing.payeeName {
                changes.append(KMRelayDiffChange(label: "支払先", before: payee, after: nil))
            }
            if let catId = existing.categoryId {
                changes.append(KMRelayDiffChange(label: "カテゴリ", before: categoryNameById[catId] ?? catId, after: nil))
            }
            if existing.kind == .transfer {
                notes.append("振替のため、対応する入金側／出金側ペア2行を連動してゴミ箱へ移動します。")
            }
        }

        let subtitle = existing.map { "\($0.date.rawValue) ・ \(formatYen(abs($0.amountYen))) ・ \($0.payeeName ?? txId)" } ?? "取引 ID: \(txId)"
        return KMRelayDiffSummary(
            id: envelope.commandId,
            title: title,
            subtitle: subtitle,
            isDestructive: true,
            changes: changes,
            splits: [],
            duplicateWarning: nil,
            notes: notes
        )
    }

    private static func buildCategoryAdd(envelope: KMRelayCommandEnvelope, title: String) -> KMRelayDiffSummary {
        let p = envelope.payload
        let name = p["name"]?.stringValue ?? "-"
        let isIncome = p["isIncome"]?.boolValue ?? false
        let hidden = p["hidden"]?.boolValue ?? false
        let changes = [
            KMRelayDiffChange(label: "カテゴリ名", before: nil, after: name),
            KMRelayDiffChange(label: "区分", before: nil, after: isIncome ? "収入" : "支出"),
            KMRelayDiffChange(label: "表示", before: nil, after: hidden ? "非表示" : "表示")
        ]
        return KMRelayDiffSummary(
            id: envelope.commandId,
            title: title,
            subtitle: "\(name)（\(isIncome ? "収入" : "支出")）",
            isDestructive: false,
            changes: changes,
            splits: [],
            duplicateWarning: nil,
            notes: []
        )
    }

    private static func buildCategoryRename(
        envelope: KMRelayCommandEnvelope,
        title: String,
        categoryNameById: [String: String]
    ) -> KMRelayDiffSummary {
        let p = envelope.payload
        let categoryId = p["categoryId"]?.stringValue ?? ""
        let newName = p["newName"]?.stringValue ?? "-"
        let oldName = categoryNameById[categoryId] ?? categoryId
        return KMRelayDiffSummary(
            id: envelope.commandId,
            title: title,
            subtitle: "\(oldName) → \(newName)",
            isDestructive: false,
            changes: [KMRelayDiffChange(label: "カテゴリ名", before: oldName, after: newName)],
            splits: [],
            duplicateWarning: nil,
            notes: []
        )
    }

    private static func buildAccountAdd(envelope: KMRelayCommandEnvelope, title: String) -> KMRelayDiffSummary {
        let p = envelope.payload
        let name = p["name"]?.stringValue ?? "-"
        let offBudget = p["offBudget"]?.boolValue ?? false
        let initialBalance = p["initialBalanceYen"]?.intValue ?? 0
        let changes = [
            KMRelayDiffChange(label: "口座名", before: nil, after: name),
            KMRelayDiffChange(label: "予算区分", before: nil, after: offBudget ? "予算外" : "予算内"),
            KMRelayDiffChange(label: "初期残高", before: nil, after: formatYen(initialBalance))
        ]
        return KMRelayDiffSummary(
            id: envelope.commandId,
            title: title,
            subtitle: "\(name)（初期残高 \(formatYen(initialBalance))）",
            isDestructive: false,
            changes: changes,
            splits: [],
            duplicateWarning: nil,
            notes: []
        )
    }

    private static func buildBudgetSet(
        envelope: KMRelayCommandEnvelope,
        title: String,
        categoryNameById: [String: String],
        budgetSettings: KMMonthlyBudgetSettings?
    ) -> KMRelayDiffSummary {
        let p = envelope.payload
        let month = p["month"]?.stringValue ?? "-"
        let categoryId = p["categoryId"]?.stringValue ?? ""
        let amount = p["amountYen"]?.intValue
        let catName = categoryNameById[categoryId] ?? categoryId

        let beforeAmount: Int? = {
            guard let budgetSettings, let ym = try? KMYearMonth(month) else { return nil }
            return try? budgetSettings.effectiveMonthlyBudget(yearMonth: ym, categoryId: categoryId, nativeBudgetYen: 0)
        }()

        let changes = [
            KMRelayDiffChange(label: "対象月", before: nil, after: month),
            KMRelayDiffChange(label: "カテゴリ", before: nil, after: catName),
            KMRelayDiffChange(
                label: "予算額",
                before: beforeAmount.map(formatYen) ?? "未設定",
                after: amount.map(formatYen) ?? "-"
            )
        ]
        return KMRelayDiffSummary(
            id: envelope.commandId,
            title: title,
            subtitle: "\(month) ・ \(catName) → \(amount.map(formatYen) ?? "-")",
            isDestructive: false,
            changes: changes,
            splits: [],
            duplicateWarning: nil,
            notes: []
        )
    }

    // MARK: - Formatting Helpers

    private static func existingSplitRows(
        _ splits: [KMTransactionSplit]?,
        categoryNameById: [String: String]
    ) -> [KMRelayDiffSplitRow] {
        guard let splits, !splits.isEmpty else { return [] }
        return splits.enumerated().map { index, split in
            let catLabel = split.categoryId.map { categoryNameById[$0] ?? $0 } ?? "未分類"
            let detailParts = [split.payeeName, split.memo].compactMap { $0 }.filter { !$0.isEmpty }
            return KMRelayDiffSplitRow(
                id: "split-\(index)-\(split.id)",
                categoryLabel: catLabel,
                amountLabel: formatYen(abs(split.amountYen)),
                memo: detailParts.isEmpty ? nil : detailParts.joined(separator: " / ")
            )
        }
    }

    private static func parseSplitRows(
        _ rawSplits: [KMRelayJSONValue]?,
        categoryNameById: [String: String]
    ) -> [KMRelayDiffSplitRow] {
        guard let rawSplits else { return [] }
        return rawSplits.enumerated().compactMap { index, element in
            guard let dict = element.objectValue else { return nil }
            let amount = dict["amountYen"]?.intValue ?? 0
            let catId = dict["categoryId"]?.stringValue
            let catLabel = catId.map { categoryNameById[$0] ?? $0 } ?? "未分類"
            let detailParts = [dict["payeeName"]?.stringValue, dict["memo"]?.stringValue]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
            return KMRelayDiffSplitRow(
                id: "split-\(index)-\(catLabel)-\(amount)",
                categoryLabel: catLabel,
                amountLabel: formatYen(amount),
                memo: detailParts.isEmpty ? nil : detailParts.joined(separator: " / ")
            )
        }
    }

    private static func typeLabel(_ type: String) -> String {
        switch type {
        case "expense": return "支出"
        case "income": return "収入"
        case "transfer": return "振替"
        default: return type
        }
    }

    static func formatYen(_ amount: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "ja_JP")
        let formatted = formatter.string(from: NSNumber(value: amount)) ?? String(amount)
        return "¥\(formatted)"
    }
}

// MARK: - Single Source of Truth Planner for transaction.update (DiffBuilder & CommandApplier)

struct KMRelayTransactionUpdatePlan: Equatable, Sendable {
    let before: KMTransaction
    let after: KMTransaction
    let peerBefore: KMTransaction?
    let peerAfter: KMTransaction?
    let changes: [KMRelayDiffChange]
    let notes: [String]
}

enum KMRelayTransactionUpdatePlanner {
    static let mutableKeys: Set<String> = [
        "date", "amountYen", "accountId", "transferAccountId",
        "categoryId", "payeeName", "memo", "excludedFromSpending", "splits",
    ]

    static func plan(
        envelope: KMRelayCommandEnvelope,
        accounts: [KMAccount],
        categories: [KMCategory],
        existingTransactions: [KMTransaction],
        now: Date = Date(),
        requireOptimisticLock: Bool = true
    ) -> Result<KMRelayTransactionUpdatePlan, KMRelayErrorObject> {
        if requireOptimisticLock {
            guard let baseUpdatedAt = envelope.baseUpdatedAt, !baseUpdatedAt.isEmpty else {
                return .failure(KMRelayErrorObject(
                    code: .INVALID_ARGUMENT,
                    message: "transaction.update では baseUpdatedAt が必須です。"
                ))
            }
        }

        let p = envelope.payload
        guard let txId = p["id"]?.stringValue, !txId.isEmpty else {
            return .failure(KMRelayErrorObject(
                code: .INVALID_ARGUMENT,
                message: "更新対象の取引 id を指定してください。"
            ))
        }
        if p["type"] != nil {
            return .failure(KMRelayErrorObject(
                code: .INVALID_ARGUMENT,
                message: "取引種別（type）は変更できません。"
            ))
        }
        guard p.keys.contains(where: { mutableKeys.contains($0) }) else {
            return .failure(KMRelayErrorObject(
                code: .INVALID_ARGUMENT,
                message: "変更対象フィールドを1つ以上指定してください。"
            ))
        }

        guard let existing = existingTransactions.first(where: { $0.id == txId }) else {
            return .failure(KMRelayErrorObject(
                code: .NOT_FOUND,
                message: "指定された取引（\(txId)）が見つかりません。"
            ))
        }

        if requireOptimisticLock, let baseUpdatedAt = envelope.baseUpdatedAt {
            guard matchesOptimisticLock(current: existing.updatedAt, expected: baseUpdatedAt) else {
                return .failure(KMRelayErrorObject(
                    code: .CONFLICT,
                    message: "取引が他の操作で更新されています（baseUpdatedAt 不一致）。"
                ))
            }
        }

        let accountById = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let categoryById = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })

        var target = existing
        var changes: [KMRelayDiffChange] = []
        var notes: [String] = []

        let isExistingSplit = existing.isSplit == true || !(existing.splits ?? []).isEmpty
        let hasReconciledLock = existing.reconciled == true
            || (existing.splits ?? []).contains { $0.reconciled == true }
        // Relay/CLI・手動入力・手動振替の取引は構造変更を許可し、それ以外の `kakeimatch:` プレフィックス
        // （レシート `kakeimatch:<receiptId>` / `kakeimatch:receipt:`、明細・給与・定期等）は保護を維持する
        let isReceiptLinked: Bool = {
            guard let importedId = existing.importedId, importedId.hasPrefix("kakeimatch:") else {
                return false
            }
            let editablePrefixes = [
                "kakeimatch:cli:",
                "kakeimatch:manual:",
                "kakeimatch:transfer:",
            ]
            return !editablePrefixes.contains { importedId.hasPrefix($0) }
        }()

        var peerBefore: KMTransaction?
        var peerAfter: KMTransaction?
        if existing.kind == .transfer {
            guard let peerId = existing.transferId,
                  let peer = existingTransactions.first(where: { $0.id == peerId }),
                  peer.kind == .transfer,
                  peer.transferId == existing.id,
                  peer.accountId != existing.accountId,
                  peer.transferAccountId == existing.accountId,
                  peer.amountYen == -existing.amountYen,
                  peer.date == existing.date,
                  existing.isSplit != true,
                  peer.isSplit != true
            else {
                return .failure(KMRelayErrorObject(
                    code: .CONFLICT,
                    message: "振替ペアの整合性が崩れているため更新できません。"
                ))
            }
            peerBefore = peer
            peerAfter = peer
        }

        if existing.kind == .transfer {
            if p["categoryId"] != nil {
                return .failure(KMRelayErrorObject(
                    code: .INVALID_ARGUMENT,
                    message: "振替取引（transfer）では categoryId を指定できません。"
                ))
            }
            if p["payeeName"] != nil {
                return .failure(KMRelayErrorObject(
                    code: .INVALID_ARGUMENT,
                    message: "振替取引（transfer）では payeeName を直接変更できません。"
                ))
            }
            if p["splits"] != nil {
                return .failure(KMRelayErrorObject(
                    code: .INVALID_ARGUMENT,
                    message: "振替取引（transfer）では splits を指定できません。"
                ))
            }
        } else if p["transferAccountId"] != nil {
            return .failure(KMRelayErrorObject(
                code: .INVALID_ARGUMENT,
                message: "通常取引では transferAccountId を指定できません。"
            ))
        }

        let requestsStructuralChange = p["amountYen"] != nil || p["categoryId"] != nil || p["splits"] != nil
        if requestsStructuralChange && (hasReconciledLock || isReceiptLinked) {
            return .failure(KMRelayErrorObject(
                code: .CONFLICT,
                message: "照合済みまたはレシート紐付きの取引は金額・カテゴリ・分割を変更できません。"
            ))
        }

        if let rawDate = p["date"] {
            guard let s = rawDate.stringValue, let d = try? KMDate(s) else {
                return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "date が不正です。"))
            }
            target.date = d
            changes.append(KMRelayDiffChange(label: "日付", before: existing.date.rawValue, after: d.rawValue))
        }

        if let rawAmount = p["amountYen"] {
            guard let amt = rawAmount.intValue, amt >= 1, (try? KMYen.checked(amt)) != nil else {
                return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "amountYen は 1 以上の整数で指定してください。"))
            }
            let signedAmount: Int
            switch target.kind {
            case .income:
                signedAmount = amt
            case .expense:
                signedAmount = -amt
            case .transfer:
                signedAmount = existing.amountYen >= 0 ? amt : -amt
            }
            target.amountYen = signedAmount
            changes.append(KMRelayDiffChange(
                label: "金額",
                before: KMRelayDiffBuilder.formatYen(abs(existing.amountYen)),
                after: KMRelayDiffBuilder.formatYen(amt)
            ))
        }

        var resolvedAccountId = existing.accountId
        if let rawAcc = p["accountId"] {
            guard let accId = rawAcc.stringValue, !accId.isEmpty else {
                return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "accountId が不正です。"))
            }
            guard let acc = accountById[accId] else {
                return .failure(KMRelayErrorObject(code: .NOT_FOUND, message: "口座が見つかりません。"))
            }
            if acc.closed {
                return .failure(KMRelayErrorObject(code: .CONFLICT, message: "閉鎖済み口座は指定できません。"))
            }
            resolvedAccountId = accId
            target.accountId = accId
            changes.append(KMRelayDiffChange(
                label: "口座",
                before: accountById[existing.accountId]?.name ?? existing.accountId,
                after: acc.name
            ))
        }

        if existing.kind == .transfer {
            var resolvedTransferAccountId = existing.transferAccountId ?? peerBefore?.accountId ?? ""
            if let rawTransferAcc = p["transferAccountId"] {
                guard let transferAccId = rawTransferAcc.stringValue, !transferAccId.isEmpty else {
                    return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "transferAccountId が不正です。"))
                }
                guard let transferAcc = accountById[transferAccId] else {
                    return .failure(KMRelayErrorObject(code: .NOT_FOUND, message: "振替先口座が見つかりません。"))
                }
                if transferAcc.closed {
                    return .failure(KMRelayErrorObject(code: .CONFLICT, message: "閉鎖済み口座を振替先に指定できません。"))
                }
                resolvedTransferAccountId = transferAccId
                changes.append(KMRelayDiffChange(
                    label: "振替先口座",
                    before: existing.transferAccountId.map { accountById[$0]?.name ?? $0 },
                    after: transferAcc.name
                ))
            }
            guard !resolvedTransferAccountId.isEmpty, resolvedAccountId != resolvedTransferAccountId else {
                return .failure(KMRelayErrorObject(
                    code: .INVALID_ARGUMENT,
                    message: "振替元と振替先に同一口座は指定できません。"
                ))
            }
            target.transferAccountId = resolvedTransferAccountId
            if let transferAcc = accountById[resolvedTransferAccountId] {
                target.payeeName = transferAcc.name
            }
            if var peer = peerAfter {
                peer.accountId = resolvedTransferAccountId
                peer.transferAccountId = resolvedAccountId
                if let sourceAcc = accountById[resolvedAccountId] {
                    peer.payeeName = sourceAcc.name
                }
                peerAfter = peer
            }
        }

        if let rawExcluded = p["excludedFromSpending"] {
            guard !rawExcluded.isNull, let boolVal = rawExcluded.boolValue else {
                return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "excludedFromSpending は真偽値で指定してください。"))
            }
            if boolVal && (target.kind == .income || target.kind == .transfer) {
                return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "income / transfer で excludedFromSpending: true は指定できません。"))
            }
            target.excludedFromSpending = boolVal
            changes.append(KMRelayDiffChange(
                label: "支出集計除外",
                before: (existing.excludedFromSpending == true) ? "除外する" : "含める",
                after: boolVal ? "除外する" : "含める"
            ))
        }

        if let rawPayee = p["payeeName"] {
            switch parseOptionalString(rawPayee, maxUTF16: 200, fieldName: "payeeName") {
            case .success(let val):
                target.payeeName = val
                target.payeeId = nil
                changes.append(KMRelayDiffChange(
                    label: "支払先",
                    before: existing.payeeName ?? "なし",
                    after: val ?? "なし"
                ))
            case .failure(let msg):
                return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: msg))
            }
        }

        if let rawMemo = p["memo"] {
            switch parseOptionalString(rawMemo, maxUTF16: 2000, fieldName: "memo") {
            case .success(let val):
                target.memo = val
                changes.append(KMRelayDiffChange(
                    label: "メモ",
                    before: existing.memo ?? "",
                    after: val ?? ""
                ))
            case .failure(let msg):
                return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: msg))
            }
        }

        if let rawCat = p["categoryId"] {
            if rawCat.isNull {
                target.categoryId = nil
                target.categoryName = nil
                changes.append(KMRelayDiffChange(
                    label: "カテゴリ",
                    before: existing.categoryId.map { categoryById[$0]?.name ?? $0 } ?? "なし",
                    after: "なし"
                ))
            } else if let catId = rawCat.stringValue, !catId.isEmpty {
                guard let cat = categoryById[catId] else {
                    return .failure(KMRelayErrorObject(code: .NOT_FOUND, message: "カテゴリが見つかりません。"))
                }
                target.categoryId = catId
                target.categoryName = cat.name
                changes.append(KMRelayDiffChange(
                    label: "カテゴリ",
                    before: existing.categoryId.map { categoryById[$0]?.name ?? $0 } ?? "なし",
                    after: cat.name
                ))
            } else {
                return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "categoryId が不正です。"))
            }
        }

        if let rawSplits = p["splits"] {
            if rawSplits.isNull {
                return .failure(KMRelayErrorObject(
                    code: .INVALID_ARGUMENT,
                    message: "transaction.update で splits に null を指定して分割を消去することはできません。"
                ))
            }
            guard let rawArray = rawSplits.arrayValue else {
                return .failure(KMRelayErrorObject(
                    code: .INVALID_ARGUMENT,
                    message: "splits は配列で指定してください。"
                ))
            }
            if rawArray.isEmpty {
                return .failure(KMRelayErrorObject(
                    code: .INVALID_ARGUMENT,
                    message: "transaction.update で空の splits を指定して分割を消去することはできません。"
                ))
            }
            switch validateSplitsArray(
                rawArray,
                kind: target.kind,
                parentAmountYen: abs(target.amountYen),
                parentCategoryId: target.categoryId,
                categoryById: categoryById
            ) {
            case .success(let newSplits):
                let beforeCount = existing.splits?.count ?? 0
                target.splits = newSplits
                target.isSplit = true
                changes.append(KMRelayDiffChange(
                    label: "分割明細",
                    before: beforeCount > 0 ? "\(beforeCount) 件" : "なし",
                    after: "\(newSplits.count) 件"
                ))
                notes.append("分割明細を \(newSplits.count) 件に更新します。")
            case .failure(let err):
                return .failure(err)
            }
        } else if isExistingSplit {
            if target.categoryId != nil {
                return .failure(KMRelayErrorObject(
                    code: .INVALID_ARGUMENT,
                    message: "分割取引では親の categoryId を設定できません。"
                ))
            }
            let existingSplitTotal = (existing.splits ?? []).reduce(0) { $0 + abs($1.amountYen) }
            if abs(target.amountYen) != existingSplitTotal {
                return .failure(KMRelayErrorObject(
                    code: .INVALID_ARGUMENT,
                    message: "分割取引の金額（\(abs(target.amountYen))円）を変更する場合は、合計が一致する splits も同時に指定してください。"
                ))
            }
        }

        target.updatedAt = now
        if var peer = peerAfter {
            peer.date = target.date
            peer.amountYen = -target.amountYen
            peer.memo = target.memo
            peer.updatedAt = now
            peerAfter = peer
            notes.append("振替のため、対応する入金側／出金側ペア2行を連動して更新します。")
        }

        return .success(KMRelayTransactionUpdatePlan(
            before: existing,
            after: target,
            peerBefore: peerBefore,
            peerAfter: peerAfter,
            changes: changes,
            notes: notes
        ))
    }

    private enum StringParseOutcome {
        case success(String?)
        case failure(String)
    }

    private static func parseOptionalString(_ value: KMRelayJSONValue?, maxUTF16: Int, fieldName: String) -> StringParseOutcome {
        guard let value, !value.isNull else {
            return .success(nil)
        }
        guard let str = value.stringValue else {
            return .failure("\(fieldName) は文字列で指定してください。")
        }
        guard str.utf16.count <= maxUTF16 else {
            return .failure("\(fieldName) は \(maxUTF16) 文字以内で指定してください。")
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(trimmed.isEmpty ? nil : trimmed)
    }

    private static func validateSplitsArray(
        _ rawArray: [KMRelayJSONValue],
        kind: KMTransactionKind,
        parentAmountYen: Int,
        parentCategoryId: String?,
        categoryById: [String: KMCategory]
    ) -> Result<[KMTransactionSplit], KMRelayErrorObject> {
        guard kind == .expense else {
            return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "splits は支出（expense）のみ指定できます。"))
        }
        if parentCategoryId != nil {
            return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "splits 指定時は親の categoryId を指定できません。"))
        }
        guard rawArray.count >= 2 else {
            return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "splits は 2 件以上で指定してください（1 件のみは禁止）。"))
        }
        guard rawArray.count <= 101 else {
            return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "splits の件数上限は 101 件です。"))
        }

        var splits: [KMTransactionSplit] = []
        var total = 0
        for item in rawArray {
            guard let dict = item.objectValue else {
                return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "splits の各要素はオブジェクトで指定してください。"))
            }
            guard let childAmt = dict["amountYen"]?.intValue,
                  childAmt >= 1,
                  let checked = try? KMYen.checked(childAmt),
                  let nextTotal = try? KMYen.add(total, checked)
            else {
                return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "splits の各 amountYen は 1 以上の安全な整数で指定してください。"))
            }
            total = nextTotal

            let childCategoryId: String?
            if let rawCat = dict["categoryId"], !rawCat.isNull {
                guard let catId = rawCat.stringValue, !catId.isEmpty else {
                    return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: "splits の categoryId が不正です。"))
                }
                guard categoryById[catId] != nil else {
                    return .failure(KMRelayErrorObject(code: .NOT_FOUND, message: "splits 内のカテゴリ（\(catId)）が見つかりません。"))
                }
                childCategoryId = catId
            } else {
                childCategoryId = nil
            }

            let childPayee: String?
            switch parseOptionalString(dict["payeeName"], maxUTF16: 200, fieldName: "splits[].payeeName") {
            case .success(let v): childPayee = v
            case .failure(let msg): return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: msg))
            }

            let childMemo: String?
            switch parseOptionalString(dict["memo"], maxUTF16: 2000, fieldName: "splits[].memo") {
            case .success(let v): childMemo = v
            case .failure(let msg): return .failure(KMRelayErrorObject(code: .INVALID_ARGUMENT, message: msg))
            }

            splits.append(KMTransactionSplit(
                id: UUID().uuidString,
                categoryId: childCategoryId,
                amountYen: -checked,
                memo: childMemo,
                payeeName: childPayee
            ))
        }

        guard total == parentAmountYen else {
            return .failure(KMRelayErrorObject(
                code: .INVALID_ARGUMENT,
                message: "splits の金額合計（\(total)円）が親取引の金額（\(parentAmountYen)円）と一致しません。"
            ))
        }

        return .success(splits)
    }

    private static func matchesOptimisticLock(current: Date?, expected: String) -> Bool {
        guard let expectedDate = parseISO8601(expected) else { return false }
        guard let current else { return false }
        return abs(current.timeIntervalSince(expectedDate)) < 1.0
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }
}
