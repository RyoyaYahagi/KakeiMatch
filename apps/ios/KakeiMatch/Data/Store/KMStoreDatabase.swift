import Foundation
import SQLite3

/// Native schema v4. Collection rows are domain snapshots, not Actual's CRDT tables.
/// Original portable records and artifacts are retained losslessly, independently of projections.
@MainActor final class KMStoreDatabase {
    let sql: KMSQLite
    /// Revision read by the latest `load()`; `save` compares it unless the caller passes one.
    private(set) var loadedRevision: Int?
    /// Number of `BEGIN IMMEDIATE` migration transactions entered on init; a test pins already-migrated opens skip it.
    private(set) var statementProviderMigrationTransactionCountForTesting = 0
    init(url: URL) throws {
        sql = try KMSQLite(url: url)
        let version = try sql.rows("PRAGMA user_version").first?.int("user_version") ?? -1
        guard (0...4).contains(version) else { throw KMDataError.unsupported("このアプリより新しい端末DBです。データを削除せずアプリを更新してください。") }
        // Only configure writable journaling after the future-version guard has passed.
        try sql.execute("PRAGMA journal_mode=DELETE"); try sql.execute("PRAGMA synchronous=FULL")
        // Overwrite freed image pages as part of the same rollback-safe write.
        try sql.execute("PRAGMA secure_delete=ON")
        if version == 0 {
            guard try sql.rows("SELECT name FROM sqlite_master WHERE type='table'").isEmpty else { throw KMDataError.invalidData("端末DBの構造を確認できません。") }
            try sql.transaction {
                try sql.execute("CREATE TABLE objects (collection TEXT NOT NULL, id TEXT NOT NULL, ordinal INTEGER NOT NULL, json BLOB NOT NULL, PRIMARY KEY(collection,id))")
                try sql.execute("CREATE TABLE artifacts (id TEXT PRIMARY KEY NOT NULL, metadata BLOB NOT NULL, payload BLOB NOT NULL)")
                try sql.execute("CREATE TABLE provenance (id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL)")
                try sql.execute("CREATE TABLE control (id INTEGER PRIMARY KEY CHECK(id=1), revision INTEGER NOT NULL)")
                try sql.execute("INSERT INTO control VALUES(1,0)")
                try sql.execute("PRAGMA user_version=4")
            }
            try save(KMInMemoryStore(budgetId: UUID().uuidString))
        }
        // Refuse malformed existing layouts; never create missing tables in an existing version.
        _ = try sql.rows("SELECT collection,id,ordinal,json FROM objects LIMIT 0")
        _ = try sql.rows("SELECT id,metadata,payload FROM artifacts LIMIT 0")
        _ = try sql.rows("SELECT id,payload FROM provenance LIMIT 0")
        _ = try revision()
        if (1...3).contains(version) {
            try sql.transaction {
                if version == 1 {
                    // Recover imported history, never invent a valid prepared run snapshot.
                    var state = KMServiceState()
                    if let manifest = try provenance("manifest.json"), let local = try provenance("local-data.json") {
                        state = try KMActualImport.serviceState(records: KMBackupSchema.validate(manifest: manifest, local: local).1)
                    }
                    try put("service-state", [state])
                }
                if version <= 2 { try put("ledger-writes", [KMLedgerWriteState()]) }
                var state = try values("master-writes", KMMasterWriteState.self).first ?? KMMasterWriteState()
                // v3 projected opening/error rows into an undated base. Recover dates from retained
                // read-only Actual provenance without replacing any subsequently edited ledger rows.
                if state.balanceEntries.isEmpty, let zip = try provenance("actual-budget.zip") {
                    let imported = try KMActualImport.legacyBalanceEntries(actualZIP: zip)
                    var accounts = try values("accounts", KMAccount.self)
                    for i in accounts.indices {
                        let entries = imported.filter { $0.accountId == accounts[i].id }
                        guard !entries.isEmpty else { continue }
                        let total = try entries.reduce(0) { try KMYen.add($0, $1.amountYen) }
                        guard accounts[i].balanceYen == total else { throw KMDataError.invalidData("開始残高の移行を確認できません。元のDBを保持してください。") }
                        accounts[i].balanceYen = 0; state.balanceEntries += entries
                    }
                    try sql.execute("DELETE FROM objects WHERE collection='accounts'")
                    try put("accounts", accounts)
                }
                try sql.execute("DELETE FROM objects WHERE collection='master-writes'")
                try put("master-writes", [state])
                let current = try revision()
                guard current < Int.max else { throw KMDataError.invalidData("端末DBの世代番号が上限です。") }
                try sql.execute("UPDATE control SET revision=? WHERE id=1", [.integer(current + 1)])
                try sql.execute("PRAGMA user_version=4")
            }
        }
        try migrateStatementProviderDefaults()
    }
    /// One-time, flag-guarded (`KMAppSettings.statementProviderDefaultMigrated`, no schema bump). Fills an unset
    /// `statementProvider` of known credit card accounts from the account name; never overwrites a stored value.
    private func migrateStatementProviderDefaults() throws {
        // Avoid acquiring a BEGIN IMMEDIATE write lock on every connection open once migrated.
        // A missing or malformed settings row is reported by `load()`, not by this migration.
        guard let initial = (try? values("settings", KMAppSettings.self))?.first, !initial.statementProviderDefaultMigrated else { return }
        try sql.transaction {
            statementProviderMigrationTransactionCountForTesting += 1
            // Re-check inside the write transaction so concurrent openers cannot migrate twice.
            guard var settings = (try? values("settings", KMAppSettings.self))?.first, !settings.statementProviderDefaultMigrated else { return }
            let result = KMStatementProviderDefaults.applyingBulkDefaults(to: try values("accounts", KMAccount.self))
            if !result.changedIds.isEmpty {
                try sql.execute("DELETE FROM objects WHERE collection='accounts'")
                try put("accounts", result.accounts)
            }
            settings.statementProviderDefaultMigrated = true
            try sql.execute("DELETE FROM objects WHERE collection='settings'")
            try put("settings", [settings])
            let current = try revision()
            guard current < Int.max else { throw KMDataError.invalidData("端末DBの世代番号が上限です。") }
            try sql.execute("UPDATE control SET revision=? WHERE id=1", [.integer(current + 1)])
        }
    }
    private func values<T: Decodable>(_ collection: String, _: T.Type) throws -> [T] {
        let decoder = KMJSON.decoder()
        return try sql.rows("SELECT json FROM objects WHERE collection=? ORDER BY ordinal", [.text(collection)]).map {
            guard let data = $0.data("json") else { throw KMDataError.invalidData("端末DBの記録が不正です。") }
            return try decoder.decode(T.self, from: data)
        }
    }
    private func singleton<T: Decodable>(_ collection: String, _: T.Type) throws -> T {
        let rows = try values(collection, T.self)
        guard rows.count == 1, let value = rows.first else { throw KMDataError.invalidData("端末DBの設定が欠けています。") }; return value
    }
    func revision() throws -> Int {
        guard let value = try sql.rows("SELECT revision FROM control WHERE id=1").first?.int("revision"), value >= 0 else { throw KMDataError.invalidData("端末DBの世代番号が不正です。") }; return value
    }
    func load() throws -> KMInMemoryStore { try sql.transaction { try loadSnapshot() } }
    private func loadSnapshot() throws -> KMInMemoryStore {
        // Read all collections at one revision; compare again inside the eventual write transaction.
        loadedRevision = try revision()
        let settings = try singleton("monthly-settings", KMMonthlyBudgetSettings.self)
        let store = KMInMemoryStore(transactions: try values("transactions", KMTransaction.self), accounts: try values("accounts", KMAccount.self),
            categories: try values("categories", KMCategory.self), groups: try values("groups", KMCategoryGroup.self),
            receipts: try values("receipts", KMReceipt.self), budgetId: settings.budgetId)
        store.payeeValues = try values("payees", KMPayee.self)
        store.receiptDraftValues = try Dictionary(
            kmUniqueKeysWithValues: try values("receipt-drafts", KMLocalRecord<KMReceiptDraft>.self).map { ($0.id, $0) },
            onDuplicate: KMDataError.invalidData("端末DBの下書き記録が重複しています。")
        )
        store.importValues = try values("imports", KMLocalRecord<KMStatementImport>.self)
        store.statementValues = try values("statements", KMStatementTransaction.self)
        store.runValues = try values("runs", KMReconciliationRun.self)
        store.resolutionValues = try values("resolutions", KMReconciliationResolution.self)
        store.suspectedValues = try values("suspected", KMSuspectedStatement.self)
        store.recurringValues = try values("recurring", KMRecurringTransaction.self)
        store.payrollValues = try values("payroll", KMPayrollRecord.self)
        store.ruleValues = try values("rules", KMCategoryLearningRule.self)
        store.ruleOverrides = try values("rule-overrides", KMCategoryRuleOverride.self)
        store.serviceState = try singleton("service-state", KMServiceState.self)
        store.ledgerWriteState = try singleton("ledger-writes", KMLedgerWriteState.self)
        store.masterWriteState = try singleton("master-writes", KMMasterWriteState.self)
        store.settingsValue = try singleton("settings", KMAppSettings.self)
        store.monthlySettings = settings
        store.nativeBudgets = try singleton("native-budgets", [String: [String: Int]].self)
        // Receipt images and CSV originals are read by ID only when a screen, AI send, or backup
        // needs them. Decoding every payload here made each read open the whole household.
        store.artifactIds = Set(try sql.rows("SELECT id FROM artifacts").map { try $0.required("id") })
        return store
    }
    private func put<T: Encodable>(_ collection: String, _ values: [T]) throws {
        try putKeyed(collection, values.enumerated().map { (String($0.offset), $0.element) })
    }
    private func putKeyed<T: Encodable>(_ collection: String, _ values: [(String, T)]) throws {
        let encoder = KMJSON.encoder()
        let rows = try values.enumerated().map { index, entry in
            [KMSQLite.Value.text(collection), .text(entry.0), .integer(index), .blob(try encoder.encode(entry.1))]
        }
        try sql.executeMany("INSERT INTO objects(collection,id,ordinal,json) VALUES(?,?,?,?)", rows)
    }
    /// Commit the entire multi-repository change or nothing. No published in-memory mutation precedes COMMIT.
    /// `expectedRevision` defaults to the revision read by `load()`; a cache passes its own revision so a
    /// write from another connection is rejected instead of overwriting it.
    /// `ifActive` is checked inside the transaction, immediately before COMMIT, so a working copy
    /// read before a profile switch cannot land in the superseded household database.
    @discardableResult
    func save(_ store: KMInMemoryStore, expectedRevision: Int? = nil, ifActive: (() throws -> Bool)? = nil) throws -> Int {
        var nextRevision = 0
        var committedArtifactIds: Set<String> = []
        try sql.transaction {
            let current = try revision()
            if let expected = expectedRevision ?? loadedRevision {
                guard expected == current else { throw KMDataError.invalidData("別の操作で家計簿が更新されました。再読み込みしてから保存してください。") }
            }
            guard current < Int.max else { throw KMDataError.invalidData("端末DBの世代番号が上限です。") }
            nextRevision = current + 1
            try sql.execute("UPDATE control SET revision=? WHERE id=1", [.integer(nextRevision)])
            try sql.execute("DELETE FROM objects")
            try put("transactions", store.transactionValues); try put("accounts", store.accountValues)
            try put("categories", store.categoryValues); try put("groups", store.groupValues); try put("payees", store.payeeValues)
            try put("receipts", store.receiptValues)
            try putKeyed("receipt-drafts", store.receiptDraftValues.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
            try put("imports", store.importValues); try put("statements", store.statementValues)
            try put("runs", store.runValues); try put("resolutions", store.resolutionValues); try put("suspected", store.suspectedValues)
            try put("recurring", store.recurringValues); try put("payroll", store.payrollValues)
            try put("rules", store.ruleValues); try put("rule-overrides", store.ruleOverrides)
            try put("service-state", [store.serviceState])
            try put("ledger-writes", [store.ledgerWriteState])
            try put("master-writes", [store.masterWriteState])
            for artifact in store.pendingArtifacts {
                try sql.execute("INSERT OR REPLACE INTO artifacts(id,metadata,payload) VALUES(?,?,?)", [.text(artifact.metadata.id),
                    .blob(try KMJSON.encoder().encode(artifact.metadata)), .blob(artifact.data)])
            }
            try put("settings", [store.settingsValue]); try put("monthly-settings", [store.monthlySettings]); try put("native-budgets", [store.nativeBudgets])
            // Draft deletion also removes its image in the same transaction; imported CSVs remain intact.
            // Retention follows IDs, not loaded payloads: a snapshot that lazily reads images must not
            // prune artifacts it has never opened.
            let retained = store.artifactIds
                .union(store.pendingArtifacts.map(\.metadata.id))
                .union(store.imageValues.keys)
            for row in try sql.rows("SELECT id FROM artifacts") {
                let id = try row.required("id")
                if retained.contains(id) { committedArtifactIds.insert(id) }
                else { try sql.execute("DELETE FROM artifacts WHERE id=?", [.text(id)]) }
            }
            if let ifActive, try !ifActive() { throw KMDataError.staleProfile }
        }
        loadedRevision = nextRevision
        store.artifactIds = committedArtifactIds
        store.pendingArtifacts = []
        return nextRevision
    }
    /// Persist a single receipt draft row without rewriting the rest of `objects`.
    /// Preserves revision checks, active-profile guard, and v4 schema / `.kmib` compatibility.
    @discardableResult
    func saveReceiptDraft(_ record: KMLocalRecord<KMReceiptDraft>, expectedRevision: Int? = nil, ifActive: (() throws -> Bool)? = nil) throws -> Int {
        var nextRevision = 0
        let payload = try KMJSON.encoder().encode(record)
        try sql.transaction {
            let current = try revision()
            if let expected = expectedRevision ?? loadedRevision {
                guard expected == current else { throw KMDataError.invalidData("別の操作で家計簿が更新されました。再読み込みしてから保存してください。") }
            }
            guard current < Int.max else { throw KMDataError.invalidData("端末DBの世代番号が上限です。") }
            nextRevision = current + 1
            try sql.execute("UPDATE control SET revision=? WHERE id=1", [.integer(nextRevision)])
            try sql.execute(
                "INSERT OR REPLACE INTO objects(collection,id,ordinal,json) VALUES('receipt-drafts',?,0,?)",
                [.text(record.id), .blob(payload)]
            )
            if let ifActive, try !ifActive() { throw KMDataError.staleProfile }
        }
        loadedRevision = nextRevision
        return nextRevision
    }
    func saveArtifacts(_ artifacts: [KMBackupArtifact]) throws {
        try sql.transaction {
            for artifact in artifacts {
                try sql.execute("INSERT OR REPLACE INTO artifacts(id,metadata,payload) VALUES(?,?,?)", [.text(artifact.metadata.id),
                    .blob(try KMJSON.encoder().encode(artifact.metadata)), .blob(artifact.data)])
            }
        }
    }
    func backupArtifacts() throws -> [KMBackupArtifact] {
        try sql.rows("SELECT metadata,payload FROM artifacts ORDER BY id").map {
            guard let metadata = $0.data("metadata"), let payload = $0.data("payload") else {
                throw KMDataError.invalidData("端末DBの原本が不正です。")
            }
            return KMBackupArtifact(metadata: try KMJSON.decoder().decode(KMBackupManifest.Raw.self, from: metadata), data: payload)
        }
    }
    func preserve(_ id: String, data: Data) throws {
        try sql.execute("INSERT INTO provenance(id,payload) VALUES(?,?)", [.text(id), .blob(data)])
    }
    func hasProvenance(_ id: String) throws -> Bool {
        try !sql.rows("SELECT 1 FROM provenance WHERE id = ? LIMIT 1", [.text(id)]).isEmpty
    }
    func provenance(_ id: String) throws -> Data? {
        try sql.rows("SELECT payload FROM provenance WHERE id=?", [.text(id)]).first?.data("payload")
    }
    func original(_ id: String) throws -> Data? {
        try sql.rows("SELECT payload FROM artifacts WHERE id=?", [.text(id)]).first?.data("payload")
    }
    func artifacts() throws -> [(String, Data)] {
        try sql.rows("SELECT id,payload FROM artifacts ORDER BY id").map {
            guard let payload = $0.data("payload") else { throw KMDataError.invalidData("端末DBの原本が不正です。") }
            return (try $0.required("id"), payload)
        }
    }
    func snapshot(to url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { throw KMPortableBackup.invalid() }
        try sql.execute("VACUUM INTO ?", [.text(url.path)])
    }
    /// Reads artifact metadata rows without loading blob payloads (used when rehydrating v3 backups).
    func artifactMetadataRows() throws -> [(String, KMBackupManifest.Raw)] {
        try sql.rows("SELECT id,metadata FROM artifacts ORDER BY id").map {
            let id = try $0.required("id")
            guard let metadata = $0.data("metadata") else {
                throw KMDataError.invalidData("端末DBの原本メタデータが不正です。")
            }
            return (id, try KMJSON.decoder().decode(KMBackupManifest.Raw.self, from: metadata))
        }
    }
    /// Validates and writes payloads from a deduplicated v3 backup back into `artifacts`.
    func rehydrateArtifacts(from archiveArtifacts: [(String, Data)]) throws -> [KMBackupArtifact] {
        let metadataRows = try artifactMetadataRows()
        let metadataById = try Dictionary(
            kmUniqueKeysWithValues: metadataRows,
            onDuplicate: KMDataError.invalidData("バックアップ内の原本IDが重複しています。")
        )
        let payloadPairs: [(String, Data)] = try archiveArtifacts.map { path, bytes in
            guard let encoded = path.split(separator: "/").last,
                  let id = KMNativeBackup.decodeArtifactPath(String(encoded)) else {
                throw KMDataError.invalidData("バックアップ内の原本パスが不正です。")
            }
            return (id, bytes)
        }
        let payloadById = try Dictionary(
            kmUniqueKeysWithValues: payloadPairs,
            onDuplicate: KMDataError.invalidData("バックアップ内の原本IDが重複しています。")
        )
        guard metadataById.count == payloadById.count else {
            throw KMDataError.invalidData("バックアップ内の原本件数とSQLiteの原本件数が一致しません。")
        }
        var reconstructed: [KMBackupArtifact] = []
        reconstructed.reserveCapacity(metadataRows.count)
        for (id, metadata) in metadataRows {
            guard let payload = payloadById[id] else {
                throw KMDataError.invalidData("バックアップ内の原本とSQLiteの原本を照合できません。")
            }
            let sizeMatches = metadata.size.map { payload.count == $0 } ?? true
            let hashMatches = metadata.sha256.map { $0.isEmpty || KMNativeBackup.sha256(payload) == $0 } ?? true
            guard sizeMatches, hashMatches else {
                throw KMDataError.invalidData("バックアップ内の原本とSQLiteの原本を照合できません。")
            }
            reconstructed.append(KMBackupArtifact(metadata: metadata, data: payload))
        }
        try saveArtifacts(reconstructed)
        return reconstructed
    }
    func backupSizeEstimate(databaseURL: URL) throws -> KMBackupSizeEstimate {
        let fileSize = (try? databaseURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let stats = try sql.rows("SELECT COUNT(*) AS cnt, COALESCE(SUM(LENGTH(payload)), 0) AS total, COALESCE(MAX(LENGTH(payload)), 0) AS largest FROM artifacts").first
        let artifactCount = stats?.int("cnt") ?? 0
        let artifactBytes = stats?.int("total") ?? 0
        let largestArtifactBytes = stats?.int("largest") ?? 0
        // v3 strips artifact payloads from household.sqlite, so the DB entry omits them.
        let strippedDBBytes = max(0, fileSize - artifactBytes)
        return KMBackupSizeEstimate(
            databaseBytes: strippedDBBytes,
            artifactBytes: artifactBytes,
            artifactCount: artifactCount,
            estimatedTotalBytes: strippedDBBytes + artifactBytes,
            largestEntryBytes: max(strippedDBBytes, largestArtifactBytes)
        )
    }
}

/// Performs SQLite snapshot (Online Backup API), v3 payload deduplication, ZIP packaging, and atomic write
/// off the main thread. Opens its own temporary C handles and never modifies the live database.
nonisolated enum KMBackupSnapshotBuilder {
    static func export(sourceDatabaseURL: URL, outputURL: URL, exportedAt: Date) throws {
        let tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }
        let snapshotURL = tempDirectory.appendingPathComponent("snapshot.sqlite")
        try copyDatabase(sourceURL: sourceDatabaseURL, destinationURL: snapshotURL)
        let artifacts = try extractAndStripArtifacts(at: snapshotURL)
        let snapshotData = try Data(contentsOf: snapshotURL, options: [.mappedIfSafe])
        let archive = try KMNativeBackup.package(database: snapshotData, artifacts: artifacts, exportedAt: exportedAt)
        try archive.write(to: outputURL, options: .atomic)
    }

    static func stripArtifactsInPlace(at snapshotURL: URL) throws -> [(String, Data)] {
        try extractAndStripArtifacts(at: snapshotURL)
    }

    /// Uses SQLite's Online Backup API so the source connection stays strictly read-only (`query_only=ON`).
    /// (`VACUUM INTO` fails with SQLITE_READONLY when `query_only=ON`.)
    private static func copyDatabase(sourceURL: URL, destinationURL: URL) throws {
        var sourceHandle: OpaquePointer?
        let sourceFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(KMSQLite.openPath(sourceURL), &sourceHandle, sourceFlags, nil) == SQLITE_OK, let sourceHandle else {
            if let sourceHandle { sqlite3_close(sourceHandle) }
            throw KMDataError.invalidData("端末DBを開けません。保存済みデータは削除しないでください。")
        }
        defer { sqlite3_close(sourceHandle) }
        sqlite3_busy_timeout(sourceHandle, 3000)
        sqlite3_limit(sourceHandle, SQLITE_LIMIT_LENGTH, 258 * 1024 * 1024)
        try execSimple(sourceHandle, "PRAGMA trusted_schema=OFF")
        try execSimple(sourceHandle, "PRAGMA query_only=ON")

        var destHandle: OpaquePointer?
        let destFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(KMSQLite.openPath(destinationURL), &destHandle, destFlags, nil) == SQLITE_OK, let destHandle else {
            if let destHandle { sqlite3_close(destHandle) }
            throw KMDataError.invalidData("バックアップ用の複製に失敗しました。")
        }
        defer { sqlite3_close(destHandle) }
        sqlite3_busy_timeout(destHandle, 3000)
        sqlite3_limit(destHandle, SQLITE_LIMIT_LENGTH, 258 * 1024 * 1024)
        try execSimple(destHandle, "PRAGMA trusted_schema=OFF")

        guard let backup = sqlite3_backup_init(destHandle, "main", sourceHandle, "main") else {
            throw KMDataError.invalidData("バックアップ用の複製に失敗しました。")
        }
        let stepCode = sqlite3_backup_step(backup, -1)
        let finishCode = sqlite3_backup_finish(backup)
        guard stepCode == SQLITE_DONE, finishCode == SQLITE_OK else {
            throw KMDataError.invalidData("バックアップ用の複製に失敗しました。")
        }
    }

    private static func extractAndStripArtifacts(at snapshotURL: URL) throws -> [(String, Data)] {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(KMSQLite.openPath(snapshotURL), &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw KMDataError.invalidData("バックアップ用の複製を開けません。")
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 3000)
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, 258 * 1024 * 1024)
        try execSimple(handle, "PRAGMA trusted_schema=OFF")

        var artifacts: [(String, Data)] = []
        do {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT id,payload FROM artifacts ORDER BY id", -1, &statement, nil) == SQLITE_OK,
                  let statement else {
                throw KMDataError.invalidData("バックアップ用の原本読み込みに失敗しました。")
            }
            defer { sqlite3_finalize(statement) }
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW,
                      let idPtr = sqlite3_column_text(statement, 0),
                      let id = String(bytes: UnsafeBufferPointer(start: idPtr, count: Int(sqlite3_column_bytes(statement, 0))), encoding: .utf8),
                      !id.isEmpty,
                      sqlite3_column_type(statement, 1) == SQLITE_BLOB else {
                    throw KMDataError.invalidData("端末DBの原本が不正です。")
                }
                let count = Int(sqlite3_column_bytes(statement, 1))
                let data = sqlite3_column_blob(statement, 1).map { Data(bytes: $0, count: count) } ?? Data()
                artifacts.append((id, data))
            }
        }
        // Strip duplicate payloads from the temporary snapshot only; keep id and metadata intact.
        try execSimple(handle, "UPDATE artifacts SET payload = X''")
        try execSimple(handle, "VACUUM")
        return artifacts
    }

    private static func execSimple(_ handle: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw KMDataError.invalidData("バックアップ処理に失敗しました。")
        }
    }
}

extension Dictionary {
    /// Throws instead of trapping via `fatalError` when external or corrupted input contains duplicate keys.
    init<S: Sequence>(kmUniqueKeysWithValues pairs: S, onDuplicate error: any Error) throws where S.Element == (Key, Value) {
        self.init(minimumCapacity: pairs.underestimatedCount)
        for (key, value) in pairs {
            guard updateValue(value, forKey: key) == nil else {
                throw error
            }
        }
    }
}
