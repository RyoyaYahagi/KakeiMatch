import Foundation
import Testing
@testable import KakeiMatch

struct MasterPresentationTests {
    @Test func accountBalancesFollowPwaLabelsAndGroupingOrder() {
        #expect(KMMasterPresentation.accountBalanceLabel(type: .creditCard, balanceYen: -3_284) == "差引未払額 ¥3,284")
        #expect(KMMasterPresentation.accountBalanceLabel(type: .creditCard, balanceYen: 0) == "差引預り額 ¥0")
        #expect(KMMasterPresentation.accountDetailBalanceLabel(type: .bank, balanceYen: 2_500) == "+¥2,500")
        #expect(KMMasterPresentation.accountTypeOrder == [.creditCard, .bank, .cash, .other])
    }
}

@MainActor struct SettingsModelTests {
    @Test func themeSelectionPersistsToRepositoryAndAppPreference() async throws {
        let repositories = try KMFixtureLoader.load(named: "migration")
        let model = KMSettingsModel()
        let key = KMSettingsPresentation.themePreferenceKey
        let previousValue = UserDefaults.standard.object(forKey: key)
        defer {
            if let previousValue { UserDefaults.standard.set(previousValue, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        await model.load(repositories)
        #expect(model.loaded)
        await model.setTheme(.dark)

        #expect(try await repositories.settings.settings().theme == .dark)
        #expect(UserDefaults.standard.string(forKey: key) == KMThemePreference.dark.rawValue)
        #expect(model.settings.theme == .dark)
        #expect(model.error == nil)
    }

    @Test func receiptMaskingDefaultsToOnAndTheSwitchPersistsToRepository() async throws {
        let repositories = try KMFixtureLoader.load(named: "migration")
        let model = KMSettingsModel()
        await model.load(repositories)
        #expect(model.settings.receiptMaskingEnabled == true)

        await model.setReceiptMaskingEnabled(false)
        #expect(model.settings.receiptMaskingEnabled == false)
        #expect(try await repositories.settings.settings().receiptMaskingEnabled == false)
        #expect(model.receiptMaskingError == nil)

        await model.setReceiptMaskingEnabled(true)
        #expect(try await repositories.settings.settings().receiptMaskingEnabled == true)
    }

    @Test func receiptMaskingWithoutRepositoryKeepsTheValueAndReportsTheError() async {
        let model = KMSettingsModel()
        await model.setReceiptMaskingEnabled(false)
        #expect(model.settings.receiptMaskingEnabled == true)
        #expect(model.receiptMaskingError != nil)
    }
}

#if KM_PERSONAL
@MainActor struct ReconciliationAnalyticsModelTests {
    @Test func testReplayDoesNotRunWhenRecordingIsDisabled() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let suiteName = "km.test.reconciliation.analyticsModel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        KMReconciliationAnalysisRecording.setEnabled(false, defaults: defaults)

        let before = try await repositories.reconciliation.analysisRuns().filter { $0.mode == "test" }.count
        let model = KMReconciliationAnalyticsModel()
        await model.load(repositories)
        await model.testReplay(repositories, defaults: defaults)

        let after = try await repositories.reconciliation.analysisRuns().filter { $0.mode == "test" }.count
        #expect(after == before)
        #expect(model.testRuns.count == before)
        #expect(model.message?.contains("停止中") == true)
    }

    @Test func cardCountsComeFromStoredStatementsAndLedgerRecordsOnLinkedAccounts() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation-history")
        let statements = try await repositories.statements.statementTransactions()
        let accounts = try await repositories.accounts.accounts(includeClosed: true)
        let expenses = try await repositories.transactions.transactions(matching: KMTransactionQuery(kind: .expense, limit: nil))
        let paypayAccountIds = Set(accounts.filter { $0.statementProvider == .paypayCard }.map(\.id))
        #expect(!paypayAccountIds.isEmpty)

        let model = KMReconciliationAnalyticsModel()
        #expect(model.cardCounts == nil)
        await model.load(repositories)
        let counts = try #require(model.cardCounts)

        #expect(counts.map(\.statements).reduce(0, +) == statements.count)
        #expect(counts.map(\.provider) == [.rakutenCard, .paypayCard])
        // Fixture: statements 3 and 6 are on Rakuten, the rest on PayPay; only the PayPay card has a linked account.
        #expect(counts.first { $0.provider == .rakutenCard } == .init(provider: .rakutenCard, statements: 2, ledgerRecords: nil))
        let paypay = try #require(counts.first { $0.provider == .paypayCard })
        #expect(paypay.statements == statements.count - 2)
        #expect(paypay.ledgerRecords == expenses.filter { paypayAccountIds.contains($0.accountId) }.count)
        #expect((paypay.ledgerRecords ?? 0) > 0)
    }
}
#endif
