import Foundation
import Testing
@testable import KakeiMatch

/// CSV needs-review rows can be dismissed, and the dismissal lives in the saved import record.
/// Persistence cases run against both the in-memory and the SQLite adapter.
@MainActor struct StatementReviewDismissTests {
    private let now = ISO8601DateFormatter().date(from: "2026-10-14T03:30:00Z")!
    private let header = "利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日"
    private func temporary() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); return directory
    }
    private func repository(durable: Bool, directory: URL) throws -> KMRepositories {
        durable ? KMRepositories(persistent: try KMSQLiteStore(directory: directory)) : KMRepositories(inMemory: KMInMemoryStore())
    }
    private func reopened(_ repo: KMRepositories, durable: Bool, directory: URL) throws -> KMRepositories {
        durable ? KMRepositories(persistent: try KMSQLiteStore(directory: directory)) : repo
    }
    /// Row 2 is a normal purchase; rows 3 and 4 are installments, which the parser sends to needs-review.
    private func csv(extra: [String] = []) -> Data {
        let lines = [header,
            "2026/10/01,合成ストア,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/10/27",
            "2026/10/02,合成店A,本人,PayPayクレジット,分割払い,1200,0,1200,400,800,0,2026/10/27",
            "2026/10/03,合成店B,本人,PayPayクレジット,分割払い,2400,0,2400,800,1600,0,2026/10/27"] + extra
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }
    private func reviewCount(_ model: KMReconciliationModel) -> Int {
        model.imports.reduce(0) { $0 + ($1.value.needsReviewRows?.count ?? 0) }
    }

    @Test(arguments: [false, true]) func dismissedRowStaysGoneAfterReopenAndLeavesStatementsAlone(durable: Bool) async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        var repo = try repository(durable: durable, directory: directory)
        let first = try await repo.statements.importStatement(data: csv(), provider: .paypayCard, at: now)
        #expect(first.added == 1 && first.needsReviewRows.map(\.rowNumber) == [3, 4])
        let statementsBefore = try await repo.statements.statementTransactions()

        let dismissedAt = now.addingTimeInterval(60)
        try await repo.statements.dismissStatementReviewRows(importId: first.id, rowNumbers: [3], at: dismissedAt)
        repo = try reopened(repo, durable: durable, directory: directory)
        let record = try #require(try await repo.statements.statementImports().first)
        #expect(record.value.needsReviewRows?.map(\.rowNumber) == [4])
        #expect(record.value.dismissedReviewRows == [3])
        #expect(record.updatedAt == dismissedAt)
        #expect(try await repo.statements.statementTransactions() == statementsBefore)
    }

    @Test(arguments: [false, true]) func countFollowsDismissalAndSameFileReimportDoesNotRevive(durable: Bool) async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        var repo = try repository(durable: durable, directory: directory)
        let first = try await repo.statements.importStatement(data: csv(), provider: .paypayCard, at: now)
        let model = KMReconciliationModel()
        await model.load(repo)
        #expect(model.errorMessage == nil && reviewCount(model) == 2)

        await model.dismissReviewRows(importId: first.id, rowNumbers: [3], repositories: repo)
        #expect(model.errorMessage == nil && reviewCount(model) == 1)
        await model.dismissReviewRows(importId: first.id, rowNumbers: [4], repositories: repo)
        #expect(model.errorMessage == nil && reviewCount(model) == 0)

        repo = try reopened(repo, durable: durable, directory: directory)
        let reloaded = KMReconciliationModel()
        await reloaded.load(repo)
        #expect(reloaded.errorMessage == nil && reviewCount(reloaded) == 0)

        let again = try await repo.statements.importStatement(data: csv(), provider: .paypayCard, at: now.addingTimeInterval(120))
        #expect(again.id == first.id && again.added == 0 && again.needsReviewRows.isEmpty)
        let stored = try #require(try await repo.statements.statementImports().first)
        #expect((stored.value.needsReviewRows ?? []).isEmpty && stored.value.dismissedReviewRows == [3, 4])

        // Only the same file is remembered: a file with a different hash is a new import and lists its own rows.
        let changed = try await repo.statements.importStatement(
            data: csv(extra: ["2026/10/04,合成店C,本人,PayPayクレジット,分割払い,3000,0,3000,1000,2000,0,2026/10/27"]),
            provider: .paypayCard, at: now.addingTimeInterval(180))
        #expect(changed.id != first.id && changed.needsReviewRows.map(\.rowNumber) == [3, 4, 5])
    }

    @Test func unknownRowsAreIgnoredAndUnknownImportIsRejected() async throws {
        let store = KMInMemoryStore()
        let first = try await store.importStatement(data: csv(), provider: .paypayCard, at: now)
        try store.dismissStatementReviewRows(importId: first.id, rowNumbers: [99], at: now.addingTimeInterval(60))
        let record = try #require(store.importValues.first)
        #expect(record.value.needsReviewRows?.map(\.rowNumber) == [3, 4] && record.value.dismissedReviewRows == nil)
        #expect(record.updatedAt == now)
        #expect(throws: KMDataError.notFound("取り込みの記録がありません。")) {
            try store.dismissStatementReviewRows(importId: "missing", rowNumbers: [3], at: now)
        }
    }
}
