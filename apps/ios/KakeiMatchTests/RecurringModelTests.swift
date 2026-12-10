import Foundation
import Testing
@testable import KakeiMatch

@MainActor struct RecurringModelTests {
    private let now = ISO8601DateFormatter().date(from: "2026-10-14T03:30:00Z")!

    private func repositories(accounts: [KMAccount]? = nil) -> KMRepositories {
        let memory = KMInMemoryStore(accounts: accounts ?? [.init(id: "bank", name: "銀行", accountType: .bank)],
                                     categories: [.init(id: "food", name: "食費")])
        let fixed = now
        return KMRepositories(inMemory: memory, clock: { fixed })
    }

    private func save(_ model: KMRecurringModel, _ repo: KMRepositories, name: String = "合成定期", amount: String = "1700",
                      startDate: String = "2026-10-01", posts: Bool = true) async {
        await model.save(name: name, kind: .expense, amount: amount, categoryId: "food", accountId: "bank",
            frequency: .monthly, startDate: startDate, postsTransaction: posts, excludedFromSpending: false,
            editing: nil, repositories: repo)
    }

    @Test func validationFailureAfterASuccessfulSaveDoesNotReportSaved() async {
        let repo = repositories()
        let model = KMRecurringModel()
        await save(model, repo)
        #expect(model.saved)

        await save(model, repo, name: "別の定期", amount: "abc")
        #expect(!model.saved)
        #expect(model.error != nil)
    }

    @Test func autoPostOffSavesTheScheduleWithoutBackfillingPastDates() async throws {
        let repo = repositories()
        let model = KMRecurringModel()
        await save(model, repo, startDate: "2026-08-01", posts: false)
        #expect(model.saved)
        #expect(model.catchUpPrompt == nil)
        #expect(try await repo.recurring.recurringTransactions().count == 1)
        #expect(try await repo.transactions.transactions(matching: .init(limit: nil)).isEmpty)
    }

    @Test func autoPostOnStillGeneratesTodaysOccurrenceOnSave() async throws {
        let repo = repositories()
        let model = KMRecurringModel()
        await save(model, repo, startDate: "2026-10-01", posts: true)
        #expect(model.saved)
        #expect(try await repo.transactions.transactions(matching: .init(limit: nil)).map(\.date) == [KMDate(rawValue: "2026-10-01")])
    }

    @Test func loadShowsWhichScheduleCouldNotBeRegistered() async throws {
        let repo = repositories(accounts: [.init(id: "bank", name: "銀行", accountType: .bank),
                                           .init(id: "old", name: "旧口座", accountType: .bank)])
        let september = ISO8601DateFormatter().date(from: "2026-09-15T03:30:00Z")!
        try await repo.recurring.saveRecurringForCatchUp(.init(id: "broken", name: "閉鎖口座の定期", kind: .expense, amountYen: 1_000,
            categoryId: "food", accountId: "old", frequency: .monthly, startDate: KMDate(rawValue: "2026-10-01"),
            postsTransaction: true, nextDate: nil, completed: false, editable: true), at: september)
        try await repo.accounts.saveAccount(.init(id: "old", name: "旧口座", closed: true, accountType: .bank))

        let model = KMRecurringModel()
        await model.load(repo)
        #expect(model.error?.contains("閉鎖口座の定期") == true)
    }

    @Test func runFailureMessageNamesAtMostThreeSchedules() {
        let failures = (1...5).map { KMRecurringRunResult.Failure(scheduleId: "s\($0)", name: "定期\($0)", message: "x") }
        let message = KMRecurringPresentation.runFailureMessage(failures)
        #expect(message.contains("「定期1」「定期2」「定期3」ほか2件"))
        #expect(!message.contains("定期4"))
    }
}
