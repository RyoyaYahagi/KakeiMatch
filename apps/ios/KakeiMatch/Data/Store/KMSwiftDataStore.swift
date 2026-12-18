import CryptoKit
import Foundation
import SQLite3
import SwiftData

/// SwiftData-backed household repository store conforming to `KMHouseholdBackupStore`.
/// Uses a single multi-configuration `ModelContainer` separating synced household data (`household-sync.store`)
/// from device-local data (`household-local.store`, always `cloudKitDatabase: .none`), routes all
/// `ModelConfiguration` creation exclusively through `KMCloudKitGate`, and persists via diff-based upsert
/// inside a single atomic `ModelContext` transaction.
@MainActor final class KMSwiftDataStore: KMHouseholdBackupStore {
    /// Lightweight read-only SQLite connection tracking `PRAGMA data_version` on a `.store` file so
    /// external writes from another `ModelContainer`, extension, or process are detected deterministically
    /// even when CoreData's `NSPersistentStoreCoordinator` row cache (`NSSQLRowCache`) is still warm.
    private final class SQLiteDataVersionWatcher {
        private var db: OpaquePointer?
        private var lastVersion: Int64?

        init?(url: URL) {
            var handle: OpaquePointer?
            let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil)
            guard rc == SQLITE_OK, let handle else {
                if let handle { sqlite3_close_v2(handle) }
                return nil
            }
            sqlite3_busy_timeout(handle, 1000)
            self.db = handle
            self.lastVersion = Self.queryDataVersion(db: handle)
        }

        deinit {
            if let db {
                sqlite3_close_v2(db)
            }
        }

        func currentVersion() -> Int64? {
            guard let db else { return nil }
            return Self.queryDataVersion(db: db)
        }

        func hasExternalChange() -> Bool {
            hasExternalChange(since: lastVersion)
        }

        func hasExternalChange(since baseline: Int64?) -> Bool {
            guard let current = currentVersion(), let baseline else { return true }
            return current != baseline
        }

        func markSynchronized(to version: Int64?) {
            lastVersion = version
        }

        func acknowledgeOwnCommit() {
            guard let current = currentVersion() else { return }
            lastVersion = current
        }

        private static func queryDataVersion(db: OpaquePointer) -> Int64? {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA data_version;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else {
                return nil
            }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    let baseDirectory: URL
    private var cloudKitPolicy: KMCloudKitPolicy
    private let queue = KMSerialQueue()

    private(set) var storageState: KMStorageState
    private(set) var syncCloudKitDecision: KMCloudKitDatabaseDecision

    private var activeStoreId: UUID
    private var container: ModelContainer?
    private var cachedDiskReadContainer: (storeId: UUID, syncVersion: Int64, localVersion: Int64, container: ModelContainer)?
    private var syncVersionWatcher: SQLiteDataVersionWatcher?
    private var localVersionWatcher: SQLiteDataVersionWatcher?
    private var cachedStore: KMInMemoryStore?
    private var cachedObservedSnapshot: ObservedStoreSnapshot?
    private var cachedReconciledSourceIds: (storeId: UUID, sourceIds: KMReconciledSourceIds?)?
    private var cachedReconciledImpact: (storeId: UUID, revision: Int, impact: KMReconciledImportImpact?)?

    /// Internal failure-injection hook invoked inside `withTransactionContext` immediately before `context.save()`.
    var beforeCommitSaveForTesting: (@MainActor () throws -> Void)?
    var afterCommitSaveForTesting: (@MainActor () throws -> Void)?

    init(baseDirectory: URL, cloudKitPolicy: KMCloudKitPolicy = .disabled) throws {
        self.baseDirectory = baseDirectory
        self.cloudKitPolicy = cloudKitPolicy
        guard let state = try KMStorageState.load(from: baseDirectory),
              state.isMigratedToSwiftData,
              let storeId = state.swiftDataStoreId else {
            throw KMDataError.notFound("有効なSwiftData家計簿がありません。")
        }
        guard KMSwiftDataMigrator.hasCompleteSwiftDataStore(baseDirectory: baseDirectory, storeId: storeId) else {
            throw KMMigrationError(
                code: .migratedStoreMissing,
                message: "SwiftData家計簿ディレクトリまたはストアファイルが見つかりません。"
            )
        }
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: storeId)
        let decision = KMCloudKitGate.resolve(role: .householdSync, state: state, policy: cloudKitPolicy)
        let container = try Self.makeContainer(
            storeDirectory: storeDir,
            role: .householdSync,
            state: state,
            policy: cloudKitPolicy
        )

        self.storageState = state
        self.syncCloudKitDecision = decision
        self.activeStoreId = storeId
        self.container = container
        self.syncVersionWatcher = SQLiteDataVersionWatcher(
            url: storeDir.appendingPathComponent(KMSwiftDataSchema.syncStoreFileName)
        )
        self.localVersionWatcher = SQLiteDataVersionWatcher(
            url: storeDir.appendingPathComponent(KMSwiftDataSchema.localStoreFileName)
        )

        let readContext = Self.makeReadContext(in: container)
        let readResult = try Self.readSnapshotState(in: readContext)
        self.cachedStore = readResult.snapshot.toInMemoryStore()
        self.cachedObservedSnapshot = readResult.observed
    }

    var hasPreviousProfile: Bool {
        guard let state = try? KMStorageState.load(from: baseDirectory) else { return false }
        if let prevId = state.previousSwiftDataStoreId,
           KMSwiftDataMigrator.hasCompleteSwiftDataStore(baseDirectory: baseDirectory, storeId: prevId) {
            return true
        }
        return legacyPreviousSQLiteURL(for: state) != nil
    }

    /// Fallback for stores migrated before `previous` migration was added:
    /// resolves `active.json`'s `previous` SQLite file if `previousSwiftDataStoreId` is still nil.
    private func legacyPreviousSQLiteURL(for state: KMStorageState) -> (id: UUID, sqliteURL: URL)? {
        guard state.previousSwiftDataStoreId == nil else { return nil }
        let candidateId: UUID? = state.legacyPreviousProfileId ?? {
            let activeURL = baseDirectory.appendingPathComponent("active.json")
            guard let data = try? Data(contentsOf: activeURL),
                  let pointer = try? KMJSON.decoder().decode(KMSQLiteStore.ProfilePointer.self, from: data),
                  let prev = pointer.previous,
                  prev != pointer.current else { return nil }
            return prev
        }()
        guard let prevId = candidateId else { return nil }
        let sqliteURL = baseDirectory
            .appendingPathComponent(prevId.uuidString, isDirectory: true)
            .appendingPathComponent("household.sqlite")
        guard FileManager.default.fileExists(atPath: sqliteURL.path) else { return nil }
        return (prevId, sqliteURL)
    }

    // MARK: - Container & Transaction Helpers

    private static func makeContainer(
        storeDirectory: URL,
        role: KMCloudKitStoreRole,
        state: KMStorageState,
        policy: KMCloudKitPolicy
    ) throws -> ModelContainer {
        let syncConfig = KMCloudKitGate.makeSyncConfiguration(
            storeDirectory: storeDirectory,
            role: role,
            state: state,
            policy: policy
        )
        let localConfig = KMCloudKitGate.makeLocalConfiguration(storeDirectory: storeDirectory)
        return try ModelContainer(
            for: KMSwiftDataSchema.combinedSchema,
            configurations: [syncConfig, localConfig]
        )
    }

    private static func makeReadContext(in container: ModelContainer) -> ModelContext {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    private func installVersionWatchers(for storeDirectory: URL) {
        cachedDiskReadContainer = nil
        syncVersionWatcher = SQLiteDataVersionWatcher(
            url: storeDirectory.appendingPathComponent(KMSwiftDataSchema.syncStoreFileName)
        )
        localVersionWatcher = SQLiteDataVersionWatcher(
            url: storeDirectory.appendingPathComponent(KMSwiftDataSchema.localStoreFileName)
        )
    }

    private func acknowledgeOwnCommit(sync: Bool, local: Bool) {
        if sync {
            syncVersionWatcher?.acknowledgeOwnCommit()
        }
        if local {
            localVersionWatcher?.acknowledgeOwnCommit()
        }
        if sync || local {
            cachedDiskReadContainer = nil
        }
    }

    private func hasExternalDiskChange() -> Bool {
        let syncChanged = syncVersionWatcher?.hasExternalChange() ?? true
        let localChanged = localVersionWatcher?.hasExternalChange() ?? true
        return syncChanged || localChanged
    }

    /// Reopens `self.container` with the active `cloudKitPolicy` after releasing the previous
    /// instance first so two `NSCloudKitMirroringDelegate`s never coexist on the same SQLite file.
    private func reopenActiveContainer() throws -> ModelContainer {
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(
            baseDirectory: baseDirectory,
            storeId: activeStoreId
        )
        let preOpenSync = syncVersionWatcher?.currentVersion()
        let preOpenLocal = localVersionWatcher?.currentVersion()
        self.cachedDiskReadContainer = nil
        self.container = nil
        let refreshed = try Self.makeContainer(
            storeDirectory: storeDir,
            role: .householdSync,
            state: storageState,
            policy: cloudKitPolicy
        )
        self.container = refreshed
        syncVersionWatcher?.markSynchronized(to: preOpenSync)
        localVersionWatcher?.markSynchronized(to: preOpenLocal)
        return refreshed
    }

    /// Detects external SQLite commits (from another `ModelContainer`, extension, or process) via
    /// `PRAGMA data_version` and bypasses CoreData's stale `NSSQLRowCache` deterministically.
    /// - When `syncCloudKitDecision == .none`, reopens `self.container` in place so subsequent reads
    ///   and transactions start with an empty row cache.
    /// - When CloudKit is active, keeps `self.container` intact (preserving `NSCloudKitMirroringDelegate`)
    ///   and returns a version-keyed `.disabled` `ModelContainer` without consuming `lastVersion`.
    private func containerForDiskRead() throws -> ModelContainer {
        if !hasExternalDiskChange(), let active = self.container {
            return active
        }
        if syncCloudKitDecision == .none {
            return try reopenActiveContainer()
        }
        let currentSync = syncVersionWatcher?.currentVersion()
        let currentLocal = localVersionWatcher?.currentVersion()
        if let cached = cachedDiskReadContainer,
           cached.storeId == activeStoreId,
           let currentSync, let currentLocal,
           cached.syncVersion == currentSync,
           cached.localVersion == currentLocal {
            return cached.container
        }
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(
            baseDirectory: baseDirectory,
            storeId: activeStoreId
        )
        let readOnlyContainer = try Self.makeContainer(
            storeDirectory: storeDir,
            role: .householdSync,
            state: storageState,
            policy: .disabled
        )
        if let currentSync, let currentLocal {
            cachedDiskReadContainer = (activeStoreId, currentSync, currentLocal, readOnlyContainer)
        } else {
            cachedDiskReadContainer = nil
        }
        return readOnlyContainer
    }

    /// Refreshes `self.container` before a write transaction when an external SQLite commit occurred
    /// (including in CloudKit mode), ensuring `withTransactionContext` reads current on-disk rows
    /// rather than a stale `NSPersistentStoreCoordinator` row cache (`NSSQLRowCache`).
    private func refreshContainerForWriteIfNeeded() throws -> ModelContainer {
        if !hasExternalDiskChange(), let active = self.container {
            return active
        }
        return try reopenActiveContainer()
    }

    private static func withTransactionContext<T>(
        in container: ModelContainer,
        beforeSave: (@MainActor () throws -> Void)? = nil,
        onBeforeSQLiteSave: (@MainActor () -> Void)? = nil,
        onAfterSQLiteSave: (@MainActor () -> Void)? = nil,
        _ body: (ModelContext) throws -> T
    ) throws -> T {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        do {
            let result = try body(context)
            if let beforeSave {
                try beforeSave()
            }
            if context.hasChanges {
                onBeforeSQLiteSave?()
                try context.save()
                onAfterSQLiteSave?()
            }
            return result
        } catch {
            context.rollback()
            throw error
        }
    }

    // MARK: - Staging, Disk Reopen & Additive CloudKit Merge Helpers

    /// Writes a full `KMLegacySnapshot` into a fresh staging SwiftData store (`cloudKitDatabase: .none`),
    /// saves atomically via a single transaction context, and returns so the `ModelContainer` is released.
    static func writeStagingSnapshot(
        _ snapshot: KMLegacySnapshot,
        legacyProfileId: UUID?,
        to storeDirectory: URL,
        now: Date = Date()
    ) throws {
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        let stagingState = KMStorageState.initial(legacyProfileId: legacyProfileId, now: now)
        let container = try makeContainer(
            storeDirectory: storeDirectory,
            role: .migrationStaging,
            state: stagingState,
            policy: .disabled
        )
        try withTransactionContext(in: container) { context in
            try applySnapshotDiff(
                snapshot,
                legacyProfileId: legacyProfileId,
                in: context,
                deletionScope: .replaceAll,
                artifactSync: .replaceSet(snapshot.artifacts),
                provenanceSync: .replaceSet(snapshot.provenance),
                now: now
            )
        }
    }

    /// Reopens a staging SwiftData store from disk with a brand-new `ModelContainer` (`cloudKitDatabase: .none`)
    /// and reads back the full `KMLegacySnapshot` for 4-layer verification.
    static func readStagingSnapshot(from storeDirectory: URL) throws -> KMLegacySnapshot {
        let stagingState = KMStorageState.initial()
        let container = try makeContainer(
            storeDirectory: storeDirectory,
            role: .migrationStaging,
            state: stagingState,
            policy: .disabled
        )
        let context = makeReadContext(in: container)
        return try readSnapshot(in: context)
    }

    /// Non-destructive additive merge used when enabling iCloud sync on a device whose target
    /// CloudKit-backed store may already contain records added by another device.
    /// Upserts local `household-sync` records by stable `recordId`/`key` WITHOUT deleting any
    /// records that exist only in `targetStoreDirectory` (and is idempotent on re-execution).
    struct SourceSyncTimestamps: Sendable {
        var accounts: [String: Date] = [:]
        var groups: [String: Date] = [:]
        var categories: [String: Date] = [:]
        var payees: [String: Date] = [:]
        var transactions: [String: Date] = [:]
        var transactionTombstones: [String: Date] = [:]
        var receipts: [String: Date] = [:]
        var receiptDrafts: [String: Date] = [:]
        var imports: [String: Date] = [:]
        var statements: [String: Date] = [:]
        var runs: [String: Date] = [:]
        var resolutions: [String: Date] = [:]
        var suspected: [String: Date] = [:]
        var recurring: [String: Date] = [:]
        var payroll: [String: Date] = [:]
        var rules: [String: Date] = [:]
        var ruleOverrides: [String: Date] = [:]
        var singletons: [String: Date] = [:]
        var artifacts: [String: Date] = [:]

        static let empty = SourceSyncTimestamps()
    }

    static func mergeSyncRecords(
        from sourceStoreDirectory: URL,
        into targetStoreDirectory: URL,
        legacyProfileId: UUID? = nil,
        now: Date = Date()
    ) throws {
        let sourceSnapshot = try readStagingSnapshot(from: sourceStoreDirectory)
        let sourceTimestamps = try readSourceSyncTimestamps(from: sourceStoreDirectory)
        let targetConfig = ModelConfiguration(
            KMCloudKitStoreRole.householdSync.rawValue,
            schema: KMSwiftDataSchema.syncSchema,
            url: targetStoreDirectory.appendingPathComponent(KMSwiftDataSchema.syncStoreFileName),
            cloudKitDatabase: .none
        )
        let targetContainer = try ModelContainer(
            for: KMSwiftDataSchema.syncSchema,
            configurations: [targetConfig]
        )
        try withTransactionContext(in: targetContainer) { context in
            try mergeLocalSnapshotIntoSyncContext(
                sourceSnapshot,
                legacyProfileId: legacyProfileId,
                sourceTimestamps: sourceTimestamps,
                in: context,
                now: now
            )
        }
    }

    private static func readLatestTimestamps<Model: PersistentModel>(
        of _: Model.Type,
        in context: ModelContext,
        key: (Model) -> String,
        timestamp: (Model) -> Date,
        where predicate: (Model) -> Bool = { _ in true }
    ) throws -> [String: Date] {
        let rows = try context.fetch(FetchDescriptor<Model>())
        var result: [String: Date] = [:]
        result.reserveCapacity(rows.count)
        for row in rows where predicate(row) {
            let k = key(row)
            let ts = timestamp(row)
            if let existing = result[k] {
                result[k] = max(existing, ts)
            } else {
                result[k] = ts
            }
        }
        return result
    }

    private static func readTransactionSyncTimestamps(
        in context: ModelContext
    ) throws -> (active: [String: Date], tombstones: [String: Date]) {
        let rows = try context.fetch(FetchDescriptor<SDTransaction>())
        var grouped: [String: [SDTransaction]] = [:]
        grouped.reserveCapacity(rows.count)
        for row in rows {
            grouped[row.recordId, default: []].append(row)
        }
        var active: [String: Date] = [:]
        var tombstones: [String: Date] = [:]
        active.reserveCapacity(grouped.count)
        for (recordId, group) in grouped {
            let activeRows = group.filter { $0.deletedAt == nil }
            let maxDeletedAt = group.compactMap(\.deletedAt).max()
            let latestActiveUpdatedAt = activeRows.map(\.updatedAt).max() ?? Date.distantPast
            if let maxDeletedAt, maxDeletedAt >= latestActiveUpdatedAt {
                tombstones[recordId] = maxDeletedAt
            } else if !activeRows.isEmpty {
                active[recordId] = latestActiveUpdatedAt
            }
        }
        return (active: active, tombstones: tombstones)
    }

    private static func readSourceSyncTimestamps(from storeDirectory: URL) throws -> SourceSyncTimestamps {
        let syncConfig = ModelConfiguration(
            KMCloudKitStoreRole.householdSync.rawValue,
            schema: KMSwiftDataSchema.syncSchema,
            url: storeDirectory.appendingPathComponent(KMSwiftDataSchema.syncStoreFileName),
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(
            for: KMSwiftDataSchema.syncSchema,
            configurations: [syncConfig]
        )
        let context = makeReadContext(in: container)
        let txTimestamps = try readTransactionSyncTimestamps(in: context)
        return SourceSyncTimestamps(
            accounts: try readLatestTimestamps(of: SDAccount.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            groups: try readLatestTimestamps(of: SDCategoryGroup.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            categories: try readLatestTimestamps(of: SDCategory.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            payees: try readLatestTimestamps(of: SDPayee.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            transactions: txTimestamps.active,
            transactionTombstones: txTimestamps.tombstones,
            receipts: try readLatestTimestamps(of: SDReceipt.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            receiptDrafts: try readLatestTimestamps(of: SDReceiptDraft.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            imports: try readLatestTimestamps(of: SDStatementImport.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            statements: try readLatestTimestamps(of: SDStatementTransaction.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            runs: try readLatestTimestamps(of: SDReconciliationRun.self, in: context, key: \.recordId, timestamp: \.completedAt),
            resolutions: try readLatestTimestamps(of: SDReconciliationResolution.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            suspected: try readLatestTimestamps(of: SDSuspectedStatement.self, in: context, key: \.statementId, timestamp: \.markedAt),
            recurring: try readLatestTimestamps(of: SDRecurringTransaction.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            payroll: try readLatestTimestamps(of: SDPayrollRecord.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            rules: try readLatestTimestamps(of: SDCategoryLearningRule.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            ruleOverrides: try readLatestTimestamps(of: SDCategoryRuleOverride.self, in: context, key: \.recordId, timestamp: \.updatedAt),
            singletons: try readLatestTimestamps(of: SDSingletonState.self, in: context, key: \.key, timestamp: \.updatedAt),
            artifacts: try readLatestTimestamps(of: SDArtifact.self, in: context, key: \.recordId, timestamp: \.createdAt)
        )
    }

    /// Explicitly opts into CloudKit private sync for an already-verified SwiftData store.
    /// Never wipes remote-device additions: transitions `cloudKitGate` to `.eligible`, pre-opens
    /// the CloudKit-gated container, saves `storage-state.json` atomically, and swaps in memory.
    func enableCloudKitSync(policy: KMCloudKitPolicy, now: Date = Date()) async throws {
        try await serialized {
            let diskState = (try KMStorageState.load(from: baseDirectory)) ?? storageState
            guard diskState.isMigratedToSwiftData, let storeId = diskState.swiftDataStoreId else {
                throw KMDataError.notFound("有効なSwiftData家計簿がありません。")
            }
            let nextState = diskState.enablingCloudKitSync(at: now)
            let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: storeId)
            let decision = KMCloudKitGate.resolve(role: .householdSync, state: nextState, policy: policy)
            let newContainer = try Self.makeContainer(
                storeDirectory: storeDir,
                role: .householdSync,
                state: nextState,
                policy: policy
            )
            try nextState.saveAtomically(to: baseDirectory)
            self.cloudKitPolicy = policy
            self.container = newContainer
            self.activeStoreId = storeId
            self.storageState = nextState
            self.syncCloudKitDecision = decision
            self.installVersionWatchers(for: storeDir)
            self.discardCache()
        }
    }

    // MARK: - Generic Diff-Upsert Engine (CloudKit-Safe, Zero Delete-All)

    private enum CollectionDeletionPolicy {
        case removeUnlisted
        case removeExplicit(Set<String>)
        case preserveAll
    }

    private struct ExplicitDeletionSet {
        var accounts: Set<String> = []
        var groups: Set<String> = []
        var categories: Set<String> = []
        var payees: Set<String> = []
        var transactions: Set<String> = []
        var receipts: Set<String> = []
        var receiptDrafts: Set<String> = []
        var imports: Set<String> = []
        var statements: Set<String> = []
        var runs: Set<String> = []
        var resolutions: Set<String> = []
        var suspected: Set<String> = []
        var recurring: Set<String> = []
        var payroll: Set<String> = []
        var rules: Set<String> = []
        var ruleOverrides: Set<String> = []
    }

    private enum DeletionScope {
        case replaceAll
        case explicit(ExplicitDeletionSet)
        case additiveOnly
    }

    private enum ArtifactSyncMode {
        case replaceSet([KMBackupArtifact])
        case incremental(upserts: [KMBackupArtifact], explicitDeletions: Set<String>)
        case additiveOnly([KMBackupArtifact])
    }

    private enum ProvenanceSyncMode {
        case replaceSet([KMLegacyProvenanceEntry])
        case preserveExisting
    }

    @discardableResult
    private static func assignIfChanged<Value: Equatable>(
        _ target: inout Value,
        to newValue: Value
    ) -> Bool {
        guard target != newValue else { return false }
        target = newValue
        return true
    }

    /// Collapses duplicate rows sharing the same logical key by merging losers into the preferred winner
    /// BEFORE deleting redundant rows (never drops older-only data).
    private static func resolveDuplicates<Model: PersistentModel>(
        _ rows: [Model],
        in context: ModelContext,
        deletionPolicy: CollectionDeletionPolicy,
        modelKey: (Model) -> String,
        isPreferred: (Model, Model) -> Bool,
        mergeDuplicate: ((Model, Model) throws -> Void)? = nil,
        mergeGroup: ((Model, [Model]) throws -> Void)? = nil
    ) throws -> [String: Model] {
        var grouped: [String: [Model]] = [:]
        grouped.reserveCapacity(rows.count)
        for row in rows {
            grouped[modelKey(row), default: []].append(row)
        }
        var existingByKey: [String: Model] = [:]
        existingByKey.reserveCapacity(grouped.count)
        for (key, group) in grouped {
            if group.count == 1, let sole = group.first {
                existingByKey[key] = sole
                continue
            }
            let sorted = group.sorted(by: isPreferred)
            let winner = sorted[0]
            let losers = Array(sorted.dropFirst())
            if let mergeGroup {
                try mergeGroup(winner, losers)
                for loser in losers {
                    // Collapse redundant same-key duplicate rows after merging into winner
                    // (unlisted target-only keys are still preserved by syncCollection's .preserveAll).
                    context.delete(loser)
                }
            } else {
                for loser in losers {
                    try mergeDuplicate?(winner, loser)
                    context.delete(loser)
                }
            }
            existingByKey[key] = winner
        }
        return existingByKey
    }

    private static func verifyObservedRows<Model: PersistentModel>(
        existingRows: [Model],
        touchedKeys: Set<String>,
        expectedByKey: [String: Set<ObservedRowFingerprint>],
        modelKey: (Model) -> String,
        modelFingerprint: (Model) -> ObservedRowFingerprint
    ) throws -> Bool {
        var actualByKey: [String: Set<ObservedRowFingerprint>] = [:]
        actualByKey.reserveCapacity(existingRows.count)
        for row in existingRows {
            actualByKey[modelKey(row), default: []].insert(modelFingerprint(row))
        }
        // Fail closed before any duplicate deletion or overwrite if any key we are writing
        // gained a late duplicate row, changed content (even with older clock-skew updatedAt),
        // or disappeared since this store loaded its cache.
        for key in touchedKeys {
            let actual = actualByKey[key] ?? []
            let expected = expectedByKey[key] ?? []
            if actual != expected {
                throw KMDataError.staleRevision
            }
        }
        var hasUnrelatedDrift = actualByKey.count != expectedByKey.count
        if !hasUnrelatedDrift {
            for (key, actualSet) in actualByKey where !touchedKeys.contains(key) {
                if expectedByKey[key] != actualSet {
                    hasUnrelatedDrift = true
                    break
                }
            }
        }
        return hasUnrelatedDrift
    }

    @discardableResult
    private static func syncCollection<Model: PersistentModel, Target>(
        in context: ModelContext,
        targets: [Target],
        deletionPolicy: CollectionDeletionPolicy,
        expectedRowsByKey: [String: Set<ObservedRowFingerprint>]? = nil,
        modelKey: (Model) -> String,
        targetKey: (Target) -> String,
        modelUpdatedAt: (Model) -> Date,
        modelFingerprint: ((Model) -> ObservedRowFingerprint)? = nil,
        onExpectedDigest: ((String, Data?) -> Void)? = nil,
        isPreferred: ((Model, Model) -> Bool)? = nil,
        mergeDuplicate: ((Model, Model) throws -> Void)? = nil,
        mergeGroup: ((Model, [Model]) throws -> Void)? = nil,
        makeModel: (Target) throws -> Model,
        updateIfChanged: (Model, Target) throws -> Void
    ) throws -> Bool {
        let existingRows = try context.fetch(FetchDescriptor<Model>())
        var hasUnrelatedDrift = false
        var touchedKeysForResolution: Set<String>? = nil
        if let expectedRowsByKey, let modelFingerprint {
            var touchedKeys = Set(targets.map(targetKey))
            switch deletionPolicy {
            case .removeUnlisted:
                for row in existingRows {
                    touchedKeys.insert(modelKey(row))
                }
            case .removeExplicit(let explicitKeys):
                touchedKeys.formUnion(explicitKeys)
            case .preserveAll:
                break
            }
            hasUnrelatedDrift = try verifyObservedRows(
                existingRows: existingRows,
                touchedKeys: touchedKeys,
                expectedByKey: expectedRowsByKey,
                modelKey: modelKey,
                modelFingerprint: modelFingerprint
            )
            touchedKeysForResolution = touchedKeys
        }
        let rowsForResolution: [Model]
        if let touchedKeys = touchedKeysForResolution {
            // Leave untouched keys intact so unobserved late duplicates on other keys are never deleted without verification.
            rowsForResolution = existingRows.filter { touchedKeys.contains(modelKey($0)) }
        } else {
            rowsForResolution = existingRows
        }
        var existingByKey = try resolveDuplicates(
            rowsForResolution,
            in: context,
            deletionPolicy: deletionPolicy,
            modelKey: modelKey,
            isPreferred: { lhs, rhs in
                if let isPreferred {
                    return isPreferred(lhs, rhs)
                }
                if let modelFingerprint {
                    return Self.isPreferredRow(lhs, rhs, updatedAt: modelUpdatedAt, fingerprint: modelFingerprint)
                }
                return modelUpdatedAt(lhs) > modelUpdatedAt(rhs)
            },
            mergeDuplicate: mergeDuplicate,
            mergeGroup: mergeGroup
        )

        var seenTargetKeys = Set<String>()
        seenTargetKeys.reserveCapacity(targets.count)

        for target in targets {
            let key = targetKey(target)
            guard seenTargetKeys.insert(key).inserted else { continue }
            if let existing = existingByKey.removeValue(forKey: key) {
                try updateIfChanged(existing, target)
                if let modelFingerprint, let onExpectedDigest {
                    onExpectedDigest(key, modelFingerprint(existing).contentDigest)
                }
            } else {
                let inserted = try makeModel(target)
                context.insert(inserted)
                if let modelFingerprint, let onExpectedDigest {
                    onExpectedDigest(key, modelFingerprint(inserted).contentDigest)
                }
            }
        }

        switch deletionPolicy {
        case .removeUnlisted:
            for (key, removed) in existingByKey {
                context.delete(removed)
                onExpectedDigest?(key, nil)
            }
        case .removeExplicit(let explicitKeys):
            for key in explicitKeys {
                if let removed = existingByKey.removeValue(forKey: key) {
                    context.delete(removed)
                }
                onExpectedDigest?(key, nil)
            }
        case .preserveAll:
            break
        }
        return hasUnrelatedDrift
    }

    /// Applies ONLY records that actually changed (`delta.upserts` and `delta.deletions`).
    /// Verifies observed on-disk fingerprints for all touched keys before resolving duplicates or writing,
    /// and never touches untouched records (preventing rollback of remote edits or resurrection of remote deletions).
    @discardableResult
    private static func syncDeltaCollection<Model: PersistentModel, Element>(
        in context: ModelContext,
        delta: CollectionDelta<Element>,
        expectedRowsByKey: [String: Set<ObservedRowFingerprint>]? = nil,
        modelKey: (Model) -> String,
        modelUpdatedAt: (Model) -> Date,
        modelFingerprint: ((Model) -> ObservedRowFingerprint)? = nil,
        onExpectedDigest: ((String, Data?) -> Void)? = nil,
        isPreferred: ((Model, Model) -> Bool)? = nil,
        mergeDuplicate: ((Model, Model) throws -> Void)? = nil,
        mergeGroup: ((Model, [Model]) throws -> Void)? = nil,
        softDelete: ((Model) -> Void)? = nil,
        makeModel: (CollectionDelta<Element>.Item) throws -> Model,
        updateIfChanged: (Model, CollectionDelta<Element>.Item) throws -> Void
    ) throws -> Bool {
        guard !delta.isEmpty else { return false }
        let existingRows = try context.fetch(FetchDescriptor<Model>())
        var touchedKeys = Set<String>()
        touchedKeys.reserveCapacity(delta.upserts.count + delta.deletions.count)
        for item in delta.upserts {
            touchedKeys.insert(item.key)
        }
        touchedKeys.formUnion(delta.deletions)

        var hasUnrelatedDrift = false
        if let expectedRowsByKey, let modelFingerprint {
            hasUnrelatedDrift = try verifyObservedRows(
                existingRows: existingRows,
                touchedKeys: touchedKeys,
                expectedByKey: expectedRowsByKey,
                modelKey: modelKey,
                modelFingerprint: modelFingerprint
            )
        }

        let touchedRows = existingRows.filter { touchedKeys.contains(modelKey($0)) }
        var existingByKey = try resolveDuplicates(
            touchedRows,
            in: context,
            deletionPolicy: .removeExplicit(delta.deletions),
            modelKey: modelKey,
            isPreferred: { lhs, rhs in
                if let isPreferred {
                    return isPreferred(lhs, rhs)
                }
                if let modelFingerprint {
                    return Self.isPreferredRow(lhs, rhs, updatedAt: modelUpdatedAt, fingerprint: modelFingerprint)
                }
                return modelUpdatedAt(lhs) > modelUpdatedAt(rhs)
            },
            mergeDuplicate: mergeDuplicate,
            mergeGroup: mergeGroup
        )

        for item in delta.upserts {
            if let existing = existingByKey.removeValue(forKey: item.key) {
                try updateIfChanged(existing, item)
                if let modelFingerprint, let onExpectedDigest {
                    onExpectedDigest(item.key, modelFingerprint(existing).contentDigest)
                }
            } else if item.isNew {
                let inserted = try makeModel(item)
                context.insert(inserted)
                if let modelFingerprint, let onExpectedDigest {
                    onExpectedDigest(item.key, modelFingerprint(inserted).contentDigest)
                }
            } else {
                // Record existed in local baseline but was deleted by another device; refuse to resurrect it.
                throw KMDataError.staleRevision
            }
        }

        for deletedKey in delta.deletions {
            if let removed = existingByKey.removeValue(forKey: deletedKey) {
                if let softDelete {
                    softDelete(removed)
                    if let modelFingerprint {
                        onExpectedDigest?(deletedKey, modelFingerprint(removed).contentDigest)
                    }
                } else {
                    context.delete(removed)
                    onExpectedDigest?(deletedKey, nil)
                }
            } else {
                onExpectedDigest?(deletedKey, nil)
            }
        }
        return hasUnrelatedDrift
    }

    private static func policy(for scope: DeletionScope, explicit: (ExplicitDeletionSet) -> Set<String>) -> CollectionDeletionPolicy {
        switch scope {
        case .replaceAll: return .removeUnlisted
        case .explicit(let set): return .removeExplicit(explicit(set))
        case .additiveOnly: return .preserveAll
        }
    }

    // MARK: - Diff-Based Snapshot Persistence & Additive Merge

    private static func mergeLocalSnapshotIntoSyncContext(
        _ snapshot: KMLegacySnapshot,
        legacyProfileId: UUID?,
        sourceTimestamps: SourceSyncTimestamps = .empty,
        in context: ModelContext,
        now: Date = Date()
    ) throws {
        try applySyncModelsDiff(
            snapshot,
            legacyProfileId: legacyProfileId,
            in: context,
            deletionScope: .additiveOnly,
            artifactSync: .additiveOnly(snapshot.artifacts),
            monotonicMetaRevision: true,
            sourceTimestamps: sourceTimestamps,
            now: now
        )
    }

    private static func applySnapshotDiff(
        _ snapshot: KMLegacySnapshot,
        legacyProfileId: UUID?,
        in context: ModelContext,
        deletionScope: DeletionScope,
        artifactSync: ArtifactSyncMode,
        provenanceSync: ProvenanceSyncMode,
        now: Date = Date()
    ) throws {
        try applySyncModelsDiff(
            snapshot,
            legacyProfileId: legacyProfileId,
            in: context,
            deletionScope: deletionScope,
            artifactSync: artifactSync,
            monotonicMetaRevision: false,
            now: now
        )

        // household-local models (always cloudKitDatabase: .none), committed in the SAME transaction context.
        try syncCollection(
            in: context,
            targets: [snapshot.settings],
            deletionPolicy: .removeUnlisted,
            modelKey: { _ in "device" },
            targetKey: { _ in "device" },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(deviceSettings:),
            isPreferred: Self.isPreferredDeviceSettings,
            makeModel: { settings in
                SDLocalDeviceSettings(
                    recordId: "device",
                    themeRaw: settings.theme.rawValue,
                    receiptMaskingEnabled: settings.receiptMaskingEnabled,
                    updatedAt: now
                )
            },
            updateIfChanged: { row, settings in
                var changed = false
                changed = assignIfChanged(&row.themeRaw, to: settings.theme.rawValue) || changed
                changed = assignIfChanged(&row.receiptMaskingEnabled, to: settings.receiptMaskingEnabled) || changed
                if changed { row.updatedAt = now }
            }
        )

        switch provenanceSync {
        case .replaceSet(let entries):
            try syncCollection(
                in: context,
                targets: entries,
                deletionPolicy: .removeUnlisted,
                modelKey: \.recordId,
                targetKey: \.id,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(provenance:),
                makeModel: { entry in
                    SDProvenance(
                        recordId: entry.id,
                        payload: entry.payload,
                        sha256: KMMigrationVerifier.sha256Hex(entry.payload),
                        updatedAt: now
                    )
                },
                updateIfChanged: { row, entry in
                    let digest = KMMigrationVerifier.sha256Hex(entry.payload)
                    if row.sha256 != digest {
                        row.payload = entry.payload
                        row.sha256 = digest
                        row.updatedAt = now
                    }
                }
            )
        case .preserveExisting:
            break
        }
    }

    private static func applySyncModelsDiff(
        _ snapshot: KMLegacySnapshot,
        legacyProfileId: UUID?,
        in context: ModelContext,
        deletionScope: DeletionScope,
        artifactSync: ArtifactSyncMode,
        monotonicMetaRevision: Bool,
        sourceTimestamps: SourceSyncTimestamps = .empty,
        now: Date
    ) throws {
        let encoder = KMJSON.encoder()
        let decoder = KMJSON.decoder()

        // 1. SDHouseholdMeta
        try syncCollection(
            in: context,
            targets: [(snapshot.monthlySettings.budgetId, snapshot.revision, snapshot.normalizedUserVersion, legacyProfileId?.uuidString)],
            deletionPolicy: monotonicMetaRevision ? .preserveAll : .removeUnlisted,
            modelKey: \.recordId,
            targetKey: { _ in "meta" },
            modelUpdatedAt: \.updatedAt,
            isPreferred: Self.isPreferredHouseholdMeta,
            mergeDuplicate: { winner, loser in
                Self.mergeHouseholdMeta(winner: winner, loser: loser)
            },
            makeModel: { entry in
                SDHouseholdMeta(
                    recordId: "meta",
                    budgetId: entry.0,
                    revision: entry.1,
                    revisionToken: UUID().uuidString,
                    schemaVersion: entry.2,
                    legacyProfileId: entry.3,
                    updatedAt: now
                )
            },
            updateIfChanged: { row, entry in
                var changed = false
                if monotonicMetaRevision {
                    let nextRev = max(row.revision, entry.1)
                    changed = assignIfChanged(&row.revision, to: nextRev) || changed
                    changed = assignIfChanged(&row.schemaVersion, to: max(row.schemaVersion, entry.2)) || changed
                    if row.budgetId.isEmpty && !entry.0.isEmpty {
                        changed = assignIfChanged(&row.budgetId, to: entry.0) || changed
                    }
                    if row.legacyProfileId == nil, let lid = entry.3 {
                        changed = assignIfChanged(&row.legacyProfileId, to: lid) || changed
                    }
                } else {
                    changed = assignIfChanged(&row.budgetId, to: entry.0) || changed
                    changed = assignIfChanged(&row.revision, to: entry.1) || changed
                    changed = assignIfChanged(&row.schemaVersion, to: entry.2) || changed
                    changed = assignIfChanged(&row.legacyProfileId, to: entry.3) || changed
                }
                if changed || row.revisionToken.isEmpty {
                    row.revisionToken = UUID().uuidString
                    row.updatedAt = now
                }
            }
        )

        // 2. SDAccount
        try syncCollection(
            in: context,
            targets: Array(snapshot.accounts.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.accounts),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(account:),
            mergeDuplicate: { winner, loser in
                let preservedUpdatedAt = max(winner.updatedAt, loser.updatedAt)
                let merged = Self.mergeAccountDomain(
                    try Self.decodeAccount(winner),
                    try Self.decodeAccount(loser)
                )
                Self.applyAccountDomain(merged, to: winner, now: preservedUpdatedAt)
                if winner.updatedAt < preservedUpdatedAt {
                    winner.updatedAt = preservedUpdatedAt
                }
            },
            makeModel: { index, account in
                let rowUpdatedAt: Date
                if case .additiveOnly = deletionScope {
                    rowUpdatedAt = sourceTimestamps.accounts[account.id] ?? account.updatedAt ?? now
                } else {
                    rowUpdatedAt = now
                }
                return SDAccount(
                    recordId: account.id,
                    ordinal: index,
                    name: account.name,
                    closed: account.closed,
                    accountTypeRaw: account.accountType.rawValue,
                    balanceYen: account.balanceYen,
                    statementProviderRaw: account.statementProvider?.rawValue,
                    offbudget: account.offbudget,
                    domainUpdatedAt: account.updatedAt,
                    updatedAt: rowUpdatedAt
                )
            },
            updateIfChanged: { row, entry in
                let (index, account) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = sourceTimestamps.accounts[account.id] ?? account.updatedAt ?? Date.distantPast
                    let existing = try Self.decodeAccount(row)
                    if row.updatedAt >= sourceUpdatedAt {
                        let merged = Self.mergeAccountDomain(existing, account)
                        Self.applyAccountDomain(merged, to: row, now: row.updatedAt)
                    } else {
                        let merged = Self.mergeAccountDomain(account, existing)
                        Self.applyAccountDomain(merged, to: row, now: sourceUpdatedAt)
                    }
                    return
                }
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.name, to: account.name) || changed
                changed = assignIfChanged(&row.closed, to: account.closed) || changed
                changed = assignIfChanged(&row.accountTypeRaw, to: account.accountType.rawValue) || changed
                changed = assignIfChanged(&row.balanceYen, to: account.balanceYen) || changed
                changed = assignIfChanged(&row.statementProviderRaw, to: account.statementProvider?.rawValue) || changed
                changed = assignIfChanged(&row.offbudget, to: account.offbudget) || changed
                changed = assignIfChanged(&row.domainUpdatedAt, to: account.updatedAt) || changed
                if changed { row.updatedAt = now }
            }
        )

        // 3. SDCategoryGroup
        try syncCollection(
            in: context,
            targets: Array(snapshot.groups.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.groups),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(categoryGroup:),
            mergeDuplicate: { winner, loser in
                let preservedUpdatedAt = max(winner.updatedAt, loser.updatedAt)
                let merged = Self.mergeCategoryGroupDomain(
                    try Self.decodeCategoryGroup(winner, decoder: decoder),
                    try Self.decodeCategoryGroup(loser, decoder: decoder)
                )
                try Self.applyCategoryGroupDomain(merged, ordinal: nil, to: winner, encoder: encoder, now: preservedUpdatedAt)
                if winner.updatedAt < preservedUpdatedAt {
                    winner.updatedAt = preservedUpdatedAt
                }
            },
            makeModel: { index, group in
                let rowUpdatedAt: Date
                if case .additiveOnly = deletionScope {
                    rowUpdatedAt = sourceTimestamps.groups[group.id] ?? now
                } else {
                    rowUpdatedAt = now
                }
                return SDCategoryGroup(
                    recordId: group.id,
                    ordinal: index,
                    name: group.name,
                    isIncome: group.isIncome,
                    hidden: group.hidden,
                    categoryIdsJSON: try encoder.encode(group.categoryIds),
                    updatedAt: rowUpdatedAt
                )
            },
            updateIfChanged: { row, entry in
                let (index, group) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = sourceTimestamps.groups[group.id] ?? Date.distantPast
                    let existing = try Self.decodeCategoryGroup(row, decoder: decoder)
                    if row.updatedAt >= sourceUpdatedAt {
                        let merged = Self.mergeCategoryGroupDomain(existing, group)
                        try Self.applyCategoryGroupDomain(merged, ordinal: nil, to: row, encoder: encoder, now: row.updatedAt)
                    } else {
                        let merged = Self.mergeCategoryGroupDomain(group, existing)
                        try Self.applyCategoryGroupDomain(merged, ordinal: nil, to: row, encoder: encoder, now: sourceUpdatedAt)
                    }
                    return
                }
                let categoryIdsJSON = try encoder.encode(group.categoryIds)
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.name, to: group.name) || changed
                changed = assignIfChanged(&row.isIncome, to: group.isIncome) || changed
                changed = assignIfChanged(&row.hidden, to: group.hidden) || changed
                changed = assignIfChanged(&row.categoryIdsJSON, to: categoryIdsJSON) || changed
                if changed { row.updatedAt = now }
            }
        )

        // 4. SDCategory
        try syncCollection(
            in: context,
            targets: Array(snapshot.categories.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.categories),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(category:),
            mergeDuplicate: { winner, loser in
                let preservedUpdatedAt = max(winner.updatedAt, loser.updatedAt)
                let merged = Self.mergeCategoryDomain(
                    try Self.decodeCategory(winner),
                    try Self.decodeCategory(loser)
                )
                Self.applyCategoryDomain(merged, ordinal: nil, to: winner, now: preservedUpdatedAt)
                if winner.updatedAt < preservedUpdatedAt {
                    winner.updatedAt = preservedUpdatedAt
                }
            },
            makeModel: { index, category in
                let rowUpdatedAt: Date
                if case .additiveOnly = deletionScope {
                    rowUpdatedAt = sourceTimestamps.categories[category.id] ?? category.updatedAt ?? now
                } else {
                    rowUpdatedAt = now
                }
                return SDCategory(
                    recordId: category.id,
                    ordinal: index,
                    name: category.name,
                    isIncome: category.isIncome,
                    hidden: category.hidden,
                    groupName: category.groupName,
                    groupId: category.groupId,
                    toneRaw: category.tone?.rawValue,
                    usageCount: category.usageCount,
                    domainUpdatedAt: category.updatedAt,
                    updatedAt: rowUpdatedAt
                )
            },
            updateIfChanged: { row, entry in
                let (index, category) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = sourceTimestamps.categories[category.id] ?? category.updatedAt ?? Date.distantPast
                    let existing = try Self.decodeCategory(row)
                    if row.updatedAt >= sourceUpdatedAt {
                        let merged = Self.mergeCategoryDomain(existing, category)
                        Self.applyCategoryDomain(merged, ordinal: nil, to: row, now: row.updatedAt)
                    } else {
                        let merged = Self.mergeCategoryDomain(category, existing)
                        Self.applyCategoryDomain(merged, ordinal: nil, to: row, now: sourceUpdatedAt)
                    }
                    return
                }
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.name, to: category.name) || changed
                changed = assignIfChanged(&row.isIncome, to: category.isIncome) || changed
                changed = assignIfChanged(&row.hidden, to: category.hidden) || changed
                changed = assignIfChanged(&row.groupName, to: category.groupName) || changed
                changed = assignIfChanged(&row.groupId, to: category.groupId) || changed
                changed = assignIfChanged(&row.toneRaw, to: category.tone?.rawValue) || changed
                changed = assignIfChanged(&row.usageCount, to: category.usageCount) || changed
                changed = assignIfChanged(&row.domainUpdatedAt, to: category.updatedAt) || changed
                if changed { row.updatedAt = now }
            }
        )

        // 5. SDPayee
        try syncCollection(
            in: context,
            targets: Array(snapshot.payees.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.payees),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(payee:),
            mergeDuplicate: { winner, loser in
                var changed = false
                if winner.name.isEmpty && !loser.name.isEmpty {
                    winner.name = loser.name
                    changed = true
                }
                if winner.transferAccountId == nil, let tid = loser.transferAccountId {
                    winner.transferAccountId = tid
                    changed = true
                }
                let preservedUpdatedAt = max(winner.updatedAt, loser.updatedAt)
                if changed || winner.updatedAt < preservedUpdatedAt {
                    winner.updatedAt = preservedUpdatedAt
                }
            },
            makeModel: { index, payee in
                let rowUpdatedAt: Date
                if case .additiveOnly = deletionScope {
                    rowUpdatedAt = sourceTimestamps.payees[payee.id] ?? now
                } else {
                    rowUpdatedAt = now
                }
                return SDPayee(
                    recordId: payee.id,
                    ordinal: index,
                    name: payee.name,
                    transferAccountId: payee.transferAccountId,
                    updatedAt: rowUpdatedAt
                )
            },
            updateIfChanged: { row, entry in
                let (index, payee) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = sourceTimestamps.payees[payee.id] ?? Date.distantPast
                    if row.updatedAt >= sourceUpdatedAt {
                        if row.name.isEmpty && !payee.name.isEmpty {
                            row.name = payee.name
                        }
                        if row.transferAccountId == nil && payee.transferAccountId != nil {
                            row.transferAccountId = payee.transferAccountId
                        }
                    } else {
                        var changed = false
                        if !payee.name.isEmpty {
                            changed = assignIfChanged(&row.name, to: payee.name) || changed
                        }
                        if let transferId = payee.transferAccountId {
                            changed = assignIfChanged(&row.transferAccountId, to: transferId) || changed
                        }
                        if changed { row.updatedAt = sourceUpdatedAt }
                    }
                    return
                }
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.name, to: payee.name) || changed
                changed = assignIfChanged(&row.transferAccountId, to: payee.transferAccountId) || changed
                if changed { row.updatedAt = now }
            }
        )

        // 6. SDTransaction
        try syncCollection(
            in: context,
            targets: Array(snapshot.transactions.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.transactions),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(transaction:),
            mergeGroup: { (winner: SDTransaction, losers: [SDTransaction]) in
                try Self.mergeTransactionGroup(
                    winner: winner,
                    losers: losers,
                    decoder: decoder,
                    encoder: encoder,
                    now: now
                )
            },
            makeModel: { index, tx in
                let splitsJSON = try tx.splits.map { try encoder.encode($0) }
                let rowUpdatedAt: Date
                if case .additiveOnly = deletionScope {
                    rowUpdatedAt = sourceTimestamps.transactions[tx.id] ?? tx.updatedAt ?? now
                } else {
                    rowUpdatedAt = now
                }
                return SDTransaction(
                    recordId: tx.id,
                    ordinal: index,
                    date: tx.date.rawValue,
                    amountYen: tx.amountYen,
                    kindRaw: tx.kind.rawValue,
                    payeeName: tx.payeeName,
                    categoryName: tx.categoryName,
                    accountId: tx.accountId,
                    cleared: tx.cleared,
                    excludedFromSpending: tx.excludedFromSpending,
                    categoryId: tx.categoryId,
                    memo: tx.memo,
                    importedId: tx.importedId,
                    isSplit: tx.isSplit,
                    transferAccountId: tx.transferAccountId,
                    transferId: tx.transferId,
                    splitsJSON: splitsJSON,
                    reconciled: tx.reconciled,
                    payeeId: tx.payeeId,
                    domainUpdatedAt: tx.updatedAt,
                    updatedAt: rowUpdatedAt,
                    deletedAt: nil
                )
            },
            updateIfChanged: { (row: SDTransaction, entry: (offset: Int, element: KMTransaction)) in
                let (index, tx) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = sourceTimestamps.transactions[tx.id] ?? tx.updatedAt ?? Date.distantPast
                    if let targetDeletedAt = row.deletedAt {
                        // Never resurrect a transaction deleted on another device unless local copy is strictly newer.
                        guard sourceUpdatedAt > targetDeletedAt else {
                            return
                        }
                        try Self.applyTransactionDomain(tx, to: row, encoder: encoder, now: sourceUpdatedAt)
                        return
                    }
                    let targetTx = try Self.decodeTransaction(row, decoder: decoder)
                    if row.updatedAt >= sourceUpdatedAt {
                        // Target (other device) is newer or equal: preserve its edits and only backfill missing fields.
                        let merged = Self.mergeTransactionDomain(targetTx, tx)
                        try Self.applyTransactionDomain(merged, to: row, encoder: encoder, now: row.updatedAt)
                    } else {
                        // Local copy is strictly newer: merge losslessly with local winning and stamp sourceUpdatedAt.
                        let merged = Self.mergeTransactionDomain(tx, targetTx)
                        try Self.applyTransactionDomain(merged, to: row, encoder: encoder, now: sourceUpdatedAt)
                    }
                    return
                }
                let splitsJSON = try tx.splits.map { try encoder.encode($0) }
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.date, to: tx.date.rawValue) || changed
                changed = assignIfChanged(&row.amountYen, to: tx.amountYen) || changed
                changed = assignIfChanged(&row.kindRaw, to: tx.kind.rawValue) || changed
                changed = assignIfChanged(&row.payeeName, to: tx.payeeName) || changed
                changed = assignIfChanged(&row.categoryName, to: tx.categoryName) || changed
                changed = assignIfChanged(&row.accountId, to: tx.accountId) || changed
                changed = assignIfChanged(&row.cleared, to: tx.cleared) || changed
                changed = assignIfChanged(&row.excludedFromSpending, to: tx.excludedFromSpending) || changed
                changed = assignIfChanged(&row.categoryId, to: tx.categoryId) || changed
                changed = assignIfChanged(&row.memo, to: tx.memo) || changed
                changed = assignIfChanged(&row.importedId, to: tx.importedId) || changed
                changed = assignIfChanged(&row.isSplit, to: tx.isSplit) || changed
                changed = assignIfChanged(&row.transferAccountId, to: tx.transferAccountId) || changed
                changed = assignIfChanged(&row.transferId, to: tx.transferId) || changed
                changed = assignIfChanged(&row.splitsJSON, to: splitsJSON) || changed
                changed = assignIfChanged(&row.reconciled, to: tx.reconciled) || changed
                changed = assignIfChanged(&row.payeeId, to: tx.payeeId) || changed
                changed = assignIfChanged(&row.domainUpdatedAt, to: tx.updatedAt) || changed
                changed = assignIfChanged(&row.deletedAt, to: nil) || changed
                if changed { row.updatedAt = now }
            }
        )

        if case .additiveOnly = deletionScope, !sourceTimestamps.transactionTombstones.isEmpty {
            let currentRows = try context.fetch(FetchDescriptor<SDTransaction>())
            var existingByKey: [String: SDTransaction] = [:]
            existingByKey.reserveCapacity(currentRows.count)
            for row in currentRows where !row.isDeleted {
                existingByKey[row.recordId] = row
            }

            for (recordId, sourceDeletedAt) in sourceTimestamps.transactionTombstones.sorted(by: { $0.key < $1.key }) {
                if let row = existingByKey[recordId] {
                    let targetLatest = max(row.updatedAt, row.deletedAt ?? .distantPast)
                    if sourceDeletedAt >= targetLatest {
                        let nextDeletedAt = max(row.deletedAt ?? .distantPast, sourceDeletedAt)
                        let nextUpdatedAt = max(row.updatedAt, sourceDeletedAt)
                        assignIfChanged(&row.deletedAt, to: nextDeletedAt)
                        assignIfChanged(&row.updatedAt, to: nextUpdatedAt)
                    }
                } else {
                    let tombstone = SDTransaction(
                        recordId: recordId,
                        updatedAt: sourceDeletedAt,
                        deletedAt: sourceDeletedAt
                    )
                    context.insert(tombstone)
                    existingByKey[recordId] = tombstone
                }
            }
        }

        // 7. SDReceipt
        try syncCollection(
            in: context,
            targets: Array(snapshot.receipts.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.receipts),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(receipt:),
            mergeDuplicate: { winner, loser in
                var merged = Self.mergeReceiptDomain(
                    try decoder.decode(KMReceipt.self, from: winner.payloadJSON),
                    try decoder.decode(KMReceipt.self, from: loser.payloadJSON)
                )
                merged.updatedAt = max(merged.updatedAt, winner.updatedAt, loser.updatedAt)
                try Self.applyReceiptDomain(merged, to: winner, encoder: encoder)
            },
            makeModel: { index, receipt in
                SDReceipt(
                    recordId: receipt.id,
                    ordinal: index,
                    createdAt: receipt.createdAt,
                    updatedAt: receipt.updatedAt,
                    registrationStatusRaw: receipt.registration.status.rawValue,
                    actualTransactionId: receipt.registration.actualTransactionId,
                    imageBlobId: receipt.image?.blobId,
                    payloadJSON: try encoder.encode(receipt)
                )
            },
            updateIfChanged: { row, entry in
                let (index, receipt) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = max(sourceTimestamps.receipts[receipt.id] ?? Date.distantPast, receipt.updatedAt)
                    let existing = try decoder.decode(KMReceipt.self, from: row.payloadJSON)
                    if row.updatedAt >= sourceUpdatedAt {
                        var merged = Self.mergeReceiptDomain(existing, receipt)
                        merged.updatedAt = row.updatedAt
                        try Self.applyReceiptDomain(merged, to: row, encoder: encoder)
                    } else {
                        var merged = Self.mergeReceiptDomain(receipt, existing)
                        merged.updatedAt = sourceUpdatedAt
                        try Self.applyReceiptDomain(merged, to: row, encoder: encoder)
                    }
                    return
                }
                let payload = try encoder.encode(receipt)
                assignIfChanged(&row.ordinal, to: index)
                assignIfChanged(&row.createdAt, to: receipt.createdAt)
                assignIfChanged(&row.updatedAt, to: receipt.updatedAt)
                assignIfChanged(&row.registrationStatusRaw, to: receipt.registration.status.rawValue)
                assignIfChanged(&row.actualTransactionId, to: receipt.registration.actualTransactionId)
                assignIfChanged(&row.imageBlobId, to: receipt.image?.blobId)
                assignIfChanged(&row.payloadJSON, to: payload)
            }
        )

        // 8. SDReceiptDraft
        let sortedDrafts = snapshot.receiptDrafts.sorted { $0.key < $1.key }
        try syncCollection(
            in: context,
            targets: Array(sortedDrafts.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.receiptDrafts),
            modelKey: \.recordId,
            targetKey: { $0.element.key },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(receiptDraft:),
            mergeDuplicate: { winner, loser in
                var merged = Self.mergeReceiptDraftDomain(
                    try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: winner.payloadJSON),
                    try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: loser.payloadJSON)
                )
                merged.updatedAt = max(merged.updatedAt, winner.updatedAt, loser.updatedAt)
                try Self.applyReceiptDraftDomain(merged, to: winner, encoder: encoder)
            },
            makeModel: { index, entry in
                SDReceiptDraft(
                    recordId: entry.key,
                    ordinal: index,
                    kindRaw: entry.value.kind.rawValue,
                    updatedAt: entry.value.updatedAt,
                    payloadJSON: try encoder.encode(entry.value)
                )
            },
            updateIfChanged: { row, entry in
                let (index, pair) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = max(sourceTimestamps.receiptDrafts[pair.key] ?? Date.distantPast, pair.value.updatedAt)
                    let existing = try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: row.payloadJSON)
                    if row.updatedAt >= sourceUpdatedAt {
                        var merged = Self.mergeReceiptDraftDomain(existing, pair.value)
                        merged.updatedAt = row.updatedAt
                        try Self.applyReceiptDraftDomain(merged, to: row, encoder: encoder)
                    } else {
                        var merged = Self.mergeReceiptDraftDomain(pair.value, existing)
                        merged.updatedAt = sourceUpdatedAt
                        try Self.applyReceiptDraftDomain(merged, to: row, encoder: encoder)
                    }
                    return
                }
                let payload = try encoder.encode(pair.value)
                assignIfChanged(&row.ordinal, to: index)
                assignIfChanged(&row.kindRaw, to: pair.value.kind.rawValue)
                assignIfChanged(&row.updatedAt, to: pair.value.updatedAt)
                assignIfChanged(&row.payloadJSON, to: payload)
            }
        )

        // 9. SDStatementImport
        try syncCollection(
            in: context,
            targets: Array(snapshot.imports.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.imports),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(statementImport:),
            mergeDuplicate: { winner, loser in
                var merged = Self.mergeStatementImportDomain(
                    try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: winner.payloadJSON),
                    try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: loser.payloadJSON)
                )
                merged.updatedAt = max(merged.updatedAt, winner.updatedAt, loser.updatedAt)
                try Self.applyStatementImportDomain(merged, to: winner, encoder: encoder)
            },
            makeModel: { index, item in
                SDStatementImport(
                    recordId: item.id,
                    ordinal: index,
                    kindRaw: item.kind.rawValue,
                    providerRaw: item.value.provider.rawValue,
                    updatedAt: item.updatedAt,
                    payloadJSON: try encoder.encode(item)
                )
            },
            updateIfChanged: { row, entry in
                let (index, item) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = max(sourceTimestamps.imports[item.id] ?? Date.distantPast, item.updatedAt)
                    let existing = try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: row.payloadJSON)
                    if row.updatedAt >= sourceUpdatedAt {
                        var merged = Self.mergeStatementImportDomain(existing, item)
                        merged.updatedAt = row.updatedAt
                        try Self.applyStatementImportDomain(merged, to: row, encoder: encoder)
                    } else {
                        var merged = Self.mergeStatementImportDomain(item, existing)
                        merged.updatedAt = sourceUpdatedAt
                        try Self.applyStatementImportDomain(merged, to: row, encoder: encoder)
                    }
                    return
                }
                let payload = try encoder.encode(item)
                assignIfChanged(&row.ordinal, to: index)
                assignIfChanged(&row.kindRaw, to: item.kind.rawValue)
                assignIfChanged(&row.providerRaw, to: item.value.provider.rawValue)
                assignIfChanged(&row.updatedAt, to: item.updatedAt)
                assignIfChanged(&row.payloadJSON, to: payload)
            }
        )

        // 10. SDStatementTransaction
        try syncCollection(
            in: context,
            targets: Array(snapshot.statements.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.statements),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(statementTransaction:),
            mergeDuplicate: { winner, loser in
                let preservedUpdatedAt = max(winner.updatedAt, loser.updatedAt)
                let merged = Self.mergeStatementTransactionDomain(
                    try decoder.decode(KMStatementTransaction.self, from: winner.payloadJSON),
                    try decoder.decode(KMStatementTransaction.self, from: loser.payloadJSON)
                )
                try Self.applyStatementTransactionDomain(merged, to: winner, encoder: encoder, now: preservedUpdatedAt)
                if winner.updatedAt < preservedUpdatedAt {
                    winner.updatedAt = preservedUpdatedAt
                }
            },
            makeModel: { index, stmt in
                let rowUpdatedAt: Date
                if case .additiveOnly = deletionScope {
                    rowUpdatedAt = sourceTimestamps.statements[stmt.id] ?? now
                } else {
                    rowUpdatedAt = now
                }
                return SDStatementTransaction(
                    recordId: stmt.id,
                    ordinal: index,
                    importId: stmt.importId,
                    providerRaw: stmt.provider.rawValue,
                    usedDate: stmt.usedDate.rawValue,
                    amountYen: stmt.amountYen,
                    merchant: stmt.merchant,
                    payloadJSON: try encoder.encode(stmt),
                    updatedAt: rowUpdatedAt
                )
            },
            updateIfChanged: { row, entry in
                let (index, stmt) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = sourceTimestamps.statements[stmt.id] ?? Date.distantPast
                    let existing = try decoder.decode(KMStatementTransaction.self, from: row.payloadJSON)
                    if row.updatedAt >= sourceUpdatedAt {
                        let merged = Self.mergeStatementTransactionDomain(existing, stmt)
                        try Self.applyStatementTransactionDomain(merged, to: row, encoder: encoder, now: row.updatedAt)
                    } else {
                        let merged = Self.mergeStatementTransactionDomain(stmt, existing)
                        try Self.applyStatementTransactionDomain(merged, to: row, encoder: encoder, now: sourceUpdatedAt)
                    }
                    return
                }
                let payload = try encoder.encode(stmt)
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.importId, to: stmt.importId) || changed
                changed = assignIfChanged(&row.providerRaw, to: stmt.provider.rawValue) || changed
                changed = assignIfChanged(&row.usedDate, to: stmt.usedDate.rawValue) || changed
                changed = assignIfChanged(&row.amountYen, to: stmt.amountYen) || changed
                changed = assignIfChanged(&row.merchant, to: stmt.merchant) || changed
                changed = assignIfChanged(&row.payloadJSON, to: payload) || changed
                if changed { row.updatedAt = now }
            }
        )

        // 11. SDReconciliationRun
        try syncCollection(
            in: context,
            targets: Array(snapshot.runs.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.runs),
            modelKey: \.recordId,
            targetKey: { $0.element.runId },
            modelUpdatedAt: \.completedAt,
            modelFingerprint: Self.fingerprint(reconciliationRun:),
            mergeDuplicate: { winner, loser in
                var merged = Self.mergeReconciliationRunDomain(
                    try decoder.decode(KMReconciliationRun.self, from: winner.payloadJSON),
                    try decoder.decode(KMReconciliationRun.self, from: loser.payloadJSON)
                )
                merged.completedAt = max(merged.completedAt, winner.completedAt, loser.completedAt)
                try Self.applyReconciliationRunDomain(merged, to: winner, encoder: encoder)
            },
            makeModel: { index, run in
                var persistedRun = run
                if case .additiveOnly = deletionScope {
                    persistedRun.completedAt = max(
                        sourceTimestamps.runs[run.runId] ?? Date.distantPast,
                        run.completedAt
                    )
                }
                return SDReconciliationRun(
                    recordId: persistedRun.runId,
                    ordinal: index,
                    createdAt: persistedRun.createdAt,
                    completedAt: persistedRun.completedAt,
                    payloadJSON: try encoder.encode(persistedRun)
                )
            },
            updateIfChanged: { row, entry in
                let (index, run) = entry
                if case .additiveOnly = deletionScope {
                    let sourceCompletedAt = max(sourceTimestamps.runs[run.runId] ?? Date.distantPast, run.completedAt)
                    let existing = try decoder.decode(KMReconciliationRun.self, from: row.payloadJSON)
                    if row.completedAt >= sourceCompletedAt {
                        var merged = Self.mergeReconciliationRunDomain(existing, run)
                        merged.completedAt = row.completedAt
                        try Self.applyReconciliationRunDomain(merged, to: row, encoder: encoder)
                    } else {
                        var merged = Self.mergeReconciliationRunDomain(run, existing)
                        merged.completedAt = sourceCompletedAt
                        try Self.applyReconciliationRunDomain(merged, to: row, encoder: encoder)
                    }
                    return
                }
                let payload = try encoder.encode(run)
                assignIfChanged(&row.ordinal, to: index)
                assignIfChanged(&row.createdAt, to: run.createdAt)
                assignIfChanged(&row.completedAt, to: run.completedAt)
                assignIfChanged(&row.payloadJSON, to: payload)
            }
        )

        // 12. SDReconciliationResolution
        try syncCollection(
            in: context,
            targets: Array(snapshot.resolutions.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.resolutions),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(reconciliationResolution:),
            mergeDuplicate: { winner, loser in
                var merged = Self.mergeReconciliationResolutionDomain(
                    try decoder.decode(KMReconciliationResolution.self, from: winner.payloadJSON),
                    try decoder.decode(KMReconciliationResolution.self, from: loser.payloadJSON)
                )
                merged.updatedAt = max(merged.updatedAt, winner.updatedAt, loser.updatedAt)
                try Self.applyReconciliationResolutionDomain(merged, to: winner, encoder: encoder)
            },
            makeModel: { index, resolution in
                SDReconciliationResolution(
                    recordId: resolution.id,
                    ordinal: index,
                    runId: resolution.runId,
                    statementId: resolution.statementId,
                    statusRaw: resolution.status.rawValue,
                    createdAt: resolution.createdAt,
                    updatedAt: resolution.updatedAt,
                    payloadJSON: try encoder.encode(resolution)
                )
            },
            updateIfChanged: { row, entry in
                let (index, resolution) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = max(sourceTimestamps.resolutions[resolution.id] ?? Date.distantPast, resolution.updatedAt)
                    let existing = try decoder.decode(KMReconciliationResolution.self, from: row.payloadJSON)
                    if row.updatedAt >= sourceUpdatedAt {
                        var merged = Self.mergeReconciliationResolutionDomain(existing, resolution)
                        merged.updatedAt = row.updatedAt
                        try Self.applyReconciliationResolutionDomain(merged, to: row, encoder: encoder)
                    } else {
                        var merged = Self.mergeReconciliationResolutionDomain(resolution, existing)
                        merged.updatedAt = sourceUpdatedAt
                        try Self.applyReconciliationResolutionDomain(merged, to: row, encoder: encoder)
                    }
                    return
                }
                let payload = try encoder.encode(resolution)
                assignIfChanged(&row.ordinal, to: index)
                assignIfChanged(&row.runId, to: resolution.runId)
                assignIfChanged(&row.statementId, to: resolution.statementId)
                assignIfChanged(&row.statusRaw, to: resolution.status.rawValue)
                assignIfChanged(&row.createdAt, to: resolution.createdAt)
                assignIfChanged(&row.updatedAt, to: resolution.updatedAt)
                assignIfChanged(&row.payloadJSON, to: payload)
            }
        )

        // 13. SDSuspectedStatement
        try syncCollection(
            in: context,
            targets: Array(snapshot.suspected.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.suspected),
            modelKey: \.statementId,
            targetKey: { $0.element.statementId },
            modelUpdatedAt: \.markedAt,
            modelFingerprint: Self.fingerprint(suspected:),
            mergeDuplicate: { winner, loser in
                if loser.markedAt > winner.markedAt {
                    winner.markedAt = loser.markedAt
                }
            },
            makeModel: { index, suspected in
                SDSuspectedStatement(
                    recordId: suspected.statementId,
                    ordinal: index,
                    statementId: suspected.statementId,
                    markedAt: suspected.markedAt
                )
            },
            updateIfChanged: { row, entry in
                let (index, suspected) = entry
                if case .additiveOnly = deletionScope {
                    let sourceMarkedAt = max(sourceTimestamps.suspected[suspected.statementId] ?? Date.distantPast, suspected.markedAt)
                    if sourceMarkedAt > row.markedAt {
                        row.markedAt = sourceMarkedAt
                    }
                    return
                }
                assignIfChanged(&row.ordinal, to: index)
                assignIfChanged(&row.statementId, to: suspected.statementId)
                assignIfChanged(&row.markedAt, to: suspected.markedAt)
            }
        )

        // 14. SDRecurringTransaction
        try syncCollection(
            in: context,
            targets: Array(snapshot.recurring.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.recurring),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(recurring:),
            mergeDuplicate: { winner, loser in
                let preservedUpdatedAt = max(winner.updatedAt, loser.updatedAt)
                let merged = Self.mergeRecurringDomain(
                    try decoder.decode(KMRecurringTransaction.self, from: winner.payloadJSON),
                    try decoder.decode(KMRecurringTransaction.self, from: loser.payloadJSON)
                )
                try Self.applyRecurringDomain(merged, to: winner, encoder: encoder, now: preservedUpdatedAt)
                if winner.updatedAt < preservedUpdatedAt {
                    winner.updatedAt = preservedUpdatedAt
                }
            },
            makeModel: { index, rec in
                let rowUpdatedAt: Date
                if case .additiveOnly = deletionScope {
                    rowUpdatedAt = sourceTimestamps.recurring[rec.id] ?? now
                } else {
                    rowUpdatedAt = now
                }
                return SDRecurringTransaction(
                    recordId: rec.id,
                    ordinal: index,
                    name: rec.name,
                    kindRaw: rec.kind.rawValue,
                    amountYen: rec.amountYen,
                    categoryId: rec.categoryId,
                    accountId: rec.accountId,
                    payloadJSON: try encoder.encode(rec),
                    updatedAt: rowUpdatedAt
                )
            },
            updateIfChanged: { row, entry in
                let (index, rec) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = sourceTimestamps.recurring[rec.id] ?? Date.distantPast
                    let existing = try decoder.decode(KMRecurringTransaction.self, from: row.payloadJSON)
                    if row.updatedAt >= sourceUpdatedAt {
                        let merged = Self.mergeRecurringDomain(existing, rec)
                        try Self.applyRecurringDomain(merged, to: row, encoder: encoder, now: row.updatedAt)
                    } else {
                        let merged = Self.mergeRecurringDomain(rec, existing)
                        try Self.applyRecurringDomain(merged, to: row, encoder: encoder, now: sourceUpdatedAt)
                    }
                    return
                }
                let payload = try encoder.encode(rec)
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.name, to: rec.name) || changed
                changed = assignIfChanged(&row.kindRaw, to: rec.kind.rawValue) || changed
                changed = assignIfChanged(&row.amountYen, to: rec.amountYen) || changed
                changed = assignIfChanged(&row.categoryId, to: rec.categoryId) || changed
                changed = assignIfChanged(&row.accountId, to: rec.accountId) || changed
                changed = assignIfChanged(&row.payloadJSON, to: payload) || changed
                if changed { row.updatedAt = now }
            }
        )

        // 15. SDPayrollRecord
        try syncCollection(
            in: context,
            targets: Array(snapshot.payroll.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.payroll),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(payroll:),
            mergeDuplicate: { winner, loser in
                var merged = Self.mergePayrollDomain(
                    try decoder.decode(KMPayrollRecord.self, from: winner.payloadJSON),
                    try decoder.decode(KMPayrollRecord.self, from: loser.payloadJSON)
                )
                merged.updatedAt = max(merged.updatedAt, winner.updatedAt, loser.updatedAt)
                try Self.applyPayrollDomain(merged, to: winner, encoder: encoder)
            },
            makeModel: { index, pay in
                SDPayrollRecord(
                    recordId: pay.id,
                    ordinal: index,
                    actualTransactionId: pay.actualTransactionId,
                    statusRaw: pay.status.rawValue,
                    createdAt: pay.createdAt,
                    updatedAt: pay.updatedAt,
                    payloadJSON: try encoder.encode(pay)
                )
            },
            updateIfChanged: { row, entry in
                let (index, pay) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = max(sourceTimestamps.payroll[pay.id] ?? Date.distantPast, pay.updatedAt)
                    let existing = try decoder.decode(KMPayrollRecord.self, from: row.payloadJSON)
                    if row.updatedAt >= sourceUpdatedAt {
                        var merged = Self.mergePayrollDomain(existing, pay)
                        merged.updatedAt = row.updatedAt
                        try Self.applyPayrollDomain(merged, to: row, encoder: encoder)
                    } else {
                        var merged = Self.mergePayrollDomain(pay, existing)
                        merged.updatedAt = sourceUpdatedAt
                        try Self.applyPayrollDomain(merged, to: row, encoder: encoder)
                    }
                    return
                }
                let payload = try encoder.encode(pay)
                assignIfChanged(&row.ordinal, to: index)
                assignIfChanged(&row.actualTransactionId, to: pay.actualTransactionId)
                assignIfChanged(&row.statusRaw, to: pay.status.rawValue)
                assignIfChanged(&row.createdAt, to: pay.createdAt)
                assignIfChanged(&row.updatedAt, to: pay.updatedAt)
                assignIfChanged(&row.payloadJSON, to: payload)
            }
        )

        // 16. SDCategoryLearningRule
        try syncCollection(
            in: context,
            targets: Array(snapshot.rules.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.rules),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(rule:),
            mergeDuplicate: { winner, loser in
                let preservedUpdatedAt = max(winner.updatedAt, loser.updatedAt)
                let merged = Self.mergeCategoryLearningRuleDomain(
                    try decoder.decode(KMCategoryLearningRule.self, from: winner.payloadJSON),
                    try decoder.decode(KMCategoryLearningRule.self, from: loser.payloadJSON)
                )
                try Self.applyCategoryLearningRuleDomain(merged, to: winner, encoder: encoder, now: preservedUpdatedAt)
                if winner.updatedAt < preservedUpdatedAt {
                    winner.updatedAt = preservedUpdatedAt
                }
            },
            makeModel: { index, rule in
                let rowUpdatedAt: Date
                if case .additiveOnly = deletionScope {
                    rowUpdatedAt = sourceTimestamps.rules[rule.id] ?? now
                } else {
                    rowUpdatedAt = now
                }
                return SDCategoryLearningRule(
                    recordId: rule.id,
                    ordinal: index,
                    targetTypeRaw: rule.targetType.rawValue,
                    normalizedName: rule.normalizedName,
                    categoryId: rule.categoryId,
                    payloadJSON: try encoder.encode(rule),
                    updatedAt: rowUpdatedAt
                )
            },
            updateIfChanged: { row, entry in
                let (index, rule) = entry
                if case .additiveOnly = deletionScope {
                    let sourceUpdatedAt = sourceTimestamps.rules[rule.id] ?? Date.distantPast
                    let existing = try decoder.decode(KMCategoryLearningRule.self, from: row.payloadJSON)
                    if row.updatedAt >= sourceUpdatedAt {
                        let merged = Self.mergeCategoryLearningRuleDomain(existing, rule)
                        try Self.applyCategoryLearningRuleDomain(merged, to: row, encoder: encoder, now: row.updatedAt)
                    } else {
                        let merged = Self.mergeCategoryLearningRuleDomain(rule, existing)
                        try Self.applyCategoryLearningRuleDomain(merged, to: row, encoder: encoder, now: sourceUpdatedAt)
                    }
                    return
                }
                let payload = try encoder.encode(rule)
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.targetTypeRaw, to: rule.targetType.rawValue) || changed
                changed = assignIfChanged(&row.normalizedName, to: rule.normalizedName) || changed
                changed = assignIfChanged(&row.categoryId, to: rule.categoryId) || changed
                changed = assignIfChanged(&row.payloadJSON, to: payload) || changed
                if changed { row.updatedAt = now }
            }
        )

        // 17. SDCategoryRuleOverride
        try syncCollection(
            in: context,
            targets: Array(snapshot.ruleOverrides.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.ruleOverrides),
            modelKey: \.recordId,
            targetKey: { "\($0.element.targetType.rawValue):\($0.element.normalizedName)" },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(ruleOverride:),
            mergeDuplicate: { winner, loser in
                let preservedUpdatedAt = max(winner.updatedAt, loser.updatedAt)
                let merged = Self.mergeCategoryRuleOverrideDomain(
                    try decoder.decode(KMCategoryRuleOverride.self, from: winner.payloadJSON),
                    try decoder.decode(KMCategoryRuleOverride.self, from: loser.payloadJSON)
                )
                try Self.applyCategoryRuleOverrideDomain(merged, to: winner, encoder: encoder, now: preservedUpdatedAt)
                if winner.updatedAt < preservedUpdatedAt {
                    winner.updatedAt = preservedUpdatedAt
                }
            },
            makeModel: { index, override in
                let recordId = "\(override.targetType.rawValue):\(override.normalizedName)"
                let rowUpdatedAt: Date
                if case .additiveOnly = deletionScope {
                    rowUpdatedAt = sourceTimestamps.ruleOverrides[recordId] ?? now
                } else {
                    rowUpdatedAt = now
                }
                return SDCategoryRuleOverride(
                    recordId: recordId,
                    ordinal: index,
                    targetTypeRaw: override.targetType.rawValue,
                    normalizedName: override.normalizedName,
                    payloadJSON: try encoder.encode(override),
                    updatedAt: rowUpdatedAt
                )
            },
            updateIfChanged: { row, entry in
                let (index, override) = entry
                if case .additiveOnly = deletionScope {
                    let recordId = "\(override.targetType.rawValue):\(override.normalizedName)"
                    let sourceUpdatedAt = sourceTimestamps.ruleOverrides[recordId] ?? Date.distantPast
                    let existing = try decoder.decode(KMCategoryRuleOverride.self, from: row.payloadJSON)
                    if row.updatedAt >= sourceUpdatedAt {
                        let merged = Self.mergeCategoryRuleOverrideDomain(existing, override)
                        try Self.applyCategoryRuleOverrideDomain(merged, to: row, encoder: encoder, now: row.updatedAt)
                    } else {
                        let merged = Self.mergeCategoryRuleOverrideDomain(override, existing)
                        try Self.applyCategoryRuleOverrideDomain(merged, to: row, encoder: encoder, now: sourceUpdatedAt)
                    }
                    return
                }
                let payload = try encoder.encode(override)
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.targetTypeRaw, to: override.targetType.rawValue) || changed
                changed = assignIfChanged(&row.normalizedName, to: override.normalizedName) || changed
                changed = assignIfChanged(&row.payloadJSON, to: payload) || changed
                if changed { row.updatedAt = now }
            }
        )

        // 18. SDSingletonState
        let singletons: [(String, Data)] = [
            ("service-state", try encoder.encode(snapshot.serviceState)),
            ("ledger-writes", try encoder.encode(snapshot.ledgerWriteState)),
            ("master-writes", try encoder.encode(snapshot.masterWriteState)),
            ("settings", try encoder.encode(snapshot.settings.syncedHouseholdSettings)),
            ("monthly-settings", try encoder.encode(snapshot.monthlySettings)),
            ("native-budgets", try encoder.encode(snapshot.nativeBudgets)),
        ]
        try syncCollection(
            in: context,
            targets: singletons,
            deletionPolicy: monotonicMetaRevision ? .preserveAll : .removeExplicit([]),
            modelKey: \.key,
            targetKey: { $0.0 },
            modelUpdatedAt: \.updatedAt,
            isPreferred: Self.isPreferredSingleton,
            mergeDuplicate: { winner, loser in
                try Self.mergeSingletonRow(winner: winner, loser: loser, decoder: decoder, encoder: encoder)
            },
            makeModel: { key, payload in
                let rowUpdatedAt = monotonicMetaRevision ? (sourceTimestamps.singletons[key] ?? now) : now
                return SDSingletonState(key: key, payloadJSON: payload, updatedAt: rowUpdatedAt)
            },
            updateIfChanged: { row, entry in
                if monotonicMetaRevision {
                    let sourceUpdatedAt = sourceTimestamps.singletons[entry.0] ?? Date.distantPast
                    let targetIsNewer = row.updatedAt >= sourceUpdatedAt
                    let merged = try Self.mergeSingletonPayload(
                        key: entry.0,
                        newer: targetIsNewer ? row.payloadJSON : entry.1,
                        older: targetIsNewer ? entry.1 : row.payloadJSON,
                        decoder: decoder,
                        encoder: encoder
                    )
                    if assignIfChanged(&row.payloadJSON, to: merged) {
                        row.updatedAt = targetIsNewer ? row.updatedAt : sourceUpdatedAt
                    }
                } else if assignIfChanged(&row.payloadJSON, to: entry.1) {
                    row.updatedAt = now
                }
            }
        )

        // 19. SDArtifact
        switch artifactSync {
        case .replaceSet(let artifacts):
            try syncCollection(
                in: context,
                targets: artifacts,
                deletionPolicy: .removeUnlisted,
                modelKey: \.recordId,
                targetKey: \.metadata.id,
                modelUpdatedAt: \.createdAt,
                modelFingerprint: Self.fingerprint(artifact:),
                isPreferred: Self.isPreferredArtifact,
                mergeDuplicate: Self.mergeArtifactDuplicate,
                makeModel: { artifact in
                    SDArtifact(
                        recordId: artifact.metadata.id,
                        ownerKind: artifact.metadata.ownerKind,
                        ownerId: artifact.metadata.ownerId,
                        contentType: artifact.metadata.contentType,
                        createdAt: artifact.metadata.createdAt,
                        metadataJSON: try encoder.encode(artifact.metadata),
                        payload: artifact.data,
                        sha256: KMMigrationVerifier.sha256Hex(artifact.data)
                    )
                },
                updateIfChanged: { row, artifact in
                    let metadataJSON = try encoder.encode(artifact.metadata)
                    let digest = KMMigrationVerifier.sha256Hex(artifact.data)
                    assignIfChanged(&row.ownerKind, to: artifact.metadata.ownerKind)
                    assignIfChanged(&row.ownerId, to: artifact.metadata.ownerId)
                    assignIfChanged(&row.contentType, to: artifact.metadata.contentType)
                    assignIfChanged(&row.createdAt, to: artifact.metadata.createdAt)
                    assignIfChanged(&row.metadataJSON, to: metadataJSON)
                    if row.sha256 != digest {
                        row.payload = artifact.data
                        row.sha256 = digest
                    }
                }
            )
        case .incremental(let upserts, let explicitDeletions):
            if !upserts.isEmpty || !explicitDeletions.isEmpty {
                try syncCollection(
                    in: context,
                    targets: upserts,
                    deletionPolicy: .removeExplicit(explicitDeletions),
                    modelKey: \.recordId,
                    targetKey: \.metadata.id,
                    modelUpdatedAt: \.createdAt,
                    modelFingerprint: Self.fingerprint(artifact:),
                    isPreferred: Self.isPreferredArtifact,
                    mergeDuplicate: Self.mergeArtifactDuplicate,
                    makeModel: { artifact in
                        SDArtifact(
                            recordId: artifact.metadata.id,
                            ownerKind: artifact.metadata.ownerKind,
                            ownerId: artifact.metadata.ownerId,
                            contentType: artifact.metadata.contentType,
                            createdAt: artifact.metadata.createdAt,
                            metadataJSON: try encoder.encode(artifact.metadata),
                            payload: artifact.data,
                            sha256: KMMigrationVerifier.sha256Hex(artifact.data)
                        )
                    },
                    updateIfChanged: { row, artifact in
                        let metadataJSON = try encoder.encode(artifact.metadata)
                        let digest = KMMigrationVerifier.sha256Hex(artifact.data)
                        assignIfChanged(&row.ownerKind, to: artifact.metadata.ownerKind)
                        assignIfChanged(&row.ownerId, to: artifact.metadata.ownerId)
                        assignIfChanged(&row.contentType, to: artifact.metadata.contentType)
                        assignIfChanged(&row.createdAt, to: artifact.metadata.createdAt)
                        assignIfChanged(&row.metadataJSON, to: metadataJSON)
                        if row.sha256 != digest {
                            row.payload = artifact.data
                            row.sha256 = digest
                        }
                    }
                )
            }
        case .additiveOnly(let artifacts):
            try syncCollection(
                in: context,
                targets: artifacts,
                deletionPolicy: .preserveAll,
                modelKey: \.recordId,
                targetKey: \.metadata.id,
                modelUpdatedAt: \.createdAt,
                modelFingerprint: Self.fingerprint(artifact:),
                isPreferred: Self.isPreferredArtifact,
                mergeDuplicate: Self.mergeArtifactDuplicate,
                makeModel: { artifact in
                    SDArtifact(
                        recordId: artifact.metadata.id,
                        ownerKind: artifact.metadata.ownerKind,
                        ownerId: artifact.metadata.ownerId,
                        contentType: artifact.metadata.contentType,
                        createdAt: artifact.metadata.createdAt,
                        metadataJSON: try encoder.encode(artifact.metadata),
                        payload: artifact.data,
                        sha256: KMMigrationVerifier.sha256Hex(artifact.data)
                    )
                },
                updateIfChanged: { row, artifact in
                    let sourceCreatedAt = max(sourceTimestamps.artifacts[artifact.metadata.id] ?? Date.distantPast, artifact.metadata.createdAt)
                    let targetHasPayload = !row.payload.isEmpty
                    let sourceHasPayload = !artifact.data.isEmpty
                    if targetHasPayload && !sourceHasPayload {
                        return
                    }
                    if targetHasPayload == sourceHasPayload && row.createdAt >= sourceCreatedAt {
                        return
                    }
                    let metadataJSON = try encoder.encode(artifact.metadata)
                    let digest = KMMigrationVerifier.sha256Hex(artifact.data)
                    assignIfChanged(&row.ownerKind, to: artifact.metadata.ownerKind)
                    assignIfChanged(&row.ownerId, to: artifact.metadata.ownerId)
                    assignIfChanged(&row.contentType, to: artifact.metadata.contentType)
                    assignIfChanged(&row.createdAt, to: sourceCreatedAt)
                    assignIfChanged(&row.metadataJSON, to: metadataJSON)
                    if row.sha256 != digest {
                        row.payload = artifact.data
                        row.sha256 = digest
                    }
                }
            )
        }
    }

    // MARK: - Snapshot Reading (Duplicate-Merging for CloudKit)

    private struct SnapshotReadResult {
        let snapshot: KMLegacySnapshot
        let observed: ObservedStoreSnapshot
    }

    private static func groupedDuplicates<Model>(
        _ rows: [Model],
        key: (Model) -> String,
        isPreferred: (Model, Model) -> Bool,
        hadDuplicates: inout Bool
    ) -> [[Model]] {
        var order: [String] = []
        order.reserveCapacity(rows.count)
        var groups: [String: [Model]] = [:]
        groups.reserveCapacity(rows.count)
        for row in rows {
            let k = key(row)
            if groups[k] == nil {
                order.append(k)
            }
            groups[k, default: []].append(row)
        }
        return order.compactMap { k in
            guard let group = groups[k], !group.isEmpty else { return nil }
            if group.count > 1 {
                hadDuplicates = true
                return group.sorted(by: isPreferred)
            }
            return group
        }
    }

    private static func readSnapshot(in context: ModelContext) throws -> KMLegacySnapshot {
        try readSnapshotState(in: context).snapshot
    }

    private static func readSnapshotState(in context: ModelContext) throws -> SnapshotReadResult {
        let decoder = KMJSON.decoder()
        let encoder = KMJSON.encoder()
        var hadDuplicates = false

        let metas = try context.fetch(FetchDescriptor<SDHouseholdMeta>())
        guard !metas.isEmpty else {
            throw KMDataError.invalidData("SwiftDataストアのメタ情報が欠けています。")
        }
        if metas.count > 1 { hadDuplicates = true }
        let sortedMetas = metas.sorted(by: Self.isPreferredHouseholdMeta)
        let topMeta = sortedMetas[0]
        let mergedRevision = sortedMetas.map(\.revision).max() ?? topMeta.revision
        let mergedSchemaVersion = sortedMetas.map(\.schemaVersion).max() ?? topMeta.schemaVersion
        let canonicalBudgetId = sortedMetas.first(where: { !$0.budgetId.isEmpty })?.budgetId ?? topMeta.budgetId

        let accountGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDAccount>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(account:)) },
            hadDuplicates: &hadDuplicates
        )
        let accounts: [KMAccount] = try accountGroups.map { group in
            var merged = try Self.decodeAccount(group[0])
            for loserRow in group.dropFirst() {
                merged = Self.mergeAccountDomain(merged, try Self.decodeAccount(loserRow))
            }
            return merged
        }

        let categoryGroupGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDCategoryGroup>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(categoryGroup:)) },
            hadDuplicates: &hadDuplicates
        )
        let groups: [KMCategoryGroup] = try categoryGroupGroups.map { group in
            var merged = try Self.decodeCategoryGroup(group[0], decoder: decoder)
            for loserRow in group.dropFirst() {
                merged = Self.mergeCategoryGroupDomain(merged, try Self.decodeCategoryGroup(loserRow, decoder: decoder))
            }
            return merged
        }

        let categoryGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDCategory>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(category:)) },
            hadDuplicates: &hadDuplicates
        )
        let categories: [KMCategory] = try categoryGroups.map { group in
            var merged = try Self.decodeCategory(group[0])
            for loserRow in group.dropFirst() {
                merged = Self.mergeCategoryDomain(merged, try Self.decodeCategory(loserRow))
            }
            return merged
        }

        let payeeGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDPayee>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(payee:)) },
            hadDuplicates: &hadDuplicates
        )
        let payees: [KMPayee] = payeeGroups.map { group in
            var merged = KMPayee(id: group[0].recordId, name: group[0].name, transferAccountId: group[0].transferAccountId)
            for loserRow in group.dropFirst() {
                if merged.name.isEmpty { merged.name = loserRow.name }
                if merged.transferAccountId == nil { merged.transferAccountId = loserRow.transferAccountId }
            }
            return merged
        }

        let transactionGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDTransaction>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(transaction:)) },
            hadDuplicates: &hadDuplicates
        )
        var transactions: [KMTransaction] = []
        transactions.reserveCapacity(transactionGroups.count)
        for group in transactionGroups {
            let activeRows = group.filter { $0.deletedAt == nil }
            let maxDeletedAt = group.compactMap(\.deletedAt).max()
            let latestActiveUpdatedAt = activeRows.map(\.updatedAt).max() ?? Date.distantPast
            if let deleted = maxDeletedAt, deleted >= latestActiveUpdatedAt {
                continue
            }
            guard let primaryActive = activeRows.first else {
                continue
            }
            var merged = try Self.decodeTransaction(primaryActive, decoder: decoder)
            for otherActive in activeRows.dropFirst() {
                merged = Self.mergeTransactionDomain(merged, try Self.decodeTransaction(otherActive, decoder: decoder))
            }
            transactions.append(merged)
        }

        let receiptGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDReceipt>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(receipt:)) },
            hadDuplicates: &hadDuplicates
        )
        let receipts: [KMReceipt] = try receiptGroups.map { group in
            var merged = try decoder.decode(KMReceipt.self, from: group[0].payloadJSON)
            for loserRow in group.dropFirst() {
                merged = Self.mergeReceiptDomain(merged, try decoder.decode(KMReceipt.self, from: loserRow.payloadJSON))
            }
            return merged
        }

        let draftGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDReceiptDraft>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(receiptDraft:)) },
            hadDuplicates: &hadDuplicates
        )
        var receiptDrafts: [String: KMLocalRecord<KMReceiptDraft>] = [:]
        receiptDrafts.reserveCapacity(draftGroups.count)
        for group in draftGroups {
            var merged = try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: group[0].payloadJSON)
            for loserRow in group.dropFirst() {
                merged = Self.mergeReceiptDraftDomain(merged, try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: loserRow.payloadJSON))
            }
            receiptDrafts[group[0].recordId] = merged
        }

        let importGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDStatementImport>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(statementImport:)) },
            hadDuplicates: &hadDuplicates
        )
        let imports: [KMLocalRecord<KMStatementImport>] = try importGroups.map { group in
            var merged = try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: group[0].payloadJSON)
            for loserRow in group.dropFirst() {
                merged = Self.mergeStatementImportDomain(merged, try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: loserRow.payloadJSON))
            }
            return merged
        }

        let statementGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDStatementTransaction>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(statementTransaction:)) },
            hadDuplicates: &hadDuplicates
        )
        let statements: [KMStatementTransaction] = try statementGroups.map { group in
            var merged = try decoder.decode(KMStatementTransaction.self, from: group[0].payloadJSON)
            for loserRow in group.dropFirst() {
                merged = Self.mergeStatementTransactionDomain(merged, try decoder.decode(KMStatementTransaction.self, from: loserRow.payloadJSON))
            }
            return merged
        }

        let runGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDReconciliationRun>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.completedAt, fingerprint: Self.fingerprint(reconciliationRun:)) },
            hadDuplicates: &hadDuplicates
        )
        let runs: [KMReconciliationRun] = try runGroups.map { group in
            var merged = try decoder.decode(KMReconciliationRun.self, from: group[0].payloadJSON)
            for loserRow in group.dropFirst() {
                merged = Self.mergeReconciliationRunDomain(merged, try decoder.decode(KMReconciliationRun.self, from: loserRow.payloadJSON))
            }
            return merged
        }

        let resolutionGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDReconciliationResolution>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(reconciliationResolution:)) },
            hadDuplicates: &hadDuplicates
        )
        let resolutions: [KMReconciliationResolution] = try resolutionGroups.map { group in
            var merged = try decoder.decode(KMReconciliationResolution.self, from: group[0].payloadJSON)
            for loserRow in group.dropFirst() {
                merged = Self.mergeReconciliationResolutionDomain(merged, try decoder.decode(KMReconciliationResolution.self, from: loserRow.payloadJSON))
            }
            return merged
        }

        let suspectedGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDSuspectedStatement>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.statementId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.markedAt, fingerprint: Self.fingerprint(suspected:)) },
            hadDuplicates: &hadDuplicates
        )
        let suspected = suspectedGroups.map { group in
            let maxMarkedAt = group.map(\.markedAt).max() ?? group[0].markedAt
            return KMSuspectedStatement(statementId: group[0].statementId, markedAt: maxMarkedAt)
        }

        let recurringGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDRecurringTransaction>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(recurring:)) },
            hadDuplicates: &hadDuplicates
        )
        let recurring: [KMRecurringTransaction] = try recurringGroups.map { group in
            var merged = try decoder.decode(KMRecurringTransaction.self, from: group[0].payloadJSON)
            for loserRow in group.dropFirst() {
                merged = Self.mergeRecurringDomain(merged, try decoder.decode(KMRecurringTransaction.self, from: loserRow.payloadJSON))
            }
            return merged
        }

        let payrollGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDPayrollRecord>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(payroll:)) },
            hadDuplicates: &hadDuplicates
        )
        let payroll: [KMPayrollRecord] = try payrollGroups.map { group in
            var merged = try decoder.decode(KMPayrollRecord.self, from: group[0].payloadJSON)
            for loserRow in group.dropFirst() {
                merged = Self.mergePayrollDomain(merged, try decoder.decode(KMPayrollRecord.self, from: loserRow.payloadJSON))
            }
            return merged
        }

        let ruleGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDCategoryLearningRule>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(rule:)) },
            hadDuplicates: &hadDuplicates
        )
        let rules: [KMCategoryLearningRule] = try ruleGroups.map { group in
            var merged = try decoder.decode(KMCategoryLearningRule.self, from: group[0].payloadJSON)
            for loserRow in group.dropFirst() {
                merged = Self.mergeCategoryLearningRuleDomain(merged, try decoder.decode(KMCategoryLearningRule.self, from: loserRow.payloadJSON))
            }
            return merged
        }

        let overrideGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDCategoryRuleOverride>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(ruleOverride:)) },
            hadDuplicates: &hadDuplicates
        )
        let ruleOverrides: [KMCategoryRuleOverride] = try overrideGroups.map { group in
            var merged = try decoder.decode(KMCategoryRuleOverride.self, from: group[0].payloadJSON)
            for loserRow in group.dropFirst() {
                merged = Self.mergeCategoryRuleOverrideDomain(merged, try decoder.decode(KMCategoryRuleOverride.self, from: loserRow.payloadJSON))
            }
            return merged
        }

        let singletonGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDSingletonState>()),
            key: \.key,
            isPreferred: Self.isPreferredSingleton,
            hadDuplicates: &hadDuplicates
        )
        var singletonMap: [String: Data] = [:]
        singletonMap.reserveCapacity(singletonGroups.count)
        for group in singletonGroups {
            let key = group[0].key
            var mergedPayload = group[0].payloadJSON
            for loserRow in group.dropFirst() {
                mergedPayload = try Self.mergeSingletonPayload(
                    key: key,
                    newer: mergedPayload,
                    older: loserRow.payloadJSON,
                    decoder: decoder,
                    encoder: encoder
                )
            }
            singletonMap[key] = mergedPayload
        }

        func decodeSingleton<T: Decodable>(_ key: String, _ type: T.Type) throws -> T {
            guard let data = singletonMap[key] else {
                throw KMDataError.invalidData("SwiftDataの設定（\(key)）が欠けています。")
            }
            return try decoder.decode(type, from: data)
        }

        let serviceState = try decodeSingleton("service-state", KMServiceState.self)
        let ledgerWriteState = try decodeSingleton("ledger-writes", KMLedgerWriteState.self)
        let masterWriteState = try decodeSingleton("master-writes", KMMasterWriteState.self)
        var settings = try decodeSingleton("settings", KMAppSettings.self)
        var monthlySettings = try decodeSingleton("monthly-settings", KMMonthlyBudgetSettings.self)
        if !canonicalBudgetId.isEmpty && monthlySettings.budgetId != canonicalBudgetId {
            monthlySettings.budgetId = canonicalBudgetId
        }
        let nativeBudgets = try decodeSingleton("native-budgets", [String: [String: Int]].self)

        let deviceRows = try context.fetch(FetchDescriptor<SDLocalDeviceSettings>())
        if deviceRows.count > 1 { hadDuplicates = true }
        if let device = deviceRows.sorted(by: Self.isPreferredDeviceSettings).first {
            if let theme = KMThemePreference(rawValue: device.themeRaw) {
                settings.theme = theme
            }
            settings.receiptMaskingEnabled = device.receiptMaskingEnabled
        }

        let artifactGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDArtifact>(sortBy: [SortDescriptor(\.recordId)])),
            key: \.recordId,
            isPreferred: Self.isPreferredArtifact,
            hadDuplicates: &hadDuplicates
        )
        let artifacts: [KMBackupArtifact] = try artifactGroups.map { group in
            let row = group[0]
            let metadataData = group.first(where: { !$0.metadataJSON.isEmpty })?.metadataJSON ?? row.metadataJSON
            let metadata = try decoder.decode(KMBackupManifest.Raw.self, from: metadataData)
            return KMBackupArtifact(metadata: metadata, data: row.payload)
        }

        let provenanceGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDProvenance>(sortBy: [SortDescriptor(\.recordId)])),
            key: \.recordId,
            isPreferred: { Self.isPreferredRow($0, $1, updatedAt: \.updatedAt, fingerprint: Self.fingerprint(provenance:)) },
            hadDuplicates: &hadDuplicates
        )
        let provenance = provenanceGroups.map { KMLegacyProvenanceEntry(id: $0[0].recordId, payload: $0[0].payload) }

        let snapshot = KMLegacySnapshot(
            transactions: transactions,
            accounts: accounts,
            categories: categories,
            groups: groups,
            payees: payees,
            receipts: receipts,
            receiptDrafts: receiptDrafts,
            imports: imports,
            statements: statements,
            runs: runs,
            resolutions: resolutions,
            suspected: suspected,
            recurring: recurring,
            payroll: payroll,
            rules: rules,
            ruleOverrides: ruleOverrides,
            serviceState: serviceState,
            ledgerWriteState: ledgerWriteState,
            masterWriteState: masterWriteState,
            settings: settings,
            monthlySettings: monthlySettings,
            nativeBudgets: nativeBudgets,
            artifacts: artifacts,
            provenance: provenance,
            revision: mergedRevision,
            sourceUserVersion: mergedSchemaVersion,
            normalizedUserVersion: 4
        )
        let observed = ObservedStoreSnapshot(
            metaRows: Set(metas.map(Self.fingerprint(meta:))),
            winnerRevision: mergedRevision,
            winnerRevisionToken: topMeta.revisionToken,
            hadDuplicateRows: hadDuplicates,
            collections: [
                .accounts: Self.makeObservedCollection(groups: accountGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(account:)),
                .groups: Self.makeObservedCollection(groups: categoryGroupGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(categoryGroup:)),
                .categories: Self.makeObservedCollection(groups: categoryGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(category:)),
                .payees: Self.makeObservedCollection(groups: payeeGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(payee:)),
                .transactions: Self.makeObservedCollection(groups: transactionGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(transaction:)),
                .receipts: Self.makeObservedCollection(groups: receiptGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(receipt:)),
                .receiptDrafts: Self.makeObservedCollection(groups: draftGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(receiptDraft:)),
                .imports: Self.makeObservedCollection(groups: importGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(statementImport:)),
                .statements: Self.makeObservedCollection(groups: statementGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(statementTransaction:)),
                .runs: Self.makeObservedCollection(groups: runGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(reconciliationRun:)),
                .resolutions: Self.makeObservedCollection(groups: resolutionGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(reconciliationResolution:)),
                .suspected: Self.makeObservedCollection(groups: suspectedGroups, key: { $0.statementId }, fingerprint: Self.fingerprint(suspected:)),
                .recurring: Self.makeObservedCollection(groups: recurringGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(recurring:)),
                .payroll: Self.makeObservedCollection(groups: payrollGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(payroll:)),
                .rules: Self.makeObservedCollection(groups: ruleGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(rule:)),
                .ruleOverrides: Self.makeObservedCollection(groups: overrideGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(ruleOverride:)),
                .singletons: Self.makeObservedCollection(groups: singletonGroups, key: { $0.key }, fingerprint: Self.fingerprint(singleton:)),
                .artifacts: Self.makeObservedCollection(groups: artifactGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(artifact:)),
                .deviceSettings: Self.makeObservedCollection(rows: deviceRows, key: { _ in "device" }, fingerprint: Self.fingerprint(deviceSettings:)),
                .provenance: Self.makeObservedCollection(groups: provenanceGroups, key: { $0.recordId }, fingerprint: Self.fingerprint(provenance:))
            ]
        )
        return SnapshotReadResult(
            snapshot: snapshot,
            observed: observed
        )
    }

    // MARK: - Store Access & Serialization

    private func serialized<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        try await queue.run(operation)
    }

    private func discardCache() {
        cachedStore = nil
        cachedObservedSnapshot = nil
        cachedReconciledSourceIds = nil
        cachedReconciledImpact = nil
    }

    private func ensureLoaded() throws -> (store: KMInMemoryStore, observed: ObservedStoreSnapshot) {
        if let store = cachedStore, let observed = cachedObservedSnapshot {
            return (store, observed)
        }
        let readContext = Self.makeReadContext(in: try containerForDiskRead())
        let readResult = try Self.readSnapshotState(in: readContext)
        let store = readResult.snapshot.toInMemoryStore()
        cachedStore = store
        cachedObservedSnapshot = readResult.observed
        return (store, readResult.observed)
    }

    private static func verifyHouseholdMetaForCommit(
        in context: ModelContext,
        currentRevision: Int,
        currentRevisionToken: String,
        observed: ObservedStoreSnapshot
    ) throws -> [SDHouseholdMeta] {
        let metas = try context.fetch(FetchDescriptor<SDHouseholdMeta>())
        guard !metas.isEmpty else {
            throw KMDataError.invalidData("SwiftDataストアのメタ情報が欠けています。")
        }
        let sortedMetas = metas.sorted(by: Self.isPreferredHouseholdMeta)
        let diskMeta = sortedMetas[0]
        guard diskMeta.revision == currentRevision else {
            throw KMDataError.staleRevision
        }
        if !currentRevisionToken.isEmpty,
           !diskMeta.revisionToken.isEmpty,
           diskMeta.revisionToken != currentRevisionToken {
            throw KMDataError.staleRevision
        }
        guard Set(metas.map(Self.fingerprint(meta:))) == observed.metaRows else {
            throw KMDataError.staleRevision
        }
        return sortedMetas
    }

    private func commitWorkingCopy(
        _ working: KMInMemoryStore,
        base: KMInMemoryStore,
        observed: ObservedStoreSnapshot
    ) throws -> Int {
        let currentRevision = observed.winnerRevision
        let currentRevisionToken = observed.winnerRevisionToken
        guard currentRevision < Int.max else { throw KMDataError.invalidData("端末DBの世代番号が上限です。") }
        let nextRevision = currentRevision + 1
        let nextRevisionToken = UUID().uuidString

        let baseSnapshot = KMLegacySnapshot(
            from: base,
            artifacts: [],
            provenance: [],
            revision: currentRevision,
            sourceUserVersion: 4
        )
        let nextSnapshot = KMLegacySnapshot(
            from: working,
            artifacts: [],
            provenance: [],
            revision: nextRevision,
            sourceUserVersion: 4
        )
        let delta = Self.computeDelta(from: baseSnapshot, to: nextSnapshot)

        let retainedArtifacts = working.artifactIds
            .union(working.pendingArtifacts.map(\.metadata.id))
            .union(working.imageValues.keys)
        let deletedArtifactIds = base.artifactIds.subtracting(retainedArtifacts)
        let hasArtifactChanges = !working.pendingArtifacts.isEmpty || !deletedArtifactIds.isEmpty
        let needsDuplicateConsolidation = observed.hadDuplicateRows

        guard delta.hasAnyChanges || hasArtifactChanges || needsDuplicateConsolidation else {
            // Even on a no-op write, reject if SDHouseholdMeta or any collection row count drifted on disk since load.
            let checkContext = Self.makeReadContext(in: try containerForDiskRead())
            let diskMetas = try checkContext.fetch(FetchDescriptor<SDHouseholdMeta>())
            guard !diskMetas.isEmpty else {
                discardCache()
                throw KMDataError.invalidData("SwiftDataストアのメタ情報が欠けています。")
            }
            if Set(diskMetas.map(Self.fingerprint(meta:))) != observed.metaRows {
                discardCache()
                throw KMDataError.staleRevision
            }
            if try Self.hasUnobservedCollectionDrift(in: checkContext, observed: observed, excluding: []) {
                discardCache()
                throw KMDataError.staleRevision
            }
            return currentRevision
        }

        var detectedUnrelatedDrift = false
        var touchedCollections: Set<ObservedCollectionKind> = []
        var expectedDigestsByCollection: [ObservedCollectionKind: [String: Data?]] = [:]
        var expectedMetaContent: ObservedMetaContent? = nil
        let didWriteSync = delta.hasSyncChanges || hasArtifactChanges || needsDuplicateConsolidation
        let didWriteLocal = delta.deviceSettings != nil || needsDuplicateConsolidation
        var syncChangedBeforeSave = false
        var localChangedBeforeSave = false

        do {
            // In CloudKit mode, preflight Stage 1 against the `.disabled` disk-read container when
            // an external SQLite commit occurred so stale writes fail fast without tearing down the
            // active CloudKit container.
            if syncCloudKitDecision != .none && hasExternalDiskChange() {
                let preflightContext = Self.makeReadContext(in: try containerForDiskRead())
                _ = try Self.verifyHouseholdMetaForCommit(
                    in: preflightContext,
                    currentRevision: currentRevision,
                    currentRevisionToken: currentRevisionToken,
                    observed: observed
                )
            }

            let writeContainer = try refreshContainerForWriteIfNeeded()
            let syncBaseline = syncVersionWatcher?.currentVersion()
            let localBaseline = localVersionWatcher?.currentVersion()
            try Self.withTransactionContext(
                in: writeContainer,
                beforeSave: beforeCommitSaveForTesting,
                onBeforeSQLiteSave: {
                    syncChangedBeforeSave = self.syncVersionWatcher?.hasExternalChange(since: syncBaseline) ?? true
                    localChangedBeforeSave = self.localVersionWatcher?.hasExternalChange(since: localBaseline) ?? true
                },
                onAfterSQLiteSave: {
                    self.acknowledgeOwnCommit(
                        sync: didWriteSync && !syncChangedBeforeSave,
                        local: didWriteLocal && !localChangedBeforeSave
                    )
                }
            ) { context in
                guard let diskState = try KMStorageState.load(from: baseDirectory),
                      diskState.swiftDataStoreId == activeStoreId else {
                    throw KMDataError.staleProfile
                }

                // Stage 1: Verify the complete SDHouseholdMeta row set BEFORE merging/deleting losers or mutating records.
                let sortedMetas = try Self.verifyHouseholdMetaForCommit(
                    in: context,
                    currentRevision: currentRevision,
                    currentRevisionToken: currentRevisionToken,
                    observed: observed
                )
                let diskMeta = sortedMetas[0]

                let now = Date()
                // Merge pre-existing duplicate SDHouseholdMeta rows (already reflected in `observed`) before deleting redundant copies.
                for loser in sortedMetas.dropFirst() {
                    Self.mergeHouseholdMeta(winner: diskMeta, loser: loser)
                    context.delete(loser)
                }

                // Stage 2: Verify observed row fingerprints for every touched key before duplicate deletion or overwrite.
                let outcome = try Self.applyDelta(
                    delta,
                    artifactUpserts: working.pendingArtifacts,
                    artifactDeletions: deletedArtifactIds,
                    observed: observed,
                    in: context,
                    now: now
                )
                detectedUnrelatedDrift = outcome.detectedUnrelatedDrift
                touchedCollections = outcome.touchedCollections
                expectedDigestsByCollection = outcome.expectedDigestsByCollection

                if !detectedUnrelatedDrift && !needsDuplicateConsolidation {
                    if try Self.hasUnobservedCollectionDrift(
                        in: context,
                        observed: observed,
                        excluding: touchedCollections
                    ) {
                        detectedUnrelatedDrift = true
                    }
                }

                if needsDuplicateConsolidation {
                    let alreadyHandledKeys = expectedDigestsByCollection.mapValues { Set($0.keys) }
                    try Self.consolidateDuplicates(
                        in: context,
                        canonicalBudgetId: diskMeta.budgetId,
                        observed: observed,
                        excludingKeysByCollection: alreadyHandledKeys,
                        now: now
                    )
                }

                if delta.hasSyncChanges || hasArtifactChanges || needsDuplicateConsolidation {
                    diskMeta.revision = nextRevision
                    diskMeta.revisionToken = nextRevisionToken
                    diskMeta.schemaVersion = max(diskMeta.schemaVersion, 4)
                    if let lid = storageState.legacyProfileId, diskMeta.legacyProfileId == nil {
                        diskMeta.legacyProfileId = lid.uuidString
                    }
                    diskMeta.updatedAt = now
                }
                expectedMetaContent = Self.metaContent(diskMeta)
            }
        } catch {
            discardCache()
            throw error
        }

        let didUpdateMeta = delta.hasSyncChanges || hasArtifactChanges || needsDuplicateConsolidation
        let committedRevision = didUpdateMeta ? nextRevision : currentRevision
        let committedToken = didUpdateMeta ? nextRevisionToken : currentRevisionToken
        let touchedArtifactKeys = Set(working.pendingArtifacts.map(\.metadata.id)).union(deletedArtifactIds)
        working.artifactIds = retainedArtifacts
        working.pendingArtifacts = []
        working.imageValues = [:]
        if detectedUnrelatedDrift || needsDuplicateConsolidation || syncChangedBeforeSave || localChangedBeforeSave {
            // Force a fresh load on the next operation so unrelated remote rows, consolidated duplicates,
            // or concurrent external commits observed right before save are reflected.
            discardCache()
        } else {
            do {
                if let afterCommitSaveForTesting {
                    try afterCommitSaveForTesting()
                }
                let refreshContext = Self.makeReadContext(in: try containerForDiskRead())
                if let expectedMetaContent,
                   let refreshed = try Self.refreshObservedSnapshot(
                    observed,
                    in: refreshContext,
                    touchedCollections: touchedCollections,
                    delta: delta,
                    touchedArtifactKeys: touchedArtifactKeys,
                    expectedDigestsByCollection: expectedDigestsByCollection,
                    expectedMeta: expectedMetaContent,
                    metaUpdated: didUpdateMeta,
                    newRevision: committedRevision,
                    newRevisionToken: committedToken
                ) {
                    cachedStore = working
                    cachedObservedSnapshot = refreshed
                } else {
                    discardCache()
                }
            } catch {
                // Commit already succeeded on disk; drop cache rather than reporting a false save failure.
                discardCache()
            }
        }
        return committedRevision
    }

    /// Rejects editing a transaction whose on-disk row set (content, tombstone, or duplicate count)
    /// changed since this store loaded its cache, before in-memory validation masks `.staleRevision`.
    private func verifyCachedTransactionUnchangedOnDisk(
        id: String,
        in base: KMInMemoryStore,
        observed: ObservedStoreSnapshot
    ) throws {
        guard !id.isEmpty, base.transactionValues.contains(where: { $0.id == id }) else { return }
        let readContext = Self.makeReadContext(in: try containerForDiskRead())
        let targetId = id
        let rows = try readContext.fetch(
            FetchDescriptor<SDTransaction>(predicate: #Predicate { $0.recordId == targetId })
        )
        let actual = Set(rows.map(Self.fingerprint(transaction:)))
        let expected = observed.collections[.transactions]?.rowsByKey[id] ?? []
        if actual.isEmpty || actual != expected {
            discardCache()
            throw KMDataError.staleRevision
        }
    }

    private func access<T>(
        _ writing: Bool = false,
        verifyTransactionId: String? = nil,
        _ action: (KMInMemoryStore) async throws -> T
    ) async throws -> T {
        try await serialized {
            let (base, observed) = try ensureLoaded()
            if let verifyTransactionId {
                try verifyCachedTransactionUnchangedOnDisk(id: verifyTransactionId, in: base, observed: observed)
            }
            let working = base.operationCopy()
            let value = try await action(working)
            if writing {
                _ = try commitWorkingCopy(working, base: base, observed: observed)
            }
            return value
        }
    }

    /// Pre-opens the target `ModelContainer` BEFORE committing `storage-state.json` atomically so a
    /// container open failure never leaves `storage-state.json` pointing at an unopenable store.
    private func commitStateAndSwitchContainer(to storeId: UUID, state: KMStorageState) throws {
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: storeId)
        let decision = KMCloudKitGate.resolve(role: .householdSync, state: state, policy: cloudKitPolicy)
        let newContainer = try Self.makeContainer(
            storeDirectory: storeDir,
            role: .householdSync,
            state: state,
            policy: cloudKitPolicy
        )
        try state.saveAtomically(to: baseDirectory)
        self.container = newContainer
        self.activeStoreId = storeId
        self.storageState = state
        self.syncCloudKitDecision = decision
        self.installVersionWatchers(for: storeDir)
        self.discardCache()
    }

    /// Diff-updates only device-local settings (`SDLocalDeviceSettings`) inside an existing
    /// target SwiftData store without opening or mutating `household-sync.store`.
    private static func syncDeviceSettings(
        theme: KMThemePreference,
        receiptMaskingEnabled: Bool,
        in storeDirectory: URL,
        now: Date = Date()
    ) throws {
        let localConfig = KMCloudKitGate.makeLocalConfiguration(storeDirectory: storeDirectory)
        let targetContainer = try ModelContainer(
            for: KMSwiftDataSchema.localSchema,
            configurations: [localConfig]
        )
        try withTransactionContext(in: targetContainer) { context in
            let deviceRows = try context.fetch(FetchDescriptor<SDLocalDeviceSettings>())
            let sortedDevices = deviceRows.sorted(by: Self.isPreferredDeviceSettings)
            if let device = sortedDevices.first {
                for loser in sortedDevices.dropFirst() {
                    context.delete(loser)
                }
                var changed = false
                changed = assignIfChanged(&device.themeRaw, to: theme.rawValue) || changed
                changed = assignIfChanged(&device.receiptMaskingEnabled, to: receiptMaskingEnabled) || changed
                if changed { device.updatedAt = now }
            } else {
                context.insert(
                    SDLocalDeviceSettings(
                        recordId: "device",
                        themeRaw: theme.rawValue,
                        receiptMaskingEnabled: receiptMaskingEnabled,
                        updatedAt: now
                    )
                )
            }
        }
    }

    // MARK: - KMHouseholdBackupStore

    func exportNativeBackup() async throws -> URL {
        try await serialized {
            defer { discardCache() }
            let timestamp = Date()
            let snapshot = try Self.readSnapshot(in: Self.makeReadContext(in: try containerForDiskRead()))

            let tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: tempDirectory) }

            let sqliteURL = tempDirectory.appendingPathComponent("export.sqlite")
            let db = try KMStoreDatabase(url: sqliteURL)
            let mem = snapshot.toInMemoryStore()
            try db.saveArtifacts(snapshot.artifacts)
            try db.save(mem)
            for prov in snapshot.provenance {
                try db.preserve(prov.id, data: prov.payload)
            }
            let snapshotURL = tempDirectory.appendingPathComponent("snapshot.sqlite")
            try db.snapshot(to: snapshotURL)
            let sqliteData = try Data(contentsOf: snapshotURL, options: [.mappedIfSafe])
            let artifactPairs = snapshot.artifacts.map { ($0.metadata.id, $0.data) }
            let archive = try KMNativeBackup.package(database: sqliteData, artifacts: artifactPairs, exportedAt: timestamp)
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("KakeiMatch-\(UUID().uuidString).kmib")
            try archive.write(to: output, options: .atomic)

            // Record lastExportAt in SwiftData from a fresh baseline (never from a stale pre-export cache).
            do {
                discardCache()
                let (base, observed) = try ensureLoaded()
                let working = base.operationCopy()
                working.settingsValue.lastExportAt = timestamp
                _ = try commitWorkingCopy(working, base: base, observed: observed)
            } catch {
                try? FileManager.default.removeItem(at: output)
                throw error
            }
            return output
        }
    }

    func importBackup(from url: URL) async throws {
        try await serialized {
            defer { discardCache() }
            let file = try Data(contentsOf: url, options: [.mappedIfSafe])
            let magic = Data(file.prefix(8))

            let currentDevice = try Self.readSnapshot(in: Self.makeReadContext(in: try containerForDiskRead())).settings
            let importedSnapshot: KMLegacySnapshot

            if KMNativeBackup.isNativeBackup(prefix: magic) {
                let backup = try KMNativeBackup.read(url: url)
                let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: tempDir) }
                let dbURL = tempDir.appendingPathComponent("incoming.sqlite")
                try backup.database.write(to: dbURL, options: [.atomic])
                var snap = try KMLegacySQLiteReader.read(snapshotSQLiteURL: dbURL)
                snap.settings.theme = currentDevice.theme
                snap.settings.receiptMaskingEnabled = currentDevice.receiptMaskingEnabled
                importedSnapshot = snap
            } else {
                guard magic == Data("KMATCHB1".utf8) else { throw KMPortableBackup.invalid() }
                let backup = try KMPortableBackup.read(url: url)
                let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: tempDir) }
                let working = try KMActualImport.project(backup: backup, staging: tempDir)
                working.settingsValue.theme = currentDevice.theme
                working.settingsValue.receiptMaskingEnabled = currentDevice.receiptMaskingEnabled
                let provenance: [KMLegacyProvenanceEntry] = [
                    KMLegacyProvenanceEntry(id: "actual-budget.zip", payload: backup.actualZIP),
                    KMLegacyProvenanceEntry(id: "local-data.json", payload: backup.localJSON),
                    KMLegacyProvenanceEntry(id: "manifest.json", payload: backup.manifestJSON),
                ]
                importedSnapshot = KMLegacySnapshot(
                    from: working,
                    artifacts: backup.artifacts,
                    provenance: provenance,
                    revision: 1,
                    sourceUserVersion: 4
                )
            }

            let currentState = (try KMStorageState.load(from: baseDirectory)) ?? storageState
            let newStoreId = UUID()
            let targetDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: newStoreId)
            var pointerCommitted = false
            do {
                try Self.writeStagingSnapshot(importedSnapshot, legacyProfileId: currentState.legacyProfileId, to: targetDir)
                let readback = try Self.readStagingSnapshot(from: targetDir)
                let report = try KMMigrationVerifier.verify(source: importedSnapshot, target: readback)
                guard report.passed else {
                    throw KMDataError.invalidData("復元した記録の読み戻し照合に失敗しました。")
                }
                let nextState = currentState.switchingSwiftDataStore(to: newStoreId)
                try commitStateAndSwitchContainer(to: newStoreId, state: nextState)
                pointerCommitted = true
            } catch {
                if !pointerCommitted {
                    try? FileManager.default.removeItem(at: targetDir)
                }
                throw error
            }
        }
    }

    func returnToPreviousProfile() async throws {
        try await serialized {
            defer { discardCache() }
            let currentState = (try KMStorageState.load(from: baseDirectory)) ?? storageState
            let currentDevice = try Self.readSnapshot(in: Self.makeReadContext(in: try containerForDiskRead())).settings

            if let previousId = currentState.previousSwiftDataStoreId,
               KMSwiftDataMigrator.hasCompleteSwiftDataStore(baseDirectory: baseDirectory, storeId: previousId) {
                let prevDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: previousId)
                try Self.syncDeviceSettings(
                    theme: currentDevice.theme,
                    receiptMaskingEnabled: currentDevice.receiptMaskingEnabled,
                    in: prevDir
                )
                let nextState = currentState.switchingSwiftDataStore(to: previousId, swapLegacyProfileIds: true)
                try commitStateAndSwitchContainer(to: previousId, state: nextState)
                return
            }

            // Lazy fallback for stores migrated before `previous` profile migration was added.
            guard let legacyPrevious = legacyPreviousSQLiteURL(for: currentState) else {
                throw KMDataError.notFound("変更前の家計簿がありません。")
            }
            let tempStagingDir = baseDirectory
                .appendingPathComponent(KMSwiftDataMigrator.stagingRootName, isDirectory: true)
                .appendingPathComponent("previous-fallback-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempStagingDir) }
            let snapshotSQLiteURL = try KMLegacySQLiteReader.extractSnapshotDatabase(
                from: legacyPrevious.sqliteURL,
                stagingDirectory: tempStagingDir
            )
            var prevSnapshot = try KMLegacySQLiteReader.read(snapshotSQLiteURL: snapshotSQLiteURL)
            prevSnapshot.settings.theme = currentDevice.theme
            prevSnapshot.settings.receiptMaskingEnabled = currentDevice.receiptMaskingEnabled

            let migratedPrevId = UUID()
            let targetDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: migratedPrevId)
            var pointerCommitted = false
            do {
                try Self.writeStagingSnapshot(prevSnapshot, legacyProfileId: legacyPrevious.id, to: targetDir)
                let readback = try Self.readStagingSnapshot(from: targetDir)
                let report = try KMMigrationVerifier.verify(source: prevSnapshot, target: readback)
                guard report.passed else {
                    throw KMDataError.invalidData("変更前の家計簿の読み戻し照合に失敗しました。")
                }
                var nextState = currentState.switchingSwiftDataStore(to: migratedPrevId)
                nextState.legacyPreviousProfileId = currentState.legacyProfileId
                nextState.legacyProfileId = legacyPrevious.id
                try commitStateAndSwitchContainer(to: migratedPrevId, state: nextState)
                pointerCommitted = true
            } catch {
                if !pointerCommitted {
                    try? FileManager.default.removeItem(at: targetDir)
                }
                throw error
            }
        }
    }

    func originalArtifact(id: String) throws -> Data? {
        let context = Self.makeReadContext(in: try containerForDiskRead())
        let descriptor = FetchDescriptor<SDArtifact>(predicate: #Predicate { $0.recordId == id })
        let rows = try context.fetch(descriptor)
        return rows.sorted(by: Self.isPreferredArtifact).first?.payload
    }

    func detectReconciledImportImpact() async -> KMReconciledImportImpact? {
        do {
            return try await serialized {
                let (store, observed) = try ensureLoaded()
                let revision = observed.winnerRevision
                if let cached = cachedReconciledImpact, cached.storeId == activeStoreId, cached.revision == revision {
                    return cached.impact
                }
                guard KMReconciledImportDetector.needsProvenanceInspection(transactions: store.transactionValues) else {
                    cachedReconciledImpact = (activeStoreId, revision, nil)
                    return nil
                }
                let sourceIds: KMReconciledSourceIds?
                if let cached = cachedReconciledSourceIds, cached.storeId == activeStoreId {
                    sourceIds = cached.sourceIds
                } else {
                    let context = Self.makeReadContext(in: try containerForDiskRead())
                    let descriptor = FetchDescriptor<SDProvenance>(predicate: #Predicate { $0.recordId == "actual-budget.zip" })
                    if let actualZIP = try context.fetch(descriptor).first?.payload {
                        let parsed = try KMActualImport.reconciledSourceIds(actualZIP: actualZIP)
                        cachedReconciledSourceIds = (activeStoreId, parsed)
                        sourceIds = parsed
                    } else {
                        cachedReconciledSourceIds = (activeStoreId, nil)
                        sourceIds = nil
                    }
                }
                guard let sourceIds else {
                    cachedReconciledImpact = (activeStoreId, revision, nil)
                    return nil
                }
                let impact = KMReconciledImportDetector.detectImpact(
                    profileId: activeStoreId,
                    transactions: store.transactionValues,
                    reconciledRootIds: sourceIds.rootIds,
                    reconciledSplitIds: sourceIds.splitIds
                )
                cachedReconciledImpact = (activeStoreId, revision, impact)
                return impact
            }
        } catch {
            return nil
        }
    }

    // MARK: - Repository Conformances

    func transactions(matching query: KMTransactionQuery) async throws -> [KMTransaction] { try await access { try await $0.transactions(matching: query) } }
    func transaction(id: String) async throws -> KMTransaction? { try await access { try await $0.transaction(id: id) } }
    func transactions(ids: Set<String>) async throws -> [String: KMTransaction] { try await access { try await $0.transactions(ids: ids) } }
    func recordDays(matching query: KMTransactionQuery) async throws -> [KMRecordDay] { try await access { try await $0.recordDays(matching: query) } }
    func home(month: KMYearMonth) async throws -> KMHomeSnapshot { try await access { try await $0.home(month: month) } }
    func homeDashboard(month: KMYearMonth, today: KMDate) async throws -> KMHomeDashboard {
        try await access { try await $0.homeDashboard(month: month, today: today) }
    }
    func saveManual(_ input: KMManualTransactionInput, id: String? = nil) async throws -> KMTransaction {
        try await access(true, verifyTransactionId: id) { try await $0.saveManual(input, id: id) }
    }
    func saveTransfer(_ input: KMTransferInput, id: String? = nil) async throws -> KMTransaction {
        try await access(true, verifyTransactionId: id) { try await $0.saveTransfer(input, id: id) }
    }
    func setSpendingExclusion(id: String, excluded: Bool) async throws {
        try await access(true, verifyTransactionId: id) { try await $0.setSpendingExclusion(id: id, excluded: excluded) }
    }
    func deleteTransaction(id: String) async throws { try await access(true) { try await $0.deleteTransaction(id: id) } }
    func deleteTransaction(id: String, expected: [KMTransaction]?, at timestamp: Date) async throws -> KMTransactionDeletion {
        try await access(true) { try await $0.deleteTransaction(id: id, expected: expected, at: timestamp) }
    }
    func transactionDeletions() async throws -> [KMTransactionDeletion] { try await access { try await $0.transactionDeletions() } }
    func undoTransactionDeletion(id: String, at timestamp: Date) async throws {
        try await access(true) { try await $0.undoTransactionDeletion(id: id, at: timestamp) }
    }
    func registerReceipt(id: String, at timestamp: Date) async throws -> KMReceipt {
        try await access(true) { try await $0.registerReceipt(id: id, at: timestamp) }
    }
    func editReceipt(id: String, value: KMConfirmedReceipt, expectedUpdatedAt: Date, at timestamp: Date) async throws -> KMReceipt {
        try await access(true) { try await $0.editReceipt(id: id, value: value, expectedUpdatedAt: expectedUpdatedAt, at: timestamp) }
    }
    func importExternalTransaction(_ input: KMExternalTransactionInput) async throws -> KMExternalTransactionResult {
        try await access(true) { try await $0.importExternalTransaction(input) }
    }
    func accounts(asOf date: KMDate, includeClosed: Bool = true) async throws -> [KMAccount] {
        try await access { try await $0.accounts(asOf: date, includeClosed: includeClosed) }
    }
    func createAccount(_ account: KMAccount, startingBalanceYen: Int = 0, startingDate: KMDate) async throws {
        try await access(true) { try await $0.createAccount(account, startingBalanceYen: startingBalanceYen, startingDate: startingDate) }
    }
    func accounts(includeClosed: Bool = true) async throws -> [KMAccount] { try await access { try await $0.accounts(includeClosed: includeClosed) } }
    func saveAccount(_ account: KMAccount) async throws { try await access(true) { try await $0.saveAccount(account) } }
    func deleteAccount(id: String) async throws { try await access(true) { try await $0.deleteAccount(id: id) } }
    func categories(includeHidden: Bool = true) async throws -> [KMCategory] { try await access { try await $0.categories(includeHidden: includeHidden) } }
    func categoryGroups() async throws -> [KMCategoryGroup] { try await access { try await $0.categoryGroups() } }
    func saveCategory(_ category: KMCategory) async throws { try await access(true) { try await $0.saveCategory(category) } }
    func deleteCategory(id: String) async throws { try await access(true) { try await $0.deleteCategory(id: id) } }
    func saveCategoryGroup(_ group: KMCategoryGroup) async throws { try await access(true) { try await $0.saveCategoryGroup(group) } }
    func deleteCategoryGroup(id: String) async throws { try await access(true) { try await $0.deleteCategoryGroup(id: id) } }
    func reorderCategoryGroups(ids: [String]) async throws { try await access(true) { try await $0.reorderCategoryGroups(ids: ids) } }
    func reorderCategories(groupId: String, ids: [String]) async throws { try await access(true) { try await $0.reorderCategories(groupId: groupId, ids: ids) } }
    func payees() async throws -> [KMPayee] { try await access { try await $0.payees() } }
    func receipts() async throws -> [KMReceipt] { try await access { try await $0.receipts() } }
    func receipt(id: String) async throws -> KMReceipt? { try await access { try await $0.receipt(id: id) } }
    func saveReceipt(_ receipt: KMReceipt) async throws { try await access(true) { try await $0.saveReceipt(receipt) } }
    func receiptImage(blobId: String) async throws -> Data? {
        try await serialized { try originalArtifact(id: blobId) }
    }
    func saveReceiptImage(data: Data, contentType: String, replacingReceiptId: String?, at timestamp: Date) async throws -> KMReceipt {
        try await access(true) { try await $0.saveReceiptImage(data: data, contentType: contentType, replacingReceiptId: replacingReceiptId, at: timestamp) }
    }
    func receiptDraft(receiptId: String) async throws -> KMReceiptDraft? { try await access { try await $0.receiptDraft(receiptId: receiptId) } }
    func saveReceiptDraft(_ draft: KMReceiptDraft, receiptId: String, at timestamp: Date) async throws {
        try await access(true) { try await $0.saveReceiptDraft(draft, receiptId: receiptId, at: timestamp) }
    }
    func deleteReceiptDraft(receiptId: String) async throws { try await access(true) { try await $0.deleteReceiptDraft(receiptId: receiptId) } }
    func deleteReceipt(id: String) async throws { try await access(true) { try await $0.deleteReceipt(id: id) } }
    func statementImports() async throws -> [KMLocalRecord<KMStatementImport>] { try await access { try await $0.statementImports() } }
    func statementTransactions() async throws -> [KMStatementTransaction] { try await access { try await $0.statementTransactions() } }
    func importStatement(data: Data, provider: KMStatementProvider, at timestamp: Date) async throws -> KMStatementImportResult {
        try await access(true) { try await $0.importStatement(data: data, provider: provider, at: timestamp) }
    }
    func previewMoneyForward(rows: [KMMoneyForwardRow], mappings: KMMoneyForwardMappings, choices: [String: KMMoneyForwardRecordChoice] = [:], at timestamp: Date) async throws -> [KMMoneyForwardPreview] {
        try await access { try await $0.previewMoneyForward(rows: rows, mappings: mappings, choices: choices, at: timestamp) }
    }
    func importMoneyForward(id: String, rows: [KMMoneyForwardRow], mappings: KMMoneyForwardMappings, choices: [String: KMMoneyForwardRecordChoice] = [:], rememberMappings: Bool = true, at timestamp: Date) async throws -> KMMoneyForwardBatch {
        try await access(true) { try await $0.importMoneyForward(id: id, rows: rows, mappings: mappings, choices: choices, rememberMappings: rememberMappings, at: timestamp) }
    }
    func moneyForwardHistory() async throws -> [KMMoneyForwardBatch] { try await access { try await $0.moneyForwardHistory() } }
    func moneyForwardRules() async throws -> KMMoneyForwardMappings { try await access { try await $0.moneyForwardRules() } }
    func undoMoneyForward(id: String, at timestamp: Date) async throws { try await access(true) { try await $0.undoMoneyForward(id: id, at: timestamp) } }
#if KM_PERSONAL
    func runTestReconciliation(id: String, at timestamp: Date) async throws -> KMReconciliationRun { try await access(true) { try await $0.runTestReconciliation(id: id, at: timestamp) } }
#endif
    func analysisRuns() async throws -> [KMReconciliationRun] { try await access { try await $0.analysisRuns() } }
    func latestRun() async throws -> KMReconciliationRun? { try await access { try await $0.latestRun() } }
    func runReconciliation(id: String, at timestamp: Date) async throws -> KMReconciliationRun { try await access(true) { try await $0.runReconciliation(id: id, at: timestamp) } }
    func confirmSameExpense(runId: String, statementId: String, receiptId: String, at timestamp: Date) async throws -> KMReconciliationResolution { try await access(true) { try await $0.confirmSameExpense(runId: runId, statementId: statementId, receiptId: receiptId, at: timestamp) } }
    func rejectCandidate(runId: String, statementId: String, receiptId: String) async throws { try await access(true) { try await $0.rejectCandidate(runId: runId, statementId: statementId, receiptId: receiptId) } }
    func ignoreStatement(runId: String, statementId: String, at timestamp: Date) async throws -> KMReconciliationResolution { try await access(true) { try await $0.ignoreStatement(runId: runId, statementId: statementId, at: timestamp) } }
    func registerStatement(runId: String, statementId: String, categoryId: String?, destinationAccountId: String?, excludedFromSpending: Bool?, sourceAccountId: String?, newAccountId: String, at timestamp: Date) async throws -> KMReconciliationResolution { try await access(true) { try await $0.registerStatement(runId: runId, statementId: statementId, categoryId: categoryId, destinationAccountId: destinationAccountId, excludedFromSpending: excludedFromSpending, sourceAccountId: sourceAccountId, newAccountId: newAccountId, at: timestamp) } }
    func retryResolution(id: String, at timestamp: Date) async throws { try await access(true) { try await $0.retryResolution(id: id, at: timestamp) } }
    func undoSameExpense(id: String, at timestamp: Date) async throws { try await access(true) { try await $0.undoSameExpense(id: id, at: timestamp) } }
    func resolutions() async throws -> [KMReconciliationResolution] { try await access { try await $0.resolutions() } }
    func saveResolution(_ resolution: KMReconciliationResolution) async throws { try await access(true) { try await $0.saveResolution(resolution) } }
    func suspectedStatements() async throws -> [KMSuspectedStatement] { try await access { try await $0.suspectedStatements() } }
    func setSuspected(statementId: String, markedAt: Date?) async throws { try await access(true) { try await $0.setSuspected(statementId: statementId, markedAt: markedAt) } }
    func budgetSummary(month: KMYearMonth) async throws -> KMMonthlyBudgetSummary { try await access { try await $0.budgetSummary(month: month) } }
    func budgetSettings() async throws -> KMMonthlyBudgetSettings { try await access { try await $0.budgetSettings() } }
    func saveBudgetSettings(_ settings: KMMonthlyBudgetSettings) async throws { try await access(true) { try await $0.saveBudgetSettings(settings) } }
    func recurringTransactions() async throws -> [KMRecurringTransaction] { try await access { try await $0.recurringTransactions() } }
    func previewRecurringCatchUp(_ value: KMRecurringTransaction, through: KMDate) async throws -> KMRecurringCatchUpPlan { try await access { try await $0.previewRecurringCatchUp(value, through: through) } }
    func saveRecurring(_ value: KMRecurringTransaction) async throws { try await access(true) { try await $0.saveRecurring(value) } }
    func saveRecurring(_ value: KMRecurringTransaction, at timestamp: Date) async throws { try await access(true) { try await $0.saveRecurring(value, at: timestamp) } }
    func saveRecurringForCatchUp(_ value: KMRecurringTransaction, at timestamp: Date) async throws { try await access(true) { try await $0.saveRecurringForCatchUp(value, at: timestamp) } }
    func recurringGenerations(scheduleId: String) async throws -> [KMRecurringGeneration] { try await access { try await $0.recurringGenerations(scheduleId: scheduleId) } }
    func undoRecurringGeneration(id: String, dates: [KMDate]? = nil, at timestamp: Date) async throws { try await access(true) { try await $0.undoRecurringGeneration(id: id, dates: dates, at: timestamp) } }
    @discardableResult
    func runRecurring(through: KMDate, at timestamp: Date) async throws -> KMRecurringRunResult {
        try await serialized {
            let (base, observed) = try ensureLoaded()
            let working = base.operationCopy()
            let result = try await working.runRecurringCollectingFailures(through: through, at: timestamp)
            guard result.changed else { return result }
            _ = try commitWorkingCopy(working, base: base, observed: observed)
            return result
        }
    }
    func deleteRecurring(id: String) async throws { try await access(true) { try await $0.deleteRecurring(id: id) } }
    func payrollRecords() async throws -> [KMPayrollRecord] { try await access { try await $0.payrollRecords() } }
    func savePayrollRecord(_ record: KMPayrollRecord) async throws { try await access(true) { try await $0.savePayrollRecord(record) } }
    func registerPayrollRecord(_ record: KMPayrollRecord, income: KMManualTransactionInput) async throws -> KMPayrollRecord {
        try await access(true) { try await $0.registerPayrollRecord(record, income: income) }
    }
    func categoryObservations() async throws -> [KMCategoryLearningObservation] { try await access { try await $0.categoryObservations() } }
    func saveCategoryObservation(_ value: KMCategoryLearningObservation) async throws { try await access(true) { try await $0.saveCategoryObservation(value) } }
    func recurringOccurrences(scheduleId: String) async throws -> [KMRecurringProcessedOccurrence] { try await access { try await $0.recurringOccurrences(scheduleId: scheduleId) } }
    func catchUpRecurring(id: String, dates: [KMDate], through: KMDate, at timestamp: Date) async throws { try await access(true) { try await $0.catchUpRecurring(id: id, dates: dates, through: through, at: timestamp) } }
    func categoryRules() async throws -> [KMCategoryLearningRule] { try await access { try await $0.categoryRules() } }
    func setCategoryRuleOverride(_ value: KMCategoryRuleOverride) async throws { try await access(true) { try await $0.setCategoryRuleOverride(value) } }
    func resetCategoryRuleOverride(targetType: KMCategoryRuleStats.TargetType, normalizedName: String) async throws { try await access(true) { try await $0.resetCategoryRuleOverride(targetType: targetType, normalizedName: normalizedName) } }
    func resetCategoryRuleOverrides() async throws { try await access(true) { try await $0.resetCategoryRuleOverrides() } }
    func settings() async throws -> KMAppSettings { try await access { try await $0.settings() } }
    func saveSettings(_ settings: KMAppSettings) async throws { try await access(true) { try await $0.saveSettings(settings) } }
}


// MARK: - Delta Sync & Lossless Duplicate Merge Helpers

private extension KMSwiftDataStore {
    struct ReceiptDraftEntry: Equatable {
        let key: String
        let value: KMLocalRecord<KMReceiptDraft>
    }

    struct CollectionDelta<Element> {
        struct Item {
            let key: String
            let ordinal: Int
            let value: Element
            let isNew: Bool
        }

        var upserts: [Item] = []
        var deletions: Set<String> = []

        var isEmpty: Bool { upserts.isEmpty && deletions.isEmpty }
    }

    struct KMStoreDelta {
        var accounts = CollectionDelta<KMAccount>()
        var groups = CollectionDelta<KMCategoryGroup>()
        var categories = CollectionDelta<KMCategory>()
        var payees = CollectionDelta<KMPayee>()
        var transactions = CollectionDelta<KMTransaction>()
        var receipts = CollectionDelta<KMReceipt>()
        var receiptDrafts = CollectionDelta<KMLocalRecord<KMReceiptDraft>>()
        var imports = CollectionDelta<KMLocalRecord<KMStatementImport>>()
        var statements = CollectionDelta<KMStatementTransaction>()
        var runs = CollectionDelta<KMReconciliationRun>()
        var resolutions = CollectionDelta<KMReconciliationResolution>()
        var suspected = CollectionDelta<KMSuspectedStatement>()
        var recurring = CollectionDelta<KMRecurringTransaction>()
        var payroll = CollectionDelta<KMPayrollRecord>()
        var rules = CollectionDelta<KMCategoryLearningRule>()
        var ruleOverrides = CollectionDelta<KMCategoryRuleOverride>()

        var serviceState: KMServiceState?
        var ledgerWriteState: KMLedgerWriteState?
        var masterWriteState: KMMasterWriteState?
        var settings: KMAppSettings?
        var monthlySettings: KMMonthlyBudgetSettings?
        var nativeBudgets: [String: [String: Int]]?
        var deviceSettings: KMAppSettings?

        var hasSyncChanges: Bool {
            !accounts.isEmpty
                || !groups.isEmpty
                || !categories.isEmpty
                || !payees.isEmpty
                || !transactions.isEmpty
                || !receipts.isEmpty
                || !receiptDrafts.isEmpty
                || !imports.isEmpty
                || !statements.isEmpty
                || !runs.isEmpty
                || !resolutions.isEmpty
                || !suspected.isEmpty
                || !recurring.isEmpty
                || !payroll.isEmpty
                || !rules.isEmpty
                || !ruleOverrides.isEmpty
                || serviceState != nil
                || ledgerWriteState != nil
                || masterWriteState != nil
                || settings != nil
                || monthlySettings != nil
                || nativeBudgets != nil
        }

        var hasAnyChanges: Bool {
            hasSyncChanges || deviceSettings != nil
        }
    }

    static func computeCollectionDelta<Element: Equatable>(
        from base: [Element],
        to next: [Element],
        key: (Element) -> String,
        trackOrdinal: Bool
    ) -> CollectionDelta<Element> {
        var baseByKey: [String: (ordinal: Int, value: Element)] = [:]
        baseByKey.reserveCapacity(base.count)
        for (index, item) in base.enumerated() {
            let k = key(item)
            if baseByKey[k] == nil {
                baseByKey[k] = (index, item)
            }
        }

        var delta = CollectionDelta<Element>()
        var seenNextKeys = Set<String>()
        seenNextKeys.reserveCapacity(next.count)

        for (index, item) in next.enumerated() {
            let k = key(item)
            guard seenNextKeys.insert(k).inserted else { continue }
            if let prev = baseByKey.removeValue(forKey: k) {
                let ordinalChanged = trackOrdinal && prev.ordinal != index
                if prev.value != item || ordinalChanged {
                    delta.upserts.append(.init(key: k, ordinal: index, value: item, isNew: false))
                }
            } else {
                delta.upserts.append(.init(key: k, ordinal: index, value: item, isNew: true))
            }
        }

        if !baseByKey.isEmpty {
            delta.deletions = Set(baseByKey.keys)
        }
        return delta
    }

    static func computeDelta(from base: KMLegacySnapshot, to next: KMLegacySnapshot) -> KMStoreDelta {
        var delta = KMStoreDelta()
        delta.accounts = computeCollectionDelta(from: base.accounts, to: next.accounts, key: \.id, trackOrdinal: false)
        // Category groups and categories have explicit user-controlled ordering.
        delta.groups = computeCollectionDelta(from: base.groups, to: next.groups, key: \.id, trackOrdinal: true)
        delta.categories = computeCollectionDelta(from: base.categories, to: next.categories, key: \.id, trackOrdinal: true)
        delta.payees = computeCollectionDelta(from: base.payees, to: next.payees, key: \.id, trackOrdinal: false)
        delta.transactions = computeCollectionDelta(from: base.transactions, to: next.transactions, key: \.id, trackOrdinal: false)
        delta.receipts = computeCollectionDelta(from: base.receipts, to: next.receipts, key: \.id, trackOrdinal: false)

        let baseDrafts = base.receiptDrafts.sorted { $0.key < $1.key }.map { ReceiptDraftEntry(key: $0.key, value: $0.value) }
        let nextDrafts = next.receiptDrafts.sorted { $0.key < $1.key }.map { ReceiptDraftEntry(key: $0.key, value: $0.value) }
        let draftPairDelta = computeCollectionDelta(from: baseDrafts, to: nextDrafts, key: \.key, trackOrdinal: false)
        delta.receiptDrafts = CollectionDelta(
            upserts: draftPairDelta.upserts.map { .init(key: $0.key, ordinal: $0.ordinal, value: $0.value.value, isNew: $0.isNew) },
            deletions: draftPairDelta.deletions
        )

        delta.imports = computeCollectionDelta(from: base.imports, to: next.imports, key: \.id, trackOrdinal: false)
        delta.statements = computeCollectionDelta(from: base.statements, to: next.statements, key: \.id, trackOrdinal: false)
        delta.runs = computeCollectionDelta(from: base.runs, to: next.runs, key: \.runId, trackOrdinal: false)
        delta.resolutions = computeCollectionDelta(from: base.resolutions, to: next.resolutions, key: \.id, trackOrdinal: false)
        delta.suspected = computeCollectionDelta(from: base.suspected, to: next.suspected, key: \.statementId, trackOrdinal: false)
        delta.recurring = computeCollectionDelta(from: base.recurring, to: next.recurring, key: \.id, trackOrdinal: false)
        delta.payroll = computeCollectionDelta(from: base.payroll, to: next.payroll, key: \.id, trackOrdinal: false)
        delta.rules = computeCollectionDelta(from: base.rules, to: next.rules, key: \.id, trackOrdinal: false)
        delta.ruleOverrides = computeCollectionDelta(
            from: base.ruleOverrides,
            to: next.ruleOverrides,
            key: { "\($0.targetType.rawValue):\($0.normalizedName)" },
            trackOrdinal: false
        )

        if base.serviceState != next.serviceState {
            delta.serviceState = next.serviceState
        }
        if base.ledgerWriteState != next.ledgerWriteState {
            delta.ledgerWriteState = next.ledgerWriteState
        }
        if base.masterWriteState != next.masterWriteState {
            delta.masterWriteState = next.masterWriteState
        }
        if base.settings.hasSyncedHouseholdChanges(comparedTo: next.settings) {
            delta.settings = next.settings.syncedHouseholdSettings
        }
        if base.monthlySettings != next.monthlySettings {
            delta.monthlySettings = next.monthlySettings
        }
        if base.nativeBudgets != next.nativeBudgets {
            delta.nativeBudgets = next.nativeBudgets
        }
        if base.settings.hasDeviceLocalChanges(comparedTo: next.settings) {
            delta.deviceSettings = next.settings
        }
        return delta
    }

    struct DeltaApplyOutcome {
        var detectedUnrelatedDrift: Bool = false
        var touchedCollections: Set<ObservedCollectionKind> = []
        var expectedDigestsByCollection: [ObservedCollectionKind: [String: Data?]] = [:]
    }

    @discardableResult
    static func applyDelta(
        _ delta: KMStoreDelta,
        artifactUpserts: [KMBackupArtifact],
        artifactDeletions: Set<String>,
        observed: ObservedStoreSnapshot,
        in context: ModelContext,
        now: Date
    ) throws -> DeltaApplyOutcome {
        let encoder = KMJSON.encoder()
        let decoder = KMJSON.decoder()
        var outcome = DeltaApplyOutcome()

        // 1. SDAccount
        if !delta.accounts.isEmpty {
            outcome.touchedCollections.insert(.accounts)
            if try syncDeltaCollection(
                in: context,
                delta: delta.accounts,
                expectedRowsByKey: observed.collections[.accounts]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(account:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.accounts, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeAccountDomain(try Self.decodeAccount(winner), try Self.decodeAccount(loser))
                    Self.applyAccountDomain(merged, to: winner, now: now)
                },
                makeModel: { item in
                    let account = item.value
                    return SDAccount(
                        recordId: account.id,
                        ordinal: item.ordinal,
                        name: account.name,
                        closed: account.closed,
                        accountTypeRaw: account.accountType.rawValue,
                        balanceYen: account.balanceYen,
                        statementProviderRaw: account.statementProvider?.rawValue,
                        offbudget: account.offbudget,
                        domainUpdatedAt: account.updatedAt,
                        updatedAt: now
                    )
                },
                updateIfChanged: { row, item in
                    Self.applyAccountDomain(item.value, to: row, now: now)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 2. SDCategoryGroup
        if !delta.groups.isEmpty {
            outcome.touchedCollections.insert(.groups)
            if try syncDeltaCollection(
                in: context,
                delta: delta.groups,
                expectedRowsByKey: observed.collections[.groups]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(categoryGroup:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.groups, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeCategoryGroupDomain(
                        try Self.decodeCategoryGroup(winner, decoder: decoder),
                        try Self.decodeCategoryGroup(loser, decoder: decoder)
                    )
                    try Self.applyCategoryGroupDomain(merged, ordinal: nil, to: winner, encoder: encoder, now: now)
                },
                makeModel: { item in
                    let group = item.value
                    return SDCategoryGroup(
                        recordId: group.id,
                        ordinal: item.ordinal,
                        name: group.name,
                        isIncome: group.isIncome,
                        hidden: group.hidden,
                        categoryIdsJSON: try encoder.encode(group.categoryIds),
                        updatedAt: now
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyCategoryGroupDomain(item.value, ordinal: item.ordinal, to: row, encoder: encoder, now: now)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 3. SDCategory
        if !delta.categories.isEmpty {
            outcome.touchedCollections.insert(.categories)
            if try syncDeltaCollection(
                in: context,
                delta: delta.categories,
                expectedRowsByKey: observed.collections[.categories]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(category:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.categories, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeCategoryDomain(try Self.decodeCategory(winner), try Self.decodeCategory(loser))
                    Self.applyCategoryDomain(merged, ordinal: nil, to: winner, now: now)
                },
                makeModel: { item in
                    let category = item.value
                    return SDCategory(
                        recordId: category.id,
                        ordinal: item.ordinal,
                        name: category.name,
                        isIncome: category.isIncome,
                        hidden: category.hidden,
                        groupName: category.groupName,
                        groupId: category.groupId,
                        toneRaw: category.tone?.rawValue,
                        usageCount: category.usageCount,
                        domainUpdatedAt: category.updatedAt,
                        updatedAt: now
                    )
                },
                updateIfChanged: { row, item in
                    Self.applyCategoryDomain(item.value, ordinal: item.ordinal, to: row, now: now)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 4. SDPayee
        if !delta.payees.isEmpty {
            outcome.touchedCollections.insert(.payees)
            if try syncDeltaCollection(
                in: context,
                delta: delta.payees,
                expectedRowsByKey: observed.collections[.payees]?.rowsByKey,
                modelKey: { (row: SDPayee) in row.recordId },
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(payee:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.payees, default: [:]][key] = digest },
                mergeDuplicate: { (winner: SDPayee, loser: SDPayee) in
                    var changed = false
                    if winner.name.isEmpty && !loser.name.isEmpty {
                        winner.name = loser.name
                        changed = true
                    }
                    if winner.transferAccountId == nil, let tid = loser.transferAccountId {
                        winner.transferAccountId = tid
                        changed = true
                    }
                    if changed { winner.updatedAt = now }
                },
                makeModel: { item -> SDPayee in
                    let payee = item.value
                    return SDPayee(
                        recordId: payee.id,
                        ordinal: item.ordinal,
                        name: payee.name,
                        transferAccountId: payee.transferAccountId,
                        updatedAt: now
                    )
                },
                updateIfChanged: { (row: SDPayee, item) in
                    let payee = item.value
                    var changed = false
                    changed = assignIfChanged(&row.name, to: payee.name) || changed
                    changed = assignIfChanged(&row.transferAccountId, to: payee.transferAccountId) || changed
                    if changed { row.updatedAt = now }
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 5. SDTransaction
        if !delta.transactions.isEmpty {
            outcome.touchedCollections.insert(.transactions)
            if try syncDeltaCollection(
                in: context,
                delta: delta.transactions,
                expectedRowsByKey: observed.collections[.transactions]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(transaction:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.transactions, default: [:]][key] = digest },
                mergeGroup: { (winner: SDTransaction, losers: [SDTransaction]) in
                    try Self.mergeTransactionGroup(
                        winner: winner,
                        losers: losers,
                        decoder: decoder,
                        encoder: encoder,
                        now: now
                    )
                },
                softDelete: { (row: SDTransaction) in
                    let tombstoneAt = max(now, row.updatedAt, row.deletedAt ?? .distantPast)
                    row.deletedAt = tombstoneAt
                    row.updatedAt = tombstoneAt
                },
                makeModel: { item in
                    let tx = item.value
                    let splitsJSON = try tx.splits.map { try encoder.encode($0) }
                    return SDTransaction(
                        recordId: tx.id,
                        ordinal: item.ordinal,
                        date: tx.date.rawValue,
                        amountYen: tx.amountYen,
                        kindRaw: tx.kind.rawValue,
                        payeeName: tx.payeeName,
                        categoryName: tx.categoryName,
                        accountId: tx.accountId,
                        cleared: tx.cleared,
                        excludedFromSpending: tx.excludedFromSpending,
                        categoryId: tx.categoryId,
                        memo: tx.memo,
                        importedId: tx.importedId,
                        isSplit: tx.isSplit,
                        transferAccountId: tx.transferAccountId,
                        transferId: tx.transferId,
                        splitsJSON: splitsJSON,
                        reconciled: tx.reconciled,
                        payeeId: tx.payeeId,
                        domainUpdatedAt: tx.updatedAt,
                        updatedAt: now,
                        deletedAt: nil
                    )
                },
                updateIfChanged: { (row: SDTransaction, item: CollectionDelta<KMTransaction>.Item) in
                    if !item.isNew, row.deletedAt != nil {
                        throw KMDataError.staleRevision
                    }
                    let effectiveNow: Date
                    if let deletedAt = row.deletedAt {
                        let prevMax = max(row.updatedAt, deletedAt)
                        effectiveNow = now > prevMax ? now : prevMax.addingTimeInterval(0.001)
                    } else {
                        effectiveNow = now
                    }
                    try Self.applyTransactionDomain(item.value, to: row, encoder: encoder, now: effectiveNow)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 6. SDReceipt
        if !delta.receipts.isEmpty {
            outcome.touchedCollections.insert(.receipts)
            if try syncDeltaCollection(
                in: context,
                delta: delta.receipts,
                expectedRowsByKey: observed.collections[.receipts]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(receipt:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.receipts, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    var merged = Self.mergeReceiptDomain(
                        try decoder.decode(KMReceipt.self, from: winner.payloadJSON),
                        try decoder.decode(KMReceipt.self, from: loser.payloadJSON)
                    )
                    merged.updatedAt = max(merged.updatedAt, winner.updatedAt, loser.updatedAt)
                    try Self.applyReceiptDomain(merged, to: winner, encoder: encoder)
                },
                makeModel: { item in
                    let receipt = item.value
                    return SDReceipt(
                        recordId: receipt.id,
                        ordinal: item.ordinal,
                        createdAt: receipt.createdAt,
                        updatedAt: receipt.updatedAt,
                        registrationStatusRaw: receipt.registration.status.rawValue,
                        actualTransactionId: receipt.registration.actualTransactionId,
                        imageBlobId: receipt.image?.blobId,
                        payloadJSON: try encoder.encode(receipt)
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyReceiptDomain(item.value, to: row, encoder: encoder)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 7. SDReceiptDraft
        if !delta.receiptDrafts.isEmpty {
            outcome.touchedCollections.insert(.receiptDrafts)
            if try syncDeltaCollection(
                in: context,
                delta: delta.receiptDrafts,
                expectedRowsByKey: observed.collections[.receiptDrafts]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(receiptDraft:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.receiptDrafts, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeReceiptDraftDomain(
                        try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: winner.payloadJSON),
                        try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: loser.payloadJSON)
                    )
                    try Self.applyReceiptDraftDomain(merged, to: winner, encoder: encoder)
                },
                makeModel: { item in
                    let draft = item.value
                    return SDReceiptDraft(
                        recordId: item.key,
                        ordinal: item.ordinal,
                        kindRaw: draft.kind.rawValue,
                        updatedAt: draft.updatedAt,
                        payloadJSON: try encoder.encode(draft)
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyReceiptDraftDomain(item.value, to: row, encoder: encoder)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 8. SDStatementImport
        if !delta.imports.isEmpty {
            outcome.touchedCollections.insert(.imports)
            if try syncDeltaCollection(
                in: context,
                delta: delta.imports,
                expectedRowsByKey: observed.collections[.imports]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(statementImport:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.imports, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeStatementImportDomain(
                        try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: winner.payloadJSON),
                        try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: loser.payloadJSON)
                    )
                    try Self.applyStatementImportDomain(merged, to: winner, encoder: encoder)
                },
                makeModel: { item in
                    let rec = item.value
                    return SDStatementImport(
                        recordId: rec.id,
                        ordinal: item.ordinal,
                        kindRaw: rec.kind.rawValue,
                        providerRaw: rec.value.provider.rawValue,
                        updatedAt: rec.updatedAt,
                        payloadJSON: try encoder.encode(rec)
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyStatementImportDomain(item.value, to: row, encoder: encoder)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 9. SDStatementTransaction
        if !delta.statements.isEmpty {
            outcome.touchedCollections.insert(.statements)
            if try syncDeltaCollection(
                in: context,
                delta: delta.statements,
                expectedRowsByKey: observed.collections[.statements]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(statementTransaction:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.statements, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeStatementTransactionDomain(
                        try decoder.decode(KMStatementTransaction.self, from: winner.payloadJSON),
                        try decoder.decode(KMStatementTransaction.self, from: loser.payloadJSON)
                    )
                    try Self.applyStatementTransactionDomain(merged, to: winner, encoder: encoder, now: now)
                },
                makeModel: { item in
                    let stmt = item.value
                    return SDStatementTransaction(
                        recordId: stmt.id,
                        ordinal: item.ordinal,
                        importId: stmt.importId,
                        providerRaw: stmt.provider.rawValue,
                        usedDate: stmt.usedDate.rawValue,
                        amountYen: stmt.amountYen,
                        merchant: stmt.merchant,
                        payloadJSON: try encoder.encode(stmt),
                        updatedAt: now
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyStatementTransactionDomain(item.value, to: row, encoder: encoder, now: now)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 10. SDReconciliationRun
        if !delta.runs.isEmpty {
            outcome.touchedCollections.insert(.runs)
            if try syncDeltaCollection(
                in: context,
                delta: delta.runs,
                expectedRowsByKey: observed.collections[.runs]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.completedAt,
                modelFingerprint: Self.fingerprint(reconciliationRun:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.runs, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeReconciliationRunDomain(
                        try decoder.decode(KMReconciliationRun.self, from: winner.payloadJSON),
                        try decoder.decode(KMReconciliationRun.self, from: loser.payloadJSON)
                    )
                    try Self.applyReconciliationRunDomain(merged, to: winner, encoder: encoder)
                },
                makeModel: { item in
                    let run = item.value
                    return SDReconciliationRun(
                        recordId: run.runId,
                        ordinal: item.ordinal,
                        createdAt: run.createdAt,
                        completedAt: run.completedAt,
                        payloadJSON: try encoder.encode(run)
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyReconciliationRunDomain(item.value, to: row, encoder: encoder)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 11. SDReconciliationResolution
        if !delta.resolutions.isEmpty {
            outcome.touchedCollections.insert(.resolutions)
            if try syncDeltaCollection(
                in: context,
                delta: delta.resolutions,
                expectedRowsByKey: observed.collections[.resolutions]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(reconciliationResolution:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.resolutions, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeReconciliationResolutionDomain(
                        try decoder.decode(KMReconciliationResolution.self, from: winner.payloadJSON),
                        try decoder.decode(KMReconciliationResolution.self, from: loser.payloadJSON)
                    )
                    try Self.applyReconciliationResolutionDomain(merged, to: winner, encoder: encoder)
                },
                makeModel: { item in
                    let res = item.value
                    return SDReconciliationResolution(
                        recordId: res.id,
                        ordinal: item.ordinal,
                        runId: res.runId,
                        statementId: res.statementId,
                        statusRaw: res.status.rawValue,
                        createdAt: res.createdAt,
                        updatedAt: res.updatedAt,
                        payloadJSON: try encoder.encode(res)
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyReconciliationResolutionDomain(item.value, to: row, encoder: encoder)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 12. SDSuspectedStatement
        if !delta.suspected.isEmpty {
            outcome.touchedCollections.insert(.suspected)
            if try syncDeltaCollection(
                in: context,
                delta: delta.suspected,
                expectedRowsByKey: observed.collections[.suspected]?.rowsByKey,
                modelKey: { (row: SDSuspectedStatement) in row.statementId },
                modelUpdatedAt: \.markedAt,
                modelFingerprint: Self.fingerprint(suspected:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.suspected, default: [:]][key] = digest },
                mergeDuplicate: { (winner: SDSuspectedStatement, loser: SDSuspectedStatement) in
                    if loser.markedAt > winner.markedAt {
                        winner.markedAt = loser.markedAt
                    }
                },
                makeModel: { item -> SDSuspectedStatement in
                    let suspected = item.value
                    return SDSuspectedStatement(
                        recordId: suspected.statementId,
                        ordinal: item.ordinal,
                        statementId: suspected.statementId,
                        markedAt: suspected.markedAt
                    )
                },
                updateIfChanged: { (row: SDSuspectedStatement, item) in
                    let suspected = item.value
                    assignIfChanged(&row.statementId, to: suspected.statementId)
                    assignIfChanged(&row.markedAt, to: suspected.markedAt)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 13. SDRecurringTransaction
        if !delta.recurring.isEmpty {
            outcome.touchedCollections.insert(.recurring)
            if try syncDeltaCollection(
                in: context,
                delta: delta.recurring,
                expectedRowsByKey: observed.collections[.recurring]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(recurring:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.recurring, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeRecurringDomain(
                        try decoder.decode(KMRecurringTransaction.self, from: winner.payloadJSON),
                        try decoder.decode(KMRecurringTransaction.self, from: loser.payloadJSON)
                    )
                    try Self.applyRecurringDomain(merged, to: winner, encoder: encoder, now: now)
                },
                makeModel: { item in
                    let rec = item.value
                    return SDRecurringTransaction(
                        recordId: rec.id,
                        ordinal: item.ordinal,
                        name: rec.name,
                        kindRaw: rec.kind.rawValue,
                        amountYen: rec.amountYen,
                        categoryId: rec.categoryId,
                        accountId: rec.accountId,
                        payloadJSON: try encoder.encode(rec),
                        updatedAt: now
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyRecurringDomain(item.value, to: row, encoder: encoder, now: now)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 14. SDPayrollRecord
        if !delta.payroll.isEmpty {
            outcome.touchedCollections.insert(.payroll)
            if try syncDeltaCollection(
                in: context,
                delta: delta.payroll,
                expectedRowsByKey: observed.collections[.payroll]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(payroll:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.payroll, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    var merged = Self.mergePayrollDomain(
                        try decoder.decode(KMPayrollRecord.self, from: winner.payloadJSON),
                        try decoder.decode(KMPayrollRecord.self, from: loser.payloadJSON)
                    )
                    merged.updatedAt = max(merged.updatedAt, winner.updatedAt, loser.updatedAt)
                    try Self.applyPayrollDomain(merged, to: winner, encoder: encoder)
                },
                makeModel: { item in
                    let pay = item.value
                    return SDPayrollRecord(
                        recordId: pay.id,
                        ordinal: item.ordinal,
                        actualTransactionId: pay.actualTransactionId,
                        statusRaw: pay.status.rawValue,
                        createdAt: pay.createdAt,
                        updatedAt: pay.updatedAt,
                        payloadJSON: try encoder.encode(pay)
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyPayrollDomain(item.value, to: row, encoder: encoder)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 15. SDCategoryLearningRule
        if !delta.rules.isEmpty {
            outcome.touchedCollections.insert(.rules)
            if try syncDeltaCollection(
                in: context,
                delta: delta.rules,
                expectedRowsByKey: observed.collections[.rules]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(rule:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.rules, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeCategoryLearningRuleDomain(
                        try decoder.decode(KMCategoryLearningRule.self, from: winner.payloadJSON),
                        try decoder.decode(KMCategoryLearningRule.self, from: loser.payloadJSON)
                    )
                    try Self.applyCategoryLearningRuleDomain(merged, to: winner, encoder: encoder, now: now)
                },
                makeModel: { item in
                    let rule = item.value
                    return SDCategoryLearningRule(
                        recordId: rule.id,
                        ordinal: item.ordinal,
                        targetTypeRaw: rule.targetType.rawValue,
                        normalizedName: rule.normalizedName,
                        categoryId: rule.categoryId,
                        payloadJSON: try encoder.encode(rule),
                        updatedAt: now
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyCategoryLearningRuleDomain(item.value, to: row, encoder: encoder, now: now)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 16. SDCategoryRuleOverride
        if !delta.ruleOverrides.isEmpty {
            outcome.touchedCollections.insert(.ruleOverrides)
            if try syncDeltaCollection(
                in: context,
                delta: delta.ruleOverrides,
                expectedRowsByKey: observed.collections[.ruleOverrides]?.rowsByKey,
                modelKey: \.recordId,
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(ruleOverride:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.ruleOverrides, default: [:]][key] = digest },
                mergeDuplicate: { winner, loser in
                    let merged = Self.mergeCategoryRuleOverrideDomain(
                        try decoder.decode(KMCategoryRuleOverride.self, from: winner.payloadJSON),
                        try decoder.decode(KMCategoryRuleOverride.self, from: loser.payloadJSON)
                    )
                    try Self.applyCategoryRuleOverrideDomain(merged, to: winner, encoder: encoder, now: now)
                },
                makeModel: { item in
                    let override = item.value
                    return SDCategoryRuleOverride(
                        recordId: item.key,
                        ordinal: item.ordinal,
                        targetTypeRaw: override.targetType.rawValue,
                        normalizedName: override.normalizedName,
                        payloadJSON: try encoder.encode(override),
                        updatedAt: now
                    )
                },
                updateIfChanged: { row, item in
                    try Self.applyCategoryRuleOverrideDomain(item.value, to: row, encoder: encoder, now: now)
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 17. SDSingletonState (only keys that actually changed in this operation)
        var singletonUpdates: [(String, Data)] = []
        if let v = delta.serviceState { singletonUpdates.append(("service-state", try encoder.encode(v))) }
        if let v = delta.ledgerWriteState { singletonUpdates.append(("ledger-writes", try encoder.encode(v))) }
        if let v = delta.masterWriteState { singletonUpdates.append(("master-writes", try encoder.encode(v))) }
        if let v = delta.settings { singletonUpdates.append(("settings", try encoder.encode(v))) }
        if let v = delta.monthlySettings { singletonUpdates.append(("monthly-settings", try encoder.encode(v))) }
        if let v = delta.nativeBudgets { singletonUpdates.append(("native-budgets", try encoder.encode(v))) }
        if !singletonUpdates.isEmpty {
            outcome.touchedCollections.insert(.singletons)
            if try syncCollection(
                in: context,
                targets: singletonUpdates,
                deletionPolicy: .removeExplicit([]),
                expectedRowsByKey: observed.collections[.singletons]?.rowsByKey,
                modelKey: \.key,
                targetKey: { $0.0 },
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(singleton:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.singletons, default: [:]][key] = digest },
                isPreferred: Self.isPreferredSingleton,
                mergeDuplicate: { winner, loser in
                    try Self.mergeSingletonRow(winner: winner, loser: loser, decoder: decoder, encoder: encoder)
                },
                makeModel: { key, payload in
                    SDSingletonState(key: key, payloadJSON: payload, updatedAt: now)
                },
                updateIfChanged: { row, entry in
                    if assignIfChanged(&row.payloadJSON, to: entry.1) {
                        row.updatedAt = now
                    }
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 18. SDArtifact (incremental only)
        if !artifactUpserts.isEmpty || !artifactDeletions.isEmpty {
            outcome.touchedCollections.insert(.artifacts)
            if try syncCollection(
                in: context,
                targets: artifactUpserts,
                deletionPolicy: .removeExplicit(artifactDeletions),
                expectedRowsByKey: observed.collections[.artifacts]?.rowsByKey,
                modelKey: \.recordId,
                targetKey: \.metadata.id,
                modelUpdatedAt: \.createdAt,
                modelFingerprint: Self.fingerprint(artifact:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.artifacts, default: [:]][key] = digest },
                isPreferred: Self.isPreferredArtifact,
                mergeDuplicate: Self.mergeArtifactDuplicate,
                makeModel: { artifact in
                    SDArtifact(
                        recordId: artifact.metadata.id,
                        ownerKind: artifact.metadata.ownerKind,
                        ownerId: artifact.metadata.ownerId,
                        contentType: artifact.metadata.contentType,
                        createdAt: artifact.metadata.createdAt,
                        metadataJSON: try encoder.encode(artifact.metadata),
                        payload: artifact.data,
                        sha256: KMMigrationVerifier.sha256Hex(artifact.data)
                    )
                },
                updateIfChanged: { row, artifact in
                    let metadataJSON = try encoder.encode(artifact.metadata)
                    let digest = KMMigrationVerifier.sha256Hex(artifact.data)
                    assignIfChanged(&row.ownerKind, to: artifact.metadata.ownerKind)
                    assignIfChanged(&row.ownerId, to: artifact.metadata.ownerId)
                    assignIfChanged(&row.contentType, to: artifact.metadata.contentType)
                    assignIfChanged(&row.createdAt, to: artifact.metadata.createdAt)
                    assignIfChanged(&row.metadataJSON, to: metadataJSON)
                    if row.sha256 != digest {
                        row.payload = artifact.data
                        row.sha256 = digest
                    }
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        // 19. SDLocalDeviceSettings (only if theme or receiptMaskingEnabled changed)
        if let deviceSettings = delta.deviceSettings {
            outcome.touchedCollections.insert(.deviceSettings)
            if try syncCollection(
                in: context,
                targets: [deviceSettings],
                deletionPolicy: .removeUnlisted,
                expectedRowsByKey: observed.collections[.deviceSettings]?.rowsByKey,
                modelKey: { _ in "device" },
                targetKey: { _ in "device" },
                modelUpdatedAt: \.updatedAt,
                modelFingerprint: Self.fingerprint(deviceSettings:),
                onExpectedDigest: { key, digest in outcome.expectedDigestsByCollection[.deviceSettings, default: [:]][key] = digest },
                isPreferred: Self.isPreferredDeviceSettings,
                makeModel: { settings in
                    SDLocalDeviceSettings(
                        recordId: "device",
                        themeRaw: settings.theme.rawValue,
                        receiptMaskingEnabled: settings.receiptMaskingEnabled,
                        updatedAt: now
                    )
                },
                updateIfChanged: { row, settings in
                    var changed = false
                    changed = assignIfChanged(&row.themeRaw, to: settings.theme.rawValue) || changed
                    changed = assignIfChanged(&row.receiptMaskingEnabled, to: settings.receiptMaskingEnabled) || changed
                    if changed { row.updatedAt = now }
                }
            ) {
                outcome.detectedUnrelatedDrift = true
            }
        }

        return outcome
    }

    /// Merges and collapses any remaining duplicate rows across all collections (called when
    /// `readSnapshotState` observed CloudKit duplicates so untouched collections are also normalized).
    private static func consolidateCollection<Model: PersistentModel>(
        _ kind: ObservedCollectionKind,
        rows: [Model],
        in context: ModelContext,
        observed: ObservedStoreSnapshot?,
        excludingKeys: Set<String> = [],
        modelKey: (Model) -> String,
        modelUpdatedAt: (Model) -> Date,
        modelFingerprint: (Model) -> ObservedRowFingerprint,
        isPreferred: ((Model, Model) -> Bool)? = nil,
        mergeDuplicate: ((Model, Model) throws -> Void)? = nil,
        mergeGroup: ((Model, [Model]) throws -> Void)? = nil
    ) throws -> [String: Model] {
        let rowsToResolve: [Model]
        if let observed {
            let expectedByKey = observed.collections[kind]?.rowsByKey ?? [:]
            var observedDuplicateKeys = Set(expectedByKey.compactMap { $0.value.count > 1 ? $0.key : nil })
            observedDuplicateKeys.subtract(excludingKeys)
            guard !observedDuplicateKeys.isEmpty else {
                return [:]
            }
            _ = try verifyObservedRows(
                existingRows: rows,
                touchedKeys: observedDuplicateKeys,
                expectedByKey: expectedByKey,
                modelKey: modelKey,
                modelFingerprint: modelFingerprint
            )
            rowsToResolve = rows.filter { observedDuplicateKeys.contains(modelKey($0)) }
        } else {
            rowsToResolve = rows
        }
        return try resolveDuplicates(
            rowsToResolve,
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: modelKey,
            isPreferred: { lhs, rhs in
                if let isPreferred {
                    return isPreferred(lhs, rhs)
                }
                return Self.isPreferredRow(lhs, rhs, updatedAt: modelUpdatedAt, fingerprint: modelFingerprint)
            },
            mergeDuplicate: mergeDuplicate,
            mergeGroup: mergeGroup
        )
    }

    static func consolidateDuplicates(
        in context: ModelContext,
        canonicalBudgetId: String,
        observed: ObservedStoreSnapshot? = nil,
        excludingKeysByCollection: [ObservedCollectionKind: Set<String>] = [:],
        now: Date
    ) throws {
        let encoder = KMJSON.encoder()
        let decoder = KMJSON.decoder()

        _ = try consolidateCollection(
            .accounts,
            rows: try context.fetch(FetchDescriptor<SDAccount>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.accounts] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(account:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeAccountDomain(try Self.decodeAccount(winner), try Self.decodeAccount(loser))
                Self.applyAccountDomain(merged, to: winner, now: now)
            }
        )
        _ = try consolidateCollection(
            .groups,
            rows: try context.fetch(FetchDescriptor<SDCategoryGroup>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.groups] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(categoryGroup:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeCategoryGroupDomain(
                    try Self.decodeCategoryGroup(winner, decoder: decoder),
                    try Self.decodeCategoryGroup(loser, decoder: decoder)
                )
                try Self.applyCategoryGroupDomain(merged, ordinal: nil, to: winner, encoder: encoder, now: now)
            }
        )
        _ = try consolidateCollection(
            .categories,
            rows: try context.fetch(FetchDescriptor<SDCategory>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.categories] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(category:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeCategoryDomain(try Self.decodeCategory(winner), try Self.decodeCategory(loser))
                Self.applyCategoryDomain(merged, ordinal: nil, to: winner, now: now)
            }
        )
        _ = try consolidateCollection(
            .payees,
            rows: try context.fetch(FetchDescriptor<SDPayee>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.payees] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(payee:),
            mergeDuplicate: { winner, loser in
                var changed = false
                if winner.name.isEmpty && !loser.name.isEmpty {
                    winner.name = loser.name
                    changed = true
                }
                if winner.transferAccountId == nil, let tid = loser.transferAccountId {
                    winner.transferAccountId = tid
                    changed = true
                }
                if changed { winner.updatedAt = now }
            }
        )
        _ = try consolidateCollection(
            .transactions,
            rows: try context.fetch(FetchDescriptor<SDTransaction>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.transactions] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(transaction:),
            mergeGroup: { winner, losers in
                try Self.mergeTransactionGroup(
                    winner: winner,
                    losers: losers,
                    decoder: decoder,
                    encoder: encoder,
                    now: now
                )
            }
        )
        _ = try consolidateCollection(
            .receipts,
            rows: try context.fetch(FetchDescriptor<SDReceipt>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.receipts] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(receipt:),
            mergeDuplicate: { winner, loser in
                var merged = Self.mergeReceiptDomain(
                    try decoder.decode(KMReceipt.self, from: winner.payloadJSON),
                    try decoder.decode(KMReceipt.self, from: loser.payloadJSON)
                )
                merged.updatedAt = max(merged.updatedAt, winner.updatedAt, loser.updatedAt)
                try Self.applyReceiptDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try consolidateCollection(
            .receiptDrafts,
            rows: try context.fetch(FetchDescriptor<SDReceiptDraft>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.receiptDrafts] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(receiptDraft:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeReceiptDraftDomain(
                    try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: winner.payloadJSON),
                    try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: loser.payloadJSON)
                )
                try Self.applyReceiptDraftDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try consolidateCollection(
            .imports,
            rows: try context.fetch(FetchDescriptor<SDStatementImport>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.imports] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(statementImport:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeStatementImportDomain(
                    try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: winner.payloadJSON),
                    try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: loser.payloadJSON)
                )
                try Self.applyStatementImportDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try consolidateCollection(
            .statements,
            rows: try context.fetch(FetchDescriptor<SDStatementTransaction>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.statements] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(statementTransaction:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeStatementTransactionDomain(
                    try decoder.decode(KMStatementTransaction.self, from: winner.payloadJSON),
                    try decoder.decode(KMStatementTransaction.self, from: loser.payloadJSON)
                )
                try Self.applyStatementTransactionDomain(merged, to: winner, encoder: encoder, now: now)
            }
        )
        _ = try consolidateCollection(
            .runs,
            rows: try context.fetch(FetchDescriptor<SDReconciliationRun>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.runs] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.completedAt,
            modelFingerprint: Self.fingerprint(reconciliationRun:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeReconciliationRunDomain(
                    try decoder.decode(KMReconciliationRun.self, from: winner.payloadJSON),
                    try decoder.decode(KMReconciliationRun.self, from: loser.payloadJSON)
                )
                try Self.applyReconciliationRunDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try consolidateCollection(
            .resolutions,
            rows: try context.fetch(FetchDescriptor<SDReconciliationResolution>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.resolutions] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(reconciliationResolution:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeReconciliationResolutionDomain(
                    try decoder.decode(KMReconciliationResolution.self, from: winner.payloadJSON),
                    try decoder.decode(KMReconciliationResolution.self, from: loser.payloadJSON)
                )
                try Self.applyReconciliationResolutionDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try consolidateCollection(
            .suspected,
            rows: try context.fetch(FetchDescriptor<SDSuspectedStatement>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.suspected] ?? [],
            modelKey: \.statementId,
            modelUpdatedAt: \.markedAt,
            modelFingerprint: Self.fingerprint(suspected:),
            mergeDuplicate: { winner, loser in
                if loser.markedAt > winner.markedAt {
                    winner.markedAt = loser.markedAt
                }
            }
        )
        _ = try consolidateCollection(
            .recurring,
            rows: try context.fetch(FetchDescriptor<SDRecurringTransaction>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.recurring] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(recurring:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeRecurringDomain(
                    try decoder.decode(KMRecurringTransaction.self, from: winner.payloadJSON),
                    try decoder.decode(KMRecurringTransaction.self, from: loser.payloadJSON)
                )
                try Self.applyRecurringDomain(merged, to: winner, encoder: encoder, now: now)
            }
        )
        _ = try consolidateCollection(
            .payroll,
            rows: try context.fetch(FetchDescriptor<SDPayrollRecord>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.payroll] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(payroll:),
            mergeDuplicate: { winner, loser in
                var merged = Self.mergePayrollDomain(
                    try decoder.decode(KMPayrollRecord.self, from: winner.payloadJSON),
                    try decoder.decode(KMPayrollRecord.self, from: loser.payloadJSON)
                )
                merged.updatedAt = max(merged.updatedAt, winner.updatedAt, loser.updatedAt)
                try Self.applyPayrollDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try consolidateCollection(
            .rules,
            rows: try context.fetch(FetchDescriptor<SDCategoryLearningRule>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.rules] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(rule:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeCategoryLearningRuleDomain(
                    try decoder.decode(KMCategoryLearningRule.self, from: winner.payloadJSON),
                    try decoder.decode(KMCategoryLearningRule.self, from: loser.payloadJSON)
                )
                try Self.applyCategoryLearningRuleDomain(merged, to: winner, encoder: encoder, now: now)
            }
        )
        _ = try consolidateCollection(
            .ruleOverrides,
            rows: try context.fetch(FetchDescriptor<SDCategoryRuleOverride>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.ruleOverrides] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(ruleOverride:),
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeCategoryRuleOverrideDomain(
                    try decoder.decode(KMCategoryRuleOverride.self, from: winner.payloadJSON),
                    try decoder.decode(KMCategoryRuleOverride.self, from: loser.payloadJSON)
                )
                try Self.applyCategoryRuleOverrideDomain(merged, to: winner, encoder: encoder, now: now)
            }
        )
        let singletonRows = try context.fetch(FetchDescriptor<SDSingletonState>())
        let resolvedSingletons = try consolidateCollection(
            .singletons,
            rows: singletonRows,
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.singletons] ?? [],
            modelKey: \.key,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(singleton:),
            isPreferred: Self.isPreferredSingleton,
            mergeDuplicate: { winner, loser in
                try Self.mergeSingletonRow(winner: winner, loser: loser, decoder: decoder, encoder: encoder)
            }
        )
        if !canonicalBudgetId.isEmpty {
            let monthlyRow: SDSingletonState?
            if let resolved = resolvedSingletons["monthly-settings"] {
                monthlyRow = resolved
            } else {
                let matching = singletonRows.filter { $0.key == "monthly-settings" }
                if matching.count == 1,
                   let sole = matching.first,
                   observed == nil || observed?.collections[.singletons]?.rowsByKey["monthly-settings"] == [Self.fingerprint(singleton: sole)] {
                    monthlyRow = sole
                } else {
                    monthlyRow = nil
                }
            }
            if let monthlyRow {
                var monthly = try decoder.decode(KMMonthlyBudgetSettings.self, from: monthlyRow.payloadJSON)
                if monthly.budgetId != canonicalBudgetId {
                    monthly.budgetId = canonicalBudgetId
                    monthlyRow.payloadJSON = try encoder.encode(monthly)
                    monthlyRow.updatedAt = now
                }
            }
        }
        _ = try consolidateCollection(
            .artifacts,
            rows: try context.fetch(FetchDescriptor<SDArtifact>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.artifacts] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.createdAt,
            modelFingerprint: Self.fingerprint(artifact:),
            isPreferred: Self.isPreferredArtifact,
            mergeDuplicate: Self.mergeArtifactDuplicate
        )
        _ = try consolidateCollection(
            .deviceSettings,
            rows: try context.fetch(FetchDescriptor<SDLocalDeviceSettings>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.deviceSettings] ?? [],
            modelKey: { _ in "device" },
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(deviceSettings:),
            isPreferred: Self.isPreferredDeviceSettings
        )
        _ = try consolidateCollection(
            .provenance,
            rows: try context.fetch(FetchDescriptor<SDProvenance>()),
            in: context,
            observed: observed,
            excludingKeys: excludingKeysByCollection[.provenance] ?? [],
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            modelFingerprint: Self.fingerprint(provenance:)
        )
    }

    // MARK: - Deterministic Preference Comparators & HouseholdMeta Merge

    static func isPreferredHouseholdMeta(_ lhs: SDHouseholdMeta, _ rhs: SDHouseholdMeta) -> Bool {
        if lhs.revision != rhs.revision { return lhs.revision > rhs.revision }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        if lhs.budgetId != rhs.budgetId { return lhs.budgetId > rhs.budgetId }
        return lhs.revisionToken > rhs.revisionToken
    }

    static func mergeHouseholdMeta(winner: SDHouseholdMeta, loser: SDHouseholdMeta) {
        if loser.revision > winner.revision {
            winner.revision = loser.revision
        }
        if loser.schemaVersion > winner.schemaVersion {
            winner.schemaVersion = loser.schemaVersion
        }
        if winner.budgetId.isEmpty && !loser.budgetId.isEmpty {
            winner.budgetId = loser.budgetId
        }
        if winner.legacyProfileId == nil, let lid = loser.legacyProfileId {
            winner.legacyProfileId = lid
        }
        if winner.revisionToken.isEmpty && !loser.revisionToken.isEmpty {
            winner.revisionToken = loser.revisionToken
        }
        if loser.updatedAt > winner.updatedAt {
            winner.updatedAt = loser.updatedAt
        }
    }

    static func isPreferredArtifact(_ lhs: SDArtifact, _ rhs: SDArtifact) -> Bool {
        if lhs.payload.isEmpty != rhs.payload.isEmpty { return !lhs.payload.isEmpty }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return lhs.sha256 > rhs.sha256
    }

    static func mergeArtifactDuplicate(winner: SDArtifact, loser: SDArtifact) {
        if winner.recordId.isEmpty && !loser.recordId.isEmpty {
            winner.recordId = loser.recordId
        }
        if winner.ownerKind.isEmpty && !loser.ownerKind.isEmpty {
            winner.ownerKind = loser.ownerKind
        }
        if winner.ownerId.isEmpty && !loser.ownerId.isEmpty {
            winner.ownerId = loser.ownerId
        }
        if winner.contentType.isEmpty && !loser.contentType.isEmpty {
            winner.contentType = loser.contentType
        }
        if winner.metadataJSON.isEmpty && !loser.metadataJSON.isEmpty {
            winner.metadataJSON = loser.metadataJSON
        }
        if winner.payload.isEmpty && !loser.payload.isEmpty {
            winner.payload = loser.payload
            winner.sha256 = KMMigrationVerifier.sha256Hex(loser.payload)
        } else if !winner.payload.isEmpty && winner.sha256.isEmpty {
            winner.sha256 = KMMigrationVerifier.sha256Hex(winner.payload)
        } else if winner.payload.isEmpty && loser.payload.isEmpty && winner.sha256.isEmpty && !loser.sha256.isEmpty {
            winner.sha256 = loser.sha256
        }
        if loser.createdAt > winner.createdAt {
            winner.createdAt = loser.createdAt
        }
    }

    static func isPreferredSingleton(_ lhs: SDSingletonState, _ rhs: SDSingletonState) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        if lhs.payloadJSON.count != rhs.payloadJSON.count { return lhs.payloadJSON.count > rhs.payloadJSON.count }
        return lhs.payloadJSON.lexicographicallyPrecedes(rhs.payloadJSON)
    }

    static func isPreferredDeviceSettings(_ lhs: SDLocalDeviceSettings, _ rhs: SDLocalDeviceSettings) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        if lhs.recordId != rhs.recordId { return lhs.recordId > rhs.recordId }
        if lhs.themeRaw != rhs.themeRaw { return lhs.themeRaw > rhs.themeRaw }
        return lhs.receiptMaskingEnabled && !rhs.receiptMaskingEnabled
    }

    static func isPreferredRow<Model>(
        _ lhs: Model,
        _ rhs: Model,
        updatedAt: (Model) -> Date,
        fingerprint: (Model) -> ObservedRowFingerprint
    ) -> Bool {
        let lDate = updatedAt(lhs)
        let rDate = updatedAt(rhs)
        if lDate != rDate { return lDate > rDate }
        let lFp = fingerprint(lhs)
        let rFp = fingerprint(rhs)
        if lFp.contentDigest != rFp.contentDigest {
            return lFp.contentDigest.lexicographicallyPrecedes(rFp.contentDigest)
        }
        return lFp.stableId.lexicographicallyPrecedes(rFp.stableId)
    }

    static func mergeTransactionGroup(
        winner: SDTransaction,
        losers: [SDTransaction],
        decoder: JSONDecoder,
        encoder: JSONEncoder,
        now: Date
    ) throws {
        let allRows = [winner] + losers
        let activeRows = allRows.filter { $0.deletedAt == nil }
        let maxDeletedAt = allRows.compactMap(\.deletedAt).max()
        let latestActiveUpdatedAt = activeRows.map(\.updatedAt).max() ?? Date.distantPast
        if let maxDeletedAt, maxDeletedAt >= latestActiveUpdatedAt {
            winner.deletedAt = maxDeletedAt
            if maxDeletedAt > winner.updatedAt {
                winner.updatedAt = maxDeletedAt
            }
            return
        }
        guard let primaryActive = activeRows.first else { return }
        var merged = try Self.decodeTransaction(primaryActive, decoder: decoder)
        for otherActive in activeRows.dropFirst() {
            merged = Self.mergeTransactionDomain(merged, try Self.decodeTransaction(otherActive, decoder: decoder))
        }
        try Self.applyTransactionDomain(merged, to: winner, encoder: encoder, now: latestActiveUpdatedAt)
        if winner.updatedAt != latestActiveUpdatedAt {
            winner.updatedAt = latestActiveUpdatedAt
        }
    }

    // MARK: - Decode & Apply Helpers

    static func decodeAccount(_ row: SDAccount) throws -> KMAccount {
        guard let accountType = KMAccountType(rawValue: row.accountTypeRaw) else {
            throw KMDataError.invalidData("口座種別が不正です: \(row.accountTypeRaw)")
        }
        let provider: KMStatementProvider?
        if let raw = row.statementProviderRaw {
            guard let parsed = KMStatementProvider(rawValue: raw) else {
                throw KMDataError.invalidData("明細種別が不正です: \(raw)")
            }
            provider = parsed
        } else {
            provider = nil
        }
        return KMAccount(
            id: row.recordId,
            name: row.name,
            closed: row.closed,
            accountType: accountType,
            balanceYen: row.balanceYen,
            statementProvider: provider,
            offbudget: row.offbudget,
            updatedAt: row.domainUpdatedAt
        )
    }

    static func applyAccountDomain(_ account: KMAccount, to row: SDAccount, now: Date) {
        var changed = false
        changed = assignIfChanged(&row.name, to: account.name) || changed
        changed = assignIfChanged(&row.closed, to: account.closed) || changed
        changed = assignIfChanged(&row.accountTypeRaw, to: account.accountType.rawValue) || changed
        changed = assignIfChanged(&row.balanceYen, to: account.balanceYen) || changed
        changed = assignIfChanged(&row.statementProviderRaw, to: account.statementProvider?.rawValue) || changed
        changed = assignIfChanged(&row.offbudget, to: account.offbudget) || changed
        changed = assignIfChanged(&row.domainUpdatedAt, to: account.updatedAt) || changed
        if changed { row.updatedAt = now }
    }

    static func decodeCategoryGroup(_ row: SDCategoryGroup, decoder: JSONDecoder) throws -> KMCategoryGroup {
        let ids = row.categoryIdsJSON.isEmpty ? [] : try decoder.decode([String].self, from: row.categoryIdsJSON)
        return KMCategoryGroup(
            id: row.recordId,
            name: row.name,
            isIncome: row.isIncome,
            hidden: row.hidden,
            categoryIds: ids
        )
    }

    static func applyCategoryGroupDomain(
        _ group: KMCategoryGroup,
        ordinal: Int?,
        to row: SDCategoryGroup,
        encoder: JSONEncoder,
        now: Date
    ) throws {
        let categoryIdsJSON = try encoder.encode(group.categoryIds)
        var changed = false
        if let ordinal {
            changed = assignIfChanged(&row.ordinal, to: ordinal) || changed
        }
        changed = assignIfChanged(&row.name, to: group.name) || changed
        changed = assignIfChanged(&row.isIncome, to: group.isIncome) || changed
        changed = assignIfChanged(&row.hidden, to: group.hidden) || changed
        changed = assignIfChanged(&row.categoryIdsJSON, to: categoryIdsJSON) || changed
        if changed { row.updatedAt = now }
    }

    static func decodeCategory(_ row: SDCategory) throws -> KMCategory {
        let tone: KMCategoryColorTone?
        if let raw = row.toneRaw {
            guard let parsed = KMCategoryColorTone(rawValue: raw) else {
                throw KMDataError.invalidData("カテゴリ色が不正です: \(raw)")
            }
            tone = parsed
        } else {
            tone = nil
        }
        return KMCategory(
            id: row.recordId,
            name: row.name,
            isIncome: row.isIncome,
            hidden: row.hidden,
            groupName: row.groupName,
            groupId: row.groupId,
            tone: tone,
            usageCount: row.usageCount,
            updatedAt: row.domainUpdatedAt
        )
    }

    static func applyCategoryDomain(_ category: KMCategory, ordinal: Int?, to row: SDCategory, now: Date) {
        var changed = false
        if let ordinal {
            changed = assignIfChanged(&row.ordinal, to: ordinal) || changed
        }
        changed = assignIfChanged(&row.name, to: category.name) || changed
        changed = assignIfChanged(&row.isIncome, to: category.isIncome) || changed
        changed = assignIfChanged(&row.hidden, to: category.hidden) || changed
        changed = assignIfChanged(&row.groupName, to: category.groupName) || changed
        changed = assignIfChanged(&row.groupId, to: category.groupId) || changed
        changed = assignIfChanged(&row.toneRaw, to: category.tone?.rawValue) || changed
        changed = assignIfChanged(&row.usageCount, to: category.usageCount) || changed
        changed = assignIfChanged(&row.domainUpdatedAt, to: category.updatedAt) || changed
        if changed { row.updatedAt = now }
    }

    static func decodeTransaction(_ row: SDTransaction, decoder: JSONDecoder) throws -> KMTransaction {
        guard let kind = KMTransactionKind(rawValue: row.kindRaw) else {
            throw KMDataError.invalidData("取引種別が不正です: \(row.kindRaw)")
        }
        let date = try KMDate(row.date)
        let splits: [KMTransactionSplit]?
        if let data = row.splitsJSON {
            splits = try decoder.decode([KMTransactionSplit].self, from: data)
        } else {
            splits = nil
        }
        return KMTransaction(
            id: row.recordId,
            date: date,
            amountYen: row.amountYen,
            kind: kind,
            payeeName: row.payeeName,
            categoryName: row.categoryName,
            accountId: row.accountId,
            cleared: row.cleared,
            excludedFromSpending: row.excludedFromSpending,
            categoryId: row.categoryId,
            memo: row.memo,
            importedId: row.importedId,
            isSplit: row.isSplit,
            transferAccountId: row.transferAccountId,
            transferId: row.transferId,
            splits: splits,
            reconciled: row.reconciled,
            payeeId: row.payeeId,
            updatedAt: row.domainUpdatedAt
        )
    }

    static func applyTransactionDomain(
        _ tx: KMTransaction,
        to row: SDTransaction,
        encoder: JSONEncoder,
        now: Date
    ) throws {
        let splitsJSON = try tx.splits.map { try encoder.encode($0) }
        var changed = false
        changed = assignIfChanged(&row.date, to: tx.date.rawValue) || changed
        changed = assignIfChanged(&row.amountYen, to: tx.amountYen) || changed
        changed = assignIfChanged(&row.kindRaw, to: tx.kind.rawValue) || changed
        changed = assignIfChanged(&row.payeeName, to: tx.payeeName) || changed
        changed = assignIfChanged(&row.categoryName, to: tx.categoryName) || changed
        changed = assignIfChanged(&row.accountId, to: tx.accountId) || changed
        changed = assignIfChanged(&row.cleared, to: tx.cleared) || changed
        changed = assignIfChanged(&row.excludedFromSpending, to: tx.excludedFromSpending) || changed
        changed = assignIfChanged(&row.categoryId, to: tx.categoryId) || changed
        changed = assignIfChanged(&row.memo, to: tx.memo) || changed
        changed = assignIfChanged(&row.importedId, to: tx.importedId) || changed
        changed = assignIfChanged(&row.isSplit, to: tx.isSplit) || changed
        changed = assignIfChanged(&row.transferAccountId, to: tx.transferAccountId) || changed
        changed = assignIfChanged(&row.transferId, to: tx.transferId) || changed
        changed = assignIfChanged(&row.splitsJSON, to: splitsJSON) || changed
        changed = assignIfChanged(&row.reconciled, to: tx.reconciled) || changed
        changed = assignIfChanged(&row.payeeId, to: tx.payeeId) || changed
        changed = assignIfChanged(&row.domainUpdatedAt, to: tx.updatedAt) || changed
        changed = assignIfChanged(&row.deletedAt, to: nil) || changed
        if changed { row.updatedAt = now }
    }

    static func applyReceiptDomain(_ receipt: KMReceipt, to row: SDReceipt, encoder: JSONEncoder) throws {
        let payload = try encoder.encode(receipt)
        assignIfChanged(&row.createdAt, to: receipt.createdAt)
        assignIfChanged(&row.updatedAt, to: receipt.updatedAt)
        assignIfChanged(&row.registrationStatusRaw, to: receipt.registration.status.rawValue)
        assignIfChanged(&row.actualTransactionId, to: receipt.registration.actualTransactionId)
        assignIfChanged(&row.imageBlobId, to: receipt.image?.blobId)
        assignIfChanged(&row.payloadJSON, to: payload)
    }

    static func applyReceiptDraftDomain(
        _ draft: KMLocalRecord<KMReceiptDraft>,
        to row: SDReceiptDraft,
        encoder: JSONEncoder
    ) throws {
        let payload = try encoder.encode(draft)
        assignIfChanged(&row.kindRaw, to: draft.kind.rawValue)
        assignIfChanged(&row.updatedAt, to: draft.updatedAt)
        assignIfChanged(&row.payloadJSON, to: payload)
    }

    static func applyStatementImportDomain(
        _ item: KMLocalRecord<KMStatementImport>,
        to row: SDStatementImport,
        encoder: JSONEncoder
    ) throws {
        let payload = try encoder.encode(item)
        assignIfChanged(&row.kindRaw, to: item.kind.rawValue)
        assignIfChanged(&row.providerRaw, to: item.value.provider.rawValue)
        assignIfChanged(&row.updatedAt, to: item.updatedAt)
        assignIfChanged(&row.payloadJSON, to: payload)
    }

    static func applyStatementTransactionDomain(
        _ stmt: KMStatementTransaction,
        to row: SDStatementTransaction,
        encoder: JSONEncoder,
        now: Date
    ) throws {
        let payload = try encoder.encode(stmt)
        var changed = false
        changed = assignIfChanged(&row.importId, to: stmt.importId) || changed
        changed = assignIfChanged(&row.providerRaw, to: stmt.provider.rawValue) || changed
        changed = assignIfChanged(&row.usedDate, to: stmt.usedDate.rawValue) || changed
        changed = assignIfChanged(&row.amountYen, to: stmt.amountYen) || changed
        changed = assignIfChanged(&row.merchant, to: stmt.merchant) || changed
        changed = assignIfChanged(&row.payloadJSON, to: payload) || changed
        if changed { row.updatedAt = now }
    }

    static func applyReconciliationRunDomain(
        _ run: KMReconciliationRun,
        to row: SDReconciliationRun,
        encoder: JSONEncoder
    ) throws {
        let payload = try encoder.encode(run)
        assignIfChanged(&row.createdAt, to: run.createdAt)
        assignIfChanged(&row.completedAt, to: run.completedAt)
        assignIfChanged(&row.payloadJSON, to: payload)
    }

    static func applyReconciliationResolutionDomain(
        _ resolution: KMReconciliationResolution,
        to row: SDReconciliationResolution,
        encoder: JSONEncoder
    ) throws {
        let payload = try encoder.encode(resolution)
        assignIfChanged(&row.runId, to: resolution.runId)
        assignIfChanged(&row.statementId, to: resolution.statementId)
        assignIfChanged(&row.statusRaw, to: resolution.status.rawValue)
        assignIfChanged(&row.createdAt, to: resolution.createdAt)
        assignIfChanged(&row.updatedAt, to: resolution.updatedAt)
        assignIfChanged(&row.payloadJSON, to: payload)
    }

    static func applyRecurringDomain(
        _ rec: KMRecurringTransaction,
        to row: SDRecurringTransaction,
        encoder: JSONEncoder,
        now: Date
    ) throws {
        let payload = try encoder.encode(rec)
        var changed = false
        changed = assignIfChanged(&row.name, to: rec.name) || changed
        changed = assignIfChanged(&row.kindRaw, to: rec.kind.rawValue) || changed
        changed = assignIfChanged(&row.amountYen, to: rec.amountYen) || changed
        changed = assignIfChanged(&row.categoryId, to: rec.categoryId) || changed
        changed = assignIfChanged(&row.accountId, to: rec.accountId) || changed
        changed = assignIfChanged(&row.payloadJSON, to: payload) || changed
        if changed { row.updatedAt = now }
    }

    static func applyPayrollDomain(_ pay: KMPayrollRecord, to row: SDPayrollRecord, encoder: JSONEncoder) throws {
        let payload = try encoder.encode(pay)
        assignIfChanged(&row.actualTransactionId, to: pay.actualTransactionId)
        assignIfChanged(&row.statusRaw, to: pay.status.rawValue)
        assignIfChanged(&row.createdAt, to: pay.createdAt)
        assignIfChanged(&row.updatedAt, to: pay.updatedAt)
        assignIfChanged(&row.payloadJSON, to: payload)
    }

    static func applyCategoryLearningRuleDomain(
        _ rule: KMCategoryLearningRule,
        to row: SDCategoryLearningRule,
        encoder: JSONEncoder,
        now: Date
    ) throws {
        let payload = try encoder.encode(rule)
        var changed = false
        changed = assignIfChanged(&row.targetTypeRaw, to: rule.targetType.rawValue) || changed
        changed = assignIfChanged(&row.normalizedName, to: rule.normalizedName) || changed
        changed = assignIfChanged(&row.categoryId, to: rule.categoryId) || changed
        changed = assignIfChanged(&row.payloadJSON, to: payload) || changed
        if changed { row.updatedAt = now }
    }

    static func applyCategoryRuleOverrideDomain(
        _ override: KMCategoryRuleOverride,
        to row: SDCategoryRuleOverride,
        encoder: JSONEncoder,
        now: Date
    ) throws {
        let payload = try encoder.encode(override)
        var changed = false
        changed = assignIfChanged(&row.targetTypeRaw, to: override.targetType.rawValue) || changed
        changed = assignIfChanged(&row.normalizedName, to: override.normalizedName) || changed
        changed = assignIfChanged(&row.payloadJSON, to: payload) || changed
        if changed { row.updatedAt = now }
    }

    // MARK: - Lossless Domain Merge Functions (Duplicate Key Resolution)

    static func mergeAccountDomain(_ winner: KMAccount, _ loser: KMAccount) -> KMAccount {
        var out = winner
        if out.name.isEmpty { out.name = loser.name }
        if out.statementProvider == nil { out.statementProvider = loser.statementProvider }
        if out.offbudget == nil { out.offbudget = loser.offbudget }
        if let loserUpdatedAt = loser.updatedAt {
            out.updatedAt = out.updatedAt.map { max($0, loserUpdatedAt) } ?? loserUpdatedAt
        }
        return out
    }

    static func mergeCategoryGroupDomain(_ winner: KMCategoryGroup, _ loser: KMCategoryGroup) -> KMCategoryGroup {
        var out = winner
        if out.name.isEmpty { out.name = loser.name }
        // Preserve category IDs present only in the older duplicate while keeping winner order.
        var seen = Set(out.categoryIds)
        for cid in loser.categoryIds where seen.insert(cid).inserted {
            out.categoryIds.append(cid)
        }
        return out
    }

    static func mergeCategoryDomain(_ winner: KMCategory, _ loser: KMCategory) -> KMCategory {
        var out = winner
        if out.name.isEmpty { out.name = loser.name }
        if out.groupName.isEmpty { out.groupName = loser.groupName }
        if out.groupId == nil { out.groupId = loser.groupId }
        if out.tone == nil { out.tone = loser.tone }
        out.usageCount = max(out.usageCount, loser.usageCount)
        if let loserUpdatedAt = loser.updatedAt {
            out.updatedAt = out.updatedAt.map { max($0, loserUpdatedAt) } ?? loserUpdatedAt
        }
        return out
    }

    static func mergeTransactionDomain(_ winner: KMTransaction, _ loser: KMTransaction) -> KMTransaction {
        var out = winner
        if out.payeeName == nil || out.payeeName?.isEmpty == true { out.payeeName = loser.payeeName }
        if out.categoryName == nil || out.categoryName?.isEmpty == true { out.categoryName = loser.categoryName }
        if out.accountId.isEmpty { out.accountId = loser.accountId }
        out.cleared = out.cleared || loser.cleared
        if out.excludedFromSpending == nil { out.excludedFromSpending = loser.excludedFromSpending }
        if out.categoryId == nil { out.categoryId = loser.categoryId }
        if out.memo == nil || out.memo?.isEmpty == true { out.memo = loser.memo }
        if out.importedId == nil { out.importedId = loser.importedId }
        if out.isSplit == nil { out.isSplit = loser.isSplit }
        if out.transferAccountId == nil { out.transferAccountId = loser.transferAccountId }
        if out.transferId == nil { out.transferId = loser.transferId }
        if out.splits == nil || out.splits?.isEmpty == true { out.splits = loser.splits }
        if out.reconciled == nil { out.reconciled = loser.reconciled }
        if out.payeeId == nil { out.payeeId = loser.payeeId }
        if let loserUpdatedAt = loser.updatedAt {
            out.updatedAt = out.updatedAt.map { max($0, loserUpdatedAt) } ?? loserUpdatedAt
        }
        return out
    }

    private static func isBlank(_ value: String?) -> Bool {
        guard let value else { return true }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func mergeReceiptDomain(_ winner: KMReceipt, _ loser: KMReceipt) -> KMReceipt {
        var out = winner
        out.createdAt = min(out.createdAt, loser.createdAt)
        out.updatedAt = max(out.updatedAt, loser.updatedAt)

        if out.image == nil {
            out.image = loser.image
        } else if var wImg = out.image, let lImg = loser.image {
            if isBlank(wImg.blobId) && !isBlank(lImg.blobId) { wImg.blobId = lImg.blobId }
            if isBlank(wImg.contentType) && !isBlank(lImg.contentType) { wImg.contentType = lImg.contentType }
            if wImg.sizeBytes <= 0 && lImg.sizeBytes > 0 { wImg.sizeBytes = lImg.sizeBytes }
            out.image = wImg
        }

        if out.extraction == nil {
            out.extraction = loser.extraction
        } else if var wExt = out.extraction, let lExt = loser.extraction {
            let winnerWasUnknown = wExt.documentKind == .unknown
            if winnerWasUnknown && lExt.documentKind != .unknown { wExt.documentKind = lExt.documentKind }
            if isBlank(wExt.merchant) && !isBlank(lExt.merchant) { wExt.merchant = lExt.merchant }
            if wExt.purchasedDate == nil { wExt.purchasedDate = lExt.purchasedDate }
            if isBlank(wExt.purchasedTime) && !isBlank(lExt.purchasedTime) { wExt.purchasedTime = lExt.purchasedTime }
            if wExt.totalAmountYen == nil { wExt.totalAmountYen = lExt.totalAmountYen }
            if wExt.taxAmountYen == nil { wExt.taxAmountYen = lExt.taxAmountYen }
            if wExt.items.isEmpty && !lExt.items.isEmpty { wExt.items = lExt.items }
            if (wExt.adjustments == nil || wExt.adjustments?.isEmpty == true),
               let lAdj = lExt.adjustments, !lAdj.isEmpty {
                wExt.adjustments = lAdj
            }
            if (wExt.taxes == nil || wExt.taxes?.isEmpty == true),
               let lTax = lExt.taxes, !lTax.isEmpty {
                wExt.taxes = lTax
            }
            if winnerWasUnknown && wExt.warnings.isEmpty && !lExt.warnings.isEmpty {
                wExt.warnings = lExt.warnings
            }
            out.extraction = wExt
        }

        if isBlank(out.aiFlowId) && !isBlank(loser.aiFlowId) {
            out.aiFlowId = loser.aiFlowId
        }

        if out.itemCategories == nil || out.itemCategories?.isEmpty == true {
            if let lCats = loser.itemCategories, !lCats.isEmpty {
                out.itemCategories = lCats
            }
        } else if var wCats = out.itemCategories,
                  let lCats = loser.itemCategories,
                  wCats.count == lCats.count {
            for i in wCats.indices where isBlank(wCats[i]) && !isBlank(lCats[i]) {
                wCats[i] = lCats[i]
            }
            out.itemCategories = wCats
        }

        if let loserWarnings = loser.reviewedWarnings {
            if let existing = out.reviewedWarnings {
                out.reviewedWarnings = Array(Set(existing).union(loserWarnings)).sorted()
            } else {
                out.reviewedWarnings = loserWarnings
            }
        }

        if out.classificationAttempt == nil {
            out.classificationAttempt = loser.classificationAttempt
        } else if var wAtt = out.classificationAttempt, let lAtt = loser.classificationAttempt {
            if isBlank(wAtt.flowId) && !isBlank(lAtt.flowId) { wAtt.flowId = lAtt.flowId }
            if isBlank(wAtt.model) && !isBlank(lAtt.model) { wAtt.model = lAtt.model }
            if isBlank(wAtt.categoryId) && !isBlank(lAtt.categoryId) { wAtt.categoryId = lAtt.categoryId }
            if wAtt.itemCategories == nil || wAtt.itemCategories?.isEmpty == true {
                if let lCats = lAtt.itemCategories, !lCats.isEmpty { wAtt.itemCategories = lCats }
            } else if var wCats = wAtt.itemCategories,
                      let lCats = lAtt.itemCategories,
                      wCats.count == lCats.count {
                for i in wCats.indices where isBlank(wCats[i]) && !isBlank(lCats[i]) {
                    wCats[i] = lCats[i]
                }
                wAtt.itemCategories = wCats
            }
            out.classificationAttempt = wAtt
        }

        let suggestionBase: KMReceipt.AISuggestion
        let suggestionFallback: KMReceipt.AISuggestion
        if out.aiSuggestion.source == .unclassified && loser.aiSuggestion.source != .unclassified {
            suggestionBase = loser.aiSuggestion
            suggestionFallback = out.aiSuggestion
        } else {
            suggestionBase = out.aiSuggestion
            suggestionFallback = loser.aiSuggestion
        }
        var mergedSuggestion = suggestionBase
        if isBlank(mergedSuggestion.categoryId) && !isBlank(suggestionFallback.categoryId) {
            mergedSuggestion.categoryId = suggestionFallback.categoryId
        }
        if (mergedSuggestion.probabilities == nil || mergedSuggestion.probabilities?.isEmpty == true),
           let p = suggestionFallback.probabilities, !p.isEmpty {
            mergedSuggestion.probabilities = p
        }
        if isBlank(mergedSuggestion.model) && !isBlank(suggestionFallback.model) {
            mergedSuggestion.model = suggestionFallback.model
        }
        if mergedSuggestion.attemptedAt == nil {
            mergedSuggestion.attemptedAt = suggestionFallback.attemptedAt
        }
        if isBlank(mergedSuggestion.flowId) && !isBlank(suggestionFallback.flowId) {
            mergedSuggestion.flowId = suggestionFallback.flowId
        }
        if (mergedSuggestion.categoryRules == nil || mergedSuggestion.categoryRules?.isEmpty == true),
           let r = suggestionFallback.categoryRules, !r.isEmpty {
            mergedSuggestion.categoryRules = r
        }
        out.aiSuggestion = mergedSuggestion

        if out.confirmedValue == nil {
            out.confirmedValue = loser.confirmedValue
        } else if var wc = out.confirmedValue, let lc = loser.confirmedValue {
            if isBlank(wc.merchant) && !isBlank(lc.merchant) { wc.merchant = lc.merchant }
            if isBlank(wc.purchasedTime) && !isBlank(lc.purchasedTime) { wc.purchasedTime = lc.purchasedTime }
            if isBlank(wc.categoryId) && !isBlank(lc.categoryId) { wc.categoryId = lc.categoryId }
            if isBlank(wc.accountId) && !isBlank(lc.accountId) { wc.accountId = lc.accountId }
            if wc.excludedFromSpending == nil { wc.excludedFromSpending = lc.excludedFromSpending }
            if isBlank(wc.memo) && !isBlank(lc.memo) { wc.memo = lc.memo }
            if wc.taxAmountYen == nil { wc.taxAmountYen = lc.taxAmountYen }

            if wc.items == nil || wc.items?.isEmpty == true {
                if let li = lc.items, !li.isEmpty { wc.items = li }
            } else if var wi = wc.items, let li = lc.items, !wi.isEmpty, !li.isEmpty {
                var byId: [String: KMReceiptItem] = [:]
                for item in li where byId[item.id] == nil {
                    byId[item.id] = item
                }
                for i in wi.indices {
                    guard let fallback = byId[wi[i].id] else { continue }
                    if isBlank(wi[i].name) && !isBlank(fallback.name) { wi[i].name = fallback.name }
                    if wi[i].amountYen == nil { wi[i].amountYen = fallback.amountYen }
                    if wi[i].quantity == nil { wi[i].quantity = fallback.quantity }
                    if wi[i].unitPriceYen == nil { wi[i].unitPriceYen = fallback.unitPriceYen }
                    if isBlank(wi[i].categoryId) && !isBlank(fallback.categoryId) { wi[i].categoryId = fallback.categoryId }
                    if wi[i].taxRatePercent == nil { wi[i].taxRatePercent = fallback.taxRatePercent }
                }
                wc.items = wi
            }

            if wc.adjustments == nil || wc.adjustments?.isEmpty == true {
                if let la = lc.adjustments, !la.isEmpty { wc.adjustments = la }
            } else if var wa = wc.adjustments, let la = lc.adjustments, !wa.isEmpty, !la.isEmpty {
                var byId: [String: KMReceiptAdjustment] = [:]
                for adj in la where byId[adj.id] == nil {
                    byId[adj.id] = adj
                }
                for i in wa.indices {
                    guard let fallback = byId[wa[i].id] else { continue }
                    if isBlank(wa[i].label) && !isBlank(fallback.label) { wa[i].label = fallback.label }
                    if isBlank(wa[i].targetItemId) && !isBlank(fallback.targetItemId) { wa[i].targetItemId = fallback.targetItemId }
                }
                wc.adjustments = wa
            }

            if (wc.taxes == nil || wc.taxes?.isEmpty == true), let lt = lc.taxes, !lt.isEmpty {
                wc.taxes = lt
            }
            out.confirmedValue = wc
        }

        let mergedActualTransactionId = isBlank(winner.registration.actualTransactionId)
            ? (isBlank(loser.registration.actualTransactionId) ? nil : loser.registration.actualTransactionId)
            : winner.registration.actualTransactionId
        if !winner.registration.status.isFinalizedRegistration && loser.registration.status.isFinalizedRegistration {
            out.registration = loser.registration
        } else if winner.registration.status == .applied
                    && loser.registration.status == .deleted
                    && loser.updatedAt >= winner.updatedAt {
            out.registration = loser.registration
        }
        if isBlank(out.registration.actualTransactionId) {
            out.registration.actualTransactionId = mergedActualTransactionId
        }
        if out.registration.status == .failed
            && isBlank(out.registration.lastError)
            && !isBlank(loser.registration.lastError) {
            out.registration.lastError = loser.registration.lastError
        }
        return out
    }

    static func mergeReceiptDraftDomain(
        _ winner: KMLocalRecord<KMReceiptDraft>,
        _ loser: KMLocalRecord<KMReceiptDraft>
    ) -> KMLocalRecord<KMReceiptDraft> {
        var out = winner
        out.updatedAt = max(out.updatedAt, loser.updatedAt)
        if out.value.merchant.isEmpty { out.value.merchant = loser.value.merchant }
        if out.value.purchasedDate.isEmpty { out.value.purchasedDate = loser.value.purchasedDate }
        if isBlank(out.value.purchasedTime) && !isBlank(loser.value.purchasedTime) { out.value.purchasedTime = loser.value.purchasedTime }
        if out.value.totalAmountText.isEmpty { out.value.totalAmountText = loser.value.totalAmountText }
        if out.value.categoryId.isEmpty { out.value.categoryId = loser.value.categoryId }
        if out.value.accountId.isEmpty { out.value.accountId = loser.value.accountId }
        if out.value.items.isEmpty { out.value.items = loser.value.items }
        if out.value.adjustments.isEmpty { out.value.adjustments = loser.value.adjustments }
        if out.value.taxAmountText.isEmpty { out.value.taxAmountText = loser.value.taxAmountText }
        if out.value.memo == nil || out.value.memo?.isEmpty == true { out.value.memo = loser.value.memo }
        if (out.value.taxes == nil || out.value.taxes?.isEmpty == true), let lt = loser.value.taxes, !lt.isEmpty {
            out.value.taxes = lt
        }
        return out
    }

    static func mergeStatementImportDomain(
        _ winner: KMLocalRecord<KMStatementImport>,
        _ loser: KMLocalRecord<KMStatementImport>
    ) -> KMLocalRecord<KMStatementImport> {
        var out = winner
        out.updatedAt = max(out.updatedAt, loser.updatedAt)
        if isBlank(out.value.accountId) && !isBlank(loser.value.accountId) { out.value.accountId = loser.value.accountId }
        if (out.value.needsReviewRows == nil || out.value.needsReviewRows?.isEmpty == true),
           let lr = loser.value.needsReviewRows, !lr.isEmpty {
            out.value.needsReviewRows = lr
        }
        return out
    }

    static func mergeStatementTransactionDomain(
        _ winner: KMStatementTransaction,
        _ loser: KMStatementTransaction
    ) -> KMStatementTransaction {
        var out = winner
        if out.externalId == nil { out.externalId = loser.externalId }
        if out.usedTime == nil { out.usedTime = loser.usedTime }
        if out.postedDate == nil { out.postedDate = loser.postedDate }
        if out.paymentMethod == nil { out.paymentMethod = loser.paymentMethod }
        return out
    }

    static func mergeReconciliationRunDomain(
        _ winner: KMReconciliationRun,
        _ loser: KMReconciliationRun
    ) -> KMReconciliationRun {
        var out = winner
        out.createdAt = min(out.createdAt, loser.createdAt)
        out.completedAt = max(out.completedAt, loser.completedAt)
        if out.mode == nil { out.mode = loser.mode }
        if out.analysis == nil { out.analysis = loser.analysis }
        if out.inputFingerprint == nil { out.inputFingerprint = loser.inputFingerprint }
        if out.candidates.isEmpty { out.candidates = loser.candidates }
        if out.statementResults.isEmpty { out.statementResults = loser.statementResults }
        if out.receiptResults.isEmpty { out.receiptResults = loser.receiptResults }
        return out
    }

    static func mergeReconciliationResolutionDomain(
        _ winner: KMReconciliationResolution,
        _ loser: KMReconciliationResolution
    ) -> KMReconciliationResolution {
        var out = winner
        out.createdAt = min(out.createdAt, loser.createdAt)
        out.updatedAt = max(out.updatedAt, loser.updatedAt)
        if out.receiptId == nil { out.receiptId = loser.receiptId }
        if out.categoryId == nil { out.categoryId = loser.categoryId }
        if out.accountId == nil { out.accountId = loser.accountId }
        if out.importedId == nil { out.importedId = loser.importedId }
        if out.actualTransactionId == nil { out.actualTransactionId = loser.actualTransactionId }
        if out.actualSnapshot == nil { out.actualSnapshot = loser.actualSnapshot }
        if out.statementSnapshot == nil { out.statementSnapshot = loser.statementSnapshot }
        if out.destinationAccountId == nil { out.destinationAccountId = loser.destinationAccountId }
        if out.excludedFromSpending == nil { out.excludedFromSpending = loser.excludedFromSpending }
        if out.undoRequestedAt == nil { out.undoRequestedAt = loser.undoRequestedAt }
        if out.status != .applied && loser.status == .applied {
            out.status = .applied
            out.errorCode = nil
        }
        return out
    }

    static func mergeRecurringDomain(
        _ winner: KMRecurringTransaction,
        _ loser: KMRecurringTransaction
    ) -> KMRecurringTransaction {
        var out = winner
        if out.name.isEmpty { out.name = loser.name }
        if out.nextDate == nil { out.nextDate = loser.nextDate }
        if out.excludedFromSpending == nil { out.excludedFromSpending = loser.excludedFromSpending }
        return out
    }

    static func mergePayrollDomain(_ winner: KMPayrollRecord, _ loser: KMPayrollRecord) -> KMPayrollRecord {
        var out = winner
        out.createdAt = min(out.createdAt, loser.createdAt)
        out.updatedAt = max(out.updatedAt, loser.updatedAt)
        if isBlank(out.actualTransactionId) && !isBlank(loser.actualTransactionId) {
            out.actualTransactionId = loser.actualTransactionId
        }
        if out.status != .applied && loser.status == .applied {
            out.status = .applied
        }
        if isBlank(out.categoryId) && !isBlank(loser.categoryId) { out.categoryId = loser.categoryId }
        if isBlank(out.accountId) && !isBlank(loser.accountId) { out.accountId = loser.accountId }
        if isBlank(out.extractionModel) && !isBlank(loser.extractionModel) { out.extractionModel = loser.extractionModel }
        if isBlank(out.promptVersion) && !isBlank(loser.promptVersion) { out.promptVersion = loser.promptVersion }
        if isBlank(out.confirmed.employerName) && !isBlank(loser.confirmed.employerName) {
            out.confirmed.employerName = loser.confirmed.employerName
        }
        if isBlank(out.confirmed.payPeriod) && !isBlank(loser.confirmed.payPeriod) {
            out.confirmed.payPeriod = loser.confirmed.payPeriod
        }
        if out.confirmed.grossPayYen == nil { out.confirmed.grossPayYen = loser.confirmed.grossPayYen }
        if out.confirmed.deductions.incomeTaxYen == nil {
            out.confirmed.deductions.incomeTaxYen = loser.confirmed.deductions.incomeTaxYen
        }
        if out.confirmed.deductions.residentTaxYen == nil {
            out.confirmed.deductions.residentTaxYen = loser.confirmed.deductions.residentTaxYen
        }
        if out.confirmed.deductions.healthInsuranceYen == nil {
            out.confirmed.deductions.healthInsuranceYen = loser.confirmed.deductions.healthInsuranceYen
        }
        if out.confirmed.deductions.pensionYen == nil {
            out.confirmed.deductions.pensionYen = loser.confirmed.deductions.pensionYen
        }
        if out.confirmed.deductions.employmentInsuranceYen == nil {
            out.confirmed.deductions.employmentInsuranceYen = loser.confirmed.deductions.employmentInsuranceYen
        }
        if out.confirmed.deductions.otherYen == nil {
            out.confirmed.deductions.otherYen = loser.confirmed.deductions.otherYen
        }
        if out.confirmed.deductions.totalYen == nil {
            out.confirmed.deductions.totalYen = loser.confirmed.deductions.totalYen
        }
        if out.confirmed.allowances.isEmpty {
            out.confirmed.allowances = loser.confirmed.allowances
        } else if !loser.confirmed.allowances.isEmpty {
            var amountByName: [String: Int] = [:]
            for allowance in loser.confirmed.allowances {
                if let amount = allowance.amountYen, amountByName[allowance.name] == nil {
                    amountByName[allowance.name] = amount
                }
            }
            for i in out.confirmed.allowances.indices where out.confirmed.allowances[i].amountYen == nil {
                out.confirmed.allowances[i].amountYen = amountByName[out.confirmed.allowances[i].name]
            }
        }
        for warning in loser.confirmed.warnings where !out.confirmed.warnings.contains(warning) {
            out.confirmed.warnings.append(warning)
        }
        return out
    }

    static func mergeCategoryLearningRuleDomain(
        _ winner: KMCategoryLearningRule,
        _ loser: KMCategoryLearningRule
    ) -> KMCategoryLearningRule {
        var out = winner
        if isBlank(out.normalizedName) && !isBlank(loser.normalizedName) { out.normalizedName = loser.normalizedName }
        if isBlank(out.categoryId) && !isBlank(loser.categoryId) { out.categoryId = loser.categoryId }
        if loser.deleted && !out.deleted { out.deleted = true }
        if loser.receipts > out.receipts {
            out.receipts = loser.receipts
            out.matchingReceipts = loser.matchingReceipts
            out.agreementPercent = loser.agreementPercent
        }
        return out
    }

    static func mergeCategoryRuleOverrideDomain(
        _ winner: KMCategoryRuleOverride,
        _ loser: KMCategoryRuleOverride
    ) -> KMCategoryRuleOverride {
        var out = winner
        if out.disabled == nil { out.disabled = loser.disabled }
        if out.deleted == nil {
            out.deleted = loser.deleted
        } else if loser.deleted == true {
            out.deleted = true
        }
        if isBlank(out.categoryId) && !isBlank(loser.categoryId) { out.categoryId = loser.categoryId }
        return out
    }

    // MARK: - Singleton Payload Lossless Merge (Budgets, Settings, Service/Ledger/Master State)

    static func mergeSingletonRow(
        winner: SDSingletonState,
        loser: SDSingletonState,
        decoder: JSONDecoder,
        encoder: JSONEncoder
    ) throws {
        let merged = try mergeSingletonPayload(
            key: winner.key,
            newer: winner.payloadJSON,
            older: loser.payloadJSON,
            decoder: decoder,
            encoder: encoder
        )
        if assignIfChanged(&winner.payloadJSON, to: merged) {
            winner.updatedAt = max(winner.updatedAt, loser.updatedAt)
        }
    }

    static func mergeSingletonPayload(
        key: String,
        newer: Data,
        older: Data,
        decoder: JSONDecoder,
        encoder: JSONEncoder
    ) throws -> Data {
        guard newer != older else { return newer }
        switch key {
        case "monthly-settings":
            let n = try decoder.decode(KMMonthlyBudgetSettings.self, from: newer)
            let o = try decoder.decode(KMMonthlyBudgetSettings.self, from: older)
            return try encoder.encode(mergeMonthlyBudgetSettings(newer: n, older: o))
        case "native-budgets":
            let n = try decoder.decode([String: [String: Int]].self, from: newer)
            let o = try decoder.decode([String: [String: Int]].self, from: older)
            return try encoder.encode(mergeNativeBudgets(newer: n, older: o))
        case "settings":
            let n = try decoder.decode(KMAppSettings.self, from: newer)
            let o = try decoder.decode(KMAppSettings.self, from: older)
            return try encoder.encode(mergeAppSettings(newer: n, older: o))
        case "service-state":
            let n = try decoder.decode(KMServiceState.self, from: newer)
            let o = try decoder.decode(KMServiceState.self, from: older)
            return try encoder.encode(mergeServiceState(newer: n, older: o))
        case "ledger-writes":
            let n = try decoder.decode(KMLedgerWriteState.self, from: newer)
            let o = try decoder.decode(KMLedgerWriteState.self, from: older)
            return try encoder.encode(mergeLedgerWriteState(newer: n, older: o))
        case "master-writes":
            let n = try decoder.decode(KMMasterWriteState.self, from: newer)
            let o = try decoder.decode(KMMasterWriteState.self, from: older)
            return try encoder.encode(mergeMasterWriteState(newer: n, older: o))
        default:
            return newer
        }
    }

    static func mergeMonthlyBudgetSettings(
        newer: KMMonthlyBudgetSettings,
        older: KMMonthlyBudgetSettings
    ) -> KMMonthlyBudgetSettings {
        var defaults = older.defaults
        for (categoryId, amount) in newer.defaults {
            defaults[categoryId] = amount
        }

        var monthlyOverrides = older.monthlyOverrides
        for (month, newerMonthOverrides) in newer.monthlyOverrides {
            var mergedMonth = monthlyOverrides[month] ?? [:]
            for (categoryId, value) in newerMonthOverrides {
                mergedMonth[categoryId] = value
            }
            monthlyOverrides[month] = mergedMonth
        }

        let monthlyTotals: [String: KMMonthlyBudgetSettings.Value]?
        if newer.monthlyTotals != nil || older.monthlyTotals != nil {
            var merged = older.monthlyTotals ?? [:]
            for (month, value) in newer.monthlyTotals ?? [:] {
                merged[month] = value
            }
            monthlyTotals = merged
        } else {
            monthlyTotals = nil
        }

        let monthlyBreakdown: [String: KMMonthlyBudgetSettings.BreakdownValue]?
        if newer.monthlyBreakdown != nil || older.monthlyBreakdown != nil {
            var merged = older.monthlyBreakdown ?? [:]
            for (month, value) in newer.monthlyBreakdown ?? [:] {
                merged[month] = value
            }
            monthlyBreakdown = merged
        } else {
            monthlyBreakdown = nil
        }

        return KMMonthlyBudgetSettings(
            budgetId: newer.budgetId.isEmpty ? older.budgetId : newer.budgetId,
            defaults: defaults,
            monthlyOverrides: monthlyOverrides,
            defaultTotal: newer.defaultTotal ?? older.defaultTotal,
            monthlyTotals: monthlyTotals,
            defaultBreakdown: newer.defaultBreakdown ?? older.defaultBreakdown,
            monthlyBreakdown: monthlyBreakdown
        )
    }

    static func mergeNativeBudgets(
        newer: [String: [String: Int]],
        older: [String: [String: Int]]
    ) -> [String: [String: Int]] {
        var merged = older
        for (month, newerCategories) in newer {
            var monthMap = merged[month] ?? [:]
            for (categoryId, amount) in newerCategories {
                monthMap[categoryId] = amount
            }
            merged[month] = monthMap
        }
        return merged
    }

    static func mergeAppSettings(newer: KMAppSettings, older: KMAppSettings) -> KMAppSettings {
        var out = newer.syncedHouseholdSettings
        if let nDate = newer.lastExportAt, let oDate = older.lastExportAt {
            out.lastExportAt = max(nDate, oDate)
        } else {
            out.lastExportAt = newer.lastExportAt ?? older.lastExportAt
        }
        out.requireSamePaymentSourceForAutoMatchDefaultMigrated =
            newer.requireSamePaymentSourceForAutoMatchDefaultMigrated || older.requireSamePaymentSourceForAutoMatchDefaultMigrated
        out.statementProviderDefaultMigrated =
            newer.statementProviderDefaultMigrated || older.statementProviderDefaultMigrated
        return out
    }

    static func mergeServiceState(newer: KMServiceState, older: KMServiceState) -> KMServiceState {
        var out = newer
        if out.reconciliation == nil {
            out.reconciliation = older.reconciliation
        } else if var nRec = out.reconciliation, let oRec = older.reconciliation {
            nRec.manualStatementIds.formUnion(oRec.manualStatementIds)
            var seenAliases = Set(nRec.aliases.map { "\($0.merchant)|\($0.aliasMerchant)" })
            for alias in oRec.aliases where seenAliases.insert("\(alias.merchant)|\(alias.aliasMerchant)").inserted {
                nRec.aliases.append(alias)
            }
            var seenRejections = Set(nRec.rejections.map { "\($0.runId)|\($0.statementId)|\($0.receiptId)" })
            for rej in oRec.rejections where seenRejections.insert("\(rej.runId)|\(rej.statementId)|\(rej.receiptId)").inserted {
                nRec.rejections.append(rej)
            }
            var seenUndos = Set(nRec.undoHistory.map(\.resolution.id))
            for undo in oRec.undoHistory where seenUndos.insert(undo.resolution.id).inserted {
                nRec.undoHistory.append(undo)
            }
            if nRec.latest == nil {
                nRec.latest = oRec.latest
            }
            out.reconciliation = nRec
        }

        var obsByReceipt: [String: KMCategoryLearningObservation] = [:]
        for obs in older.observations {
            obsByReceipt[obs.receiptId] = obs
        }
        for obs in newer.observations {
            if let prev = obsByReceipt[obs.receiptId], prev.confirmedAt > obs.confirmedAt {
                continue
            }
            obsByReceipt[obs.receiptId] = obs
        }
        out.observations = obsByReceipt.values.sorted {
            if $0.confirmedAt != $1.confirmedAt { return $0.confirmedAt < $1.confirmedAt }
            return $0.receiptId < $1.receiptId
        }

        var occByKey: [String: KMRecurringProcessedOccurrence] = [:]
        for occ in older.occurrences {
            occByKey["\(occ.scheduleId)|\(occ.date.rawValue)|\(occ.importedId)"] = occ
        }
        for occ in newer.occurrences {
            let k = "\(occ.scheduleId)|\(occ.date.rawValue)|\(occ.importedId)"
            if let prev = occByKey[k], prev.processedAt > occ.processedAt {
                continue
            }
            occByKey[k] = occ
        }
        out.occurrences = occByKey.values.sorted {
            if $0.processedAt != $1.processedAt { return $0.processedAt < $1.processedAt }
            return $0.importedId < $1.importedId
        }
        return out
    }

    static func mergeLedgerWriteState(newer: KMLedgerWriteState, older: KMLedgerWriteState) -> KMLedgerWriteState {
        var out = newer
        var seenTombstones = Set(out.tombstones.map(\.transaction.id))
        for item in older.tombstones where seenTombstones.insert(item.transaction.id).inserted {
            out.tombstones.append(item)
        }
        var seenSplitTombstones = Set(out.splitTombstones.map { "\($0.parentId)|\($0.split.id)" })
        for item in older.splitTombstones where seenSplitTombstones.insert("\(item.parentId)|\(item.split.id)").inserted {
            out.splitTombstones.append(item)
        }
        var seenDeletions = Set(out.deletions.map(\.id))
        for item in older.deletions where seenDeletions.insert(item.id).inserted {
            out.deletions.append(item)
        }
        var seenEdits = Set(out.edits.map(\.id))
        for item in older.edits where seenEdits.insert(item.id).inserted {
            out.edits.append(item)
        }
        return out
    }

    static func mergeMasterWriteState(newer: KMMasterWriteState, older: KMMasterWriteState) -> KMMasterWriteState {
        var out = newer
        var seenBalances = Set(out.balanceEntries.map(\.id))
        for item in older.balanceEntries where seenBalances.insert(item.id).inserted {
            out.balanceEntries.append(item)
        }
        var seenAudits = Set(out.scheduleAudits.map(\.operationId))
        for item in older.scheduleAudits where seenAudits.insert(item.operationId).inserted {
            out.scheduleAudits.append(item)
        }
        var seenCatchUps = Set(out.catchUps.map(\.id))
        for item in older.catchUps where seenCatchUps.insert(item.id).inserted {
            out.catchUps.append(item)
        }
        var seenMF = Set(out.moneyForward.map(\.id))
        for item in older.moneyForward where seenMF.insert(item.id).inserted {
            out.moneyForward.append(item)
        }
        for (k, v) in older.moneyForwardRules.categories where out.moneyForwardRules.categories[k] == nil {
            out.moneyForwardRules.categories[k] = v
        }
        for (k, v) in older.moneyForwardRules.accounts where out.moneyForwardRules.accounts[k] == nil {
            out.moneyForwardRules.accounts[k] = v
        }
        return out
    }
}


#if DEBUG
// Keep the merge implementation private; these forward the synthetic regression fixtures unchanged.
extension KMSwiftDataStore {
    static func mergeReceiptDomainForTesting(_ winner: KMReceipt, _ loser: KMReceipt) -> KMReceipt {
        mergeReceiptDomain(winner, loser)
    }

    static func mergePayrollDomainForTesting(_ winner: KMPayrollRecord, _ loser: KMPayrollRecord) -> KMPayrollRecord {
        mergePayrollDomain(winner, loser)
    }

    static func mergeArtifactDuplicateForTesting(winner: SDArtifact, loser: SDArtifact) {
        mergeArtifactDuplicate(winner: winner, loser: loser)
    }
}
#endif

// MARK: - Observed On-Disk Snapshot & Row Fingerprinting

extension KMSwiftDataStore {
    enum ObservedCollectionKind: Hashable, CaseIterable {
        case accounts
        case groups
        case categories
        case payees
        case transactions
        case receipts
        case receiptDrafts
        case imports
        case statements
        case runs
        case resolutions
        case suspected
        case recurring
        case payroll
        case rules
        case ruleOverrides
        case singletons
        case artifacts
        case deviceSettings
        case provenance
    }

    struct ObservedMetaContent: Equatable {
        let recordId: String
        let budgetId: String
        let revision: Int
        let revisionToken: String
        let schemaVersion: Int
        let legacyProfileId: String?
        let updatedAtBitPattern: UInt64
    }

    /// Canonical encoder for `PersistentIdentifier` so row identity comparisons remain stable
    /// across reopened `ModelContainer` instances on the same SQLite store (comparing store UUID,
    /// entity name, and primary key rather than coordinator-scoped `NSManagedObjectID` pointers).
    private static let persistentIdEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static func stableRowId(_ id: PersistentIdentifier) -> Data {
        if let encoded = try? persistentIdEncoder.encode(id) {
            return encoded
        }
        return Data(String(describing: id).utf8)
    }

    struct ObservedMetaFingerprint: Hashable {
        let stableId: Data
        let recordId: String
        let budgetId: String
        let revision: Int
        let revisionToken: String
        let schemaVersion: Int
        let legacyProfileId: String?
        let updatedAtBitPattern: UInt64
    }

    struct ObservedRowFingerprint: Hashable {
        let stableId: Data
        let contentDigest: Data
    }

    struct ObservedCollectionState: Equatable {
        var rowsByKey: [String: Set<ObservedRowFingerprint>]
        var totalRowCount: Int
    }

    struct ObservedStoreSnapshot {
        var metaRows: Set<ObservedMetaFingerprint>
        var winnerRevision: Int
        var winnerRevisionToken: String
        var hadDuplicateRows: Bool
        var collections: [ObservedCollectionKind: ObservedCollectionState]
    }

    struct FingerprintHasher {
        private var hasher = SHA256()

        mutating func update(_ string: String) {
            update(Data(string.utf8))
        }

        mutating func update(_ optionalString: String?) {
            if let value = optionalString {
                update(true)
                update(value)
            } else {
                update(false)
            }
        }

        mutating func update(_ int: Int) {
            var le = Int64(int).littleEndian
            withUnsafeBytes(of: &le) { hasher.update(bufferPointer: $0) }
        }

        mutating func update(_ bool: Bool) {
            var byte: UInt8 = bool ? 1 : 0
            withUnsafeBytes(of: &byte) { hasher.update(bufferPointer: $0) }
        }

        mutating func update(_ optionalBool: Bool?) {
            if let value = optionalBool {
                update(true)
                update(value)
            } else {
                update(false)
            }
        }

        mutating func update(_ date: Date) {
            var bits = date.timeIntervalSinceReferenceDate.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { hasher.update(bufferPointer: $0) }
        }

        mutating func update(_ optionalDate: Date?) {
            if let value = optionalDate {
                update(true)
                update(value)
            } else {
                update(false)
            }
        }

        mutating func update(_ data: Data) {
            update(data.count)
            hasher.update(data: data)
        }

        mutating func update(_ optionalData: Data?) {
            if let value = optionalData {
                update(true)
                update(value)
            } else {
                update(false)
            }
        }

        mutating func finalize() -> Data {
            Data(hasher.finalize())
        }
    }

    private static func makeObservedCollection<Model: PersistentModel>(
        groups: [[Model]],
        key: (Model) -> String,
        fingerprint: (Model) -> ObservedRowFingerprint
    ) -> ObservedCollectionState {
        var rowsByKey: [String: Set<ObservedRowFingerprint>] = [:]
        rowsByKey.reserveCapacity(groups.count)
        var totalRowCount = 0
        for group in groups {
            totalRowCount += group.count
            for row in group {
                rowsByKey[key(row), default: []].insert(fingerprint(row))
            }
        }
        return ObservedCollectionState(rowsByKey: rowsByKey, totalRowCount: totalRowCount)
    }

    private static func makeObservedCollection<Model: PersistentModel>(
        rows: [Model],
        key: (Model) -> String,
        fingerprint: (Model) -> ObservedRowFingerprint
    ) -> ObservedCollectionState {
        var rowsByKey: [String: Set<ObservedRowFingerprint>] = [:]
        rowsByKey.reserveCapacity(rows.count)
        for row in rows {
            rowsByKey[key(row), default: []].insert(fingerprint(row))
        }
        return ObservedCollectionState(rowsByKey: rowsByKey, totalRowCount: rows.count)
    }

    private static func metaContent(_ row: SDHouseholdMeta) -> ObservedMetaContent {
        ObservedMetaContent(
            recordId: row.recordId,
            budgetId: row.budgetId,
            revision: row.revision,
            revisionToken: row.revisionToken,
            schemaVersion: row.schemaVersion,
            legacyProfileId: row.legacyProfileId,
            updatedAtBitPattern: row.updatedAt.timeIntervalSinceReferenceDate.bitPattern
        )
    }

    private static func fingerprint(meta row: SDHouseholdMeta) -> ObservedMetaFingerprint {
        ObservedMetaFingerprint(
            stableId: Self.stableRowId(row.persistentModelID),
            recordId: row.recordId,
            budgetId: row.budgetId,
            revision: row.revision,
            revisionToken: row.revisionToken,
            schemaVersion: row.schemaVersion,
            legacyProfileId: row.legacyProfileId,
            updatedAtBitPattern: row.updatedAt.timeIntervalSinceReferenceDate.bitPattern
        )
    }

    private static func fingerprint(account row: SDAccount) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.name)
        h.update(row.closed)
        h.update(row.accountTypeRaw)
        h.update(row.balanceYen)
        h.update(row.statementProviderRaw)
        h.update(row.offbudget)
        h.update(row.domainUpdatedAt)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(categoryGroup row: SDCategoryGroup) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.name)
        h.update(row.isIncome)
        h.update(row.hidden)
        h.update(row.categoryIdsJSON)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(category row: SDCategory) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.name)
        h.update(row.isIncome)
        h.update(row.hidden)
        h.update(row.groupName)
        h.update(row.groupId)
        h.update(row.toneRaw)
        h.update(row.usageCount)
        h.update(row.domainUpdatedAt)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(payee row: SDPayee) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.name)
        h.update(row.transferAccountId)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(transaction row: SDTransaction) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.date)
        h.update(row.amountYen)
        h.update(row.kindRaw)
        h.update(row.payeeName)
        h.update(row.categoryName)
        h.update(row.accountId)
        h.update(row.cleared)
        h.update(row.excludedFromSpending)
        h.update(row.categoryId)
        h.update(row.memo)
        h.update(row.importedId)
        h.update(row.isSplit)
        h.update(row.transferAccountId)
        h.update(row.transferId)
        h.update(row.splitsJSON)
        h.update(row.reconciled)
        h.update(row.payeeId)
        h.update(row.domainUpdatedAt)
        h.update(row.updatedAt)
        h.update(row.deletedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(receipt row: SDReceipt) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.createdAt)
        h.update(row.updatedAt)
        h.update(row.registrationStatusRaw)
        h.update(row.actualTransactionId)
        h.update(row.imageBlobId)
        h.update(row.payloadJSON)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(receiptDraft row: SDReceiptDraft) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.kindRaw)
        h.update(row.updatedAt)
        h.update(row.payloadJSON)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(statementImport row: SDStatementImport) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.kindRaw)
        h.update(row.providerRaw)
        h.update(row.updatedAt)
        h.update(row.payloadJSON)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(statementTransaction row: SDStatementTransaction) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.importId)
        h.update(row.providerRaw)
        h.update(row.usedDate)
        h.update(row.amountYen)
        h.update(row.merchant)
        h.update(row.payloadJSON)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(reconciliationRun row: SDReconciliationRun) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.createdAt)
        h.update(row.completedAt)
        h.update(row.payloadJSON)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(reconciliationResolution row: SDReconciliationResolution) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.runId)
        h.update(row.statementId)
        h.update(row.statusRaw)
        h.update(row.createdAt)
        h.update(row.updatedAt)
        h.update(row.payloadJSON)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(suspected row: SDSuspectedStatement) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.statementId)
        h.update(row.markedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(recurring row: SDRecurringTransaction) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.name)
        h.update(row.kindRaw)
        h.update(row.amountYen)
        h.update(row.categoryId)
        h.update(row.accountId)
        h.update(row.payloadJSON)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(payroll row: SDPayrollRecord) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.actualTransactionId)
        h.update(row.statusRaw)
        h.update(row.createdAt)
        h.update(row.updatedAt)
        h.update(row.payloadJSON)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(rule row: SDCategoryLearningRule) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.targetTypeRaw)
        h.update(row.normalizedName)
        h.update(row.categoryId)
        h.update(row.payloadJSON)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(ruleOverride row: SDCategoryRuleOverride) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ordinal)
        h.update(row.targetTypeRaw)
        h.update(row.normalizedName)
        h.update(row.payloadJSON)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(singleton row: SDSingletonState) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.key)
        h.update(row.payloadJSON)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(artifact row: SDArtifact) -> ObservedRowFingerprint {
        // Hash metadata + sha256 rather than faulting @Attribute(.externalStorage) payload bytes on every check.
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.ownerKind)
        h.update(row.ownerId)
        h.update(row.contentType)
        h.update(row.createdAt)
        h.update(row.metadataJSON)
        h.update(row.sha256)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(deviceSettings row: SDLocalDeviceSettings) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.themeRaw)
        h.update(row.receiptMaskingEnabled)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func fingerprint(provenance row: SDProvenance) -> ObservedRowFingerprint {
        var h = FingerprintHasher()
        h.update(row.recordId)
        h.update(row.sha256)
        h.update(row.updatedAt)
        return ObservedRowFingerprint(stableId: Self.stableRowId(row.persistentModelID), contentDigest: h.finalize())
    }

    private static func hasUnobservedCollectionDrift(
        in context: ModelContext,
        observed: ObservedStoreSnapshot,
        excluding touched: Set<ObservedCollectionKind>
    ) throws -> Bool {
        func collectionMatches<Model: PersistentModel>(
            _ kind: ObservedCollectionKind,
            _ type: Model.Type,
            key: (Model) -> String,
            fingerprint: (Model) -> ObservedRowFingerprint
        ) throws -> Bool {
            let expected = observed.collections[kind]
            let expectedCount = expected?.totalRowCount ?? 0
            let expectedByKey = expected?.rowsByKey ?? [:]
            let rows = try context.fetch(FetchDescriptor<Model>())
            guard rows.count == expectedCount else { return false }
            if rows.isEmpty {
                return expectedByKey.isEmpty
            }
            return try !verifyObservedRows(
                existingRows: rows,
                touchedKeys: [],
                expectedByKey: expectedByKey,
                modelKey: key,
                modelFingerprint: fingerprint
            )
        }

        for kind in ObservedCollectionKind.allCases where !touched.contains(kind) {
            let matches: Bool
            switch kind {
            case .accounts:
                matches = try collectionMatches(kind, SDAccount.self, key: \.recordId, fingerprint: Self.fingerprint(account:))
            case .groups:
                matches = try collectionMatches(kind, SDCategoryGroup.self, key: \.recordId, fingerprint: Self.fingerprint(categoryGroup:))
            case .categories:
                matches = try collectionMatches(kind, SDCategory.self, key: \.recordId, fingerprint: Self.fingerprint(category:))
            case .payees:
                matches = try collectionMatches(kind, SDPayee.self, key: \.recordId, fingerprint: Self.fingerprint(payee:))
            case .transactions:
                matches = try collectionMatches(kind, SDTransaction.self, key: \.recordId, fingerprint: Self.fingerprint(transaction:))
            case .receipts:
                matches = try collectionMatches(kind, SDReceipt.self, key: \.recordId, fingerprint: Self.fingerprint(receipt:))
            case .receiptDrafts:
                matches = try collectionMatches(kind, SDReceiptDraft.self, key: \.recordId, fingerprint: Self.fingerprint(receiptDraft:))
            case .imports:
                matches = try collectionMatches(kind, SDStatementImport.self, key: \.recordId, fingerprint: Self.fingerprint(statementImport:))
            case .statements:
                matches = try collectionMatches(kind, SDStatementTransaction.self, key: \.recordId, fingerprint: Self.fingerprint(statementTransaction:))
            case .runs:
                matches = try collectionMatches(kind, SDReconciliationRun.self, key: \.recordId, fingerprint: Self.fingerprint(reconciliationRun:))
            case .resolutions:
                matches = try collectionMatches(kind, SDReconciliationResolution.self, key: \.recordId, fingerprint: Self.fingerprint(reconciliationResolution:))
            case .suspected:
                matches = try collectionMatches(kind, SDSuspectedStatement.self, key: \.statementId, fingerprint: Self.fingerprint(suspected:))
            case .recurring:
                matches = try collectionMatches(kind, SDRecurringTransaction.self, key: \.recordId, fingerprint: Self.fingerprint(recurring:))
            case .payroll:
                matches = try collectionMatches(kind, SDPayrollRecord.self, key: \.recordId, fingerprint: Self.fingerprint(payroll:))
            case .rules:
                matches = try collectionMatches(kind, SDCategoryLearningRule.self, key: \.recordId, fingerprint: Self.fingerprint(rule:))
            case .ruleOverrides:
                matches = try collectionMatches(kind, SDCategoryRuleOverride.self, key: \.recordId, fingerprint: Self.fingerprint(ruleOverride:))
            case .singletons:
                matches = try collectionMatches(kind, SDSingletonState.self, key: \.key, fingerprint: Self.fingerprint(singleton:))
            case .artifacts:
                matches = try collectionMatches(kind, SDArtifact.self, key: \.recordId, fingerprint: Self.fingerprint(artifact:))
            case .deviceSettings:
                matches = try collectionMatches(kind, SDLocalDeviceSettings.self, key: { _ in "device" }, fingerprint: Self.fingerprint(deviceSettings:))
            case .provenance:
                matches = try collectionMatches(kind, SDProvenance.self, key: \.recordId, fingerprint: Self.fingerprint(provenance:))
            }
            if !matches {
                return true
            }
        }
        return false
    }

    private static func patchObservedCollection<Model>(
        previous: ObservedCollectionState?,
        rows: [Model],
        touchedKeys: Set<String>,
        expectedDigests: [String: Data?],
        key: (Model) -> String,
        fingerprint: (Model) -> ObservedRowFingerprint
    ) -> ObservedCollectionState? {
        var state = previous ?? ObservedCollectionState(rowsByKey: [:], totalRowCount: 0)

        var fetchedByKey: [String: Set<ObservedRowFingerprint>] = [:]
        fetchedByKey.reserveCapacity(rows.count)
        for row in rows {
            let rowKey = key(row)
            let fp = fingerprint(row)
            guard fetchedByKey[rowKey, default: []].insert(fp).inserted else {
                return nil
            }
        }

        // Verify untouched keys match the previously observed snapshot exactly
        // (no unexpected insertions, deletions, in-place edits, soft-deletes, or duplicates).
        let expectedUntouchedKeys = Set(state.rowsByKey.keys).subtracting(touchedKeys)
        let actualUntouchedKeys = Set(fetchedByKey.keys).subtracting(touchedKeys)
        guard actualUntouchedKeys == expectedUntouchedKeys else {
            return nil
        }
        for untouchedKey in expectedUntouchedKeys {
            guard fetchedByKey[untouchedKey] == state.rowsByKey[untouchedKey] else {
                return nil
            }
        }

        // Verify touched keys match the exact row presence and content digest written by this commit.
        guard expectedDigests.count == touchedKeys.count else {
            return nil
        }
        for touchedKey in touchedKeys {
            let newRows = fetchedByKey[touchedKey] ?? []
            guard let expectedDigestBox = expectedDigests[touchedKey] else {
                return nil
            }
            if let expectedDigest = expectedDigestBox {
                guard newRows.count == 1,
                      let onlyRow = newRows.first,
                      onlyRow.contentDigest == expectedDigest else {
                    return nil
                }
            } else {
                guard newRows.isEmpty else {
                    return nil
                }
            }
            let oldCount = state.rowsByKey[touchedKey]?.count ?? 0
            if newRows.isEmpty {
                state.rowsByKey.removeValue(forKey: touchedKey)
            } else {
                state.rowsByKey[touchedKey] = newRows
            }
            state.totalRowCount += newRows.count - oldCount
        }

        guard state.totalRowCount == rows.count else {
            return nil
        }
        return state
    }

    private static func touchedKeys<Element>(for delta: CollectionDelta<Element>) -> Set<String> {
        var keys = delta.deletions
        for item in delta.upserts {
            keys.insert(item.key)
        }
        return keys
    }

    private static func touchedSingletonKeys(for delta: KMStoreDelta) -> Set<String> {
        var keys: Set<String> = []
        if delta.serviceState != nil { keys.insert("service-state") }
        if delta.ledgerWriteState != nil { keys.insert("ledger-writes") }
        if delta.masterWriteState != nil { keys.insert("master-writes") }
        if delta.settings != nil { keys.insert("settings") }
        if delta.monthlySettings != nil { keys.insert("monthly-settings") }
        if delta.nativeBudgets != nil { keys.insert("native-budgets") }
        return keys
    }

    private static func refreshObservedSnapshot(
        _ previous: ObservedStoreSnapshot,
        in context: ModelContext,
        touchedCollections: Set<ObservedCollectionKind>,
        delta: KMStoreDelta,
        touchedArtifactKeys: Set<String>,
        expectedDigestsByCollection: [ObservedCollectionKind: [String: Data?]],
        expectedMeta: ObservedMetaContent,
        metaUpdated: Bool,
        newRevision: Int,
        newRevisionToken: String
    ) throws -> ObservedStoreSnapshot? {
        var updated = previous
        let metas = try context.fetch(FetchDescriptor<SDHouseholdMeta>())
        guard metas.count == 1,
              let meta = metas.first,
              meta.revision == newRevision,
              meta.revisionToken == newRevisionToken,
              Self.metaContent(meta) == expectedMeta else {
            return nil
        }
        let metaFingerprints = Set(metas.map(Self.fingerprint(meta:)))
        if !metaUpdated && metaFingerprints != previous.metaRows {
            return nil
        }
        updated.metaRows = metaFingerprints
        updated.winnerRevision = newRevision
        updated.winnerRevisionToken = newRevisionToken
        updated.hadDuplicateRows = false

        for kind in touchedCollections {
            let expectedDigests = expectedDigestsByCollection[kind] ?? [:]
            let patched: ObservedCollectionState?
            switch kind {
            case .accounts:
                let rows = try context.fetch(FetchDescriptor<SDAccount>())
                patched = Self.patchObservedCollection(previous: previous.collections[.accounts], rows: rows, touchedKeys: Self.touchedKeys(for: delta.accounts), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(account:))
            case .groups:
                let rows = try context.fetch(FetchDescriptor<SDCategoryGroup>())
                patched = Self.patchObservedCollection(previous: previous.collections[.groups], rows: rows, touchedKeys: Self.touchedKeys(for: delta.groups), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(categoryGroup:))
            case .categories:
                let rows = try context.fetch(FetchDescriptor<SDCategory>())
                patched = Self.patchObservedCollection(previous: previous.collections[.categories], rows: rows, touchedKeys: Self.touchedKeys(for: delta.categories), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(category:))
            case .payees:
                let rows = try context.fetch(FetchDescriptor<SDPayee>())
                patched = Self.patchObservedCollection(previous: previous.collections[.payees], rows: rows, touchedKeys: Self.touchedKeys(for: delta.payees), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(payee:))
            case .transactions:
                let rows = try context.fetch(FetchDescriptor<SDTransaction>())
                patched = Self.patchObservedCollection(previous: previous.collections[.transactions], rows: rows, touchedKeys: Self.touchedKeys(for: delta.transactions), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(transaction:))
            case .receipts:
                let rows = try context.fetch(FetchDescriptor<SDReceipt>())
                patched = Self.patchObservedCollection(previous: previous.collections[.receipts], rows: rows, touchedKeys: Self.touchedKeys(for: delta.receipts), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(receipt:))
            case .receiptDrafts:
                let rows = try context.fetch(FetchDescriptor<SDReceiptDraft>())
                patched = Self.patchObservedCollection(previous: previous.collections[.receiptDrafts], rows: rows, touchedKeys: Self.touchedKeys(for: delta.receiptDrafts), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(receiptDraft:))
            case .imports:
                let rows = try context.fetch(FetchDescriptor<SDStatementImport>())
                patched = Self.patchObservedCollection(previous: previous.collections[.imports], rows: rows, touchedKeys: Self.touchedKeys(for: delta.imports), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(statementImport:))
            case .statements:
                let rows = try context.fetch(FetchDescriptor<SDStatementTransaction>())
                patched = Self.patchObservedCollection(previous: previous.collections[.statements], rows: rows, touchedKeys: Self.touchedKeys(for: delta.statements), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(statementTransaction:))
            case .runs:
                let rows = try context.fetch(FetchDescriptor<SDReconciliationRun>())
                patched = Self.patchObservedCollection(previous: previous.collections[.runs], rows: rows, touchedKeys: Self.touchedKeys(for: delta.runs), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(reconciliationRun:))
            case .resolutions:
                let rows = try context.fetch(FetchDescriptor<SDReconciliationResolution>())
                patched = Self.patchObservedCollection(previous: previous.collections[.resolutions], rows: rows, touchedKeys: Self.touchedKeys(for: delta.resolutions), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(reconciliationResolution:))
            case .suspected:
                let rows = try context.fetch(FetchDescriptor<SDSuspectedStatement>())
                patched = Self.patchObservedCollection(previous: previous.collections[.suspected], rows: rows, touchedKeys: Self.touchedKeys(for: delta.suspected), expectedDigests: expectedDigests, key: { $0.statementId }, fingerprint: Self.fingerprint(suspected:))
            case .recurring:
                let rows = try context.fetch(FetchDescriptor<SDRecurringTransaction>())
                patched = Self.patchObservedCollection(previous: previous.collections[.recurring], rows: rows, touchedKeys: Self.touchedKeys(for: delta.recurring), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(recurring:))
            case .payroll:
                let rows = try context.fetch(FetchDescriptor<SDPayrollRecord>())
                patched = Self.patchObservedCollection(previous: previous.collections[.payroll], rows: rows, touchedKeys: Self.touchedKeys(for: delta.payroll), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(payroll:))
            case .rules:
                let rows = try context.fetch(FetchDescriptor<SDCategoryLearningRule>())
                patched = Self.patchObservedCollection(previous: previous.collections[.rules], rows: rows, touchedKeys: Self.touchedKeys(for: delta.rules), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(rule:))
            case .ruleOverrides:
                let rows = try context.fetch(FetchDescriptor<SDCategoryRuleOverride>())
                patched = Self.patchObservedCollection(previous: previous.collections[.ruleOverrides], rows: rows, touchedKeys: Self.touchedKeys(for: delta.ruleOverrides), expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(ruleOverride:))
            case .singletons:
                let rows = try context.fetch(FetchDescriptor<SDSingletonState>())
                patched = Self.patchObservedCollection(previous: previous.collections[.singletons], rows: rows, touchedKeys: Self.touchedSingletonKeys(for: delta), expectedDigests: expectedDigests, key: { $0.key }, fingerprint: Self.fingerprint(singleton:))
            case .artifacts:
                let rows = try context.fetch(FetchDescriptor<SDArtifact>())
                patched = Self.patchObservedCollection(previous: previous.collections[.artifacts], rows: rows, touchedKeys: touchedArtifactKeys, expectedDigests: expectedDigests, key: { $0.recordId }, fingerprint: Self.fingerprint(artifact:))
            case .deviceSettings:
                let rows = try context.fetch(FetchDescriptor<SDLocalDeviceSettings>())
                let keys: Set<String> = delta.deviceSettings != nil ? ["device"] : []
                patched = Self.patchObservedCollection(previous: previous.collections[.deviceSettings], rows: rows, touchedKeys: keys, expectedDigests: expectedDigests, key: { _ in "device" }, fingerprint: Self.fingerprint(deviceSettings:))
            case .provenance:
                return nil
            }
            guard let patched else {
                return nil
            }
            updated.collections[kind] = patched
        }
        if try Self.hasUnobservedCollectionDrift(
            in: context,
            observed: previous,
            excluding: touchedCollections
        ) {
            return nil
        }
        return updated
    }
}
