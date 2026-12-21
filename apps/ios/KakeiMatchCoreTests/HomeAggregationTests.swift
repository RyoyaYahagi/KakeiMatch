import Foundation
import Testing
@testable import KakeiMatchCore

struct HomeAggregationTests {
    @Test func incomeBreakdownKeepsMonthSplitsAndUnclassifiedWithoutOtherKindsOrOffbudget() throws {
        let month = KMYearMonth(rawValue: "2026-10")
        let date = try KMDate("2026-10-14")
        let previous = try KMDate("2026-09-30")
        let values: [KMTransaction] = [
            .init(id: "salary", date: date, amountYen: 1_000, kind: .income, accountId: "cash", categoryId: "salary"),
            .init(id: "mixed", date: date, amountYen: 200, kind: .income, accountId: "cash", isSplit: true,
                  splits: [.init(id: "other", categoryId: "other", amountYen: 150),
                           .init(id: "unclassified", categoryId: nil, amountYen: 50)]),
            .init(id: "transfer", date: date, amountYen: 2_000, kind: .transfer, accountId: "cash"),
            .init(id: "offbudget", date: date, amountYen: 3_000, kind: .income, accountId: "hidden"),
            .init(id: "previous", date: previous, amountYen: 4_000, kind: .income, accountId: "cash"),
            .init(id: "expense", date: date, amountYen: -5_000, kind: .expense, accountId: "cash")
        ]
        let categories: [KMCategory] = [.init(id: "salary", name: "給与", isIncome: true),
                                        .init(id: "other", name: "その他", isIncome: true)]
        let rows = try KMHomeIncomeCategory.make(transactions: values, categories: categories,
            offbudgetAccountIDs: ["hidden"], month: month)
        #expect(rows.map(\.categoryID) == ["salary", "other", nil])
        #expect(rows.map(\.name) == ["給与", "その他", "未分類"])
        #expect(rows.map(\.amountYen) == [1_000, 150, 50])
        #expect(rows.map(\.amountYen).reduce(0, +) == 1_200)
    }

    @Test func oneSnapshotProducesAttentionCategoriesAndDayScale() {
        let month = KMYearMonth(rawValue: "2026-10")
        let summary = KMMonthlySummary(yearMonth: month, incomeYen: 0, expenseYen: 1_000, balanceYen: -1_000,
            categories: [category("食費", 400), category("日用品", 300), category("通信", 150),
                         category("交通", 100), category("調整", -50)])
        let budget = KMMonthlyBudgetSummary(yearMonth: month, categories: [], budgetYen: 80_000, spentYen: 24_730,
            remainingYen: 55_270, usageRatio: nil, budgetConfigured: true, overallBudgetConfigured: true,
            breakdownEnabled: false)
        let run = KMReconciliationRun(runId: "run", createdAt: .distantPast, completedAt: .distantPast,
            inputFingerprint: nil, ruleVersion: "test",
            candidates: [], statementResults: [
                .init(statementTransactionId: "review", status: .needsReview, matchedReceiptId: nil, reasonCodes: []),
                .init(statementTransactionId: "matched", status: .matched, matchedReceiptId: nil, reasonCodes: [])
            ], receiptResults: [])

        let dashboard = KMHomeAggregation.make(
            snapshot: .init(summary: summary, budget: budget, monthRecords: [], monthRecordCount: 0),
            run: run, resolutions: [], suspected: [],
            statements: [statement("review"), statement("matched")],
            today: KMDate(rawValue: "2026-10-14"))

        #expect(dashboard.snapshot.summary == summary)
        #expect(dashboard.attention.count == 1)
        #expect(!dashboard.attention.showsImportHint)
        #expect(dashboard.attention.items.map(\.merchant) == ["review"])
        #expect(dashboard.attention.items.map(\.severity) == [.warning])
        #expect(dashboard.attention.items.first?.statementDate == KMDate(rawValue: "2026-10-14"))
        #expect(dashboard.categorySlices.map(\.categoryId) == ["食費", "日用品", "通信", nil])
        #expect(dashboard.categorySlices.map(\.name) == ["食費", "日用品", "通信", "その他"])
        #expect(dashboard.categorySlices.map(\.percentage) == ["40.0%", "30.0%", "15.0%", "10.0%"])
        #expect(dashboard.categoryRows.map(\.categoryId) == ["食費", "日用品", "通信", "交通", "調整"])
        #expect(dashboard.categoryRows.map(\.name) == ["食費", "日用品", "通信", "交通", "調整"])
        #expect(dashboard.categoryRows.map(\.percentage) == ["40.0%", "30.0%", "15.0%", "10.0%", "-5.0%"])
        #expect(dashboard.budgetScale.dayCount == 31)
        #expect(dashboard.budgetScale.filledDayCount == 10)
        #expect(dashboard.budgetScale.elapsedDayCount == 14)
        #expect(dashboard.budgetScale.paceDifferenceYen == -11_399)
        #expect(!dashboard.budgetScale.isOverBudget)
    }

    @Test func noRunKeepsImportHintAndEmptyAttention() {
        let month = KMYearMonth(rawValue: "2026-10")
        let summary = KMMonthlySummary(yearMonth: month, incomeYen: 0, expenseYen: 0, balanceYen: 0, categories: [])
        let budget = KMMonthlyBudgetSummary(yearMonth: month, categories: [], budgetYen: 0, spentYen: 0,
            remainingYen: 0, usageRatio: nil, budgetConfigured: false, overallBudgetConfigured: false,
            breakdownEnabled: false)
        let dashboard = KMHomeAggregation.make(
            snapshot: .init(summary: summary, budget: budget, monthRecords: [], monthRecordCount: 0),
            run: nil, resolutions: [], suspected: [], statements: [],
            today: KMDate(rawValue: "2026-10-14"))
        #expect(dashboard.attention == .init(count: 0, showsImportHint: true, items: []))
        #expect(dashboard.categorySlices.isEmpty)
        #expect(dashboard.categoryRows.isEmpty)
        #expect(dashboard.budgetScale.elapsedDayCount == 14)
    }

    @Test func missingStatementDateUsesOnlyAStoredSnapshotAndDoesNotInventADate() {
        let snapshotDay = KMDate(rawValue: "2026-09-30")
        let run = KMReconciliationRun(runId: "run", createdAt: .distantPast, completedAt: .distantPast,
            inputFingerprint: nil, ruleVersion: "test", candidates: [], statementResults: [], receiptResults: [])
        let withSnapshot = KMReconciliationResolution(id: "saved", runId: "run", statementId: "missing-saved",
            resolution: .sameExpense, source: .user, statementAmountYen: 100, status: .failed,
            statementSnapshot: .init(usedDate: snapshotDay, merchant: "合成店舗", kind: .purchase),
            createdAt: .distantPast, updatedAt: .distantPast)
        let withoutSnapshot = KMReconciliationResolution(id: "unknown", runId: "run", statementId: "missing-unknown",
            resolution: .sameExpense, source: .user, statementAmountYen: 100, status: .failed,
            createdAt: .distantPast, updatedAt: .distantPast)
        let result = KMHomeAttention.make(run: run, resolutions: [withSnapshot, withoutSnapshot],
            suspected: [], statements: [])
        #expect(result.items.count == 2)
        #expect(result.items.first?.statementDate == snapshotDay)
        #expect(result.items.last?.statementDate == nil)
    }

    private func category(_ name: String, _ yen: Int) -> KMMonthlyCategory {
        .init(categoryId: name, categoryName: name, amountYen: yen)
    }

    private func statement(_ id: String) -> KMStatementTransaction {
        .init(id: id, importId: "import", provider: .paypayCard, kind: .purchase,
              usedDate: KMDate(rawValue: "2026-10-14"), merchant: id, amountYen: 100,
              sourceFingerprint: id, duplicateOrdinal: 0)
    }
}
