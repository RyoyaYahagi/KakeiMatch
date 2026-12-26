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
}
