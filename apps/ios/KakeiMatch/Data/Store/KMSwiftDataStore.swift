import CryptoKit
import Foundation
import SwiftData

/// SwiftData-backed household repository store conforming to `KMHouseholdBackupStore`.
/// Uses a single multi-configuration `ModelContainer` separating synced household data (`household-sync.store`)
/// from device-local data (`household-local.store`, always `cloudKitDatabase: .none`), routes all
/// `ModelConfiguration` creation exclusively through `KMCloudKitGate`, and persists via diff-based upsert
/// inside a single atomic `ModelContext` transaction.
@MainActor final class KMSwiftDataStore: KMHouseholdBackupStore {
    let baseDirectory: URL
    private var cloudKitPolicy: KMCloudKitPolicy
    private let queue = KMSerialQueue()

    private(set) var storageState: KMStorageState
    private(set) var syncCloudKitDecision: KMCloudKitDatabaseDecision

    private var activeStoreId: UUID
    private var container: ModelContainer
    private var cachedStore: KMInMemoryStore?
    private var cachedRevision: Int?
    private var cachedRevisionToken: String?
    private var cachedHadDuplicateRows = false
    private var cachedReconciledSourceIds: (storeId: UUID, sourceIds: KMReconciledSourceIds?)?
    private var cachedReconciledImpact: (storeId: UUID, revision: Int, impact: KMReconciledImportImpact?)?

    /// Internal failure-injection hook invoked inside `withTransactionContext` immediately before `context.save()`.
    var beforeCommitSaveForTesting: (@MainActor () throws -> Void)?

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

        let readContext = ModelContext(container)
        let readResult = try Self.readSnapshotState(in: readContext)
        self.cachedStore = readResult.snapshot.toInMemoryStore()
        self.cachedRevision = readResult.snapshot.revision
        self.cachedRevisionToken = readResult.revisionToken
        self.cachedHadDuplicateRows = readResult.hadDuplicateRows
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

    private static func withTransactionContext<T>(
        in container: ModelContainer,
        beforeSave: (@MainActor () throws -> Void)? = nil,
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
                try context.save()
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
        let context = ModelContext(container)
        return try readSnapshot(in: context)
    }

    /// Non-destructive additive merge used when enabling iCloud sync on a device whose target
    /// CloudKit-backed store may already contain records added by another device.
    /// Upserts local `household-sync` records by stable `recordId`/`key` WITHOUT deleting any
    /// records that exist only in `targetStoreDirectory` (and is idempotent on re-execution).
    static func mergeSyncRecords(
        from sourceStoreDirectory: URL,
        into targetStoreDirectory: URL,
        legacyProfileId: UUID? = nil,
        now: Date = Date()
    ) throws {
        let sourceSnapshot = try readStagingSnapshot(from: sourceStoreDirectory)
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
                in: context,
                now: now
            )
        }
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
        mergeDuplicate: ((Model, Model) throws -> Void)? = nil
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
            for loser in sorted.dropFirst() {
                try mergeDuplicate?(winner, loser)
                if case .preserveAll = deletionPolicy {
                    // Never delete during additive merge.
                } else {
                    context.delete(loser)
                }
            }
            existingByKey[key] = winner
        }
        return existingByKey
    }

    private static func syncCollection<Model: PersistentModel, Target>(
        in context: ModelContext,
        targets: [Target],
        deletionPolicy: CollectionDeletionPolicy,
        modelKey: (Model) -> String,
        targetKey: (Target) -> String,
        modelUpdatedAt: (Model) -> Date,
        isPreferred: ((Model, Model) -> Bool)? = nil,
        mergeDuplicate: ((Model, Model) throws -> Void)? = nil,
        makeModel: (Target) throws -> Model,
        updateIfChanged: (Model, Target) throws -> Void
    ) throws {
        let existingRows = try context.fetch(FetchDescriptor<Model>())
        var existingByKey = try resolveDuplicates(
            existingRows,
            in: context,
            deletionPolicy: deletionPolicy,
            modelKey: modelKey,
            isPreferred: { lhs, rhs in
                isPreferred?(lhs, rhs) ?? (modelUpdatedAt(lhs) > modelUpdatedAt(rhs))
            },
            mergeDuplicate: mergeDuplicate
        )

        var seenTargetKeys = Set<String>()
        seenTargetKeys.reserveCapacity(targets.count)

        for target in targets {
            let key = targetKey(target)
            guard seenTargetKeys.insert(key).inserted else { continue }
            if let existing = existingByKey.removeValue(forKey: key) {
                try updateIfChanged(existing, target)
            } else {
                context.insert(try makeModel(target))
            }
        }

        switch deletionPolicy {
        case .removeUnlisted:
            for removed in existingByKey.values {
                context.delete(removed)
            }
        case .removeExplicit(let explicitKeys):
            for (key, removed) in existingByKey where explicitKeys.contains(key) {
                context.delete(removed)
            }
        case .preserveAll:
            break
        }
    }

    /// Applies ONLY records that actually changed (`delta.upserts` and `delta.deletions`).
    /// Never touches untouched records (preventing rollback of remote edits or resurrection of remote deletions).
    /// Rejects updating a record that existed in the caller's baseline (`!isNew`) but is missing on disk.
    private static func syncDeltaCollection<Model: PersistentModel, Element>(
        in context: ModelContext,
        delta: CollectionDelta<Element>,
        modelKey: (Model) -> String,
        modelUpdatedAt: (Model) -> Date,
        isPreferred: ((Model, Model) -> Bool)? = nil,
        mergeDuplicate: ((Model, Model) throws -> Void)? = nil,
        makeModel: (CollectionDelta<Element>.Item) throws -> Model,
        updateIfChanged: (Model, CollectionDelta<Element>.Item) throws -> Void
    ) throws {
        guard !delta.isEmpty else { return }
        let existingRows = try context.fetch(FetchDescriptor<Model>())
        var existingByKey = try resolveDuplicates(
            existingRows,
            in: context,
            deletionPolicy: .removeExplicit(delta.deletions),
            modelKey: modelKey,
            isPreferred: { lhs, rhs in
                isPreferred?(lhs, rhs) ?? (modelUpdatedAt(lhs) > modelUpdatedAt(rhs))
            },
            mergeDuplicate: mergeDuplicate
        )

        for item in delta.upserts {
            if let existing = existingByKey.removeValue(forKey: item.key) {
                try updateIfChanged(existing, item)
            } else if item.isNew {
                context.insert(try makeModel(item))
            } else {
                // Record existed in local baseline but was deleted by another device; refuse to resurrect it.
                throw KMDataError.staleRevision
            }
        }

        for deletedKey in delta.deletions {
            if let removed = existingByKey.removeValue(forKey: deletedKey) {
                context.delete(removed)
            }
        }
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
            modelKey: \.recordId,
            targetKey: { _ in "device" },
            modelUpdatedAt: \.updatedAt,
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
        now: Date
    ) throws {
        let encoder = KMJSON.encoder()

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
            makeModel: { index, account in
                SDAccount(
                    recordId: account.id,
                    ordinal: index,
                    name: account.name,
                    closed: account.closed,
                    accountTypeRaw: account.accountType.rawValue,
                    balanceYen: account.balanceYen,
                    statementProviderRaw: account.statementProvider?.rawValue,
                    offbudget: account.offbudget,
                    updatedAt: now
                )
            },
            updateIfChanged: { row, entry in
                let (index, account) = entry
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.name, to: account.name) || changed
                changed = assignIfChanged(&row.closed, to: account.closed) || changed
                changed = assignIfChanged(&row.accountTypeRaw, to: account.accountType.rawValue) || changed
                changed = assignIfChanged(&row.balanceYen, to: account.balanceYen) || changed
                changed = assignIfChanged(&row.statementProviderRaw, to: account.statementProvider?.rawValue) || changed
                changed = assignIfChanged(&row.offbudget, to: account.offbudget) || changed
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
            makeModel: { index, group in
                SDCategoryGroup(
                    recordId: group.id,
                    ordinal: index,
                    name: group.name,
                    isIncome: group.isIncome,
                    hidden: group.hidden,
                    categoryIdsJSON: try encoder.encode(group.categoryIds),
                    updatedAt: now
                )
            },
            updateIfChanged: { row, entry in
                let (index, group) = entry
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
            makeModel: { index, category in
                SDCategory(
                    recordId: category.id,
                    ordinal: index,
                    name: category.name,
                    isIncome: category.isIncome,
                    hidden: category.hidden,
                    groupName: category.groupName,
                    groupId: category.groupId,
                    toneRaw: category.tone?.rawValue,
                    usageCount: category.usageCount,
                    updatedAt: now
                )
            },
            updateIfChanged: { row, entry in
                let (index, category) = entry
                var changed = false
                changed = assignIfChanged(&row.ordinal, to: index) || changed
                changed = assignIfChanged(&row.name, to: category.name) || changed
                changed = assignIfChanged(&row.isIncome, to: category.isIncome) || changed
                changed = assignIfChanged(&row.hidden, to: category.hidden) || changed
                changed = assignIfChanged(&row.groupName, to: category.groupName) || changed
                changed = assignIfChanged(&row.groupId, to: category.groupId) || changed
                changed = assignIfChanged(&row.toneRaw, to: category.tone?.rawValue) || changed
                changed = assignIfChanged(&row.usageCount, to: category.usageCount) || changed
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
            makeModel: { index, payee in
                SDPayee(
                    recordId: payee.id,
                    ordinal: index,
                    name: payee.name,
                    transferAccountId: payee.transferAccountId,
                    updatedAt: now
                )
            },
            updateIfChanged: { row, entry in
                let (index, payee) = entry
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
            makeModel: { index, tx in
                let splitsJSON = try tx.splits.map { try encoder.encode($0) }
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
                    updatedAt: now,
                    deletedAt: nil
                )
            },
            updateIfChanged: { row, entry in
                let (index, tx) = entry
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
                changed = assignIfChanged(&row.deletedAt, to: nil) || changed
                if changed { row.updatedAt = now }
            }
        )

        // 7. SDReceipt
        try syncCollection(
            in: context,
            targets: Array(snapshot.receipts.enumerated()),
            deletionPolicy: policy(for: deletionScope, explicit: \.receipts),
            modelKey: \.recordId,
            targetKey: { $0.element.id },
            modelUpdatedAt: \.updatedAt,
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
            makeModel: { index, stmt in
                SDStatementTransaction(
                    recordId: stmt.id,
                    ordinal: index,
                    importId: stmt.importId,
                    providerRaw: stmt.provider.rawValue,
                    usedDate: stmt.usedDate.rawValue,
                    amountYen: stmt.amountYen,
                    merchant: stmt.merchant,
                    payloadJSON: try encoder.encode(stmt),
                    updatedAt: now
                )
            },
            updateIfChanged: { row, entry in
                let (index, stmt) = entry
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
            makeModel: { index, run in
                SDReconciliationRun(
                    recordId: run.runId,
                    ordinal: index,
                    createdAt: run.createdAt,
                    completedAt: run.completedAt,
                    payloadJSON: try encoder.encode(run)
                )
            },
            updateIfChanged: { row, entry in
                let (index, run) = entry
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
            modelKey: \.recordId,
            targetKey: { $0.element.statementId },
            modelUpdatedAt: \.markedAt,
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
            makeModel: { index, rec in
                SDRecurringTransaction(
                    recordId: rec.id,
                    ordinal: index,
                    name: rec.name,
                    kindRaw: rec.kind.rawValue,
                    amountYen: rec.amountYen,
                    categoryId: rec.categoryId,
                    accountId: rec.accountId,
                    payloadJSON: try encoder.encode(rec),
                    updatedAt: now
                )
            },
            updateIfChanged: { row, entry in
                let (index, rec) = entry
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
            makeModel: { index, rule in
                SDCategoryLearningRule(
                    recordId: rule.id,
                    ordinal: index,
                    targetTypeRaw: rule.targetType.rawValue,
                    normalizedName: rule.normalizedName,
                    categoryId: rule.categoryId,
                    payloadJSON: try encoder.encode(rule),
                    updatedAt: now
                )
            },
            updateIfChanged: { row, entry in
                let (index, rule) = entry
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
            makeModel: { index, override in
                SDCategoryRuleOverride(
                    recordId: "\(override.targetType.rawValue):\(override.normalizedName)",
                    ordinal: index,
                    targetTypeRaw: override.targetType.rawValue,
                    normalizedName: override.normalizedName,
                    payloadJSON: try encoder.encode(override),
                    updatedAt: now
                )
            },
            updateIfChanged: { row, entry in
                let (index, override) = entry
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
        let decoder = KMJSON.decoder()
        let singletons: [(String, Data)] = [
            ("service-state", try encoder.encode(snapshot.serviceState)),
            ("ledger-writes", try encoder.encode(snapshot.ledgerWriteState)),
            ("master-writes", try encoder.encode(snapshot.masterWriteState)),
            ("settings", try encoder.encode(snapshot.settings)),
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
            mergeDuplicate: { winner, loser in
                try Self.mergeSingletonRow(winner: winner, loser: loser, decoder: decoder, encoder: encoder)
            },
            makeModel: { key, payload in
                SDSingletonState(key: key, payloadJSON: payload, updatedAt: now)
            },
            updateIfChanged: { row, entry in
                if monotonicMetaRevision {
                    let merged = try Self.mergeSingletonPayload(
                        key: entry.0,
                        newer: row.payloadJSON,
                        older: entry.1,
                        decoder: decoder,
                        encoder: encoder
                    )
                    if assignIfChanged(&row.payloadJSON, to: merged) {
                        row.updatedAt = now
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
    }

    // MARK: - Snapshot Reading (Duplicate-Merging for CloudKit)

    private struct SnapshotReadResult {
        let snapshot: KMLegacySnapshot
        let revisionToken: String
        let hadDuplicateRows: Bool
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
            hadDuplicates: &hadDuplicates
        )
        var transactions: [KMTransaction] = []
        transactions.reserveCapacity(transactionGroups.count)
        for group in transactionGroups {
            let winnerRow = group[0]
            var effectiveDeletedAt = winnerRow.deletedAt
            var latestActiveUpdatedAt = winnerRow.deletedAt == nil ? winnerRow.updatedAt : Date.distantPast
            for loserRow in group.dropFirst() {
                if let deleted = loserRow.deletedAt {
                    if let cur = effectiveDeletedAt {
                        effectiveDeletedAt = max(cur, deleted)
                    } else if deleted >= latestActiveUpdatedAt {
                        effectiveDeletedAt = deleted
                    }
                } else {
                    latestActiveUpdatedAt = max(latestActiveUpdatedAt, loserRow.updatedAt)
                }
            }
            if let deleted = effectiveDeletedAt, deleted >= latestActiveUpdatedAt {
                continue
            }
            var merged = try Self.decodeTransaction(winnerRow, decoder: decoder)
            for loserRow in group.dropFirst() where loserRow.deletedAt == nil {
                merged = Self.mergeTransactionDomain(merged, try Self.decodeTransaction(loserRow, decoder: decoder))
            }
            transactions.append(merged)
        }

        let receiptGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDReceipt>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.completedAt > $1.completedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.markedAt > $1.markedAt },
            hadDuplicates: &hadDuplicates
        )
        let suspected = suspectedGroups.map { group in
            let maxMarkedAt = group.map(\.markedAt).max() ?? group[0].markedAt
            return KMSuspectedStatement(statementId: group[0].statementId, markedAt: maxMarkedAt)
        }

        let recurringGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDRecurringTransaction>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
        if let device = deviceRows.max(by: { $0.updatedAt < $1.updatedAt }) {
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
            let metadata = try decoder.decode(KMBackupManifest.Raw.self, from: row.metadataJSON)
            return KMBackupArtifact(metadata: metadata, data: row.payload)
        }

        let provenanceGroups = groupedDuplicates(
            try context.fetch(FetchDescriptor<SDProvenance>(sortBy: [SortDescriptor(\.recordId)])),
            key: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
        return SnapshotReadResult(
            snapshot: snapshot,
            revisionToken: topMeta.revisionToken,
            hadDuplicateRows: hadDuplicates
        )
    }

    // MARK: - Store Access & Serialization

    private func serialized<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        try await queue.run(operation)
    }

    private func discardCache() {
        cachedStore = nil
        cachedRevision = nil
        cachedRevisionToken = nil
        cachedHadDuplicateRows = false
        cachedReconciledSourceIds = nil
        cachedReconciledImpact = nil
    }

    private func ensureLoaded() throws -> (store: KMInMemoryStore, revision: Int, revisionToken: String) {
        if let store = cachedStore, let revision = cachedRevision, let token = cachedRevisionToken {
            return (store, revision, token)
        }
        let readContext = ModelContext(container)
        let readResult = try Self.readSnapshotState(in: readContext)
        let store = readResult.snapshot.toInMemoryStore()
        cachedStore = store
        cachedRevision = readResult.snapshot.revision
        cachedRevisionToken = readResult.revisionToken
        cachedHadDuplicateRows = readResult.hadDuplicateRows
        return (store, readResult.snapshot.revision, readResult.revisionToken)
    }

    private func commitWorkingCopy(
        _ working: KMInMemoryStore,
        base: KMInMemoryStore,
        currentRevision: Int,
        currentRevisionToken: String
    ) throws -> Int {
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
        let needsDuplicateConsolidation = cachedHadDuplicateRows

        guard delta.hasAnyChanges || hasArtifactChanges || needsDuplicateConsolidation else {
            return currentRevision
        }

        do {
            try Self.withTransactionContext(in: container, beforeSave: beforeCommitSaveForTesting) { context in
                guard let diskState = try KMStorageState.load(from: baseDirectory),
                      diskState.swiftDataStoreId == activeStoreId else {
                    throw KMDataError.staleProfile
                }

                // Verify revision and revisionToken BEFORE mutating any record.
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

                let now = Date()
                // Merge any duplicate SDHouseholdMeta rows before deleting redundant copies.
                for loser in sortedMetas.dropFirst() {
                    Self.mergeHouseholdMeta(winner: diskMeta, loser: loser)
                    context.delete(loser)
                }

                try Self.applyDelta(
                    delta,
                    artifactUpserts: working.pendingArtifacts,
                    artifactDeletions: deletedArtifactIds,
                    in: context,
                    now: now
                )

                if needsDuplicateConsolidation {
                    try Self.consolidateDuplicates(in: context, canonicalBudgetId: diskMeta.budgetId, now: now)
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
            }
        } catch {
            discardCache()
            throw error
        }

        let committedRevision = (delta.hasSyncChanges || hasArtifactChanges || needsDuplicateConsolidation) ? nextRevision : currentRevision
        let committedToken = (delta.hasSyncChanges || hasArtifactChanges || needsDuplicateConsolidation) ? nextRevisionToken : currentRevisionToken
        working.artifactIds = retainedArtifacts
        working.pendingArtifacts = []
        working.imageValues = [:]
        cachedStore = working
        cachedRevision = committedRevision
        cachedRevisionToken = committedToken
        cachedHadDuplicateRows = false
        return committedRevision
    }

    /// Rejects editing a transaction that existed in the local baseline cache when another
    /// context or sync has already deleted it on disk, before in-memory validation masks `.staleRevision`.
    private func verifyCachedTransactionExistsOnDisk(id: String, in base: KMInMemoryStore) throws {
        guard !id.isEmpty, base.transactionValues.contains(where: { $0.id == id }) else { return }
        let readContext = ModelContext(container)
        let targetId = id
        let rows = try readContext.fetch(
            FetchDescriptor<SDTransaction>(predicate: #Predicate { $0.recordId == targetId })
        )
        let isDeletedOnDisk: Bool
        if rows.isEmpty {
            isDeletedOnDisk = true
        } else {
            let latestDeletedAt = rows.compactMap(\.deletedAt).max()
            let latestActiveUpdatedAt = rows.filter { $0.deletedAt == nil }.map(\.updatedAt).max() ?? .distantPast
            isDeletedOnDisk = latestDeletedAt.map { $0 >= latestActiveUpdatedAt } ?? false
        }
        if isDeletedOnDisk {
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
            let (base, revision, token) = try ensureLoaded()
            if let verifyTransactionId {
                try verifyCachedTransactionExistsOnDisk(id: verifyTransactionId, in: base)
            }
            let working = base.operationCopy()
            let value = try await action(working)
            if writing {
                _ = try commitWorkingCopy(working, base: base, currentRevision: revision, currentRevisionToken: token)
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
        self.discardCache()
    }

    /// Diff-updates only device-local settings (`SDLocalDeviceSettings` and the `"settings"` singleton)
    /// inside an existing target SwiftData store without touching any household records.
    private static func syncDeviceSettings(
        theme: KMThemePreference,
        receiptMaskingEnabled: Bool,
        in storeDirectory: URL,
        now: Date = Date()
    ) throws {
        let stagingState = KMStorageState.initial()
        let targetContainer = try makeContainer(
            storeDirectory: storeDirectory,
            role: .migrationStaging,
            state: stagingState,
            policy: .disabled
        )
        try withTransactionContext(in: targetContainer) { context in
            let decoder = KMJSON.decoder()
            let encoder = KMJSON.encoder()

            let deviceRows = try context.fetch(FetchDescriptor<SDLocalDeviceSettings>())
            let sortedDevices = deviceRows.sorted { $0.updatedAt > $1.updatedAt }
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

            let singletons = try context.fetch(FetchDescriptor<SDSingletonState>())
            let settingsRows = singletons.filter { $0.key == "settings" }.sorted { $0.updatedAt > $1.updatedAt }
            if let settingsRow = settingsRows.first {
                for loser in settingsRows.dropFirst() {
                    try Self.mergeSingletonRow(winner: settingsRow, loser: loser, decoder: decoder, encoder: encoder)
                    context.delete(loser)
                }
                var decoded = try decoder.decode(KMAppSettings.self, from: settingsRow.payloadJSON)
                if decoded.theme != theme || decoded.receiptMaskingEnabled != receiptMaskingEnabled {
                    decoded.theme = theme
                    decoded.receiptMaskingEnabled = receiptMaskingEnabled
                    settingsRow.payloadJSON = try encoder.encode(decoded)
                    settingsRow.updatedAt = now
                }
            }
        }
    }

    // MARK: - KMHouseholdBackupStore

    func exportNativeBackup() async throws -> URL {
        try await serialized {
            defer { discardCache() }
            let timestamp = Date()
            let snapshot = try Self.readSnapshot(in: ModelContext(container))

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
                let (base, revision, token) = try ensureLoaded()
                let working = base.operationCopy()
                working.settingsValue.lastExportAt = timestamp
                _ = try commitWorkingCopy(working, base: base, currentRevision: revision, currentRevisionToken: token)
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

            let currentDevice = try Self.readSnapshot(in: ModelContext(container)).settings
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
            let currentDevice = try Self.readSnapshot(in: ModelContext(container)).settings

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
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<SDArtifact>(predicate: #Predicate { $0.recordId == id })
        let rows = try context.fetch(descriptor)
        return rows.sorted(by: Self.isPreferredArtifact).first?.payload
    }

    func detectReconciledImportImpact() async -> KMReconciledImportImpact? {
        do {
            return try await serialized {
                let (store, revision, _) = try ensureLoaded()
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
                    let context = ModelContext(container)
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
            let (base, revision, token) = try ensureLoaded()
            let working = base.operationCopy()
            let result = try await working.runRecurringCollectingFailures(through: through, at: timestamp)
            guard result.changed else { return result }
            _ = try commitWorkingCopy(working, base: base, currentRevision: revision, currentRevisionToken: token)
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
        if base.settings != next.settings {
            delta.settings = next.settings
        }
        if base.monthlySettings != next.monthlySettings {
            delta.monthlySettings = next.monthlySettings
        }
        if base.nativeBudgets != next.nativeBudgets {
            delta.nativeBudgets = next.nativeBudgets
        }
        if base.settings.theme != next.settings.theme || base.settings.receiptMaskingEnabled != next.settings.receiptMaskingEnabled {
            delta.deviceSettings = next.settings
        }
        return delta
    }

    static func applyDelta(
        _ delta: KMStoreDelta,
        artifactUpserts: [KMBackupArtifact],
        artifactDeletions: Set<String>,
        in context: ModelContext,
        now: Date
    ) throws {
        let encoder = KMJSON.encoder()
        let decoder = KMJSON.decoder()

        // 1. SDAccount
        try syncDeltaCollection(
            in: context,
            delta: delta.accounts,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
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
                    updatedAt: now
                )
            },
            updateIfChanged: { row, item in
                Self.applyAccountDomain(item.value, to: row, now: now)
            }
        )

        // 2. SDCategoryGroup
        try syncDeltaCollection(
            in: context,
            delta: delta.groups,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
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
        )

        // 3. SDCategory
        try syncDeltaCollection(
            in: context,
            delta: delta.categories,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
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
                    updatedAt: now
                )
            },
            updateIfChanged: { row, item in
                Self.applyCategoryDomain(item.value, ordinal: item.ordinal, to: row, now: now)
            }
        )

        // 4. SDPayee
        try syncDeltaCollection(
            in: context,
            delta: delta.payees,
            modelKey: { (row: SDPayee) in row.recordId },
            modelUpdatedAt: \.updatedAt,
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
        )

        // 5. SDTransaction
        try syncDeltaCollection(
            in: context,
            delta: delta.transactions,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            mergeDuplicate: { winner, loser in
                guard loser.deletedAt == nil else { return }
                let merged = Self.mergeTransactionDomain(
                    try Self.decodeTransaction(winner, decoder: decoder),
                    try Self.decodeTransaction(loser, decoder: decoder)
                )
                try Self.applyTransactionDomain(merged, to: winner, encoder: encoder, now: now)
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
                    updatedAt: now,
                    deletedAt: nil
                )
            },
            updateIfChanged: { (row: SDTransaction, item: CollectionDelta<KMTransaction>.Item) in
                if !item.isNew, row.deletedAt != nil {
                    throw KMDataError.staleRevision
                }
                try Self.applyTransactionDomain(item.value, to: row, encoder: encoder, now: now)
            }
        )

        // 6. SDReceipt
        try syncDeltaCollection(
            in: context,
            delta: delta.receipts,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeReceiptDomain(
                    try decoder.decode(KMReceipt.self, from: winner.payloadJSON),
                    try decoder.decode(KMReceipt.self, from: loser.payloadJSON)
                )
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
        )

        // 7. SDReceiptDraft
        try syncDeltaCollection(
            in: context,
            delta: delta.receiptDrafts,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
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
        )

        // 8. SDStatementImport
        try syncDeltaCollection(
            in: context,
            delta: delta.imports,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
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
        )

        // 9. SDStatementTransaction
        try syncDeltaCollection(
            in: context,
            delta: delta.statements,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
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
        )

        // 10. SDReconciliationRun
        try syncDeltaCollection(
            in: context,
            delta: delta.runs,
            modelKey: \.recordId,
            modelUpdatedAt: \.completedAt,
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
        )

        // 11. SDReconciliationResolution
        try syncDeltaCollection(
            in: context,
            delta: delta.resolutions,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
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
        )

        // 12. SDSuspectedStatement
        try syncDeltaCollection(
            in: context,
            delta: delta.suspected,
            modelKey: { (row: SDSuspectedStatement) in row.recordId },
            modelUpdatedAt: \.markedAt,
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
        )

        // 13. SDRecurringTransaction
        try syncDeltaCollection(
            in: context,
            delta: delta.recurring,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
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
        )

        // 14. SDPayrollRecord
        try syncDeltaCollection(
            in: context,
            delta: delta.payroll,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
            mergeDuplicate: { winner, loser in
                let merged = Self.mergePayrollDomain(
                    try decoder.decode(KMPayrollRecord.self, from: winner.payloadJSON),
                    try decoder.decode(KMPayrollRecord.self, from: loser.payloadJSON)
                )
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
        )

        // 15. SDCategoryLearningRule
        try syncDeltaCollection(
            in: context,
            delta: delta.rules,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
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
        )

        // 16. SDCategoryRuleOverride
        try syncDeltaCollection(
            in: context,
            delta: delta.ruleOverrides,
            modelKey: \.recordId,
            modelUpdatedAt: \.updatedAt,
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
        )

        // 17. SDSingletonState (only keys that actually changed in this operation)
        var singletonUpdates: [(String, Data)] = []
        if let v = delta.serviceState { singletonUpdates.append(("service-state", try encoder.encode(v))) }
        if let v = delta.ledgerWriteState { singletonUpdates.append(("ledger-writes", try encoder.encode(v))) }
        if let v = delta.masterWriteState { singletonUpdates.append(("master-writes", try encoder.encode(v))) }
        if let v = delta.settings { singletonUpdates.append(("settings", try encoder.encode(v))) }
        if let v = delta.monthlySettings { singletonUpdates.append(("monthly-settings", try encoder.encode(v))) }
        if let v = delta.nativeBudgets { singletonUpdates.append(("native-budgets", try encoder.encode(v))) }
        if !singletonUpdates.isEmpty {
            try syncCollection(
                in: context,
                targets: singletonUpdates,
                deletionPolicy: .removeExplicit([]),
                modelKey: \.key,
                targetKey: { $0.0 },
                modelUpdatedAt: \.updatedAt,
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
            )
        }

        // 18. SDArtifact (incremental only)
        if !artifactUpserts.isEmpty || !artifactDeletions.isEmpty {
            try syncCollection(
                in: context,
                targets: artifactUpserts,
                deletionPolicy: .removeExplicit(artifactDeletions),
                modelKey: \.recordId,
                targetKey: \.metadata.id,
                modelUpdatedAt: \.createdAt,
                isPreferred: Self.isPreferredArtifact,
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

        // 19. SDLocalDeviceSettings (only if theme or receiptMaskingEnabled changed)
        if let deviceSettings = delta.deviceSettings {
            try syncCollection(
                in: context,
                targets: [deviceSettings],
                deletionPolicy: .removeUnlisted,
                modelKey: \.recordId,
                targetKey: { _ in "device" },
                modelUpdatedAt: \.updatedAt,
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
        }
    }

    /// Merges and collapses any remaining duplicate rows across all collections (called when
    /// `readSnapshotState` observed CloudKit duplicates so untouched collections are also normalized).
    static func consolidateDuplicates(
        in context: ModelContext,
        canonicalBudgetId: String,
        now: Date
    ) throws {
        let encoder = KMJSON.encoder()
        let decoder = KMJSON.decoder()

        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDAccount>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeAccountDomain(try Self.decodeAccount(winner), try Self.decodeAccount(loser))
                Self.applyAccountDomain(merged, to: winner, now: now)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDCategoryGroup>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeCategoryGroupDomain(
                    try Self.decodeCategoryGroup(winner, decoder: decoder),
                    try Self.decodeCategoryGroup(loser, decoder: decoder)
                )
                try Self.applyCategoryGroupDomain(merged, ordinal: nil, to: winner, encoder: encoder, now: now)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDCategory>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeCategoryDomain(try Self.decodeCategory(winner), try Self.decodeCategory(loser))
                Self.applyCategoryDomain(merged, ordinal: nil, to: winner, now: now)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDPayee>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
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
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDTransaction>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                if let deleted = loser.deletedAt {
                    if let cur = winner.deletedAt {
                        winner.deletedAt = max(cur, deleted)
                    } else if deleted >= winner.updatedAt {
                        winner.deletedAt = deleted
                    }
                    return
                }
                let merged = Self.mergeTransactionDomain(
                    try Self.decodeTransaction(winner, decoder: decoder),
                    try Self.decodeTransaction(loser, decoder: decoder)
                )
                try Self.applyTransactionDomain(merged, to: winner, encoder: encoder, now: now)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDReceipt>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeReceiptDomain(
                    try decoder.decode(KMReceipt.self, from: winner.payloadJSON),
                    try decoder.decode(KMReceipt.self, from: loser.payloadJSON)
                )
                try Self.applyReceiptDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDReceiptDraft>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeReceiptDraftDomain(
                    try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: winner.payloadJSON),
                    try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: loser.payloadJSON)
                )
                try Self.applyReceiptDraftDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDStatementImport>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeStatementImportDomain(
                    try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: winner.payloadJSON),
                    try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: loser.payloadJSON)
                )
                try Self.applyStatementImportDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDStatementTransaction>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeStatementTransactionDomain(
                    try decoder.decode(KMStatementTransaction.self, from: winner.payloadJSON),
                    try decoder.decode(KMStatementTransaction.self, from: loser.payloadJSON)
                )
                try Self.applyStatementTransactionDomain(merged, to: winner, encoder: encoder, now: now)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDReconciliationRun>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.completedAt > $1.completedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeReconciliationRunDomain(
                    try decoder.decode(KMReconciliationRun.self, from: winner.payloadJSON),
                    try decoder.decode(KMReconciliationRun.self, from: loser.payloadJSON)
                )
                try Self.applyReconciliationRunDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDReconciliationResolution>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeReconciliationResolutionDomain(
                    try decoder.decode(KMReconciliationResolution.self, from: winner.payloadJSON),
                    try decoder.decode(KMReconciliationResolution.self, from: loser.payloadJSON)
                )
                try Self.applyReconciliationResolutionDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDSuspectedStatement>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.statementId,
            isPreferred: { $0.markedAt > $1.markedAt },
            mergeDuplicate: { winner, loser in
                if loser.markedAt > winner.markedAt {
                    winner.markedAt = loser.markedAt
                }
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDRecurringTransaction>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeRecurringDomain(
                    try decoder.decode(KMRecurringTransaction.self, from: winner.payloadJSON),
                    try decoder.decode(KMRecurringTransaction.self, from: loser.payloadJSON)
                )
                try Self.applyRecurringDomain(merged, to: winner, encoder: encoder, now: now)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDPayrollRecord>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergePayrollDomain(
                    try decoder.decode(KMPayrollRecord.self, from: winner.payloadJSON),
                    try decoder.decode(KMPayrollRecord.self, from: loser.payloadJSON)
                )
                try Self.applyPayrollDomain(merged, to: winner, encoder: encoder)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDCategoryLearningRule>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeCategoryLearningRuleDomain(
                    try decoder.decode(KMCategoryLearningRule.self, from: winner.payloadJSON),
                    try decoder.decode(KMCategoryLearningRule.self, from: loser.payloadJSON)
                )
                try Self.applyCategoryLearningRuleDomain(merged, to: winner, encoder: encoder, now: now)
            }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDCategoryRuleOverride>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                let merged = Self.mergeCategoryRuleOverrideDomain(
                    try decoder.decode(KMCategoryRuleOverride.self, from: winner.payloadJSON),
                    try decoder.decode(KMCategoryRuleOverride.self, from: loser.payloadJSON)
                )
                try Self.applyCategoryRuleOverrideDomain(merged, to: winner, encoder: encoder, now: now)
            }
        )
        let resolvedSingletons = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDSingletonState>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.key,
            isPreferred: { $0.updatedAt > $1.updatedAt },
            mergeDuplicate: { winner, loser in
                try Self.mergeSingletonRow(winner: winner, loser: loser, decoder: decoder, encoder: encoder)
            }
        )
        if !canonicalBudgetId.isEmpty, let monthlyRow = resolvedSingletons["monthly-settings"] {
            var monthly = try decoder.decode(KMMonthlyBudgetSettings.self, from: monthlyRow.payloadJSON)
            if monthly.budgetId != canonicalBudgetId {
                monthly.budgetId = canonicalBudgetId
                monthlyRow.payloadJSON = try encoder.encode(monthly)
                monthlyRow.updatedAt = now
            }
        }
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDArtifact>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: Self.isPreferredArtifact
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDLocalDeviceSettings>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt }
        )
        _ = try resolveDuplicates(
            try context.fetch(FetchDescriptor<SDProvenance>()),
            in: context,
            deletionPolicy: .removeExplicit([]),
            modelKey: \.recordId,
            isPreferred: { $0.updatedAt > $1.updatedAt }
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
            offbudget: row.offbudget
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
            usageCount: row.usageCount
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
            payeeId: row.payeeId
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
        return out
    }

    static func mergeReceiptDomain(_ winner: KMReceipt, _ loser: KMReceipt) -> KMReceipt {
        var out = winner
        out.createdAt = min(out.createdAt, loser.createdAt)
        out.updatedAt = max(out.updatedAt, loser.updatedAt)
        if out.image == nil { out.image = loser.image }
        if out.extraction == nil { out.extraction = loser.extraction }
        if out.aiFlowId == nil { out.aiFlowId = loser.aiFlowId }
        if out.itemCategories == nil { out.itemCategories = loser.itemCategories }
        if let loserWarnings = loser.reviewedWarnings {
            if let existing = out.reviewedWarnings {
                out.reviewedWarnings = Array(Set(existing).union(loserWarnings)).sorted()
            } else {
                out.reviewedWarnings = loserWarnings
            }
        }
        if out.classificationAttempt == nil { out.classificationAttempt = loser.classificationAttempt }
        if out.confirmedValue == nil { out.confirmedValue = loser.confirmedValue }
        if out.registration.actualTransactionId == nil {
            out.registration.actualTransactionId = loser.registration.actualTransactionId
        }
        if out.registration.status != .applied && loser.registration.status == .applied {
            out.registration = loser.registration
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
        if out.value.purchasedTime == nil { out.value.purchasedTime = loser.value.purchasedTime }
        if out.value.totalAmountText.isEmpty { out.value.totalAmountText = loser.value.totalAmountText }
        if out.value.categoryId.isEmpty { out.value.categoryId = loser.value.categoryId }
        if out.value.accountId.isEmpty { out.value.accountId = loser.value.accountId }
        if out.value.items.isEmpty { out.value.items = loser.value.items }
        if out.value.adjustments.isEmpty { out.value.adjustments = loser.value.adjustments }
        if out.value.taxAmountText.isEmpty { out.value.taxAmountText = loser.value.taxAmountText }
        if out.value.memo == nil || out.value.memo?.isEmpty == true { out.value.memo = loser.value.memo }
        if out.value.taxes == nil { out.value.taxes = loser.value.taxes }
        return out
    }

    static func mergeStatementImportDomain(
        _ winner: KMLocalRecord<KMStatementImport>,
        _ loser: KMLocalRecord<KMStatementImport>
    ) -> KMLocalRecord<KMStatementImport> {
        var out = winner
        out.updatedAt = max(out.updatedAt, loser.updatedAt)
        if out.value.accountId == nil { out.value.accountId = loser.value.accountId }
        if out.value.needsReviewRows == nil { out.value.needsReviewRows = loser.value.needsReviewRows }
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
        if out.actualTransactionId == nil { out.actualTransactionId = loser.actualTransactionId }
        if out.status != .applied && loser.status == .applied {
            out.status = .applied
        }
        if out.confirmed.payPeriod == nil { out.confirmed.payPeriod = loser.confirmed.payPeriod }
        if out.confirmed.grossPayYen == nil { out.confirmed.grossPayYen = loser.confirmed.grossPayYen }
        if out.confirmed.allowances.isEmpty { out.confirmed.allowances = loser.confirmed.allowances }
        return out
    }

    static func mergeCategoryLearningRuleDomain(
        _ winner: KMCategoryLearningRule,
        _ loser: KMCategoryLearningRule
    ) -> KMCategoryLearningRule {
        var out = winner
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
        if out.deleted == nil { out.deleted = loser.deleted }
        if out.categoryId == nil { out.categoryId = loser.categoryId }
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
        var out = newer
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
