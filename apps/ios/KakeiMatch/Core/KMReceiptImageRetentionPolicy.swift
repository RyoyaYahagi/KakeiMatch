import Foundation

/// Policy, eligibility rules, and user-facing copy for receipt image cleanup and expiration.
/// Only receipt image bytes are ever removed; transactions, statements, drafts, and receipt
/// metadata remain intact.
enum KMReceiptImageRetentionPolicy {
    /// Matches existing 30-day app conventions (backup reminder and relay trash retention).
    /// Covers delayed weekend/month-end entry and transient AI/network failures while bounding growth.
    static let unregisteredRetentionDays = 30
    static let unregisteredRetentionInterval: TimeInterval = TimeInterval(unregisteredRetentionDays * 24 * 60 * 60)

    static let entryTitle = "レシート写真の整理"
    static let screenTitle = "レシート写真の整理"
    static let bulkButtonTitle = "写真をまとめて削除する"
    static let confirmTitle = "登録済みのレシート写真を削除しますか？"
    static let confirmActionTitle = "削除する"
    static let cancelActionTitle = "キャンセル"

    struct CleanupSummary: Equatable, Sendable {
        /// Unique stored image payloads eligible for manual bulk removal.
        var registeredCount: Int = 0
        var registeredTotalBytes: Int64 = 0
        /// Unique stored image payloads belonging to unregistered (pending/failed) receipts.
        var unregisteredCount: Int = 0
        var unregisteredTotalBytes: Int64 = 0

        var hasDeletableImages: Bool { registeredCount > 0 }
    }

    struct CleanupResult: Equatable, Sendable {
        var removedImageCount: Int = 0
        var removedBytes: Int64 = 0
        var updatedReceiptCount: Int = 0

        var didChange: Bool { removedImageCount > 0 || updatedReceiptCount > 0 }
    }

    static func isReceiptImageBlobId(_ blobId: String) -> Bool {
        !blobId.hasPrefix("statement-source:")
    }

    static func isUnregisteredStatus(_ status: KMReceipt.RegistrationStatus) -> Bool {
        status == .pending || status == .failed
    }

    /// Eligible for manual bulk deletion of already-registered receipt images.
    /// `protectedReceiptIds` holds receipts still inside the transaction-deletion undo window.
    static func isRegisteredCleanupCandidate(_ receipt: KMReceipt, protectedReceiptIds: Set<String> = []) -> Bool {
        guard !protectedReceiptIds.contains(receipt.id) else { return false }
        guard let image = receipt.availableImage, isReceiptImageBlobId(image.blobId) else { return false }
        switch receipt.registration.status {
        case .applied:
            return receipt.registration.actualTransactionId != nil && receipt.confirmedValue != nil
        case .deleted:
            return receipt.registration.actualTransactionId != nil
        case .pending, .processing, .failed:
            return false
        }
    }

    /// Eligible for automatic expiration of unregistered (pending/failed) receipt images.
    /// In-flight (`processing`, or excluded by the active screen) and registered receipts are never matched.
    static func isExpiredUnregistered(
        _ receipt: KMReceipt,
        draftUpdatedAt: Date?,
        excludingReceiptIds: Set<String> = [],
        now: Date
    ) -> Bool {
        guard !excludingReceiptIds.contains(receipt.id) else { return false }
        guard isUnregisteredStatus(receipt.registration.status), receipt.registration.actualTransactionId == nil else {
            return false
        }
        guard let image = receipt.availableImage, isReceiptImageBlobId(image.blobId) else { return false }
        let current = now.timeIntervalSince1970
        let created = receipt.createdAt.timeIntervalSince1970
        let updated = receipt.updatedAt.timeIntervalSince1970
        let draft = draftUpdatedAt?.timeIntervalSince1970
        guard current.isFinite, created.isFinite, updated.isFinite, draft?.isFinite ?? true else {
            return false
        }
        let activity = max(created, max(updated, draft ?? created))
        guard activity <= current else { return false }
        return current - activity >= unregisteredRetentionInterval
    }

    /// Builds a count/byte summary using stored payload presence without decoding image bytes.
    /// Unique `blobId`s are counted once so shared payloads never overstate reclaimable space.
    static func summarize(
        receipts: [KMReceipt],
        protectedReceiptIds: Set<String> = [],
        hasStoredBlob: (String) -> Bool
    ) -> CleanupSummary {
        var protectedBlobs = Set<String>()
        for receipt in receipts {
            guard !isRegisteredCleanupCandidate(receipt, protectedReceiptIds: protectedReceiptIds),
                  let blobId = receipt.availableImage?.blobId else { continue }
            protectedBlobs.insert(blobId)
        }

        var registeredBlobs: [String: Int64] = [:]
        var unregisteredBlobs: [String: Int64] = [:]

        for receipt in receipts {
            guard let image = receipt.availableImage,
                  isReceiptImageBlobId(image.blobId),
                  hasStoredBlob(image.blobId) else { continue }
            let size = Int64(max(0, image.sizeBytes))
            if isRegisteredCleanupCandidate(receipt, protectedReceiptIds: protectedReceiptIds) {
                if !protectedBlobs.contains(image.blobId), registeredBlobs[image.blobId] == nil {
                    registeredBlobs[image.blobId] = size
                }
            } else if isUnregisteredStatus(receipt.registration.status), receipt.registration.actualTransactionId == nil {
                if unregisteredBlobs[image.blobId] == nil {
                    unregisteredBlobs[image.blobId] = size
                }
            }
        }

        return CleanupSummary(
            registeredCount: registeredBlobs.count,
            registeredTotalBytes: registeredBlobs.values.reduce(0, +),
            unregisteredCount: unregisteredBlobs.count,
            unregisteredTotalBytes: unregisteredBlobs.values.reduce(0, +)
        )
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    static func confirmMessage(count: Int, totalBytes: Int64) -> String {
        "端末に残っている登録済みのレシート写真 \(count)件（約\(formatBytes(totalBytes))）を削除します。\n"
            + "消えるのは写真だけです。家計簿の記録・金額・品目・お店の名前はそのまま残ります。\n"
            + "削除した写真は元に戻せません。"
    }

    static func completedMessage(result: CleanupResult) -> String {
        if result.removedImageCount > 0 {
            return "\(result.removedImageCount)件のレシート写真（約\(formatBytes(result.removedBytes))）を削除しました。家計簿の記録はそのまま残っています。"
        }
        if result.updatedReceiptCount > 0 {
            return "登録済みの写真と記録の結び付きを整理しました。未登録の確認待ちでも使っている写真は残しています。"
        }
        return "削除できる登録済みのレシート写真はありません。"
    }

    static func unregisteredNote(count: Int, totalBytes: Int64) -> String {
        "未登録の写真が別に \(count)件（約\(formatBytes(totalBytes))）残っています。未登録の写真は最後の操作から\(unregisteredRetentionDays)日を過ぎると自動で削除されます。"
    }
}
