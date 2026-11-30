import Foundation
@testable import KakeiMatch

/// The `.kmib` v1 writer (KMIOB001 container, manifest formatVersion 1) as it shipped before the ZIP
/// container. The app no longer writes v1; tests build v1 files with this to prove they still restore.
@MainActor enum LegacyNativeBackupV1 {
    static func package(database: Data, artifacts: [(String, Data)], exportedAt: Date) throws -> Data {
        var entries: [(String, Data)] = [("household.sqlite", database)]
        entries += artifacts.map { ("artifacts/\(Data($0.0.utf8).map { String(format: "%02x", $0) }.joined())", $0.1) }
        return try package(entries: entries, exportedAt: exportedAt)
    }

    /// `entries` already carry their final paths (`household.sqlite`, `artifacts/<hex>`).
    static func package(entries: [(String, Data)], exportedAt: Date) throws -> Data {
        let manifest = KMNativeBackupManifest(format: KMNativeBackup.format, formatVersion: 1, schemaVersion: KMNativeBackup.schemaVersion, exportedAt: exportedAt,
            entries: entries.map { .init(path: $0.0, size: $0.1.count, sha256: KMNativeBackup.sha256($0.1)) })
        let encoder = KMJSON.encoder(); encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(manifest)
        var result = KMNativeBackup.magic
        let length = UInt32(json.count)
        result.append(contentsOf: [UInt8(length >> 24), UInt8((length >> 16) & 255), UInt8((length >> 8) & 255), UInt8(length & 255)])
        result.append(json)
        for (_, bytes) in entries { result.append(bytes) }
        return result
    }
}
