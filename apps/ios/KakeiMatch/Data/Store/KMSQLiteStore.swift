import Foundation

/// Device-local repository facade. Reads reuse one published snapshot per active profile; a write
/// changes a disposable copy and publishes it only after a SQLite transaction succeeds. The in-memory
/// adapter remains available for previews/fixtures.
///
/// All scenes receive the same instance from the app composition root. Store operations take one
/// process-wide turn at a time (queued in request order), so a second scene waits for the first
/// scene's commit instead of failing with a transient "busy" error. A write also re-checks the
/// active-profile pointer before COMMIT: a working copy read from a profile that has since been
/// replaced is rolled back rather than written to the superseded database. A profile switch or a
/// revision committed by another connection discards the cached snapshot before the next read.
@MainActor final class KMSQLiteStore: KMHouseholdBackupStore {
    /// `older` keeps every household that a restore pushed out of `previous`, newest first.
    /// A single `previous` slot made the second restore orphan the household from before the first one
    /// on disk with no way back in the UI. Optional so pointers written by older builds still decode,
    /// and so older builds can still read a pointer written by this one (they ignore the extra key).
    struct ProfilePointer: Codable { var current: UUID; var previous: UUID?; var older: [UUID]? = nil }
    let directory: URL
    private let queue = KMSerialQueue()
    private var pointerURL: URL { directory.appendingPathComponent("active.json") }
    // One published snapshot per active profile. Reads reuse it instead of reopening SQLite and
    // decoding every collection; writes mutate a copy and replace it only after COMMIT succeeds.
    private var cachedProfileId: UUID?
    private var cachedDatabase: KMStoreDatabase?
    private var cachedStore: KMInMemoryStore?
    private var cachedRevision: Int?
    private var cachedReconciledSourceIds: (profileId: UUID, sourceIds: KMReconciledSourceIds?)?
    private var cachedReconciledImpact: (profileId: UUID, revision: Int, impact: KMReconciledImportImpact?)?
    static func openDefault() throws -> KMSQLiteStore {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return try KMSQLiteStore(directory: base.appendingPathComponent("KakeiMatch", isDirectory: true))
    }
    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: pointerURL.path) {
            let id = UUID()
            let target = profileDirectory(id)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            do {
                _ = try KMStoreDatabase(url: target.appendingPathComponent("household.sqlite"))
                try publish(ProfilePointer(current: id, previous: nil))
            } catch { try cleanup(target, after: error) }
        }
        let profileId = try profile().current
        let db = try database(profileId: profileId), store = try db.load()
        guard let revision = db.loadedRevision else { throw KMDataError.invalidData("端末DBの世代番号を確認できません。") }
        cachedProfileId = profileId; cachedDatabase = db; cachedStore = store; cachedRevision = revision
    }
    /// Bytes of image payload the published snapshot keeps in memory; a test pins that it does not retain saved images.
    var cachedImageByteCountForTesting: Int { cachedStore?.imageValues.values.reduce(0) { $0 + $1.count } ?? 0 }
    /// Number of SQLite connections opened by this store; a test pins that read-only lookups reuse `cachedDatabase`.
    private(set) var databaseOpenCountForTesting = 0
    /// Invoked after a write transaction commits and the store lock is released (used for relay snapshot auto-push).
    var onWriteCommitted: (@MainActor () -> Void)?
    func profile() throws -> ProfilePointer { try KMJSON.decoder().decode(ProfilePointer.self, from: Data(contentsOf: pointerURL)) }
    var hasPreviousProfile: Bool { (try? profile().previous) != nil }
    var hasOlderProfile: Bool { !((try? profile())?.older ?? []).isEmpty }
    /// Generations a restore must not let fall off the pointer: the old `previous` and everything already behind it.
    /// Nothing is deleted here, so a household stays on disk and reachable until the user removes it deliberately.
    private static func olderAfterRestore(from old: ProfilePointer) -> [UUID]? {
        let kept: [UUID] = (old.previous.map { [$0] } ?? []) + (old.older ?? [])
        return kept.isEmpty ? nil : kept
    }
    private func profileDirectory(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func publish(_ pointer: ProfilePointer) throws {
        try KMJSON.encoder().encode(pointer).write(to: pointerURL, options: .atomic)
    }
    private func database(profileId: UUID? = nil) throws -> KMStoreDatabase {
        let path = profileDirectory(try profileId ?? profile().current).appendingPathComponent("household.sqlite")
        guard FileManager.default.fileExists(atPath: path.path) else { throw KMDataError.notFound("有効な家計簿がありません。保存済みデータを削除しないでください。") }
        let db = try KMStoreDatabase(url: path)
        databaseOpenCountForTesting += 1
        return db
    }
    /// Reuse the open connection for the active profile so read-only lookups avoid reopening SQLite on every call.
    private func activeDatabase(profileId: UUID? = nil) throws -> KMStoreDatabase {
        let targetId = try profileId ?? profile().current
        if let db = cachedDatabase, cachedProfileId == targetId { return db }
        let db = try database(profileId: targetId)
        if cachedProfileId != targetId { discardCache() }
        cachedProfileId = targetId
        cachedDatabase = db
        return db
    }
    /// MainActor already serializes synchronous work, but an `await` inside an operation can hand
    /// the actor to another scene. The queue keeps that second scene waiting in arrival order.
    /// Never call a store method from inside an operation body; this lock is not reentrant.
    private func serialized<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        try await queue.run(operation)
    }
    private func discardCache() {
        cachedProfileId = nil; cachedDatabase = nil; cachedStore = nil; cachedRevision = nil
        cachedReconciledSourceIds = nil; cachedReconciledImpact = nil
    }
    /// Return the published snapshot for `profileId`, reloading when the profile changed or another
    /// connection committed a newer revision. The caller must use a working copy before mutating.
    private func cachedSnapshot(profileId: UUID) throws -> (db: KMStoreDatabase, store: KMInMemoryStore, revision: Int) {
        if let db = cachedDatabase, cachedProfileId == profileId, let store = cachedStore, let revision = cachedRevision {
            if try db.revision() == revision { return (db, store, revision) }
            discardCache()
        }
        let db = try activeDatabase(profileId: profileId), store = try db.load()
        guard let revision = db.loadedRevision else { throw KMDataError.invalidData("端末DBの世代番号を確認できません。") }
        cachedProfileId = profileId; cachedDatabase = db; cachedStore = store; cachedRevision = revision
        return (db, store, revision)
    }
    private func access<T>(_ writing: Bool = false, _ action: (KMInMemoryStore) async throws -> T) async throws -> T {
        let value: T = try await serialized {
            let profileId = try profile().current
            let (db, base, revision) = try cachedSnapshot(profileId: profileId)
            // Reads get their own copy too: a repository method can never leak a mutation into the
            // published snapshot. Copy-on-write makes this cheap compared with decoding SQLite rows.
            let working = base.operationCopy()
            let value = try await action(working)
            if writing {
                // The pointer is the profile boundary. If another connection switched profiles,
                // this working copy belongs to the superseded household and must not commit.
                let next = try db.save(working, expectedRevision: revision, ifActive: { try self.profile().current == profileId })
                // `save` committed the payloads to SQLite and receipts read them by ID, so holding the bytes
                // here would keep every saved image in memory for the life of the process.
                working.imageValues = [:]
                cachedProfileId = profileId; cachedDatabase = db; cachedStore = working; cachedRevision = next
            }
            return value
        }
        if writing {
            onWriteCommitted?()
        }
        return value
    }
    /// No merging: validate into a new profile, verify persisted bytes, then atomically replace one pointer.
    /// Both the old profile and its credentials-independent household remain available for undo.
    func importBackup(from url: URL) async throws {
        try await serialized {
            // The active pointer may move; never serve the previous profile from cache afterwards.
            defer { discardCache() }
            let file = try Data(contentsOf: url, options: [.mappedIfSafe])
            let magic = Data(file.prefix(8))
            // Native `.kmib`: v1 container (KMIOB001) or v2 ZIP; both go through the same reader and restore.
            if KMNativeBackup.isNativeBackup(prefix: magic) {
                let backup = try KMNativeBackup.read(url: url)
                try importNativeBackup(backup)
                return
            }
            guard magic == Data("KMATCHB1".utf8) else { throw KMPortableBackup.invalid() }
            let backup = try KMPortableBackup.read(url: url)
            let old = try profile(), id = UUID(), target = profileDirectory(id)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            do {
                let working = try KMActualImport.project(backup: backup, staging: target)
                // Appearance and the receipt masking switch are device-local, not imported household data.
                let device = try database(profileId: old.current).load().settingsValue
                working.settingsValue.theme = device.theme
                working.settingsValue.receiptMaskingEnabled = device.receiptMaskingEnabled
                let db = try KMStoreDatabase(url: target.appendingPathComponent("household.sqlite"))
                try db.saveArtifacts(backup.artifacts)
                try db.save(working)
                try db.preserve("actual-budget.zip", data: backup.actualZIP)
                try db.preserve("local-data.json", data: backup.localJSON)
                try db.preserve("manifest.json", data: backup.manifestJSON)
                // Full object and raw-byte readback before publication; hashes are verified by the reader too.
                let readback = try db.load()
                guard try fingerprint(working) == fingerprint(readback), working.serviceState == readback.serviceState else { throw KMDataError.invalidData("復元した記録の読み戻しに失敗しました。") }
                for artifact in backup.artifacts {
                    guard try db.original(artifact.metadata.id) == artifact.data else { throw KMDataError.invalidData("復元した原本の読み戻しに失敗しました。") }
                }
                try publish(ProfilePointer(current: id, previous: old.current, older: Self.olderAfterRestore(from: old)))
            } catch { try cleanup(target, after: error) }
        }
    }
    /// Creates a complete native-only v3 backup (deduplicated originals) off the main thread.
    /// Records `lastExportAt` (generation time); `lastBackupSavedAt` is updated only when share completes.
    func exportNativeBackup() async throws -> URL {
        try await serialized {
            // Export records the generation time in SQLite, so the cached settings are superseded.
            defer { discardCache() }
            let profileId = try profile().current
            let sourceDatabaseURL = profileDirectory(profileId).appendingPathComponent("household.sqlite")
            guard FileManager.default.fileExists(atPath: sourceDatabaseURL.path) else {
                throw KMDataError.notFound("有効な家計簿がありません。保存済みデータを削除しないでください。")
            }
            let timestamp = Date()
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("KakeiMatch-\(UUID().uuidString).kmib")
            try await Task.detached(priority: .userInitiated) {
                try KMBackupSnapshotBuilder.export(sourceDatabaseURL: sourceDatabaseURL, outputURL: output, exportedAt: timestamp)
            }.value
            do {
                let db = try database(profileId: profileId)
                let current = try db.load()
                current.settingsValue.lastExportAt = timestamp
                try db.save(current, ifActive: { try self.profile().current == profileId })
            } catch {
                try? FileManager.default.removeItem(at: output)
                throw error
            }
            return output
        }
    }

    func backupSizeEstimate() async -> KMBackupSizeEstimate? {
        do {
            return try await serialized {
                let profileId = try profile().current
                let dbURL = profileDirectory(profileId).appendingPathComponent("household.sqlite")
                return try activeDatabase(profileId: profileId).backupSizeEstimate(databaseURL: dbURL)
            }
        } catch {
            return nil
        }
    }

    private func importNativeBackup(_ backup: KMNativeBackupContents) throws {
        let old = try profile(), id = UUID(), target = profileDirectory(id)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        do {
            let databaseURL = target.appendingPathComponent("household.sqlite")
            try backup.database.write(to: databaseURL, options: [.atomic])
            let incoming = try KMStoreDatabase(url: databaseURL)
            let preservedArtifacts: [KMBackupArtifact]
            if backup.formatVersion == KMNativeBackup.formatVersion {
                // v3 stores each original payload once in artifacts/<hex>; rehydrate into the new DB before loading.
                preservedArtifacts = try incoming.rehydrateArtifacts(from: backup.artifacts)
            } else {
                preservedArtifacts = try incoming.backupArtifacts()
            }
            let imported = try incoming.load()
            let currentStore = try database().load()
            imported.settingsValue.theme = currentStore.settingsValue.theme
            imported.settingsValue.receiptMaskingEnabled = currentStore.settingsValue.receiptMaskingEnabled
            try incoming.save(imported)
            // Saving the device-local theme prunes removed receipt images; retain CSV originals too.
            try incoming.saveArtifacts(preservedArtifacts)
            let actualArtifacts = try incoming.artifacts()
            guard actualArtifacts.count == backup.artifacts.count else {
                throw KMDataError.invalidData("バックアップ内の原本件数とSQLiteの原本件数が一致しません。")
            }
            let expected = try Dictionary(
                kmUniqueKeysWithValues: actualArtifacts.map { ($0.0, $0.1) },
                onDuplicate: KMDataError.invalidData("バックアップ内の原本IDが重複しています。")
            )
            for (path, bytes) in backup.artifacts {
                guard let encoded = path.split(separator: "/").last,
                      let artifactId = KMNativeBackup.decodeArtifactPath(String(encoded)), expected[artifactId] == bytes else {
                    throw KMDataError.invalidData("バックアップ内の原本とSQLiteの原本を照合できません。")
                }
            }
            let reopened = try KMStoreDatabase(url: databaseURL)
            let verified = try reopened.load()
            guard try fingerprint(imported) == fingerprint(verified) else { throw KMDataError.invalidData("復元した記録の読み戻しに失敗しました。") }
            try publish(ProfilePointer(current: id, previous: old.current, older: Self.olderAfterRestore(from: old)))
        } catch { try cleanup(target, after: error) }
    }
    /// Profile switches take the same turn as repository operations, so no scene can write
    /// through a connection opened before the pointer moves.
    func returnToPreviousProfile() async throws {
        try await serialized {
            // The pointer moves back to the previous household; reload it on the next read.
            defer { discardCache() }
            let value = try profile()
            guard let previous = value.previous else { throw KMDataError.notFound("変更前の家計簿がありません。") }
            try switchProfile(to: previous, from: value,
                              next: ProfilePointer(current: previous, previous: value.current, older: value.older))
        }
    }
    /// Brings back the newest household that is older than `previous`. The previous household moves to the
    /// end of `older` (instead of the front), so repeating this performs a single cycle visiting every
    /// retained household regardless of how many generations exist.
    func returnToOlderProfile() async throws {
        try await serialized {
            defer { discardCache() }
            let value = try profile()
            guard let target = value.older?.first else { throw KMDataError.notFound("さらに前の家計簿がありません。") }
            let rest: [UUID] = Array((value.older ?? []).dropFirst()) + (value.previous.map { [$0] } ?? [])
            try switchProfile(to: target, from: value,
                              next: ProfilePointer(current: target, previous: value.current, older: rest.isEmpty ? nil : rest))
        }
    }
    /// Lists every retained household generation (current, previous, and older) with its timestamp and counts
    /// so the user can pick the exact snapshot to restore instead of cycling blindly.
    func backupGenerations() async -> [KMBackupGenerationSummary] {
        do {
            return try await serialized {
                let value = try profile()
                var entries: [(UUID, KMBackupGenerationSummary.Role)] = [(value.current, .current)]
                if let previous = value.previous { entries.append((previous, .previous)) }
                for id in value.older ?? [] { entries.append((id, .older)) }
                var seen = Set<UUID>()
                var result: [KMBackupGenerationSummary] = []
                for (id, role) in entries where seen.insert(id).inserted {
                    let dbURL = profileDirectory(id).appendingPathComponent("household.sqlite")
                    guard FileManager.default.fileExists(atPath: dbURL.path) else { continue }
                    let mtime = (try? dbURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    let store: KMInMemoryStore
                    if id == cachedProfileId, let cachedStore {
                        store = cachedStore
                    } else if let db = try? KMStoreDatabase(url: dbURL), let loaded = try? db.load() {
                        store = loaded
                    } else {
                        result.append(KMBackupGenerationSummary(id: id, role: role, lastUpdatedAt: mtime, transactionCount: 0, receiptCount: 0))
                        continue
                    }
                    let records = store.transactionValues.filter { $0.kind != .transfer || $0.amountYen < 0 }
                    let receiptCount = store.receiptValues.count
                    result.append(KMBackupGenerationSummary(id: id, role: role, lastUpdatedAt: mtime, transactionCount: records.count, receiptCount: receiptCount))
                }
                return result
            }
        } catch {
            return []
        }
    }
    /// Switches directly to a retained household generation by ID without dropping or overwriting any other generation.
    func switchToProfile(id target: UUID) async throws {
        try await serialized {
            defer { discardCache() }
            let value = try profile()
            guard target != value.current else { return }
            let retained = (value.previous.map { [$0] } ?? []) + (value.older ?? [])
            guard retained.contains(target) else {
                throw KMDataError.notFound("指定した家計簿が見つかりません。")
            }
            let remaining = retained.filter { $0 != target }
            try switchProfile(to: target, from: value,
                              next: ProfilePointer(current: target, previous: value.current, older: remaining.isEmpty ? nil : remaining))
        }
    }
    /// Moves the pointer to an existing household. Device-local appearance and masking settings follow the user,
    /// not the household, so they are copied onto the household being switched to before it is published.
    private func switchProfile(to target: UUID, from value: ProfilePointer, next: ProfilePointer) throws {
        let path = profileDirectory(target).appendingPathComponent("household.sqlite")
        guard FileManager.default.fileExists(atPath: path.path) else { throw KMDataError.notFound("変更前の家計簿が見つかりません。") }
        let targetDB = try KMStoreDatabase(url: path), targetStore = try targetDB.load()
        let device = try database(profileId: value.current).load().settingsValue
        if targetStore.settingsValue.theme != device.theme
            || targetStore.settingsValue.receiptMaskingEnabled != device.receiptMaskingEnabled {
            targetStore.settingsValue.theme = device.theme
            targetStore.settingsValue.receiptMaskingEnabled = device.receiptMaskingEnabled
            try targetDB.save(targetStore)
        }
        try publish(next)
    }
    /// CSVs and images are accessible by portable blob ID, never by an archive-supplied filesystem path.
    func originalArtifact(id: String) throws -> Data? { try activeDatabase().original(id) }
    /// Read-only import provenance for later service projections; NOT the current edited household/export.
    func importedRecords() throws -> [KMPortableRecord] {
        let db = try activeDatabase()
        guard let manifest = try db.provenance("manifest.json"), let local = try db.provenance("local-data.json") else { return [] }
        return try KMBackupSchema.validate(manifest: manifest, local: local).1
    }
    func detectReconciledImportImpact() async -> KMReconciledImportImpact? {
        do {
            return try await serialized {
                let profileId = try profile().current
                let (db, store, revision) = try cachedSnapshot(profileId: profileId)
                if let cached = cachedReconciledImpact, cached.profileId == profileId, cached.revision == revision {
                    return cached.impact
                }
                guard KMReconciledImportDetector.needsProvenanceInspection(transactions: store.transactionValues) else {
                    cachedReconciledImpact = (profileId, revision, nil)
                    return nil
                }
                let sourceIds: KMReconciledSourceIds?
                if let cached = cachedReconciledSourceIds, cached.profileId == profileId {
                    sourceIds = cached.sourceIds
                } else if try db.hasProvenance("actual-budget.zip"),
                          let actualZIP = try db.provenance("actual-budget.zip") {
                    let parsed = try KMActualImport.reconciledSourceIds(actualZIP: actualZIP)
                    cachedReconciledSourceIds = (profileId, parsed)
                    sourceIds = parsed
                } else {
                    cachedReconciledSourceIds = (profileId, nil)
                    sourceIds = nil
                }
                guard let sourceIds else {
                    cachedReconciledImpact = (profileId, revision, nil)
                    return nil
                }
                let impact = KMReconciledImportDetector.detectImpact(
                    profileId: profileId,
                    transactions: store.transactionValues,
                    reconciledRootIds: sourceIds.rootIds,
                    reconciledSplitIds: sourceIds.splitIds
                )
                cachedReconciledImpact = (profileId, revision, impact)
                return impact
            }
        } catch {
            // Fail-safe: detection is read-only and must never block or disrupt existing flows.
            return nil
        }
    }
    private func cleanup(_ target: URL, after error: Error) throws -> Never {
        do { try FileManager.default.removeItem(at: target) }
        catch { throw KMDataError.invalidData("復元に失敗しました。元の家計簿は保持されていますが、一時保存先の削除にも失敗しました。") }
        throw error
    }
    private func fingerprint(_ store: KMInMemoryStore) throws -> Data {
        // Covers every imported projection. Lossless original records remain in provenance.
        struct Snapshot: Encodable {
            var transactions: [KMTransaction]; var accounts: [KMAccount]; var categories: [KMCategory]; var groups: [KMCategoryGroup]
            var receipts: [KMReceipt]; var statements: [KMStatementTransaction]; var imports: [KMLocalRecord<KMStatementImport>]
            var runs: [KMReconciliationRun]; var resolutions: [KMReconciliationResolution]; var payees: [KMPayee]
            var budget: KMMonthlyBudgetSettings; var nativeBudgets: [String: [String: Int]]; var payroll: [KMPayrollRecord]
            var recurring: [KMRecurringTransaction]; var rules: [KMCategoryLearningRule]
            var suspected: [KMSuspectedStatement]; var overrides: [KMCategoryRuleOverride]; var settings: KMAppSettings
            var ledgerWrites: KMLedgerWriteState; var serviceState: KMServiceState; var masterWrites: KMMasterWriteState
            var drafts: [KMLocalRecord<KMReceiptDraft>]
        }
        let encoder = KMJSON.encoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Snapshot(transactions: store.transactionValues, accounts: store.accountValues, categories: store.categoryValues,
            groups: store.groupValues, receipts: store.receiptValues,
            statements: store.statementValues, imports: store.importValues,
            runs: store.runValues, resolutions: store.resolutionValues, payees: store.payeeValues, budget: store.monthlySettings,
            nativeBudgets: store.nativeBudgets, payroll: store.payrollValues, recurring: store.recurringValues, rules: store.ruleValues,
            suspected: store.suspectedValues, overrides: store.ruleOverrides, settings: store.settingsValue,
            ledgerWrites: store.ledgerWriteState, serviceState: store.serviceState, masterWrites: store.masterWriteState,
            drafts: store.receiptDraftValues.sorted { $0.key < $1.key }.map(\.value)))
    }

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
    func saveRelayTransactions(_ rows: [KMTransaction], payees: [KMPayee]) async throws -> KMTransaction {
        try await access(true) { try await $0.saveRelayTransactions(rows, payees: payees) }
    }
    func restoreRelayTransactions(_ rows: [KMTransaction]) async throws {
        try await access(true) { try await $0.restoreRelayTransactions(rows) }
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
    /// Images are read by portable blob ID on demand; the published snapshot holds IDs only.
    func receiptImage(blobId: String) async throws -> Data? {
        try await serialized { try activeDatabase().original(blobId) }
    }
    func saveReceiptImage(data: Data, contentType: String, replacingReceiptId: String?, at timestamp: Date) async throws -> KMReceipt {
        try await access(true) { try await $0.saveReceiptImage(data: data, contentType: contentType, replacingReceiptId: replacingReceiptId, at: timestamp) }
    }
    func receiptDraft(receiptId: String) async throws -> KMReceiptDraft? { try await access { try await $0.receiptDraft(receiptId: receiptId) } }
    func saveReceiptDraft(_ draft: KMReceiptDraft, receiptId: String, at timestamp: Date) async throws {
        try await serialized {
            let profileId = try profile().current
            let (db, base, revision) = try cachedSnapshot(profileId: profileId)
            let working = base.operationCopy()
            try await working.saveReceiptDraft(draft, receiptId: receiptId, at: timestamp)
            guard let record = working.receiptDraftValues[receiptId] else {
                throw KMDataError.invalidData("下書きの保存内容を確認できませんでした。")
            }
            let next = try db.saveReceiptDraft(record, expectedRevision: revision, ifActive: { try self.profile().current == profileId })
            cachedProfileId = profileId; cachedDatabase = db; cachedStore = working; cachedRevision = next
        }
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
        let result: KMReceiptImageRetentionPolicy.CleanupResult = try await serialized {
            let profileId = try profile().current
            let (db, base, revision) = try cachedSnapshot(profileId: profileId)
            let working = base.operationCopy()
            let outcome = try await working.purgeExpiredReceiptImages(excludingReceiptIds: excludingReceiptIds, at: timestamp)
            guard outcome.didChange else { return outcome }
            let next = try db.save(working, expectedRevision: revision, ifActive: { try self.profile().current == profileId })
            working.imageValues = [:]
            cachedProfileId = profileId; cachedDatabase = db; cachedStore = working; cachedRevision = next
            return outcome
        }
        if result.didChange { onWriteCommitted?() }
        return result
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
            let profileId = try profile().current
            let (db, base, revision) = try cachedSnapshot(profileId: profileId)
            let working = base.operationCopy()
            // Avoid rewriting every collection in SQLite when opening the recurring screen produces no due rows or nextDate change.
            let result = try await working.runRecurringCollectingFailures(through: through, at: timestamp)
            guard result.changed else { return result }
            let next = try db.save(working, expectedRevision: revision, ifActive: { try self.profile().current == profileId })
            working.imageValues = [:]
            cachedProfileId = profileId; cachedDatabase = db; cachedStore = working; cachedRevision = next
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
