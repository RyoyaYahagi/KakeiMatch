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
/// 1. Idempotent no-op if already verified & switched to SwiftData and store files are intact;
///    fails closed (`.migratedStoreMissing`) if migrated state exists without its store directory/files.
/// 2. Full pre-migration backup (including `previous` profile when present) with byte-length + SHA-256 verification
///    and verified deduplication/bounded retention (`KMLegacySQLiteBackup`).
/// 3. Strictly read-only SQLite snapshot extraction from the backup (`KMLegacySQLiteReader`).
/// 4. Staging SwiftData write (`cloudKitDatabase: .none`), container release, fresh disk reopen,
///    and 4-layer verification (`KMMigrationVerifier`) for both `current` and optional `previous`.
/// 5. Pre-cutover verification of `control.revision` and `active.json` against start-of-migration snapshot,
///    atomic move to `swiftdata/<storeUUID>/`, and atomic `storage-state.json` switch (keeping CloudKit `.disabled`).
/// 6. On any error: `storage-state.json` stays untouched, staging/moved dirs are cleaned up, and only a
///    non-sensitive failure code is written to `migration-state.json`.
@MainActor enum KMSwiftDataMigrator {
    static let stagingRootName = "migration-staging"
    static let swiftDataRootName = "swiftdata"

    static func swiftDataStoreDirectory(baseDirectory: URL, storeId: UUID) -> URL {
        baseDirectory
            .appendingPathComponent(swiftDataRootName, isDirectory: true)
            .appendingPathComponent(storeId.uuidString, isDirectory: true)
    }

    static func hasCompleteSwiftDataStore(
        baseDirectory: URL,
        storeId: UUID,
        fileManager: FileManager = .default
    ) -> Bool {
        let storeDir = swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: storeId)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: storeDir.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return false
        }
        let syncStoreURL = storeDir.appendingPathComponent(KMSwiftDataSchema.syncStoreFileName)
        let localStoreURL = storeDir.appendingPathComponent(KMSwiftDataSchema.localStoreFileName)
        return fileManager.fileExists(atPath: syncStoreURL.path)
            && fileManager.fileExists(atPath: localStoreURL.path)
    }

    private static func verifySourceUnchanged(
        expected: KMLegacySourceFingerprint,
        baseDirectory: URL
    ) throws {
        let current: KMLegacySourceFingerprint
        do {
            current = try KMLegacySQLiteReader.captureLiveSourceFingerprint(baseDirectory: baseDirectory)
        } catch {
            throw KMMigrationError(
                code: .sourceChangedDuringMigration,
                message: "移行中に移行元データが変更または参照不可になったため切り替えを中止しました。再試行してください。"
            )
        }
        guard current == expected else {
            throw KMMigrationError(
                code: .sourceChangedDuringMigration,
                message: "移行中に active.json または control.revision が更新されたため切り替えを中止しました。再試行してください。"
            )
        }
    }

    @discardableResult
    static func migrateIfNeeded(
        baseDirectory: URL,
        now: Date = Date(),
        hooks: KMMigrationTestingHooks = KMMigrationTestingHooks()
    ) throws -> KMMigrationOutcome {
        let fm = FileManager.default

        // 0. If storage-state.json already records a SwiftData migration, either no-op when
        //    the active SwiftData store directory & store files are intact, or fail closed —
        //    NEVER silently re-migrate from stale legacy SQLite.
        if let existingState = try KMStorageState.load(from: baseDirectory),
           existingState.expectsSwiftDataStore {
            if existingState.isMigratedToSwiftData,
               let activeStoreId = existingState.swiftDataStoreId,
               hasCompleteSwiftDataStore(baseDirectory: baseDirectory, storeId: activeStoreId, fileManager: fm) {
                return .alreadyMigrated(storeId: activeStoreId)
            }

            let failureState = KMMigrationState(
                status: .failed,
                attemptId: nil,
                legacyProfileId: existingState.legacyProfileId,
                backupDirectoryName: nil,
                failureCode: .migratedStoreMissing,
                updatedAt: now
            )
            try? failureState.saveAtomically(to: baseDirectory)

            throw KMMigrationError(
                code: .migratedStoreMissing,
                message: "SwiftData移行済みの記録がありますが、保存先フォルダまたはストアファイルが見つからないため停止しました。旧SQLiteからの再移行は行いません。"
            )
        }

        let attemptId = UUID()
        let stagingDirectory = baseDirectory
            .appendingPathComponent(stagingRootName, isDirectory: true)
            .appendingPathComponent(attemptId.uuidString, isDirectory: true)
        let stagingSwiftDataDir = stagingDirectory.appendingPathComponent("swiftdata-stage", isDirectory: true)

        var recordedLegacyProfileId: UUID?
        var recordedBackupDirName: String?
        var movedTargetStoreDir: URL?
        var movedPreviousStoreDir: URL?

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
            // Capture start-of-migration fingerprint of live `active.json` + `control.revision`.
            let initialSourceFingerprint = try KMLegacySQLiteReader.captureLiveSourceFingerprint(
                baseDirectory: baseDirectory
            )
            guard case .present(let initialPointerBytes, let initialPointerSHA, _, _) = initialSourceFingerprint.activePointer,
                  let initialRevision = initialSourceFingerprint.controlRevision else {
                throw KMMigrationError(
                    code: .activePointerMissing,
                    message: "移行元の active.json が見つかりません。"
                )
            }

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

            // Confirm the backup + extracted snapshot match the start-of-migration fingerprint.
            let backedUpActiveEntry = backup.manifest.files.first { $0.fileName == "active.json" }
            guard backedUpActiveEntry?.byteCount == initialPointerBytes,
                  backedUpActiveEntry?.sha256 == initialPointerSHA,
                  sourceSnapshot.revision == initialRevision else {
                throw KMMigrationError(
                    code: .sourceChangedDuringMigration,
                    message: "バックアップ作成中に移行元データが更新されたため移行を中止しました。再試行してください。"
                )
            }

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

            // Optional: migrate legacy `previous` profile through the same read-only + 4-layer verified pipeline.
            var stagedPreviousDir: URL?
            var migratedPreviousStoreId: UUID?
            if let prevBackupSQLiteURL = backup.copiedPreviousSQLiteURL,
               let prevLegacyId = backup.legacyPreviousProfileId {
                let prevExtractDir = stagingDirectory.appendingPathComponent("previous-extract", isDirectory: true)
                let prevStageDir = stagingDirectory.appendingPathComponent("swiftdata-previous-stage", isDirectory: true)
                try fm.createDirectory(at: prevExtractDir, withIntermediateDirectories: true)
                try fm.createDirectory(at: prevStageDir, withIntermediateDirectories: true)

                let prevSnapshotSQLiteURL = try KMLegacySQLiteReader.extractSnapshotDatabase(
                    from: prevBackupSQLiteURL,
                    stagingDirectory: prevExtractDir
                )
                let prevSourceSnapshot = try KMLegacySQLiteReader.read(snapshotSQLiteURL: prevSnapshotSQLiteURL)
                do {
                    try KMSwiftDataStore.writeStagingSnapshot(
                        prevSourceSnapshot,
                        legacyProfileId: prevLegacyId,
                        to: prevStageDir,
                        now: now
                    )
                } catch let migrationError as KMMigrationError {
                    throw migrationError
                } catch {
                    throw KMMigrationError(
                        code: .swiftDataWriteFailed,
                        message: "変更前家計簿（previous）のSwiftDataステージング書き込みに失敗しました。"
                    )
                }

                let prevTargetSnapshot: KMLegacySnapshot
                do {
                    prevTargetSnapshot = try KMSwiftDataStore.readStagingSnapshot(from: prevStageDir)
                } catch let migrationError as KMMigrationError {
                    throw migrationError
                } catch {
                    throw KMMigrationError(
                        code: .swiftDataReopenFailed,
                        message: "変更前家計簿（previous）のSwiftData読み戻しに失敗しました。"
                    )
                }

                let prevReport = try KMMigrationVerifier.verify(source: prevSourceSnapshot, target: prevTargetSnapshot)
                guard prevReport.passed else {
                    throw KMMigrationError(
                        code: prevReport.failureCode ?? .verificationFingerprintMismatch,
                        message: "変更前家計簿（previous）の4層照合で不一致を検出したため切り替えを中止しました。"
                    )
                }
                stagedPreviousDir = prevStageDir
                migratedPreviousStoreId = UUID()
            }

            if let hook = hooks.beforeAtomicSwitch {
                try hook()
            }

            // Pre-cutover guard #1: verify `active.json` and `control.revision` did not change during migration.
            try verifySourceUnchanged(expected: initialSourceFingerprint, baseDirectory: baseDirectory)

            // Requirement ③ (Part D): Move verified store(s) to swiftdata/<storeUUID>/ and atomically switch storage-state.json.
            let newStoreId = UUID()
            let swiftDataRoot = baseDirectory.appendingPathComponent(swiftDataRootName, isDirectory: true)
            try fm.createDirectory(at: swiftDataRoot, withIntermediateDirectories: true)
            let finalStoreDir = swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: newStoreId)
            do {
                try fm.moveItem(at: stagingSwiftDataDir, to: finalStoreDir)
                movedTargetStoreDir = finalStoreDir
                if let prevStage = stagedPreviousDir, let prevStoreId = migratedPreviousStoreId {
                    let finalPrevDir = swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: prevStoreId)
                    try fm.moveItem(at: prevStage, to: finalPrevDir)
                    movedPreviousStoreDir = finalPrevDir
                }

                // Pre-cutover guard #2: final check immediately before committing storage-state.json.
                try verifySourceUnchanged(expected: initialSourceFingerprint, baseDirectory: baseDirectory)

                let currentStorageState = (try KMStorageState.load(from: baseDirectory))
                    ?? KMStorageState.initial(legacyProfileId: backup.legacyProfileId, now: now)
                let nextStorageState = currentStorageState.transitioningToSwiftData(
                    storeId: newStoreId,
                    legacyProfileId: backup.legacyProfileId,
                    previousStoreId: migratedPreviousStoreId,
                    legacyPreviousProfileId: backup.legacyPreviousProfileId,
                    verifiedAt: now
                )
                try nextStorageState.saveAtomically(to: baseDirectory)
            } catch let migrationError as KMMigrationError {
                if let moved = movedTargetStoreDir {
                    try? fm.removeItem(at: moved)
                }
                if let movedPrev = movedPreviousStoreDir {
                    try? fm.removeItem(at: movedPrev)
                }
                throw migrationError
            } catch {
                if let moved = movedTargetStoreDir {
                    try? fm.removeItem(at: moved)
                }
                if let movedPrev = movedPreviousStoreDir {
                    try? fm.removeItem(at: movedPrev)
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
