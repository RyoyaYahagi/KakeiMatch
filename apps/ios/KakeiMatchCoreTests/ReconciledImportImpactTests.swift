import Foundation
import Testing
@testable import KakeiMatchCore

struct ReconciledImportImpactTests {
    private static func makeTransaction(
        id: String,
        reconciled: Bool? = nil,
        splits: [KMTransactionSplit]? = nil
    ) -> KMTransaction {
        KMTransaction(
            id: id,
            date: try! KMDate("2026-04-01"),
            amountYen: -1000,
            kind: .expense,
            accountId: "acct-1",
            isSplit: splits != nil,
            splits: splits,
            reconciled: reconciled
        )
    }

    private static func makeSplit(id: String, reconciled: Bool? = nil) -> KMTransactionSplit {
        KMTransactionSplit(
            id: id,
            categoryId: "cat-1",
            amountYen: -500,
            reconciled: reconciled
        )
    }

    // MARK: - needsProvenanceInspection

    @Test func needsProvenanceInspectionReturnsFalseWhenAnyTransactionIsReconciled() {
        let transactions = [
            Self.makeTransaction(id: "tx-1", reconciled: false),
            Self.makeTransaction(id: "tx-2", reconciled: true),
        ]
        #expect(!KMReconciledImportDetector.needsProvenanceInspection(transactions: transactions))
    }

    @Test func needsProvenanceInspectionReturnsFalseWhenAnySplitIsReconciled() {
        let transactions = [
            Self.makeTransaction(
                id: "tx-parent",
                reconciled: false,
                splits: [
                    Self.makeSplit(id: "sp-1", reconciled: false),
                    Self.makeSplit(id: "sp-2", reconciled: true),
                ]
            ),
        ]
        #expect(!KMReconciledImportDetector.needsProvenanceInspection(transactions: transactions))
    }

    @Test func needsProvenanceInspectionReturnsFalseWhenAllReconciledFlagsAreNil() {
        let transactions = [
            Self.makeTransaction(id: "tx-1", reconciled: nil),
            Self.makeTransaction(
                id: "tx-parent",
                reconciled: nil,
                splits: [Self.makeSplit(id: "sp-1", reconciled: nil)]
            ),
        ]
        #expect(!KMReconciledImportDetector.needsProvenanceInspection(transactions: transactions))
        #expect(!KMReconciledImportDetector.needsProvenanceInspection(transactions: []))
    }

    @Test func needsProvenanceInspectionReturnsTrueWhenRootHasFalseAndNoneAreTrue() {
        let transactions = [
            Self.makeTransaction(id: "tx-1", reconciled: nil),
            Self.makeTransaction(id: "tx-2", reconciled: false),
        ]
        #expect(KMReconciledImportDetector.needsProvenanceInspection(transactions: transactions))
    }

    @Test func needsProvenanceInspectionReturnsTrueWhenOnlySplitHasFalse() {
        let transactions = [
            Self.makeTransaction(
                id: "tx-parent",
                reconciled: nil,
                splits: [
                    Self.makeSplit(id: "sp-1", reconciled: nil),
                    Self.makeSplit(id: "sp-2", reconciled: false),
                ]
            ),
        ]
        #expect(KMReconciledImportDetector.needsProvenanceInspection(transactions: transactions))
    }

    // MARK: - detectImpact

    @Test func detectImpactCountsAffectedRootsAndSplitsSeparately() {
        let profileId = UUID()
        let transactions = [
            Self.makeTransaction(id: "tx-affected-1", reconciled: false),
            Self.makeTransaction(id: "tx-not-in-source", reconciled: false),
            Self.makeTransaction(id: "tx-already-true", reconciled: true),
            Self.makeTransaction(id: "tx-nil", reconciled: nil),
            Self.makeTransaction(
                id: "tx-parent-affected",
                reconciled: false,
                splits: [
                    Self.makeSplit(id: "sp-affected-1", reconciled: false),
                    Self.makeSplit(id: "sp-already-true", reconciled: true),
                    Self.makeSplit(id: "sp-nil", reconciled: nil),
                    Self.makeSplit(id: "sp-not-in-source", reconciled: false),
                ]
            ),
        ]

        let impact = KMReconciledImportDetector.detectImpact(
            profileId: profileId,
            transactions: transactions,
            reconciledRootIds: ["tx-affected-1", "tx-already-true", "tx-nil", "tx-parent-affected", "tx-deleted"],
            reconciledSplitIds: ["sp-affected-1", "sp-already-true", "sp-nil", "sp-deleted"]
        )

        #expect(
            impact == KMReconciledImportImpact(
                profileId: profileId,
                affectedTransactionCount: 2,
                affectedSplitCount: 1
            )
        )
        #expect(impact?.totalAffectedCount == 3)
        #expect(impact?.isAffected == true)
    }

    @Test func detectImpactReturnsNilWhenAffectedCountIsZero() {
        let profileId = UUID()
        let transactions = [
            Self.makeTransaction(id: "tx-1", reconciled: true),
            Self.makeTransaction(id: "tx-2", reconciled: nil),
            Self.makeTransaction(
                id: "tx-3",
                reconciled: false,
                splits: [Self.makeSplit(id: "sp-1", reconciled: false)]
            ),
        ]

        let impact = KMReconciledImportDetector.detectImpact(
            profileId: profileId,
            transactions: transactions,
            reconciledRootIds: ["tx-1", "tx-2", "tx-deleted"],
            reconciledSplitIds: ["sp-deleted"]
        )

        #expect(impact == nil)
    }

    // MARK: - KMReconciledImportNoticeStore

    @Test @MainActor func noticeStoreTracksDismissalPerProfileAndClears() {
        let suiteName = "ReconciledImportImpactTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = KMReconciledImportNoticeStore(defaults: defaults)
        let profileA = UUID()
        let profileB = UUID()

        #expect(!store.isDismissed(for: profileA))
        #expect(!store.isDismissed(for: profileB))

        store.dismiss(profileId: profileA)
        #expect(store.isDismissed(for: profileA))
        #expect(!store.isDismissed(for: profileB))

        store.clear()
        #expect(!store.isDismissed(for: profileA))
        #expect(!store.isDismissed(for: profileB))
    }

    // MARK: - KMReconciledProtectionNoticeCopy

    @Test func reconciliationCopyEmbedsCountAndIncludesActions() {
        let copy = KMReconciledProtectionNoticeCopy.reconciliation(affectedCount: 12)
        #expect(copy.title == "照合済みの保護についてお知らせ")
        #expect(copy.message.contains("12件"))
        #expect(!copy.caution.isEmpty)
        #expect(copy.actionTitle == "バックアップと復元を開く")
        #expect(copy.dismissTitle == "閉じる")
    }

    @Test func backupCopyEmbedsCountAndHasNoButtons() {
        let copy = KMReconciledProtectionNoticeCopy.backup(affectedCount: 5)
        #expect(copy.title == "照合済みの保護を戻すには")
        #expect(copy.message.contains("5件"))
        #expect(!copy.caution.isEmpty)
        #expect(copy.actionTitle == nil)
        #expect(copy.dismissTitle == nil)
    }
}
