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

@MainActor private final class FailingCategoryRepository: CategoryRepository {
    let base: any CategoryRepository
    init(base: any CategoryRepository) { self.base = base }
    func categories(includeHidden: Bool) async throws -> [KMCategory] { try await base.categories(includeHidden: includeHidden) }
    func categoryGroups() async throws -> [KMCategoryGroup] { try await base.categoryGroups() }
    func saveCategory(_ category: KMCategory) async throws { throw KMDataError.invalidData("カテゴリ保存失敗") }
    func deleteCategory(id: String) async throws { try await base.deleteCategory(id: id) }
    func saveCategoryGroup(_ group: KMCategoryGroup) async throws { try await base.saveCategoryGroup(group) }
    func deleteCategoryGroup(id: String) async throws { try await base.deleteCategoryGroup(id: id) }
    func reorderCategoryGroups(ids: [String]) async throws { try await base.reorderCategoryGroups(ids: ids) }
    func reorderCategories(groupId: String, ids: [String]) async throws { try await base.reorderCategories(groupId: groupId, ids: ids) }
}

@MainActor private final class FailingAccountRepository: AccountRepository {
    let base: any AccountRepository
    init(base: any AccountRepository) { self.base = base }
    func accounts(includeClosed: Bool) async throws -> [KMAccount] { try await base.accounts(includeClosed: includeClosed) }
    func accounts(asOf date: KMDate, includeClosed: Bool) async throws -> [KMAccount] { try await base.accounts(asOf: date, includeClosed: includeClosed) }
    func createAccount(_ account: KMAccount, startingBalanceYen: Int, startingDate: KMDate) async throws { try await base.createAccount(account, startingBalanceYen: startingBalanceYen, startingDate: startingDate) }
    func saveAccount(_ account: KMAccount) async throws { throw KMDataError.invalidData("口座保存失敗") }
    func deleteAccount(id: String) async throws { try await base.deleteAccount(id: id) }
}

@MainActor private final class FailingCategoryLearningRepository: CategoryLearningRepository {
    let base: any CategoryLearningRepository
    init(base: any CategoryLearningRepository) { self.base = base }
    func categoryObservations() async throws -> [KMCategoryLearningObservation] { try await base.categoryObservations() }
    func saveCategoryObservation(_ value: KMCategoryLearningObservation) async throws { try await base.saveCategoryObservation(value) }
    func categoryRules() async throws -> [KMCategoryLearningRule] { try await base.categoryRules() }
    func setCategoryRuleOverride(_ value: KMCategoryRuleOverride) async throws { try await base.setCategoryRuleOverride(value) }
    func resetCategoryRuleOverride(targetType: KMCategoryRuleStats.TargetType, normalizedName: String) async throws { throw KMDataError.invalidData("ルール復元失敗") }
    func resetCategoryRuleOverrides() async throws { try await base.resetCategoryRuleOverrides() }
}

@MainActor struct MasterManagementModelTests {
    private func failingRepositories() throws -> KMRepositories {
        let base = try KMFixtureLoader.load(named: "migration")
        return KMRepositories(
            transactions: base.transactions,
            accounts: FailingAccountRepository(base: base.accounts),
            categories: FailingCategoryRepository(base: base.categories),
            payees: base.payees,
            receipts: base.receipts,
            statements: base.statements,
            reconciliation: base.reconciliation,
            budgets: base.budgets,
            recurring: base.recurring,
            payroll: base.payroll,
            categoryLearning: FailingCategoryLearningRepository(base: base.categoryLearning),
            settings: base.settings,
            referenceDate: base.referenceDate
        )
    }

    @Test func saveFailuresSurfaceErrorInsteadOfSwallowing() async throws {
        let repositories = try failingRepositories()
        let model = KMMasterManagementModel()
        await model.load(repositories)
        #expect(model.error == nil)

        let category = try #require(model.categories.first)
        model.message = "前回のメッセージ"
        await model.setHidden(category)
        #expect(model.error?.contains("カテゴリを保存できませんでした") == true)
        #expect(model.message == nil)

        var account = try #require(model.accounts.first)
        account.closed.toggle()
        model.message = "前回のメッセージ"
        await model.saveAccount(account, isNew: false)
        #expect(model.error?.contains("支払元を保存できませんでした") == true)
        #expect(model.message == nil)

        let syntheticRule = KMCategoryLearningRule(
            targetType: .merchant,
            normalizedName: "test",
            categoryId: category.id,
            receipts: 1,
            matchingReceipts: 1,
            agreementPercent: 100,
            enabled: false,
            deleted: true
        )
        model.message = "前回のメッセージ"
        await model.undoDeleteRule(syntheticRule)
        #expect(model.error?.contains("分類ルールの削除を取り消せませんでした") == true)
        #expect(model.message == nil)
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
