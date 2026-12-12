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
        transactions: [KMTransaction],
        accountNameById: [String: String],
        categoryNameById: [String: String],
        pendingEnvelopes: [KMRelayCommandEnvelope]
    ) -> KMRelayDiffSummary {
        let p = envelope.payload
        let txId = p["id"]?.stringValue ?? ""
        let existing = transactions.first { $0.id == txId }
        var changes: [KMRelayDiffChange] = []

        if let newDate = p["date"]?.stringValue {
            changes.append(KMRelayDiffChange(label: "日付", before: existing?.date.rawValue, after: newDate))
        }
        if let newAmount = p["amountYen"]?.intValue {
            changes.append(KMRelayDiffChange(
                label: "金額",
                before: existing.map { formatYen(abs($0.amountYen)) },
                after: formatYen(newAmount)
            ))
        }
        if let newAccountId = p["accountId"]?.stringValue {
            changes.append(KMRelayDiffChange(
                label: "口座",
                before: existing.map { accountNameById[$0.accountId] ?? $0.accountId },
                after: accountNameById[newAccountId] ?? newAccountId
            ))
        }
        if let newTransferId = p["transferAccountId"]?.stringValue {
            changes.append(KMRelayDiffChange(
                label: "振替先口座",
                before: existing?.transferAccountId.map { accountNameById[$0] ?? $0 },
                after: accountNameById[newTransferId] ?? newTransferId
            ))
        }
        if let catVal = p["categoryId"] {
            let afterLabel = catVal.stringValue.map { categoryNameById[$0] ?? $0 } ?? "なし"
            let beforeLabel = existing?.categoryId.map { categoryNameById[$0] ?? $0 } ?? "なし"
            changes.append(KMRelayDiffChange(label: "カテゴリ", before: beforeLabel, after: afterLabel))
        }
        if let payeeVal = p["payeeName"] {
            changes.append(KMRelayDiffChange(
                label: "支払先",
                before: existing?.payeeName ?? "なし",
                after: payeeVal.stringValue ?? "なし"
            ))
        }
        if let memoVal = p["memo"] {
            changes.append(KMRelayDiffChange(
                label: "メモ",
                before: existing?.memo ?? "",
                after: memoVal.stringValue ?? ""
            ))
        }
        if let excluded = p["excludedFromSpending"]?.boolValue {
            changes.append(KMRelayDiffChange(
                label: "支出集計除外",
                before: (existing?.excludedFromSpending == true) ? "除外する" : "含める",
                after: excluded ? "除外する" : "含める"
            ))
        }

        let splits = parseSplitRows(p["splits"]?.arrayValue, categoryNameById: categoryNameById)

        let effectiveType = existing?.kind.rawValue ?? "expense"
        let effectiveDate = p["date"]?.stringValue ?? existing?.date.rawValue ?? ""
        let effectiveAmount = p["amountYen"]?.intValue ?? existing.map { abs($0.amountYen) } ?? 0
        let effectiveAccount = p["accountId"]?.stringValue ?? existing?.accountId ?? ""
        let effectivePayee = p["payeeName"]?.stringValue ?? existing?.payeeName
        let warning: KMRelayWarningObject? = effectiveAmount > 0 ? detectDuplicateWarning(
            type: effectiveType,
            date: effectiveDate,
            amountYen: effectiveAmount,
            accountId: effectiveAccount,
            payeeName: effectivePayee,
            excludingTransactionId: txId,
            excludingCommandId: envelope.commandId,
            transactions: transactions,
            pendingEnvelopes: pendingEnvelopes
        ) : nil

        let subtitle = existing.map { "\($0.date.rawValue) ・ \(formatYen(abs($0.amountYen))) ・ \($0.payeeName ?? txId)" } ?? "取引 ID: \(txId)"
        return KMRelayDiffSummary(
            id: envelope.commandId,
            title: title,
            subtitle: subtitle,
            isDestructive: false,
            changes: changes,
            splits: splits,
            duplicateWarning: warning,
            notes: []
        )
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
            let memo = dict["memo"]?.stringValue
            return KMRelayDiffSplitRow(
                id: "split-\(index)-\(catLabel)-\(amount)",
                categoryLabel: catLabel,
                amountLabel: formatYen(amount),
                memo: memo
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

    private static func formatYen(_ amount: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "ja_JP")
        let formatted = formatter.string(from: NSNumber(value: amount)) ?? String(amount)
        return "¥\(formatted)"
    }
}
