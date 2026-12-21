import Foundation

enum KMReconciliationBadgeCount {
    static func isUnregisteredReceipt(_ receipt: KMReceipt) -> Bool {
        receipt.registration.status != .applied && receipt.registration.status != .deleted
    }

    static func canDeleteUnregisteredReceipt(_ receipt: KMReceipt) -> Bool {
        receipt.registration.status == .pending && receipt.registration.actualTransactionId == nil
    }

    /// The family inbox is the list a person can answer now. Unapplied decisions retain
    /// their error banner; previously flagged rows remain in history rather than raising the badge.
    static func familyInboxCount(
        run: KMReconciliationRun?, resolutions: [KMReconciliationResolution],
        suspected: [KMSuspectedStatement], receipts: [KMReceipt], statementIDs: Set<String>
    ) -> Int {
        let excluded = Set(resolutions.map(\.statementId)).union(suspected.map(\.statementId))
        let statements = run?.statementResults.filter {
            ($0.status == .needsReview || $0.status == .unmatchedStatement)
                && !excluded.contains($0.statementTransactionId)
                && statementIDs.contains($0.statementTransactionId)
        }.count ?? 0
        return statements + receipts.filter(isUnregisteredReceipt).count
    }

    /// Mirrors PWA reconciliationState: pending statements, suspected statements, and unapplied decisions.
    static func calculate(run: KMReconciliationRun?, resolutions: [KMReconciliationResolution], suspected: [KMSuspectedStatement]) -> Int {
        guard let run else { return 0 }
        let resolvedStatementIds = Set(resolutions.map(\.statementId))
        let suspectedStatementIds = Set(suspected.map(\.statementId))
        let remaining = run.statementResults.filter {
            $0.status != .matched && !resolvedStatementIds.contains($0.statementTransactionId)
                && !suspectedStatementIds.contains($0.statementTransactionId)
        }
        let reviewCount = remaining.filter { $0.status == .needsReview }.count + suspected.count
        let unmatchedCount = remaining.filter { $0.status == .unmatchedStatement }.count
        let unappliedCount = resolutions.filter { $0.status != .applied }.count
        return reviewCount + unmatchedCount + unappliedCount
    }
}
