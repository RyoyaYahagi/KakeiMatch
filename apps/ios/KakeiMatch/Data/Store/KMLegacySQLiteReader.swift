import Foundation

/// Single lossless provenance entry from the legacy SQLite `provenance` table.
struct KMLegacyProvenanceEntry: Equatable, Sendable {
    var id: String
    var payload: Data
}

/// Complete, normalized (v4-equivalent) snapshot of all 22 collections, artifacts, provenance,
/// control revision, and source schema version extracted from a read-only SQLite snapshot.
struct KMLegacySnapshot: Sendable {
    var transactions: [KMTransaction]
    var accounts: [KMAccount]
    var categories: [KMCategory]
    var groups: [KMCategoryGroup]
    var payees: [KMPayee]
    var receipts: [KMReceipt]
    var receiptDrafts: [String: KMLocalRecord<KMReceiptDraft>]
    var imports: [KMLocalRecord<KMStatementImport>]
    var statements: [KMStatementTransaction]
    var runs: [KMReconciliationRun]
    var resolutions: [KMReconciliationResolution]
    var suspected: [KMSuspectedStatement]
    var recurring: [KMRecurringTransaction]
    var payroll: [KMPayrollRecord]
    var rules: [KMCategoryLearningRule]
    var ruleOverrides: [KMCategoryRuleOverride]
    var serviceState: KMServiceState
    var ledgerWriteState: KMLedgerWriteState
    var masterWriteState: KMMasterWriteState
    var settings: KMAppSettings
    var monthlySettings: KMMonthlyBudgetSettings
    var nativeBudgets: [String: [String: Int]]

    var artifacts: [KMBackupArtifact]
    var provenance: [KMLegacyProvenanceEntry]
    var revision: Int
    var sourceUserVersion: Int
    var normalizedUserVersion: Int = 4

    @MainActor func toInMemoryStore() -> KMInMemoryStore {
        let store = KMInMemoryStore(
            transactions: transactions,
            accounts: accounts,
            categories: categories,
            groups: groups,
            receipts: receipts,
            budgetId: monthlySettings.budgetId
        )
        store.payeeValues = payees
        store.receiptDraftValues = receiptDrafts
        store.importValues = imports
        store.statementValues = statements
        store.runValues = runs
        store.resolutionValues = resolutions
        store.suspectedValues = suspected
        store.recurringValues = recurring
        store.payrollValues = payroll
        store.ruleValues = rules
        store.ruleOverrides = ruleOverrides
        store.serviceState = serviceState
        store.ledgerWriteState = ledgerWriteState
        store.masterWriteState = masterWriteState
        store.settingsValue = settings
        store.monthlySettings = monthlySettings
        store.nativeBudgets = nativeBudgets
        store.artifactIds = Set(artifacts.map(\.metadata.id))
        return store
    }

    @MainActor init(
        from store: KMInMemoryStore,
        artifacts: [KMBackupArtifact],
        provenance: [KMLegacyProvenanceEntry],
        revision: Int,
        sourceUserVersion: Int = 4
    ) {
        self.transactions = store.transactionValues
        self.accounts = store.accountValues
        self.categories = store.categoryValues
        self.groups = store.groupValues
        self.payees = store.payeeValues
        self.receipts = store.receiptValues
        self.receiptDrafts = store.receiptDraftValues
        self.imports = store.importValues
        self.statements = store.statementValues
        self.runs = store.runValues
        self.resolutions = store.resolutionValues
        self.suspected = store.suspectedValues
        self.recurring = store.recurringValues
        self.payroll = store.payrollValues
        self.rules = store.ruleValues
        self.ruleOverrides = store.ruleOverrides
        self.serviceState = store.serviceState
        self.ledgerWriteState = store.ledgerWriteState
        self.masterWriteState = store.masterWriteState
        self.settings = store.settingsValue
        self.monthlySettings = store.monthlySettings
        self.nativeBudgets = store.nativeBudgets
        self.artifacts = artifacts.sorted { $0.metadata.id < $1.metadata.id }
        self.provenance = provenance.sorted { $0.id < $1.id }
        self.revision = revision
        self.sourceUserVersion = sourceUserVersion
        self.normalizedUserVersion = 4
    }

    init(
        transactions: [KMTransaction],
        accounts: [KMAccount],
        categories: [KMCategory],
        groups: [KMCategoryGroup],
        payees: [KMPayee],
        receipts: [KMReceipt],
        receiptDrafts: [String: KMLocalRecord<KMReceiptDraft>],
        imports: [KMLocalRecord<KMStatementImport>],
        statements: [KMStatementTransaction],
        runs: [KMReconciliationRun],
        resolutions: [KMReconciliationResolution],
        suspected: [KMSuspectedStatement],
        recurring: [KMRecurringTransaction],
        payroll: [KMPayrollRecord],
        rules: [KMCategoryLearningRule],
        ruleOverrides: [KMCategoryRuleOverride],
        serviceState: KMServiceState,
        ledgerWriteState: KMLedgerWriteState,
        masterWriteState: KMMasterWriteState,
        settings: KMAppSettings,
        monthlySettings: KMMonthlyBudgetSettings,
        nativeBudgets: [String: [String: Int]],
        artifacts: [KMBackupArtifact],
        provenance: [KMLegacyProvenanceEntry],
        revision: Int,
        sourceUserVersion: Int,
        normalizedUserVersion: Int = 4
    ) {
        self.transactions = transactions
        self.accounts = accounts
        self.categories = categories
        self.groups = groups
        self.payees = payees
        self.receipts = receipts
        self.receiptDrafts = receiptDrafts
        self.imports = imports
        self.statements = statements
        self.runs = runs
        self.resolutions = resolutions
        self.suspected = suspected
        self.recurring = recurring
        self.payroll = payroll
        self.rules = rules
        self.ruleOverrides = ruleOverrides
        self.serviceState = serviceState
        self.ledgerWriteState = ledgerWriteState
        self.masterWriteState = masterWriteState
        self.settings = settings
        self.monthlySettings = monthlySettings
        self.nativeBudgets = nativeBudgets
        self.artifacts = artifacts.sorted { $0.metadata.id < $1.metadata.id }
        self.provenance = provenance.sorted { $0.id < $1.id }
        self.revision = revision
        self.sourceUserVersion = sourceUserVersion
        self.normalizedUserVersion = normalizedUserVersion
    }
}

/// Requirement ①: Strictly read-only SQLite snapshot extraction and loading.
/// Extracts `source-snapshot.sqlite` from the backup directory via `sqlite3_backup_*` and reads it
/// with `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW`, `PRAGMA trusted_schema=OFF`, `PRAGMA query_only=ON`.
@MainActor enum KMLegacySQLiteReader {
    static let snapshotFileName = "source-snapshot.sqlite"

    static func extractSnapshotDatabase(from backupSQLiteURL: URL, stagingDirectory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let destination = stagingDirectory.appendingPathComponent(snapshotFileName)
        do {
            try KMSQLite.copyDatabaseBackup(from: backupSQLiteURL, to: destination)
            return destination
        } catch {
            throw KMMigrationError(
                code: .sqliteSnapshotFailed,
                message: "バックアップSQLiteからのスナップショット抽出に失敗しました。"
            )
        }
    }

    static func read(snapshotSQLiteURL: URL) throws -> KMLegacySnapshot {
        let sql: KMSQLite
        do {
            sql = try KMSQLite(url: snapshotSQLiteURL, readOnly: true)
        } catch {
            throw KMMigrationError(
                code: .legacyReadFailed,
                message: "スナップショットSQLiteを読み取り専用で開けません。"
            )
        }

        let userVersion = (try? sql.rows("PRAGMA user_version").first?.int("user_version")) ?? -1
        if userVersion > 4 {
            throw KMMigrationError(
                code: .unsupportedSchemaVersion,
                message: "未対応の新しいSQLiteスキーマ世代（v\(userVersion)）のため移行を中止しました。元データは保持されています。"
            )
        }
        guard (1...4).contains(userVersion) else {
            throw KMMigrationError(
                code: .legacyReadFailed,
                message: "移行元SQLiteのスキーマ世代が不正です。"
            )
        }

        do {
            // Verify required tables exist without modifying anything.
            _ = try sql.rows("SELECT collection,id,ordinal,json FROM objects LIMIT 0")
            _ = try sql.rows("SELECT id,metadata,payload FROM artifacts LIMIT 0")
            _ = try sql.rows("SELECT id,payload FROM provenance LIMIT 0")
            guard let revision = try sql.rows("SELECT revision FROM control WHERE id=1").first?.int("revision"),
                  revision >= 0 else {
                throw KMMigrationError(code: .legacyReadFailed, message: "control.revision を読み取れません。")
            }

            let decoder = KMJSON.decoder()
            func readValues<T: Decodable>(_ collection: String, _: T.Type) throws -> [T] {
                try sql.rows("SELECT json FROM objects WHERE collection=? ORDER BY ordinal", [.text(collection)]).map { row in
                    guard let data = row.data("json") else {
                        throw KMDataError.invalidData("端末DBの記録が不正です。")
                    }
                    return try decoder.decode(T.self, from: data)
                }
            }
            func readSingleton<T: Decodable>(_ collection: String, _: T.Type) throws -> T {
                let rows = try readValues(collection, T.self)
                guard rows.count == 1, let first = rows.first else {
                    throw KMDataError.invalidData("端末DBの設定（\(collection)）が欠けています。")
                }
                return first
            }

            let transactions = try readValues("transactions", KMTransaction.self)
            var accounts = try readValues("accounts", KMAccount.self)
            let categories = try readValues("categories", KMCategory.self)
            let groups = try readValues("groups", KMCategoryGroup.self)
            let payees = try readValues("payees", KMPayee.self)
            let receipts = try readValues("receipts", KMReceipt.self)
            let draftRows = try readValues("receipt-drafts", KMLocalRecord<KMReceiptDraft>.self)
            let receiptDrafts = try Dictionary(
                kmUniqueKeysWithValues: draftRows.map { ($0.id, $0) },
                onDuplicate: KMDataError.invalidData("端末DBの下書き記録が重複しています。")
            )
            let imports = try readValues("imports", KMLocalRecord<KMStatementImport>.self)
            let statements = try readValues("statements", KMStatementTransaction.self)
            let runs = try readValues("runs", KMReconciliationRun.self)
            let resolutions = try readValues("resolutions", KMReconciliationResolution.self)
            let suspected = try readValues("suspected", KMSuspectedStatement.self)
            let recurring = try readValues("recurring", KMRecurringTransaction.self)
            let payroll = try readValues("payroll", KMPayrollRecord.self)
            let rules = try readValues("rules", KMCategoryLearningRule.self)
            let ruleOverrides = try readValues("rule-overrides", KMCategoryRuleOverride.self)
            let settings = try readSingleton("settings", KMAppSettings.self)
            let monthlySettings = try readSingleton("monthly-settings", KMMonthlyBudgetSettings.self)
            let nativeBudgets = try readSingleton("native-budgets", [String: [String: Int]].self)

            let artifacts: [KMBackupArtifact] = try sql.rows("SELECT id,metadata,payload FROM artifacts ORDER BY id").map { row in
                guard let metadataData = row.data("metadata"), let payload = row.data("payload") else {
                    throw KMDataError.invalidData("端末DBの原本が不正です。")
                }
                let metadata = try decoder.decode(KMBackupManifest.Raw.self, from: metadataData)
                return KMBackupArtifact(metadata: metadata, data: payload)
            }
            let provenance: [KMLegacyProvenanceEntry] = try sql.rows("SELECT id,payload FROM provenance ORDER BY id").map { row in
                let id = try row.required("id")
                guard let payload = row.data("payload") else {
                    throw KMDataError.invalidData("端末DBの原本履歴が不正です。")
                }
                return KMLegacyProvenanceEntry(id: id, payload: payload)
            }
            let provenanceById = Dictionary(uniqueKeysWithValues: provenance.map { ($0.id, $0.payload) })

            // In-memory v1...v3 -> v4 normalization (never writes to SQLite).
            let serviceState: KMServiceState
            if userVersion == 1 {
                if let manifest = provenanceById["manifest.json"], let local = provenanceById["local-data.json"] {
                    serviceState = try KMActualImport.serviceState(records: KMBackupSchema.validate(manifest: manifest, local: local).1)
                } else {
                    serviceState = KMServiceState()
                }
            } else {
                serviceState = try readSingleton("service-state", KMServiceState.self)
            }

            let ledgerWriteState: KMLedgerWriteState
            if userVersion <= 2 {
                ledgerWriteState = KMLedgerWriteState()
            } else {
                ledgerWriteState = try readSingleton("ledger-writes", KMLedgerWriteState.self)
            }

            var masterWriteState: KMMasterWriteState
            if userVersion <= 3 {
                masterWriteState = try readValues("master-writes", KMMasterWriteState.self).first ?? KMMasterWriteState()
                if masterWriteState.balanceEntries.isEmpty, let zip = provenanceById["actual-budget.zip"] {
                    let imported = try KMActualImport.legacyBalanceEntries(actualZIP: zip)
                    for index in accounts.indices {
                        let entries = imported.filter { $0.accountId == accounts[index].id }
                        guard !entries.isEmpty else { continue }
                        let total = try entries.reduce(0) { try KMYen.add($0, $1.amountYen) }
                        guard accounts[index].balanceYen == total else {
                            throw KMDataError.invalidData("開始残高の正規化を確認できません。")
                        }
                        accounts[index].balanceYen = 0
                        masterWriteState.balanceEntries += entries
                    }
                }
            } else {
                masterWriteState = try readSingleton("master-writes", KMMasterWriteState.self)
            }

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
                revision: revision,
                sourceUserVersion: userVersion,
                normalizedUserVersion: 4
            )
        } catch let migrationError as KMMigrationError {
            throw migrationError
        } catch {
            throw KMMigrationError(
                code: .legacyReadFailed,
                message: "移行元データの読み込みに失敗しました。"
            )
        }
    }
}


/// Live snapshot of `active.json` captured at migration start and re-checked immediately before cutover.
enum KMLegacyActivePointerSnapshot: Equatable, Sendable {
    case absent
    case present(
        byteCount: Int,
        sha256: String,
        currentProfileId: UUID,
        previousProfileId: UUID?
    )
}

/// Live source fingerprint combining `active.json` and SQLite `control.revision` for current/previous profiles.
struct KMLegacySourceFingerprint: Equatable, Sendable {
    var activePointer: KMLegacyActivePointerSnapshot
    var controlRevision: Int?
    var previousControlRevision: Int? = nil
}

extension KMLegacySQLiteReader {
    /// Reads `control.revision` directly from a SQLite file without modifying it.
    /// Uses SQLite's read-only connection so uncheckpointed WAL commits are visible,
    /// while harmless WAL checkpoints do not alter the logical revision.
    static func readControlRevision(from sqliteURL: URL) throws -> Int {
        guard FileManager.default.fileExists(atPath: sqliteURL.path) else {
            throw KMMigrationError(
                code: .legacyFileMissing,
                message: "移行元の household.sqlite が見つかりません。"
            )
        }
        let sql: KMSQLite
        do {
            sql = try KMSQLite(url: sqliteURL, readOnly: true)
        } catch {
            throw KMMigrationError(
                code: .legacyReadFailed,
                message: "移行元SQLiteを読み取り専用で開けません。"
            )
        }
        guard let revision = try? sql.rows("SELECT revision FROM control WHERE id=1").first?.int("revision"),
              revision >= 0 else {
            throw KMMigrationError(
                code: .legacyReadFailed,
                message: "移行元SQLiteの control.revision を読み取れません。"
            )
        }
        return revision
    }

    static func captureLiveSourceFingerprint(baseDirectory: URL) throws -> KMLegacySourceFingerprint {
        let fm = FileManager.default
        let activePointerURL = baseDirectory.appendingPathComponent("active.json")
        guard fm.fileExists(atPath: activePointerURL.path) else {
            return KMLegacySourceFingerprint(activePointer: .absent, controlRevision: nil)
        }

        let rawData: Data
        let pointer: KMSQLiteStore.ProfilePointer
        do {
            rawData = try Data(contentsOf: activePointerURL)
            pointer = try KMJSON.decoder().decode(KMSQLiteStore.ProfilePointer.self, from: rawData)
        } catch {
            throw KMMigrationError(
                code: .activePointerMissing,
                message: "移行元の active.json を読み取れません。"
            )
        }

        let sha256 = KMMigrationVerifier.sha256Hex(rawData)
        let pointerSnapshot = KMLegacyActivePointerSnapshot.present(
            byteCount: rawData.count,
            sha256: sha256,
            currentProfileId: pointer.current,
            previousProfileId: pointer.previous
        )

        let liveSQLiteURL = baseDirectory
            .appendingPathComponent(pointer.current.uuidString, isDirectory: true)
            .appendingPathComponent("household.sqlite")
        let revision = try readControlRevision(from: liveSQLiteURL)

        var previousRevision: Int?
        if let previousId = pointer.previous, previousId != pointer.current {
            let previousSQLiteURL = baseDirectory
                .appendingPathComponent(previousId.uuidString, isDirectory: true)
                .appendingPathComponent("household.sqlite")
            if fm.fileExists(atPath: previousSQLiteURL.path) {
                previousRevision = try readControlRevision(from: previousSQLiteURL)
            }
        }

        return KMLegacySourceFingerprint(
            activePointer: pointerSnapshot,
            controlRevision: revision,
            previousControlRevision: previousRevision
        )
    }
}
