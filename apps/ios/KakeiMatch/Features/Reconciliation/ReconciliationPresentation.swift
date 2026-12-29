import Foundation

/// PWA local-ui.ts reviewPage/reconciliationState. Display projections only; all writes stay in Repository.
struct KMReconciliationPresentation {
    struct Candidate: Identifiable {
        var id: String { receiptId }
        var receiptId: String
        var transaction: KMTransaction
        var reason: String
        var sameDate: Bool
        var sameAmount: Bool
        var canConfirm: Bool
    }
    struct Pending: Identifiable {
        var id: String { statement.id }
        var statement: KMStatementTransaction
        var status: KMReconciliationStatementResult.Status
        var candidates: [Candidate]
        var hasCandidates: Bool
        var reason: String
    }
    var pending: [Pending] = []
    var matched: [KMReconciliationResolution] = []
    var ignored: [KMReconciliationResolution] = []
    var failures: [KMReconciliationResolution] = []
    var suspected: [KMSuspectedStatement] = []
    var waiting = 0
    var needsReview: Int { pending.filter { $0.status == .needsReview }.count }
    var unmatched: Int { pending.filter { $0.status == .unmatchedStatement }.count }
    var isClear: Bool { pending.isEmpty && suspected.isEmpty && failures.isEmpty }
    var resultLabel: String {
        "照合の結果：一致 \(matched.count)件 · 要確認 \(needsReview)件 · 記録なし \(unmatched)件 · 不正利用？ \(suspected.count)件 · 明細待ち \(waiting)件"
    }

    static func make(run: KMReconciliationRun?, resolutions: [KMReconciliationResolution],
                     suspected: [KMSuspectedStatement], statements: [KMStatementTransaction],
                     receipts: [KMReceipt], transactions: [String: KMTransaction]) -> Self {
        guard let run else { return Self() }
        let decided = Set(resolutions.map(\.statementId)), flagged = Set(suspected.map(\.statementId))
        let statementsById = Dictionary(statements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let receiptsById = Dictionary(receipts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let candidatesByStatementId = Dictionary(grouping: run.candidates, by: \.statementTransactionId)
        let remaining = run.statementResults.filter {
            $0.status != .matched && !decided.contains($0.statementTransactionId) && !flagged.contains($0.statementTransactionId)
        }.sorted {
            let a = $0.status == .needsReview ? 0 : 1, b = $1.status == .needsReview ? 0 : 1
            return a == b ? $0.statementTransactionId < $1.statementTransactionId : a < b
        }
        let pending: [Pending] = remaining.compactMap { result in
            guard let statement = statementsById[result.statementTransactionId] else { return nil }
            let rawCandidates = candidatesByStatementId[statement.id] ?? []
            let candidates: [Candidate] = rawCandidates.compactMap { candidate in
                let actualId = receiptsById[candidate.receiptId]?.registration.actualTransactionId
                    ?? (candidate.receiptId.hasPrefix("actual:") ? String(candidate.receiptId.dropFirst(7)) : nil)
                guard let actualId, let actual = transactions[actualId], actual.kind == .expense else { return nil }
                let sameDate = actual.date == statement.usedDate, sameAmount = actual.amountYen == -statement.amountYen
                let reason = candidateReason(statement: statement, transaction: actual)
                return Candidate(receiptId: candidate.receiptId, transaction: actual, reason: reason,
                                 sameDate: sameDate, sameAmount: sameAmount, canConfirm: actual.isSplit != true || sameAmount)
            }
            let reason: String
            if statement.kind == .refund { reason = "返金のため自動で処理できません" }
            else if candidates.count > 1 { reason = "候補が\(candidates.count)件あります" }
            else if let candidate = candidates.first { reason = candidate.reason }
            else { reason = result.status == .needsReview ? "内容を確認してください" : "記録が見つかりません" }
            return Pending(statement: statement, status: result.status, candidates: candidates,
                           hasCandidates: !rawCandidates.isEmpty, reason: reason)
        }
        let matched = resolutions.filter { $0.resolution == .sameExpense && $0.status == .applied && $0.undoRequestedAt == nil }
            .enumerated().sorted {
                let a = statementsById[$0.element.statementId]?.usedDate.rawValue ?? isoDay($0.element.createdAt)
                let b = statementsById[$1.element.statementId]?.usedDate.rawValue ?? isoDay($1.element.createdAt)
                return a == b ? $0.offset < $1.offset : a > b
            }.map(\.element)
        return Self(pending: pending, matched: matched,
                    ignored: resolutions.filter { $0.resolution == .ignored && $0.status == .applied },
                    failures: resolutions.filter { $0.status != .applied },
                    suspected: suspected.sorted { $0.markedAt > $1.markedAt },
                    waiting: run.receiptResults.filter { $0.status == .unmatchedReceipt }.count)
    }

    static func candidateReason(statement: KMStatementTransaction, transaction: KMTransaction) -> String {
        let gap = abs(statement.amountYen - abs(transaction.amountYen))
        if gap != 0 { return "金額が\(KMAmountFormatter.yen(gap))違います" }
        let days = abs(KMDate.calendar.dateComponents([.day], from: dayInstant(transaction.date), to: dayInstant(statement.usedDate)).day ?? 0)
        return days == 0 ? "内容を確認してください" : "日付が\(days)日ずれています"
    }
    private static func dayInstant(_ date: KMDate) -> Date {
        let parts = date.rawValue.split(separator: "-").map { Int($0)! }
        return KMDate.calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))!
    }
    static func shortDay(_ date: KMDate) -> String {
        let parts = date.rawValue.split(separator: "-")
        return "\(Int(parts[1])!)/\(Int(parts[2])!)"
    }
    static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = KMDate.calendar; formatter.locale = Locale(identifier: "ja_JP")
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo"); formatter.dateFormat = "M/d HH:mm"
        return formatter.string(from: date)
    }
    static func isoDay(_ date: Date) -> String { KMDate(instant: date).rawValue }

    /// An identical file re-import or an account link update does not change a file's creation date.
    static func lastNewStatementImportDay(_ imports: [KMStatementImport]) -> String? {
        imports.lazy.map(\.createdAt).max().map(isoDay)
    }
    /// Statements saved on device that have neither been evaluated by the latest run nor decided/flagged.
    /// Used to reconstruct pending-reconciliation state after a crash or app restart without schema changes.
    static func unreconciledStatementIds(
        statements: [KMStatementTransaction],
        run: KMReconciliationRun?,
        resolutions: [KMReconciliationResolution],
        suspected: [KMSuspectedStatement]
    ) -> [String] {
        guard !statements.isEmpty else { return [] }
        let excluded = Set(resolutions.map(\.statementId)).union(suspected.map(\.statementId))
        guard let run else {
            return statements.map(\.id).filter { !excluded.contains($0) }
        }
        let processed = Set(run.statementResults.map(\.statementTransactionId))
        return statements.map(\.id).filter { !processed.contains($0) && !excluded.contains($0) }
    }
    static func runFeedback(before: Int, after: Int) -> String {
        after > before ? "照合しました。新しく\(after - before)件が一致しました。" : "照合しました。新しく一致したものはありません。"
    }
    static func importFeedback(_ result: KMStatementImportResult) -> String {
        "\(result.added)件を取り込み、照合しました。重複 \(result.duplicates)件。"
    }
    static func categoryChoices(_ categories: [KMCategory], groups: [KMCategoryGroup]) -> [KMCategory] {
        let words = [["食費", "食料", "食品"], ["外食", "飲食店", "カフェ"], ["日用品", "生活用品"],
                     ["衣服", "衣類", "被服", "美容"], ["交通", "電車", "バス", "ガソリン"], ["医療", "健康", "病院", "薬"],
                     ["家電", "デジタル", "ガジェット"], ["娯楽", "趣味", "レジャー"], ["AI", "ソフトウェア", "アプリ"],
                     ["通信", "携帯", "スマホ", "インターネット"], ["教育", "学習", "教材", "資格"], ["交際", "プレゼント", "贈答"],
                     ["住居", "家賃", "住宅"], ["光熱", "水道", "電気", "ガス"]]
        let hiddenGroupIds = Set(groups.lazy.filter(\.hidden).map(\.id))
        func rank(_ name: String) -> Int { words.firstIndex { $0.contains(where: name.contains) } ?? words.count }
        return categories.enumerated().compactMap { offset, category -> (offset: Int, rank: Int, element: KMCategory)? in
            guard !category.isIncome, !category.hidden else { return nil }
            if let groupId = category.groupId, hiddenGroupIds.contains(groupId) { return nil }
            return (offset: offset, rank: rank(category.name), element: category)
        }.sorted {
            if $0.element.usageCount != $1.element.usageCount { return $0.element.usageCount > $1.element.usageCount }
            return $0.rank == $1.rank ? $0.offset < $1.offset : $0.rank < $1.rank
        }.map(\.element)
    }
    static func suggestedCategory(merchant: String, rules: [KMCategoryLearningRule], categories: [KMCategory]) -> String? {
        rules.first { rule in rule.targetType == .merchant && rule.enabled && !rule.deleted
            && rule.normalizedName == KMCategoryLearningService.normalizeName(merchant)
            && categories.contains(where: { $0.id == rule.categoryId }) }?.categoryId
    }
    /// Open non-cash accounts mapped to the statement's provider. Registering a statement needs an explicit pick
    /// when there are several; one account is used as is.
    static func registrationCandidates(provider: KMStatementProvider, accounts: [KMAccount]) -> [KMAccount] {
        accounts.filter { !$0.closed && $0.accountType != .cash && $0.statementProvider == provider }
    }
    static func canUndo(_ decision: KMReconciliationResolution) -> Bool {
        decision.source == .user && decision.actualSnapshot?.cleared != nil
    }
    static func method(_ decision: KMReconciliationResolution, receipt: KMReceipt?) -> String {
        let changed = receipt?.confirmedValue == nil && decision.source == .user
            && decision.actualSnapshot.map { abs($0.amountYen) != decision.statementAmountYen } == true
        return "判定：\(decision.source == .automatic ? "自動" : "手動")で一致"
            + (changed ? "。記録の金額を\(KMAmountFormatter.yen(decision.statementAmountYen))に合わせました" : "")
    }
}

/// 照合履歴（不正利用？・登録しない・一致）を分ける軸。選択は端末の表示設定に保存する。
enum KMReconciliationHistoryGrouping: String, CaseIterable, Sendable {
    case month, provider
    var label: String {
        switch self {
        case .month: "月ごと"
        case .provider: "カードごと"
        }
    }
}

/// 履歴の1グループ。`id` は軸と値を含む（`month.2026-11` / `provider.rakuten_card`）。
struct KMReconciliationHistoryGroup<Item> {
    let id: String
    let title: String
    let items: [Item]
    var headerLabel: String { "\(title) · \(items.count)件" }
    var accessibilityLabel: String { "\(title)、\(items.count)件" }
}
extension KMReconciliationHistoryGroup: Equatable where Item: Equatable {}
extension KMReconciliationHistoryGroup: Sendable where Item: Sendable {}

/// 履歴の行を軸ごとのグループに振り分ける。View は結果を並べるだけにする。
enum KMReconciliationHistoryGroups {
    /// カードの軸の並び。ダウンロード案内の順に、残高払いの PayPay を最後へ足す。
    static let providerOrder: [KMStatementProvider] = {
        let base = KMStatementDownload.providers + [.paypay]
        return base + KMStatementProvider.allCases.filter { !base.contains($0) }
    }()

    static func groupId(for statement: KMStatementTransaction, by grouping: KMReconciliationHistoryGrouping) -> String {
        switch grouping {
        case .month: "month.\(statement.usedDate.yearMonth.rawValue)"
        case .provider: "provider.\(statement.provider.rawValue)"
        }
    }

    /// 明細が見つからない項目は除く。グループ内の行は渡された順のまま。
    /// 月の軸は新しい月から、カードの軸は `providerOrder` の順に並べ、空のグループは作らない。
    static func make<Item>(_ items: [Item], statement: (Item) -> KMStatementTransaction?,
                           by grouping: KMReconciliationHistoryGrouping) -> [KMReconciliationHistoryGroup<Item>] {
        var buckets: [String: [Item]] = [:]
        var titles: [String: String] = [:]
        for item in items {
            guard let source = statement(item) else { continue }
            let id = groupId(for: source, by: grouping)
            buckets[id, default: []].append(item)
            if titles[id] == nil { titles[id] = title(for: source, by: grouping) }
        }
        let orderedIds: [String]
        switch grouping {
        case .month: orderedIds = buckets.keys.sorted(by: >)
        case .provider: orderedIds = providerOrder.map { "provider.\($0.rawValue)" }.filter { buckets[$0] != nil }
        }
        return orderedIds.compactMap { id in
            guard let rows = buckets[id], let title = titles[id] else { return nil }
            return KMReconciliationHistoryGroup(id: id, title: title, items: rows)
        }
    }

    private static func title(for statement: KMStatementTransaction, by grouping: KMReconciliationHistoryGrouping) -> String {
        switch grouping {
        case .month:
            let month = statement.usedDate.yearMonth
            return "\(month.year)年\(month.month)月"
        case .provider:
            return KMStatementDownload.label(statement.provider)
        }
    }
}

/// Fixed official destinations from PWA statement-download-help.ts. No household data in URLs.
enum KMStatementDownload {
    static let providers: [KMStatementProvider] = [.paypayCard, .smbcCard, .rakutenCard, .aeonCard]
    static func label(_ provider: KMStatementProvider) -> String {
        switch provider {
        case .paypayCard: "PayPayカード"
        case .paypay: "PayPay"
        case .smbcCard: "三井住友カード"
        case .rakutenCard: "楽天カード"
        case .aeonCard: "イオンカード"
        }
    }
    static func support(_ provider: KMStatementProvider) -> URL? {
        switch provider {
        case .smbcCard: URL(string: "https://www.smbc-card.com/mem/info/meisai_inquiry.jsp")
        case .rakutenCard: URL(string: "https://www.rakuten-card.co.jp/security/no-usage-bill/")
        case .paypay, .paypayCard: URL(string: "https://www.paypay-card.co.jp/service/004962.html")
        case .aeonCard: URL(string: "https://www.aeon.co.jp/inquiry/oboenashi/")
        }
    }
    static func help(_ provider: KMStatementProvider) -> (url: URL, note: String) {
        let value: (String, String)
        switch provider {
        case .paypayCard, .paypay:
            value = ("https://www.paypay-card.co.jp/member/statement/top", "対象月を選び、「明細出力」→「CSVをダウンロードする」。")
        case .smbcCard:
            value = ("https://www.smbc-card.com/memapi/jaxrs/meisai/v1", "PCのVpass Web明細で「CSV形式で保存する」を選択してください。")
        case .rakutenCard:
            value = ("https://www.rakuten-card.co.jp/service/e-navi/list/", "CSV取得はPC版楽天e-NAVIのみ対応しています。「ご利用明細」→「明細コピー用 Excel（CSV）」。")
        case .aeonCard:
            value = ("https://www.aeon.co.jp/app/", "暮らしのマネーサイト / AEON Payから請求確定月のCSVを取得できます。")
        }
        return (URL(string: value.0)!, value.1)
    }
}
