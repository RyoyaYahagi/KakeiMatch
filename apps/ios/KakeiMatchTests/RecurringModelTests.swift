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
}
