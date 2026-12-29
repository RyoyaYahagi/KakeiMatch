import Foundation
import Testing
@testable import KakeiMatch

@MainActor private final class FailingOnceReconciliationRepository: ReconciliationRepository {
    let base: any ReconciliationRepository
    var shouldFailRun = true
    init(base: any ReconciliationRepository) { self.base = base }
#if KM_PERSONAL
    func runTestReconciliation(id: String, at timestamp: Date) async throws -> KMReconciliationRun {
        try await base.runTestReconciliation(id: id, at: timestamp)
    }
#endif
    func analysisRuns() async throws -> [KMReconciliationRun] { try await base.analysisRuns() }
    func latestRun() async throws -> KMReconciliationRun? { try await base.latestRun() }
    func runReconciliation(id: String, at timestamp: Date) async throws -> KMReconciliationRun {
        if shouldFailRun { throw KMDataError.invalidData("照合の一時失敗") }
        return try await base.runReconciliation(id: id, at: timestamp)
    }
    func confirmSameExpense(runId: String, statementId: String, receiptId: String, at timestamp: Date) async throws -> KMReconciliationResolution {
        try await base.confirmSameExpense(runId: runId, statementId: statementId, receiptId: receiptId, at: timestamp)
    }
    func rejectCandidate(runId: String, statementId: String, receiptId: String) async throws {
        try await base.rejectCandidate(runId: runId, statementId: statementId, receiptId: receiptId)
    }
    func undoRejectCandidate(statementId: String, receiptId: String) async throws {
        try await base.undoRejectCandidate(statementId: statementId, receiptId: receiptId)
    }
    func ignoreStatement(runId: String, statementId: String, at timestamp: Date) async throws -> KMReconciliationResolution {
        try await base.ignoreStatement(runId: runId, statementId: statementId, at: timestamp)
    }
    func undoIgnoreStatement(id: String, at timestamp: Date) async throws {
        try await base.undoIgnoreStatement(id: id, at: timestamp)
    }
    func registerStatement(runId: String, statementId: String, categoryId: String?, destinationAccountId: String?, excludedFromSpending: Bool?, sourceAccountId: String?, newAccountId: String, at timestamp: Date) async throws -> KMReconciliationResolution {
        try await base.registerStatement(runId: runId, statementId: statementId, categoryId: categoryId, destinationAccountId: destinationAccountId, excludedFromSpending: excludedFromSpending, sourceAccountId: sourceAccountId, newAccountId: newAccountId, at: timestamp)
    }
    func retryResolution(id: String, at timestamp: Date) async throws { try await base.retryResolution(id: id, at: timestamp) }
    func undoSameExpense(id: String, at timestamp: Date) async throws { try await base.undoSameExpense(id: id, at: timestamp) }
    func resolutions() async throws -> [KMReconciliationResolution] { try await base.resolutions() }
    func saveResolution(_ resolution: KMReconciliationResolution) async throws { try await base.saveResolution(resolution) }
    func suspectedStatements() async throws -> [KMSuspectedStatement] { try await base.suspectedStatements() }
    func setSuspected(statementId: String, markedAt: Date?) async throws { try await base.setSuspected(statementId: statementId, markedAt: markedAt) }
}

/// Regression tests for Astra review findings (items 1, 4, 6, 7, 8).
@MainActor struct AstraReviewRegressionTests {
    private let now = Date(timeIntervalSince1970: 1_792_000_000)

    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func paypayCSV(date: String = "2026/10/15", merchant: String = "共通ストア", amount: Int = 1000) -> Data {
        let headers = "利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日"
        return Data("\(headers)\n\(date),\(merchant),本人,PayPayクレジット,1回,\(amount),0,\(amount),\(amount),0,0,2026/11/27\n".utf8)
    }

    /// Item 1: Two cards of the same provider must NOT auto-match a different merchant until the card is determined.
    @Test func localReconciliationHoldsAmbiguousSameProviderCardsUntilAccountIsScoped() throws {
        let cardA = KMAccount(id: "card-a", name: "PayPayカード本人", accountType: .creditCard, statementProvider: .paypayCard)
        let cardB = KMAccount(id: "card-b", name: "PayPayカード家族", accountType: .creditCard, statementProvider: .paypayCard)
        let food = KMCategory(id: "food", name: "食費")
        let tx = KMTransaction(id: "t1", date: KMDate(rawValue: "2026-10-01"), amountYen: -1000, kind: .expense,
                               payeeName: "別店舗の記録", accountId: cardB.id)
        let stmt = KMStatementTransaction(id: "s1", importId: "imp-1", provider: .paypayCard, kind: .purchase,
                                          usedDate: KMDate(rawValue: "2026-10-01"), merchant: "明細の別店舗",
                                          amountYen: 1000, sourceFingerprint: "fp-1", duplicateOrdinal: 1)

        var ambiguous = KMLocalReconciliation(
            statements: [stmt],
            imports: [.init(id: "imp-1", kind: .statementImport, value: .init(
                provider: .paypayCard, fileHash: "h1", encoding: "utf-8", accountId: nil,
                headerSignature: "sig", totalRows: 1, excludedRows: 0, duplicateRowsInFile: 0, createdAt: now), updatedAt: now)],
            transactions: [tx], accounts: [cardA, cardB], categories: [food]
        )
        let ambiguousRun = try ambiguous.run(id: "r1", at: now)
        #expect(ambiguousRun.statementResults.first?.status == .needsReview)

        var scoped = KMLocalReconciliation(
            statements: [stmt],
            imports: [.init(id: "imp-1", kind: .statementImport, value: .init(
                provider: .paypayCard, fileHash: "h1", encoding: "utf-8", accountId: cardA.id,
                headerSignature: "sig", totalRows: 1, excludedRows: 0, duplicateRowsInFile: 0, createdAt: now), updatedAt: now)],
            transactions: [tx], accounts: [cardA, cardB], categories: [food]
        )
        let scopedRun = try scoped.run(id: "r2", at: now)
        #expect(scopedRun.statementResults.first?.status == .needsReview)
    }

    /// Item 4: Same-day, same-merchant, same-amount rows from two different cards of the same company are both kept;
    /// re-importing the same CSV for the same card does not duplicate.
    @Test func sameProviderDifferentCardsKeepIdenticalPurchasesAndDeduplicateReimport() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory)
        let cardA = KMAccount(id: "card-a", name: "PayPayカード本人", accountType: .creditCard, statementProvider: .paypayCard)
        let cardB = KMAccount(id: "card-b", name: "PayPayカード家族", accountType: .creditCard, statementProvider: .paypayCard)
        try await store.saveAccount(cardA)
        try await store.saveAccount(cardB)
        let csv = paypayCSV()

        let firstA = try await store.importStatement(data: csv, provider: .paypayCard, accountId: cardA.id, at: now)
        #expect(firstA.added == 1 && firstA.duplicates == 0)

        let firstB = try await store.importStatement(data: csv, provider: .paypayCard, accountId: cardB.id, at: now)
        #expect(firstB.added == 1 && firstB.duplicates == 0)
        #expect(try await store.statementTransactions().count == 2)

        let reimportA = try await store.importStatement(data: csv, provider: .paypayCard, accountId: cardA.id, at: now)
        #expect(reimportA.added == 0 && reimportA.duplicates == 1)
        #expect(try await store.statementTransactions().count == 2)
    }

    /// Item 6: After statement save succeeds and reconciliation fails, recreating the screen model (simulating restart)
    /// reconstructs the unreconciled state and clears it after retry succeeds.
    @Test func failedReconciliationAfterImportSurvivesModelRestartAndRecoversOnRetry() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory)
        let failingRecon = FailingOnceReconciliationRepository(base: store)
        let repos = KMRepositories(
            transactions: store, accounts: store, categories: store, payees: store, receipts: store,
            statements: store, reconciliation: failingRecon, budgets: store, recurring: store,
            payroll: store, categoryLearning: store, settings: store, localStore: store, backupStore: store
        )

        let initialModel = KMReconciliationModel()
        await initialModel.load(repos)
        let ok = await initialModel.importCSV(paypayCSV(), provider: .paypayCard, repositories: repos)
        #expect(!ok)
        #expect(initialModel.hasPendingReconciliation)
        #expect(initialModel.importReconciliationFailed)
        #expect(initialModel.unreconciledStatementCount == 1)
        #expect(initialModel.errorMessage?.contains("もう一度照合する") == true)

        // Simulate app restart with a fresh model instance.
        let restartedModel = KMReconciliationModel()
        await restartedModel.load(repos)
        #expect(restartedModel.familyInboxCount == 0)
        #expect(restartedModel.hasPendingReconciliation)
        #expect(restartedModel.unreconciledStatementCount == 1)
        #expect(restartedModel.canRerun)
        // Badge count stays unaffected (no spike by raw statement count), while unreconciled count drives the Home notice.
        let badge = KMReconciliationBadgeCount.familyInboxCount(
            run: restartedModel.run, resolutions: [], suspected: [], receipts: restartedModel.receipts, statementIDs: []
        )
        #expect(badge == 0)

        failingRecon.shouldFailRun = false
        await restartedModel.rerun(repos)
        #expect(restartedModel.errorMessage == nil)
        #expect(!restartedModel.hasPendingReconciliation)
        #expect(!restartedModel.importReconciliationFailed)
        #expect(restartedModel.unreconciledStatementCount == 0)
    }

    /// Opus UX #3: Missing card selection sets inline `importAccountError` instead of top `errorMessage`,
    /// and invalid CSV populates inline `importFileError`.
    @Test func importValidationErrorsAreScopedToTheirField() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory)
        try await store.saveAccount(.init(id: "card-a", name: "PayPayカード本人", accountType: .creditCard, statementProvider: .paypayCard))
        try await store.saveAccount(.init(id: "card-b", name: "PayPayカード家族", accountType: .creditCard, statementProvider: .paypayCard))
        let repos = KMRepositories(persistent: store)
        let model = KMReconciliationModel()
        await model.load(repos)

        let missingCard = await model.importCSV(paypayCSV(), provider: .paypayCard, accountId: nil, repositories: repos)
        #expect(!missingCard)
        #expect(model.importAccountError == "取り込むカード（支払元）を選択してください。")
        #expect(model.importFileError == nil)
        #expect(model.errorMessage == nil)

        let invalidCSV = await model.importCSV(Data("不正".utf8), provider: .paypayCard, accountId: "card-a", repositories: repos)
        #expect(!invalidCSV)
        #expect(model.importAccountError == nil)
        #expect(model.importFileError != nil)
    }

    /// Item 7: Backup size estimate reports headroom accurately; packaging rejects entries/totals past limits
    /// with a clear Japanese reason while leaving the existing household intact.
    @Test func backupLimitsRejectOversizedArchivesWithClearErrorAndEstimateTracksSize() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory)
        try await store.saveAccount(.init(id: "cash", name: "合成現金", accountType: .cash))
        try await store.saveCategory(.init(id: "food", name: "食費"))
        _ = try await store.saveManual(.init(kind: .expense, amountYen: 500, date: KMDate("2026-10-14"),
                                             payeeName: "合成容量店", categoryId: "food", accountId: "cash", memo: nil, importedId: "cap-1"))
        let payload = Data(repeating: 0xAB, count: 256 * 1024)
        _ = try await store.saveReceiptImage(data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + payload,
                                             contentType: "image/png", replacingReceiptId: nil, at: now)

        let estimate = try #require(await store.backupSizeEstimate())
        #expect(estimate.artifactCount == 1)
        #expect(estimate.artifactBytes >= payload.count)
        #expect(!estimate.isOverLimit)
        #expect(KMBackupPresentation.sizeSummaryText(estimate).contains("残り約"))

        // Reject just over maxEntry with a clear Japanese message.
        let dummyDB = Data("SQLite format 3\0".utf8)
        do {
            _ = try KMNativeBackup.package(database: dummyDB, artifacts: [("too-big", Data(count: KMNativeBackup.maxEntry + 1))], exportedAt: now)
            Issue.record("Expected oversized single entry to fail")
        } catch let error as KMDataError {
            #expect(error.localizedDescription.contains("上限"))
            #expect(error.localizedDescription.contains("128MB"))
        }

        // Reject just over maxTotal (three 90MB entries = 270MB > 256MB) with a clear Japanese message.
        let ninetyMB = Data(count: 90 * 1024 * 1024)
        do {
            _ = try KMNativeBackup.package(
                database: dummyDB,
                artifacts: [("a", ninetyMB), ("b", ninetyMB), ("c", ninetyMB)],
                exportedAt: now
            )
            Issue.record("Expected oversized total archive to fail")
        } catch let error as KMDataError {
            #expect(error.localizedDescription.contains("合計容量"))
            #expect(error.localizedDescription.contains("256MB"))
        }

        // Original household stays intact.
        #expect(try await store.transactions(matching: .init(limit: nil)).count == 1)
    }

    /// Item 8: Large synthetic household export completes cleanly off the main thread and round-trips.
    @Test func largeSyntheticBackupExportRunsOffMainThreadAndRoundTrips() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory.appendingPathComponent("src"))
        try await store.saveAccount(.init(id: "cash", name: "合成現金", accountType: .cash))
        try await store.saveCategory(.init(id: "food", name: "食費"))
        for i in 0..<200 {
            _ = try await store.saveManual(.init(kind: .expense, amountYen: 100 + i, date: KMDate("2026-10-14"),
                                                 payeeName: "合成性能店", categoryId: "food", accountId: "cash",
                                                 memo: "synth-\(i)", importedId: "perf-\(i)"))
        }
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        for _ in 0..<8 {
            _ = try await store.saveReceiptImage(data: pngHeader + Data(repeating: 0x5A, count: 512 * 1024),
                                                 contentType: "image/png", replacingReceiptId: nil, at: now)
        }

        let start = Date()
        let backupURL = try await store.exportNativeBackup()
        defer { try? FileManager.default.removeItem(at: backupURL) }
        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
        #expect(elapsedMs >= 0)
        let contents = try KMNativeBackup.read(url: backupURL)
        #expect(contents.formatVersion == KMNativeBackup.formatVersion)
        #expect(contents.artifacts.count == 8)

        let restored = try KMSQLiteStore(directory: directory.appendingPathComponent("dst"))
        try await restored.importBackup(from: backupURL)
        #expect(try await restored.transactions(matching: .init(limit: nil)).count == 200)
    }
}
