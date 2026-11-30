import Foundation
import Testing
@testable import KakeiMatchCore

#if KM_PERSONAL
struct CardCountTests {
    private let day = KMDate(rawValue: "2026-10-01")
    private func statement(_ id: String, _ provider: KMStatementProvider) -> KMStatementTransaction {
        .init(id: id, importId: "import-\(provider.rawValue)", provider: provider, kind: .purchase, usedDate: day,
              merchant: "合成食堂", amountYen: 880, sourceFingerprint: id, duplicateOrdinal: 0)
    }
    private func decision(_ id: String, kind: KMReconciliationResolution.Resolution = .sameExpense,
                          status: KMReconciliationResolution.Status = .applied, undoRequestedAt: Date? = nil) -> KMReconciliationResolution {
        .init(id: "decision-" + id, runId: "run", statementId: id, resolution: kind, source: .user,
              statementAmountYen: 880, status: status, undoRequestedAt: undoRequestedAt,
              createdAt: .distantPast, updatedAt: .distantPast)
    }

    @Test func countsStatementsPerProviderAndOnlyAppliedSameExpenseAsLinked() {
        let statements = [statement("p1", .paypayCard), statement("p2", .paypayCard), statement("p3", .paypayCard),
                          statement("p4", .paypayCard), statement("p5", .paypayCard), statement("p6", .paypayCard),
                          statement("r1", .rakutenCard), statement("r2", .rakutenCard), statement("s1", .smbcCard)]
        let decisions = [decision("p1"), decision("r1"), decision("r2"),
                         decision("p2", undoRequestedAt: Date(timeIntervalSince1970: 1)),
                         decision("p3", kind: .noReceipt), decision("p4", status: .processing),
                         decision("p5", kind: .ignored), decision("ghost")]
        let counts = KMReconciliationAnalytics.cardCounts(statements: statements, resolutions: decisions)
        #expect(counts == [.init(provider: .smbcCard, statements: 1, linked: 0),
                           .init(provider: .rakutenCard, statements: 2, linked: 2),
                           .init(provider: .paypayCard, statements: 6, linked: 1)])
    }

    @Test func linkedNeverExceedsStatementsAndGhostResolutionsAreIgnored() {
        let counts = KMReconciliationAnalytics.cardCounts(statements: [statement("a", .aeonCard)],
                                                          resolutions: [decision("a"), decision("missing-1"), decision("missing-2")])
        #expect(counts == [.init(provider: .aeonCard, statements: 1, linked: 1)])
    }

    @Test func providersWithNoStoredStatementsAreOmittedAndEmptyInputGivesEmptyResult() {
        #expect(KMReconciliationAnalytics.cardCounts(statements: [], resolutions: [decision("x")]).isEmpty)
        let counts = KMReconciliationAnalytics.cardCounts(statements: [statement("a", .rakutenCard)], resolutions: [])
        #expect(counts == [.init(provider: .rakutenCard, statements: 1, linked: 0)])
    }

    @Test func legacyPaypayAndPaypayCardAreCountedSeparately() {
        let counts = KMReconciliationAnalytics.cardCounts(statements: [statement("a", .paypay), statement("b", .paypayCard), statement("c", .paypayCard)],
                                                          resolutions: [decision("a")])
        #expect(counts == [.init(provider: .paypay, statements: 1, linked: 1), .init(provider: .paypayCard, statements: 2, linked: 0)])
    }

    @Test func lineShowsBothCountsWithProviderName() {
        #expect(KMStatementCardCount(provider: .rakutenCard, statements: 12, linked: 9).line == "楽天カード：明細 12件 ／ 家計簿と一致 9件")
    }

    @Test func linkedTotalMatchesTheReconciliationScreenMatchedCount() {
        let statements = [statement("a", .paypayCard), statement("b", .rakutenCard), statement("c", .rakutenCard), statement("d", .smbcCard)]
        let decisions = [decision("a"), decision("b"), decision("c", undoRequestedAt: Date(timeIntervalSince1970: 1)), decision("d", kind: .noReceipt)]
        let run = KMReconciliationRun(runId: "run", createdAt: .distantPast, completedAt: .distantPast, ruleVersion: "test",
            candidates: [], statementResults: statements.map { .init(statementTransactionId: $0.id, status: .unmatchedStatement, reasonCodes: []) }, receiptResults: [])
        let screen = KMReconciliationPresentation.make(run: run, resolutions: decisions, suspected: [], statements: statements, receipts: [], transactions: [:])
        let counts = KMReconciliationAnalytics.cardCounts(statements: statements, resolutions: decisions)
        #expect(counts.map(\.linked).reduce(0, +) == screen.matched.count)
        #expect(counts.map(\.statements).reduce(0, +) == statements.count)
    }
}
#endif
