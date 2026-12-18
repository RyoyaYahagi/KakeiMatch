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
    static let currentSchemaVersion = 2
    static let fileName = "backup-manifest.json"

    var schemaVersion: Int = KMLegacyBackupManifest.currentSchemaVersion
    var legacyProfileId: UUID
    var legacyPreviousProfileId: UUID? = nil
    var sourceFingerprint: String? = nil
    var createdAt: Date
    var backupDirectoryName: String
    var files: [KMLegacyBackupFileEntry]
}

/// Output of a verified pre-migration backup.
struct KMLegacyBackupResult: Equatable, Sendable {
    var legacyProfileId: UUID
    var legacyPreviousProfileId: UUID? = nil
    var backupDirectoryURL: URL
    var manifestURL: URL
    var manifest: KMLegacyBackupManifest
    var copiedSQLiteURL: URL
    var copiedPreviousSQLiteURL: URL? = nil
    var reusedExistingBackup: Bool = false
}

/// Requirement ②: Full pre-migration backup of the legacy SQLite profile (including `previous` when present)
/// before any migration read. Never writes to, locks, or modifies any file in the original profile directory.
/// Deduplicates unchanged retries by reusing verified on-disk backups and bounds retention safely.
enum KMLegacySQLiteBackup {
    static let backupsDirectoryName = "migration-backups"
    static let sidecarSuffixes = ["-wal", "-shm", "-journal"]
    static let defaultMaxRetainedBackups = 3

    private struct CopyTarget {
        let source: URL
        let relativeSourcePath: String
        let backupRelativePath: String
    }

    static func createBackup(
        baseDirectory: URL,
        now: Date = Date(),
        maxRetainedBackups: Int = defaultMaxRetainedBackups,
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

        // Resolve optional `previous` profile if present, distinct from `current`, and intact on disk.
        let legacyPreviousProfileId: UUID?
        if let prevId = pointer.previous, prevId != legacyProfileId {
            let prevSQLite = baseDirectory
                .appendingPathComponent(prevId.uuidString, isDirectory: true)
                .appendingPathComponent("household.sqlite")
            legacyPreviousProfileId = fm.fileExists(atPath: prevSQLite.path) ? prevId : nil
        } else {
            legacyPreviousProfileId = nil
        }

        let copyTargets = buildCopyTargets(
            baseDirectory: baseDirectory,
            activePointerURL: activePointerURL,
            legacyProfileId: legacyProfileId,
            legacyPreviousProfileId: legacyPreviousProfileId,
            fileManager: fm
        )

        let backupsRoot = baseDirectory.appendingPathComponent(backupsDirectoryName, isDirectory: true)
        try fm.createDirectory(at: backupsRoot, withIntermediateDirectories: true)

        // Compute live source digests & deterministic fingerprint (strictly read-only).
        let liveSourceEntries: [KMLegacyBackupFileEntry]
        do {
            liveSourceEntries = try copyTargets.map { target in
                let digest = try fileDigest(at: target.source)
                return KMLegacyBackupFileEntry(
                    fileName: target.backupRelativePath,
                    relativeSourcePath: target.relativeSourcePath,
                    byteCount: digest.byteCount,
                    sha256: digest.sha256
                )
            }
        } catch {
            throw KMMigrationError(
                code: .backupCopyFailed,
                message: "移行前バックアップのソース検証に失敗しました。"
            )
        }
        let sourceFingerprint = computeSourceFingerprint(entries: liveSourceEntries)

        // Deduplicate: reuse an existing verified backup if its on-disk files match live source byte-for-byte.
        if afterCopyHookForTesting == nil,
           let reusable = findVerifiedReusableBackup(
               in: backupsRoot,
               legacyProfileId: legacyProfileId,
               legacyPreviousProfileId: legacyPreviousProfileId,
               expectedEntries: liveSourceEntries,
               expectedFingerprint: sourceFingerprint,
               fileManager: fm
           ) {
            pruneRedundantBackups(
                in: backupsRoot,
                protecting: reusable.manifest.backupDirectoryName,
                maxRetained: max(1, maxRetainedBackups),
                fileManager: fm
            )
            return reusable
        }

        let timestamp = formatTimestampUTC(now)
        var directoryName = "\(timestamp)-\(legacyProfileId.uuidString)"
        var backupDirectoryURL = backupsRoot.appendingPathComponent(directoryName, isDirectory: true)
        if fm.fileExists(atPath: backupDirectoryURL.path) {
            directoryName = "\(timestamp)-\(legacyProfileId.uuidString)-\(UUID().uuidString.prefix(8))"
            backupDirectoryURL = backupsRoot.appendingPathComponent(directoryName, isDirectory: true)
        }
        try fm.createDirectory(at: backupDirectoryURL, withIntermediateDirectories: false)

        do {
            for target in copyTargets {
                let destination = backupDirectoryURL.appendingPathComponent(target.backupRelativePath)
                let parentDir = destination.deletingLastPathComponent()
                if parentDir.path != backupDirectoryURL.path {
                    try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                }
                try fm.copyItem(at: target.source, to: destination)
            }

            if let hook = afterCopyHookForTesting {
                try hook(backupDirectoryURL)
            }

            var manifestEntries: [KMLegacyBackupFileEntry] = []
            manifestEntries.reserveCapacity(copyTargets.count)

            for target in copyTargets {
                let destination = backupDirectoryURL.appendingPathComponent(target.backupRelativePath)
                let sourceDigest = try fileDigest(at: target.source)
                let backupDigest = try fileDigest(at: destination)
                guard sourceDigest.byteCount == backupDigest.byteCount,
                      sourceDigest.sha256 == backupDigest.sha256 else {
                    throw KMMigrationError(
                        code: .backupDigestMismatch,
                        message: "バックアップ照合に失敗しました（\(target.backupRelativePath)）。移行を中断します。"
                    )
                }
                manifestEntries.append(
                    KMLegacyBackupFileEntry(
                        fileName: target.backupRelativePath,
                        relativeSourcePath: target.relativeSourcePath,
                        byteCount: backupDigest.byteCount,
                        sha256: backupDigest.sha256
                    )
                )
            }

            let verifiedFingerprint = computeSourceFingerprint(entries: manifestEntries)
            let manifest = KMLegacyBackupManifest(
                schemaVersion: KMLegacyBackupManifest.currentSchemaVersion,
                legacyProfileId: legacyProfileId,
                legacyPreviousProfileId: legacyPreviousProfileId,
                sourceFingerprint: verifiedFingerprint,
                createdAt: now,
                backupDirectoryName: directoryName,
                files: manifestEntries
            )
            let manifestURL = backupDirectoryURL.appendingPathComponent(KMLegacyBackupManifest.fileName)
            try KMJSON.encoder().encode(manifest).write(to: manifestURL, options: .atomic)

            // Prune only AFTER the new backup & manifest are atomically verified on disk.
            pruneRedundantBackups(
                in: backupsRoot,
                protecting: directoryName,
                maxRetained: max(1, maxRetainedBackups),
                fileManager: fm
            )

            let copiedPreviousSQLiteURL: URL? = legacyPreviousProfileId != nil
                ? backupDirectoryURL.appendingPathComponent("previous/household.sqlite")
                : nil

            return KMLegacyBackupResult(
                legacyProfileId: legacyProfileId,
                legacyPreviousProfileId: legacyPreviousProfileId,
                backupDirectoryURL: backupDirectoryURL,
                manifestURL: manifestURL,
                manifest: manifest,
                copiedSQLiteURL: backupDirectoryURL.appendingPathComponent("household.sqlite"),
                copiedPreviousSQLiteURL: copiedPreviousSQLiteURL,
                reusedExistingBackup: false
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

    // MARK: - Target Discovery

    private static func buildCopyTargets(
        baseDirectory: URL,
        activePointerURL: URL,
        legacyProfileId: UUID,
        legacyPreviousProfileId: UUID?,
        fileManager fm: FileManager
    ) -> [CopyTarget] {
        var targets: [CopyTarget] = [
            CopyTarget(
                source: activePointerURL,
                relativeSourcePath: "active.json",
                backupRelativePath: "active.json"
            ),
        ]

        let currentDir = baseDirectory.appendingPathComponent(legacyProfileId.uuidString, isDirectory: true)
        targets.append(
            CopyTarget(
                source: currentDir.appendingPathComponent("household.sqlite"),
                relativeSourcePath: "\(legacyProfileId.uuidString)/household.sqlite",
                backupRelativePath: "household.sqlite"
            )
        )
        for suffix in sidecarSuffixes {
            let fileName = "household.sqlite\(suffix)"
            let sidecarURL = currentDir.appendingPathComponent(fileName)
            if fm.fileExists(atPath: sidecarURL.path) {
                targets.append(
                    CopyTarget(
                        source: sidecarURL,
                        relativeSourcePath: "\(legacyProfileId.uuidString)/\(fileName)",
                        backupRelativePath: fileName
                    )
                )
            }
        }

        if let prevId = legacyPreviousProfileId {
            let prevDir = baseDirectory.appendingPathComponent(prevId.uuidString, isDirectory: true)
            let prevFiles = ["household.sqlite"] + sidecarSuffixes.map { "household.sqlite\($0)" }
            for fileName in prevFiles {
                let prevURL = prevDir.appendingPathComponent(fileName)
                if fm.fileExists(atPath: prevURL.path) {
                    targets.append(
                        CopyTarget(
                            source: prevURL,
                            relativeSourcePath: "\(prevId.uuidString)/\(fileName)",
                            backupRelativePath: "previous/\(fileName)"
                        )
                    )
                }
            }
        }

        return targets
    }

    // MARK: - Fingerprinting & Verified Reuse

    static func computeSourceFingerprint(entries: [KMLegacyBackupFileEntry]) -> String {
        let canonical = entries
            .sorted { $0.relativeSourcePath < $1.relativeSourcePath }
            .map { "\($0.relativeSourcePath)|\($0.byteCount)|\($0.sha256)" }
            .joined(separator: "\n")
        return SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func findVerifiedReusableBackup(
        in backupsRoot: URL,
        legacyProfileId: UUID,
        legacyPreviousProfileId: UUID?,
        expectedEntries: [KMLegacyBackupFileEntry],
        expectedFingerprint: String,
        fileManager fm: FileManager
    ) -> KMLegacyBackupResult? {
        guard let entries = try? fm.contentsOfDirectory(
            at: backupsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let expectedBySource = Dictionary(uniqueKeysWithValues: expectedEntries.map { ($0.relativeSourcePath, $0) })

        let candidates: [(url: URL, manifestURL: URL, manifest: KMLegacyBackupManifest)] = entries.compactMap { dirURL in
            guard (try? dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            let manifestURL = dirURL.appendingPathComponent(KMLegacyBackupManifest.fileName)
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? KMJSON.decoder().decode(KMLegacyBackupManifest.self, from: data) else {
                return nil
            }
            return (dirURL, manifestURL, manifest)
        }
        .sorted { $0.manifest.createdAt > $1.manifest.createdAt }

        for candidate in candidates {
            let manifest = candidate.manifest
            guard manifest.legacyProfileId == legacyProfileId,
                  manifest.legacyPreviousProfileId == legacyPreviousProfileId,
                  manifest.files.count == expectedEntries.count else {
                continue
            }

            let candidateFingerprint = manifest.sourceFingerprint ?? computeSourceFingerprint(entries: manifest.files)
            guard candidateFingerprint == expectedFingerprint else { continue }

            // Re-verify every file on disk inside the candidate backup directory.
            var allIntact = true
            for entry in manifest.files {
                guard let expected = expectedBySource[entry.relativeSourcePath],
                      expected.byteCount == entry.byteCount,
                      expected.sha256 == entry.sha256 else {
                    allIntact = false
                    break
                }
                let backedUpFileURL = candidate.url.appendingPathComponent(entry.fileName)
                guard let onDisk = try? fileDigest(at: backedUpFileURL),
                      onDisk.byteCount == entry.byteCount,
                      onDisk.sha256 == entry.sha256 else {
                    allIntact = false
                    break
                }
            }

            if allIntact {
                let copiedSQLiteURL = candidate.url.appendingPathComponent("household.sqlite")
                guard fm.fileExists(atPath: copiedSQLiteURL.path) else { continue }
                let copiedPreviousSQLiteURL: URL?
                if legacyPreviousProfileId != nil {
                    let prevURL = candidate.url.appendingPathComponent("previous/household.sqlite")
                    guard fm.fileExists(atPath: prevURL.path) else { continue }
                    copiedPreviousSQLiteURL = prevURL
                } else {
                    copiedPreviousSQLiteURL = nil
                }
                return KMLegacyBackupResult(
                    legacyProfileId: legacyProfileId,
                    legacyPreviousProfileId: legacyPreviousProfileId,
                    backupDirectoryURL: candidate.url,
                    manifestURL: candidate.manifestURL,
                    manifest: manifest,
                    copiedSQLiteURL: copiedSQLiteURL,
                    copiedPreviousSQLiteURL: copiedPreviousSQLiteURL,
                    reusedExistingBackup: true
                )
            }
        }

        return nil
    }

    // MARK: - Safe Bounded Retention

    private static func pruneRedundantBackups(
        in backupsRoot: URL,
        protecting protectedDirectoryName: String,
        maxRetained: Int,
        fileManager fm: FileManager
    ) {
        guard let urls = try? fm.contentsOfDirectory(
            at: backupsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var validBackups: [(url: URL, manifest: KMLegacyBackupManifest, fingerprint: String)] = []
        var orphanDirs: [URL] = []

        for url in urls {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let manifestURL = url.appendingPathComponent(KMLegacyBackupManifest.fileName)
            if let data = try? Data(contentsOf: manifestURL),
               let manifest = try? KMJSON.decoder().decode(KMLegacyBackupManifest.self, from: data) {
                let fp = manifest.sourceFingerprint ?? computeSourceFingerprint(entries: manifest.files)
                validBackups.append((url, manifest, fp))
            } else if url.lastPathComponent != protectedDirectoryName {
                orphanDirs.append(url)
            }
        }

        // Safety gate: never delete anything unless the protected backup is confirmed valid.
        guard validBackups.contains(where: { $0.url.lastPathComponent == protectedDirectoryName }) else {
            return
        }

        for orphan in orphanDirs {
            try? fm.removeItem(at: orphan)
        }

        validBackups.sort { $0.manifest.createdAt < $1.manifest.createdAt }

        var keepNames: Set<String> = [protectedDirectoryName]
        if maxRetained >= 2, let oldest = validBackups.first {
            keepNames.insert(oldest.url.lastPathComponent)
        }

        var seenFingerprints = Set(
            validBackups
                .filter { keepNames.contains($0.url.lastPathComponent) }
                .map(\.fingerprint)
        )
        for item in validBackups.reversed() where keepNames.count < maxRetained {
            let name = item.url.lastPathComponent
            if keepNames.contains(name) { continue }
            if seenFingerprints.insert(item.fingerprint).inserted {
                keepNames.insert(name)
            }
        }

        for item in validBackups where !keepNames.contains(item.url.lastPathComponent) {
            try? fm.removeItem(at: item.url)
        }
    }

    static func fileDigest(at url: URL) throws -> (byteCount: Int, sha256: String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var totalBytes = 0
        let chunkSize = 1_048_576
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            totalBytes += chunk.count
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (totalBytes, digest)
    }

    static func formatTimestampUTC(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss'Z'"
        return formatter.string(from: date)
    }
}
