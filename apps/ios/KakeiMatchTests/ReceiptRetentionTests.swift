import Foundation
import Testing
@testable import KakeiMatch

@MainActor struct ReceiptRetentionTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

    @Test func failedCommitKeepsPhotoAndRetryRemovesOnlyRegisteredBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("source")
        let store = try KMSQLiteStore(directory: directory)
        try await store.saveAccount(.init(id: "card", name: "合成カード", accountType: .creditCard, statementProvider: .paypayCard))
        try await store.saveCategory(.init(id: "food", name: "合成食費"))
        let headers = "利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日"
        let csv = Data("\(headers)\n2026/10/15,合成店舗,本人,PayPayクレジット,1回,4321,0,4321,4321,0,0,2026/11/27\n".utf8)
        let batch = try await store.importStatement(data: csv, provider: .paypayCard, at: now)
        let other = try await store.saveReceiptImage(data: png, contentType: "image/png", at: now)
        let otherBlob = try #require(other.image?.blobId)
        let bytes = png + Data(repeating: 0xa5, count: 8192)
        let pending = try await store.saveReceiptImage(data: bytes, contentType: "image/png", at: now)
        let blob = try #require(pending.image?.blobId)
        let repositories = KMRepositories(persistent: store, clock: { now })
        let model = KMReceiptModel()
        await model.load(repositories, receiptID: pending.id)
        model.merchant = "合成店舗"; model.date = "2026-10-15"; model.amount = "4321"
        model.accountId = "card"; model.categoryId = "food"

        let dbURL = directory.appendingPathComponent(try store.profile().current.uuidString)
            .appendingPathComponent("household.sqlite")
        let sql = try KMSQLite(url: dbURL)
        try sql.execute("CREATE TRIGGER fail_photo BEFORE DELETE ON artifacts BEGIN SELECT RAISE(ABORT,'synthetic'); END")
        await model.save()
        #expect(!model.didSave && model.error != nil)
        #expect(try await store.receiptImage(blobId: blob) == bytes)
        #expect(try await store.receiptDraft(receiptId: pending.id)?.merchant == "合成店舗")
        #expect(try await store.receipt(id: pending.id)?.registration.status == .pending)
        #expect(try await store.transactions(matching: .init(limit: nil)).isEmpty)
        try sql.execute("DROP TRIGGER fail_photo")
        await model.save()
        #expect(model.didSave && model.error == nil)
        #expect(model.imageData == nil && model.previewImage == nil)
        let saved = try #require(try await store.receipt(id: pending.id))
        #expect(saved.registration.status == .applied)
        #expect(saved.image?.blobId == blob)
        #expect(saved.availableImage == nil)
        #expect(try await store.receiptImage(blobId: blob) == nil)
        let db = try Data(contentsOf: dbURL)
        #expect(db.range(of: Data(repeating: 0xa5, count: 512)) == nil)

        let url = try await store.exportNativeBackup()
        defer { try? FileManager.default.removeItem(at: url) }
        let backup = try KMNativeBackup.read(url: url)
        #expect(backup.artifacts.count == 2)
        #expect(!backup.artifacts.contains { $0.1 == bytes })
        let restored = try KMSQLiteStore(directory: root.appendingPathComponent("restored"))
        try await restored.importBackup(from: url)
        #expect(try await restored.receipt(id: pending.id) == saved)
        #expect(try await restored.receiptImage(blobId: blob) == nil)
        #expect(try await restored.receiptImage(blobId: otherBlob) == png)
        #expect(try await restored.receipt(id: other.id) == other)
        #expect(try restored.originalArtifact(id: "statement-source:\(batch.id)") == csv)
        let rows = try await restored.transactions(matching: .init(limit: nil))
        #expect(rows.count == 1)
        #expect(rows.first?.id == saved.registration.actualTransactionId)
        #expect(rows.first?.amountYen == -4321)
        let run = try await restored.runReconciliation(id: "after-restore", at: now)
        #expect(run.candidates.contains { $0.receiptId == pending.id && $0.amountDeltaYen == 0 })
    }

    @Test func bulkCleanupRequiresConfirmationAndRemovesOnlyRegisteredBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("bulk")
        let store = try KMSQLiteStore(directory: directory)
        try await store.saveAccount(.init(id: "card", name: "合成カード", accountType: .creditCard, statementProvider: .paypayCard))
        try await store.saveCategory(.init(id: "food", name: "合成食費"))
        let headers = "利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日"
        let csv = Data("\(headers)\n2026/10/15,合成店舗,本人,PayPayクレジット,1回,1200,0,1200,1200,0,0,2026/11/27\n".utf8)
        let batch = try await store.importStatement(data: csv, provider: .paypayCard, at: now)

        // Legacy applied receipt (retention == nil) stays eligible for explicit bulk removal.
        let legacyBytes = png + Data(repeating: 0x3c, count: 4096)
        var legacy = try await store.saveReceiptImage(data: legacyBytes, contentType: "image/png", at: now)
        let legacyBlob = try #require(legacy.image?.blobId)
        legacy.confirmedValue = .init(
            merchant: "旧版店舗", purchasedDate: KMDate(rawValue: "2026-10-15"), purchasedTime: nil,
            totalAmountYen: 1200, categoryId: "food", accountId: "card",
            excludedFromSpending: false, memo: "メモ残存", taxAmountYen: nil, items: nil, adjustments: nil
        )
        try await store.saveReceipt(legacy)
        let registered = try await store.registerReceipt(id: legacy.id, at: now)
        #expect(registered.registration.status == .applied)
        #expect(try await store.receiptImage(blobId: legacyBlob) == legacyBytes)

        // Unregistered pending receipt must stay untouched by registered bulk cleanup.
        let pending = try await store.saveReceiptImage(data: png, contentType: "image/png", at: now)
        let pendingBlob = try #require(pending.image?.blobId)

        let repositories = KMRepositories(persistent: store, clock: { now })
        let cleanupModel = KMReceiptImageCleanupModel()
        await cleanupModel.load(repositories)
        #expect(cleanupModel.summary.registeredCount == 1)
        #expect(cleanupModel.summary.registeredTotalBytes == Int64(legacyBytes.count))
        #expect(cleanupModel.summary.unregisteredCount == 1)

        // Unconfirmed call must not delete anything.
        let skipped = await cleanupModel.removeRegisteredImages(repositories, confirmed: false)
        #expect(!skipped)
        #expect(try await store.receiptImage(blobId: legacyBlob) == legacyBytes)

        // Rollback check: failing DELETE keeps bytes and metadata unchanged.
        let dbURL = directory.appendingPathComponent(try store.profile().current.uuidString)
            .appendingPathComponent("household.sqlite")
        let sql = try KMSQLite(url: dbURL)
        try sql.execute("CREATE TRIGGER fail_bulk BEFORE DELETE ON artifacts BEGIN SELECT RAISE(ABORT,'synthetic'); END")
        let failed = await cleanupModel.removeRegisteredImages(repositories, confirmed: true)
        #expect(!failed && cleanupModel.errorMessage != nil)
        #expect(try await store.receiptImage(blobId: legacyBlob) == legacyBytes)
        #expect(try await store.receipt(id: legacy.id)?.availableImage != nil)
        try sql.execute("DROP TRIGGER fail_bulk")

        let cleaned = await cleanupModel.removeRegisteredImages(repositories, confirmed: true)
        #expect(cleaned && cleanupModel.errorMessage == nil)
        #expect(cleanupModel.summary.registeredCount == 0)
        #expect(cleanupModel.summary.unregisteredCount == 1)
        #expect(try await store.receiptImage(blobId: legacyBlob) == nil)
        #expect(try await store.receiptImage(blobId: pendingBlob) == png)
        #expect(try store.originalArtifact(id: "statement-source:\(batch.id)") == csv)

        let reopened = try KMSQLiteStore(directory: directory)
        let reloadedReceipt = try #require(try await reopened.receipt(id: legacy.id))
        #expect(reloadedReceipt.registration.status == .applied)
        #expect(reloadedReceipt.image?.blobId == legacyBlob)
        #expect(reloadedReceipt.availableImage == nil)
        #expect(reloadedReceipt.confirmedValue?.merchant == "旧版店舗")
        #expect(reloadedReceipt.confirmedValue?.memo == "メモ残存")
        let transactions = try await reopened.transactions(matching: .init(limit: nil))
        #expect(transactions.count == 1)
        #expect(transactions.first?.amountYen == -1200)
        let db = try Data(contentsOf: dbURL)
        #expect(db.range(of: Data(repeating: 0x3c, count: 512)) == nil)

        // Backup roundtrip keeps metadata and omits removed bytes.
        let backupURL = try await reopened.exportNativeBackup()
        defer { try? FileManager.default.removeItem(at: backupURL) }
        let restored = try KMSQLiteStore(directory: root.appendingPathComponent("restored"))
        try await restored.importBackup(from: backupURL)
        #expect(try await restored.receipt(id: legacy.id) == reloadedReceipt)
        #expect(try await restored.receiptImage(blobId: legacyBlob) == nil)
        #expect(try await restored.receiptImage(blobId: pendingBlob) == png)
        #expect(try restored.originalArtifact(id: "statement-source:\(batch.id)") == csv)
    }

    @Test func bulkCleanupProtectsUndoWindowDeletedReceiptsAndSharedBlobs() async throws {
        let store = KMInMemoryStore()
        try await store.saveAccount(.init(id: "card", name: "合成カード", accountType: .creditCard))
        try await store.saveCategory(.init(id: "food", name: "合成食費"))
        var r = try await store.saveReceiptImage(data: png, contentType: "image/png", at: now)
        let blob = try #require(r.image?.blobId)
        r.confirmedValue = .init(
            merchant: "取消対象店", purchasedDate: KMDate(rawValue: "2026-10-15"), purchasedTime: nil,
            totalAmountYen: 500, categoryId: "food", accountId: "card",
            excludedFromSpending: false, memo: nil, taxAmountYen: nil, items: nil, adjustments: nil
        )
        try await store.saveReceipt(r)
        let applied = try await store.registerReceipt(id: r.id, at: now)
        let txId = try #require(applied.registration.actualTransactionId)
        _ = try await store.deleteTransaction(id: txId, expected: nil, at: now)

        // Inside the 10-second undo window, deleted receipt image must stay available.
        let insideUndo = try await store.receiptImageCleanupSummary(at: now.addingTimeInterval(5))
        #expect(insideUndo.registeredCount == 0)
        let skipped = try await store.removeRegisteredReceiptImages(at: now.addingTimeInterval(5))
        #expect(!skipped.didChange)
        #expect(try await store.receiptImage(blobId: blob) == png)

        // After the undo window expires, the deleted receipt image becomes removable.
        let afterUndo = try await store.removeRegisteredReceiptImages(
            at: now.addingTimeInterval(KMDeletionUndoPolicy.window)
        )
        #expect(afterUndo.removedImageCount == 1)
        #expect(try await store.receiptImage(blobId: blob) == nil)
        #expect(try await store.receipt(id: r.id)?.registration.status == .deleted)
    }

    @Test func expiredUnregisteredPurgeDeletesOnlyImageAndKeepsDraftAndMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("expire")
        let store = try KMSQLiteStore(directory: directory)
        let old = now.addingTimeInterval(-KMReceiptImageRetentionPolicy.unregisteredRetentionInterval)
        let expiredBytes = png + Data(repeating: 0x7e, count: 4096)

        let expired = try await store.saveReceiptImage(data: expiredBytes, contentType: "image/png", at: old)
        let expiredBlob = try #require(expired.image?.blobId)
        let draft = KMReceiptDraft(
            merchant: "途中のお店", purchasedDate: "2026-09-15", purchasedTime: nil,
            totalAmountText: "980", categoryId: "food", accountId: "card",
            items: [], adjustments: [], taxAmountText: "", memo: "入力メモ", excludedFromSpending: false
        )
        try await store.saveReceiptDraft(draft, receiptId: expired.id, at: old)

        var failedReceipt = try await store.saveReceiptImage(data: png, contentType: "image/png", at: old)
        let failedBlob = try #require(failedReceipt.image?.blobId)
        failedReceipt.registration.status = .failed
        try await store.saveReceipt(failedReceipt)

        var processing = try await store.saveReceiptImage(data: png, contentType: "image/png", at: old)
        let processingBlob = try #require(processing.image?.blobId)
        processing.registration.status = .processing
        try await store.saveReceipt(processing)

        let recent = try await store.saveReceiptImage(data: png, contentType: "image/png", at: old.addingTimeInterval(60))
        let recentBlob = try #require(recent.image?.blobId)

        let openExpired = try await store.saveReceiptImage(data: png, contentType: "image/png", at: old)
        let openExpiredBlob = try #require(openExpired.image?.blobId)

        // When no item is expired for the given timestamp, nothing is mutated.
        let none = try await store.purgeExpiredReceiptImages(at: old.addingTimeInterval(1))
        #expect(!none.didChange)

        let result = try await store.purgeExpiredReceiptImages(excludingReceiptIds: [openExpired.id], at: now)
        #expect(result.removedImageCount == 2)
        #expect(result.updatedReceiptCount == 2)

        let reopened = try KMSQLiteStore(directory: directory)
        #expect(try await reopened.receiptImage(blobId: expiredBlob) == nil)
        #expect(try await reopened.receiptImage(blobId: failedBlob) == nil)
        #expect(try await reopened.receiptImage(blobId: processingBlob) == png)
        #expect(try await reopened.receiptImage(blobId: recentBlob) == png)
        #expect(try await reopened.receiptImage(blobId: openExpiredBlob) == png)

        let reloadedExpired = try #require(try await reopened.receipt(id: expired.id))
        #expect(reloadedExpired.image?.blobId == expiredBlob)
        #expect(reloadedExpired.availableImage == nil)
        #expect(try await reopened.receiptDraft(receiptId: expired.id) == draft)
        let dbURL = directory.appendingPathComponent(try reopened.profile().current.uuidString)
            .appendingPathComponent("household.sqlite")
        let db = try Data(contentsOf: dbURL)
        #expect(db.range(of: Data(repeating: 0x7e, count: 512)) == nil)
    }
}
