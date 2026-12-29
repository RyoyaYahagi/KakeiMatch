import Foundation
import CryptoKit

struct KMNativeBackupManifest: Codable, Sendable {
    struct Entry: Codable, Sendable { var path: String; var size: Int; var sha256: String }
    var format: String
    var formatVersion: Int
    var schemaVersion: Int
    var exportedAt: Date
    var entries: [Entry]
}

struct KMNativeBackupContents: Sendable {
    var exportedAt: Date
    var database: Data
    var artifacts: [(String, Data)]
    var formatVersion: Int = KMNativeBackup.formatVersion
}

/// iOS-only backup container. Its extension and manifest discriminator are intentionally distinct
/// from the PWA KMATCHB1/.kmb format.
///
/// - formatVersion 3 (written): a standard ZIP with stored entries `manifest.json`, `household.sqlite`
///   (with `artifacts.payload` stripped so originals are stored only once), and `artifacts/<hex>`.
/// - formatVersion 2 (read only): earlier ZIP where `household.sqlite` also embedded `artifacts.payload`.
/// - formatVersion 1 (read only): the earlier `KMIOB001` container, kept so existing backups restore.
///
/// The format is picked by the first bytes of the file and manifest `formatVersion`. The manifest lists
/// every entry except itself, and each entry is checked against its sha256 in all versions.
enum KMNativeBackup {
    /// v1 container magic.
    static let magic = Data("KMIOB001".utf8)
    /// v2/v3 container signature: the first ZIP local file header.
    static let zipSignature = Data([0x50, 0x4B, 0x03, 0x04])
    static let manifestPath = "manifest.json"
    static let format = "kakeimatch-ios-native-backup"
    static let formatVersion = 3
    static let v2FormatVersion = 2
    static let legacyFormatVersion = 1
    static let schemaVersion = 1
    static let maxManifest = 2 * 1024 * 1024
    static let maxEntry = 128 * 1024 * 1024
    static let maxTotal = 256 * 1024 * 1024
    static let maxEntries = 10_000
    /// ZIP headers: a local and a central header per entry (paths are at most 256 bytes), plus the end record.
    private static let maxZipOverhead = (maxEntries + 1) * (30 + 46 + 2 * 256) + 22

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// True when the leading bytes belong to a native backup (v1 container or v2/v3 ZIP), not the PWA `.kmb`.
    static func isNativeBackup(prefix: Data) -> Bool { prefix.starts(with: magic) || prefix.starts(with: zipSignature) }

    static func decodeArtifactPath(_ component: String) -> String? {
        guard component.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(component.count / 2)
        var index = component.startIndex
        while index < component.endIndex {
            let next = component.index(index, offsetBy: 2)
            guard let byte = UInt8(component[index..<next], radix: 16) else { return nil }
            bytes.append(byte); index = next
        }
        return String(data: Data(bytes), encoding: .utf8)
    }

    static func package(database: Data, artifacts: [(String, Data)], exportedAt: Date, formatVersion: Int = Self.formatVersion) throws -> Data {
        guard formatVersion == Self.formatVersion || formatVersion == Self.v2FormatVersion else {
            throw KMDataError.unsupported("このiOSバックアップ形式は未対応です。データは変更されていません。")
        }
        var entries: [(String, Data)] = [("household.sqlite", database)]
        entries += artifacts.map { ("artifacts/\(Data($0.0.utf8).map { String(format: "%02x", $0) }.joined())", $0.1) }
        let paths = entries.map(\.0)
        guard entries.count <= maxEntries else {
            throw KMDataError.invalidData("バックアップの項目数が上限（\(maxEntries.formatted())件）を超えています。不要なレシート写真を整理してからお試しください。")
        }
        guard Set(paths).count == paths.count, paths.allSatisfy(KMPortableBackup.safePath) else {
            throw KMPortableBackup.invalid()
        }
        if let oversized = entries.first(where: { $0.1.count > maxEntry }) {
            let mb = max(1, (oversized.1.count + 1024 * 1024 - 1) / (1024 * 1024))
            let limitMB = maxEntry / (1024 * 1024)
            throw KMDataError.invalidData("バックアップ内の1項目（約\(mb)MB）が上限（\(limitMB)MB）を超えています。不要なレシート写真を整理してからお試しください。")
        }
        let total = entries.reduce(0) { $0 + $1.1.count }
        guard total <= maxTotal else {
            let mb = max(1, (total + 1024 * 1024 - 1) / (1024 * 1024))
            let limitMB = maxTotal / (1024 * 1024)
            throw KMDataError.invalidData("バックアップの合計容量（約\(mb)MB）が上限（\(limitMB)MB）を超えています。不要なレシート写真を整理してからお試しください。")
        }
        let manifest = KMNativeBackupManifest(format: format, formatVersion: formatVersion, schemaVersion: schemaVersion, exportedAt: exportedAt,
            entries: entries.map { .init(path: $0.0, size: $0.1.count, sha256: sha256($0.1)) })
        let encoder = KMJSON.encoder(); encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(manifest)
        guard json.count <= maxManifest else {
            throw KMDataError.invalidData("バックアップの管理情報が上限（\(maxManifest / (1024 * 1024))MB）を超えています。")
        }
        do { return try KMZipArchive.write([(manifestPath, json)] + entries) }
        catch is KMZipArchive.Failure { throw KMPortableBackup.invalid() }
    }

    static func read(url: URL) throws -> KMNativeBackupContents {
        let properties = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard properties.isRegularFile == true, let size = properties.fileSize, size >= 12, size <= maxTotal + maxManifest + 12 + maxZipOverhead else { throw KMPortableBackup.invalid() }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        if data.starts(with: magic) { return try readContainerV1(data) }
        if data.starts(with: zipSignature) { return try readZip(data) }
        throw KMPortableBackup.invalid()
    }

    private static func readZip(_ data: Data) throws -> KMNativeBackupContents {
        let files: [(String, Data)]
        do { files = try KMZipArchive.read(data, maxEntries: maxEntries + 1, maxEntry: maxEntry, maxTotal: maxTotal + maxManifest) }
        catch is KMZipArchive.Failure { throw KMPortableBackup.invalid() }
        guard let manifestData = files.first(where: { $0.0 == manifestPath })?.1, manifestData.count <= maxManifest else { throw KMPortableBackup.invalid() }
        let (manifest, rows) = try decodeManifest(manifestData, allowedVersions: [v2FormatVersion, formatVersion])
        let expected = try validatedRows(rows)
        let payloads = files.filter { $0.0 != manifestPath }
        // KMZipArchive.read rejects duplicate names, so the dictionary cannot trap.
        let byPath = Dictionary(uniqueKeysWithValues: payloads)
        guard payloads.count == expected.count else { throw KMPortableBackup.invalid() }
        var ordered: [(String, Data)] = []
        for row in expected {
            guard let payload = byPath[row.path], payload.count == row.size else { throw KMPortableBackup.invalid() }
            guard sha256(payload) == row.sha256 else { throw KMDataError.invalidData("バックアップのチェックサムが一致しません。") }
            ordered.append((row.path, payload))
        }
        return try contents(manifest: manifest, payloads: ordered)
    }

    private static func readContainerV1(_ data: Data) throws -> KMNativeBackupContents {
        let manifestSize = data[8..<12].reduce(0) { $0 * 256 + Int($1) }
        guard manifestSize > 0, manifestSize <= maxManifest, 12 + manifestSize <= data.count else { throw KMPortableBackup.invalid() }
        let manifestData = data.subdata(in: 12..<12 + manifestSize)
        let (manifest, rows) = try decodeManifest(manifestData, allowedVersions: [legacyFormatVersion])
        var offset = 12 + manifestSize
        var payloads: [(String, Data)] = []
        for row in try validatedRows(rows) {
            guard row.size <= data.count - offset else { throw KMPortableBackup.invalid() }
            let payload = data.subdata(in: offset..<offset + row.size); offset += row.size
            guard sha256(payload) == row.sha256 else { throw KMDataError.invalidData("バックアップのチェックサムが一致しません。") }
            payloads.append((row.path, payload))
        }
        guard offset == data.count else { throw KMPortableBackup.invalid() }
        return try contents(manifest: manifest, payloads: payloads)
    }

    /// The manifest must be exactly the known shape and one of the supported format versions; anything else is unsupported, not corrupt.
    private static func decodeManifest(_ manifestData: Data, allowedVersions: Set<Int>) throws -> (KMNativeBackupManifest, [[String: Any]]) {
        guard let json = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
              Set(json.keys) == Set(["format", "formatVersion", "schemaVersion", "exportedAt", "entries"]),
              let format = json["format"] as? String, format == Self.format,
              let formatVersion = json["formatVersion"] as? Int, allowedVersions.contains(formatVersion),
              let schema = json["schemaVersion"] as? Int, schema == schemaVersion,
              let entryRows = json["entries"] as? [[String: Any]], !entryRows.isEmpty, entryRows.count <= maxEntries else {
            throw KMDataError.unsupported("このiOSバックアップ形式は未対応です。データは変更されていません。")
        }
        return (try KMJSON.decoder().decode(KMNativeBackupManifest.self, from: manifestData), entryRows)
    }

    private static func validatedRows(_ rows: [[String: Any]]) throws -> [KMNativeBackupManifest.Entry] {
        var seen = Set<String>(), total = 0
        var result: [KMNativeBackupManifest.Entry] = []
        for row in rows {
            guard Set(row.keys) == Set(["path", "size", "sha256"]),
                  let path = row["path"] as? String, KMPortableBackup.safePath(path), seen.insert(path).inserted,
                  let count = row["size"] as? Int, count >= 0, count <= maxEntry,
                  let hash = row["sha256"] as? String, hash.count == 64 else { throw KMPortableBackup.invalid() }
            total += count
            guard total <= maxTotal else { throw KMPortableBackup.invalid() }
            result.append(.init(path: path, size: count, sha256: hash))
        }
        return result
    }

    /// Callers have already checked every payload against its sha256.
    private static func contents(manifest: KMNativeBackupManifest, payloads: [(String, Data)]) throws -> KMNativeBackupContents {
        guard manifest.entries.count == payloads.count,
              zip(manifest.entries, payloads).allSatisfy({ pair in pair.0.path == pair.1.0 && pair.0.size == pair.1.1.count }),
              let db = payloads.first(where: { $0.0 == "household.sqlite" })?.1,
              payloads.filter({ $0.0 != "household.sqlite" }).allSatisfy({ $0.0.hasPrefix("artifacts/") }) else { throw KMPortableBackup.invalid() }
        return KMNativeBackupContents(exportedAt: manifest.exportedAt, database: db,
            artifacts: payloads.filter { $0.0 != "household.sqlite" }.map { ($0.0, $0.1) },
            formatVersion: manifest.formatVersion)
    }
}
