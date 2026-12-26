import Foundation
import Testing
@testable import KakeiMatchCore

struct ReceiptImageRetentionPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func receipt(
        id: String,
        status: KMReceipt.RegistrationStatus = .pending,
        createdAt: Date,
        updatedAt: Date? = nil,
        blobId: String? = nil,
        retention: KMReceipt.Image.Retention? = nil,
        sizeBytes: Int = 1024,
        actualTransactionId: String? = nil,
        hasConfirmedValue: Bool = false
    ) -> KMReceipt {
        let confirmed: KMConfirmedReceipt? = hasConfirmedValue
            ? .init(
                merchant: "合成店舗",
                purchasedDate: KMDate(rawValue: "2026-10-15"),
                purchasedTime: nil,
                totalAmountYen: 1000,
                categoryId: "food",
                accountId: "card",
                excludedFromSpending: false,
                memo: nil,
                taxAmountYen: nil,
                items: nil,
                adjustments: nil
            )
            : nil
        return KMReceipt(
            id: id,
            createdAt: createdAt,
            updatedAt: updatedAt ?? createdAt,
            image: blobId.map { .init(retention: retention, blobId: $0, contentType: "image/png", sizeBytes: sizeBytes) },
            extraction: nil,
            aiSuggestion: .init(source: .unclassified),
            confirmedValue: confirmed,
            registration: .init(status: status, actualTransactionId: actualTransactionId, lastError: nil)
        )
    }

    @Test func expirationUsesThirtyDayBoundaryAndLatestActivity() {
        let age = KMReceiptImageRetentionPolicy.unregisteredRetentionInterval
        let justBefore = receipt(id: "r1", createdAt: now.addingTimeInterval(-age + 1), blobId: "receipt-image:r1")
        let exact = receipt(id: "r2", createdAt: now.addingTimeInterval(-age), blobId: "receipt-image:r2")
        let draftFresh = receipt(id: "r3", createdAt: now.addingTimeInterval(-age - 10), blobId: "receipt-image:r3")
        let future = receipt(id: "r4", createdAt: now.addingTimeInterval(60), blobId: "receipt-image:r4")
        let invalid = receipt(id: "r5", createdAt: Date(timeIntervalSince1970: .nan), blobId: "receipt-image:r5")

        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(justBefore, draftUpdatedAt: nil, now: now))
        #expect(KMReceiptImageRetentionPolicy.isExpiredUnregistered(exact, draftUpdatedAt: nil, now: now))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(
            draftFresh, draftUpdatedAt: now.addingTimeInterval(-age + 1), now: now
        ))
        #expect(KMReceiptImageRetentionPolicy.isExpiredUnregistered(
            draftFresh, draftUpdatedAt: now.addingTimeInterval(-age), now: now
        ))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(future, draftUpdatedAt: nil, now: now))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(invalid, draftUpdatedAt: nil, now: now))
        let invalidCreatedOnly = receipt(
            id: "r6", createdAt: Date(timeIntervalSince1970: .nan),
            updatedAt: now.addingTimeInterval(-age - 10), blobId: "receipt-image:r6"
        )
        let invalidUpdatedOnly = receipt(
            id: "r7", createdAt: now.addingTimeInterval(-age - 10),
            updatedAt: Date(timeIntervalSince1970: .nan), blobId: "receipt-image:r7"
        )
        let oldValid = receipt(id: "r8", createdAt: now.addingTimeInterval(-age - 10), blobId: "receipt-image:r8")
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(invalidCreatedOnly, draftUpdatedAt: nil, now: now))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(invalidUpdatedOnly, draftUpdatedAt: nil, now: now))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(
            oldValid, draftUpdatedAt: Date(timeIntervalSince1970: .nan), now: now
        ))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(
            oldValid, draftUpdatedAt: nil, now: Date(timeIntervalSince1970: .nan)
        ))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(
            receipt(id: "r9", createdAt: Date(timeIntervalSince1970: -.infinity), blobId: "receipt-image:r9"),
            draftUpdatedAt: nil, now: now
        ))
    }

    @Test func expirationProtectsInFlightExcludedAppliedDeletedAndStatementSources() {
        let old = now.addingTimeInterval(-KMReceiptImageRetentionPolicy.unregisteredRetentionInterval - 86_400)
        let processing = receipt(id: "p", status: .processing, createdAt: old, blobId: "receipt-image:p")
        let excluded = receipt(id: "e", status: .pending, createdAt: old, blobId: "receipt-image:e")
        let failed = receipt(id: "f", status: .failed, createdAt: old, blobId: "receipt-image:f")
        let applied = receipt(
            id: "a", status: .applied, createdAt: old, blobId: "receipt-image:a",
            actualTransactionId: "tx-1", hasConfirmedValue: true
        )
        let deleted = receipt(
            id: "d", status: .deleted, createdAt: old, blobId: "receipt-image:d",
            actualTransactionId: "tx-2", hasConfirmedValue: true
        )
        let removed = receipt(id: "rm", status: .pending, createdAt: old, blobId: "receipt-image:rm", retention: .removed)
        let csv = receipt(id: "csv", status: .pending, createdAt: old, blobId: "statement-source:batch-1")
        let linkedPending = receipt(
            id: "lp", status: .pending, createdAt: old, blobId: "receipt-image:lp", actualTransactionId: "tx-3"
        )

        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(processing, draftUpdatedAt: nil, now: now))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(
            excluded, draftUpdatedAt: nil, excludingReceiptIds: ["e"], now: now
        ))
        #expect(KMReceiptImageRetentionPolicy.isExpiredUnregistered(failed, draftUpdatedAt: nil, now: now))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(applied, draftUpdatedAt: nil, now: now))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(deleted, draftUpdatedAt: nil, now: now))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(removed, draftUpdatedAt: nil, now: now))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(csv, draftUpdatedAt: nil, now: now))
        #expect(!KMReceiptImageRetentionPolicy.isExpiredUnregistered(linkedPending, draftUpdatedAt: nil, now: now))
    }

    @Test func summarizeCountsUniqueReclaimableBlobsAndExcludesSharedOrProtectedOnes() {
        let applied1 = receipt(
            id: "a1", status: .applied, createdAt: now, blobId: "receipt-image:shared-applied",
            sizeBytes: 2_000, actualTransactionId: "tx-1", hasConfirmedValue: true
        )
        let applied2 = receipt(
            id: "a2", status: .applied, createdAt: now, blobId: "receipt-image:shared-applied",
            sizeBytes: 2_000, actualTransactionId: "tx-2", hasConfirmedValue: true
        )
        let appliedWithoutConfirmed = receipt(
            id: "a3", status: .applied, createdAt: now, blobId: "receipt-image:no-confirmed",
            sizeBytes: 3_000, actualTransactionId: "tx-3", hasConfirmedValue: false
        )
        let sharedWithPendingApplied = receipt(
            id: "a4", status: .applied, createdAt: now, blobId: "receipt-image:shared-pending",
            sizeBytes: 4_000, actualTransactionId: "tx-4", hasConfirmedValue: true
        )
        let sharedWithPending = receipt(
            id: "p1", status: .pending, createdAt: now, blobId: "receipt-image:shared-pending", sizeBytes: 4_000
        )
        let undoProtected = receipt(
            id: "d1", status: .deleted, createdAt: now, blobId: "receipt-image:undo",
            sizeBytes: 5_000, actualTransactionId: "tx-5", hasConfirmedValue: true
        )
        let missingPayload = receipt(
            id: "a5", status: .applied, createdAt: now, blobId: "receipt-image:missing",
            sizeBytes: 6_000, actualTransactionId: "tx-6", hasConfirmedValue: true
        )
        let csv = receipt(
            id: "a6", status: .applied, createdAt: now, blobId: "statement-source:csv",
            sizeBytes: 7_000, actualTransactionId: "tx-7", hasConfirmedValue: true
        )

        let stored: Set<String> = [
            "receipt-image:shared-applied",
            "receipt-image:no-confirmed",
            "receipt-image:shared-pending",
            "receipt-image:undo",
            "statement-source:csv",
        ]
        let summary = KMReceiptImageRetentionPolicy.summarize(
            receipts: [
                applied1, applied2, appliedWithoutConfirmed, sharedWithPendingApplied,
                sharedWithPending, undoProtected, missingPayload, csv,
            ],
            protectedReceiptIds: ["d1"],
            hasStoredBlob: { stored.contains($0) }
        )
        #expect(summary.registeredCount == 1)
        #expect(summary.registeredTotalBytes == 2_000)
        #expect(summary.unregisteredCount == 1)
        #expect(summary.unregisteredTotalBytes == 4_000)
        #expect(summary.hasDeletableImages)
    }

    @Test func confirmationAndCompletionMessagesMentionOnlyPhotosAreRemoved() {
        let confirm = KMReceiptImageRetentionPolicy.confirmMessage(count: 3, totalBytes: 4_500_000)
        #expect(confirm.contains("3件"))
        #expect(confirm.contains("消えるのは写真だけ"))
        #expect(confirm.contains("そのまま残ります"))
        #expect(confirm.contains("元に戻せません"))

        let completed = KMReceiptImageRetentionPolicy.completedMessage(
            result: .init(removedImageCount: 3, removedBytes: 4_500_000, updatedReceiptCount: 3)
        )
        #expect(completed.contains("3件"))
        #expect(completed.contains("家計簿の記録はそのまま残っています"))
    }
}
