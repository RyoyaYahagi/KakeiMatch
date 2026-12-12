import Foundation

/// Outcome of a `KMSwiftDataMigrator.migrateIfNeeded` run.
enum KMMigrationOutcome: Equatable, Sendable {
    case alreadyMigrated(storeId: UUID)
    case migrated(storeId: UUID, backupDirectoryName: String, report: KMMigrationVerificationReport)
}

/// Optional failure-injection hooks for deterministic unit tests.
struct KMMigrationTestingHooks: Sendable {
    var afterBackupCopy: (@Sendable (URL) throws -> Void)? = nil
    var afterStagingWrite: (@MainActor @Sendable (URL) throws -> Void)? = nil
    var beforeAtomicSwitch: (@MainActor @Sendable () throws -> Void)? = nil
}

/// Orchestrates the 4-requirement data-preserving migration from legacy SQLite to SwiftData:
/// 1. Idempotent no-op if already verified & switched to SwiftData.
/// 2. Full pre-migration backup with byte-length + SHA-256 verification (`KMLegacySQLiteBackup`).
/// 3. Strictly read-only SQLite snapshot extraction from the backup (`KMLegacySQLiteReader`).
/// 4. Staging SwiftData write (`cloudKitDatabase: .none`), container release, fresh disk reopen,
///    and 4-layer verification (`KMMigrationVerifier`).
/// 5. Atomic move to `swiftdata/<storeUUID>/` and atomic `storage-state.json` switch.
/// 6. On any error: `storage-state.json` stays untouched, staging is removed, and only a
///    non-sensitive failure code is written to `migration-state.json`.
@MainActor enum KMSwiftDataMigrator {
    static let stagingRootName = "migration-staging"
    static let swiftDataRootName = "swiftdata"

    static func swiftDataStoreDirectory(baseDirectory: URL, storeId: UUID) -> URL {
        baseDirectory
            .appendingPathComponent(swiftDataRootName, isDirectory: true)
            .appendingPathComponent(storeId.uuidString, isDirectory: true)
    }

    @discardableResult
    static func migrateIfNeeded(
        baseDirectory: URL,
        now: Date = Date(),
        hooks: KMMigrationTestingHooks = KMMigrationTestingHooks()
    ) throws -> KMMigrationOutcome {
        let fm = FileManager.default

        // 0. Idempotent no-op if already migrated and active SwiftData store directory exists.
        if let existingState = try KMStorageState.load(from: baseDirectory),
           existingState.isMigratedToSwiftData,
           let activeStoreId = existingState.swiftDataStoreId {
            let storeDir = swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: activeStoreId)
            if fm.fileExists(atPath: storeDir.path) {
                return .alreadyMigrated(storeId: activeStoreId)
            }
        }

        let attemptId = UUID()
        let stagingDirectory = baseDirectory
            .appendingPathComponent(stagingRootName, isDirectory: true)
            .appendingPathComponent(attemptId.uuidString, isDirectory: true)
        let stagingSwiftDataDir = stagingDirectory.appendingPathComponent("swiftdata-stage", isDirectory: true)

        var recordedLegacyProfileId: UUID?
        var recordedBackupDirName: String?
        var movedTargetStoreDir: URL?

        func writeMigrationState(status: KMMigrationStatus, failureCode: KMMigrationFailureCode?) {
            let state = KMMigrationState(
                status: status,
                attemptId: attemptId,
                legacyProfileId: recordedLegacyProfileId,
                backupDirectoryName: recordedBackupDirName,
                failureCode: failureCode,
                updatedAt: now
            )
            try? state.saveAtomically(to: baseDirectory)
        }

        writeMigrationState(status: .inProgress, failureCode: nil)

        do {
            // Requirement ②: Pre-migration backup with byte-length & SHA-256 verification.
            let backup = try KMLegacySQLiteBackup.createBackup(
                baseDirectory: baseDirectory,
                now: now,
                afterCopyHookForTesting: hooks.afterBackupCopy
            )
            recordedLegacyProfileId = backup.legacyProfileId
            recordedBackupDirName = backup.manifest.backupDirectoryName

            // Requirement ①: Strictly read-only SQLite snapshot extraction from the backup directory.
            try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            let snapshotSQLiteURL = try KMLegacySQLiteReader.extractSnapshotDatabase(
                from: backup.copiedSQLiteURL,
                stagingDirectory: stagingDirectory
            )
            let sourceSnapshot = try KMLegacySQLiteReader.read(snapshotSQLiteURL: snapshotSQLiteURL)

            // Requirement ③ (Part A): Write to staging SwiftData store with cloudKitDatabase: .none,
            // then release ModelContainer completely before reopening.
            try fm.createDirectory(at: stagingSwiftDataDir, withIntermediateDirectories: true)
            do {
                try KMSwiftDataStore.writeStagingSnapshot(
                    sourceSnapshot,
                    legacyProfileId: backup.legacyProfileId,
                    to: stagingSwiftDataDir,
                    now: now
                )
            } catch let migrationError as KMMigrationError {
                throw migrationError
            } catch {
                throw KMMigrationError(
                    code: .swiftDataWriteFailed,
                    message: "SwiftDataステージングストアへの書き込みに失敗しました。"
                )
            }

            if let hook = hooks.afterStagingWrite {
                try hook(stagingSwiftDataDir)
            }

            // Requirement ③ (Part B): Freshly reopen ModelContainer from disk and read back full snapshot.
            let targetSnapshot: KMLegacySnapshot
            do {
                targetSnapshot = try KMSwiftDataStore.readStagingSnapshot(from: stagingSwiftDataDir)
            } catch let migrationError as KMMigrationError {
                throw migrationError
            } catch {
                throw KMMigrationError(
                    code: .swiftDataReopenFailed,
                    message: "SwiftDataステージングストアの再オープン・読み戻しに失敗しました。"
                )
            }

            // Requirement ③ (Part C): 4-layer verification.
            let report = try KMMigrationVerifier.verify(source: sourceSnapshot, target: targetSnapshot)
            guard report.passed else {
                throw KMMigrationError(
                    code: report.failureCode ?? .verificationFingerprintMismatch,
                    message: "移行後の4層照合で不一致を検出したため切り替えを中止しました。"
                )
            }

            if let hook = hooks.beforeAtomicSwitch {
                try hook()
            }

            // Requirement ③ (Part D): Move verified store to swiftdata/<storeUUID>/ and atomically switch storage-state.json.
            let newStoreId = UUID()
            let swiftDataRoot = baseDirectory.appendingPathComponent(swiftDataRootName, isDirectory: true)
            try fm.createDirectory(at: swiftDataRoot, withIntermediateDirectories: true)
            let finalStoreDir = swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: newStoreId)
            do {
                try fm.moveItem(at: stagingSwiftDataDir, to: finalStoreDir)
                movedTargetStoreDir = finalStoreDir
                let currentStorageState = (try? KMStorageState.load(from: baseDirectory))
                    ?? KMStorageState.initial(legacyProfileId: backup.legacyProfileId, now: now)
                let nextStorageState = currentStorageState.transitioningToSwiftData(
                    storeId: newStoreId,
                    legacyProfileId: backup.legacyProfileId,
                    verifiedAt: now
                )
                try nextStorageState.saveAtomically(to: baseDirectory)
            } catch {
                if let moved = movedTargetStoreDir {
                    try? fm.removeItem(at: moved)
                }
                throw KMMigrationError(
                    code: .atomicSwitchFailed,
                    message: "SwiftDataストアのアトミック切り替えに失敗しました。旧SQLiteが継続されます。"
                )
            }

            // Clean up staging directory after successful switch.
            try? fm.removeItem(at: stagingDirectory)
            writeMigrationState(status: .succeeded, failureCode: nil)

            return .migrated(
                storeId: newStoreId,
                backupDirectoryName: backup.manifest.backupDirectoryName,
                report: report
            )
        } catch let migrationError as KMMigrationError {
            try? fm.removeItem(at: stagingDirectory)
            writeMigrationState(status: .failed, failureCode: migrationError.code)
            throw migrationError
        } catch {
            try? fm.removeItem(at: stagingDirectory)
            writeMigrationState(status: .failed, failureCode: .unknownError)
            throw KMMigrationError(
                code: .unknownError,
                message: "SwiftData移行中に予期しないエラーが発生しました。旧SQLiteが継続されます。"
            )
        }
    }
}
