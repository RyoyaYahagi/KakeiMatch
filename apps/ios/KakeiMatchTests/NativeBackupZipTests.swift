import CryptoKit
import Foundation
import Testing
import ZIPFoundation
@testable import KakeiMatch

/// `.kmib` v2 is a standard ZIP (stored entries): `manifest.json`, `household.sqlite`, `artifacts/<hex>`.
/// v1 (`KMIOB001`) files must keep restoring.
@MainActor struct NativeBackupZipTests {
    private let zipSignature = Data([0x50, 0x4B, 0x03, 0x04])

    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try #require(Bundle(for: ResourceAnchor.self).url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
    }
    private class ResourceAnchor: NSObject {}

    /// A household with receipts, a statement CSV and their two originals (artifacts).
    private func makeSource(in directory: URL) async throws -> KMSQLiteStore {
        let source = try KMSQLiteStore(directory: directory.appendingPathComponent("source"))
        try await source.importBackup(from: fixture("synthetic", "kmb"))
        return source
    }
    private func seed(_ store: KMSQLiteStore) async throws {
        try await store.saveAccount(.init(id: "zip-cash", name: "合成現金", accountType: .cash))
        try await store.saveCategory(.init(id: "zip-food", name: "食費"))
        _ = try await store.saveManual(.init(kind: .expense, amountYen: 456, date: KMDate("2026-10-14"),
            payeeName: "合成現在店", categoryId: "zip-food", accountId: "zip-cash", memo: nil, importedId: "zip-current"))
    }
    private func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func files(_ zip: Data) throws -> [(String, Data)] {
        try KMZipArchive.read(zip, maxEntries: 10_001, maxEntry: Int.max / 2, maxTotal: Int.max / 2)
    }
    private func editManifest(_ files: [(String, Data)], _ change: (inout [String: Any]) -> Void) throws -> [(String, Data)] {
        var files = files
        let index = try #require(files.firstIndex { $0.0 == "manifest.json" })
        var manifest = try #require(try JSONSerialization.jsonObject(with: files[index].1) as? [String: Any])
        change(&manifest)
        files[index].1 = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        return files
    }

    @Test func exportWritesAStandardZipWithManifestDatabaseAndArtifacts() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await makeSource(in: directory)
        let output = try await source.exportNativeBackup(); defer { try? FileManager.default.removeItem(at: output) }
        #expect(output.pathExtension == "kmib")
        #expect(try Data(contentsOf: output).prefix(4) == zipSignature)

        // ZIPFoundation is an independent ZIP reader: it parses the central directory and checks each CRC-32.
        let archive = try Archive(url: output, accessMode: .read)
        var order: [String] = [], extracted: [String: Data] = [:]
        for entry in archive {
            #expect(entry.type == .file)
            #expect(entry.compressedSize == entry.uncompressedSize)
            var bytes = Data()
            let crc = try archive.extract(entry) { bytes.append($0) }
            #expect(crc == entry.checksum)
            order.append(entry.path); extracted[entry.path] = bytes
        }
        #expect(Array(order.prefix(2)) == ["manifest.json", "household.sqlite"])
        let artifactPaths = order.filter { $0.hasPrefix("artifacts/") }
        #expect(artifactPaths.count == 2)
        #expect(order.count == 2 + artifactPaths.count)
        #expect(artifactPaths.allSatisfy { $0.dropFirst("artifacts/".count).allSatisfy(\.isHexDigit) })
        #expect(extracted["household.sqlite"]?.starts(with: Data("SQLite format 3\0".utf8)) == true)

        let manifestBytes = try #require(extracted["manifest.json"])
        let manifest = try #require(try JSONSerialization.jsonObject(with: manifestBytes) as? [String: Any])
        #expect(Set(manifest.keys) == ["format", "formatVersion", "schemaVersion", "exportedAt", "entries"])
        #expect(manifest["format"] as? String == "kakeimatch-ios-native-backup")
        #expect(manifest["formatVersion"] as? Int == 3)
        #expect(manifest["schemaVersion"] as? Int == 1)
        // v3 strips duplicate artifact payloads from household.sqlite so originals are stored once.
        let snapshotURL = directory.appendingPathComponent("extracted.sqlite")
        try #require(extracted["household.sqlite"]).write(to: snapshotURL)
        let extractedDB = try KMSQLite(url: snapshotURL, readOnly: true)
        let payloadSizes = try extractedDB.rows("SELECT LENGTH(payload) AS len FROM artifacts").compactMap { $0.int("len") }
        #expect(payloadSizes.count == 2)
        #expect(payloadSizes.allSatisfy { $0 == 0 })
        let rows = try #require(manifest["entries"] as? [[String: Any]])
        #expect(rows.compactMap { $0["path"] as? String } == order.filter { $0 != "manifest.json" })
        for row in rows {
            #expect(Set(row.keys) == ["path", "size", "sha256"])
            let path = try #require(row["path"] as? String), bytes = try #require(extracted[path])
            #expect(row["size"] as? Int == bytes.count)
            #expect(row["sha256"] as? String == hex(bytes))
        }
    }

    @Test func zipBackupRoundTripsThroughRestore() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await makeSource(in: directory)
        let before = try await source.transactions(matching: .init(limit: nil))
        let records = try source.importedRecords()
        let output = try await source.exportNativeBackup(); defer { try? FileManager.default.removeItem(at: output) }
        let contents = try KMNativeBackup.read(url: output)
        #expect(contents.artifacts.count == 2)

        let restored = try KMSQLiteStore(directory: directory.appendingPathComponent("restored"))
        try await restored.importBackup(from: output)
        #expect(!before.isEmpty)
        #expect(try await restored.transactions(matching: .init(limit: nil)) == before)
        #expect(try restored.importedRecords().map(\.id) == records.map(\.id))
        for (path, bytes) in contents.artifacts {
            #expect(path.hasPrefix("artifacts/"))
            #expect(!bytes.isEmpty)
        }
    }

    @Test func v1ContainerStillRestoresAndMatchesV2() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await makeSource(in: directory)
        let before = try await source.transactions(matching: .init(limit: nil))
        let records = try source.importedRecords()
        let v3URL = try await source.exportNativeBackup(); defer { try? FileManager.default.removeItem(at: v3URL) }
        let v3 = try KMNativeBackup.read(url: v3URL)
        // Real v1 backups predate v3 deduplication, so household.sqlite carries embedded artifact payloads.
        let sourceDBURL = directory.appendingPathComponent("source/\(try source.profile().current.uuidString)/household.sqlite")
        let embeddedDB = try Data(contentsOf: sourceDBURL)
        let rawArtifacts = try KMStoreDatabase(url: sourceDBURL).artifacts()
        let v1Artifacts = rawArtifacts.map { ("artifacts/\(Data($0.0.utf8).map { String(format: "%02x", $0) }.joined())", $0.1) }

        let v1Bytes = try LegacyNativeBackupV1.package(entries: [("household.sqlite", embeddedDB)] + v1Artifacts, exportedAt: v3.exportedAt)
        #expect(v1Bytes.prefix(8) == Data("KMIOB001".utf8))
        #expect(v1Bytes.prefix(4) != zipSignature)
        let v1 = directory.appendingPathComponent("legacy.kmib")
        try v1Bytes.write(to: v1)

        let parsed = try KMNativeBackup.read(url: v1)
        #expect(parsed.formatVersion == KMNativeBackup.legacyFormatVersion)
        #expect(parsed.database == embeddedDB)
        #expect(parsed.artifacts.map(\.0) == v3.artifacts.map(\.0))
        #expect(parsed.artifacts.map(\.1) == v3.artifacts.map(\.1))

        let restored = try KMSQLiteStore(directory: directory.appendingPathComponent("restored"))
        try await restored.importBackup(from: v1)
        #expect(try await restored.transactions(matching: .init(limit: nil)) == before)
        #expect(try restored.importedRecords().map(\.id) == records.map(\.id))
        for (id, bytes) in rawArtifacts {
            #expect(try restored.originalArtifact(id: id) == bytes)
        }
    }

    @Test func v2BackupWithEmbeddedPayloadsStillRestoresAndMatchesV3() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await makeSource(in: directory)
        let before = try await source.transactions(matching: .init(limit: nil))
        let records = try source.importedRecords()
        let v3URL = try await source.exportNativeBackup(); defer { try? FileManager.default.removeItem(at: v3URL) }
        let v3 = try KMNativeBackup.read(url: v3URL)
        let sourceDBURL = directory.appendingPathComponent("source/\(try source.profile().current.uuidString)/household.sqlite")
        let embeddedDB = try Data(contentsOf: sourceDBURL)
        let rawArtifacts = try KMStoreDatabase(url: sourceDBURL).artifacts()
        let v2Bytes = try KMNativeBackup.package(database: embeddedDB, artifacts: rawArtifacts, exportedAt: v3.exportedAt, formatVersion: KMNativeBackup.v2FormatVersion)
        let v2URL = directory.appendingPathComponent("legacy-v2.kmib")
        try v2Bytes.write(to: v2URL)

        let parsed = try KMNativeBackup.read(url: v2URL)
        #expect(parsed.formatVersion == 2)
        #expect(parsed.artifacts.count == v3.artifacts.count)

        let restored = try KMSQLiteStore(directory: directory.appendingPathComponent("restored-v2"))
        try await restored.importBackup(from: v2URL)
        #expect(try await restored.transactions(matching: .init(limit: nil)) == before)
        #expect(try restored.importedRecords().map(\.id) == records.map(\.id))
        for (id, bytes) in rawArtifacts {
            #expect(try restored.originalArtifact(id: id) == bytes)
        }
        // v3 deduplicated archive must be smaller than v2 with embedded payloads.
        let v3Size = try FileManager.default.attributesOfItem(atPath: v3URL.path)[.size] as? Int ?? 0
        let v2Size = v2Bytes.count
        #expect(v3Size < v2Size)
    }

    @Test func tamperedOrMalformedZipBackupsAreRejectedWithoutSwitching() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await makeSource(in: directory)
        let output = try await source.exportNativeBackup(); defer { try? FileManager.default.removeItem(at: output) }
        let good = try Data(contentsOf: output), parts = try files(good)
        let databaseIndex = try #require(parts.firstIndex { $0.0 == "household.sqlite" })
        #expect(parts.count == 4)

        func rewrite(_ change: (inout [(String, Data)]) throws -> Void) throws -> Data {
            var copy = parts; try change(&copy); return try KMZipArchive.write(copy)
        }
        var rawFlip = good // a stored byte changes after the CRC-32 was written
        let sqlite = try #require(rawFlip.range(of: Data("SQLite format 3".utf8)))
        rawFlip[sqlite.lowerBound + 40] ^= 1

        func manifestRows(_ manifest: [String: Any]) -> [[String: Any]] { manifest["entries"] as? [[String: Any]] ?? [] }
        var cases: [(String, Data)] = []
        cases.append(("raw byte flipped: CRC-32 mismatch", rawFlip))
        cases.append(("payload changed with a valid CRC-32: sha256 mismatch", try rewrite { files in
            let middle = files[databaseIndex].1.count / 2; files[databaseIndex].1[middle] ^= 1 }))
        cases.append(("manifest sha256 altered", try zipBytes(editManifest(parts) { manifest in
            var rows = manifestRows(manifest); rows[0]["sha256"] = String(repeating: "0", count: 64); manifest["entries"] = rows })))
        cases.append(("manifest size altered", try zipBytes(editManifest(parts) { manifest in
            var rows = manifestRows(manifest); rows[0]["size"] = (rows[0]["size"] as? Int ?? 0) + 1; manifest["entries"] = rows })))
        cases.append(("entry that the manifest does not list", try rewrite { files in files.append(("artifacts/00", Data([1]))) }))
        cases.append(("listed entry missing from the archive", try rewrite { files in files.removeLast() }))
        cases.append(("manifest.json missing", try rewrite { files in files.removeAll { $0.0 == "manifest.json" } }))
        cases.append(("future formatVersion", try zipBytes(editManifest(parts) { $0["formatVersion"] = 4 })))
        cases.append(("v1 formatVersion inside a ZIP", try zipBytes(editManifest(parts) { $0["formatVersion"] = 1 })))
        cases.append(("unknown manifest key", try zipBytes(editManifest(parts) { $0["extra"] = 1 })))
        let renamed: [(String, Data)] = parts.map { part in part.0 == "household.sqlite" ? ("../household.sqlite", part.1) : part }
        cases.append(("unsafe path in archive and manifest", try zipBytes(editManifest(renamed) { manifest in
            var rows = manifestRows(manifest); rows[0]["path"] = "../household.sqlite"; manifest["entries"] = rows })))
        cases.append(("truncated archive", Data(good.dropLast(10))))
        cases.append(("ZIP signature with garbage", zipSignature + Data(repeating: 0, count: 100)))
        cases.append(("v1 magic with garbage", Data("KMIOB001".utf8) + Data(repeating: 0, count: 100)))

        let targetDirectory = directory.appendingPathComponent("target")
        let target = try KMSQLiteStore(directory: targetDirectory)
        try await seed(target)
        let profileBefore = try target.profile()
        let transactionsBefore = try await target.transactions(matching: .init(limit: nil))
        func profileDirectories() throws -> [String] {
            try FileManager.default.contentsOfDirectory(at: targetDirectory, includingPropertiesForKeys: nil)
                .filter { $0.hasDirectoryPath }.map(\.lastPathComponent).sorted()
        }
        let directoriesBefore = try profileDirectories()

        for (name, bytes) in cases {
            let url = directory.appendingPathComponent("case.kmib")
            try Data(bytes).write(to: url)
            await #expect(throws: (any Error).self, Comment(rawValue: name)) { try await target.importBackup(from: url) }
            #expect(try target.profile().current == profileBefore.current, Comment(rawValue: name))
            #expect(try target.profile().previous == profileBefore.previous, Comment(rawValue: name))
            #expect(try await target.transactions(matching: .init(limit: nil)) == transactionsBefore, Comment(rawValue: name))
            #expect(try profileDirectories() == directoriesBefore, Comment(rawValue: name))
        }
    }

    private func zipBytes(_ files: [(String, Data)]) throws -> Data { try KMZipArchive.write(files) }

    @Test func zipArchiveHelperRoundTripsAndRejectsUnsupportedFeatures() throws {
        // CRC-32 check value from the ZIP/PNG specification.
        #expect(KMZipArchive.crc32(Data("123456789".utf8)) == 0xCBF4_3926)
        #expect(KMZipArchive.crc32(Data()) == 0)

        let entries: [(String, Data)] = [("a.txt", Data("hello".utf8)), ("empty", Data()), ("dir/b.bin", Data([0, 255, 7]))]
        let zip = try KMZipArchive.write(entries)
        let read = try files(zip)
        #expect(read.map(\.0) == entries.map(\.0))
        #expect(read.map(\.1) == entries.map(\.1))

        let central = try #require(zip.range(of: Data([0x50, 0x4B, 0x01, 0x02])))
        var deflated = zip; deflated[central.lowerBound + 10] = 8 // compression method: deflate
        #expect(throws: KMZipArchive.Failure.self) { _ = try files(deflated) }
        var encrypted = zip; encrypted[central.lowerBound + 8] |= 1 // general-purpose flag: encrypted
        #expect(throws: KMZipArchive.Failure.self) { _ = try files(encrypted) }
        var commented = zip; commented[commented.count - 2] = 1 // end record claims a comment that is not there
        #expect(throws: KMZipArchive.Failure.self) { _ = try files(commented) }
        #expect(throws: KMZipArchive.Failure.self) { _ = try files(zip.dropLast()) }
        #expect(throws: KMZipArchive.Failure.self) { _ = try KMZipArchive.read(zip, maxEntries: 2, maxEntry: 100, maxTotal: 100) }
        #expect(throws: KMZipArchive.Failure.self) { _ = try KMZipArchive.read(zip, maxEntries: 10, maxEntry: 4, maxTotal: 100) }
        #expect(throws: KMZipArchive.Failure.self) { _ = try KMZipArchive.read(zip, maxEntries: 10, maxEntry: 100, maxTotal: 7) }
    }

    @Test func dictionaryUniqueKeysHelperThrowsOnDuplicate() throws {
        let valid = try Dictionary(kmUniqueKeysWithValues: [("a", 1), ("b", 2)], onDuplicate: KMPortableBackup.invalid())
        #expect(valid == ["a": 1, "b": 2])
        #expect(throws: KMPortableBackup.invalid()) {
            _ = try Dictionary(kmUniqueKeysWithValues: [("a", 1), ("a", 2)], onDuplicate: KMPortableBackup.invalid())
        }
    }

    @Test func duplicateReceiptDraftIdsInDatabaseThrowInvalidDataInsteadOfCrashing() throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let db = try KMStoreDatabase(url: directory.appendingPathComponent("household.sqlite"))
        let draft = KMLocalRecord(
            id: "dup-draft",
            kind: .receiptMetadata,
            value: KMReceiptDraft(
                merchant: "合成店", purchasedDate: "2026-10-14", purchasedTime: nil,
                totalAmountText: "500", categoryId: "food", accountId: "cash",
                items: [], adjustments: [], taxAmountText: "", memo: nil,
                excludedFromSpending: false, taxes: nil),
            updatedAt: Date(timeIntervalSince1970: 1_792_000_000))
        let payload = try KMJSON.encoder().encode(draft)
        try db.sql.execute("INSERT INTO objects(collection,id,ordinal,json) VALUES('receipt-drafts','row-1',0,?)", [.blob(payload)])
        try db.sql.execute("INSERT INTO objects(collection,id,ordinal,json) VALUES('receipt-drafts','row-2',1,?)", [.blob(payload)])
        #expect(throws: KMDataError.invalidData("端末DBの下書き記録が重複しています。")) {
            _ = try db.load()
        }
    }

    @Test func duplicateArtifactIdsInNativeBackupThrowInvalidDataInsteadOfCrashing() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await makeSource(in: directory)
        let output = try await source.exportNativeBackup(); defer { try? FileManager.default.removeItem(at: output) }
        let good = try Data(contentsOf: output)
        var parts = try files(good)
        let databaseIndex = try #require(parts.firstIndex { $0.0 == "household.sqlite" })

        let sqliteURL = directory.appendingPathComponent("tampered.sqlite")
        try parts[databaseIndex].1.write(to: sqliteURL)
        do {
            let sql = try KMSQLite(url: sqliteURL)
            let row = try #require(try sql.rows("SELECT id,metadata,payload FROM artifacts ORDER BY id LIMIT 1").first)
            let artifactId = try row.required("id")
            let metadata = try #require(row.data("metadata"))
            let payload = try #require(row.data("payload"))
            // Rebuild artifacts without a PRIMARY KEY and keep one row so importNativeBackup's
            // re-insert produces two rows with the same ID matching backup.artifacts.count (2).
            try sql.transaction {
                try sql.execute("DROP TABLE artifacts")
                try sql.execute("CREATE TABLE artifacts (id TEXT NOT NULL, metadata BLOB NOT NULL, payload BLOB NOT NULL)")
                try sql.execute("INSERT INTO artifacts(id,metadata,payload) VALUES(?,?,?)",
                    [.text(artifactId), .blob(metadata), .blob(payload)])
            }
        }
        let tamperedDB = try Data(contentsOf: sqliteURL)
        parts[databaseIndex].1 = tamperedDB
        parts = try editManifest(parts) { manifest in
            var rows = manifest["entries"] as? [[String: Any]] ?? []
            if let index = rows.firstIndex(where: { $0["path"] as? String == "household.sqlite" }) {
                rows[index]["size"] = tamperedDB.count
                rows[index]["sha256"] = hex(tamperedDB)
            }
            manifest["entries"] = rows
        }
        let tamperedURL = directory.appendingPathComponent("duplicate-artifacts.kmib")
        try KMZipArchive.write(parts).write(to: tamperedURL)

        let target = try KMSQLiteStore(directory: directory.appendingPathComponent("target"))
        try await seed(target)
        let profileBefore = try target.profile()
        await #expect(throws: KMDataError.self) {
            try await target.importBackup(from: tamperedURL)
        }
        #expect(try target.profile().current == profileBefore.current)
    }
}
