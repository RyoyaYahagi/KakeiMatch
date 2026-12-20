import Foundation

/// Native schema v4. Collection rows are domain snapshots, not Actual's CRDT tables.
/// Original portable records and artifacts are retained losslessly, independently of projections.
@MainActor final class KMStoreDatabase {
    let sql: KMSQLite
    let isReadOnly: Bool
    /// Revision read by the latest `load()`; `save` compares it unless the caller passes one.
    private(set) var loadedRevision: Int?
    /// Number of `BEGIN IMMEDIATE` migration transactions entered on init; a test pins already-migrated opens skip it.
    private(set) var statementProviderMigrationTransactionCountForTesting = 0
    init(url: URL, readOnly: Bool = false) throws {
        self.isReadOnly = readOnly
        sql = try KMSQLite(url: url, readOnly: readOnly)
        let version = try sql.rows("PRAGMA user_version").first?.int("user_version") ?? -1
        guard (0...4).contains(version) else { throw KMDataError.unsupported("このアプリより新しい端末DBです。データを削除せずアプリを更新してください。") }
        if readOnly {
            // Read-only opens must never mutate the legacy SQLite file (PRAGMA journal_mode, schema migration, etc.).
            _ = try sql.rows("SELECT collection,id,ordinal,json FROM objects LIMIT 0")
            _ = try sql.rows("SELECT id,metadata,payload FROM artifacts LIMIT 0")
            _ = try sql.rows("SELECT id,payload FROM provenance LIMIT 0")
            _ = try revision()
            return
        }
        // Only configure writable journaling after the future-version guard has passed.
        try sql.execute("PRAGMA journal_mode=DELETE"); try sql.execute("PRAGMA synchronous=FULL")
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
    func load() throws -> KMInMemoryStore {
        if isReadOnly { return try loadSnapshot() }
        return try sql.transaction { try loadSnapshot() }
    }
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
