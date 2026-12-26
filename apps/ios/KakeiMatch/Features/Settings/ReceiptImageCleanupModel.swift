import Foundation
import Observation

/// Coordinates explicit bulk removal of already-registered receipt image bytes.
/// Never runs automatically on load; deletion happens only after user confirmation.
@MainActor @Observable
final class KMReceiptImageCleanupModel {
    private(set) var summary = KMReceiptImageRetentionPolicy.CleanupSummary()
    private(set) var isLoading = true
    private(set) var isDeleting = false
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?

    func load(_ repositories: KMRepositories?) async {
        isLoading = true
        defer { isLoading = false }
        guard let repositories else {
            errorMessage = "保存領域を読み込めませんでした。アプリを開き直してください。"
            return
        }
        do {
            summary = try await repositories.receipts.receiptImageCleanupSummary(at: repositories.currentDate)
            errorMessage = nil
        } catch {
            errorMessage = "写真の件数を確認できませんでした。\(error.localizedDescription)"
        }
    }

    @discardableResult
    func removeRegisteredImages(_ repositories: KMRepositories?, confirmed: Bool) async -> Bool {
        guard confirmed, !isDeleting else { return false }
        guard let repositories else {
            errorMessage = "保存領域を読み込めませんでした。アプリを開き直してください。"
            return false
        }
        isDeleting = true
        statusMessage = nil
        errorMessage = nil
        defer { isDeleting = false }
        do {
            let now = repositories.currentDate
            let result = try await repositories.receipts.removeRegisteredReceiptImages(at: now)
            summary = try await repositories.receipts.receiptImageCleanupSummary(at: now)
            statusMessage = KMReceiptImageRetentionPolicy.completedMessage(result: result)
            return result.didChange
        } catch {
            errorMessage = "レシート写真を削除できませんでした。家計簿の記録は変更されていません。\(error.localizedDescription)"
            return false
        }
    }
}
