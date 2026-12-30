import Foundation

struct KMBackupGenerationSummary: Identifiable, Equatable, Sendable {
    enum Role: String, Sendable {
        case current, previous, older
    }
    var id: UUID
    var role: Role
    var lastUpdatedAt: Date?
    var transactionCount: Int
    var receiptCount: Int
}

struct KMBackupSizeEstimate: Equatable, Sendable {
    var databaseBytes: Int
    var artifactBytes: Int
    var artifactCount: Int
    var estimatedTotalBytes: Int
    var largestEntryBytes: Int
    var maxEntryBytes: Int = KMNativeBackup.maxEntry
    var maxTotalBytes: Int = KMNativeBackup.maxTotal
    var maxEntries: Int = KMNativeBackup.maxEntries

    var entryCount: Int { 1 + artifactCount }
    var remainingBytes: Int { max(0, maxTotalBytes - estimatedTotalBytes) }
    var isOverLimit: Bool {
        estimatedTotalBytes > maxTotalBytes
            || largestEntryBytes > maxEntryBytes
            || entryCount > maxEntries
    }
}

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
    /// A household older than the previous one is still retained and can be brought back.
    var hasOlderProfile: Bool { get }
    func exportNativeBackup() async throws -> URL
    func importBackup(from url: URL) async throws
    func returnToPreviousProfile() async throws
    func returnToOlderProfile() async throws
    func originalArtifact(id: String) throws -> Data?
    func detectReconciledImportImpact() async -> KMReconciledImportImpact?
    func backupSizeEstimate() async -> KMBackupSizeEstimate?
    func backupGenerations() async -> [KMBackupGenerationSummary]
    func switchToProfile(id: UUID) async throws
}

/// Only `KMSQLiteStore` retains more than one earlier household. The SwiftData store is a legacy path with a single
/// previous slot, so it reports nothing older instead of pretending to restore it.
extension KMHouseholdBackupStore {
    var hasOlderProfile: Bool { false }
    func returnToOlderProfile() async throws {
        throw KMDataError.notFound("さらに前の家計簿がありません。")
    }
    func backupSizeEstimate() async -> KMBackupSizeEstimate? { nil }
    func backupGenerations() async -> [KMBackupGenerationSummary] { [] }
    func switchToProfile(id: UUID) async throws {
        throw KMDataError.notFound("指定した家計簿が見つかりません。")
    }
}
