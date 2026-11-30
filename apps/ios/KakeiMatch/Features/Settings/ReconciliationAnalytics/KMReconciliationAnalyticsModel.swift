// Reconciliation analytics screen model: compiled only into personal builds (Debug, Personal), never into Release. See project.yml KM_PERSONAL.
#if KM_PERSONAL
import Foundation
import Observation

@MainActor @Observable final class KMReconciliationAnalyticsModel {
    var analysisRuns: [KMReconciliationRun] = []
    var testRuns: [KMReconciliationRun] = []
    /// nil until loaded, and stays nil when loading fails, so a failure is never shown as "0 statements".
    var cardCounts: [KMStatementCardCount]?
    var isLoading = true
    var isBusy = false
    var errorMessage: String?
    var message: String?

    @ObservationIgnored private let started = ProcessInfo.processInfo.systemUptime
    private func now(_ repositories: KMRepositories) -> Date {
        repositories.fixtureName == nil ? Date() : repositories.referenceDate.addingTimeInterval(ProcessInfo.processInfo.systemUptime - started)
    }

    func load(_ repositories: KMRepositories?) async {
        guard let repositories else {
            errorMessage = "家計簿を読み込めません。アプリを開き直してください。"
            isLoading = false
            return
        }
        do {
            let allRuns = try await repositories.reconciliation.analysisRuns()
            let statements = try await repositories.statements.statementTransactions()
            let accounts = try await repositories.accounts.accounts(includeClosed: true)
            let transactions = try await repositories.transactions.transactions(matching: KMTransactionQuery(kind: .expense, limit: nil))
            analysisRuns = allRuns.filter { $0.mode != "test" }
            testRuns = allRuns.filter { $0.mode == "test" }
            cardCounts = KMReconciliationAnalytics.cardCounts(statements: statements, accounts: accounts, transactions: transactions)
            errorMessage = nil
        } catch {
            cardCounts = nil
            errorMessage = KMReconciliationModel.errorText(error)
        }
        isLoading = false
    }

    func testReplay(_ repositories: KMRepositories?, defaults: UserDefaults = .standard) async {
        guard KMReconciliationAnalysisRecording.isEnabled(defaults: defaults) else {
            message = "記録が停止中のため、テスト再照合は実行できません。"
            return
        }
        guard let repositories, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let result = try await repositories.reconciliation.runTestReconciliation(id: UUID().uuidString, at: now(repositories))
            testRuns = try await repositories.reconciliation.analysisRuns().filter { $0.mode == "test" }
            message = "テスト再照合しました。明細\(result.statementResults.count)件、候補\(result.candidates.count)件。家計簿は変更していません。"
            errorMessage = nil
        } catch {
            errorMessage = KMReconciliationModel.errorText(error)
        }
    }
}
#endif
