import Foundation
import Testing
@testable import KakeiMatchCore

struct ReconciliationBadgeCountTests {
    private let now = Date(timeIntervalSince1970: 1_792_000_000)

    private func run(_ statuses: [(String, KMReconciliationStatementResult.Status)]) -> KMReconciliationRun {
        .init(runId: "run", createdAt: now, completedAt: now, ruleVersion: "1", candidates: [],
              statementResults: statuses.map { .init(statementTransactionId: $0.0, status: $0.1, matchedReceiptId: nil, reasonCodes: []) },
              receiptResults: [])
    }

    private func resolution(_ id: String, status: KMReconciliationResolution.Status) -> KMReconciliationResolution {
        .init(id: id, runId: "run", statementId: id, resolution: .noReceipt, source: .user, receiptId: nil,
              categoryId: nil, accountId: nil, statementAmountYen: 100, importedId: nil, status: status,
              actualTransactionId: nil, actualSnapshot: nil, statementSnapshot: nil, destinationAccountId: nil,
              excludedFromSpending: nil, undoRequestedAt: nil, errorCode: nil, createdAt: now, updatedAt: now)
    }

    @Test func familyInboxCountsOnlyActionableStatementsAndUnregisteredReceipts() {
        let fixture = run([("review", .needsReview), ("missing", .unmatchedStatement), ("matched", .matched),
                           ("suspect", .needsReview), ("already-decided", .unmatchedStatement),
                           ("removed-statement", .needsReview)])
        let suspect = [KMSuspectedStatement(statementId: "suspect", markedAt: now)]
        let resolved = [resolution("already-decided", status: .failed)]
        func receipt(_ id: String, _ status: KMReceipt.RegistrationStatus, linked: Bool = false) -> KMReceipt {
            .init(id: id, createdAt: now, updatedAt: now, image: nil, extraction: nil, aiFlowId: nil,
                  itemCategories: nil, reviewedWarnings: nil, classificationAttempt: nil,
                  aiSuggestion: .init(categoryId: nil, source: .unclassified, probabilities: nil, model: nil,
                                      attemptedAt: nil, flowId: nil, categoryRules: nil), confirmedValue: nil,
                  registration: .init(status: status, actualTransactionId: linked ? "registered" : nil, lastError: nil))
        }
        let pending = receipt("pending", .pending)
        let processing = receipt("processing", .processing)
        let failed = receipt("failed", .failed)
        let data = [pending, processing, failed, receipt("registered", .applied, linked: true), receipt("deleted", .deleted)]
        let statements: Set<String> = ["review", "missing", "matched", "suspect", "already-decided"]
        #expect(KMReconciliationBadgeCount.familyInboxCount(run: fixture, resolutions: resolved, suspected: suspect,
            receipts: data, statementIDs: statements) == 5)
        #expect(KMReconciliationBadgeCount.familyInboxCount(run: nil, resolutions: [], suspected: [],
            receipts: data, statementIDs: []) == 3)
        #expect(KMReconciliationBadgeCount.canDeleteUnregisteredReceipt(pending))
        #expect(!KMReconciliationBadgeCount.canDeleteUnregisteredReceipt(processing))
        #expect(!KMReconciliationBadgeCount.canDeleteUnregisteredReceipt(failed))
        #expect(!KMReconciliationBadgeCount.canDeleteUnregisteredReceipt(receipt("ambiguous", .pending, linked: true)))
    }

    @Test func countsNeedsReviewUnmatchedSuspectedAndEveryUnappliedStatus() {
        let fixture = run([("review", .needsReview), ("missing", .unmatchedStatement), ("matched", .matched)])
        let resolutions = [resolution("pending", status: .pending), resolution("processing", status: .processing),
                           resolution("failed", status: .failed), resolution("done", status: .applied)]
        let suspected = [KMSuspectedStatement(statementId: "suspected", markedAt: now)]
        #expect(KMReconciliationBadgeCount.calculate(run: fixture, resolutions: resolutions, suspected: suspected) == 6)
    }

    @Test func resolvedAndSuspectedStatementsAreNotCountedTwice() {
        let fixture = run([("review", .needsReview), ("missing", .unmatchedStatement)])
        let resolutions = [resolution("review", status: .pending)]
        let suspected = [KMSuspectedStatement(statementId: "missing", markedAt: now)]
        #expect(KMReconciliationBadgeCount.calculate(run: fixture, resolutions: resolutions, suspected: suspected) == 2)
    }

    @Test func missingRunAlwaysHasZeroBadge() {
        #expect(KMReconciliationBadgeCount.calculate(run: nil, resolutions: [resolution("failed", status: .failed)],
            suspected: [KMSuspectedStatement(statementId: "suspected", markedAt: now)]) == 0)
    }
}
