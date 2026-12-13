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
        let snapshot = try Self.readSnapshot(in: readContext)
        self.cachedStore = snapshot.toInMemoryStore()
        self.cachedRevision = snapshot.revision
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

    private static func syncCollection<Model: PersistentModel, Target>(
        in context: ModelContext,
        targets: [Target],
        deletionPolicy: CollectionDeletionPolicy,
        modelKey: (Model) -> String,
        targetKey: (Target) -> String,
        modelUpdatedAt: (Model) -> Date,
        makeModel: (Target) throws -> Model,
        updateIfChanged: (Model, Target) throws -> Void
    ) throws {
        let existingRows = try context.fetch(FetchDescriptor<Model>())
        var existingByKey: [String: Model] = [:]
        existingByKey.reserveCapacity(existingRows.count)

        for row in existingRows {
            let key = modelKey(row)
            if let current = existingByKey[key] {
                // Deterministic duplicate resolution (CloudKit forbids @Attribute(.unique)).
                if modelUpdatedAt(row) > modelUpdatedAt(current) {
                    if case .preserveAll = deletionPolicy {
                        existingByKey[key] = row
                    } else {
                        context.delete(current)
                        existingByKey[key] = row
                    }
                } else {
                    if case .preserveAll = deletionPolicy {
                        // Never delete during additive merge.
                    } else {
                        context.delete(row)
                    }
                }
            } else {
                existingByKey[key] = row
            }
        }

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
            makeModel: { entry in
                SDHouseholdMeta(
                    recordId: "meta",
                    budgetId: entry.0,
                    revision: entry.1,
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
                if changed { row.updatedAt = now }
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
            makeModel: { key, payload in
                SDSingletonState(key: key, payloadJSON: payload, updatedAt: now)
            },
            updateIfChanged: { row, entry in
                if assignIfChanged(&row.payloadJSON, to: entry.1) {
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

    // MARK: - Snapshot Reading (Duplicate-Tolerant for CloudKit)

    private static func deduplicated<Model>(
        _ rows: [Model],
        key: (Model) -> String,
        updatedAt: (Model) -> Date
    ) -> [Model] {
        var order: [String] = []
        order.reserveCapacity(rows.count)
        var bestByKey: [String: Model] = [:]
        bestByKey.reserveCapacity(rows.count)
        for row in rows {
            let k = key(row)
            if let existing = bestByKey[k] {
                if updatedAt(row) > updatedAt(existing) {
                    bestByKey[k] = row
                }
            } else {
                order.append(k)
                bestByKey[k] = row
            }
        }
        return order.compactMap { bestByKey[$0] }
    }

    private static func readSnapshot(in context: ModelContext) throws -> KMLegacySnapshot {
        let decoder = KMJSON.decoder()

        let metas = try context.fetch(FetchDescriptor<SDHouseholdMeta>())
        guard let meta = metas.max(by: { lhs, rhs in
            if lhs.revision != rhs.revision { return lhs.revision < rhs.revision }
            return lhs.updatedAt < rhs.updatedAt
        }) else {
            throw KMDataError.invalidData("SwiftDataストアのメタ情報が欠けています。")
        }

        let sdAccounts = deduplicated(
            try context.fetch(FetchDescriptor<SDAccount>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let accounts: [KMAccount] = try sdAccounts.map { row in
            guard let accountType = KMAccountType(rawValue: row.accountTypeRaw) else {
                throw KMDataError.invalidData("口座種別が不正です。")
            }
            let provider = try row.statementProviderRaw.map { raw -> KMStatementProvider in
                guard let value = KMStatementProvider(rawValue: raw) else {
                    throw KMDataError.invalidData("明細プロバイダが不正です。")
                }
                return value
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

        let sdGroups = deduplicated(
            try context.fetch(FetchDescriptor<SDCategoryGroup>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let groups: [KMCategoryGroup] = try sdGroups.map { row in
            let categoryIds = try decoder.decode([String].self, from: row.categoryIdsJSON)
            return KMCategoryGroup(
                id: row.recordId,
                name: row.name,
                isIncome: row.isIncome,
                hidden: row.hidden,
                categoryIds: categoryIds
            )
        }

        let sdCategories = deduplicated(
            try context.fetch(FetchDescriptor<SDCategory>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let categories: [KMCategory] = try sdCategories.map { row in
            let tone = try row.toneRaw.map { raw -> KMCategoryColorTone in
                guard let value = KMCategoryColorTone(rawValue: raw) else {
                    throw KMDataError.invalidData("カテゴリ色が不正です。")
                }
                return value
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

        let sdPayees = deduplicated(
            try context.fetch(FetchDescriptor<SDPayee>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let payees = sdPayees.map { KMPayee(id: $0.recordId, name: $0.name, transferAccountId: $0.transferAccountId) }

        let sdTransactions = deduplicated(
            try context.fetch(FetchDescriptor<SDTransaction>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let transactions: [KMTransaction] = try sdTransactions.filter { $0.deletedAt == nil }.map { row in
            guard let kind = KMTransactionKind(rawValue: row.kindRaw) else {
                throw KMDataError.invalidData("取引種別が不正です。")
            }
            let splits = try row.splitsJSON.map { try decoder.decode([KMTransactionSplit].self, from: $0) }
            return KMTransaction(
                id: row.recordId,
                date: try KMDate(row.date),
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

        let sdReceipts = deduplicated(
            try context.fetch(FetchDescriptor<SDReceipt>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let receipts = try sdReceipts.map { try decoder.decode(KMReceipt.self, from: $0.payloadJSON) }

        let sdDrafts = deduplicated(
            try context.fetch(FetchDescriptor<SDReceiptDraft>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        var receiptDrafts: [String: KMLocalRecord<KMReceiptDraft>] = [:]
        receiptDrafts.reserveCapacity(sdDrafts.count)
        for row in sdDrafts {
            receiptDrafts[row.recordId] = try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: row.payloadJSON)
        }

        let sdImports = deduplicated(
            try context.fetch(FetchDescriptor<SDStatementImport>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let imports = try sdImports.map { try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: $0.payloadJSON) }

        let sdStatements = deduplicated(
            try context.fetch(FetchDescriptor<SDStatementTransaction>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let statements = try sdStatements.map { try decoder.decode(KMStatementTransaction.self, from: $0.payloadJSON) }

        let sdRuns = deduplicated(
            try context.fetch(FetchDescriptor<SDReconciliationRun>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.completedAt
        )
        let runs = try sdRuns.map { try decoder.decode(KMReconciliationRun.self, from: $0.payloadJSON) }

        let sdResolutions = deduplicated(
            try context.fetch(FetchDescriptor<SDReconciliationResolution>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let resolutions = try sdResolutions.map { try decoder.decode(KMReconciliationResolution.self, from: $0.payloadJSON) }

        let sdSuspected = deduplicated(
            try context.fetch(FetchDescriptor<SDSuspectedStatement>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.statementId,
            updatedAt: \.markedAt
        )
        let suspected = sdSuspected.map { KMSuspectedStatement(statementId: $0.statementId, markedAt: $0.markedAt) }

        let sdRecurring = deduplicated(
            try context.fetch(FetchDescriptor<SDRecurringTransaction>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let recurring = try sdRecurring.map { try decoder.decode(KMRecurringTransaction.self, from: $0.payloadJSON) }

        let sdPayroll = deduplicated(
            try context.fetch(FetchDescriptor<SDPayrollRecord>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let payroll = try sdPayroll.map { try decoder.decode(KMPayrollRecord.self, from: $0.payloadJSON) }

        let sdRules = deduplicated(
            try context.fetch(FetchDescriptor<SDCategoryLearningRule>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let rules = try sdRules.map { try decoder.decode(KMCategoryLearningRule.self, from: $0.payloadJSON) }

        let sdOverrides = deduplicated(
            try context.fetch(FetchDescriptor<SDCategoryRuleOverride>(sortBy: [SortDescriptor(\.ordinal)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let ruleOverrides = try sdOverrides.map { try decoder.decode(KMCategoryRuleOverride.self, from: $0.payloadJSON) }

        let sdSingletons = deduplicated(
            try context.fetch(FetchDescriptor<SDSingletonState>()),
            key: \.key,
            updatedAt: \.updatedAt
        )
        var singletonMap: [String: Data] = [:]
        singletonMap.reserveCapacity(sdSingletons.count)
        for row in sdSingletons {
            singletonMap[row.key] = row.payloadJSON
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
        let monthlySettings = try decodeSingleton("monthly-settings", KMMonthlyBudgetSettings.self)
        let nativeBudgets = try decodeSingleton("native-budgets", [String: [String: Int]].self)

        let deviceRows = try context.fetch(FetchDescriptor<SDLocalDeviceSettings>())
        if let device = deviceRows.max(by: { $0.updatedAt < $1.updatedAt }) {
            if let theme = KMThemePreference(rawValue: device.themeRaw) {
                settings.theme = theme
            }
            settings.receiptMaskingEnabled = device.receiptMaskingEnabled
        }

        let sdArtifacts = deduplicated(
            try context.fetch(FetchDescriptor<SDArtifact>(sortBy: [SortDescriptor(\.recordId)])),
            key: \.recordId,
            updatedAt: \.createdAt
        )
        let artifacts: [KMBackupArtifact] = try sdArtifacts.map { row in
            let metadata = try decoder.decode(KMBackupManifest.Raw.self, from: row.metadataJSON)
            return KMBackupArtifact(metadata: metadata, data: row.payload)
        }

        let sdProvenance = deduplicated(
            try context.fetch(FetchDescriptor<SDProvenance>(sortBy: [SortDescriptor(\.recordId)])),
            key: \.recordId,
            updatedAt: \.updatedAt
        )
        let provenance = sdProvenance.map { KMLegacyProvenanceEntry(id: $0.recordId, payload: $0.payload) }

        return KMLegacySnapshot(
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
            revision: meta.revision,
            sourceUserVersion: meta.schemaVersion,
            normalizedUserVersion: 4
        )
    }

    // MARK: - Store Access & Serialization

    private func serialized<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        try await queue.run(operation)
    }

    private func discardCache() {
        cachedStore = nil
        cachedRevision = nil
        cachedReconciledSourceIds = nil
        cachedReconciledImpact = nil
    }

    private func ensureLoaded() throws -> (store: KMInMemoryStore, revision: Int) {
        if let store = cachedStore, let revision = cachedRevision {
            return (store, revision)
        }
        let readContext = ModelContext(container)
        let snapshot = try Self.readSnapshot(in: readContext)
        let store = snapshot.toInMemoryStore()
        cachedStore = store
        cachedRevision = snapshot.revision
        return (store, snapshot.revision)
    }

    private static func computeExplicitDeletions(
        from base: KMLegacySnapshot,
        to next: KMLegacySnapshot
    ) -> ExplicitDeletionSet {
        ExplicitDeletionSet(
            accounts: Set(base.accounts.map(\.id)).subtracting(next.accounts.map(\.id)),
            groups: Set(base.groups.map(\.id)).subtracting(next.groups.map(\.id)),
            categories: Set(base.categories.map(\.id)).subtracting(next.categories.map(\.id)),
            payees: Set(base.payees.map(\.id)).subtracting(next.payees.map(\.id)),
            transactions: Set(base.transactions.map(\.id)).subtracting(next.transactions.map(\.id)),
            receipts: Set(base.receipts.map(\.id)).subtracting(next.receipts.map(\.id)),
            receiptDrafts: Set(base.receiptDrafts.keys).subtracting(next.receiptDrafts.keys),
            imports: Set(base.imports.map(\.id)).subtracting(next.imports.map(\.id)),
            statements: Set(base.statements.map(\.id)).subtracting(next.statements.map(\.id)),
            runs: Set(base.runs.map(\.id)).subtracting(next.runs.map(\.id)),
            resolutions: Set(base.resolutions.map(\.id)).subtracting(next.resolutions.map(\.id)),
            suspected: Set(base.suspected.map(\.statementId)).subtracting(next.suspected.map(\.statementId)),
            recurring: Set(base.recurring.map(\.id)).subtracting(next.recurring.map(\.id)),
            payroll: Set(base.payroll.map(\.id)).subtracting(next.payroll.map(\.id)),
            rules: Set(base.rules.map(\.id)).subtracting(next.rules.map(\.id)),
            ruleOverrides: Set(base.ruleOverrides.map { "\($0.targetType.rawValue):\($0.normalizedName)" })
                .subtracting(next.ruleOverrides.map { "\($0.targetType.rawValue):\($0.normalizedName)" })
        )
    }

    private func commitWorkingCopy(
        _ working: KMInMemoryStore,
        base: KMInMemoryStore,
        currentRevision: Int
    ) throws -> Int {
        guard currentRevision < Int.max else { throw KMDataError.invalidData("端末DBの世代番号が上限です。") }
        let nextRevision = currentRevision + 1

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
        let explicitDeletions = Self.computeExplicitDeletions(from: baseSnapshot, to: nextSnapshot)

        let retainedArtifacts = working.artifactIds
            .union(working.pendingArtifacts.map(\.metadata.id))
            .union(working.imageValues.keys)
        let deletedArtifactIds = base.artifactIds.subtracting(retainedArtifacts)

        do {
            try Self.withTransactionContext(in: container, beforeSave: beforeCommitSaveForTesting) { context in
                try Self.applySnapshotDiff(
                    nextSnapshot,
                    legacyProfileId: storageState.legacyProfileId,
                    in: context,
                    deletionScope: .explicit(explicitDeletions),
                    artifactSync: .incremental(
                        upserts: working.pendingArtifacts,
                        explicitDeletions: deletedArtifactIds
                    ),
                    provenanceSync: .preserveExisting
                )
            }
        } catch {
            discardCache()
            throw error
        }

        working.artifactIds = retainedArtifacts
        working.pendingArtifacts = []
        working.imageValues = [:]
        cachedStore = working
        cachedRevision = nextRevision
        return nextRevision
    }

    private func access<T>(_ writing: Bool = false, _ action: (KMInMemoryStore) async throws -> T) async throws -> T {
        try await serialized {
            let (base, revision) = try ensureLoaded()
            let working = base.operationCopy()
            let value = try await action(working)
            if writing {
                _ = try commitWorkingCopy(working, base: base, currentRevision: revision)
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
            if let device = deviceRows.first {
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
            if let settingsRow = singletons.first(where: { $0.key == "settings" }) {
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

            // Record lastExportAt in SwiftData.
            do {
                let (base, revision) = try ensureLoaded()
                let working = base.operationCopy()
                working.settingsValue.lastExportAt = timestamp
                _ = try commitWorkingCopy(working, base: base, currentRevision: revision)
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
        return try context.fetch(descriptor).first?.payload
    }

    func detectReconciledImportImpact() async -> KMReconciledImportImpact? {
        do {
            return try await serialized {
                let (store, revision) = try ensureLoaded()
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
    func saveManual(_ input: KMManualTransactionInput, id: String? = nil) async throws -> KMTransaction { try await access(true) { try await $0.saveManual(input, id: id) } }
    func saveTransfer(_ input: KMTransferInput, id: String? = nil) async throws -> KMTransaction { try await access(true) { try await $0.saveTransfer(input, id: id) } }
    func setSpendingExclusion(id: String, excluded: Bool) async throws { try await access(true) { try await $0.setSpendingExclusion(id: id, excluded: excluded) } }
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
            let (base, revision) = try ensureLoaded()
            let working = base.operationCopy()
            let result = try await working.runRecurringCollectingFailures(through: through, at: timestamp)
            guard result.changed else { return result }
            _ = try commitWorkingCopy(working, base: base, currentRevision: revision)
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
