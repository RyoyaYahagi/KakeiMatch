import SwiftUI

/// The only app composition root. Every protocol points at the same household/profile.
/// Re-read after awaited mutations; repository values are snapshots, not live SwiftUI bindings.
@MainActor final class KMRepositories {
    let transactions: any TransactionRepository
    let accounts: any AccountRepository
    let categories: any CategoryRepository
    let payees: any PayeeRepository
    let receipts: any ReceiptRepository
    let statements: any StatementRepository
    let reconciliation: any ReconciliationRepository
    let budgets: any BudgetRepository
    let recurring: any RecurringRepository
    let payroll: any PayrollRepository
    let categoryLearning: any CategoryLearningRepository
    let settings: any SettingsRepository
    /// Fixed reference instant for UI fixtures; production screens should read `currentDate`.
    let referenceDate: Date
    let fixtureName: String?
    /// Legacy SQLite store handle preserved for backwards compatibility with existing callers/tests.
    let localStore: KMSQLiteStore?
    /// Backend-agnostic backup/sync coordinator handle (`KMSQLiteStore` or `KMSwiftDataStore`).
    let backupStore: (any KMHouseholdBackupStore)?
    private let clock: () -> Date

    /// Live current instant in production so day/month rollovers stay accurate, or `referenceDate` in fixture runs.
    var currentDate: Date { fixtureName != nil ? referenceDate : clock() }

    init(transactions: any TransactionRepository, accounts: any AccountRepository, categories: any CategoryRepository,
         payees: any PayeeRepository, receipts: any ReceiptRepository, statements: any StatementRepository,
         reconciliation: any ReconciliationRepository, budgets: any BudgetRepository, recurring: any RecurringRepository,
         payroll: any PayrollRepository, categoryLearning: any CategoryLearningRepository, settings: any SettingsRepository,
         referenceDate: Date = Date(), fixtureName: String? = nil, localStore: KMSQLiteStore? = nil,
         backupStore: (any KMHouseholdBackupStore)? = nil, clock: @escaping () -> Date = Date.init) {
        self.transactions = transactions; self.accounts = accounts; self.categories = categories; self.payees = payees
        self.receipts = receipts; self.statements = statements; self.reconciliation = reconciliation
        self.budgets = budgets; self.recurring = recurring; self.payroll = payroll
        self.categoryLearning = categoryLearning; self.settings = settings
        self.referenceDate = referenceDate; self.fixtureName = fixtureName
        self.localStore = localStore
        self.backupStore = backupStore ?? localStore
        self.clock = clock
    }
    convenience init(persistent store: KMSQLiteStore, clock: @escaping () -> Date = Date.init) {
        self.init(transactions: store, accounts: store, categories: store, payees: store, receipts: store, statements: store,
            reconciliation: store, budgets: store, recurring: store, payroll: store, categoryLearning: store, settings: store,
            localStore: store, backupStore: store, clock: clock)
    }
    convenience init(persistent store: KMSwiftDataStore, clock: @escaping () -> Date = Date.init) {
        self.init(transactions: store, accounts: store, categories: store, payees: store, receipts: store, statements: store,
            reconciliation: store, budgets: store, recurring: store, payroll: store, categoryLearning: store, settings: store,
            localStore: nil, backupStore: store, clock: clock)
    }
    convenience init(backupStore store: any KMHouseholdBackupStore, clock: @escaping () -> Date = Date.init) {
        self.init(transactions: store, accounts: store, categories: store, payees: store, receipts: store, statements: store,
            reconciliation: store, budgets: store, recurring: store, payroll: store, categoryLearning: store, settings: store,
            localStore: store as? KMSQLiteStore, backupStore: store, clock: clock)
    }
    convenience init(inMemory store: KMInMemoryStore, referenceDate: Date = Date(), fixtureName: String? = nil,
                     clock: @escaping () -> Date = Date.init) {
        self.init(transactions: store, accounts: store, categories: store, payees: store, receipts: store, statements: store,
            reconciliation: store, budgets: store, recurring: store, payroll: store, categoryLearning: store, settings: store,
            referenceDate: referenceDate, fixtureName: fixtureName, clock: clock)
    }
}

private struct KMRepositoriesKey: EnvironmentKey {
    static let defaultValue: KMRepositories? = nil
}
extension EnvironmentValues {
    /// No implicit sample data: preview/app hosts must explicitly inject a container.
    var repositories: KMRepositories? {
        get { self[KMRepositoriesKey.self] }
        set { self[KMRepositoriesKey.self] = newValue }
    }
}
