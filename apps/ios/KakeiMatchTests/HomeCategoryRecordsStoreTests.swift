import Foundation
import Testing
@testable import KakeiMatch

/// 展開した行の合計は、ホームのカテゴリ金額（`homeDashboard` の `categoryRows`）と一致する。
/// 同じ確認を、インメモリと SQLite の両方のストアで行う。データはすべて合成。
@MainActor struct HomeCategoryRecordsStoreTests {
    private let month = KMYearMonth(rawValue: "2026-10")
    private let today = KMDate(rawValue: "2026-10-14")
    private let timestamp = Date(timeIntervalSince1970: 1_790_000_000)

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func database(_ store: KMSQLiteStore) throws -> KMStoreDatabase {
        try KMStoreDatabase(url: store.directory.appendingPathComponent(try store.profile().current.uuidString)
            .appendingPathComponent("household.sqlite"))
    }

    private func repositories(_ memory: KMInMemoryStore, durable: Bool, directory: URL) throws -> KMRepositories {
        if !durable { return KMRepositories(inMemory: memory, referenceDate: timestamp) }
        let store = try KMSQLiteStore(directory: directory)
        try database(store).save(memory)
        return KMRepositories(persistent: store)
    }

    private func expense(_ id: String, _ date: String, _ amount: Int, category: String?, account: String = "card",
                         excluded: Bool? = nil) -> KMTransaction {
        KMTransaction(id: id, date: KMDate(rawValue: date), amountYen: amount, kind: .expense, payeeName: "合成 \(id)",
                      accountId: account, excludedFromSpending: excluded, categoryId: category, importedId: "synthetic-\(id)")
    }
    private func split(_ id: String, _ date: String, _ parts: [(category: String, amount: Int)]) -> KMTransaction {
        KMTransaction(id: id, date: KMDate(rawValue: date), amountYen: parts.reduce(0) { $0 + $1.amount }, kind: .expense,
                      payeeName: "合成 \(id)", accountId: "card", importedId: "synthetic-\(id)", isSplit: true,
                      splits: parts.enumerated().map { KMTransactionSplit(id: "\(id)-\($0.offset)", categoryId: $0.element.category, amountYen: $0.element.amount) })
    }

    /// 分割・返金品目・予算外の口座・集計対象外・収入・別の月・未分類をまとめた合成データ。
    private func seed() throws -> KMInMemoryStore {
        let memory = KMInMemoryStore(transactions: [
            expense("plain-food", "2026-10-01", -400, category: "food"),
            expense("offbudget-food", "2026-10-02", -300, category: "food", account: "off"),
            expense("excluded-daily", "2026-10-03", -500, category: "daily", excluded: true),
            split("split", "2026-10-05", [("food", -700), ("daily", -300)]),
            split("split-refund", "2026-10-06", [("food", -800), ("daily", 200)]),
            KMTransaction(id: "income", date: KMDate(rawValue: "2026-10-07"), amountYen: 5_000, kind: .income,
                          accountId: "card", categoryId: "comm", importedId: "synthetic-income"),
            expense("last-day", "2026-10-31", -150, category: "comm"),
            expense("next-month", "2026-11-01", -999, category: "comm"),
            expense("previous-month", "2026-09-30", -111, category: "food"),
            expense("uncategorized", "2026-10-08", -77, category: nil),
        ], accounts: [.init(id: "card", name: "合成カード"), .init(id: "off", name: "合成予算外", offbudget: true)],
           categories: [.init(id: "food", name: "食費"), .init(id: "daily", name: "日用品"), .init(id: "comm", name: "通信")])
        memory.monthlySettings = try memory.monthlySettings.applyingDefaultPlan(totalYen: 80_000, breakdownEnabled: false, allocations: [:])
        return memory
    }

    /// 全カテゴリについて、検索結果から作った行の合計がホームの金額と一致する。
    private func expectEveryCategoryMatchesHome(_ repositories: KMRepositories, minimumCategories: Int) async throws {
        let dashboard = try await repositories.transactions.homeDashboard(month: month, today: today)
        let accounts = try await repositories.accounts.accounts(includeClosed: true)
        let offbudget = Set(accounts.filter { $0.offbudget == true }.map(\.id))
        var checked = 0
        for row in dashboard.categoryRows {
            guard let categoryId = row.categoryId else { continue }
            let query = KMTransactionQuery(startDate: month.firstDay, endDate: month.lastDay, categoryId: categoryId, limit: nil)
            let found = try await repositories.transactions.transactions(matching: query)
            let records = try KMHomeCategoryRecordsBuilder.make(found, categoryId: categoryId, month: month, offbudgetAccountIds: offbudget)
            #expect(records.totalYen == row.amountYen, "\(row.name)")
            #expect(records.rows.map(\.contributionYen).reduce(0, +) == row.amountYen, "\(row.name)")
            checked += 1
        }
        #expect(checked >= minimumCategories)
    }

    @Test(arguments: [false, true]) func rulesTotalsMatchHomeAmountsInBothStores(durable: Bool) async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let repo = try repositories(try seed(), durable: durable, directory: dir)
        try await expectEveryCategoryMatchesHome(repo, minimumCategories: 3)
        let dashboard = try await repo.transactions.homeDashboard(month: month, today: today)
        #expect(dashboard.categoryRows.first { $0.categoryId == "food" }?.amountYen == 1_900)
        #expect(dashboard.categoryRows.first { $0.categoryId == "daily" }?.amountYen == 100)
        // 食費の行：分割の2件と通常の1件。予算外・別の月は入らず、新しい順。
        let found = try await repo.transactions.transactions(matching: KMTransactionQuery(
            startDate: month.firstDay, endDate: month.lastDay, categoryId: "food", limit: nil))
        let food = try KMHomeCategoryRecordsBuilder.make(found, categoryId: "food", month: month, offbudgetAccountIds: ["off"])
        #expect(food.rows.map(\.id) == ["split-refund", "split", "plain-food"])
        #expect(food.rows.map(\.isSplitPart) == [true, true, false])
        // 日用品の行：返金品目は負の寄与になる。
        let dailyFound = try await repo.transactions.transactions(matching: KMTransactionQuery(
            startDate: month.firstDay, endDate: month.lastDay, categoryId: "daily", limit: nil))
        let daily = try KMHomeCategoryRecordsBuilder.make(dailyFound, categoryId: "daily", month: month, offbudgetAccountIds: ["off"])
        #expect(daily.rows.map(\.contributionYen) == [-200, 300])
    }

    @Test(arguments: [false, true]) func fixtureTotalsMatchHomeAmountsForEveryCategory(durable: Bool) async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let memory = try KMFixtureLoader.makeStore(try KMFixtureLoader.document(), scenario: .populated)
        let repo = try repositories(memory, durable: durable, directory: dir)
        try await expectEveryCategoryMatchesHome(repo, minimumCategories: 5)
    }
}
