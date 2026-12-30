import CryptoKit
import Foundation
import SwiftData

/// SwiftData-backed household repository store conforming to `KMHouseholdBackupStore`.
/// Separates synced household data (`household-sync.store`) from device-local data (`household-local.store`,
/// always `cloudKitDatabase: .none`), and routes all `ModelConfiguration` creation exclusively through `KMCloudKitGate`.
@MainActor final class KMSwiftDataStore: KMHouseholdBackupStore {
    let baseDirectory: URL
    private let cloudKitPolicy: KMCloudKitPolicy
    private let queue = KMSerialQueue()

    private(set) var storageState: KMStorageState
    private(set) var syncCloudKitDecision: KMCloudKitDatabaseDecision

    private var activeStoreId: UUID
    private var syncContainer: ModelContainer
    private var localContainer: ModelContainer
    private var cachedStore: KMInMemoryStore?
    private var cachedRevision: Int?
    private var cachedReconciledSourceIds: (storeId: UUID, sourceIds: KMReconciledSourceIds?)?
    private var cachedReconciledImpact: (storeId: UUID, revision: Int, impact: KMReconciledImportImpact?)?

    init(baseDirectory: URL, cloudKitPolicy: KMCloudKitPolicy = .disabled) throws {
        self.baseDirectory = baseDirectory
        self.cloudKitPolicy = cloudKitPolicy
        guard let state = try KMStorageState.load(from: baseDirectory),
              state.isMigratedToSwiftData,
              let storeId = state.swiftDataStoreId else {
            throw KMDataError.notFound("有効なSwiftData家計簿がありません。")
        }
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: storeId)
        guard FileManager.default.fileExists(atPath: storeDir.path) else {
            throw KMDataError.notFound("SwiftData家計簿ディレクトリが見つかりません。")
        }

        let decision = KMCloudKitGate.resolve(role: .householdSync, state: state, policy: cloudKitPolicy)
        let syncConfig = KMCloudKitGate.makeSyncConfiguration(
            storeDirectory: storeDir,
            role: .householdSync,
            state: state,
            policy: cloudKitPolicy
        )
        let localConfig = KMCloudKitGate.makeLocalConfiguration(storeDirectory: storeDir)
        let syncContainer = try ModelContainer(for: KMSwiftDataSchema.syncSchema, configurations: [syncConfig])
        let localContainer = try ModelContainer(for: KMSwiftDataSchema.localSchema, configurations: [localConfig])

        self.storageState = state
        self.syncCloudKitDecision = decision
        self.activeStoreId = storeId
        self.syncContainer = syncContainer
        self.localContainer = localContainer

        let snapshot = try Self.readSnapshot(syncContext: syncContainer.mainContext, localContext: localContainer.mainContext)
        self.cachedStore = snapshot.toInMemoryStore()
        self.cachedRevision = snapshot.revision
    }

    var hasPreviousProfile: Bool {
        (try? KMStorageState.load(from: baseDirectory)?.previousSwiftDataStoreId) != nil
    }

    // MARK: - Staging & Disk Reopen Helpers (Requirement ③)

    /// Writes a full `KMLegacySnapshot` into a fresh staging SwiftData store (`cloudKitDatabase: .none`),
    /// saves both contexts, and returns so the `ModelContainer` instances are released immediately.
    static func writeStagingSnapshot(
        _ snapshot: KMLegacySnapshot,
        legacyProfileId: UUID?,
        to storeDirectory: URL,
        now: Date = Date()
    ) throws {
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        let stagingState = KMStorageState.initial(legacyProfileId: legacyProfileId, now: now)
        let syncConfig = KMCloudKitGate.makeSyncConfiguration(
            storeDirectory: storeDirectory,
            role: .migrationStaging,
            state: stagingState,
            policy: .disabled
        )
        let localConfig = KMCloudKitGate.makeLocalConfiguration(storeDirectory: storeDirectory)
        let syncContainer = try ModelContainer(for: KMSwiftDataSchema.syncSchema, configurations: [syncConfig])
        let localContainer = try ModelContainer(for: KMSwiftDataSchema.localSchema, configurations: [localConfig])
        try persistSnapshot(
            snapshot,
            legacyProfileId: legacyProfileId,
            syncContext: syncContainer.mainContext,
            localContext: localContainer.mainContext,
            now: now
        )
    }

    /// Reopens a staging SwiftData store from disk with a brand-new `ModelContainer` (`cloudKitDatabase: .none`)
    /// and reads back the full `KMLegacySnapshot` for 4-layer verification.
    static func readStagingSnapshot(from storeDirectory: URL) throws -> KMLegacySnapshot {
        let stagingState = KMStorageState.initial()
        let syncConfig = KMCloudKitGate.makeSyncConfiguration(
            storeDirectory: storeDirectory,
            role: .migrationStaging,
            state: stagingState,
            policy: .disabled
        )
        let localConfig = KMCloudKitGate.makeLocalConfiguration(storeDirectory: storeDirectory)
        let syncContainer = try ModelContainer(for: KMSwiftDataSchema.syncSchema, configurations: [syncConfig])
        let localContainer = try ModelContainer(for: KMSwiftDataSchema.localSchema, configurations: [localConfig])
        return try readSnapshot(syncContext: syncContainer.mainContext, localContext: localContainer.mainContext)
    }

    // MARK: - Internal Snapshot Persistence & Readback

    private static func clearSyncContext(_ context: ModelContext) throws {
        try context.delete(model: SDHouseholdMeta.self)
        try context.delete(model: SDAccount.self)
        try context.delete(model: SDCategoryGroup.self)
        try context.delete(model: SDCategory.self)
        try context.delete(model: SDPayee.self)
        try context.delete(model: SDTransaction.self)
        try context.delete(model: SDReceipt.self)
        try context.delete(model: SDReceiptDraft.self)
        try context.delete(model: SDStatementImport.self)
        try context.delete(model: SDStatementTransaction.self)
        try context.delete(model: SDReconciliationRun.self)
        try context.delete(model: SDReconciliationResolution.self)
        try context.delete(model: SDSuspectedStatement.self)
        try context.delete(model: SDRecurringTransaction.self)
        try context.delete(model: SDPayrollRecord.self)
        try context.delete(model: SDCategoryLearningRule.self)
        try context.delete(model: SDCategoryRuleOverride.self)
        try context.delete(model: SDSingletonState.self)
        try context.delete(model: SDArtifact.self)
    }

    private static func clearLocalContext(_ context: ModelContext) throws {
        try context.delete(model: SDLocalDeviceSettings.self)
        try context.delete(model: SDProvenance.self)
    }

    private static func persistSnapshot(
        _ snapshot: KMLegacySnapshot,
        legacyProfileId: UUID?,
        syncContext: ModelContext,
        localContext: ModelContext,
        now: Date = Date()
    ) throws {
        let encoder = KMJSON.encoder()

        try clearSyncContext(syncContext)
        try clearLocalContext(localContext)

        syncContext.insert(
            SDHouseholdMeta(
                recordId: "meta",
                budgetId: snapshot.monthlySettings.budgetId,
                revision: snapshot.revision,
                schemaVersion: snapshot.normalizedUserVersion,
                legacyProfileId: legacyProfileId?.uuidString,
                updatedAt: now
            )
        )

        for (index, account) in snapshot.accounts.enumerated() {
            syncContext.insert(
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
            )
        }

        for (index, group) in snapshot.groups.enumerated() {
            syncContext.insert(
                SDCategoryGroup(
                    recordId: group.id,
                    ordinal: index,
                    name: group.name,
                    isIncome: group.isIncome,
                    hidden: group.hidden,
                    categoryIdsJSON: try encoder.encode(group.categoryIds),
                    updatedAt: now
                )
            )
        }

        for (index, category) in snapshot.categories.enumerated() {
            syncContext.insert(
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
            )
        }

        for (index, payee) in snapshot.payees.enumerated() {
            syncContext.insert(
                SDPayee(
                    recordId: payee.id,
                    ordinal: index,
                    name: payee.name,
                    transferAccountId: payee.transferAccountId,
                    updatedAt: now
                )
            )
        }

        for (index, tx) in snapshot.transactions.enumerated() {
            let splitsJSON = try tx.splits.map { try encoder.encode($0) }
            syncContext.insert(
                SDTransaction(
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
            )
        }

        for (index, receipt) in snapshot.receipts.enumerated() {
            syncContext.insert(
                SDReceipt(
                    recordId: receipt.id,
                    ordinal: index,
                    createdAt: receipt.createdAt,
                    updatedAt: receipt.updatedAt,
                    registrationStatusRaw: receipt.registration.status.rawValue,
                    actualTransactionId: receipt.registration.actualTransactionId,
                    imageBlobId: receipt.availableImage?.blobId,
                    payloadJSON: try encoder.encode(receipt)
                )
            )
        }

        let sortedDrafts = snapshot.receiptDrafts.sorted { $0.key < $1.key }
        for (index, entry) in sortedDrafts.enumerated() {
            syncContext.insert(
                SDReceiptDraft(
                    recordId: entry.key,
                    ordinal: index,
                    kindRaw: entry.value.kind.rawValue,
                    updatedAt: entry.value.updatedAt,
                    payloadJSON: try encoder.encode(entry.value)
                )
            )
        }

        for (index, item) in snapshot.imports.enumerated() {
            syncContext.insert(
                SDStatementImport(
                    recordId: item.id,
                    ordinal: index,
                    kindRaw: item.kind.rawValue,
                    providerRaw: item.value.provider.rawValue,
                    updatedAt: item.updatedAt,
                    payloadJSON: try encoder.encode(item)
                )
            )
        }

        for (index, stmt) in snapshot.statements.enumerated() {
            syncContext.insert(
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
            )
        }

        for (index, run) in snapshot.runs.enumerated() {
            syncContext.insert(
                SDReconciliationRun(
                    recordId: run.runId,
                    ordinal: index,
                    createdAt: run.createdAt,
                    completedAt: run.completedAt,
                    payloadJSON: try encoder.encode(run)
                )
            )
        }

        for (index, resolution) in snapshot.resolutions.enumerated() {
            syncContext.insert(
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
            )
        }

        for (index, suspected) in snapshot.suspected.enumerated() {
            syncContext.insert(
                SDSuspectedStatement(
                    recordId: suspected.statementId,
                    ordinal: index,
                    statementId: suspected.statementId,
                    markedAt: suspected.markedAt
                )
            )
        }

        for (index, rec) in snapshot.recurring.enumerated() {
            syncContext.insert(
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
            )
        }

        for (index, pay) in snapshot.payroll.enumerated() {
            syncContext.insert(
                SDPayrollRecord(
                    recordId: pay.id,
                    ordinal: index,
                    actualTransactionId: pay.actualTransactionId,
                    statusRaw: pay.status.rawValue,
                    createdAt: pay.createdAt,
                    updatedAt: pay.updatedAt,
                    payloadJSON: try encoder.encode(pay)
                )
            )
        }

        for (index, rule) in snapshot.rules.enumerated() {
            syncContext.insert(
                SDCategoryLearningRule(
                    recordId: rule.id,
                    ordinal: index,
                    targetTypeRaw: rule.targetType.rawValue,
                    normalizedName: rule.normalizedName,
                    categoryId: rule.categoryId,
                    payloadJSON: try encoder.encode(rule),
                    updatedAt: now
                )
            )
        }

        for (index, override) in snapshot.ruleOverrides.enumerated() {
            syncContext.insert(
                SDCategoryRuleOverride(
                    recordId: "\(override.targetType.rawValue):\(override.normalizedName)",
                    ordinal: index,
                    targetTypeRaw: override.targetType.rawValue,
                    normalizedName: override.normalizedName,
                    payloadJSON: try encoder.encode(override),
                    updatedAt: now
                )
            )
        }

        let singletons: [(String, Data)] = [
            ("service-state", try encoder.encode(snapshot.serviceState)),
            ("ledger-writes", try encoder.encode(snapshot.ledgerWriteState)),
            ("master-writes", try encoder.encode(snapshot.masterWriteState)),
            ("settings", try encoder.encode(snapshot.settings)),
            ("monthly-settings", try encoder.encode(snapshot.monthlySettings)),
            ("native-budgets", try encoder.encode(snapshot.nativeBudgets)),
        ]
        for (key, payload) in singletons {
            syncContext.insert(SDSingletonState(key: key, payloadJSON: payload, updatedAt: now))
        }

        for artifact in snapshot.artifacts {
            syncContext.insert(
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
            )
        }

        // household-local models (always cloudKitDatabase: .none)
        localContext.insert(
            SDLocalDeviceSettings(
                recordId: "device",
                themeRaw: snapshot.settings.theme.rawValue,
                receiptMaskingEnabled: snapshot.settings.receiptMaskingEnabled,
                updatedAt: now
            )
        )
        for entry in snapshot.provenance {
            localContext.insert(
                SDProvenance(
                    recordId: entry.id,
                    payload: entry.payload,
                    sha256: KMMigrationVerifier.sha256Hex(entry.payload),
                    updatedAt: now
                )
            )
        }

        try syncContext.save()
        try localContext.save()
    }

    private static func readSnapshot(syncContext: ModelContext, localContext: ModelContext) throws -> KMLegacySnapshot {
        let decoder = KMJSON.decoder()

        let metas = try syncContext.fetch(FetchDescriptor<SDHouseholdMeta>())
        guard let meta = metas.first else {
            throw KMDataError.invalidData("SwiftDataストアのメタ情報が欠けています。")
        }

        let sdAccounts = try syncContext.fetch(FetchDescriptor<SDAccount>(sortBy: [SortDescriptor(\.ordinal)]))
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

        let sdGroups = try syncContext.fetch(FetchDescriptor<SDCategoryGroup>(sortBy: [SortDescriptor(\.ordinal)]))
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

        let sdCategories = try syncContext.fetch(FetchDescriptor<SDCategory>(sortBy: [SortDescriptor(\.ordinal)]))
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

        let sdPayees = try syncContext.fetch(FetchDescriptor<SDPayee>(sortBy: [SortDescriptor(\.ordinal)]))
        let payees = sdPayees.map { KMPayee(id: $0.recordId, name: $0.name, transferAccountId: $0.transferAccountId) }

        let sdTransactions = try syncContext.fetch(FetchDescriptor<SDTransaction>(sortBy: [SortDescriptor(\.ordinal)]))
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

        let sdReceipts = try syncContext.fetch(FetchDescriptor<SDReceipt>(sortBy: [SortDescriptor(\.ordinal)]))
        let receipts = try sdReceipts.map { try decoder.decode(KMReceipt.self, from: $0.payloadJSON) }

        let sdDrafts = try syncContext.fetch(FetchDescriptor<SDReceiptDraft>(sortBy: [SortDescriptor(\.ordinal)]))
        let draftPairs = try sdDrafts.map { ($0.recordId, try decoder.decode(KMLocalRecord<KMReceiptDraft>.self, from: $0.payloadJSON)) }
        let receiptDrafts = try Dictionary(
            kmUniqueKeysWithValues: draftPairs,
            onDuplicate: KMDataError.invalidData("SwiftDataの下書き記録が重複しています。")
        )

        let sdImports = try syncContext.fetch(FetchDescriptor<SDStatementImport>(sortBy: [SortDescriptor(\.ordinal)]))
        let imports = try sdImports.map { try decoder.decode(KMLocalRecord<KMStatementImport>.self, from: $0.payloadJSON) }

        let sdStatements = try syncContext.fetch(FetchDescriptor<SDStatementTransaction>(sortBy: [SortDescriptor(\.ordinal)]))
        let statements = try sdStatements.map { try decoder.decode(KMStatementTransaction.self, from: $0.payloadJSON) }

        let sdRuns = try syncContext.fetch(FetchDescriptor<SDReconciliationRun>(sortBy: [SortDescriptor(\.ordinal)]))
        let runs = try sdRuns.map { try decoder.decode(KMReconciliationRun.self, from: $0.payloadJSON) }

        let sdResolutions = try syncContext.fetch(FetchDescriptor<SDReconciliationResolution>(sortBy: [SortDescriptor(\.ordinal)]))
        let resolutions = try sdResolutions.map { try decoder.decode(KMReconciliationResolution.self, from: $0.payloadJSON) }

        let sdSuspected = try syncContext.fetch(FetchDescriptor<SDSuspectedStatement>(sortBy: [SortDescriptor(\.ordinal)]))
        let suspected = sdSuspected.map { KMSuspectedStatement(statementId: $0.statementId, markedAt: $0.markedAt) }

        let sdRecurring = try syncContext.fetch(FetchDescriptor<SDRecurringTransaction>(sortBy: [SortDescriptor(\.ordinal)]))
        let recurring = try sdRecurring.map { try decoder.decode(KMRecurringTransaction.self, from: $0.payloadJSON) }

        let sdPayroll = try syncContext.fetch(FetchDescriptor<SDPayrollRecord>(sortBy: [SortDescriptor(\.ordinal)]))
        let payroll = try sdPayroll.map { try decoder.decode(KMPayrollRecord.self, from: $0.payloadJSON) }

        let sdRules = try syncContext.fetch(FetchDescriptor<SDCategoryLearningRule>(sortBy: [SortDescriptor(\.ordinal)]))
        let rules = try sdRules.map { try decoder.decode(KMCategoryLearningRule.self, from: $0.payloadJSON) }

        let sdOverrides = try syncContext.fetch(FetchDescriptor<SDCategoryRuleOverride>(sortBy: [SortDescriptor(\.ordinal)]))
        let ruleOverrides = try sdOverrides.map { try decoder.decode(KMCategoryRuleOverride.self, from: $0.payloadJSON) }

        let sdSingletons = try syncContext.fetch(FetchDescriptor<SDSingletonState>())
        let singletonMap = Dictionary(uniqueKeysWithValues: sdSingletons.map { ($0.key, $0.payloadJSON) })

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

        if let device = try localContext.fetch(FetchDescriptor<SDLocalDeviceSettings>()).first {
            if let theme = KMThemePreference(rawValue: device.themeRaw) {
                settings.theme = theme
            }
            settings.receiptMaskingEnabled = device.receiptMaskingEnabled
        }

        let sdArtifacts = try syncContext.fetch(FetchDescriptor<SDArtifact>(sortBy: [SortDescriptor(\.recordId)]))
        let artifacts: [KMBackupArtifact] = try sdArtifacts.map { row in
            let metadata = try decoder.decode(KMBackupManifest.Raw.self, from: row.metadataJSON)
            return KMBackupArtifact(metadata: metadata, data: row.payload)
        }

        let sdProvenance = try localContext.fetch(FetchDescriptor<SDProvenance>(sortBy: [SortDescriptor(\.recordId)]))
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
        let snapshot = try Self.readSnapshot(syncContext: syncContainer.mainContext, localContext: localContainer.mainContext)
        let store = snapshot.toInMemoryStore()
        cachedStore = store
        cachedRevision = snapshot.revision
        return (store, snapshot.revision)
    }

    private func commitWorkingCopy(_ working: KMInMemoryStore, currentRevision: Int) throws -> Int {
        guard currentRevision < Int.max else { throw KMDataError.invalidData("端末DBの世代番号が上限です。") }
        let nextRevision = currentRevision + 1

        // Merge existing retained artifacts with newly staged pendingArtifacts.
        let existingSnapshot = try Self.readSnapshot(syncContext: syncContainer.mainContext, localContext: localContainer.mainContext)
        var artifactMap = Dictionary(uniqueKeysWithValues: existingSnapshot.artifacts.map { ($0.metadata.id, $0) })
        for artifact in working.pendingArtifacts {
            artifactMap[artifact.metadata.id] = artifact
        }
        let retained = working.artifactIds
            .union(working.pendingArtifacts.map(\.metadata.id))
            .union(working.imageValues.keys)
        let finalArtifacts = artifactMap.values.filter { retained.contains($0.metadata.id) }

        let nextSnapshot = KMLegacySnapshot(
            from: working,
            artifacts: Array(finalArtifacts),
            provenance: existingSnapshot.provenance,
            revision: nextRevision,
            sourceUserVersion: 4
        )
        try Self.persistSnapshot(
            nextSnapshot,
            legacyProfileId: storageState.legacyProfileId,
            syncContext: syncContainer.mainContext,
            localContext: localContainer.mainContext
        )
        working.artifactIds = Set(finalArtifacts.map(\.metadata.id))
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
                _ = try commitWorkingCopy(working, currentRevision: revision)
            }
            return value
        }
    }

    private func switchActiveContainers(to storeId: UUID, state: KMStorageState) throws {
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: storeId)
        let decision = KMCloudKitGate.resolve(role: .householdSync, state: state, policy: cloudKitPolicy)
        let syncConfig = KMCloudKitGate.makeSyncConfiguration(
            storeDirectory: storeDir,
            role: .householdSync,
            state: state,
            policy: cloudKitPolicy
        )
        let localConfig = KMCloudKitGate.makeLocalConfiguration(storeDirectory: storeDir)
        let nextSync = try ModelContainer(for: KMSwiftDataSchema.syncSchema, configurations: [syncConfig])
        let nextLocal = try ModelContainer(for: KMSwiftDataSchema.localSchema, configurations: [localConfig])
        // Commit the pointer only once both stores have opened. No throwing work after this point.
        try state.saveAtomically(to: baseDirectory)
        syncContainer = nextSync
        localContainer = nextLocal
        activeStoreId = storeId
        storageState = state
        syncCloudKitDecision = decision
        discardCache()
    }

    // MARK: - KMHouseholdBackupStore

    func exportNativeBackup() async throws -> URL {
        try await serialized {
            defer { discardCache() }
            let timestamp = Date()
            let snapshot = try Self.readSnapshot(syncContext: syncContainer.mainContext, localContext: localContainer.mainContext)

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
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("KakeiMatch-\(UUID().uuidString).kmib")
            try await Task.detached(priority: .userInitiated) {
                let artifactPairs = try KMBackupSnapshotBuilder.stripArtifactsInPlace(at: snapshotURL)
                let sqliteData = try Data(contentsOf: snapshotURL, options: [.mappedIfSafe])
                let archive = try KMNativeBackup.package(database: sqliteData, artifacts: artifactPairs, exportedAt: timestamp)
                try archive.write(to: output, options: .atomic)
            }.value

            // Record lastExportAt in SwiftData.
            do {
                let (base, revision) = try ensureLoaded()
                let working = base.operationCopy()
                working.settingsValue.lastExportAt = timestamp
                _ = try commitWorkingCopy(working, currentRevision: revision)
            } catch {
                try? FileManager.default.removeItem(at: output)
                throw error
            }
            return output
        }
    }

    /// Preview and restore validate the same legacy and native formats without touching live stores.
    static func decodeBackup(_ url: URL) throws -> (snapshot: KMLegacySnapshot, exportedAt: Date) {
        let file = try Data(contentsOf: url, options: [.mappedIfSafe])
        let magic = Data(file.prefix(8))

        let exportedAt: Date
        let importedSnapshot: KMLegacySnapshot

        if KMNativeBackup.isNativeBackup(prefix: magic) {
            let backup = try KMNativeBackup.read(url: url)
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let dbURL = tempDir.appendingPathComponent("incoming.sqlite")
            try backup.database.write(to: dbURL, options: [.atomic])
            if backup.formatVersion == KMNativeBackup.formatVersion {
                let incoming = try KMStoreDatabase(url: dbURL)
                _ = try incoming.rehydrateArtifacts(from: backup.artifacts)
            }
            exportedAt = backup.exportedAt
            importedSnapshot = try KMLegacySQLiteReader.read(snapshotSQLiteURL: dbURL)
        } else {
            guard magic == Data("KMATCHB1".utf8) else { throw KMPortableBackup.invalid() }
            let backup = try KMPortableBackup.read(url: url)
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let working = try KMActualImport.project(backup: backup, staging: tempDir)
            exportedAt = backup.manifest.exportedAt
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
        return (importedSnapshot, exportedAt)
    }

    func importBackup(from url: URL) async throws {
        try await serialized {
            defer { discardCache() }
            let currentDevice = try Self.readSnapshot(syncContext: syncContainer.mainContext, localContext: localContainer.mainContext).settings
            var importedSnapshot = try Self.decodeBackup(url).snapshot
            importedSnapshot.settings.theme = currentDevice.theme
            importedSnapshot.settings.receiptMaskingEnabled = currentDevice.receiptMaskingEnabled

            let newStoreId = UUID()
            let targetDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: newStoreId)
            do {
                try Self.writeStagingSnapshot(importedSnapshot, legacyProfileId: storageState.legacyProfileId, to: targetDir)
                let readback = try Self.readStagingSnapshot(from: targetDir)
                let report = try KMMigrationVerifier.verify(source: importedSnapshot, target: readback)
                guard report.passed else {
                    throw KMDataError.invalidData("復元した記録の読み戻し照合に失敗しました。")
                }
                let nextState = storageState.switchingSwiftDataStore(to: newStoreId)
                try switchActiveContainers(to: newStoreId, state: nextState)
            } catch {
                try? FileManager.default.removeItem(at: targetDir)
                throw error
            }
        }
    }

    private func retainedDirectory(_ id: UUID) throws -> URL {
        let directory = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: baseDirectory, storeId: id)
        for file in [KMSwiftDataSchema.syncStoreFileName, KMSwiftDataSchema.localStoreFileName] {
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path) else {
                throw KMDataError.notFound("保存済みの家計簿が見つかりません。")
            }
        }
        return directory
    }

    func backupGenerations() async -> [KMBackupGenerationSummary] {
        do {
            return try await serialized {
                var ids: [(UUID, KMBackupGenerationSummary.Role)] = [(activeStoreId, .current)]
                if let previous = storageState.previousSwiftDataStoreId { ids.append((previous, .previous)) }
                for id in storageState.olderSwiftDataStoreIds ?? [] { ids.append((id, .older)) }
                var seen = Set<UUID>()
                var result: [KMBackupGenerationSummary] = []
                for (id, role) in ids where seen.insert(id).inserted {
                    guard let dir = try? retainedDirectory(id) else { continue }
                    let url = dir.appendingPathComponent(KMSwiftDataSchema.syncStoreFileName)
                    let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    let snapshot: KMLegacySnapshot
                    if role == .current {
                        snapshot = try Self.readSnapshot(syncContext: syncContainer.mainContext, localContext: localContainer.mainContext)
                    } else {
                        guard let saved = try? Self.readStagingSnapshot(from: dir) else { continue }
                        snapshot = saved
                    }
                    let count = snapshot.transactions.filter { $0.kind != .transfer || $0.amountYen < 0 }.count
                    result.append(.init(id: id, role: role, lastUpdatedAt: modified,
                                        transactionCount: count, receiptCount: snapshot.receipts.count))
                }
                return result
            }
        } catch { return [] }
    }

    func returnToPreviousProfile() async throws {
        guard let previous = storageState.previousSwiftDataStoreId else {
            throw KMDataError.notFound("変更前の家計簿がありません。")
        }
        try await switchToProfile(id: previous)
    }

    func switchToProfile(id previousId: UUID) async throws {
        try await serialized {
            defer { discardCache() }
            guard previousId != activeStoreId,
                  previousId == storageState.previousSwiftDataStoreId || (storageState.olderSwiftDataStoreIds ?? []).contains(previousId) else {
                throw KMDataError.notFound("保存済みの家計簿がありません。")
            }
            let prevDir = try retainedDirectory(previousId)
            let currentDevice = try Self.readSnapshot(syncContext: syncContainer.mainContext, localContext: localContainer.mainContext).settings
            let previous = try Self.readStagingSnapshot(from: prevDir)
            if previous.settings.theme != currentDevice.theme
                || previous.settings.receiptMaskingEnabled != currentDevice.receiptMaskingEnabled {
                // Never rewrite a retained household just to carry over device preferences.
                let config = KMCloudKitGate.makeLocalConfiguration(storeDirectory: prevDir)
                let local = try ModelContainer(for: KMSwiftDataSchema.localSchema, configurations: [config])
                let context = local.mainContext
                let existing = try context.fetch(FetchDescriptor<SDLocalDeviceSettings>()).first
                let device = existing ?? SDLocalDeviceSettings()
                if existing == nil { context.insert(device) }
                device.themeRaw = currentDevice.theme.rawValue
                device.receiptMaskingEnabled = currentDevice.receiptMaskingEnabled
                device.updatedAt = Date()
                try context.save()
            }
            let nextState = storageState.switchingSwiftDataStore(to: previousId)
            try switchActiveContainers(to: previousId, state: nextState)
        }
    }

    func originalArtifact(id: String) throws -> Data? {
        let descriptor = FetchDescriptor<SDArtifact>(predicate: #Predicate { $0.recordId == id })
        return try syncContainer.mainContext.fetch(descriptor).first?.payload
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
                    let descriptor = FetchDescriptor<SDProvenance>(predicate: #Predicate { $0.recordId == "actual-budget.zip" })
                    if let actualZIP = try localContainer.mainContext.fetch(descriptor).first?.payload {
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
    func postReceipt(id: String, at timestamp: Date) async throws -> KMReceiptPosting {
        try await access(true) { try await $0.postReceipt(id: id, at: timestamp) }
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
    func adjustBalance(account: KMAccount, to target: Int, on date: KMDate, close: Bool) async throws {
        try await access(true) { try await $0.adjustBalance(account: account, to: target, on: date, close: close) }
    }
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
    func receiptImageCleanupSummary(at timestamp: Date) async throws -> KMReceiptImageRetentionPolicy.CleanupSummary {
        try await access { try await $0.receiptImageCleanupSummary(at: timestamp) }
    }
    func removeRegisteredReceiptImages(at timestamp: Date) async throws -> KMReceiptImageRetentionPolicy.CleanupResult {
        try await access(true) { try await $0.removeRegisteredReceiptImages(at: timestamp) }
    }
    @discardableResult
    func purgeExpiredReceiptImages(excludingReceiptIds: Set<String> = [], at timestamp: Date) async throws -> KMReceiptImageRetentionPolicy.CleanupResult {
        try await serialized {
            let (base, revision) = try ensureLoaded()
            let working = base.operationCopy()
            let outcome = try await working.purgeExpiredReceiptImages(excludingReceiptIds: excludingReceiptIds, at: timestamp)
            guard outcome.didChange else { return outcome }
            _ = try commitWorkingCopy(working, currentRevision: revision)
            return outcome
        }
    }
    func statementImports() async throws -> [KMLocalRecord<KMStatementImport>] { try await access { try await $0.statementImports() } }
    func statementTransactions() async throws -> [KMStatementTransaction] { try await access { try await $0.statementTransactions() } }
    func importStatement(data: Data, provider: KMStatementProvider, at timestamp: Date) async throws -> KMStatementImportResult {
        try await access(true) { try await $0.importStatement(data: data, provider: provider, at: timestamp) }
    }
    func importStatement(data: Data, provider: KMStatementProvider, accountId: String?, at timestamp: Date) async throws -> KMStatementImportResult {
        try await access(true) { try await $0.importStatement(data: data, provider: provider, accountId: accountId, at: timestamp) }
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
    func undoRejectCandidate(statementId: String, receiptId: String) async throws { try await access(true) { try await $0.undoRejectCandidate(statementId: statementId, receiptId: receiptId) } }
    func undoIgnoreStatement(id: String, at timestamp: Date) async throws { try await access(true) { try await $0.undoIgnoreStatement(id: id, at: timestamp) } }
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
            _ = try commitWorkingCopy(working, currentRevision: revision)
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
