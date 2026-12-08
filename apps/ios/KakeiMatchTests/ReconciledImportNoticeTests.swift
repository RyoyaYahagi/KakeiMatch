import Foundation
import Testing
import ZIPFoundation
@testable import KakeiMatch

@MainActor struct ReconciledImportNoticeTests {
    private final class ResourceAnchor: NSObject {}

    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try #require(Bundle(for: ResourceAnchor.self).url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
    }

    private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "km.tests.reconciledImportNotice.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    /// Rebuild a `.kmb` archive with updated entry sizes and SHA-256 hashes.
    private func rewriteKMB(_ bytes: Data, actual changeActual: (Data) throws -> Data) throws -> Data {
        let n = bytes[8..<12].reduce(0) { $0 * 256 + Int($1) }
        var manifest = try #require(try JSONSerialization.jsonObject(with: bytes.subdata(in: 12..<(12 + n))) as? [String: Any])
        var entries = try #require(manifest["entries"] as? [[String: Any]])
        var cursor = 12 + n
        var payload = Data()
        for index in entries.indices {
            let size = try #require(entries[index]["size"] as? Int)
            var data = bytes.subdata(in: cursor..<(cursor + size))
            cursor += size
            if entries[index]["path"] as? String == "actual-budget.zip" {
                data = try changeActual(data)
            }
            entries[index]["size"] = data.count
            entries[index]["sha256"] = KMPortableBackup.sha256(data)
            payload.append(data)
        }
        manifest["entries"] = entries
        let json = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        var result = Data("KMATCHB1".utf8)
        let length = UInt32(json.count)
        result.append(contentsOf: [
            UInt8(length >> 24),
            UInt8((length >> 16) & 255),
            UInt8((length >> 8) & 255),
            UInt8(length & 255),
        ])
        result.append(json)
        result.append(payload)
        return result
    }

    private func changeZIP(_ bytes: Data, in directory: URL, _ change: (KMSQLite) throws -> Void) throws -> Data {
        let input = directory.appendingPathComponent("input.zip")
        let output = directory.appendingPathComponent("output.zip")
        let dbFile = directory.appendingPathComponent("db.sqlite")
        let metadata = directory.appendingPathComponent("metadata.json")
        try bytes.write(to: input)
        let archive = try Archive(url: input, accessMode: .read)
        for (name, target) in [("db.sqlite", dbFile), ("metadata.json", metadata)] {
            _ = try archive.extract(#require(archive[name]), to: target)
        }
        try change(KMSQLite(url: dbFile))
        let result = try Archive(url: output, accessMode: .create)
        try result.addEntry(with: "db.sqlite", fileURL: dbFile, compressionMethod: .deflate)
        try result.addEntry(with: "metadata.json", fileURL: metadata, compressionMethod: .deflate)
        return try Data(contentsOf: output)
    }

    /// Creates a `.kmb` containing 2 reconciled top-level transactions (`rec-single`, `rec-split`)
    /// and 1 reconciled split child (`rec-child-a`), plus unreconciled counterparts.
    private func makeReconciledKMB(in directory: URL) throws -> URL {
        let editDirectory = try temporary()
        defer { try? FileManager.default.removeItem(at: editDirectory) }
        let bytes = try Data(contentsOf: fixture("synthetic", "kmb"))
        let altered = try rewriteKMB(bytes) { zip in
            try changeZIP(zip, in: editDirectory) { db in
                let bank = try #require(try db.rows("SELECT id FROM accounts WHERE name='メイン口座'").first?.string("id"))
                let food = try #require(try db.rows("SELECT id FROM categories WHERE name='食費'").first?.string("id"))
                let daily = try #require(try db.rows("SELECT id FROM categories WHERE name='日用品'").first?.string("id"))
                try db.execute(
                    "INSERT INTO transactions(id,acct,date,amount,category,cleared,reconciled) VALUES('rec-single',?,20261014,-1500,?,1,1)",
                    [.text(bank), .text(food)]
                )
                try db.execute(
                    "INSERT INTO transactions(id,acct,date,amount,category,cleared,reconciled) VALUES('unrec-single',?,20261014,-1200,?,1,0)",
                    [.text(bank), .text(food)]
                )
                try db.execute(
                    "INSERT INTO transactions(id,acct,date,amount,category,isParent,cleared,reconciled) VALUES('rec-split',?,20261014,-3000,NULL,1,1,1)",
                    [.text(bank)]
                )
                try db.execute(
                    "INSERT INTO transactions(id,acct,date,amount,category,isChild,parent_id,cleared,reconciled) VALUES('rec-child-a',?,20261014,-1000,?,1,'rec-split',1,1)",
                    [.text(bank), .text(food)]
                )
                try db.execute(
                    "INSERT INTO transactions(id,acct,date,amount,category,isChild,parent_id,cleared,reconciled) VALUES('rec-child-b',?,20261014,-2000,?,1,'rec-split',1,0)",
                    [.text(bank), .text(daily)]
                )
            }
        }
        let file = directory.appendingPathComponent("reconciled.kmb")
        try altered.write(to: file)
        return file
    }

    /// Simulates a store imported by an older build before PR #596: provenance still retains the
    /// original `.kmb` (`reconciled=1`), while `objects` has `reconciled=false` on transactions and splits.
    private func makeLegacyBugStore(directory: URL, kmbURL: URL) async throws -> KMSQLiteStore {
        let initial = try KMSQLiteStore(directory: directory)
        try await initial.importBackup(from: kmbURL)
        let profileId = try initial.profile().current
        let dbPath = directory
            .appendingPathComponent(profileId.uuidString, isDirectory: true)
            .appendingPathComponent("household.sqlite")
        let sql = try KMSQLite(url: dbPath)
        let decoder = KMJSON.decoder()
        let encoder = KMJSON.encoder()
        try sql.transaction {
            let rows = try sql.rows("SELECT id, json FROM objects WHERE collection='transactions'")
            for row in rows {
                let rowId = try #require(row.string("id"))
                let data = try #require(row.data("json"))
                var transaction = try decoder.decode(KMTransaction.self, from: data)
                transaction.reconciled = false
                if var splits = transaction.splits {
                    for index in splits.indices {
                        splits[index].reconciled = false
                    }
                    transaction.splits = splits
                }
                let updated = try encoder.encode(transaction)
                try sql.execute(
                    "UPDATE objects SET json=? WHERE collection='transactions' AND id=?",
                    [.blob(updated), .text(rowId)]
                )
            }
            try sql.execute("UPDATE control SET revision = revision + 1 WHERE id = 1")
        }
        return try KMSQLiteStore(directory: directory)
    }

    @Test func legacyImportedStoreDetectsImpactWithoutAutoRepair() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let kmbURL = try makeReconciledKMB(in: directory)
        let storeDir = directory.appendingPathComponent("store", isDirectory: true)
        let store = try await makeLegacyBugStore(directory: storeDir, kmbURL: kmbURL)
        let profileId = try store.profile().current

        let impact = try #require(await store.detectReconciledImportImpact())
        #expect(impact.profileId == profileId)
        #expect(impact.affectedTransactionCount == 2)
        #expect(impact.affectedSplitCount == 1)
        #expect(impact.totalAffectedCount == 3)
        #expect(impact.isAffected)

        // Detection must never silently auto-repair stored `reconciled` flags.
        #expect(try await store.transaction(id: "rec-single")?.reconciled == false)
        let split = try #require(try await store.transaction(id: "rec-split"))
        #expect(split.reconciled == false)
        #expect(split.splits?.first(where: { $0.id == "rec-child-a" })?.reconciled == false)

        let reopened = try KMSQLiteStore(directory: storeDir)
        #expect(try await reopened.transaction(id: "rec-single")?.reconciled == false)
        #expect(try await reopened.transaction(id: "rec-split")?.reconciled == false)
        #expect(try await reopened.transaction(id: "rec-split")?.splits?.first(where: { $0.id == "rec-child-a" })?.reconciled == false)
    }

    @Test func unaffectedAndFreshStoresReturnNilImpact() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }

        let freshStore = try KMSQLiteStore(directory: directory.appendingPathComponent("fresh", isDirectory: true))
        #expect(await freshStore.detectReconciledImportImpact() == nil)

        let kmbURL = try makeReconciledKMB(in: directory)
        let normalStore = try KMSQLiteStore(directory: directory.appendingPathComponent("normal", isDirectory: true))
        try await normalStore.importBackup(from: kmbURL)
        #expect(try await normalStore.transaction(id: "rec-single")?.reconciled == true)
        #expect(try await normalStore.transaction(id: "rec-split")?.splits?.first(where: { $0.id == "rec-child-a" })?.reconciled == true)
        #expect(await normalStore.detectReconciledImportImpact() == nil)
    }

    @Test func reconciliationModelShowsNoticeAndPersistsDismissalPerProfile() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let kmbURL = try makeReconciledKMB(in: directory)
        let store = try await makeLegacyBugStore(
            directory: directory.appendingPathComponent("store", isDirectory: true),
            kmbURL: kmbURL
        )
        let profileId = try store.profile().current
        let repositories = KMRepositories(persistent: store)
        let noticeStore = KMReconciledImportNoticeStore(defaults: defaults)

        let model = KMReconciliationModel(noticeStore: noticeStore)
        await model.load(repositories)
        #expect(model.reconciledImportImpact?.profileId == profileId)
        #expect(model.reconciledImportImpact?.totalAffectedCount == 3)
        #expect(!model.isReconciledNoticeDismissed)
        #expect(model.reconciledProtectionNoticeCopy == .reconciliation(affectedCount: 3))

        model.dismissReconciledImportNotice()
        #expect(model.isReconciledNoticeDismissed)
        #expect(model.reconciledProtectionNoticeCopy == nil)
        #expect(noticeStore.isDismissed(for: profileId))

        let reloaded = KMReconciliationModel(noticeStore: KMReconciledImportNoticeStore(defaults: defaults))
        await reloaded.load(repositories)
        #expect(reloaded.reconciledImportImpact?.profileId == profileId)
        #expect(reloaded.isReconciledNoticeDismissed)
        #expect(reloaded.reconciledProtectionNoticeCopy == nil)
    }

    @Test func backupModelClearsNoticeAfterReimportAndReappearsOnRestorePrevious() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let kmbURL = try makeReconciledKMB(in: directory)
        let store = try await makeLegacyBugStore(
            directory: directory.appendingPathComponent("store", isDirectory: true),
            kmbURL: kmbURL
        )
        let oldProfileId = try store.profile().current
        let repositories = KMRepositories(persistent: store)
        let noticeStore = KMReconciledImportNoticeStore(defaults: defaults)
        noticeStore.dismiss(profileId: oldProfileId)

        let model = KMBackupModel(noticeStore: noticeStore)
        await model.load(repositories)
        #expect(model.reconciledImportImpact?.profileId == oldProfileId)
        #expect(model.reconciledImportImpact?.totalAffectedCount == 3)
        #expect(model.reconciledProtectionNoticeCopy == .backup(affectedCount: 3))

        let restored = await model.restore(from: kmbURL, repositories: repositories, confirmed: true)
        #expect(restored)
        #expect(model.reconciledImportImpact == nil)
        #expect(model.reconciledProtectionNoticeCopy == nil)
        #expect(!noticeStore.isDismissed(for: oldProfileId))
        #expect(try await store.transaction(id: "rec-single")?.reconciled == true)
        #expect(try await store.transaction(id: "rec-split")?.splits?.first(where: { $0.id == "rec-child-a" })?.reconciled == true)

        let returned = await model.restorePrevious(repositories)
        #expect(returned)
        #expect(model.reconciledImportImpact?.profileId == oldProfileId)
        #expect(model.reconciledImportImpact?.totalAffectedCount == 3)
        #expect(model.reconciledProtectionNoticeCopy == .backup(affectedCount: 3))

        let reconciliationModel = KMReconciliationModel(noticeStore: noticeStore)
        await reconciliationModel.load(repositories)
        #expect(reconciliationModel.reconciledProtectionNoticeCopy == .reconciliation(affectedCount: 3))
    }

    @Test func deletingAffectedTransactionsUpdatesCachedImpact() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let kmbURL = try makeReconciledKMB(in: directory)
        let store = try await makeLegacyBugStore(
            directory: directory.appendingPathComponent("store", isDirectory: true),
            kmbURL: kmbURL
        )

        #expect(await store.detectReconciledImportImpact()?.totalAffectedCount == 3)

        try await store.deleteTransaction(id: "rec-single")
        let afterSingleDelete = try #require(await store.detectReconciledImportImpact())
        #expect(afterSingleDelete.affectedTransactionCount == 1)
        #expect(afterSingleDelete.affectedSplitCount == 1)
        #expect(afterSingleDelete.totalAffectedCount == 2)

        try await store.deleteTransaction(id: "rec-split")
        #expect(await store.detectReconciledImportImpact() == nil)
    }

    @Test func legacyStoreWithoutReconciledSourceRowsReturnsNil() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let kmbURL = try fixture("synthetic", "kmb")
        let store = try await makeLegacyBugStore(
            directory: directory.appendingPathComponent("store", isDirectory: true),
            kmbURL: kmbURL
        )
        #expect(await store.detectReconciledImportImpact() == nil)
    }

    @Test func corruptedProvenanceZipFailsSafeToNil() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let kmbURL = try makeReconciledKMB(in: directory)
        let storeDir = directory.appendingPathComponent("store", isDirectory: true)
        let initial = try await makeLegacyBugStore(directory: storeDir, kmbURL: kmbURL)
        let profileId = try initial.profile().current
        let dbPath = storeDir
            .appendingPathComponent(profileId.uuidString, isDirectory: true)
            .appendingPathComponent("household.sqlite")
        let sql = try KMSQLite(url: dbPath)
        try sql.transaction {
            try sql.execute(
                "UPDATE provenance SET payload=? WHERE id='actual-budget.zip'",
                [.blob(Data("not-a-valid-zip".utf8))]
            )
            try sql.execute("UPDATE control SET revision = revision + 1 WHERE id = 1")
        }

        let reopened = try KMSQLiteStore(directory: storeDir)
        #expect(await reopened.detectReconciledImportImpact() == nil)
        #expect(try await reopened.transaction(id: "rec-single")?.reconciled == false)
    }
}
