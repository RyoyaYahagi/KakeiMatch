import Foundation
import Testing
@testable import KakeiMatchCore

/// 展開する行の作り方は、ホームのカテゴリ金額（`KMTransactionAggregation.monthly`）と同じ規則。
/// データはすべて合成。
struct HomeCategoryRecordsTests {
    private let month = KMYearMonth(rawValue: "2026-10")

    private func expense(_ id: String, _ date: String, _ amount: Int, category: String?, account: String = "card",
                         excluded: Bool? = nil) -> KMTransaction {
        KMTransaction(id: id, date: KMDate(rawValue: date), amountYen: amount, kind: .expense, payeeName: "合成 \(id)",
                      accountId: account, excludedFromSpending: excluded, categoryId: category)
    }
    /// 分割取引。親の金額は品目の合計（マイナス）。品目の金額が正なら返金品目。
    private func split(_ id: String, _ date: String, _ parts: [(category: String?, amount: Int)],
                       account: String = "card", excluded: Bool? = nil) -> KMTransaction {
        KMTransaction(id: id, date: KMDate(rawValue: date), amountYen: parts.reduce(0) { $0 + $1.amount }, kind: .expense,
                      payeeName: "合成 \(id)", accountId: account, excludedFromSpending: excluded, isSplit: true,
                      splits: parts.enumerated().map { KMTransactionSplit(id: "\(id)-\($0.offset)", categoryId: $0.element.category, amountYen: $0.element.amount) })
    }
    private func make(_ rows: [KMTransaction], _ category: String, offbudget: Set<String> = []) throws -> KMHomeCategoryRecords {
        try KMHomeCategoryRecordsBuilder.make(rows, categoryId: category, month: month, offbudgetAccountIds: offbudget)
    }

    @Test func keepsOnlyTheCategoryNewestFirstAndTiesKeepInputOrder() throws {
        let rows = [
            expense("a", "2026-10-05", -300, category: "food"),
            expense("b", "2026-10-09", -200, category: "daily"),
            expense("c", "2026-10-09", -150, category: "food"),
            expense("d", "2026-10-09", -250, category: "food"),
            expense("e", "2026-10-01", -400, category: "food"),
        ]
        let result = try make(rows, "food")
        #expect(result.rows.map(\.id) == ["c", "d", "a", "e"])
        #expect(result.rows.map(\.contributionYen) == [150, 250, 300, 400])
        #expect(result.rows.allSatisfy { !$0.isSplitPart })
        #expect(result.totalYen == 1_100)
        #expect(try make(rows, "none").rows.isEmpty)
        #expect(try make(rows, "none").totalYen == 0)
    }

    @Test func splitCountsItemsOfTheCategoryOnly() throws {
        let rows = [
            split("mixed", "2026-10-07", [("food", -700), ("daily", -300), ("food", -100)]),
            split("other", "2026-10-08", [("daily", -500)]),
        ]
        let food = try make(rows, "food")
        #expect(food.rows.map(\.id) == ["mixed"])
        #expect(food.rows[0].contributionYen == 800)
        #expect(food.rows[0].isSplitPart)
        #expect(food.totalYen == 800)
        let daily = try make(rows, "daily")
        #expect(daily.rows.map(\.id) == ["other", "mixed"])
        #expect(daily.rows.map(\.contributionYen) == [500, 300])
    }

    @Test func refundItemOfASplitContributesNegativeAmount() throws {
        // 親は -600。品目は食費 -800 と日用品の返金 +200。
        let rows = [split("refund", "2026-10-04", [("food", -800), ("daily", 200)])]
        let daily = try make(rows, "daily")
        #expect(daily.rows.map(\.contributionYen) == [-200])
        #expect(daily.rows[0].isSplitPart)
        #expect(daily.totalYen == -200)
        #expect(try make(rows, "food").totalYen == 800)
    }

    @Test func itemsThatCancelOutInOneCategoryLeaveNoRow() throws {
        let rows = [split("net-zero", "2026-10-04", [("food", -500), ("food", 500), ("daily", -300)])]
        #expect(try make(rows, "food").rows.isEmpty)
        #expect(try make(rows, "daily").totalYen == 300)
    }

    @Test func excludesOffbudgetExcludedTransferIncomeAndOtherMonths() throws {
        let transfer = KMTransaction(id: "transfer", date: KMDate(rawValue: "2026-10-03"), amountYen: -2_000, kind: .transfer,
                                     accountId: "card", categoryId: "food", transferId: "pair")
        let income = KMTransaction(id: "income", date: KMDate(rawValue: "2026-10-03"), amountYen: 900, kind: .income,
                                   accountId: "card", categoryId: "food")
        let rows = [
            expense("kept", "2026-10-10", -100, category: "food"),
            expense("offbudget", "2026-10-10", -200, category: "food", account: "savings"),
            expense("excluded", "2026-10-10", -300, category: "food", excluded: true),
            split("excluded-split", "2026-10-10", [("food", -400)], excluded: true),
            split("offbudget-split", "2026-10-10", [("food", -500)], account: "savings"),
            transfer, income,
        ]
        let result = try make(rows, "food", offbudget: ["savings"])
        #expect(result.rows.map(\.id) == ["kept"])
        #expect(result.totalYen == 100)
        // 集計対象外のフラグが false の支出は数える。
        #expect(try make([expense("flag-false", "2026-10-10", -100, category: "food", excluded: false)], "food").totalYen == 100)
    }

    @Test func monthBoundariesAreInclusiveOfFirstAndLastDayOnly() throws {
        let rows = [
            expense("before", "2026-09-30", -1, category: "food"),
            expense("first", "2026-10-01", -10, category: "food"),
            expense("last", "2026-10-31", -100, category: "food"),
            expense("after", "2026-11-01", -1_000, category: "food"),
        ]
        let result = try make(rows, "food")
        #expect(result.rows.map(\.id) == ["last", "first"])
        #expect(result.totalYen == 110)
    }

    @Test func inconsistentSplitsThrowLikeTheHomeAggregation() {
        let noItems = KMTransaction(id: "no-items", date: KMDate(rawValue: "2026-10-02"), amountYen: -500, kind: .expense,
                                    accountId: "card", isSplit: true, splits: [])
        #expect(throws: (any Error).self) { try make([noItems], "food") }
        var mismatch = split("mismatch", "2026-10-02", [("food", -300), ("daily", -200)])
        mismatch.amountYen = -600
        #expect(throws: (any Error).self) { try make([mismatch], "food") }
    }

    @Test func totalMatchesTheMonthlyCategoryAmountsForEveryCategory() throws {
        let transfer = KMTransaction(id: "transfer", date: KMDate(rawValue: "2026-10-04"), amountYen: -2_000, kind: .transfer,
                                     accountId: "card", transferId: "pair")
        let income = KMTransaction(id: "income", date: KMDate(rawValue: "2026-10-07"), amountYen: 5_000, kind: .income,
                                   accountId: "card", categoryId: "comm")
        let rows = [
            expense("t1", "2026-10-01", -400, category: "food"),
            expense("t2", "2026-10-02", -300, category: "food", account: "off"),
            expense("t3", "2026-10-03", -500, category: "daily", excluded: true),
            transfer,
            split("t5", "2026-10-05", [("food", -700), ("daily", -300)]),
            split("t6", "2026-10-06", [("food", -800), ("daily", 200)]),
            income,
            expense("t8", "2026-10-31", -150, category: "comm"),
            expense("t9", "2026-11-01", -999, category: "comm"),
            expense("t10", "2026-09-30", -111, category: "food"),
            expense("t11", "2026-10-08", -77, category: nil),
        ]
        let categories = [KMCategory(id: "food", name: "食費"), KMCategory(id: "daily", name: "日用品"),
                          KMCategory(id: "comm", name: "通信")]
        let accounts = [KMAccount(id: "card", name: "合成カード"), KMAccount(id: "off", name: "合成予算外", offbudget: true)]
        let summary = try KMTransactionAggregation.monthly(transactions: rows, accounts: accounts, categories: categories, month: month)
        #expect(summary.categories.count == 4)  // 食費・日用品・通信・未分類
        for category in summary.categories {
            guard let id = category.categoryId else { continue }
            let result = try make(rows, id, offbudget: ["off"])
            #expect(result.totalYen == category.amountYen, "\(category.categoryName)")
        }
        #expect(summary.categories.first { $0.categoryId == "food" }?.amountYen == 1_900)
        #expect(summary.categories.first { $0.categoryId == "daily" }?.amountYen == 100)
    }

    @Test func inlineSelectorSeparatesMonthAndKindIndependently() throws {
        let rows = [
            expense("oct-food", "2026-10-01", -250, category: "food"),
            expense("oct-same-kind-other-category", "2026-10-30", -700, category: "daily"),
            expense("sep-food", "2026-09-30", -800, category: "food"),
            KMTransaction(id: "oct-other-kind-same-category", date: KMDate(rawValue: "2026-10-31"),
                          amountYen: 123, kind: .income, accountId: "card", categoryId: "food"),
            KMTransaction(id: "oct-transfer", date: KMDate(rawValue: "2026-10-02"),
                          amountYen: -700, kind: .transfer, accountId: "card", categoryId: "food", transferId: "pair")
        ]
        let expenseSelection = KMHomeCategorySelection(month: month, direction: .expense, categoryID: "food")
        #expect(expenseSelection.query.kind == .expense)
        #expect(expenseSelection.query.startDate == KMDate(rawValue: "2026-10-01"))
        #expect(expenseSelection.query.endDate == KMDate(rawValue: "2026-10-31"))
        #expect(expenseSelection.query.categoryId == "food")
        #expect(expenseSelection.query.limit == nil)
        let expenses = try KMHomeCategoryRecordsBuilder.make(rows, selection: expenseSelection, offbudgetAccountIDs: [])
        #expect(expenses.rows.map(\.id) == ["oct-food"])
        #expect(expenses.totalYen == 250)
        let income = try KMHomeCategoryRecordsBuilder.make(rows,
            selection: .init(month: month, direction: .income, categoryID: "food"), offbudgetAccountIDs: [])
        #expect(income.rows.map(\.id) == ["oct-other-kind-same-category"])
        #expect(income.totalYen == 123)
        let previous = try KMHomeCategoryRecordsBuilder.make(rows,
            selection: .init(month: KMYearMonth(rawValue: "2026-09"), direction: .expense, categoryID: "food"),
            offbudgetAccountIDs: [])
        #expect(previous.rows.map(\.id) == ["sep-food"])
    }

    @Test func inlineUncategorizedOnlyKeepsContributingPartsAndNoWildcardRows() throws {
        let category = KMHomeCategorySelection(month: month, direction: .expense, categoryID: nil)
        let rows = [
            expense("uncategorized", "2026-10-11", -200, category: nil),
            expense("categorized", "2026-10-12", -1_000, category: "food"),
            split("parent-split", "2026-10-13", [(nil, -300), ("food", -500)])
        ]
        // The read may be broad for nil, but its in-place UI projection must not be.
        #expect(category.query.categoryId == nil)
        let result = try KMHomeCategoryRecordsBuilder.make(rows, selection: category, offbudgetAccountIDs: [])
        #expect(result.rows.map(\.id) == ["parent-split", "uncategorized"])
        #expect(result.rows.map(\.contributionYen) == [300, 200])
        #expect(result.totalYen == 500)
    }

    @Test func incomeCategoryRecordsAgreeWithDisplayedTotalsAndKeepCanonicalParentIDs() throws {
        let d = KMDate(rawValue: "2026-10-14")
        let rows: [KMTransaction] = [
            .init(id: "salary", date: d, amountYen: 1_000, kind: .income, accountId: "bank", categoryId: "salary"),
            .init(id: "split-income", date: d, amountYen: 300, kind: .income, accountId: "bank", isSplit: true,
                  splits: [.init(id: "child-salary", categoryId: "salary", amountYen: 200),
                           .init(id: "child-adjustment", categoryId: "salary", amountYen: -20),
                           .init(id: "child-no-category", categoryId: nil, amountYen: 120)]),
            .init(id: "expense-wrong-kind", date: d, amountYen: -500, kind: .expense, accountId: "bank", categoryId: "salary"),
            .init(id: "income-offbudget", date: d, amountYen: 3_000, kind: .income, accountId: "hidden", categoryId: "salary"),
            .init(id: "linked-transfer", date: d, amountYen: 400, kind: .income, accountId: "bank",
                  categoryId: "salary", transferId: "pair")
        ]
        let categories: [KMCategory] = [.init(id: "salary", name: "給与", isIncome: true)]
        let grouped = try KMHomeIncomeCategory.make(transactions: rows, categories: categories,
            offbudgetAccountIDs: ["hidden"], month: month)
        let indexed = Dictionary(uniqueKeysWithValues: grouped.map { ($0.categoryID, $0.amountYen) })
        let salary = try KMHomeCategoryRecordsBuilder.make(rows,
            selection: .init(month: month, direction: .income, categoryID: "salary"), offbudgetAccountIDs: ["hidden"])
        let uncategorized = try KMHomeCategoryRecordsBuilder.make(rows,
            selection: .init(month: month, direction: .income, categoryID: nil), offbudgetAccountIDs: ["hidden"])
        #expect(salary.rows.map(\.id) == ["salary", "split-income"])
        #expect(salary.rows.map(\.contributionYen) == [1_000, 180])
        #expect(salary.rows.last?.transaction.id == "split-income")
        #expect(salary.totalYen == indexed["salary"])
        #expect(uncategorized.rows.map(\.id) == ["split-income"])
        #expect(uncategorized.totalYen == indexed[nil])
    }

    @Test func duplicateReadDoesNotProduceTwoRowsForOneDetailRoute() {
        let row = expense("duplicate", "2026-10-05", -300, category: "food")
        #expect(throws: (any Error).self) { try make([row, row], "food") }
    }
}
