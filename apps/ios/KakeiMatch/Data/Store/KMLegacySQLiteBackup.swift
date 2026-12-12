import CryptoKit
import Foundation

/// Single file entry recorded inside `backup-manifest.json`.
struct KMLegacyBackupFileEntry: Codable, Equatable, Sendable {
    var fileName: String
    var relativeSourcePath: String
    var byteCount: Int
    var sha256: String
}

/// Verified pre-migration backup manifest written atomically to `backup-manifest.json`.
struct KMLegacyBackupManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let fileName = "backup-manifest.json"

    var schemaVersion: Int = KMLegacyBackupManifest.currentSchemaVersion
    var legacyProfileId: UUID
    var createdAt: Date
    var backupDirectoryName: String
    var files: [KMLegacyBackupFileEntry]
}

/// Output of a verified pre-migration backup.
struct KMLegacyBackupResult: Equatable, Sendable {
    var legacyProfileId: UUID
    var backupDirectoryURL: URL
    var manifestURL: URL
    var manifest: KMLegacyBackupManifest
    var copiedSQLiteURL: URL
}

/// Requirement ②: Full pre-migration backup of the legacy SQLite profile before any migration read.
/// Never writes to, locks, or modifies any file in the original profile directory.
enum KMLegacySQLiteBackup {
    static let backupsDirectoryName = "migration-backups"
    static let sidecarSuffixes = ["-wal", "-shm", "-journal"]

    static func createBackup(
        baseDirectory: URL,
        now: Date = Date(),
        afterCopyHookForTesting: ((URL) throws -> Void)? = nil
    ) throws -> KMLegacyBackupResult {
        let fm = FileManager.default
        let activePointerURL = baseDirectory.appendingPathComponent("active.json")
        guard fm.fileExists(atPath: activePointerURL.path) else {
            throw KMMigrationError(
                code: .activePointerMissing,
                message: "移行元の active.json が見つかりません。"
            )
        }
        let pointerData: Data
        let pointer: KMSQLiteStore.ProfilePointer
        do {
            pointerData = try Data(contentsOf: activePointerURL)
            pointer = try KMJSON.decoder().decode(KMSQLiteStore.ProfilePointer.self, from: pointerData)
        } catch {
            throw KMMigrationError(
                code: .activePointerMissing,
                message: "移行元の active.json を読み取れません。"
            )
        }

        let legacyProfileId = pointer.current
        let profileDirectory = baseDirectory.appendingPathComponent(legacyProfileId.uuidString, isDirectory: true)
        let sourceSQLiteURL = profileDirectory.appendingPathComponent("household.sqlite")
        guard fm.fileExists(atPath: sourceSQLiteURL.path) else {
            throw KMMigrationError(
                code: .legacyFileMissing,
                message: "移行元の household.sqlite が見つかりません。"
            )
        }

        let backupsRoot = baseDirectory.appendingPathComponent(backupsDirectoryName, isDirectory: true)
        try fm.createDirectory(at: backupsRoot, withIntermediateDirectories: true)

        let timestamp = formatTimestampUTC(now)
        var directoryName = "\(timestamp)-\(legacyProfileId.uuidString)"
        var backupDirectoryURL = backupsRoot.appendingPathComponent(directoryName, isDirectory: true)
        if fm.fileExists(atPath: backupDirectoryURL.path) {
            directoryName = "\(timestamp)-\(legacyProfileId.uuidString)-\(UUID().uuidString.prefix(8))"
            backupDirectoryURL = backupsRoot.appendingPathComponent(directoryName, isDirectory: true)
        }
        try fm.createDirectory(at: backupDirectoryURL, withIntermediateDirectories: false)

        // Build list of (sourceURL, relativeSourcePath, destinationFileName)
        var copyTargets: [(source: URL, relativeSourcePath: String, fileName: String)] = [
            (activePointerURL, "active.json", "active.json"),
            (sourceSQLiteURL, "\(legacyProfileId.uuidString)/household.sqlite", "household.sqlite"),
        ]
        for suffix in sidecarSuffixes {
            let fileName = "household.sqlite\(suffix)"
            let sidecarURL = profileDirectory.appendingPathComponent(fileName)
            if fm.fileExists(atPath: sidecarURL.path) {
                copyTargets.append((sidecarURL, "\(legacyProfileId.uuidString)/\(fileName)", fileName))
            }
        }

        do {
            for target in copyTargets {
                let destination = backupDirectoryURL.appendingPathComponent(target.fileName)
                try fm.copyItem(at: target.source, to: destination)
            }

            if let hook = afterCopyHookForTesting {
                try hook(backupDirectoryURL)
            }

            var manifestEntries: [KMLegacyBackupFileEntry] = []
            manifestEntries.reserveCapacity(copyTargets.count)

            for target in copyTargets {
                let destination = backupDirectoryURL.appendingPathComponent(target.fileName)
                let sourceDigest = try fileDigest(at: target.source)
                let backupDigest = try fileDigest(at: destination)
                guard sourceDigest.byteCount == backupDigest.byteCount,
                      sourceDigest.sha256 == backupDigest.sha256 else {
                    throw KMMigrationError(
                        code: .backupDigestMismatch,
                        message: "バックアップ照合に失敗しました（\(target.fileName)）。移行を中断します。"
                    )
                }
                manifestEntries.append(
                    KMLegacyBackupFileEntry(
                        fileName: target.fileName,
                        relativeSourcePath: target.relativeSourcePath,
                        byteCount: backupDigest.byteCount,
                        sha256: backupDigest.sha256
                    )
                )
            }

            let manifest = KMLegacyBackupManifest(
                schemaVersion: KMLegacyBackupManifest.currentSchemaVersion,
                legacyProfileId: legacyProfileId,
                createdAt: now,
                backupDirectoryName: directoryName,
                files: manifestEntries
            )
            let manifestURL = backupDirectoryURL.appendingPathComponent(KMLegacyBackupManifest.fileName)
            try KMJSON.encoder().encode(manifest).write(to: manifestURL, options: .atomic)

            return KMLegacyBackupResult(
                legacyProfileId: legacyProfileId,
                backupDirectoryURL: backupDirectoryURL,
                manifestURL: manifestURL,
                manifest: manifest,
                copiedSQLiteURL: backupDirectoryURL.appendingPathComponent("household.sqlite")
            )
        } catch let migrationError as KMMigrationError {
            try? fm.removeItem(at: backupDirectoryURL)
            throw migrationError
        } catch {
            try? fm.removeItem(at: backupDirectoryURL)
            throw KMMigrationError(
                code: .backupCopyFailed,
                message: "移行前バックアップの作成に失敗しました。"
            )
        }
    }

    static func fileDigest(at url: URL) throws -> (byteCount: Int, sha256: String) {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (data.count, digest)
    }

    static func formatTimestampUTC(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss'Z'"
        return formatter.string(from: date)
    }
}
