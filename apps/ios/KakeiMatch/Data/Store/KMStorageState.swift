import Foundation

/// Active persistence backend for the household store.
enum KMStorageBackend: String, Codable, Equatable, Sendable {
    case sqlite
    case swiftData = "swift_data"
}

/// Gate state controlling whether CloudKit private database sync is eligible to activate.
/// Remains `.disabled` after migration until explicit user opt-in and non-destructive merge enablement.
enum KMCloudKitGateState: String, Codable, Equatable, Sendable {
    case disabled
    case eligible
}

/// Authoritative pointer persisted atomically in `storage-state.json`.
/// Never contains household financial values or credentials.
struct KMStorageState: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let fileName = "storage-state.json"

    var schemaVersion: Int = KMStorageState.currentSchemaVersion
    var activeBackend: KMStorageBackend = .sqlite
    var legacyProfileId: UUID? = nil
    var legacyPreviousProfileId: UUID? = nil
    var swiftDataStoreId: UUID? = nil
    var previousSwiftDataStoreId: UUID? = nil
    var verificationPassed: Bool = false
    var cloudKitGate: KMCloudKitGateState = .disabled
    var migratedAt: Date? = nil
    var updatedAt: Date = Date()

    var isMigratedToSwiftData: Bool {
        activeBackend == .swiftData && verificationPassed && swiftDataStoreId != nil
    }

    /// True whenever storage-state.json indicates the household has already moved to SwiftData.
    var expectsSwiftDataStore: Bool {
        activeBackend == .swiftData || migratedAt != nil
    }

    static func initial(legacyProfileId: UUID? = nil, now: Date = Date()) -> KMStorageState {
        KMStorageState(
            schemaVersion: currentSchemaVersion,
            activeBackend: .sqlite,
            legacyProfileId: legacyProfileId,
            legacyPreviousProfileId: nil,
            swiftDataStoreId: nil,
            previousSwiftDataStoreId: nil,
            verificationPassed: false,
            cloudKitGate: .disabled,
            migratedAt: nil,
            updatedAt: now
        )
    }

    /// Pure state transition executed ONLY after 4-layer verification passes and the staged store
    /// has been moved to its final `swiftdata/<storeUUID>/` directory.
    /// Does NOT auto-enable CloudKit eligibility; keeps `cloudKitGate` as `.disabled` until explicit opt-in.
    func transitioningToSwiftData(
        storeId: UUID,
        legacyProfileId: UUID,
        previousStoreId: UUID? = nil,
        legacyPreviousProfileId: UUID? = nil,
        verifiedAt: Date
    ) -> KMStorageState {
        var next = self
        next.schemaVersion = Self.currentSchemaVersion
        next.activeBackend = .swiftData
        next.legacyProfileId = legacyProfileId
        next.legacyPreviousProfileId = legacyPreviousProfileId ?? self.legacyPreviousProfileId
        next.previousSwiftDataStoreId = previousStoreId ?? self.swiftDataStoreId
        next.swiftDataStoreId = storeId
        next.verificationPassed = true
        next.cloudKitGate = .disabled
        next.migratedAt = verifiedAt
        next.updatedAt = verifiedAt
        return next
    }

    /// Explicit opt-in transition executed ONLY after verified SwiftData migration and non-destructive merge preflight.
    /// Returns `self` unchanged if SwiftData migration verification has not passed.
    func enablingCloudKitSync(at timestamp: Date = Date()) -> KMStorageState {
        guard isMigratedToSwiftData else { return self }
        var next = self
        next.cloudKitGate = .eligible
        next.updatedAt = timestamp
        return next
    }

    /// Explicit opt-out transition returning the CloudKit gate to `.disabled`.
    func disablingCloudKitSync(at timestamp: Date = Date()) -> KMStorageState {
        var next = self
        next.cloudKitGate = .disabled
        next.updatedAt = timestamp
        return next
    }

    /// Switches active SwiftData store ID (for backup restore or undo) while preserving verification state.
    /// Resets `.eligible` back to `.disabled` by default so a restored snapshot does not silently attach to CloudKit.
    func switchingSwiftDataStore(
        to newStoreId: UUID,
        at timestamp: Date = Date(),
        resetCloudKitGate: Bool = true,
        swapLegacyProfileIds: Bool = false
    ) -> KMStorageState {
        var next = self
        next.previousSwiftDataStoreId = self.swiftDataStoreId
        next.swiftDataStoreId = newStoreId
        if swapLegacyProfileIds {
            next.legacyProfileId = self.legacyPreviousProfileId
            next.legacyPreviousProfileId = self.legacyProfileId
        }
        if resetCloudKitGate && next.cloudKitGate == .eligible {
            next.cloudKitGate = .disabled
        }
        next.updatedAt = timestamp
        return next
    }

    static func fileURL(in baseDirectory: URL) -> URL {
        baseDirectory.appendingPathComponent(fileName)
    }

    static func load(from baseDirectory: URL) throws -> KMStorageState? {
        let url = fileURL(in: baseDirectory)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try KMJSON.decoder().decode(KMStorageState.self, from: data)
    }

    func saveAtomically(to baseDirectory: URL) throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let data = try KMJSON.encoder().encode(self)
        try data.write(to: Self.fileURL(in: baseDirectory), options: .atomic)
    }
}

/// Non-sensitive migration status persisted in `migration-state.json`.
enum KMMigrationStatus: String, Codable, Equatable, Sendable {
    case idle
    case inProgress = "in_progress"
    case succeeded
    case failed
}

/// Non-sensitive diagnostic failure codes for `migration-state.json`.
/// Never embeds merchant names, amounts, account names, or raw file payloads.
enum KMMigrationFailureCode: String, Codable, Equatable, Sendable {
    case activePointerMissing = "active_pointer_missing"
    case legacyFileMissing = "legacy_file_missing"
    case migratedStoreMissing = "migrated_store_missing"
    case sourceChangedDuringMigration = "source_changed_during_migration"
    case backupCopyFailed = "backup_copy_failed"
    case backupDigestMismatch = "backup_digest_mismatch"
    case sqliteSnapshotFailed = "sqlite_snapshot_failed"
    case unsupportedSchemaVersion = "unsupported_schema_version"
    case legacyReadFailed = "legacy_read_failed"
    case swiftDataWriteFailed = "swiftdata_write_failed"
    case swiftDataReopenFailed = "swiftdata_reopen_failed"
    case verificationCountMismatch = "verification_count_mismatch"
    case verificationAmountMismatch = "verification_amount_mismatch"
    case verificationFingerprintMismatch = "verification_fingerprint_mismatch"
    case verificationArtifactMismatch = "verification_artifact_mismatch"
    case verificationProvenanceMismatch = "verification_provenance_mismatch"
    case verificationReferentialMismatch = "verification_referential_mismatch"
    case atomicSwitchFailed = "atomic_switch_failed"
    case unknownError = "unknown_error"
}

/// Persisted state of the latest migration attempt (`migration-state.json`).
/// Strictly excludes sensitive household values.
struct KMMigrationState: Codable, Equatable, Sendable {
    static let fileName = "migration-state.json"

    var status: KMMigrationStatus
    var attemptId: UUID?
    var legacyProfileId: UUID?
    var backupDirectoryName: String?
    var failureCode: KMMigrationFailureCode?
    var updatedAt: Date

    static func fileURL(in baseDirectory: URL) -> URL {
        baseDirectory.appendingPathComponent(fileName)
    }

    static func load(from baseDirectory: URL) throws -> KMMigrationState? {
        let url = fileURL(in: baseDirectory)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try KMJSON.decoder().decode(KMMigrationState.self, from: data)
    }

    func saveAtomically(to baseDirectory: URL) throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let data = try KMJSON.encoder().encode(self)
        try data.write(to: Self.fileURL(in: baseDirectory), options: .atomic)
    }
}

/// Typed migration error carrying a non-sensitive failure code suitable for `migration-state.json`.
struct KMMigrationError: Error, Equatable, LocalizedError, Sendable {
    var code: KMMigrationFailureCode
    var message: String
    var errorDescription: String? { message }
}
