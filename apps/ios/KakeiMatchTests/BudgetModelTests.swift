import Foundation
import Testing
@testable import KakeiMatch

@MainActor struct BudgetModelTests {
    @Test func validationErrorKeepsSummaryLoadedAndAllowsRetry() async throws {
        let repositories = try KMFixtureLoader.load(named: "empty")
        let model = KMBudgetModel(month: try KMYearMonth("2026-10"), mode: .monthly)
        await model.load(repositories)
        #expect(model.summary != nil)
        #expect(model.error == nil)

        // First save succeeds and marks the model as saved.
        await model.save(total: "50000", breakdown: false, allocations: [:], repositories: repositories)
        #expect(model.error == nil)
        #expect(model.saved)
        #expect(model.summary?.budgetYen == 50_000)

        // Empty total fails validation without discarding the loaded summary or leaving a stale saved banner.
        await model.save(total: "", breakdown: false, allocations: [:], repositories: repositories)
        #expect(model.error != nil)
        #expect(model.summary != nil)
        #expect(!model.saved)

        // Mismatched category breakdown also keeps the summary so the form stays usable.
        await model.save(total: "50000", breakdown: true, allocations: [:], repositories: repositories)
        #expect(model.error != nil)
        #expect(model.summary != nil)
        #expect(!model.saved)

        // Correcting the value and saving again clears the error and persists the new budget.
        await model.save(total: "60000", breakdown: false, allocations: [:], repositories: repositories)
        #expect(model.error == nil)
        #expect(model.saved)
        #expect(model.summary?.budgetYen == 60_000)
    }

    @Test func initialLoadFailureLeavesSummaryNilAndSetsError() async throws {
        let model = KMBudgetModel(month: try KMYearMonth("2026-10"), mode: .default)
        await model.load(nil)
        #expect(!model.isLoading)
        #expect(model.summary == nil)
        #expect(model.error != nil)
    }
}
