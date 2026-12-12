import Foundation

/// Backend-agnostic persistent household store contract shared by `KMSQLiteStore` and `KMSwiftDataStore`.
/// Abstracts backup export/restore, undo to previous profile, artifact lookup, and reconciled import impact
/// so `KMRepositories` and `KMBackupModel` do not depend on a concrete storage backend.
@MainActor protocol KMHouseholdBackupStore: AnyObject,
    TransactionRepository,
    AccountRepository,
    CategoryRepository,
    PayeeRepository,
    ReceiptRepository,
    StatementRepository,
    ReconciliationRepository,
    BudgetRepository,
    RecurringRepository,
    PayrollRepository,
    CategoryLearningRepository,
    SettingsRepository
{
    var hasPreviousProfile: Bool { get }
    func exportNativeBackup() async throws -> URL
    func importBackup(from url: URL) async throws
    func returnToPreviousProfile() async throws
    func originalArtifact(id: String) throws -> Data?
    func detectReconciledImportImpact() async -> KMReconciledImportImpact?
}
