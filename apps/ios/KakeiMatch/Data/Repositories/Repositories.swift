import Foundation

/// Screen boundaries are MainActor-isolated. Adapters can perform disk/CPU work on another actor.
/// Every operation is async throws, including fixture reads, so views do not rely on synchronous storage.
@MainActor protocol TransactionRepository {
    func transactions(matching query: KMTransactionQuery) async throws -> [KMTransaction]
    func transaction(id: String) async throws -> KMTransaction?
    func transactions(ids: Set<String>) async throws -> [String: KMTransaction]
    func recordDays(matching query: KMTransactionQuery) async throws -> [KMRecordDay]
    func home(month: KMYearMonth) async throws -> KMHomeSnapshot
    /// One read for Home: monthly totals/budget/recent rows plus attention, category slices and day scale.
    func homeDashboard(month: KMYearMonth, today: KMDate) async throws -> KMHomeDashboard
    func saveManual(_ input: KMManualTransactionInput, id: String?) async throws -> KMTransaction
    func saveTransfer(_ input: KMTransferInput, id: String?) async throws -> KMTransaction
    func importExternalTransaction(_ input: KMExternalTransactionInput) async throws -> KMExternalTransactionResult
    /// K5: Relay-dedicated write path accepting nil payeeName/categoryId without empty-string fallback.
    func saveRelayTransactions(_ rows: [KMTransaction], payees: [KMPayee]) async throws -> KMTransaction
    /// Restores soft-deleted relay transactions from the 30-day trash store.
    func restoreRelayTransactions(_ rows: [KMTransaction]) async throws
    func setSpendingExclusion(id: String, excluded: Bool) async throws
    func deleteTransaction(id: String) async throws
    /// Expected rows are the root + peer (splits are nested). Stale snapshots are rejected before deletion.
    func deleteTransaction(id: String, expected: [KMTransaction]?, at timestamp: Date) async throws -> KMTransactionDeletion
    func transactionDeletions() async throws -> [KMTransactionDeletion]
    func undoTransactionDeletion(id: String, at timestamp: Date) async throws
}
// Additive requirements retain source compatibility with screen/test adapters from earlier PRs.
extension TransactionRepository {
    func transactions(ids: Set<String>) async throws -> [String: KMTransaction] {
        var result: [String: KMTransaction] = [:]
        for id in ids {
            if let value = try await transaction(id: id) { result[id] = value }
        }
        return result
    }
    func importExternalTransaction(_ input: KMExternalTransactionInput) async throws -> KMExternalTransactionResult { throw KMDataError.unsupported("外部取引の登録に対応していません。") }
    func saveRelayTransactions(_ rows: [KMTransaction], payees: [KMPayee]) async throws -> KMTransaction {
        throw KMDataError.unsupported("リレー経由の取引登録に対応していません。")
    }
    func restoreRelayTransactions(_ rows: [KMTransaction]) async throws {
        throw KMDataError.unsupported("リレーゴミ箱からの復元に対応していません。")
    }
    func deleteTransaction(id: String, expected: [KMTransaction]?, at timestamp: Date) async throws -> KMTransactionDeletion {
        throw KMDataError.unsupported("この保存先は削除の取り消しに対応していません。")
    }
    func transactionDeletions() async throws -> [KMTransactionDeletion] { throw KMDataError.unsupported("削除履歴を取得できません。") }
    func undoTransactionDeletion(id: String, at timestamp: Date) async throws { throw KMDataError.unsupported("削除を取り消せません。") }
}
extension ReceiptRepository {
    func registerReceipt(id: String, at timestamp: Date) async throws -> KMReceipt { throw KMDataError.unsupported("レシート登録に対応していません。") }
    func editReceipt(id: String, value: KMConfirmedReceipt, expectedUpdatedAt: Date, at timestamp: Date) async throws -> KMReceipt {
        throw KMDataError.unsupported("レシート編集に対応していません。")
    }
    func receiptImageCleanupSummary(at timestamp: Date) async throws -> KMReceiptImageRetentionPolicy.CleanupSummary {
        .init()
    }
    func removeRegisteredReceiptImages(at timestamp: Date) async throws -> KMReceiptImageRetentionPolicy.CleanupResult {
        throw KMDataError.unsupported("レシート写真の整理に対応していません。")
    }
    @discardableResult
    func purgeExpiredReceiptImages(excludingReceiptIds: Set<String>, at timestamp: Date) async throws -> KMReceiptImageRetentionPolicy.CleanupResult {
        .init()
    }
}

@MainActor protocol AccountRepository {
    func accounts(includeClosed: Bool) async throws -> [KMAccount]
    func accounts(asOf date: KMDate, includeClosed: Bool) async throws -> [KMAccount]
    func createAccount(_ account: KMAccount, startingBalanceYen: Int, startingDate: KMDate) async throws
    func adjustBalance(account: KMAccount, to target: Int, on date: KMDate, close: Bool) async throws
    func saveAccount(_ account: KMAccount) async throws
    func deleteAccount(id: String) async throws
}

extension AccountRepository {
    func adjustBalance(account: KMAccount, to target: Int, on date: KMDate, close: Bool) async throws {
        throw KMDataError.invalidData("この保存先では残高を変更できません。")
    }
}

@MainActor protocol CategoryRepository {
    func categories(includeHidden: Bool) async throws -> [KMCategory]
    func categoryGroups() async throws -> [KMCategoryGroup]
    func saveCategory(_ category: KMCategory) async throws
    func deleteCategory(id: String) async throws
    func saveCategoryGroup(_ group: KMCategoryGroup) async throws
    func deleteCategoryGroup(id: String) async throws
    func reorderCategoryGroups(ids: [String]) async throws
    func reorderCategories(groupId: String, ids: [String]) async throws
}

@MainActor protocol PayeeRepository {
    func payees() async throws -> [KMPayee]
}

struct KMReceiptPosting: Sendable {
    let receipt: KMReceipt
    let inserted: KMTransaction?
}

@MainActor protocol ReceiptRepository {
    func postReceipt(id: String, at timestamp: Date) async throws -> KMReceiptPosting
    func receipts() async throws -> [KMReceipt]
    func receipt(id: String) async throws -> KMReceipt?
    /// Draft/confirmed snapshot storage only; this does not extract, classify or post to the ledger.
    func saveReceipt(_ receipt: KMReceipt) async throws
    func receiptImage(blobId: String) async throws -> Data?
    /// Validates the declared content type against the bytes and stores the original image with a
    /// new pending receipt in one commit. A replaced pending receipt loses its image and draft.
    func saveReceiptImage(data: Data, contentType: String, replacingReceiptId: String?, at timestamp: Date) async throws -> KMReceipt
    /// Unfinished editor input, never the confirmed registration value.
    func receiptDraft(receiptId: String) async throws -> KMReceiptDraft?
    func saveReceiptDraft(_ draft: KMReceiptDraft, receiptId: String, at timestamp: Date) async throws
    func deleteReceiptDraft(receiptId: String) async throws
    func deleteReceipt(id: String) async throws
    func registerReceipt(id: String, at timestamp: Date) async throws -> KMReceipt
    func editReceipt(id: String, value: KMConfirmedReceipt, expectedUpdatedAt: Date, at timestamp: Date) async throws -> KMReceipt
    func receiptImageCleanupSummary(at timestamp: Date) async throws -> KMReceiptImageRetentionPolicy.CleanupSummary
    func removeRegisteredReceiptImages(at timestamp: Date) async throws -> KMReceiptImageRetentionPolicy.CleanupResult
    @discardableResult
    func purgeExpiredReceiptImages(excludingReceiptIds: Set<String>, at timestamp: Date) async throws -> KMReceiptImageRetentionPolicy.CleanupResult
}

@MainActor extension ReceiptRepository {
    func postReceipt(id: String, at timestamp: Date) async throws -> KMReceiptPosting {
        KMReceiptPosting(receipt: try await registerReceipt(id: id, at: timestamp), inserted: nil)
    }
    func saveReceiptImage(data: Data, contentType: String, at timestamp: Date) async throws -> KMReceipt {
        try await saveReceiptImage(data: data, contentType: contentType, replacingReceiptId: nil, at: timestamp)
    }
}

@MainActor protocol StatementRepository {
    func statementImports() async throws -> [KMLocalRecord<KMStatementImport>]
    func statementTransactions() async throws -> [KMStatementTransaction]
    func importStatement(data: Data, provider: KMStatementProvider, at timestamp: Date) async throws -> KMStatementImportResult
    func importStatement(data: Data, provider: KMStatementProvider, accountId: String?, at timestamp: Date) async throws -> KMStatementImportResult
    func previewMoneyForward(rows: [KMMoneyForwardRow], mappings: KMMoneyForwardMappings, choices: [String: KMMoneyForwardRecordChoice], at timestamp: Date) async throws -> [KMMoneyForwardPreview]
    func importMoneyForward(id: String, rows: [KMMoneyForwardRow], mappings: KMMoneyForwardMappings, choices: [String: KMMoneyForwardRecordChoice], rememberMappings: Bool, at timestamp: Date) async throws -> KMMoneyForwardBatch
    func moneyForwardHistory() async throws -> [KMMoneyForwardBatch]
    func moneyForwardRules() async throws -> KMMoneyForwardMappings
    func undoMoneyForward(id: String, at timestamp: Date) async throws
}

@MainActor extension StatementRepository {
    func importStatement(data: Data, provider: KMStatementProvider, accountId: String?, at timestamp: Date) async throws -> KMStatementImportResult {
        try await importStatement(data: data, provider: provider, at: timestamp)
    }
    func importMoneyForward(id: String, rows: [KMMoneyForwardRow], mappings: KMMoneyForwardMappings, choices: [String: KMMoneyForwardRecordChoice], at timestamp: Date) async throws -> KMMoneyForwardBatch {
        try await importMoneyForward(id: id, rows: rows, mappings: mappings, choices: choices, rememberMappings: true, at: timestamp)
    }
}

@MainActor protocol ReconciliationRepository {
#if KM_PERSONAL
    func runTestReconciliation(id: String, at timestamp: Date) async throws -> KMReconciliationRun
#endif
    func analysisRuns() async throws -> [KMReconciliationRun]
    func latestRun() async throws -> KMReconciliationRun?
    func runReconciliation(id: String, at timestamp: Date) async throws -> KMReconciliationRun
    func confirmSameExpense(runId: String, statementId: String, receiptId: String, at timestamp: Date) async throws -> KMReconciliationResolution
    func rejectCandidate(runId: String, statementId: String, receiptId: String) async throws
    /// Reverses `rejectCandidate`; the pair is a candidate again from the next run.
    func undoRejectCandidate(statementId: String, receiptId: String) async throws
    func ignoreStatement(runId: String, statementId: String, at timestamp: Date) async throws -> KMReconciliationResolution
    /// Reverses `ignoreStatement` by id: the decision is removed and the statement returns to review.
    func undoIgnoreStatement(id: String, at timestamp: Date) async throws
    func registerStatement(runId: String, statementId: String, categoryId: String?, destinationAccountId: String?, excludedFromSpending: Bool?, sourceAccountId: String?, newAccountId: String, at timestamp: Date) async throws -> KMReconciliationResolution
    func retryResolution(id: String, at timestamp: Date) async throws
    func undoSameExpense(id: String, at timestamp: Date) async throws
    func resolutions() async throws -> [KMReconciliationResolution]
    /// Store a service-produced decision; no matching or ledger mutation belongs in this repository.
    func saveResolution(_ resolution: KMReconciliationResolution) async throws
    func suspectedStatements() async throws -> [KMSuspectedStatement]
    func setSuspected(statementId: String, markedAt: Date?) async throws
}

@MainActor protocol BudgetRepository {
    func budgetSummary(month: KMYearMonth) async throws -> KMMonthlyBudgetSummary
    func budgetSettings() async throws -> KMMonthlyBudgetSettings
    func saveBudgetSettings(_ settings: KMMonthlyBudgetSettings) async throws
}

@MainActor protocol RecurringRepository {
    func recurringTransactions() async throws -> [KMRecurringTransaction]
    func recurringOccurrences(scheduleId: String) async throws -> [KMRecurringProcessedOccurrence]
    func previewRecurringCatchUp(_ value: KMRecurringTransaction, through: KMDate) async throws -> KMRecurringCatchUpPlan
    /// Native catch-up commits generated transactions and consumed dates together.
    func catchUpRecurring(id: String, dates: [KMDate], through: KMDate, at timestamp: Date) async throws
    func saveRecurring(_ value: KMRecurringTransaction) async throws
    func saveRecurring(_ value: KMRecurringTransaction, at timestamp: Date) async throws
    /// Saves a schedule and updates its next date without automatically generating due rows.
    func saveRecurringForCatchUp(_ value: KMRecurringTransaction, at timestamp: Date) async throws
    func deleteRecurring(id: String) async throws
    func recurringGenerations(scheduleId: String) async throws -> [KMRecurringGeneration]
    func undoRecurringGeneration(id: String, dates: [KMDate]?, at timestamp: Date) async throws
    /// Per-schedule failures are reported in the result; they never abort the other schedules.
    @discardableResult
    func runRecurring(through: KMDate, at timestamp: Date) async throws -> KMRecurringRunResult
}

@MainActor protocol PayrollRepository {
    func payrollRecords() async throws -> [KMPayrollRecord]
    func savePayrollRecord(_ record: KMPayrollRecord) async throws
    /// Creates the income and its confirmed payroll snapshot as one local write.
    func registerPayrollRecord(_ record: KMPayrollRecord, income: KMManualTransactionInput) async throws -> KMPayrollRecord
}

@MainActor protocol CategoryLearningRepository {
    func categoryObservations() async throws -> [KMCategoryLearningObservation]
    /// Replaces the receipt's observation only when its confirmation is not older.
    func saveCategoryObservation(_ value: KMCategoryLearningObservation) async throws
    func categoryRules() async throws -> [KMCategoryLearningRule]
    func setCategoryRuleOverride(_ value: KMCategoryRuleOverride) async throws
    func resetCategoryRuleOverride(targetType: KMCategoryRuleStats.TargetType, normalizedName: String) async throws
    func resetCategoryRuleOverrides() async throws
}

@MainActor protocol SettingsRepository {
    func settings() async throws -> KMAppSettings
    func saveSettings(_ settings: KMAppSettings) async throws
}

// TS: src/lib/local-data.ts LocalDataRecord<T>; IDs may live in the envelope, not the value (statement import).
struct KMLocalRecord<Value: Codable & Equatable & Sendable>: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var kind: KMLocalDataKind
    var value: Value
    var updatedAt: Date
}

// TS: src/lib/local-data.ts LocalDataKind. No untyped JSON payload or backup importer is introduced here.
enum KMLocalDataKind: String, Codable, Sendable {
    case payrollRecord = "payroll-record", receiptMetadata = "receipt-metadata", receiptExtraction = "receipt-extraction"
    case categoryState = "category-state", merchantMapping = "merchant-mapping", statementImport = "statement-import"
    case statementTransaction = "statement-transaction", reconciliationRun = "reconciliation-run"
    case reconciliationResult = "reconciliation-result", reconciliationResolution = "reconciliation-resolution"
    case correctionAudit = "correction-audit", accountMetadata = "account-metadata", appSettings = "app-settings"
}
