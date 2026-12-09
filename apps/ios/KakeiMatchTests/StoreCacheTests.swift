import Foundation
import Testing
@testable import KakeiMatch

/// The SQLite store keeps one published snapshot per active profile. These tests use only
/// synthetic data and check that the cache never replaces SQLite's transaction boundary.
@MainActor struct StoreCacheTests {
    private let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x01])
    private let otherPNG = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x02, 0x03])
    private let timestamp = Date(timeIntervalSince1970: 1_800_000_000)

    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func databaseURL(_ store: KMSQLiteStore, in directory: URL) throws -> URL {
        directory.appendingPathComponent(try store.profile().current.uuidString).appendingPathComponent("household.sqlite")
    }

    private func seed(_ store: KMSQLiteStore, payee: String = "合成テスト店") async throws -> KMTransaction {
        try await store.saveAccount(.init(id: "test-cash", name: "合成現金", accountType: .cash))
        try await store.saveCategory(.init(id: "test-food", name: "食費"))
        return try await store.saveManual(.init(kind: .expense, amountYen: 100, date: KMDate("2026-10-14"),
            payeeName: payee, categoryId: "test-food", accountId: "test-cash", memo: nil, importedId: "test-op"))
    }

    private func artifact(id: String, data: Data) -> KMBackupArtifact {
        .init(metadata: .init(id: id, ownerKind: "receipt", ownerId: "receipt-synthetic", contentType: "image/png",
            createdAt: timestamp, present: true, entry: nil, size: data.count, sha256: KMInMemoryStore.sha256(data)), data: data)
    }

    /// Opening a household must not decode receipt images. The metadata list is enough to prune or
    /// keep artifacts; screens ask for one payload by ID when they actually show or send it.
    @Test func loadSnapshotReadsArtifactIDsWithoutPayloads() throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let db = try KMStoreDatabase(url: directory.appendingPathComponent("store.sqlite"))
        try db.saveArtifacts([artifact(id: "receipt-image:synthetic", data: png)])

        let loaded = try db.load()
        #expect(loaded.imageValues.isEmpty)
        #expect(loaded.artifactIds == ["receipt-image:synthetic"])
        #expect(try db.original("receipt-image:synthetic") == png)
    }

    /// A write mutates a working copy. When COMMIT fails, the published snapshot must still show
    /// the previous household and the next successful write must build on it.
    @Test func failedCommitKeepsPublishedSnapshotAndNextWriteRecovers() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory)
        let row = try await seed(store)
        let sql = try KMSQLite(url: try databaseURL(store, in: directory))
        try sql.execute("CREATE TRIGGER fail_save BEFORE INSERT ON objects BEGIN SELECT RAISE(ABORT,'synthetic failure'); END")

        await #expect(throws: (any Error).self) {
            _ = try await store.saveManual(.init(kind: .expense, amountYen: 200, date: KMDate("2026-10-14"),
                payeeName: "合成の失敗", categoryId: "test-food", accountId: "test-cash", memo: nil, importedId: "failed"))
        }
        #expect(try await store.transactions(matching: .init(limit: nil)).map(\.id) == [row.id])
        #expect(try sql.rows("SELECT id FROM objects WHERE collection='transactions'").count == 1)

        try sql.execute("DROP TRIGGER fail_save")
        _ = try await store.saveManual(.init(kind: .expense, amountYen: 300, date: KMDate("2026-10-14"),
            payeeName: "合成の再試行", categoryId: "test-food", accountId: "test-cash", memo: nil, importedId: "retry"))
        #expect(try await store.transactions(matching: .init(limit: nil)).count == 2)
        #expect(try await store.accounts().first?.balanceYen == -400)
    }

    /// Another connection (another scene, extension, or test) can commit without going through this
    /// store. Its revision mismatch must invalidate the cache instead of serving stale rows.
    @Test func readReloadsWhenAnotherConnectionCommits() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory)
        _ = try await seed(store)
        #expect(try await store.settings().theme == .system)

        let other = try KMStoreDatabase(url: try databaseURL(store, in: directory))
        let external = try other.load()
        external.settingsValue.theme = .dark
        try other.save(external)

        #expect(try await store.settings().theme == .dark)
        #expect(try await store.transactions(matching: .init(limit: nil)).count == 1)
    }

    /// Restoring a backup replaces the profile pointer. The cached snapshot belongs to the old
    /// household, so the next read must load the imported profile; undo switches back again.
    @Test func profileSwitchAndUndoDiscardTheCachedHousehold() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let first = try KMSQLiteStore(directory: directory.appendingPathComponent("first"))
        _ = try await seed(first, payee: "合成の元の家計簿")
        let second = try KMSQLiteStore(directory: directory.appendingPathComponent("second"))
        _ = try await seed(second, payee: "合成の復元した家計簿")
        let backup = try await second.exportNativeBackup()

        try await first.importBackup(from: backup)
        #expect(try await first.transactions(matching: .init(limit: nil)).map(\.payeeName) == ["合成の復元した家計簿"])

        try await first.returnToPreviousProfile()
        #expect(try await first.transactions(matching: .init(limit: nil)).map(\.payeeName) == ["合成の元の家計簿"])
    }

    /// Deleting one pending receipt removes only its image. The snapshot loaded from SQLite has no
    /// payloads in memory, so retention must be driven by known artifact IDs and not by `imageValues`.
    @Test func deletingOnePersistedImageKeepsOtherArtifacts() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory)
        let first = try await store.saveReceiptImage(data: png, contentType: "image/png", at: timestamp)
        let second = try await store.saveReceiptImage(data: otherPNG, contentType: "image/png", at: timestamp)
        let firstBlob = try #require(first.image?.blobId), secondBlob = try #require(second.image?.blobId)

        // Reopen so the published snapshot knows artifact IDs only; no payload is loaded.
        let reopened = try KMSQLiteStore(directory: directory)
        try await reopened.deleteReceipt(id: first.id)

        #expect(try await reopened.receipt(id: first.id) == nil)
        #expect(try await reopened.receipt(id: second.id) == second)
        #expect(try await reopened.receiptImage(blobId: firstBlob) == nil)
        #expect(try await reopened.receiptImage(blobId: secondBlob) == otherPNG)
        let sql = try KMSQLite(url: try databaseURL(reopened, in: directory))
        #expect(try sql.rows("SELECT id FROM artifacts").compactMap { $0.string("id") } == [secondBlob])
    }

    /// After COMMIT the image lives in SQLite and is read by ID. Keeping the bytes in the published snapshot
    /// held every saved receipt image (megabytes each) in memory until the app was restarted.
    @Test func savedImageIsNotRetainedInPublishedSnapshot() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory)
        let receipt = try await store.saveReceiptImage(data: png, contentType: "image/png", at: timestamp)
        let blobId = try #require(receipt.image?.blobId)

        #expect(store.cachedImageByteCountForTesting == 0)
        #expect(try await store.receiptImage(blobId: blobId) == png)
        // A following write must not drop the artifact that is no longer held in memory.
        _ = try await store.saveReceiptImage(data: otherPNG, contentType: "image/png", at: timestamp)
        #expect(try await store.receiptImage(blobId: blobId) == png)
    }

    @Test func batchTransactionsRespectsRevisionMissingIdsAndEmptySet() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory)
        let first = try await seed(store, payee: "合成店舗A")
        let empty = try await store.transactions(ids: [])
        #expect(empty.isEmpty)

        let initial = try await store.transactions(ids: [first.id, "missing-id"])
        #expect(initial.keys.sorted() == [first.id])
        #expect(initial[first.id] == first)

        let other = try KMStoreDatabase(url: try databaseURL(store, in: directory))
        let external = try other.load()
        let second = KMTransaction(id: "external-tx", date: KMDate(rawValue: "2026-10-06"), amountYen: -500,
                                   kind: .expense, payeeName: "合成店舗B", accountId: first.accountId, categoryId: first.categoryId)
        external.transactionValues.append(second)
        try other.save(external)

        let refreshed = try await store.transactions(ids: [first.id, second.id, "missing-id"])
        #expect(refreshed.keys.sorted() == [second.id, first.id].sorted())
        #expect(refreshed[second.id] == second)
    }

    /// Read-only blob/provenance lookups must reuse `cachedDatabase` for the active profile
    /// instead of opening a fresh SQLite connection on every call, while reloading when the active
    /// profile changes.
    @Test func readOnlyLookupsReuseCachedDatabaseAndReloadOnProfileSwitch() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try KMSQLiteStore(directory: directory)
        let first = try await store.saveReceiptImage(data: png, contentType: "image/png", at: timestamp)
        let firstBlob = try #require(first.image?.blobId)

        let opensAfterSeed = store.databaseOpenCountForTesting
        #expect(opensAfterSeed == 1)
        #expect(try await store.receiptImage(blobId: firstBlob) == png)
        #expect(try await store.receiptImage(blobId: firstBlob) == png)
        #expect(try store.originalArtifact(id: firstBlob) == png)
        #expect(try store.importedRecords().isEmpty)
        #expect(store.databaseOpenCountForTesting == opensAfterSeed)

        // Switching profiles via backup import discards the cache; the first read opens once and subsequent reads reuse it.
        let otherDir = try temporary(); defer { try? FileManager.default.removeItem(at: otherDir) }
        let otherStore = try KMSQLiteStore(directory: otherDir)
        let second = try await otherStore.saveReceiptImage(data: otherPNG, contentType: "image/png", at: timestamp)
        let secondBlob = try #require(second.image?.blobId)
        let backup = try await otherStore.exportNativeBackup(); defer { try? FileManager.default.removeItem(at: backup) }

        try await store.importBackup(from: backup)
        let opensAfterImport = store.databaseOpenCountForTesting
        #expect(try await store.receiptImage(blobId: secondBlob) == otherPNG)
        #expect(try store.originalArtifact(id: secondBlob) == otherPNG)
        #expect(try store.importedRecords().isEmpty)
        #expect(store.databaseOpenCountForTesting == opensAfterImport + 1)

        // External active.json switch must invalidate the cached connection and read the new profile.
        let pointer = try store.profile()
        let previousProfile = try #require(pointer.previous)
        let switched = KMSQLiteStore.ProfilePointer(current: previousProfile, previous: pointer.current)
        try KMJSON.encoder().encode(switched).write(to: directory.appendingPathComponent("active.json"), options: .atomic)

        let opensBeforeExternalSwitch = store.databaseOpenCountForTesting
        #expect(try store.originalArtifact(id: firstBlob) == png)
        #expect(try await store.receiptImage(blobId: firstBlob) == png)
        #expect(store.databaseOpenCountForTesting == opensBeforeExternalSwitch + 1)
    }

    /// Reopening an already-migrated database must not start a `BEGIN IMMEDIATE` migration transaction,
    /// while an unmigrated database still migrates once and missing settings remain deferred to `load()`.
    @Test func statementProviderMigrationSkipsWriteTransactionWhenAlreadyMigrated() throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("household.sqlite")

        let fresh = try KMStoreDatabase(url: path)
        #expect(fresh.statementProviderMigrationTransactionCountForTesting == 0)

        let store = try fresh.load()
        store.accountValues = [.init(id: "rakuten", name: "楽天カード", accountType: .creditCard)]
        try fresh.save(store)
        let revisionAfterSave = try fresh.revision()

        let reopened = try KMStoreDatabase(url: path)
        #expect(reopened.statementProviderMigrationTransactionCountForTesting == 0)
        #expect(try reopened.revision() == revisionAfterSave)

        // Legacy settings row without migration flag triggers exactly one migration transaction.
        let sql = try KMSQLite(url: path)
        try sql.execute("UPDATE objects SET json=? WHERE collection='settings'", [.blob(Data(#"{"theme":"dark","lastExportAt":null}"#.utf8))])
        let migrated = try KMStoreDatabase(url: path)
        #expect(migrated.statementProviderMigrationTransactionCountForTesting == 1)
        #expect(try migrated.revision() == revisionAfterSave + 1)
        #expect(try migrated.load().accountValues.first?.statementProvider == .rakutenCard)

        let afterMigration = try KMStoreDatabase(url: path)
        #expect(afterMigration.statementProviderMigrationTransactionCountForTesting == 0)
        #expect(try afterMigration.revision() == revisionAfterSave + 1)

        // Missing settings row skips migration write transaction and still fails on `load()`.
        try sql.execute("DELETE FROM objects WHERE collection='settings'")
        let broken = try KMStoreDatabase(url: path)
        #expect(broken.statementProviderMigrationTransactionCountForTesting == 0)
        #expect(throws: (any Error).self) { _ = try broken.load() }
    }
}
