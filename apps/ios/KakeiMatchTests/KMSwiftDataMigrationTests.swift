import CryptoKit
import Foundation
import SwiftData
import Testing
@testable import KakeiMatch

@MainActor struct KMSwiftDataMigrationTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("km-sd-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Encodes a `PersistentIdentifier` while its `ModelContainer` is alive so identity comparisons
    /// across reopened containers verify the underlying store UUID, entity, and primary key rather
    /// than coordinator-scoped `NSManagedObjectID` pointer identity.
    private func stablePersistentKey(_ id: PersistentIdentifier) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(id)
        return String(decoding: data, as: UTF8.self)
    }

    private func digestOfFiles(in baseDirectory: URL, profileId: UUID) throws -> [String: (Int, String)] {
        let fm = FileManager.default
        var result: [String: (Int, String)] = [:]
        let activeURL = baseDirectory.appendingPathComponent("active.json")
        if fm.fileExists(atPath: activeURL.path) {
            result["active.json"] = try KMLegacySQLiteBackup.fileDigest(at: activeURL)
        }
        let profileDir = baseDirectory.appendingPathComponent(profileId.uuidString, isDirectory: true)
        for name in ["household.sqlite", "household.sqlite-wal", "household.sqlite-shm", "household.sqlite-journal"] {
            let url = profileDir.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) {
                result[name] = try KMLegacySQLiteBackup.fileDigest(at: url)
            }
        }
        return result
    }

    /// Seeds a rich legacy SQLite store covering accounts, categories, groups, manual expense/income,
    /// transfer, receipt + image artifact + draft, budget settings, recurring, payroll, and settings.
    private func seedLegacyStore(in directory: URL) async throws -> (store: KMSQLiteStore, profileId: UUID) {
        let store = try KMSQLiteStore(directory: directory)
        let now = Date(timeIntervalSince1970: 1_797_123_456)

        try await store.saveCategoryGroup(.init(id: "grp-exp", name: "支出", isIncome: false, categoryIds: ["cat-food", "cat-daily"]))
        try await store.saveCategoryGroup(.init(id: "grp-inc", name: "収入", isIncome: true, categoryIds: ["cat-salary"]))
        try await store.saveCategory(.init(id: "cat-food", name: "食費", isIncome: false, groupName: "支出", groupId: "grp-exp"))
        try await store.saveCategory(.init(id: "cat-daily", name: "日用品", isIncome: false, groupName: "支出", groupId: "grp-exp"))
        try await store.saveCategory(.init(id: "cat-salary", name: "給与", isIncome: true, groupName: "収入", groupId: "grp-inc"))

        try await store.createAccount(
            .init(id: "acc-bank", name: "合成銀行", accountType: .bank),
            startingBalanceYen: 200_000,
            startingDate: KMDate(rawValue: "2026-10-01")
        )
        try await store.createAccount(
            .init(id: "acc-cash", name: "合成現金", accountType: .cash),
            startingBalanceYen: 15_000,
            startingDate: KMDate(rawValue: "2026-10-01")
        )

        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 1_280,
            date: KMDate(rawValue: "2026-10-05"),
            payeeName: "合成スーパー",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "食料品",
            importedId: "mig-exp-1"
        ))
        _ = try await store.saveManual(.init(
            kind: .income,
            amountYen: 280_000,
            date: KMDate(rawValue: "2026-10-10"),
            payeeName: "合成株式会社",
            categoryId: "cat-salary",
            accountId: "acc-bank",
            memo: nil,
            importedId: "mig-inc-1"
        ))
        _ = try await store.saveTransfer(.init(
            amountYen: 30_000,
            date: KMDate(rawValue: "2026-10-12"),
            sourceAccountId: "acc-bank",
            destinationAccountId: "acc-cash",
            memo: "引き出し",
            importedId: "mig-trf-1"
        ))

        // Receipt image artifact + draft
        let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAABQAAAAeCAIAAACjcKk8AAAAHklEQVR4nGM4cekO2YhhVPOo5lHNo5pHNY9qHs6aAZw4xNzPmEv+AAAAAElFTkSuQmCC")!
        let savedReceipt = try await store.saveReceiptImage(
            data: tinyPNG,
            contentType: "image/png",
            replacingReceiptId: nil,
            at: now
        )
        try await store.saveReceiptDraft(
            KMReceiptDraft(
                merchant: "合成ドラッグ",
                purchasedDate: "2026-10-13",
                purchasedTime: "12:30",
                totalAmountText: "980",
                categoryId: "cat-daily",
                accountId: "acc-cash",
                items: [],
                adjustments: [],
                taxAmountText: "89",
                memo: nil,
                excludedFromSpending: false,
                taxes: nil
            ),
            receiptId: savedReceipt.id,
            at: now
        )

        var budget = try await store.budgetSettings()
        budget = try budget.applyingDefaultPlan(totalYen: 120_000, breakdownEnabled: true, allocations: ["cat-food": 70_000, "cat-daily": 50_000])
        try await store.saveBudgetSettings(budget)

        try await store.saveRecurring(KMRecurringTransaction(
            id: "rec-1",
            name: "合成家賃",
            kind: .expense,
            amountYen: 80_000,
            categoryId: "cat-daily",
            accountId: "acc-bank",
            frequency: .monthly,
            startDate: KMDate(rawValue: "2026-10-01"),
            postsTransaction: true,
            nextDate: KMDate(rawValue: "2026-11-01"),
            completed: false,
            editable: true
        ))

        let profileId = try store.profile().current
        return (store, profileId)
    }

    @Test func endToEndMigrationPreservesLegacyFilesVerifiesAllLayersAndIsIdempotent() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (legacyStore, profileId) = try await seedLegacyStore(in: dir)
        let originalTransactions = try await legacyStore.transactions(matching: .init(limit: nil, includeIncomingTransfers: true))
        let originalAccounts = try await legacyStore.accounts(includeClosed: true)
        let originalReceipts = try await legacyStore.receipts()
        let originalBudget = try await legacyStore.budgetSettings()
        let originalDigests = try digestOfFiles(in: dir, profileId: profileId)

        let migrationDate = Date(timeIntervalSince1970: 1_797_200_000)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir, now: migrationDate)

        guard case .migrated(let storeId, let backupDirName, let report) = outcome else {
            Issue.record("Expected .migrated outcome")
            return
        }

        // 1. All 4 verification layers passed
        #expect(report.passed)
        #expect(report.failureCode == nil)
        #expect(report.revisionMatch)
        #expect(report.amountSummaryMatch)
        #expect(report.artifactsBinaryMatch)
        #expect(report.provenanceBinaryMatch)
        #expect(report.referentialIntegrityPassed)
        #expect(report.fingerprintMatches.count == 22)
        #expect(report.fingerprintMatches.values.allSatisfy { $0 })

        // 2. Original SQLite files are byte-for-byte unchanged (Requirement ①)
        let afterDigests = try digestOfFiles(in: dir, profileId: profileId)
        #expect(afterDigests.count == originalDigests.count)
        for (fileName, before) in originalDigests {
            let after = try #require(afterDigests[fileName])
            #expect(after.0 == before.0)
            #expect(after.1 == before.1)
        }

        // 3. Pre-migration backup manifest exists and matches source digests (Requirement ②)
        let backupDir = dir
            .appendingPathComponent(KMLegacySQLiteBackup.backupsDirectoryName, isDirectory: true)
            .appendingPathComponent(backupDirName, isDirectory: true)
        let manifestURL = backupDir.appendingPathComponent(KMLegacyBackupManifest.fileName)
        let manifest = try KMJSON.decoder().decode(KMLegacyBackupManifest.self, from: Data(contentsOf: manifestURL))
        #expect(manifest.legacyProfileId == profileId)
        #expect(manifest.files.contains { $0.fileName == "active.json" })
        #expect(manifest.files.contains { $0.fileName == "household.sqlite" })

        // 4. storage-state.json switched atomically to SwiftData while keeping CloudKit gate .disabled until explicit opt-in
        let storageState = try #require(try KMStorageState.load(from: dir))
        #expect(storageState.activeBackend == .swiftData)
        #expect(storageState.swiftDataStoreId == storeId)
        #expect(storageState.legacyProfileId == profileId)
        #expect(storageState.verificationPassed == true)
        #expect(storageState.cloudKitGate == .disabled)

        // 5. Open KMSwiftDataStore and verify data parity + CloudKit gate behavior
        let sdStore = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        #expect(sdStore.syncCloudKitDecision == .none)
        let migratedTx = try await sdStore.transactions(matching: .init(limit: nil, includeIncomingTransfers: true))
        #expect(migratedTx == originalTransactions)
        #expect(try await sdStore.accounts(includeClosed: true) == originalAccounts)
        #expect(try await sdStore.receipts() == originalReceipts)
        #expect(try await sdStore.budgetSettings() == originalBudget)
        if let blobId = originalReceipts.first?.image?.blobId {
            #expect(try sdStore.originalArtifact(id: blobId) == (try legacyStore.originalArtifact(id: blobId)))
        }

        // CloudKit gate remains .none immediately after migration even if policy is enabled,
        // and activates ONLY after explicit verified opt-in + entitlement + containerID.
        let enabledPolicy = KMCloudKitPolicy(
            isEnabled: true,
            hasEntitlement: true,
            containerIdentifier: "iCloud.jp.kakeimatch.ios"
        )
        #expect(KMCloudKitGate.resolve(role: .householdSync, state: storageState, policy: enabledPolicy) == .none)
        let optedInState = storageState.enablingCloudKitSync(at: migrationDate.addingTimeInterval(60))
        #expect(optedInState.cloudKitGate == .eligible)
        #expect(
            KMCloudKitGate.resolve(role: .householdSync, state: optedInState, policy: enabledPolicy)
                == .privateContainer("iCloud.jp.kakeimatch.ios")
        )
        #expect(KMCloudKitGate.resolve(role: .householdLocal, state: optedInState, policy: enabledPolicy) == .none)

        // 6. Idempotent re-execution is a strict no-op (no extra backup directory created)
        let backupsRoot = dir.appendingPathComponent(KMLegacySQLiteBackup.backupsDirectoryName, isDirectory: true)
        let backupsBeforeRerun = try FileManager.default.contentsOfDirectory(atPath: backupsRoot.path)
        let secondOutcome = try KMSwiftDataMigrator.migrateIfNeeded(
            baseDirectory: dir,
            now: migrationDate.addingTimeInterval(300)
        )
        #expect(secondOutcome == .alreadyMigrated(storeId: storeId))
        let backupsAfterRerun = try FileManager.default.contentsOfDirectory(atPath: backupsRoot.path)
        #expect(backupsAfterRerun == backupsBeforeRerun)
    }

    @Test func backupDigestMismatchAbortsImmediatelyWithoutTouchingStorageState() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (_, profileId) = try await seedLegacyStore(in: dir)
        let originalDigests = try digestOfFiles(in: dir, profileId: profileId)

        let hooks = KMMigrationTestingHooks(
            afterBackupCopy: { backupDir in
                let copied = backupDir.appendingPathComponent("household.sqlite")
                var bytes = try Data(contentsOf: copied)
                bytes[0] ^= 0xFF
                try bytes.write(to: copied, options: .atomic)
            }
        )

        #expect(throws: KMMigrationError.self) {
            _ = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir, hooks: hooks)
        }

        #expect(try KMStorageState.load(from: dir) == nil)
        let migState = try #require(try KMMigrationState.load(from: dir))
        #expect(migState.status == .failed)
        #expect(migState.failureCode == .backupDigestMismatch)

        let afterDigests = try digestOfFiles(in: dir, profileId: profileId)
        #expect(afterDigests["household.sqlite"]?.1 == originalDigests["household.sqlite"]?.1)
    }

    @Test func verificationMismatchSuppressesSwitchAndKeepsLegacySQLiteActive() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (_, profileId) = try await seedLegacyStore(in: dir)
        let originalDigests = try digestOfFiles(in: dir, profileId: profileId)

        // Corrupt a transaction amount inside the staging SwiftData store after write & release.
        let hooks = KMMigrationTestingHooks(
            afterStagingWrite: { stagingSwiftDataDir in
                let config = KMCloudKitGate.makeSyncConfiguration(
                    storeDirectory: stagingSwiftDataDir,
                    role: .migrationStaging,
                    state: KMStorageState.initial(),
                    policy: .disabled
                )
                let container = try ModelContainer(for: KMSwiftDataSchema.syncSchema, configurations: [config])
                let rows = try container.mainContext.fetch(FetchDescriptor<SDTransaction>())
                if let first = rows.first {
                    first.amountYen -= 1
                    try container.mainContext.save()
                }
            }
        )

        do {
            _ = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir, hooks: hooks)
            Issue.record("Expected verification mismatch error")
        } catch let error as KMMigrationError {
            #expect(error.code == .verificationAmountMismatch || error.code == .verificationFingerprintMismatch)
        }

        // storage-state.json MUST NOT be created or switched
        #expect(try KMStorageState.load(from: dir) == nil)

        // Staging directory is cleaned up
        let stagingRoot = dir.appendingPathComponent(KMSwiftDataMigrator.stagingRootName, isDirectory: true)
        let remainingStaging = (try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path)) ?? []
        #expect(remainingStaging.isEmpty)

        // migration-state.json records non-sensitive failure code only (no merchant/account names)
        let rawMigState = try String(contentsOf: KMMigrationState.fileURL(in: dir), encoding: .utf8)
        #expect(!rawMigState.contains("合成スーパー"))
        #expect(!rawMigState.contains("合成銀行"))
        let migState = try #require(try KMMigrationState.load(from: dir))
        #expect(migState.status == .failed)
        #expect(migState.failureCode != nil)

        // Legacy SQLite remains intact and readable
        let afterDigests = try digestOfFiles(in: dir, profileId: profileId)
        #expect(afterDigests["household.sqlite"]?.1 == originalDigests["household.sqlite"]?.1)
        let reopenedLegacy = try KMSQLiteStore(directory: dir)
        #expect(try await reopenedLegacy.transactions(matching: .init(limit: nil)).count >= 3)
    }

    @Test func midMigrationFailureBeforeSwitchKeepsLegacyStoreIntact() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (_, profileId) = try await seedLegacyStore(in: dir)
        let originalDigests = try digestOfFiles(in: dir, profileId: profileId)

        let hooks = KMMigrationTestingHooks(
            beforeAtomicSwitch: {
                throw KMMigrationError(code: .atomicSwitchFailed, message: "simulated failure")
            }
        )

        #expect(throws: KMMigrationError.self) {
            _ = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir, hooks: hooks)
        }

        #expect(try KMStorageState.load(from: dir) == nil)
        let migState = try #require(try KMMigrationState.load(from: dir))
        #expect(migState.status == .failed)
        #expect(migState.failureCode == .atomicSwitchFailed)

        let afterDigests = try digestOfFiles(in: dir, profileId: profileId)
        #expect(afterDigests["household.sqlite"]?.1 == originalDigests["household.sqlite"]?.1)
    }

    // MARK: - Item 1: Pre-cutover Live Source Freshness Guard

    @Test func midMigrationControlRevisionMutationAbortsCutoverAndAllowsCleanRetry() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (_, profileId) = try await seedLegacyStore(in: dir)
        let sqliteURL = dir
            .appendingPathComponent(profileId.uuidString, isDirectory: true)
            .appendingPathComponent("household.sqlite")

        // Mutate control.revision directly in legacy SQLite immediately before atomic switch.
        let hooks = KMMigrationTestingHooks(
            beforeAtomicSwitch: {
                let db = try KMSQLite(url: sqliteURL)
                try db.execute("UPDATE control SET revision = revision + 1 WHERE id = 1;")
            }
        )

        do {
            _ = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir, hooks: hooks)
            Issue.record("Expected .sourceChangedDuringMigration error")
        } catch let error as KMMigrationError {
            #expect(error.code == .sourceChangedDuringMigration)
        }

        // storage-state.json MUST remain untouched (not switched to SwiftData)
        #expect(try KMStorageState.load(from: dir) == nil)
        let migState = try #require(try KMMigrationState.load(from: dir))
        #expect(migState.status == .failed)
        #expect(migState.failureCode == .sourceChangedDuringMigration)

        // Staging and unused swiftdata store directories are cleaned up
        let swiftDataRoot = dir.appendingPathComponent(KMSwiftDataMigrator.swiftDataRootName, isDirectory: true)
        let remainingStores = (try? FileManager.default.contentsOfDirectory(atPath: swiftDataRoot.path)) ?? []
        #expect(remainingStores.isEmpty)

        // Clean retry succeeds and migrates the updated revision
        let retryOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, let report) = retryOutcome else {
            Issue.record("Expected clean retry to succeed")
            return
        }
        #expect(report.passed)
        let finalState = try #require(try KMStorageState.load(from: dir))
        #expect(finalState.activeBackend == .swiftData)
        #expect(finalState.swiftDataStoreId == storeId)
    }

    @Test func midMigrationActivePointerMutationAbortsCutoverAndAllowsCleanRetry() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (_, firstProfileId) = try await seedLegacyStore(in: dir)

        // Create a second valid legacy profile directory on disk (without touching active.json yet)
        let secondTempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: secondTempDir) }
        let (secondSeedStore, secondSeedProfileId) = try await seedLegacyStore(in: secondTempDir)
        let switchedTx = try await secondSeedStore.saveManual(.init(
            kind: .expense,
            amountYen: 4_321,
            date: KMDate(rawValue: "2026-10-20"),
            payeeName: "合成切替先ストア",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "切替後取引",
            importedId: "mig-switch-1"
        ))
        #expect(switchedTx.amountYen == -4_321)
        let secondProfileId = UUID()
        try FileManager.default.copyItem(
            at: secondTempDir.appendingPathComponent(secondSeedProfileId.uuidString, isDirectory: true),
            to: dir.appendingPathComponent(secondProfileId.uuidString, isDirectory: true)
        )

        // Swap active.json mid-migration right before cutover
        let hooks = KMMigrationTestingHooks(
            beforeAtomicSwitch: {
                let updatedPointer = KMSQLiteStore.ProfilePointer(current: secondProfileId, previous: firstProfileId)
                let data = try KMJSON.encoder().encode(updatedPointer)
                try data.write(to: dir.appendingPathComponent("active.json"), options: .atomic)
            }
        )

        do {
            _ = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir, hooks: hooks)
            Issue.record("Expected .sourceChangedDuringMigration error")
        } catch let error as KMMigrationError {
            #expect(error.code == .sourceChangedDuringMigration)
        }
        #expect(try KMStorageState.load(from: dir) == nil)

        // Clean retry now migrates secondProfileId as active and preserves firstProfileId as previous
        let retryOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(_, _, let report) = retryOutcome else {
            Issue.record("Expected clean retry to succeed after pointer change")
            return
        }
        #expect(report.passed)
        let sdStore = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let txs = try await sdStore.transactions(matching: .init(limit: nil, includeIncomingTransfers: true))
        #expect(txs.contains {
            $0.id == switchedTx.id
                && $0.payeeName == "合成切替先ストア"
                && $0.kind == .expense
                && $0.amountYen == -4_321
        })
        #expect(sdStore.hasPreviousProfile)
    }

    // MARK: - Item 2: Preserve & Migrate Legacy "previous" Profile

    @Test func legacyPreviousProfileIsBackedUpMigratedAndRestorableAfterCutover() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Seed initial legacy household ("前の家計簿")
        let (legacyStore, firstProfileId) = try await seedLegacyStore(in: dir)
        let prevSaved = try await legacyStore.saveManual(.init(
            kind: .expense,
            amountYen: 7_777,
            date: KMDate(rawValue: "2026-10-18"),
            payeeName: "合成前の家計簿ショップ",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "復元対象",
            importedId: "prev-unique-1"
        ))
        #expect(prevSaved.amountYen == -7_777)

        // Build a second native backup and import it into legacyStore so active.json.previous == firstProfileId
        let otherDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: otherDir) }
        let (otherStore, _) = try await seedLegacyStore(in: otherDir)
        _ = try await otherStore.saveManual(.init(
            kind: .expense,
            amountYen: 9_999,
            date: KMDate(rawValue: "2026-10-19"),
            payeeName: "合成新しい家計簿ショップ",
            categoryId: "cat-daily",
            accountId: "acc-cash",
            memo: "現行データ",
            importedId: "curr-unique-1"
        ))
        let exportedURL = try await otherStore.exportNativeBackup()
        defer { try? FileManager.default.removeItem(at: exportedURL) }
        try await legacyStore.importBackup(from: exportedURL)

        let pointer = try legacyStore.profile()
        #expect(pointer.previous == firstProfileId)
        #expect(pointer.current != firstProfileId)

        // Migrate to SwiftData
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let activeStoreId, let backupDirName, let report) = outcome else {
            Issue.record("Expected .migrated outcome")
            return
        }
        #expect(report.passed)

        // 1. Pre-migration backup manifest includes previous/household.sqlite
        let manifestURL = dir
            .appendingPathComponent(KMLegacySQLiteBackup.backupsDirectoryName, isDirectory: true)
            .appendingPathComponent(backupDirName, isDirectory: true)
            .appendingPathComponent(KMLegacyBackupManifest.fileName)
        let manifest = try KMJSON.decoder().decode(KMLegacyBackupManifest.self, from: Data(contentsOf: manifestURL))
        #expect(manifest.legacyPreviousProfileId == firstProfileId)
        #expect(manifest.files.contains { $0.fileName == "previous/household.sqlite" })

        // 2. storage-state.json records previousSwiftDataStoreId and legacyPreviousProfileId
        let state = try #require(try KMStorageState.load(from: dir))
        #expect(state.swiftDataStoreId == activeStoreId)
        #expect(state.previousSwiftDataStoreId != nil)
        #expect(state.previousSwiftDataStoreId != activeStoreId)
        #expect(state.legacyPreviousProfileId == firstProfileId)

        // 3. KMSwiftDataStore reports hasPreviousProfile == true and restores previous household cleanly
        let sdStore = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        #expect(sdStore.hasPreviousProfile)
        let beforeRestore = try await sdStore.transactions(matching: .init(limit: nil, includeIncomingTransfers: true))
        #expect(beforeRestore.contains { $0.payeeName == "合成新しい家計簿ショップ" })
        #expect(!beforeRestore.contains { $0.payeeName == "合成前の家計簿ショップ" })

        try await sdStore.returnToPreviousProfile()
        let stateAfterRestore = try #require(try KMStorageState.load(from: dir))
        #expect(stateAfterRestore.legacyProfileId == firstProfileId)
        let afterRestore = try await sdStore.transactions(matching: .init(limit: nil, includeIncomingTransfers: true))
        #expect(afterRestore.contains {
            $0.id == prevSaved.id
                && $0.payeeName == "合成前の家計簿ショップ"
                && $0.kind == .expense
                && $0.amountYen == -7_777
        })
        #expect(!afterRestore.contains { $0.payeeName == "合成新しい家計簿ショップ" })

        // Toggling back returns to the newer household
        #expect(sdStore.hasPreviousProfile)
        try await sdStore.returnToPreviousProfile()
        let afterToggleBack = try await sdStore.transactions(matching: .init(limit: nil, includeIncomingTransfers: true))
        #expect(afterToggleBack.contains { $0.payeeName == "合成新しい家計簿ショップ" })
    }

    // MARK: - Item 3: Diff-Based Persistence & Atomic Household + Local Settings Commit

    @Test func diffUpdatePreservesUnchangedPersistentIdentifiersAndAppliesMinimalChanges() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected .migrated outcome")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        func fetchPersistentIds() throws -> (
            tx: [String: String],
            tombstoneTxIds: Set<String>,
            acc: [String: String],
            meta: String?,
            device: String?
        ) {
            let syncConfig = KMCloudKitGate.makeSyncConfiguration(
                storeDirectory: storeDir,
                role: .migrationStaging,
                state: KMStorageState.initial(),
                policy: .disabled
            )
            let localConfig = KMCloudKitGate.makeLocalConfiguration(storeDirectory: storeDir)
            let container = try ModelContainer(for: KMSwiftDataSchema.combinedSchema, configurations: [syncConfig, localConfig])
            let ctx = ModelContext(container)
            let txs = try ctx.fetch(FetchDescriptor<SDTransaction>())
            let activeTxs = txs.filter { $0.deletedAt == nil }
            let tombstoneIds = Set(txs.filter { $0.deletedAt != nil }.map(\.recordId))
            let accs = try ctx.fetch(FetchDescriptor<SDAccount>())
            let meta = try ctx.fetch(FetchDescriptor<SDHouseholdMeta>()).first.map { try stablePersistentKey($0.persistentModelID) }
            let dev = try ctx.fetch(FetchDescriptor<SDLocalDeviceSettings>()).first.map { try stablePersistentKey($0.persistentModelID) }
            return (
                Dictionary(uniqueKeysWithValues: try activeTxs.map { ($0.recordId, try stablePersistentKey($0.persistentModelID)) }),
                tombstoneIds,
                Dictionary(uniqueKeysWithValues: try accs.map { ($0.recordId, try stablePersistentKey($0.persistentModelID)) }),
                meta,
                dev
            )
        }

        let before = try fetchPersistentIds()
        let sdStore = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)

        // Add one new transaction and edit one existing transaction while leaving others untouched
        let added = try await sdStore.saveManual(.init(
            kind: .expense,
            amountYen: 550,
            date: KMDate(rawValue: "2026-10-15"),
            payeeName: "合成カフェ",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "コーヒー",
            importedId: "diff-add-1"
        ))

        let afterAdd = try fetchPersistentIds()
        #expect(afterAdd.meta == before.meta)
        #expect(afterAdd.device == before.device)
        for (recordId, originalPID) in before.tx {
            #expect(afterAdd.tx[recordId] == originalPID)
        }
        for (recordId, originalPID) in before.acc {
            #expect(afterAdd.acc[recordId] == originalPID)
        }
        #expect(afterAdd.tx[added.id] != nil)

        // Delete the newly added transaction; it becomes a tombstone while previously existing active rows retain their PersistentIdentifier
        try await sdStore.deleteTransaction(id: added.id)
        let afterDelete = try fetchPersistentIds()
        #expect(afterDelete.tx[added.id] == nil)
        #expect(afterDelete.tombstoneTxIds.contains(added.id))
        for (recordId, originalPID) in before.tx {
            #expect(afterDelete.tx[recordId] == originalPID)
        }
    }

    @Test func householdAndDeviceSettingsPersistAtomicallyOnFailureAndSuccess() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        _ = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)

        let sdStore = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let initialSettings = try await sdStore.settings()
        let targetTheme: KMThemePreference = (initialSettings.theme == .dark) ? .light : .dark
        let targetMasking = !initialSettings.receiptMaskingEnabled

        // Inject failure right before single-context commit
        struct SimulatedCommitFailure: Error {}
        sdStore.beforeCommitSaveForTesting = {
            throw SimulatedCommitFailure()
        }

        var updated = initialSettings
        updated.theme = targetTheme
        updated.receiptMaskingEnabled = targetMasking

        await #expect(throws: SimulatedCommitFailure.self) {
            try await sdStore.saveSettings(updated)
        }

        // Reopen from disk to confirm neither household settings nor device-local settings changed
        let reopenedAfterFailure = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let settingsAfterFailure = try await reopenedAfterFailure.settings()
        #expect(settingsAfterFailure.theme == initialSettings.theme)
        #expect(settingsAfterFailure.receiptMaskingEnabled == initialSettings.receiptMaskingEnabled)

        // Clear failure hook and verify both persist together cleanly
        sdStore.beforeCommitSaveForTesting = nil
        try await sdStore.saveSettings(updated)
        let reopenedAfterSuccess = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let settingsAfterSuccess = try await reopenedAfterSuccess.settings()
        #expect(settingsAfterSuccess.theme == targetTheme)
        #expect(settingsAfterSuccess.receiptMaskingEnabled == targetMasking)
    }

    // MARK: - Item 4: CloudKit Opt-In Additive Merge & Remote-Record Preservation

    @Test func enablingCloudKitSyncMergesLocalRecordsWithoutDeletingOtherDeviceRecords() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Local device store (migrated from legacy SQLite)
        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let localStoreId, _, _) = outcome else {
            Issue.record("Expected .migrated outcome")
            return
        }
        let localStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: localStoreId)

        // Target store representing records already synced from another device
        let remoteDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: remoteDir) }
        let remoteSeedDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: remoteSeedDir) }
        let (remoteSeedStore, _) = try await seedLegacyStore(in: remoteSeedDir)
        let remoteOnlyTx = try await remoteSeedStore.saveManual(.init(
            kind: .expense,
            amountYen: 6_540,
            date: KMDate(rawValue: "2026-10-22"),
            payeeName: "合成別端末スーパー",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "別端末で追加",
            importedId: "remote-only-1"
        ))
        let remoteOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: remoteSeedDir)
        guard case .migrated(let remoteStoreId, _, _) = remoteOutcome else {
            Issue.record("Expected remote seed migration to succeed")
            return
        }
        let remoteStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: remoteSeedDir, storeId: remoteStoreId)

        // Add a local-only transaction in localStoreDir
        let localStore = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let localOnlyTx = try await localStore.saveManual(.init(
            kind: .expense,
            amountYen: 2_100,
            date: KMDate(rawValue: "2026-10-23"),
            payeeName: "合成ローカル端末ショップ",
            categoryId: "cat-daily",
            accountId: "acc-cash",
            memo: "ローカル端末で追加",
            importedId: "local-only-1"
        ))

        // Capture remote-only transaction PersistentIdentifier before additive merge
        func fetchSyncTransactions(in storeDirectory: URL) throws -> [String: (amount: Int, pid: String)] {
            let syncConfig = KMCloudKitGate.makeSyncConfiguration(
                storeDirectory: storeDirectory,
                role: .migrationStaging,
                state: KMStorageState.initial(),
                policy: .disabled
            )
            let container = try ModelContainer(for: KMSwiftDataSchema.syncSchema, configurations: [syncConfig])
            let rows = try ModelContext(container).fetch(FetchDescriptor<SDTransaction>())
            return Dictionary(uniqueKeysWithValues: try rows.map { ($0.recordId, ($0.amountYen, try stablePersistentKey($0.persistentModelID))) })
        }

        let remoteBefore = try fetchSyncTransactions(in: remoteStoreDir)
        let remoteOnlyPIDBefore = try #require(remoteBefore[remoteOnlyTx.id]?.pid)

        // Run non-destructive additive merge twice (verifying preservation + idempotency)
        try KMSwiftDataStore.mergeSyncRecords(from: localStoreDir, into: remoteStoreDir)
        try KMSwiftDataStore.mergeSyncRecords(from: localStoreDir, into: remoteStoreDir)

        let remoteAfter = try fetchSyncTransactions(in: remoteStoreDir)
        #expect(remoteAfter[remoteOnlyTx.id]?.amount == -6_540)
        #expect(remoteAfter[remoteOnlyTx.id]?.pid == remoteOnlyPIDBefore)
        #expect(remoteAfter[localOnlyTx.id]?.amount == -2_100)

        // Also verify steady-state commitWorkingCopy preserves a remote-only row injected directly into household-sync.store
        let syncConfig = KMCloudKitGate.makeSyncConfiguration(
            storeDirectory: localStoreDir,
            role: .migrationStaging,
            state: KMStorageState.initial(),
            policy: .disabled
        )
        let directContainer = try ModelContainer(for: KMSwiftDataSchema.syncSchema, configurations: [syncConfig])
        let directContext = ModelContext(directContainer)
        directContext.insert(
            SDTransaction(
                recordId: "ck-remote-tx-1",
                ordinal: 999,
                date: "2026-10-25",
                amountYen: 3_333,
                kindRaw: KMTransactionKind.expense.rawValue,
                payeeName: "合成CloudKit同期店",
                categoryName: "食費",
                accountId: "acc-cash",
                cleared: true,
                excludedFromSpending: false,
                categoryId: "cat-food",
                memo: nil,
                importedId: nil,
                isSplit: false,
                transferAccountId: nil,
                transferId: nil,
                splitsJSON: nil,
                reconciled: false,
                payeeId: nil,
                updatedAt: Date(),
                deletedAt: nil
            )
        )
        try directContext.save()

        // Local save on cached store MUST NOT delete the remote-only CloudKit row
        _ = try await localStore.saveManual(.init(
            kind: .expense,
            amountYen: 440,
            date: KMDate(rawValue: "2026-10-26"),
            payeeName: "合成ローカル追記",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: nil,
            importedId: "local-after-ck-1"
        ))
        let localAfterSave = try fetchSyncTransactions(in: localStoreDir)
        #expect(localAfterSave["ck-remote-tx-1"]?.amount == 3_333)
    }

    // MARK: - Item 5: Fail-Closed When Migrated SwiftData Store Is Missing

    @Test func missingMigratedSwiftDataStoreStopsWithErrorAndDoesNotRemigrateFromLegacySQLite() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected initial migration to succeed")
            return
        }

        let stateBefore = try #require(try KMStorageState.load(from: dir))
        let backupsRoot = dir.appendingPathComponent(KMLegacySQLiteBackup.backupsDirectoryName, isDirectory: true)
        let backupsBefore = try FileManager.default.contentsOfDirectory(atPath: backupsRoot.path)

        // Delete the migrated SwiftData store directory
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        try FileManager.default.removeItem(at: storeDir)

        // Re-running migrateIfNeeded MUST fail closed with .migratedStoreMissing
        do {
            _ = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
            Issue.record("Expected .migratedStoreMissing error")
        } catch let error as KMMigrationError {
            #expect(error.code == .migratedStoreMissing)
        }

        // storage-state.json is unchanged, no new SwiftData store was created, and no extra backup was created
        let stateAfter = try #require(try KMStorageState.load(from: dir))
        #expect(stateAfter == stateBefore)
        let swiftDataRoot = dir.appendingPathComponent(KMSwiftDataMigrator.swiftDataRootName, isDirectory: true)
        let storeDirsAfter = (try? FileManager.default.contentsOfDirectory(atPath: swiftDataRoot.path)) ?? []
        #expect(storeDirsAfter.isEmpty)
        let backupsAfter = try FileManager.default.contentsOfDirectory(atPath: backupsRoot.path)
        #expect(backupsAfter == backupsBefore)

        // Opening KMSwiftDataStore directly also fails with .migratedStoreMissing
        do {
            _ = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
            Issue.record("Expected KMSwiftDataStore.init to fail with .migratedStoreMissing")
        } catch let error as KMMigrationError {
            #expect(error.code == .migratedStoreMissing)
        }
    }

    // MARK: - Item 6: Bounded Backup Reuse & Retention Cap on Repeated Failures

    @Test func repeatedFailedAttemptsWithUnchangedSourceDoNotAccumulateDuplicateBackups() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (_, profileId) = try await seedLegacyStore(in: dir)
        let sqliteURL = dir
            .appendingPathComponent(profileId.uuidString, isDirectory: true)
            .appendingPathComponent("household.sqlite")

        let failingHooks = KMMigrationTestingHooks(
            beforeAtomicSwitch: {
                throw KMMigrationError(code: .atomicSwitchFailed, message: "simulated retry failure")
            }
        )

        let baseTime = Date(timeIntervalSince1970: 1_797_300_000)
        for attempt in 0..<4 {
            #expect(throws: KMMigrationError.self) {
                _ = try KMSwiftDataMigrator.migrateIfNeeded(
                    baseDirectory: dir,
                    now: baseTime.addingTimeInterval(Double(attempt) * 60),
                    hooks: failingHooks
                )
            }
        }

        // Unchanged source MUST reuse the single verified backup directory
        let backupsRoot = dir.appendingPathComponent(KMLegacySQLiteBackup.backupsDirectoryName, isDirectory: true)
        let afterSameSource = try FileManager.default.contentsOfDirectory(atPath: backupsRoot.path)
        #expect(afterSameSource.count == 1)

        // Even across many distinct source mutations + failures, retained backups stay bounded
        for mutation in 1...6 {
            let db = try KMSQLite(url: sqliteURL)
            try db.execute("UPDATE control SET revision = revision + 1 WHERE id = 1;")
            #expect(throws: KMMigrationError.self) {
                _ = try KMSwiftDataMigrator.migrateIfNeeded(
                    baseDirectory: dir,
                    now: baseTime.addingTimeInterval(Double(10 + mutation) * 60),
                    hooks: failingHooks
                )
            }
        }

        let afterMutations = try FileManager.default.contentsOfDirectory(atPath: backupsRoot.path)
        #expect(afterMutations.count <= KMLegacySQLiteBackup.defaultMaxRetainedBackups)
        #expect(afterMutations.count >= 1)
    }

    // MARK: - Path A: Delta-Only Sync & Revision/Token Optimistic Concurrency

    private func makeDirectSyncContainer(storeDir: URL) throws -> ModelContainer {
        let syncConfig = KMCloudKitGate.makeSyncConfiguration(
            storeDirectory: storeDir,
            role: .migrationStaging,
            state: KMStorageState.initial(),
            policy: .disabled
        )
        return try ModelContainer(for: KMSwiftDataSchema.syncSchema, configurations: [syncConfig])
    }

    @Test func staleCachedSaveDoesNotOverwriteRemoteEditedRecord() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let initialTxs = try await store.transactions(matching: .init())
        let targetTx = try #require(initialTxs.first { $0.importedId == "mig-exp-1" })

        // Simulate CloudKit delivering a remote edit to `targetTx` before `SDHouseholdMeta` arrives.
        let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let directContext = ModelContext(directContainer)
        let targetId = targetTx.id
        let fetched = try directContext.fetch(FetchDescriptor<SDTransaction>(predicate: #Predicate { $0.recordId == targetId }))
        let remoteRow = try #require(fetched.first)
        remoteRow.amountYen = -9_876
        remoteRow.memo = "リモート端末で編集済み"
        remoteRow.updatedAt = Date().addingTimeInterval(60)
        try directContext.save()

        // Local save on an unrelated record MUST NOT revert the remote edit on `targetTx`.
        let added = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 550,
            date: KMDate(rawValue: "2026-10-27"),
            payeeName: "合成別取引",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "ローカル追加",
            importedId: "path-a1-local-add"
        ))

        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let verifyRows = try verifyContext.fetch(FetchDescriptor<SDTransaction>())
        let remoteAfter = try #require(verifyRows.first { $0.recordId == targetTx.id })
        let addedAfter = try #require(verifyRows.first { $0.recordId == added.id })
        #expect(remoteAfter.amountYen == -9_876)
        #expect(remoteAfter.memo == "リモート端末で編集済み")
        #expect(addedAfter.amountYen == -550)
    }

    @Test func staleCachedSaveDoesNotResurrectRemotelyDeletedRecordAndRejectsEditingIt() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store1 = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let initialTxs = try await store1.transactions(matching: .init())
        let deletedTargetA = try #require(initialTxs.first { $0.importedId == "mig-exp-1" })
        let deletedTargetB = try #require(initialTxs.first { $0.importedId == "mig-inc-1" })

        // Delete `deletedTargetA` directly on disk without bumping SDHouseholdMeta.revision.
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let targetAId = deletedTargetA.id
            let rows = try directContext.fetch(FetchDescriptor<SDTransaction>(predicate: #Predicate { $0.recordId == targetAId }))
            for row in rows { directContext.delete(row) }
            try directContext.save()
        }

        // Saving an unrelated record MUST NOT resurrect `deletedTargetA`.
        _ = try await store1.saveManual(.init(
            kind: .expense,
            amountYen: 320,
            date: KMDate(rawValue: "2026-10-28"),
            payeeName: "合成無関係取引",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: nil,
            importedId: "path-a2-unrelated"
        ))

        do {
            let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let verifyContext = ModelContext(verifyContainer)
            let targetAId = deletedTargetA.id
            let rows = try verifyContext.fetch(FetchDescriptor<SDTransaction>(predicate: #Predicate { $0.recordId == targetAId }))
            #expect(rows.isEmpty)
        }

        // Open a fresh cached store, then delete `deletedTargetB` on disk and attempt to edit it.
        let store2 = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let targetBId = deletedTargetB.id
            let rows = try directContext.fetch(FetchDescriptor<SDTransaction>(predicate: #Predicate { $0.recordId == targetBId }))
            for row in rows { directContext.delete(row) }
            try directContext.save()
        }

        do {
            try await store2.setSpendingExclusion(id: deletedTargetB.id, excluded: true)
            Issue.record("Expected staleRevision when updating a remotely deleted record")
        } catch let error as KMDataError {
            #expect(error == .staleRevision)
        }

        // Verify `deletedTargetB` was NOT resurrected on disk.
        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let targetBId = deletedTargetB.id
        let remainingB = try verifyContext.fetch(FetchDescriptor<SDTransaction>(predicate: #Predicate { $0.recordId == targetBId }))
        #expect(remainingB.isEmpty)
    }

    @Test func staleRevisionOrTokenRejectsSaveRollsBackAndRecoversOnRetry() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)

        // 1. Advance SDHouseholdMeta.revision on disk (simulating remote commit).
        var bumpedRevision = 0
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let meta = try #require(try directContext.fetch(FetchDescriptor<SDHouseholdMeta>()).first)
            meta.revision += 5
            meta.revisionToken = "remote-token-rev-bump"
            bumpedRevision = meta.revision
            try directContext.save()
        }

        do {
            _ = try await store.saveManual(.init(
                kind: .expense,
                amountYen: 777,
                date: KMDate(rawValue: "2026-10-29"),
                payeeName: "合成拒否取引",
                categoryId: "cat-food",
                accountId: "acc-cash",
                memo: nil,
                importedId: "path-a3-rejected"
            ))
            Issue.record("Expected staleRevision when disk revision moved ahead")
        } catch let error as KMDataError {
            #expect(error == .staleRevision)
        }

        // Verify transaction was rolled back and disk revision was untouched.
        do {
            let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let verifyContext = ModelContext(verifyContainer)
            let txs = try verifyContext.fetch(FetchDescriptor<SDTransaction>())
            #expect(!txs.contains { $0.importedId == "path-a3-rejected" })
            let meta = try #require(try verifyContext.fetch(FetchDescriptor<SDHouseholdMeta>()).first)
            #expect(meta.revision == bumpedRevision)
        }

        // Cache was discarded on failure, so retrying reloads fresh revision/token and succeeds.
        let retried = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 888,
            date: KMDate(rawValue: "2026-10-29"),
            payeeName: "合成再試行取引",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: nil,
            importedId: "path-a3-retried"
        ))
        #expect(retried.amountYen == -888)

        // 2. Same revision number, different revisionToken (offline collision) MUST also fail.
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let meta = try #require(try directContext.fetch(FetchDescriptor<SDHouseholdMeta>()).first)
            meta.revisionToken = "offline-other-device-token"
            try directContext.save()
        }

        do {
            _ = try await store.saveManual(.init(
                kind: .expense,
                amountYen: 999,
                date: KMDate(rawValue: "2026-10-30"),
                payeeName: "合成トークン衝突",
                categoryId: "cat-food",
                accountId: "acc-cash",
                memo: nil,
                importedId: "path-a3-token-mismatch"
            ))
            Issue.record("Expected staleRevision when revisionToken mismatches at same revision")
        } catch let error as KMDataError {
            #expect(error == .staleRevision)
        }
    }

    @Test func staleCacheEditingSameRecordModifiedRemotelyWithoutMetaAdvanceIsRejected() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let store = try KMSwiftDataStore(baseDirectory: dir)
        let loaded = try await store.transactions(matching: .init())
        let original = try #require(loaded.first { $0.importedId == "mig-exp-1" })
        let originalCategoryId = try #require(original.categoryId)
        let originalImportedId = try #require(original.importedId)

        // Simulate CloudKit delivering a remote edit to `mig-exp-1` with an OLDER clock-skew updatedAt
        // and WITHOUT advancing SDHouseholdMeta.revision or revisionToken.
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let directRows: [SDTransaction] = try directContext.fetch(FetchDescriptor<SDTransaction>())
            let row = try #require(directRows.first { $0.recordId == original.id })
            row.amountYen = 4_321
            row.memo = "他端末の編集"
            row.updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
            try directContext.save()
        }

        // 1. Stale saveManual(id:) must be rejected and must not overwrite the remote edit.
        do {
            _ = try await store.saveManual(
                .init(
                    kind: original.kind,
                    amountYen: 9_999,
                    date: original.date,
                    payeeName: original.payeeName ?? "旧ストア",
                    categoryId: originalCategoryId,
                    accountId: original.accountId,
                    memo: "古いキャッシュからの上書き",
                    importedId: originalImportedId
                ),
                id: original.id
            )
            Issue.record("Expected staleRevision when editing a record modified remotely without meta advance")
        } catch let error as KMDataError {
            #expect(error == .staleRevision)
        }

        // Verify disk still preserves the remote edit.
        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let persistedRows: [SDTransaction] = try verifyContext.fetch(FetchDescriptor<SDTransaction>())
        let persisted = try #require(persistedRows.first { $0.recordId == original.id })
        #expect(persisted.amountYen == 4_321)
        #expect(persisted.memo == "他端末の編集")

        // 2. Reload into cache, inject another silent remote edit, and verify setSpendingExclusion(id:) also rejects.
        _ = try await store.transactions(matching: .init())
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let directRows: [SDTransaction] = try directContext.fetch(FetchDescriptor<SDTransaction>())
            let row = try #require(directRows.first { $0.recordId == original.id })
            row.memo = "他端末の再編集"
            row.updatedAt = Date(timeIntervalSince1970: 1_699_000_000)
            try directContext.save()
        }

        do {
            try await store.setSpendingExclusion(id: original.id, excluded: true)
            Issue.record("Expected staleRevision on setSpendingExclusion when record changed on disk")
        } catch let error as KMDataError {
            #expect(error == .staleRevision)
        }

        // 3. After reload (triggered by discardCache), retrying edit succeeds on top of remote state.
        let reloadedTransactions = try await store.transactions(matching: .init())
        let reloaded = try #require(reloadedTransactions.first { $0.id == original.id })
        #expect(reloaded.amountYen == 4_321)
        #expect(reloaded.memo == "他端末の再編集")
        try await store.setSpendingExclusion(id: original.id, excluded: true)
        let finalTransactions = try await store.transactions(matching: .init())
        let finalTx = try #require(finalTransactions.first { $0.id == original.id })
        #expect(finalTx.amountYen == 4_321)
        #expect(finalTx.memo == "他端末の再編集")
        #expect(finalTx.excludedFromSpending == true)
    }

    @Test func editingRecordWithLateArrivingDuplicateRowIsRejectedAndPreservesBothRows() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let store = try KMSwiftDataStore(baseDirectory: dir)
        let initialTransactions = try await store.transactions(matching: .init())
        let original = try #require(initialTransactions.first { $0.importedId == "mig-exp-1" })
        let originalCategoryId = try #require(original.categoryId)
        let originalImportedId = try #require(original.importedId)

        // Inject a late-arriving duplicate SDTransaction row for the same recordId without touching SDHouseholdMeta.
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            directContext.insert(
                SDTransaction(
                    recordId: original.id,
                    ordinal: 99,
                    date: original.date.rawValue,
                    amountYen: 7_777,
                    kindRaw: original.kind.rawValue,
                    payeeName: "他端末の店舗",
                    categoryName: original.categoryName,
                    accountId: original.accountId,
                    cleared: true,
                    excludedFromSpending: nil,
                    categoryId: original.categoryId,
                    memo: "他端末重複メモ",
                    importedId: nil,
                    isSplit: nil,
                    transferAccountId: nil,
                    transferId: nil,
                    splitsJSON: nil,
                    reconciled: nil,
                    payeeId: nil,
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    deletedAt: nil
                )
            )
            try directContext.save()
        }

        do {
            _ = try await store.saveManual(
                .init(
                    kind: original.kind,
                    amountYen: 8_888,
                    date: original.date,
                    payeeName: original.payeeName ?? "旧ストア",
                    categoryId: originalCategoryId,
                    accountId: original.accountId,
                    memo: "ローカル上書き",
                    importedId: originalImportedId
                ),
                id: original.id
            )
            Issue.record("Expected staleRevision when a duplicate row arrived for the record being edited")
        } catch let error as KMDataError {
            #expect(error == .staleRevision)
        }

        // Both rows must remain intact on disk (neither deleted nor overwritten).
        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let allRows: [SDTransaction] = try verifyContext.fetch(FetchDescriptor<SDTransaction>())
        let rows: [SDTransaction] = allRows.filter { (row: SDTransaction) -> Bool in
            row.recordId == original.id
        }
        let rowCount: Int = rows.count
        #expect(rowCount == 2)

        // Split predicate and assertion to keep Swift Testing macro type-checking bounded.
        let hasRemoteDuplicateRow: Bool = rows.contains { (row: SDTransaction) -> Bool in
            guard let memo: String = row.memo else { return false }
            let matchesMemo: Bool = memo == "他端末重複メモ"
            let matchesAmount: Bool = row.amountYen == 7_777
            return matchesMemo && matchesAmount
        }
        let hasOriginalRow: Bool = rows.contains { (row: SDTransaction) -> Bool in
            let matchesMemo: Bool = row.memo == original.memo
            let matchesAmount: Bool = row.amountYen == original.amountYen
            return matchesMemo && matchesAmount
        }
        let hasLocalOverwriteRow: Bool = rows.contains { (row: SDTransaction) -> Bool in
            row.memo == "ローカル上書き"
        }
        let observedSummary: String = rows.map { (row: SDTransaction) -> String in
            let memoLabel: String = row.memo ?? "nil"
            return "\(memoLabel):\(row.amountYen)"
        }.joined(separator: ", ")
        #expect(
            hasRemoteDuplicateRow,
            "Expected duplicate row (memo: 他端末重複メモ, amountYen: 7777), got: [\(observedSummary)]"
        )
        #expect(
            hasOriginalRow,
            "Expected original row (memo: \(original.memo ?? "nil"), amountYen: \(original.amountYen)), got: [\(observedSummary)]"
        )
        #expect(
            !hasLocalOverwriteRow,
            "Unexpected local overwrite persisted on disk: [\(observedSummary)]"
        )
    }

    @Test func consecutiveLocalEditsOnSameRecordAndSingletonSucceed() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let store = try KMSwiftDataStore(baseDirectory: dir)
        let initialTransactions = try await store.transactions(matching: .init())
        let original = try #require(initialTransactions.first { $0.importedId == "mig-exp-1" })
        let originalCategoryId = try #require(original.categoryId)
        let originalImportedId = try #require(original.importedId)

        // 1. Consecutive edits on an existing transaction using the same cached store instance.
        let edited1 = try await store.saveManual(
            .init(
                kind: original.kind,
                amountYen: 1_500,
                date: original.date,
                payeeName: "連続編集1",
                categoryId: originalCategoryId,
                accountId: original.accountId,
                memo: "1回目",
                importedId: originalImportedId
            ),
            id: original.id
        )
        #expect(edited1.amountYen == -1_500)

        try await store.setSpendingExclusion(id: original.id, excluded: true)

        let edited2 = try await store.saveManual(
            .init(
                kind: original.kind,
                amountYen: 2_500,
                date: original.date,
                payeeName: "連続編集2",
                categoryId: originalCategoryId,
                accountId: original.accountId,
                memo: "2回目",
                importedId: originalImportedId
            ),
            id: original.id
        )
        #expect(edited2.amountYen == -2_500)
        #expect(edited2.memo == "2回目")

        // 2. Create -> edit -> delete a brand-new transaction (verifies permanent PersistentIdentifier refresh).
        let created = try await store.saveManual(
            .init(
                kind: .expense,
                amountYen: 600,
                date: KMDate(rawValue: "2026-10-31"),
                payeeName: "新規作成",
                categoryId: "cat-food",
                accountId: "acc-cash",
                memo: "新規",
                importedId: "consecutive-new-tx"
            )
        )
        let updatedNew = try await store.saveManual(
            .init(
                kind: .expense,
                amountYen: 700,
                date: KMDate(rawValue: "2026-10-31"),
                payeeName: "新規更新",
                categoryId: "cat-food",
                accountId: "acc-cash",
                memo: "更新後",
                importedId: "consecutive-new-tx"
            ),
            id: created.id
        )
        #expect(updatedNew.amountYen == -700)
        try await store.deleteTransaction(id: created.id)
        let remainingTransactions = try await store.transactions(matching: .init())
        let remainingIds = Set(remainingTransactions.map(\.id))
        #expect(!remainingIds.contains(created.id))

        // 3. Consecutive singleton writes.
        var settings = try await store.budgetSettings()
        settings.defaults["cat-food"] = 51_000
        try await store.saveBudgetSettings(settings)
        settings.defaults["cat-food"] = 52_000
        try await store.saveBudgetSettings(settings)

        let reopened = try KMSwiftDataStore(baseDirectory: dir)
        let persistedSettings = try await reopened.budgetSettings()
        #expect(persistedSettings.defaults["cat-food"] == 52_000)
    }

    @Test func midSaveRemoteEditAndDuplicateRowDoNotRollBackOrDeleteDuplicateOnNextEdit() async throws {
        try await verifyMidSaveRemoteEditDoesNotRollBack()
        try await verifyMidSaveRemoteDuplicateRowIsNotDeleted()
    }

    private func verifyMidSaveRemoteEditDoesNotRollBack() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let initialTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let original = try #require(initialTxs.first { (tx: KMTransaction) -> Bool in
            tx.importedId == "mig-exp-1"
        })
        let originalId: String = original.id

        // Inject a remote edit to `original` after Stage 1/2 checks and before `context.save()`
        // without touching SDHouseholdMeta so the unrelated save commits and refreshes the snapshot.
        var injected = false
        store.beforeCommitSaveForTesting = {
            guard !injected else { return }
            injected = true
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let allRows: [SDTransaction] = try directContext.fetch(FetchDescriptor<SDTransaction>())
            let row = try #require(allRows.first { (item: SDTransaction) -> Bool in
                item.recordId == originalId
            })
            row.amountYen = -9_876
            row.memo = "保存中リモート編集"
            row.updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
            try directContext.save()
        }

        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 550,
            date: KMDate(rawValue: "2026-10-27"),
            payeeName: "合成別取引",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "ローカル追加",
            importedId: "mid-save-edit-unrelated"
        ))
        store.beforeCommitSaveForTesting = nil
        #expect(injected)

        // Blocker 4B: `patchObservedCollection` verifies untouched keys too, so the
        // mid-save remote edit discards `cachedStore` immediately on commit.
        let reloadedTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let reloaded = try #require(reloadedTxs.first { (tx: KMTransaction) -> Bool in
            tx.id == originalId
        })
        let reloadedAmount: Int = reloaded.amountYen
        let reloadedMemo: String? = reloaded.memo
        #expect(reloadedAmount == -9_876)
        #expect(reloadedMemo == "保存中リモート編集")

        // Next edit operates on the fresh reloaded state and preserves the remote edit.
        try await store.setSpendingExclusion(id: originalId, excluded: true)
        let finalTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let finalTx = try #require(finalTxs.first { (tx: KMTransaction) -> Bool in
            tx.id == originalId
        })
        let finalAmount: Int = finalTx.amountYen
        let finalMemo: String? = finalTx.memo
        let finalExcluded: Bool? = finalTx.excludedFromSpending
        #expect(finalAmount == -9_876)
        #expect(finalMemo == "保存中リモート編集")
        #expect(finalExcluded == true)
    }

    private func verifyMidSaveRemoteDuplicateRowIsNotDeleted() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let initialTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let original = try #require(initialTxs.first { (tx: KMTransaction) -> Bool in
            tx.importedId == "mig-exp-1"
        })
        let originalId: String = original.id
        let originalDateRaw: String = original.date.rawValue
        let originalKindRaw: String = original.kind.rawValue
        let originalCategoryName: String? = original.categoryName
        let originalAccountId: String = original.accountId
        let originalCategoryId: String? = original.categoryId
        let originalAmount: Int = original.amountYen
        let originalMemo: String? = original.memo

        var injected = false
        store.beforeCommitSaveForTesting = {
            guard !injected else { return }
            injected = true
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            directContext.insert(
                SDTransaction(
                    recordId: originalId,
                    ordinal: 99,
                    date: originalDateRaw,
                    amountYen: -7_777,
                    kindRaw: originalKindRaw,
                    payeeName: "保存中リモート重複店",
                    categoryName: originalCategoryName,
                    accountId: originalAccountId,
                    cleared: true,
                    excludedFromSpending: nil,
                    categoryId: originalCategoryId,
                    memo: "保存中リモート重複メモ",
                    importedId: nil,
                    isSplit: nil,
                    transferAccountId: nil,
                    transferId: nil,
                    splitsJSON: nil,
                    reconciled: nil,
                    payeeId: nil,
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    deletedAt: nil
                )
            )
            try directContext.save()
        }

        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 440,
            date: KMDate(rawValue: "2026-10-28"),
            payeeName: "合成別取引2",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "ローカル追加2",
            importedId: "mid-save-dup-unrelated"
        ))
        store.beforeCommitSaveForTesting = nil
        #expect(injected)

        // Immediately after `saveManual`, the unobserved duplicate row must still exist on disk
        // (never deleted by the unrelated save) and `cachedStore` must have been discarded.
        do {
            let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let verifyContext = ModelContext(verifyContainer)
            let allRows: [SDTransaction] = try verifyContext.fetch(FetchDescriptor<SDTransaction>())
            let rows: [SDTransaction] = allRows.filter { (row: SDTransaction) -> Bool in
                row.recordId == originalId
            }
            let rowCount: Int = rows.count
            #expect(rowCount == 2)

            let hasRemoteDuplicateRow: Bool = rows.contains { (row: SDTransaction) -> Bool in
                guard let memo: String = row.memo else { return false }
                let matchesMemo: Bool = memo == "保存中リモート重複メモ"
                let matchesAmount: Bool = row.amountYen == -7_777
                return matchesMemo && matchesAmount
            }
            let hasOriginalRow: Bool = rows.contains { (row: SDTransaction) -> Bool in
                let matchesMemo: Bool = row.memo == originalMemo
                let matchesAmount: Bool = row.amountYen == originalAmount
                return matchesMemo && matchesAmount
            }
            #expect(hasRemoteDuplicateRow)
            #expect(hasOriginalRow)
        }

        // Next edit reloads fresh from disk (merging the duplicate losslessly) and applies the flag.
        try await store.setSpendingExclusion(id: originalId, excluded: true)
        let finalTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let finalTx = try #require(finalTxs.first { (tx: KMTransaction) -> Bool in
            tx.id == originalId
        })
        let finalExcluded: Bool? = finalTx.excludedFromSpending
        #expect(finalExcluded == true)
    }

    // MARK: - Path B: Lossless Duplicate Merge (Two-Device Migration + Sync)

    @Test func duplicateKeysFromTwoDeviceSyncMergeLosslesslyBeforeConsolidation() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let encoder = KMJSON.encoder()
        let olderTime = Date(timeIntervalSince1970: 1_797_000_000)
        let newerTime = Date(timeIntervalSince1970: 1_797_500_000)

        // Inject duplicate rows simulating two devices independently migrating and syncing via CloudKit.
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)

            // 1. Duplicate SDHouseholdMeta
            let existingMeta = try #require(try directContext.fetch(FetchDescriptor<SDHouseholdMeta>()).first)
            existingMeta.updatedAt = newerTime
            directContext.insert(
                SDHouseholdMeta(
                    recordId: "meta",
                    budgetId: "older-device-budget-id",
                    revision: existingMeta.revision,
                    revisionToken: "older-token",
                    schemaVersion: 4,
                    legacyProfileId: nil,
                    updatedAt: olderTime
                )
            )

            // 2. Duplicate SDSingletonState("monthly-settings"): older has cat-daily & defaultTotal, newer has cat-food only
            let singletons = try directContext.fetch(FetchDescriptor<SDSingletonState>())
            let newerMonthlyRow = try #require(singletons.first { $0.key == "monthly-settings" })
            let newerMonthly = KMMonthlyBudgetSettings(
                budgetId: existingMeta.budgetId,
                defaults: ["cat-food": 50_000],
                monthlyOverrides: ["2026-10": ["cat-food": .amount(55_000)]],
                defaultTotal: nil,
                monthlyTotals: ["2026-10": .amount(200_000)],
                defaultBreakdown: nil,
                monthlyBreakdown: nil
            )
            newerMonthlyRow.payloadJSON = try encoder.encode(newerMonthly)
            newerMonthlyRow.updatedAt = newerTime

            let olderMonthly = KMMonthlyBudgetSettings(
                budgetId: "older-device-budget-id",
                defaults: ["cat-food": 30_000, "cat-daily": 25_000],
                monthlyOverrides: [
                    "2026-10": ["cat-daily": .amount(22_000)],
                    "2026-09": ["cat-daily": .amount(19_000)],
                ],
                defaultTotal: 180_000,
                monthlyTotals: ["2026-09": .amount(175_000)],
                defaultBreakdown: true,
                monthlyBreakdown: ["2026-09": .enabled(true)]
            )
            directContext.insert(
                SDSingletonState(
                    key: "monthly-settings",
                    payloadJSON: try encoder.encode(olderMonthly),
                    updatedAt: olderTime
                )
            )

            // 3. Duplicate SDSingletonState("native-budgets"): older has 2026-09, newer has 2026-10
            let newerNativeRow = try #require(singletons.first { $0.key == "native-budgets" })
            newerNativeRow.payloadJSON = try encoder.encode(["2026-10": ["cat-food": 45_000]])
            newerNativeRow.updatedAt = newerTime
            directContext.insert(
                SDSingletonState(
                    key: "native-budgets",
                    payloadJSON: try encoder.encode(["2026-09": ["cat-daily": 12_000]]),
                    updatedAt: olderTime
                )
            )

            // 4. Duplicate SDCategoryGroup("grp-exp"): older has an extra categoryId
            let groups = try directContext.fetch(FetchDescriptor<SDCategoryGroup>())
            let newerGroup = try #require(groups.first { $0.recordId == "grp-exp" })
            newerGroup.updatedAt = newerTime
            directContext.insert(
                SDCategoryGroup(
                    recordId: "grp-exp",
                    ordinal: 0,
                    name: "支出",
                    isIncome: false,
                    hidden: false,
                    categoryIdsJSON: try encoder.encode(["cat-food", "cat-older-only"]),
                    updatedAt: olderTime
                )
            )

            try directContext.save()
        }

        // Reading MUST merge older-only budget settings & categoryIds without dropping them.
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let mergedBudget = try await store.budgetSettings()
        #expect(mergedBudget.defaults["cat-food"] == 50_000)
        #expect(mergedBudget.defaults["cat-daily"] == 25_000)
        #expect(mergedBudget.defaultTotal == 180_000)
        #expect(mergedBudget.defaultBreakdown == true)
        #expect(mergedBudget.monthlyOverrides["2026-10"]?["cat-food"] == .amount(55_000))
        #expect(mergedBudget.monthlyOverrides["2026-10"]?["cat-daily"] == .amount(22_000))
        #expect(mergedBudget.monthlyOverrides["2026-09"]?["cat-daily"] == .amount(19_000))
        #expect(mergedBudget.monthlyTotals?["2026-10"] == .amount(200_000))
        #expect(mergedBudget.monthlyTotals?["2026-09"] == .amount(175_000))

        let mergedGroups = try await store.categoryGroups()
        let expGroup = try #require(mergedGroups.first { $0.id == "grp-exp" })
        #expect(expGroup.categoryIds.contains("cat-older-only"))

        // Trigger a normal save -> duplicates MUST consolidate to 1 row per key on disk while preserving merged values.
        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 400,
            date: KMDate(rawValue: "2026-10-30"),
            payeeName: "合成統合確認",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: nil,
            importedId: "path-b1-consolidate"
        ))

        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        #expect(try verifyContext.fetch(FetchDescriptor<SDHouseholdMeta>()).count == 1)
        let monthlyRows = try verifyContext.fetch(FetchDescriptor<SDSingletonState>()).filter { $0.key == "monthly-settings" }
        #expect(monthlyRows.count == 1)
        let persistedMonthly = try KMJSON.decoder().decode(KMMonthlyBudgetSettings.self, from: try #require(monthlyRows.first).payloadJSON)
        #expect(persistedMonthly.defaults["cat-daily"] == 25_000)
        #expect(persistedMonthly.defaults["cat-food"] == 50_000)

        let nativeRows = try verifyContext.fetch(FetchDescriptor<SDSingletonState>()).filter { $0.key == "native-budgets" }
        #expect(nativeRows.count == 1)
        let persistedNative = try KMJSON.decoder().decode([String: [String: Int]].self, from: try #require(nativeRows.first).payloadJSON)
        #expect(persistedNative["2026-09"]?["cat-daily"] == 12_000)
        #expect(persistedNative["2026-10"]?["cat-food"] == 45_000)

        let expGroupRows = try verifyContext.fetch(FetchDescriptor<SDCategoryGroup>()).filter { $0.recordId == "grp-exp" }
        #expect(expGroupRows.count == 1)
        let persistedIds = try KMJSON.decoder().decode([String].self, from: try #require(expGroupRows.first).categoryIdsJSON)
        #expect(persistedIds.contains("cat-older-only"))
    }

    @Test func lateArrivingLowerRevisionDuplicateSingletonIsRejectedAndMergesOnRetry() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let encoder = KMJSON.encoder()
        // Align local row with older-only fill-in semantics (local has cat-food only; remote carries cat-daily & defaultTotal).
        let olderTime: Date
        do {
            let setupContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let setupContext = ModelContext(setupContainer)
            let existingMeta = try #require(try setupContext.fetch(FetchDescriptor<SDHouseholdMeta>()).first)
            let existingMonthlyRow = try #require(
                try setupContext.fetch(FetchDescriptor<SDSingletonState>()).first { $0.key == "monthly-settings" }
            )
            let localMonthly = KMMonthlyBudgetSettings(
                budgetId: existingMeta.budgetId,
                defaults: ["cat-food": 50_000],
                monthlyOverrides: [:],
                defaultTotal: nil,
                monthlyTotals: [:],
                defaultBreakdown: nil,
                monthlyBreakdown: nil
            )
            existingMonthlyRow.payloadJSON = try encoder.encode(localMonthly)
            olderTime = existingMonthlyRow.updatedAt.addingTimeInterval(-120)
            try setupContext.save()
        }

        let store = try KMSwiftDataStore(baseDirectory: dir)
        // Load into memory BEFORE the remote device's duplicate rows arrive.
        var localBudget = try await store.budgetSettings()

        // Simulate late CloudKit delivery: lower-revision SDHouseholdMeta + duplicate monthly-settings row.
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            directContext.insert(
                SDHouseholdMeta(
                    recordId: "meta",
                    budgetId: "other-device-budget",
                    revision: 0,
                    revisionToken: "other-device-token",
                    schemaVersion: 4,
                    legacyProfileId: nil,
                    updatedAt: olderTime
                )
            )
            let remoteMonthly = KMMonthlyBudgetSettings(
                budgetId: localBudget.budgetId,
                defaults: ["cat-daily": 25_000],
                monthlyOverrides: ["2026-09": ["cat-daily": .amount(22_000)]],
                defaultTotal: 180_000,
                monthlyTotals: ["2026-09": .amount(170_000)],
                defaultBreakdown: nil,
                monthlyBreakdown: nil
            )
            directContext.insert(
                SDSingletonState(
                    key: "monthly-settings",
                    payloadJSON: try encoder.encode(remoteMonthly),
                    updatedAt: olderTime
                )
            )
            try directContext.save()
        }

        // First save from stale cache must fail with .staleRevision and MUST NOT delete the remote row.
        localBudget.defaults["cat-food"] = 51_000
        do {
            try await store.saveBudgetSettings(localBudget)
            Issue.record("Expected staleRevision when late duplicate meta + singleton arrived after cache load")
        } catch let error as KMDataError {
            #expect(error == .staleRevision)
        }

        do {
            let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let verifyContext = ModelContext(verifyContainer)
            let monthlyRows = try verifyContext.fetch(FetchDescriptor<SDSingletonState>()).filter { $0.key == "monthly-settings" }
            #expect(monthlyRows.count == 2)
            #expect(try verifyContext.fetch(FetchDescriptor<SDHouseholdMeta>()).count == 2)
        }

        // Reload sees the lossless merge, and retrying saveBudgetSettings consolidates without losing remote budget data.
        var mergedBudget = try await store.budgetSettings()
        #expect(mergedBudget.defaults["cat-daily"] == 25_000)
        #expect(mergedBudget.defaultTotal == 180_000)
        mergedBudget.defaults["cat-food"] = 51_000
        try await store.saveBudgetSettings(mergedBudget)

        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        #expect(try verifyContext.fetch(FetchDescriptor<SDHouseholdMeta>()).count == 1)
        let consolidatedRows = try verifyContext.fetch(FetchDescriptor<SDSingletonState>()).filter { $0.key == "monthly-settings" }
        #expect(consolidatedRows.count == 1)
        let persisted = try KMJSON.decoder().decode(KMMonthlyBudgetSettings.self, from: try #require(consolidatedRows.first).payloadJSON)
        #expect(persisted.defaults["cat-food"] == 51_000)
        #expect(persisted.defaults["cat-daily"] == 25_000)
        #expect(persisted.defaultTotal == 180_000)
    }

    @Test func lateArrivingDuplicateSingletonWithoutMetaRowIsRejectedAndMergesOnRetry() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        // CloudKit non-atomic delivery: ONLY the duplicate SDSingletonState arrives (no SDHouseholdMeta change at all).
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let encoder = KMJSON.encoder()
        let olderTime: Date
        do {
            let setupContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let setupContext = ModelContext(setupContainer)
            let existingMeta = try #require(try setupContext.fetch(FetchDescriptor<SDHouseholdMeta>()).first)
            let existingMonthlyRow = try #require(
                try setupContext.fetch(FetchDescriptor<SDSingletonState>()).first { $0.key == "monthly-settings" }
            )
            let localMonthly = KMMonthlyBudgetSettings(
                budgetId: existingMeta.budgetId,
                defaults: ["cat-food": 50_000],
                monthlyOverrides: [:],
                defaultTotal: nil,
                monthlyTotals: [:],
                defaultBreakdown: nil,
                monthlyBreakdown: nil
            )
            existingMonthlyRow.payloadJSON = try encoder.encode(localMonthly)
            olderTime = existingMonthlyRow.updatedAt.addingTimeInterval(-120)
            try setupContext.save()
        }

        let store = try KMSwiftDataStore(baseDirectory: dir)
        var localBudget = try await store.budgetSettings()
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let remoteMonthly = KMMonthlyBudgetSettings(
                budgetId: localBudget.budgetId,
                defaults: ["cat-daily": 25_000],
                monthlyOverrides: [:],
                defaultTotal: 180_000,
                monthlyTotals: [:],
                defaultBreakdown: nil,
                monthlyBreakdown: nil
            )
            directContext.insert(
                SDSingletonState(
                    key: "monthly-settings",
                    payloadJSON: try encoder.encode(remoteMonthly),
                    updatedAt: olderTime
                )
            )
            try directContext.save()
        }

        localBudget.defaults["cat-food"] = 51_000
        do {
            try await store.saveBudgetSettings(localBudget)
            Issue.record("Expected staleRevision even when only a duplicate singleton row arrived without meta row")
        } catch let error as KMDataError {
            #expect(error == .staleRevision)
        }

        // Reload and retry must preserve both local and remote values and consolidate to 1 row.
        var mergedBudget = try await store.budgetSettings()
        #expect(mergedBudget.defaults["cat-daily"] == 25_000)
        mergedBudget.defaults["cat-food"] = 51_000
        try await store.saveBudgetSettings(mergedBudget)

        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let consolidatedRows = try verifyContext.fetch(FetchDescriptor<SDSingletonState>()).filter { $0.key == "monthly-settings" }
        #expect(consolidatedRows.count == 1)
        let persisted = try KMJSON.decoder().decode(KMMonthlyBudgetSettings.self, from: try #require(consolidatedRows.first).payloadJSON)
        #expect(persisted.defaults["cat-food"] == 51_000)
        #expect(persisted.defaults["cat-daily"] == 25_000)
        #expect(persisted.defaultTotal == 180_000)
    }

    @Test func lateArrivingDuplicateCollectionRowIsRejectedAndMergesOnRetry() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let store = try KMSwiftDataStore(baseDirectory: dir)
        let expGroup = try #require((try await store.categoryGroups()).first { $0.id == "grp-exp" })

        // Late-arriving duplicate SDCategoryGroup (with its remote category) at an older timestamp and no SDHouseholdMeta row.
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let encoder = KMJSON.encoder()
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let existingGroupRow = try #require(
                try directContext.fetch(FetchDescriptor<SDCategoryGroup>()).first { $0.recordId == "grp-exp" }
            )
            let olderTime = existingGroupRow.updatedAt.addingTimeInterval(-120)
            directContext.insert(
                SDCategory(
                    recordId: "cat-remote-only",
                    ordinal: 99,
                    name: "他端末カテゴリ",
                    isIncome: false,
                    hidden: false,
                    groupName: expGroup.name,
                    groupId: "grp-exp",
                    toneRaw: nil,
                    usageCount: 0,
                    updatedAt: olderTime
                )
            )
            directContext.insert(
                SDCategoryGroup(
                    recordId: "grp-exp",
                    ordinal: 99,
                    name: expGroup.name,
                    isIncome: false,
                    hidden: false,
                    categoryIdsJSON: try encoder.encode(["cat-remote-only"]),
                    updatedAt: olderTime
                )
            )
            try directContext.save()
        }

        let localOnlyCategory = KMCategory(
            id: "cat-local-only",
            name: "ローカルカテゴリ",
            isIncome: false,
            groupName: expGroup.name,
            groupId: "grp-exp"
        )
        do {
            try await store.saveCategory(localOnlyCategory)
            Issue.record("Expected staleRevision when a late duplicate SDCategoryGroup arrived after load")
        } catch let error as KMDataError {
            #expect(error == .staleRevision)
        }

        // Verify both rows remain intact on disk before retry.
        do {
            let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let verifyContext = ModelContext(verifyContainer)
            let rows = try verifyContext.fetch(FetchDescriptor<SDCategoryGroup>()).filter { $0.recordId == "grp-exp" }
            #expect(rows.count == 2)
        }

        // Reload and retry consolidates both remote and local category IDs into a single row.
        let mergedGroup = try #require((try await store.categoryGroups()).first { $0.id == "grp-exp" })
        #expect(mergedGroup.categoryIds.contains("cat-remote-only"))
        try await store.saveCategory(localOnlyCategory)

        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let rows = try verifyContext.fetch(FetchDescriptor<SDCategoryGroup>()).filter { $0.recordId == "grp-exp" }
        #expect(rows.count == 1)
        let persistedIds = try KMJSON.decoder().decode([String].self, from: try #require(rows.first).categoryIdsJSON)
        #expect(persistedIds.contains("cat-remote-only"))
        #expect(persistedIds.contains("cat-local-only"))
    }

    // MARK: - Path C: Fail-Closed Legacy SQLite Write Guard After Migration

    @Test func legacySQLiteRejectsAllWritesAfterMigrationAndLeavesBytesUntouched() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (existingLegacyStore, profileId) = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let digestsAfterMigration = try digestOfFiles(in: dir, profileId: profileId)
        let reopenedLegacyStore = try KMSQLiteStore(directory: dir)

        for legacyStore in [existingLegacyStore, reopenedLegacyStore] {
            do {
                _ = try await legacyStore.saveManual(.init(
                    kind: .expense,
                    amountYen: 500,
                    date: KMDate(rawValue: "2026-10-31"),
                    payeeName: "合成拒否SQLite",
                    categoryId: "cat-food",
                    accountId: "acc-cash",
                    memo: nil,
                    importedId: "path-c1-manual"
                ))
                Issue.record("Expected migratedToSwiftData on saveManual")
            } catch let error as KMDataError {
                #expect(error == .migratedToSwiftData)
            }

            do {
                var budget = try await legacyStore.budgetSettings()
                budget.defaults["cat-food"] = 99_999
                try await legacyStore.saveBudgetSettings(budget)
                Issue.record("Expected migratedToSwiftData on saveBudgetSettings")
            } catch let error as KMDataError {
                #expect(error == .migratedToSwiftData)
            }

            do {
                var settings = try await legacyStore.settings()
                settings.theme = .dark
                try await legacyStore.saveSettings(settings)
                Issue.record("Expected migratedToSwiftData on saveSettings")
            } catch let error as KMDataError {
                #expect(error == .migratedToSwiftData)
            }

            do {
                try await legacyStore.saveReceiptDraft(
                    KMReceiptDraft(
                        merchant: "合成拒否下書き",
                        purchasedDate: "2026-10-31",
                        purchasedTime: nil,
                        totalAmountText: "500",
                        categoryId: "cat-food",
                        accountId: "acc-cash",
                        items: [],
                        adjustments: [],
                        taxAmountText: "",
                        memo: nil,
                        excludedFromSpending: false,
                        taxes: nil
                    ),
                    receiptId: "rcpt-blocked",
                    at: Date()
                )
                Issue.record("Expected migratedToSwiftData on saveReceiptDraft")
            } catch let error as KMDataError {
                #expect(error == .migratedToSwiftData)
            }

            do {
                _ = try await legacyStore.exportNativeBackup()
                Issue.record("Expected migratedToSwiftData on exportNativeBackup")
            } catch let error as KMDataError {
                #expect(error == .migratedToSwiftData)
            }

            do {
                try await legacyStore.returnToPreviousProfile()
                Issue.record("Expected migratedToSwiftData on returnToPreviousProfile")
            } catch let error as KMDataError {
                #expect(error == .migratedToSwiftData)
            }
        }

        // Legacy SQLite files MUST remain byte-for-byte identical.
        let digestsAfterBlockedWrites = try digestOfFiles(in: dir, profileId: profileId)
        #expect(digestsAfterBlockedWrites.keys == digestsAfterMigration.keys)
        for (name, before) in digestsAfterMigration {
            let after = try #require(digestsAfterBlockedWrites[name])
            #expect(after.0 == before.0)
            #expect(after.1 == before.1)
        }

        // Corrupt storage-state.json MUST also fail closed (never silently fall back to writing SQLite).
        let stateURL = KMStorageState.fileURL(in: dir)
        try Data("{corrupt-json".utf8).write(to: stateURL, options: .atomic)
        do {
            _ = try await existingLegacyStore.saveManual(.init(
                kind: .expense,
                amountYen: 123,
                date: KMDate(rawValue: "2026-10-31"),
                payeeName: "合成破損ガード",
                categoryId: "cat-food",
                accountId: "acc-cash",
                memo: nil,
                importedId: "path-c1-corrupt"
            ))
            Issue.record("Expected migratedToSwiftData when storage-state.json is corrupt")
        } catch let error as KMDataError {
            #expect(error == .migratedToSwiftData)
        }
    }

    @Test func legacySQLiteAllowsWritesBeforeMigrationAndPreservesReadOnlyAccessAfterMigration() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (legacyStore, profileId) = try await seedLegacyStore(in: dir)

        // Pre-migration writes MUST continue to work normally.
        let preMigrationTx = try await legacyStore.saveManual(.init(
            kind: .expense,
            amountYen: 650,
            date: KMDate(rawValue: "2026-10-15"),
            payeeName: "合成移行前カフェ",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "移行前書き込み",
            importedId: "path-c2-pre-migration"
        ))
        #expect(preMigrationTx.amountYen == -650)

        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let digestsAfterMigration = try digestOfFiles(in: dir, profileId: profileId)

        // Post-migration read-only access via KMSQLiteStore MUST succeed without mutating legacy SQLite bytes.
        let readOnlyLegacyStore = try KMSQLiteStore(directory: dir)
        let txs = try await readOnlyLegacyStore.transactions(matching: .init())
        #expect(txs.contains { $0.importedId == "path-c2-pre-migration" })
        let accounts = try await readOnlyLegacyStore.accounts()
        #expect(accounts.count >= 2)
        let categories = try await readOnlyLegacyStore.categories()
        #expect(categories.count >= 3)
        _ = try await readOnlyLegacyStore.budgetSettings()
        _ = try await readOnlyLegacyStore.settings()

        let digestsAfterReads = try digestOfFiles(in: dir, profileId: profileId)
        #expect(digestsAfterReads.keys == digestsAfterMigration.keys)
        for (name, before) in digestsAfterMigration {
            let after = try #require(digestsAfterReads[name])
            #expect(after.0 == before.0)
            #expect(after.1 == before.1)
        }
    }

    // MARK: - Blocker 1: Post-save touched-key external overwrite / deletion / re-insertion

    @Test func postSaveTouchedKeyOverwriteDeletionAndReinsertionDiscardCache() async throws {
        try await verifyPostSaveTouchedKeyOverwriteDoesNotRollBack()
        try await verifyPostSaveTouchedKeyDeletionDoesNotLeaveGhostOrResurrect()
        try await verifyPostSaveTouchedKeyReinsertionIsNotOverwritten()
    }

    private func verifyPostSaveTouchedKeyOverwriteDoesNotRollBack() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let initialTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let original = try #require(initialTxs.first { (tx: KMTransaction) -> Bool in
            tx.importedId == "mig-exp-1"
        })
        let originalId: String = original.id

        // Between context.save() and refreshObservedSnapshot, externally overwrite the touched key itself
        // without touching SDHouseholdMeta.
        var injected = false
        store.afterCommitSaveForTesting = {
            guard !injected else { return }
            injected = true
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let rows: [SDTransaction] = try directContext.fetch(FetchDescriptor<SDTransaction>())
            let row = try #require(rows.first { (item: SDTransaction) -> Bool in
                item.recordId == originalId
            })
            row.amountYen = -7_777
            row.memo = "保存直後リモート上書き"
            row.updatedAt = Date(timeIntervalSince1970: 1_760_000_000)
            try directContext.save()
        }

        try await store.setSpendingExclusion(id: originalId, excluded: true)
        store.afterCommitSaveForTesting = nil
        #expect(injected)

        // Because refreshObservedSnapshot detected the touched-key digest mismatch and discarded cache,
        // the next read and next edit MUST see the external overwrite and MUST NOT roll it back.
        try await store.setSpendingExclusion(id: originalId, excluded: false)
        let reloadedTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let reloaded = try #require(reloadedTxs.first { (tx: KMTransaction) -> Bool in
            tx.id == originalId
        })
        let reloadedAmount: Int = reloaded.amountYen
        let reloadedMemo: String? = reloaded.memo
        let reloadedExcluded: Bool? = reloaded.excludedFromSpending
        #expect(reloadedAmount == -7_777)
        #expect(reloadedMemo == "保存直後リモート上書き")
        #expect(reloadedExcluded == false)
    }

    private func verifyPostSaveTouchedKeyDeletionDoesNotLeaveGhostOrResurrect() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)

        // Externally delete the newly inserted transaction right after context.save() before refreshObservedSnapshot.
        var injected = false
        store.afterCommitSaveForTesting = {
            guard !injected else { return }
            injected = true
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let rows: [SDTransaction] = try directContext.fetch(FetchDescriptor<SDTransaction>())
            let row = try #require(rows.first { (item: SDTransaction) -> Bool in
                item.importedId == "post-save-deleted-tx"
            })
            directContext.delete(row)
            try directContext.save()
        }

        let created = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 420,
            date: KMDate(rawValue: "2026-10-28"),
            payeeName: "保存直後削除テスト店",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "削除対象",
            importedId: "post-save-deleted-tx"
        ))
        store.afterCommitSaveForTesting = nil
        #expect(injected)

        // Cache MUST have been discarded: no ghost entry in read, and an unrelated write MUST NOT resurrect it.
        let afterDeleteTxs: [KMTransaction] = try await store.transactions(matching: .init())
        #expect(!afterDeleteTxs.contains { (tx: KMTransaction) -> Bool in tx.id == created.id })

        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 310,
            date: KMDate(rawValue: "2026-10-28"),
            payeeName: "別取引確認店",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "別取引",
            importedId: "post-save-unrelated-tx"
        ))

        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let diskRows: [SDTransaction] = try verifyContext.fetch(FetchDescriptor<SDTransaction>())
        #expect(!diskRows.contains { (row: SDTransaction) -> Bool in row.recordId == created.id })
    }

    private func verifyPostSaveTouchedKeyReinsertionIsNotOverwritten() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let initialTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let target = try #require(initialTxs.first { (tx: KMTransaction) -> Bool in
            tx.importedId == "mig-exp-1"
        })
        let targetId: String = target.id

        // Delete target, and between context.save() and refreshObservedSnapshot externally re-insert a live row with the same recordId.
        var injected = false
        store.afterCommitSaveForTesting = {
            guard !injected else { return }
            injected = true
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            let rows: [SDTransaction] = try directContext.fetch(FetchDescriptor<SDTransaction>())
            if let existing = rows.first(where: { (item: SDTransaction) -> Bool in item.recordId == targetId }) {
                existing.deletedAt = nil
                existing.amountYen = -8_888
                existing.memo = "削除直後リモート再挿入"
                existing.updatedAt = Date(timeIntervalSince1970: 1_765_000_000)
            } else {
                directContext.insert(
                    SDTransaction(
                        recordId: targetId,
                        ordinal: 50,
                        date: "2026-10-28",
                        amountYen: -8_888,
                        kindRaw: KMTransactionKind.expense.rawValue,
                        payeeName: "リモート再挿入店",
                        accountId: "acc-cash",
                        categoryId: "cat-food",
                        memo: "削除直後リモート再挿入",
                        updatedAt: Date(timeIntervalSince1970: 1_765_000_000)
                    )
                )
            }
            try directContext.save()
        }

        try await store.deleteTransaction(id: targetId)
        store.afterCommitSaveForTesting = nil
        #expect(injected)

        // Subsequent read MUST see the re-inserted row (cache discarded), and an unrelated edit MUST preserve it.
        let reloadedTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let reinserted = try #require(reloadedTxs.first { (tx: KMTransaction) -> Bool in
            tx.id == targetId
        })
        let reinsertedAmount: Int = reinserted.amountYen
        let reinsertedMemo: String? = reinserted.memo
        #expect(reinsertedAmount == -8_888)
        #expect(reinsertedMemo == "削除直後リモート再挿入")

        // Follow-up unrelated write MUST preserve the externally re-inserted row on disk.
        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 444,
            date: KMDate(rawValue: "2026-10-29"),
            payeeName: "後続無関係取引",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "再挿入保護確認",
            importedId: "post-reinsert-unrelated"
        ))
        let reopened = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let afterWriteTxs: [KMTransaction] = try await reopened.transactions(matching: .init())
        let surviving = try #require(afterWriteTxs.first { (tx: KMTransaction) -> Bool in
            tx.id == targetId
        })
        let survivingAmount: Int = surviving.amountYen
        let survivingMemo: String? = surviving.memo
        #expect(survivingAmount == -8_888)
        #expect(survivingMemo == "削除直後リモート再挿入")

        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let diskRows: [SDTransaction] = try verifyContext.fetch(FetchDescriptor<SDTransaction>())
        let targetDiskRows = diskRows.filter { (r: SDTransaction) -> Bool in r.recordId == targetId }
        #expect(targetDiskRows.count == 1)
        #expect(targetDiskRows.first?.deletedAt == nil)
        #expect(targetDiskRows.first?.amountYen == -8_888)
    }

    // MARK: - Blocker 2: consolidateDuplicates must not delete unobserved duplicates

    @Test func consolidateDuplicatesDoesNotDeleteUnobservedDuplicateRow() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)

        // Step 1: Inject an observed duplicate in SDAccount (so observed.hadDuplicateRows == true).
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            directContext.insert(
                SDAccount(
                    recordId: "acc-cash",
                    ordinal: 99,
                    name: "現金",
                    accountTypeRaw: KMAccountType.cash.rawValue,
                    balanceYen: 10_000,
                    updatedAt: Date(timeIntervalSince1970: 1_690_000_000)
                )
            )
            try directContext.save()
        }

        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        // Warm observed snapshot (observes duplicate acc-cash, single row for mig-exp-1).
        let initialTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let untouchedTx = try #require(initialTxs.first { (tx: KMTransaction) -> Bool in
            tx.importedId == "mig-exp-1"
        })
        let untouchedId: String = untouchedTx.id

        // Step 2: Before save, inject a late unobserved duplicate in SDTransaction for untouchedId.
        var injected = false
        store.beforeCommitSaveForTesting = {
            guard !injected else { return }
            injected = true
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            directContext.insert(
                SDTransaction(
                    recordId: untouchedId,
                    ordinal: 777,
                    date: untouchedTx.date.rawValue,
                    amountYen: -4_321,
                    kindRaw: untouchedTx.kind.rawValue,
                    payeeName: "未観測重複店",
                    accountId: untouchedTx.accountId,
                    categoryId: untouchedTx.categoryId,
                    memo: "未観測リモート重複",
                    updatedAt: Date(timeIntervalSince1970: 1_770_000_000)
                )
            )
            try directContext.save()
        }

        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 500,
            date: KMDate(rawValue: "2026-10-28"),
            payeeName: "無関係追加店",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "トリガー書き込み",
            importedId: "consolidate-trigger-tx"
        ))
        store.beforeCommitSaveForTesting = nil
        #expect(injected)

        // Verify: Observed duplicate acc-cash WAS consolidated to 1 row,
        // while unobserved duplicate on untouchedId MUST NOT have been deleted!
        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let accountRows: [SDAccount] = try verifyContext.fetch(FetchDescriptor<SDAccount>())
        let cashRows = accountRows.filter { (row: SDAccount) -> Bool in row.recordId == "acc-cash" }
        #expect(cashRows.count == 1)

        let txRows: [SDTransaction] = try verifyContext.fetch(FetchDescriptor<SDTransaction>())
        let untouchedRows = txRows.filter { (row: SDTransaction) -> Bool in row.recordId == untouchedId }
        #expect(untouchedRows.count == 2)
        #expect(untouchedRows.contains { (row: SDTransaction) -> Bool in row.memo == "未観測リモート重複" })
    }

    // MARK: - Blocker 3: KMAccount / KMCategory / KMTransaction updatedAt persistence

    @Test func domainUpdatedAtPersistsAcrossSwiftDataMigrationAndEdits() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (legacyStore, _) = try await seedLegacyStore(in: dir)
        let accTime = Date(timeIntervalSince1970: 1_760_100_000)
        let catTime = Date(timeIntervalSince1970: 1_760_200_000)
        let txTime = Date(timeIntervalSince1970: 1_760_300_000)

        // Persist a KMTransaction with an explicit non-nil domain updatedAt in legacy SQLite before migration.
        let relayTxId = "tx-domain-updated-at-non-nil"
        _ = try await legacyStore.saveRelayTransactions(
            [
                KMTransaction(
                    id: relayTxId,
                    date: KMDate(rawValue: "2026-10-27"),
                    amountYen: -2_345,
                    kind: .expense,
                    payeeName: "リレー更新日時テスト店",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "non-nil updatedAt 永続化確認",
                    importedId: "relay-domain-updated-at",
                    updatedAt: txTime
                )
            ],
            payees: []
        )

        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let migratedTx = try #require((try await store.transactions(matching: .init())).first { (t: KMTransaction) -> Bool in t.id == relayTxId })
        let migratedTxUpdatedAt: Date? = migratedTx.updatedAt
        #expect(migratedTxUpdatedAt != nil)
        #expect(migratedTxUpdatedAt == txTime)

        var account = try #require((try await store.accounts()).first { (a: KMAccount) -> Bool in a.id == "acc-cash" })
        account.updatedAt = accTime
        try await store.saveAccount(account)

        var category = try #require((try await store.categories()).first { (c: KMCategory) -> Bool in c.id == "cat-food" })
        category.updatedAt = catTime
        try await store.saveCategory(category)

        let createdTx = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 1_234,
            date: KMDate(rawValue: "2026-10-28"),
            payeeName: "更新日時保持テスト",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "updatedAt確認",
            importedId: "domain-updated-at-tx"
        ))
        let createdTxUpdatedAt: Date? = createdTx.updatedAt

        // Reopen a brand new KMSwiftDataStore instance from disk (no in-memory cache).
        let reopened = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let loadedAcc = try #require((try await reopened.accounts()).first { (a: KMAccount) -> Bool in a.id == "acc-cash" })
        let loadedCat = try #require((try await reopened.categories()).first { (c: KMCategory) -> Bool in c.id == "cat-food" })
        let reopenedTxs: [KMTransaction] = try await reopened.transactions(matching: .init())
        let loadedTx = try #require(reopenedTxs.first { (t: KMTransaction) -> Bool in t.id == createdTx.id })
        let loadedRelayTx = try #require(reopenedTxs.first { (t: KMTransaction) -> Bool in t.id == relayTxId })

        let loadedAccUpdatedAt: Date? = loadedAcc.updatedAt
        let loadedCatUpdatedAt: Date? = loadedCat.updatedAt
        let loadedRelayTxUpdatedAt: Date? = loadedRelayTx.updatedAt
        #expect(loadedAccUpdatedAt == accTime)
        #expect(loadedCatUpdatedAt == catTime)
        #expect(loadedTx.updatedAt == createdTxUpdatedAt)
        #expect(loadedRelayTxUpdatedAt != nil)
        #expect(loadedRelayTxUpdatedAt == txTime)
    }

    // MARK: - Blocker 4: mergeSyncRecords must not resurrect deleted transactions or overwrite newer remote edits

    @Test func mergeSyncRecordsDoesNotResurrectDeletedTransactionOrOverwriteNewerRemoteEdit() async throws {
        let localDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: localDir) }
        let remoteDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: remoteDir) }

        _ = try await seedLegacyStore(in: localDir)
        let localOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: localDir)
        guard case .migrated(let localStoreId, _, _) = localOutcome else {
            Issue.record("Expected local migration to succeed")
            return
        }
        let localStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: localDir, storeId: localStoreId)

        _ = try await seedLegacyStore(in: remoteDir)
        let remoteOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: remoteDir)
        guard case .migrated(let remoteStoreId, _, _) = remoteOutcome else {
            Issue.record("Expected remote migration to succeed")
            return
        }
        let remoteStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: remoteDir, storeId: remoteStoreId)

        let deletedTxId = "shared-deleted-tx"
        let editedTxId = "shared-edited-tx"
        let olderTime = Date(timeIntervalSince1970: 1_700_000_000)
        let newerTime = Date(timeIntervalSince1970: 1_750_000_000)

        // Seed older live copies in localStoreDir
        do {
            let localContainer = try makeDirectSyncContainer(storeDir: localStoreDir)
            let localContext = ModelContext(localContainer)
            localContext.insert(
                SDTransaction(
                    recordId: deletedTxId,
                    ordinal: 100,
                    date: "2026-10-20",
                    amountYen: -1_500,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "ローカル生存コピー",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "ローカル未削除",
                    updatedAt: olderTime,
                    deletedAt: nil
                )
            )
            localContext.insert(
                SDTransaction(
                    recordId: editedTxId,
                    ordinal: 101,
                    date: "2026-10-21",
                    amountYen: -1_000,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "ローカル古い店名",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "ローカル古いメモ",
                    updatedAt: olderTime,
                    deletedAt: nil
                )
            )
            try localContext.save()
        }

        // Seed newer tombstone + newer remote edit in remoteStoreDir
        do {
            let remoteContainer = try makeDirectSyncContainer(storeDir: remoteStoreDir)
            let remoteContext = ModelContext(remoteContainer)
            remoteContext.insert(
                SDTransaction(
                    recordId: deletedTxId,
                    ordinal: 100,
                    date: "2026-10-20",
                    amountYen: -1_500,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "リモート削除済み",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "リモート削除",
                    updatedAt: newerTime,
                    deletedAt: newerTime
                )
            )
            remoteContext.insert(
                SDTransaction(
                    recordId: editedTxId,
                    ordinal: 101,
                    date: "2026-10-21",
                    amountYen: -12_345,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "リモート新しい店名",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "リモート新しいメモ",
                    updatedAt: newerTime,
                    deletedAt: nil
                )
            )
            try remoteContext.save()
        }

        // Merge local into remote
        try KMSwiftDataStore.mergeSyncRecords(from: localStoreDir, into: remoteStoreDir)

        // Verify raw rows in remoteStoreDir
        do {
            let verifyContainer = try makeDirectSyncContainer(storeDir: remoteStoreDir)
            let verifyContext = ModelContext(verifyContainer)
            let rows: [SDTransaction] = try verifyContext.fetch(FetchDescriptor<SDTransaction>())

            let deletedRow = try #require(rows.first { (r: SDTransaction) -> Bool in r.recordId == deletedTxId })
            #expect(deletedRow.deletedAt != nil)

            let editedRow = try #require(rows.first { (r: SDTransaction) -> Bool in r.recordId == editedTxId })
            let editedAmount: Int = editedRow.amountYen
            let editedMemo: String? = editedRow.memo
            #expect(editedAmount == -12_345)
            #expect(editedMemo == "リモート新しいメモ")
            #expect(editedRow.deletedAt == nil)
        }

        // Verify via KMSwiftDataStore read API
        let remoteStore = try KMSwiftDataStore(baseDirectory: remoteDir, cloudKitPolicy: .disabled)
        let visibleTxs: [KMTransaction] = try await remoteStore.transactions(matching: .init())
        #expect(!visibleTxs.contains { (t: KMTransaction) -> Bool in t.id == deletedTxId })
        let visibleEdited = try #require(visibleTxs.first { (t: KMTransaction) -> Bool in t.id == editedTxId })
        let visibleAmount: Int = visibleEdited.amountYen
        let visibleMemo: String? = visibleEdited.memo
        #expect(visibleAmount == -12_345)
        #expect(visibleMemo == "リモート新しいメモ")
    }

    // MARK: - Blocker 5: Deterministic tie-breaker & SDTransaction tombstone consistency

    @Test func duplicateTieBreakIsDeterministicAndTransactionTombstoneResolutionIsConsistent() async throws {
        try await verifyEqualTimestampDuplicateTieBreakMatchesReadAndWrite()
        try await verifyTransactionTombstoneTwoRowAndThreeRowConsistency()
    }

    private func verifyEqualTimestampDuplicateTieBreakMatchesReadAndWrite() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let tiedTime = Date(timeIntervalSince1970: 1_755_000_000)

        // Insert two duplicate SDAccount rows with identical recordId and identical updatedAt
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            directContext.insert(
                SDAccount(
                    recordId: "acc-tie-test",
                    ordinal: 1,
                    name: "タイ口座A",
                    accountTypeRaw: KMAccountType.bank.rawValue,
                    balanceYen: 100_000,
                    updatedAt: tiedTime
                )
            )
            directContext.insert(
                SDAccount(
                    recordId: "acc-tie-test",
                    ordinal: 2,
                    name: "タイ口座B",
                    accountTypeRaw: KMAccountType.bank.rawValue,
                    balanceYen: 200_000,
                    updatedAt: tiedTime
                )
            )
            try directContext.save()
        }

        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let readAccounts = try await store.accounts()
        let readWinner = try #require(readAccounts.first { (a: KMAccount) -> Bool in a.id == "acc-tie-test" })
        let readWinnerName: String = readWinner.name
        let readWinnerBalance: Int = readWinner.balanceYen

        // Trigger a write so consolidateDuplicates runs on the observed duplicate
        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 250,
            date: KMDate(rawValue: "2026-10-28"),
            payeeName: "タイブレーク確認店",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: nil,
            importedId: "tie-break-trigger"
        ))

        let reopened = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let writeAccounts = try await reopened.accounts()
        let writeWinner = try #require(writeAccounts.first { (a: KMAccount) -> Bool in a.id == "acc-tie-test" })
        let writeWinnerName: String = writeWinner.name
        let writeWinnerBalance: Int = writeWinner.balanceYen

        #expect(writeWinnerName == readWinnerName)
        #expect(writeWinnerBalance == readWinnerBalance)

        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let diskAccs: [SDAccount] = try verifyContext.fetch(FetchDescriptor<SDAccount>())
        let tiedDiskAccs = diskAccs.filter { (a: SDAccount) -> Bool in a.recordId == "acc-tie-test" }
        #expect(tiedDiskAccs.count == 1)

        // Repeat in reversed insertion order (B then A) to prove order-independent determinism.
        let reversedDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: reversedDir) }
        _ = try await seedLegacyStore(in: reversedDir)
        let reversedOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: reversedDir)
        guard case .migrated(let reversedStoreId, _, _) = reversedOutcome else {
            Issue.record("Expected reversed migration to succeed")
            return
        }
        let reversedStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: reversedDir, storeId: reversedStoreId)
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: reversedStoreDir)
            let directContext = ModelContext(directContainer)
            directContext.insert(
                SDAccount(
                    recordId: "acc-tie-test",
                    ordinal: 2,
                    name: "タイ口座B",
                    accountTypeRaw: KMAccountType.bank.rawValue,
                    balanceYen: 200_000,
                    updatedAt: tiedTime
                )
            )
            directContext.insert(
                SDAccount(
                    recordId: "acc-tie-test",
                    ordinal: 1,
                    name: "タイ口座A",
                    accountTypeRaw: KMAccountType.bank.rawValue,
                    balanceYen: 100_000,
                    updatedAt: tiedTime
                )
            )
            try directContext.save()
        }
        let reversedStore = try KMSwiftDataStore(baseDirectory: reversedDir, cloudKitPolicy: .disabled)
        let reversedReadAccs = try await reversedStore.accounts()
        let reversedReadWinner = try #require(reversedReadAccs.first { (a: KMAccount) -> Bool in a.id == "acc-tie-test" })
        #expect(reversedReadWinner.name == readWinnerName)
        #expect(reversedReadWinner.balanceYen == readWinnerBalance)

        _ = try await reversedStore.saveManual(.init(
            kind: .expense,
            amountYen: 260,
            date: KMDate(rawValue: "2026-10-28"),
            payeeName: "逆順タイブレーク確認店",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: nil,
            importedId: "tie-break-trigger-reversed"
        ))
        let reversedReopened = try KMSwiftDataStore(baseDirectory: reversedDir, cloudKitPolicy: .disabled)
        let reversedWriteAccs = try await reversedReopened.accounts()
        let reversedWriteWinner = try #require(reversedWriteAccs.first { (a: KMAccount) -> Bool in a.id == "acc-tie-test" })
        #expect(reversedWriteWinner.name == readWinnerName)
        #expect(reversedWriteWinner.balanceYen == readWinnerBalance)

        let reversedVerifyContainer = try makeDirectSyncContainer(storeDir: reversedStoreDir)
        let reversedVerifyContext = ModelContext(reversedVerifyContainer)
        let reversedDiskAccs: [SDAccount] = try reversedVerifyContext.fetch(FetchDescriptor<SDAccount>())
        let reversedTiedDiskAccs = reversedDiskAccs.filter { (a: SDAccount) -> Bool in a.recordId == "acc-tie-test" }
        #expect(reversedTiedDiskAccs.count == 1)
    }

    private func verifyTransactionTombstoneTwoRowAndThreeRowConsistency() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        let outcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir)
        guard case .migrated(let storeId, _, _) = outcome else {
            Issue.record("Expected migration to succeed")
            return
        }

        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let t1 = Date(timeIntervalSince1970: 1_750_000_000)
        let t2 = Date(timeIntervalSince1970: 1_751_000_000)
        let t3 = Date(timeIntervalSince1970: 1_752_000_000)

        let twoRowId = "tx-dup-two-row-live"
        let threeRowId = "tx-dup-three-row-tombstone"

        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)

            // 2-row case: winner by updatedAt (t3) is a tombstone with older deletedAt (t1),
            // while loser is a live row with updatedAt = t2 (t1 < t2). Live row MUST win on both Read and Write!
            directContext.insert(
                SDTransaction(
                    recordId: twoRowId,
                    ordinal: 200,
                    date: "2026-10-25",
                    amountYen: -111,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "古い削除行",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "削除行メモ",
                    updatedAt: t3,
                    deletedAt: t1
                )
            )
            directContext.insert(
                SDTransaction(
                    recordId: twoRowId,
                    ordinal: 201,
                    date: "2026-10-25",
                    amountYen: -222,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "新しい生存行",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "生存行メモ",
                    updatedAt: t2,
                    deletedAt: nil
                )
            )

            // 3-row case: two active rows (t1, t2) + one newer tombstone (deletedAt = t3, updatedAt = t3).
            // Merging the two active rows MUST NOT bump winner.updatedAt to now and ignore the tombstone!
            directContext.insert(
                SDTransaction(
                    recordId: threeRowId,
                    ordinal: 300,
                    date: "2026-10-26",
                    amountYen: -333,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "生存行A",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "生存A",
                    updatedAt: t1,
                    deletedAt: nil
                )
            )
            directContext.insert(
                SDTransaction(
                    recordId: threeRowId,
                    ordinal: 301,
                    date: "2026-10-26",
                    amountYen: -444,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "生存行B",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "生存B",
                    updatedAt: t2,
                    deletedAt: nil
                )
            )
            directContext.insert(
                SDTransaction(
                    recordId: threeRowId,
                    ordinal: 302,
                    date: "2026-10-26",
                    amountYen: -555,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "新しい削除行C",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "削除C",
                    updatedAt: t3,
                    deletedAt: t3
                )
            )
            try directContext.save()
        }

        // Read path verification
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let readTxs = try await store.transactions(matching: .init())
        let readTwoRow = try #require(readTxs.first { (t: KMTransaction) -> Bool in t.id == twoRowId })
        let readTwoRowAmount: Int = readTwoRow.amountYen
        let readTwoRowMemo: String? = readTwoRow.memo
        #expect(readTwoRowAmount == -222)
        #expect(readTwoRowMemo == "生存行メモ")
        #expect(!readTxs.contains { (t: KMTransaction) -> Bool in t.id == threeRowId })

        // Trigger write to consolidate duplicates
        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 150,
            date: KMDate(rawValue: "2026-10-28"),
            payeeName: "墓石統合確認店",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: nil,
            importedId: "tombstone-consolidate-trigger"
        ))

        // Write path verification on reopened store + raw SwiftData rows
        let reopened = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        let writeTxs = try await reopened.transactions(matching: .init())
        let writeTwoRow = try #require(writeTxs.first { (t: KMTransaction) -> Bool in t.id == twoRowId })
        let writeTwoRowAmount: Int = writeTwoRow.amountYen
        let writeTwoRowMemo: String? = writeTwoRow.memo
        #expect(writeTwoRowAmount == -222)
        #expect(writeTwoRowMemo == "生存行メモ")
        #expect(!writeTxs.contains { (t: KMTransaction) -> Bool in t.id == threeRowId })

        let verifyContainer = try makeDirectSyncContainer(storeDir: storeDir)
        let verifyContext = ModelContext(verifyContainer)
        let diskRows: [SDTransaction] = try verifyContext.fetch(FetchDescriptor<SDTransaction>())
        let diskTwoRows = diskRows.filter { (r: SDTransaction) -> Bool in r.recordId == twoRowId }
        let diskThreeRows = diskRows.filter { (r: SDTransaction) -> Bool in r.recordId == threeRowId }
        #expect(diskTwoRows.count == 1)
        #expect(diskTwoRows.first?.deletedAt == nil)
        #expect(diskTwoRows.first?.amountYen == -222)
        #expect(diskThreeRows.count == 1)
        #expect(diskThreeRows.first?.deletedAt == t3)
    }


    // MARK: - Re-audit Blocker A: mergeSyncRecords LWW across non-transaction synced models

    @Test func mergeSyncRecordsPreservesNewerRemoteEditsAcrossNonTransactionModels() async throws {
        let localDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: localDir) }
        let remoteDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: remoteDir) }

        _ = try await seedLegacyStore(in: localDir)
        let localOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: localDir)
        guard case .migrated(let localStoreId, _, _) = localOutcome else {
            Issue.record("Expected local migration to succeed")
            return
        }
        _ = try await seedLegacyStore(in: remoteDir)
        let remoteOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: remoteDir)
        guard case .migrated(let remoteStoreId, _, _) = remoteOutcome else {
            Issue.record("Expected remote migration to succeed")
            return
        }

        let localStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: localDir, storeId: localStoreId)
        let remoteStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: remoteDir, storeId: remoteStoreId)
        let olderTime = Date(timeIntervalSince1970: 1_761_000_000)
        let newerTime = Date(timeIntervalSince1970: 1_762_000_000)
        let encoder = KMJSON.encoder()
        let decoder = KMJSON.decoder()

        // Stamp older local values + one strictly newer local account ("acc-bank")
        do {
            let localContainer = try makeDirectSyncContainer(storeDir: localStoreDir)
            let localCtx = ModelContext(localContainer)
            for acc in try localCtx.fetch(FetchDescriptor<SDAccount>()) {
                if acc.recordId == "acc-cash" {
                    acc.name = "古いローカル現金"
                    acc.balanceYen = 11_111
                    acc.updatedAt = olderTime
                } else if acc.recordId == "acc-bank" {
                    acc.name = "新しいローカル銀行"
                    acc.balanceYen = 888_888
                    acc.updatedAt = newerTime
                }
            }
            for cat in try localCtx.fetch(FetchDescriptor<SDCategory>()) where cat.recordId == "cat-food" {
                cat.name = "古いローカル食費"
                cat.updatedAt = olderTime
            }
            for grp in try localCtx.fetch(FetchDescriptor<SDCategoryGroup>()) where grp.recordId == "grp-exp" {
                grp.name = "古いローカル支出"
                grp.updatedAt = olderTime
            }
            for rcpt in try localCtx.fetch(FetchDescriptor<SDReceipt>()) {
                var decoded = try decoder.decode(KMReceipt.self, from: rcpt.payloadJSON)
                decoded.updatedAt = olderTime
                decoded.registration.lastError = "old-local-error"
                rcpt.updatedAt = olderTime
                rcpt.payloadJSON = try encoder.encode(decoded)
            }
            for sing in try localCtx.fetch(FetchDescriptor<SDSingletonState>()) where sing.key == "monthly-settings" {
                var budgets = try decoder.decode(KMMonthlyBudgetSettings.self, from: sing.payloadJSON)
                budgets.defaults["cat-food"] = 12_000
                sing.payloadJSON = try encoder.encode(budgets)
                sing.updatedAt = olderTime
            }
            let oldArtifactData = Data("old-local-artifact".utf8)
            let oldArtifactMeta = KMBackupManifest.Raw(
                id: "art-lww-shared",
                ownerKind: "receipt",
                ownerId: "r-1",
                contentType: "image/jpeg",
                createdAt: olderTime,
                present: true,
                entry: nil,
                size: oldArtifactData.count,
                sha256: KMMigrationVerifier.sha256Hex(oldArtifactData)
            )
            localCtx.insert(
                SDArtifact(
                    recordId: oldArtifactMeta.id,
                    ownerKind: oldArtifactMeta.ownerKind,
                    ownerId: oldArtifactMeta.ownerId,
                    contentType: oldArtifactMeta.contentType,
                    createdAt: olderTime,
                    metadataJSON: try encoder.encode(oldArtifactMeta),
                    payload: oldArtifactData,
                    sha256: KMMigrationVerifier.sha256Hex(oldArtifactData)
                )
            )
            try localCtx.save()
        }

        // Stamp newer remote edits on target store (and older "acc-bank")
        do {
            let remoteContainer = try makeDirectSyncContainer(storeDir: remoteStoreDir)
            let remoteCtx = ModelContext(remoteContainer)
            for acc in try remoteCtx.fetch(FetchDescriptor<SDAccount>()) {
                if acc.recordId == "acc-cash" {
                    acc.name = "新しい他端末現金"
                    acc.balanceYen = 99_999
                    acc.updatedAt = newerTime
                } else if acc.recordId == "acc-bank" {
                    acc.name = "古い他端末銀行"
                    acc.balanceYen = 100_000
                    acc.updatedAt = olderTime
                }
            }
            for cat in try remoteCtx.fetch(FetchDescriptor<SDCategory>()) where cat.recordId == "cat-food" {
                cat.name = "新しい他端末食費"
                cat.updatedAt = newerTime
            }
            for grp in try remoteCtx.fetch(FetchDescriptor<SDCategoryGroup>()) where grp.recordId == "grp-exp" {
                grp.name = "新しい他端末支出"
                grp.updatedAt = newerTime
            }
            for rcpt in try remoteCtx.fetch(FetchDescriptor<SDReceipt>()) {
                var decoded = try decoder.decode(KMReceipt.self, from: rcpt.payloadJSON)
                decoded.updatedAt = newerTime
                decoded.registration.lastError = "newer-remote-error"
                rcpt.updatedAt = newerTime
                rcpt.payloadJSON = try encoder.encode(decoded)
            }
            for sing in try remoteCtx.fetch(FetchDescriptor<SDSingletonState>()) where sing.key == "monthly-settings" {
                var budgets = try decoder.decode(KMMonthlyBudgetSettings.self, from: sing.payloadJSON)
                budgets.defaults["cat-food"] = 77_000
                sing.payloadJSON = try encoder.encode(budgets)
                sing.updatedAt = newerTime
            }
            let newArtifactData = Data("newer-remote-artifact".utf8)
            let newArtifactMeta = KMBackupManifest.Raw(
                id: "art-lww-shared",
                ownerKind: "receipt",
                ownerId: "r-1",
                contentType: "image/jpeg",
                createdAt: newerTime,
                present: true,
                entry: nil,
                size: newArtifactData.count,
                sha256: KMMigrationVerifier.sha256Hex(newArtifactData)
            )
            remoteCtx.insert(
                SDArtifact(
                    recordId: newArtifactMeta.id,
                    ownerKind: newArtifactMeta.ownerKind,
                    ownerId: newArtifactMeta.ownerId,
                    contentType: newArtifactMeta.contentType,
                    createdAt: newerTime,
                    metadataJSON: try encoder.encode(newArtifactMeta),
                    payload: newArtifactData,
                    sha256: KMMigrationVerifier.sha256Hex(newArtifactData)
                )
            )
            try remoteCtx.save()
        }

        try KMSwiftDataStore.mergeSyncRecords(from: localStoreDir, into: remoteStoreDir, now: Date())

        let mergedStore = try KMSwiftDataStore(baseDirectory: remoteDir, cloudKitPolicy: .disabled)
        let accounts = try await mergedStore.accounts()
        let cashAcc = try #require(accounts.first { (a: KMAccount) -> Bool in a.id == "acc-cash" })
        let bankAcc = try #require(accounts.first { (a: KMAccount) -> Bool in a.id == "acc-bank" })
        #expect(cashAcc.name == "新しい他端末現金")
        #expect(bankAcc.name == "新しいローカル銀行")

        let mergedSnapshot = try KMSwiftDataStore.readStagingSnapshot(from: remoteStoreDir)
        let persistedCashAcc = try #require(mergedSnapshot.accounts.first { (a: KMAccount) -> Bool in a.id == "acc-cash" })
        let persistedBankAcc = try #require(mergedSnapshot.accounts.first { (a: KMAccount) -> Bool in a.id == "acc-bank" })
        #expect(persistedCashAcc.balanceYen == 99_999)
        #expect(persistedBankAcc.balanceYen == 888_888)

        let categories = try await mergedStore.categories()
        let foodCat = try #require(categories.first { (c: KMCategory) -> Bool in c.id == "cat-food" })
        #expect(foodCat.name == "新しい他端末食費")

        let groups = try await mergedStore.categoryGroups()
        let expGroup = try #require(groups.first { (g: KMCategoryGroup) -> Bool in g.id == "grp-exp" })
        #expect(expGroup.name == "新しい他端末支出")

        let receipts = try await mergedStore.receipts()
        let firstReceipt = try #require(receipts.first)
        #expect(firstReceipt.updatedAt == newerTime)
        #expect(firstReceipt.registration.lastError == "newer-remote-error")

        let budgets = try await mergedStore.budgetSettings()
        #expect(budgets.defaults["cat-food"] == 77_000)

        let sharedArtifact = try #require(mergedSnapshot.artifacts.first { (a: KMBackupArtifact) -> Bool in a.metadata.id == "art-lww-shared" })
        #expect(sharedArtifact.data == Data("newer-remote-artifact".utf8))
    }

    // MARK: - Re-audit Blocker B: applyDelta soft-delete tombstone blocks resurrection on mergeSyncRecords

    @Test func deleteTransactionWritesTombstoneAndPreventsResurrectionDuringMergeSyncRecords() async throws {
        let localDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: localDir) }
        let remoteDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: remoteDir) }

        _ = try await seedLegacyStore(in: localDir)
        let localOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: localDir)
        guard case .migrated(let localStoreId, _, _) = localOutcome else {
            Issue.record("Expected local migration to succeed")
            return
        }
        _ = try await seedLegacyStore(in: remoteDir)
        let remoteOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: remoteDir)
        guard case .migrated(let remoteStoreId, _, _) = remoteOutcome else {
            Issue.record("Expected remote migration to succeed")
            return
        }

        let localStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: localDir, storeId: localStoreId)
        let remoteStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: remoteDir, storeId: remoteStoreId)
        let olderTime = Date(timeIntervalSince1970: 1_760_000_000)

        // Ensure both stores share the same transaction ID for "mig-exp-1", with older timestamp on local device.
        let remoteStore = try KMSwiftDataStore(baseDirectory: remoteDir, cloudKitPolicy: .disabled)
        let remoteTxs: [KMTransaction] = try await remoteStore.transactions(matching: .init())
        let targetTx = try #require(remoteTxs.first { (tx: KMTransaction) -> Bool in tx.importedId == "mig-exp-1" })
        let targetId: String = targetTx.id

        do {
            let localContainer = try makeDirectSyncContainer(storeDir: localStoreDir)
            let localCtx = ModelContext(localContainer)
            for row in try localCtx.fetch(FetchDescriptor<SDTransaction>()) where row.importedId == "mig-exp-1" {
                row.recordId = targetId
                row.updatedAt = olderTime
                row.deletedAt = nil
            }
            try localCtx.save()
        }

        // Delete through KMSwiftDataStore.deleteTransaction (applyDelta path) on remoteDir.
        try await remoteStore.deleteTransaction(id: targetId)

        // Verify tombstone is persisted on disk (not hard-deleted).
        do {
            let verifyContainer = try makeDirectSyncContainer(storeDir: remoteStoreDir)
            let verifyCtx = ModelContext(verifyContainer)
            let rows: [SDTransaction] = try verifyCtx.fetch(FetchDescriptor<SDTransaction>())
            let targetRow = try #require(rows.first { (r: SDTransaction) -> Bool in r.recordId == targetId })
            #expect(targetRow.deletedAt != nil)
        }

        // Merging older local store MUST NOT resurrect the deleted transaction.
        try KMSwiftDataStore.mergeSyncRecords(from: localStoreDir, into: remoteStoreDir, now: Date())

        let reopenedRemote = try KMSwiftDataStore(baseDirectory: remoteDir, cloudKitPolicy: .disabled)
        let afterMergeTxs: [KMTransaction] = try await reopenedRemote.transactions(matching: .init())
        #expect(!afterMergeTxs.contains { (tx: KMTransaction) -> Bool in tx.id == targetId })

        let verifyContainer = try makeDirectSyncContainer(storeDir: remoteStoreDir)
        let verifyCtx = ModelContext(verifyContainer)
        let diskRows: [SDTransaction] = try verifyCtx.fetch(FetchDescriptor<SDTransaction>())
        let targetDiskRows = diskRows.filter { (r: SDTransaction) -> Bool in r.recordId == targetId }
        #expect(targetDiskRows.count == 1)
        #expect(targetDiskRows.first?.deletedAt != nil)
    }

    // MARK: - Re-audit Blocker C: mergeTransactionGroup no-now-inflation & SDArtifact Read/Write tie-break parity

    @Test func mergeSyncRecordsPreservesNewerLocalEditOverDuplicateTargetTransactionsAndMatchesArtifactTieBreak() async throws {
        let localDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: localDir) }
        let remoteDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: remoteDir) }

        _ = try await seedLegacyStore(in: localDir)
        let localOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: localDir)
        guard case .migrated(let localStoreId, _, _) = localOutcome else {
            Issue.record("Expected local migration to succeed")
            return
        }
        _ = try await seedLegacyStore(in: remoteDir)
        let remoteOutcome = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: remoteDir)
        guard case .migrated(let remoteStoreId, _, _) = remoteOutcome else {
            Issue.record("Expected remote migration to succeed")
            return
        }

        let localStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: localDir, storeId: localStoreId)
        let remoteStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: remoteDir, storeId: remoteStoreId)

        let t1 = Date(timeIntervalSince1970: 1_760_001_000)
        let t2 = Date(timeIntervalSince1970: 1_760_002_000)
        let t3 = Date(timeIntervalSince1970: 1_760_003_000)
        let mergeNow = Date(timeIntervalSince1970: 1_760_009_000)
        let dupTxId = "tx-dup-no-now-inflation"
        let dupArtId = "art-dup-tie-parity"
        let encoder = KMJSON.encoder()

        // Remote has 2 older duplicate live SDTransaction rows (t1, t2 < t3 < mergeNow)
        // plus 2 duplicate SDArtifact rows with equal createdAt (empty stub + populated payload).
        let populatedPayload = Data("populated-artifact-payload".utf8)
        let artMeta = KMBackupManifest.Raw(
            id: dupArtId,
            ownerKind: "receipt",
            ownerId: "r-dup",
            contentType: "image/jpeg",
            createdAt: t2,
            present: true,
            entry: nil,
            size: populatedPayload.count,
            sha256: KMMigrationVerifier.sha256Hex(populatedPayload)
        )
        let artMetaJSON = try encoder.encode(artMeta)

        do {
            let remoteContainer = try makeDirectSyncContainer(storeDir: remoteStoreDir)
            let remoteCtx = ModelContext(remoteContainer)
            remoteCtx.insert(
                SDTransaction(
                    recordId: dupTxId,
                    ordinal: 401,
                    date: "2026-10-25",
                    amountYen: -1_000,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "古い重複1",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "古い重複メモ1",
                    updatedAt: t1,
                    deletedAt: nil
                )
            )
            remoteCtx.insert(
                SDTransaction(
                    recordId: dupTxId,
                    ordinal: 402,
                    date: "2026-10-25",
                    amountYen: -2_000,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "古い重複2",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "古い重複メモ2",
                    updatedAt: t2,
                    deletedAt: nil
                )
            )
            remoteCtx.insert(
                SDArtifact(
                    recordId: dupArtId,
                    ownerKind: artMeta.ownerKind,
                    ownerId: artMeta.ownerId,
                    contentType: artMeta.contentType,
                    createdAt: t2,
                    metadataJSON: artMetaJSON,
                    payload: Data(),
                    sha256: KMMigrationVerifier.sha256Hex(Data())
                )
            )
            remoteCtx.insert(
                SDArtifact(
                    recordId: dupArtId,
                    ownerKind: artMeta.ownerKind,
                    ownerId: artMeta.ownerId,
                    contentType: artMeta.contentType,
                    createdAt: t2,
                    metadataJSON: artMetaJSON,
                    payload: populatedPayload,
                    sha256: KMMigrationVerifier.sha256Hex(populatedPayload)
                )
            )
            try remoteCtx.save()
        }

        // Local has strictly newer edit (t3 > t2 > t1) and an empty-payload stub for dupArtId.
        do {
            let localContainer = try makeDirectSyncContainer(storeDir: localStoreDir)
            let localCtx = ModelContext(localContainer)
            localCtx.insert(
                SDTransaction(
                    recordId: dupTxId,
                    ordinal: 403,
                    date: "2026-10-25",
                    amountYen: -3_333,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "新しいローカル編集店",
                    accountId: "acc-cash",
                    categoryId: "cat-food",
                    memo: "新しいローカル編集",
                    updatedAt: t3,
                    deletedAt: nil
                )
            )
            localCtx.insert(
                SDArtifact(
                    recordId: dupArtId,
                    ownerKind: artMeta.ownerKind,
                    ownerId: artMeta.ownerId,
                    contentType: artMeta.contentType,
                    createdAt: t2,
                    metadataJSON: artMetaJSON,
                    payload: Data(),
                    sha256: KMMigrationVerifier.sha256Hex(Data())
                )
            )
            try localCtx.save()
        }

        // Verify Read path chooses populated artifact before merge.
        let readBefore = try KMSwiftDataStore.readStagingSnapshot(from: remoteStoreDir)
        let readArtBefore = try #require(readBefore.artifacts.first { (a: KMBackupArtifact) -> Bool in a.metadata.id == dupArtId })
        #expect(readArtBefore.data == populatedPayload)

        try KMSwiftDataStore.mergeSyncRecords(from: localStoreDir, into: remoteStoreDir, now: mergeNow)

        // Verify newer local edit (t3) beat older duplicated target rows (t1, t2) without being inflated to mergeNow.
        let mergedStore = try KMSwiftDataStore(baseDirectory: remoteDir, cloudKitPolicy: .disabled)
        let mergedTxs: [KMTransaction] = try await mergedStore.transactions(matching: .init())
        let mergedTx = try #require(mergedTxs.first { (tx: KMTransaction) -> Bool in tx.id == dupTxId })
        let mergedAmount: Int = mergedTx.amountYen
        let mergedMemo: String? = mergedTx.memo
        #expect(mergedAmount == -3_333)
        #expect(mergedMemo == "新しいローカル編集")

        let verifyContainer = try makeDirectSyncContainer(storeDir: remoteStoreDir)
        let verifyCtx = ModelContext(verifyContainer)
        let diskTxs: [SDTransaction] = try verifyCtx.fetch(FetchDescriptor<SDTransaction>())
        let dupTxRows = diskTxs.filter { (r: SDTransaction) -> Bool in r.recordId == dupTxId }
        #expect(dupTxRows.count == 1)
        #expect(dupTxRows.first?.updatedAt == t3)

        let diskArts: [SDArtifact] = try verifyCtx.fetch(FetchDescriptor<SDArtifact>())
        let dupArtRows = diskArts.filter { (r: SDArtifact) -> Bool in r.recordId == dupArtId }
        #expect(dupArtRows.count == 1)
        #expect(dupArtRows.first?.payload == populatedPayload)
    }

    // MARK: - PR #646 Re-Audit Blocker Regression Tests

    @Test func mergeSyncRecordsPreservesTargetDuplicateLoserFieldsIncludingTargetOnlyKeys() async throws {
        let sourceDir = try makeTempDir()
        let targetDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: targetDir)
        }

        _ = try await seedLegacyStore(in: sourceDir)
        _ = try await seedLegacyStore(in: targetDir)
        guard case .migrated(let sourceStoreId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: sourceDir),
              case .migrated(let targetStoreId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: targetDir)
        else {
            Issue.record("Expected both migrations to succeed")
            return
        }

        let sourceStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: sourceDir, storeId: sourceStoreId)
        let targetStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: targetDir, storeId: targetStoreId)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let mergeNow = Date(timeIntervalSince1970: 1_760_009_999)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let dupAccId = "acc-target-only-dup"
        let dupGroupId = "grp-target-only-dup"

        do {
            let targetContainer = try makeDirectSyncContainer(storeDir: targetStoreDir)
            let targetCtx = ModelContext(targetContainer)
            // Winner (newer t2) lacks statementProviderRaw and domainUpdatedAt; loser (older t1) has them.
            targetCtx.insert(
                SDAccount(
                    recordId: dupAccId,
                    ordinal: 90,
                    name: "楽天カード",
                    closed: false,
                    accountTypeRaw: KMAccountType.creditCard.rawValue,
                    balanceYen: -5_000,
                    statementProviderRaw: nil,
                    offbudget: false,
                    domainUpdatedAt: nil,
                    updatedAt: t2
                )
            )
            targetCtx.insert(
                SDAccount(
                    recordId: dupAccId,
                    ordinal: 91,
                    name: "楽天カード旧",
                    closed: false,
                    accountTypeRaw: KMAccountType.creditCard.rawValue,
                    balanceYen: -4_000,
                    statementProviderRaw: KMStatementProvider.rakutenCard.rawValue,
                    offbudget: false,
                    domainUpdatedAt: t1,
                    updatedAt: t1
                )
            )
            // Target-only duplicate category group: winner has ["cat-a"], loser has ["cat-b"].
            targetCtx.insert(
                SDCategoryGroup(
                    recordId: dupGroupId,
                    ordinal: 90,
                    name: "特別費",
                    isIncome: false,
                    hidden: false,
                    categoryIdsJSON: try encoder.encode(["cat-a"]),
                    updatedAt: t2
                )
            )
            targetCtx.insert(
                SDCategoryGroup(
                    recordId: dupGroupId,
                    ordinal: 91,
                    name: "特別費旧",
                    isIncome: false,
                    hidden: false,
                    categoryIdsJSON: try encoder.encode(["cat-b"]),
                    updatedAt: t1
                )
            )
            try targetCtx.save()
        }

        try KMSwiftDataStore.mergeSyncRecords(from: sourceStoreDir, into: targetStoreDir, now: mergeNow)

        let verifyContainer = try makeDirectSyncContainer(storeDir: targetStoreDir)
        let verifyCtx = ModelContext(verifyContainer)

        let accRows: [SDAccount] = try verifyCtx.fetch(FetchDescriptor<SDAccount>())
            .filter { $0.recordId == dupAccId }
        #expect(accRows.count == 1)
        let mergedAcc = try #require(accRows.first)
        #expect(mergedAcc.name == "楽天カード")
        #expect(mergedAcc.statementProviderRaw == KMStatementProvider.rakutenCard.rawValue)
        #expect(mergedAcc.domainUpdatedAt == t1)
        #expect(mergedAcc.updatedAt == t2)

        let groupRows: [SDCategoryGroup] = try verifyCtx.fetch(FetchDescriptor<SDCategoryGroup>())
            .filter { $0.recordId == dupGroupId }
        #expect(groupRows.count == 1)
        let mergedGroup = try #require(groupRows.first)
        let mergedCategoryIds = try decoder.decode([String].self, from: mergedGroup.categoryIdsJSON)
        #expect(mergedCategoryIds.contains("cat-a"))
        #expect(mergedCategoryIds.contains("cat-b"))
        #expect(mergedGroup.updatedAt == t2)
    }

    @Test func mergeSyncRecordsPropagatesSourceTombstonesToLiveTargetAndAbsentKeys() async throws {
        let sourceDir = try makeTempDir()
        let targetDir = try makeTempDir()
        let thirdDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: targetDir)
            try? FileManager.default.removeItem(at: thirdDir)
        }

        _ = try await seedLegacyStore(in: sourceDir)
        _ = try await seedLegacyStore(in: targetDir)
        _ = try await seedLegacyStore(in: thirdDir)
        guard case .migrated(let sourceStoreId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: sourceDir),
              case .migrated(let targetStoreId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: targetDir),
              case .migrated(let thirdStoreId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: thirdDir)
        else {
            Issue.record("Expected all migrations to succeed")
            return
        }

        let sourceStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: sourceDir, storeId: sourceStoreId)
        let targetStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: targetDir, storeId: targetStoreId)
        let thirdStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: thirdDir, storeId: thirdStoreId)

        let sourceStore = try KMSwiftDataStore(baseDirectory: sourceDir, cloudKitPolicy: .disabled)
        let targetStoreBefore = try KMSwiftDataStore(baseDirectory: targetDir, cloudKitPolicy: .disabled)
        let sourceTxs: [KMTransaction] = try await sourceStore.transactions(matching: .init())
        let targetTx = try #require(sourceTxs.first { $0.importedId == "mig-exp-1" })
        let targetTxId = targetTx.id

        // Align recordId in target so both devices share the exact same transaction key.
        let targetInitialTxs: [KMTransaction] = try await targetStoreBefore.transactions(matching: .init())
        let targetLocalTx = try #require(targetInitialTxs.first { $0.importedId == "mig-exp-1" })
        let tOld = Date(timeIntervalSince1970: 1_760_000_100)
        let tDelete = Date(timeIntervalSince1970: 1_760_000_500)
        let mergeNow = Date(timeIntervalSince1970: 1_760_000_900)
        let absentKey = "tx-source-only-deleted"

        do {
            let targetContainer = try makeDirectSyncContainer(storeDir: targetStoreDir)
            let targetCtx = ModelContext(targetContainer)
            let rows: [SDTransaction] = try targetCtx.fetch(FetchDescriptor<SDTransaction>())
            if let row = rows.first(where: { $0.recordId == targetLocalTx.id }) {
                row.recordId = targetTxId
                row.updatedAt = tOld
                row.deletedAt = nil
            }
            try targetCtx.save()
        }

        // Source deletes `targetTxId` at `tDelete` and also holds a tombstone for `absentKey`.
        do {
            let sourceContainer = try makeDirectSyncContainer(storeDir: sourceStoreDir)
            let sourceCtx = ModelContext(sourceContainer)
            let rows: [SDTransaction] = try sourceCtx.fetch(FetchDescriptor<SDTransaction>())
            let row = try #require(rows.first(where: { $0.recordId == targetTxId }))
            row.deletedAt = tDelete
            row.updatedAt = tDelete
            sourceCtx.insert(
                SDTransaction(
                    recordId: absentKey,
                    ordinal: 99,
                    date: "2026-10-20",
                    amountYen: -1_500,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "削除済店",
                    categoryName: "食費",
                    accountId: "acc-cash",
                    cleared: true,
                    excludedFromSpending: nil,
                    categoryId: "cat-food",
                    memo: nil,
                    importedId: nil,
                    isSplit: nil,
                    transferAccountId: nil,
                    transferId: nil,
                    splitsJSON: nil,
                    reconciled: nil,
                    payeeId: nil,
                    updatedAt: tDelete,
                    deletedAt: tDelete
                )
            )
            try sourceCtx.save()
        }

        // 3rd stale device still has a live older row for `absentKey` at `tOld < tDelete`.
        do {
            let thirdContainer = try makeDirectSyncContainer(storeDir: thirdStoreDir)
            let thirdCtx = ModelContext(thirdContainer)
            thirdCtx.insert(
                SDTransaction(
                    recordId: absentKey,
                    ordinal: 99,
                    date: "2026-10-20",
                    amountYen: -1_500,
                    kindRaw: KMTransactionKind.expense.rawValue,
                    payeeName: "削除済店",
                    categoryName: "食費",
                    accountId: "acc-cash",
                    cleared: true,
                    excludedFromSpending: nil,
                    categoryId: "cat-food",
                    memo: nil,
                    importedId: nil,
                    isSplit: nil,
                    transferAccountId: nil,
                    transferId: nil,
                    splitsJSON: nil,
                    reconciled: nil,
                    payeeId: nil,
                    updatedAt: tOld,
                    deletedAt: nil
                )
            )
            try thirdCtx.save()
        }

        // 1. Merge Source -> Target: live `targetTxId` must be tombstoned, and `absentKey` tombstone inserted.
        try KMSwiftDataStore.mergeSyncRecords(from: sourceStoreDir, into: targetStoreDir, now: mergeNow)

        let targetStoreAfter = try KMSwiftDataStore(baseDirectory: targetDir, cloudKitPolicy: .disabled)
        let liveAfterMerge: [KMTransaction] = try await targetStoreAfter.transactions(matching: .init())
        #expect(!liveAfterMerge.contains { $0.id == targetTxId })
        #expect(!liveAfterMerge.contains { $0.id == absentKey })

        do {
            let verifyContainer = try makeDirectSyncContainer(storeDir: targetStoreDir)
            let verifyCtx = ModelContext(verifyContainer)
            let diskRows: [SDTransaction] = try verifyCtx.fetch(FetchDescriptor<SDTransaction>())
            let tombstonedTarget = try #require(diskRows.first { $0.recordId == targetTxId })
            #expect(tombstonedTarget.deletedAt == tDelete)
            let propagatedAbsent = try #require(diskRows.first { $0.recordId == absentKey })
            #expect(propagatedAbsent.deletedAt == tDelete)
        }

        // 2. Merge 3rd stale device -> Target: `absentKey` must NOT resurrect.
        try KMSwiftDataStore.mergeSyncRecords(from: thirdStoreDir, into: targetStoreDir, now: mergeNow.addingTimeInterval(60))
        let targetStoreFinal = try KMSwiftDataStore(baseDirectory: targetDir, cloudKitPolicy: .disabled)
        let liveAfterThird: [KMTransaction] = try await targetStoreFinal.transactions(matching: .init())
        #expect(!liveAfterThird.contains { $0.id == absentKey })
    }

    @Test func undoTransactionDeletionAdvancesUpdatedAtPastPrevDeletedAtAndSurvivesRemoteTombstoneMerge() async throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        _ = try await seedLegacyStore(in: dirA)
        guard case .migrated(let storeIdA, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dirA) else {
            Issue.record("Expected migration to succeed")
            return
        }

        // Clone Device A's migrated store directory to Device B so both devices share the same seeded record IDs.
        try FileManager.default.removeItem(at: dirB)
        try FileManager.default.copyItem(at: dirA, to: dirB)

        let storeDirA = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dirA, storeId: storeIdA)
        let storeDirB = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dirB, storeId: storeIdA)

        let storeA = try KMSwiftDataStore(baseDirectory: dirA, cloudKitPolicy: .disabled)
        let transfer = try await storeA.saveTransfer(.init(
            amountYen: 12_000,
            date: KMDate(rawValue: "2026-10-29"),
            sourceAccountId: "acc-bank",
            destinationAccountId: "acc-cash",
            memo: "振替復元テスト",
            importedId: "undo-transfer-1"
        ))
        let leg1Id = transfer.id
        let leg2Id = try #require(transfer.transferId)

        let accountsBeforeDelete = try await storeA.accounts()
        let bankBalanceBefore = try #require(accountsBeforeDelete.first { $0.id == "acc-bank" }).balanceYen
        let cashBalanceBefore = try #require(accountsBeforeDelete.first { $0.id == "acc-cash" }).balanceYen

        // Delete with a future timestamp (simulating clock skew: wall clock `now` < `futureDeletedAt`).
        let futureDeletedAt = Date().addingTimeInterval(3_600)
        let deletion = try await storeA.deleteTransaction(id: leg1Id, expected: nil, at: futureDeletedAt)

        // Stamp both tombstone rows on disk with `futureDeletedAt` (as if Device A's clock was ahead
        // when deleting, or a skewed remote tombstone arrived).
        do {
            let containerA = try makeDirectSyncContainer(storeDir: storeDirA)
            let ctxA = ModelContext(containerA)
            let rows: [SDTransaction] = try ctxA.fetch(FetchDescriptor<SDTransaction>())
            for row in rows where row.recordId == leg1Id || row.recordId == leg2Id {
                row.deletedAt = futureDeletedAt
                row.updatedAt = futureDeletedAt
            }
            try ctxA.save()
        }

        // Propagate the skewed tombstone to Device B before undoing on Device A.
        try KMSwiftDataStore.mergeSyncRecords(from: storeDirA, into: storeDirB, now: Date())

        // Undo deletion on Device A while current wall clock is still < futureDeletedAt.
        let storeAForUndo = try KMSwiftDataStore(baseDirectory: dirA, cloudKitPolicy: .disabled)
        try await storeAForUndo.undoTransactionDeletion(id: deletion.id, at: Date())

        // Both legs must now have deletedAt == nil and updatedAt strictly > futureDeletedAt.
        do {
            let verifyContainer = try makeDirectSyncContainer(storeDir: storeDirA)
            let verifyCtx = ModelContext(verifyContainer)
            let rows: [SDTransaction] = try verifyCtx.fetch(FetchDescriptor<SDTransaction>())
            let row1 = try #require(rows.first { $0.recordId == leg1Id })
            let row2 = try #require(rows.first { $0.recordId == leg2Id })
            #expect(row1.deletedAt == nil)
            #expect(row2.deletedAt == nil)
            #expect(row1.updatedAt > futureDeletedAt)
            #expect(row2.updatedAt > futureDeletedAt)
        }

        // Merging Device B (which still holds the tombstone at futureDeletedAt) back into Device A
        // must NOT re-delete either leg, and balances must remain intact.
        try KMSwiftDataStore.mergeSyncRecords(from: storeDirB, into: storeDirA, now: Date())

        let storeAFinal = try KMSwiftDataStore(baseDirectory: dirA, cloudKitPolicy: .disabled)
        let finalTxs: [KMTransaction] = try await storeAFinal.transactions(matching: .init(includeIncomingTransfers: true))
        #expect(finalTxs.contains { $0.id == leg1Id })
        #expect(finalTxs.contains { $0.id == leg2Id })

        let accountsFinal = try await storeAFinal.accounts()
        let bankBalanceFinal = try #require(accountsFinal.first { $0.id == "acc-bank" }).balanceYen
        let cashBalanceFinal = try #require(accountsFinal.first { $0.id == "acc-cash" }).balanceYen
        #expect(bankBalanceFinal == bankBalanceBefore)
        #expect(cashBalanceFinal == cashBalanceBefore)
    }

    @Test func rowCountInvariantRemoteSoftDeleteAndInPlaceUpdateDiscardStaleCacheAndRejectNoOp() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        guard case .migrated(let storeId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir) else {
            Issue.record("Expected migration to succeed")
            return
        }
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)

        let initialTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let tx1 = try #require(initialTxs.first { $0.importedId == "mig-exp-1" })
        let tx1Id = tx1.id

        // 1. Row-count-invariant remote soft-delete (same row count, SDHouseholdMeta untouched).
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directCtx = ModelContext(directContainer)
            let rows: [SDTransaction] = try directCtx.fetch(FetchDescriptor<SDTransaction>())
            let row = try #require(rows.first { $0.recordId == tx1Id })
            let deletedAt = Date().addingTimeInterval(60)
            row.deletedAt = deletedAt
            row.updatedAt = deletedAt
            try directCtx.save()
        }

        // Write to an unrelated collection (settings): `hasUnobservedCollectionDrift` must detect
        // the row-count-invariant transaction soft-delete and discard `cachedStore`.
        var settings = try await store.settings()
        settings.requireSamePaymentSourceForAutoMatch.toggle()
        try await store.saveSettings(settings)

        let txsAfterSettingsSave: [KMTransaction] = try await store.transactions(matching: .init())
        #expect(!txsAfterSettingsSave.contains { $0.id == tx1Id })

        // 2. Row-count-invariant remote in-place update + no-op save must throw `.staleRevision`.
        let remainingTx = try #require(txsAfterSettingsSave.first)
        let remainingTxId = remainingTx.id
        do {
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directCtx = ModelContext(directContainer)
            let rows: [SDTransaction] = try directCtx.fetch(FetchDescriptor<SDTransaction>())
            let row = try #require(rows.first { $0.recordId == remainingTxId })
            row.memo = "リモートインプレース更新"
            row.updatedAt = Date().addingTimeInterval(120)
            try directCtx.save()
        }

        let currentSettings = try await store.settings()
        do {
            try await store.saveSettings(currentSettings)
            Issue.record("Expected staleRevision on no-op save when an unobserved collection drifted in place")
        } catch let error as KMDataError {
            #expect(error == .staleRevision)
        }
    }

    @Test func patchObservedCollectionDiscardsCacheWhenSameCollectionUntouchedKeyChangesPostSave() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await seedLegacyStore(in: dir)
        guard case .migrated(let storeId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir) else {
            Issue.record("Expected migration to succeed")
            return
        }
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)

        let initialTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let untouched = try #require(initialTxs.first { $0.importedId == "mig-exp-1" })
        let untouchedId = untouched.id

        // Mutate an untouched key in the SAME collection right after `context.save()` without changing meta.
        var injected = false
        store.afterCommitSaveForTesting = {
            guard !injected else { return }
            injected = true
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directCtx = ModelContext(directContainer)
            let rows: [SDTransaction] = try directCtx.fetch(FetchDescriptor<SDTransaction>())
            let row = try #require(rows.first { $0.recordId == untouchedId })
            row.amountYen = -4_321
            row.memo = "コミット直後リモート変更"
            row.updatedAt = Date().addingTimeInterval(180)
            try directCtx.save()
        }

        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 300,
            date: KMDate(rawValue: "2026-10-30"),
            payeeName: "新規別取引",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "ローカル保存",
            importedId: "post-save-same-col-test"
        ))
        store.afterCommitSaveForTesting = nil
        #expect(injected)

        // `patchObservedCollection` must have returned `nil` and discarded `cachedStore`,
        // so the very next read sees the remote mutation immediately.
        let reloadedTxs: [KMTransaction] = try await store.transactions(matching: .init())
        let updated = try #require(reloadedTxs.first { $0.id == untouchedId })
        #expect(updated.amountYen == -4_321)
        #expect(updated.memo == "コミット直後リモート変更")
    }

    @Test func mergeSyncRecordsPreservesReconciliationRunCompletedAt() async throws {
        let sourceDir = try makeTempDir()
        let targetDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: targetDir)
        }

        _ = try await seedLegacyStore(in: sourceDir)
        _ = try await seedLegacyStore(in: targetDir)
        guard case .migrated(let sourceStoreId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: sourceDir),
              case .migrated(let targetStoreId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: targetDir)
        else {
            Issue.record("Expected both migrations to succeed")
            return
        }

        let sourceStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: sourceDir, storeId: sourceStoreId)
        let targetStoreDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: targetDir, storeId: targetStoreId)

        let tCreated = Date(timeIntervalSince1970: 1_760_000_000)
        let tOld = Date(timeIntervalSince1970: 1_760_000_100)
        let tNew = Date(timeIntervalSince1970: 1_760_000_500)
        let mergeNow = Date(timeIntervalSince1970: 1_760_009_000)
        let encoder = KMJSON.encoder()
        let decoder = KMJSON.decoder()

        let runTargetNewer = "run-target-newer"
        let runSourceNewer = "run-source-newer"

        func makeRun(id: String, completedAt: Date) -> KMReconciliationRun {
            KMReconciliationRun(
                runId: id,
                createdAt: tCreated,
                completedAt: completedAt,
                mode: "auto",
                analysis: nil,
                inputFingerprint: "fp-\(id)",
                ruleVersion: "v1",
                candidates: [],
                statementResults: [],
                receiptResults: []
            )
        }

        do {
            let sourceContainer = try makeDirectSyncContainer(storeDir: sourceStoreDir)
            let sourceCtx = ModelContext(sourceContainer)
            let r1 = makeRun(id: runTargetNewer, completedAt: tOld)
            let r2 = makeRun(id: runSourceNewer, completedAt: tNew)
            sourceCtx.insert(SDReconciliationRun(recordId: r1.runId, ordinal: 0, createdAt: r1.createdAt, completedAt: r1.completedAt, payloadJSON: try encoder.encode(r1)))
            sourceCtx.insert(SDReconciliationRun(recordId: r2.runId, ordinal: 1, createdAt: r2.createdAt, completedAt: r2.completedAt, payloadJSON: try encoder.encode(r2)))
            try sourceCtx.save()
        }

        do {
            let targetContainer = try makeDirectSyncContainer(storeDir: targetStoreDir)
            let targetCtx = ModelContext(targetContainer)
            let r1 = makeRun(id: runTargetNewer, completedAt: tNew)
            let r2 = makeRun(id: runSourceNewer, completedAt: tOld)
            targetCtx.insert(SDReconciliationRun(recordId: r1.runId, ordinal: 0, createdAt: r1.createdAt, completedAt: r1.completedAt, payloadJSON: try encoder.encode(r1)))
            targetCtx.insert(SDReconciliationRun(recordId: r2.runId, ordinal: 1, createdAt: r2.createdAt, completedAt: r2.completedAt, payloadJSON: try encoder.encode(r2)))
            try targetCtx.save()
        }

        try KMSwiftDataStore.mergeSyncRecords(from: sourceStoreDir, into: targetStoreDir, now: mergeNow)

        let verifyContainer = try makeDirectSyncContainer(storeDir: targetStoreDir)
        let verifyCtx = ModelContext(verifyContainer)
        let diskRuns: [SDReconciliationRun] = try verifyCtx.fetch(FetchDescriptor<SDReconciliationRun>())

        let row1 = try #require(diskRuns.first { $0.recordId == runTargetNewer })
        let decoded1 = try decoder.decode(KMReconciliationRun.self, from: row1.payloadJSON)
        #expect(row1.completedAt == tNew)
        #expect(decoded1.completedAt == tNew)

        let row2 = try #require(diskRuns.first { $0.recordId == runSourceNewer })
        let decoded2 = try decoder.decode(KMReconciliationRun.self, from: row2.payloadJSON)
        #expect(row2.completedAt == tNew)
        #expect(decoded2.completedAt == tNew)
    }

    @Test func deviceLocalSettingsChangeDoesNotBumpSyncSettingsOrRollBackRemoteHouseholdSettings() async throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        _ = try await seedLegacyStore(in: dirA)
        _ = try await seedLegacyStore(in: dirB)
        guard case .migrated(let storeIdA, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dirA),
              case .migrated(let storeIdB, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dirB)
        else {
            Issue.record("Expected both migrations to succeed")
            return
        }

        let storeDirA = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dirA, storeId: storeIdA)
        let storeDirB = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dirB, storeId: storeIdB)

        let tBase = Date(timeIntervalSince1970: 1_760_000_100)
        let tRemote = Date(timeIntervalSince1970: 1_760_000_500)
        let encoder = JSONEncoder()

        // Pin Device A's sync settings timestamp to `tBase` (requireSamePaymentSourceForAutoMatch = true)
        // and Device B's to newer `tRemote` (requireSamePaymentSourceForAutoMatch = false).
        let revisionBefore: Int
        do {
            let containerA = try makeDirectSyncContainer(storeDir: storeDirA)
            let ctxA = ModelContext(containerA)
            let metas: [SDHouseholdMeta] = try ctxA.fetch(FetchDescriptor<SDHouseholdMeta>())
            revisionBefore = try #require(metas.first).revision
            let singletons: [SDSingletonState] = try ctxA.fetch(FetchDescriptor<SDSingletonState>())
            let settingsRow = try #require(singletons.first { $0.key == "settings" })
            var baseSettings = KMAppSettings()
            baseSettings.requireSamePaymentSourceForAutoMatch = true
            settingsRow.payloadJSON = try encoder.encode(baseSettings.syncedHouseholdSettings)
            settingsRow.updatedAt = tBase
            try ctxA.save()
        }

        do {
            let containerB = try makeDirectSyncContainer(storeDir: storeDirB)
            let ctxB = ModelContext(containerB)
            let singletons: [SDSingletonState] = try ctxB.fetch(FetchDescriptor<SDSingletonState>())
            let settingsRow = try #require(singletons.first { $0.key == "settings" })
            var remoteSettings = KMAppSettings()
            remoteSettings.requireSamePaymentSourceForAutoMatch = false
            settingsRow.payloadJSON = try encoder.encode(remoteSettings.syncedHouseholdSettings)
            settingsRow.updatedAt = tRemote
            try ctxB.save()
        }

        // Toggle ONLY device-local settings (`theme`, `receiptMaskingEnabled`) on Device A.
        let storeA = try KMSwiftDataStore(baseDirectory: dirA, cloudKitPolicy: .disabled)
        var localSettings = try await storeA.settings()
        localSettings.theme = .dark
        localSettings.receiptMaskingEnabled = false
        try await storeA.saveSettings(localSettings)

        // Device A's `SDHouseholdMeta.revision` and `SDSingletonState("settings").updatedAt` must NOT change.
        do {
            let verifyContainerA = try makeDirectSyncContainer(storeDir: storeDirA)
            let verifyCtxA = ModelContext(verifyContainerA)
            let metas: [SDHouseholdMeta] = try verifyCtxA.fetch(FetchDescriptor<SDHouseholdMeta>())
            #expect(try #require(metas.first).revision == revisionBefore)
            let singletons: [SDSingletonState] = try verifyCtxA.fetch(FetchDescriptor<SDSingletonState>())
            let settingsRow = try #require(singletons.first { $0.key == "settings" })
            #expect(settingsRow.updatedAt == tBase)
        }

        // Merging Device B into Device A must apply Device B's newer household setting
        // while keeping Device A's device-local theme & receiptMaskingEnabled intact.
        try KMSwiftDataStore.mergeSyncRecords(from: storeDirB, into: storeDirA, now: Date())

        let storeAFinal = try KMSwiftDataStore(baseDirectory: dirA, cloudKitPolicy: .disabled)
        let mergedSettings = try await storeAFinal.settings()
        #expect(mergedSettings.requireSamePaymentSourceForAutoMatch == false)
        #expect(mergedSettings.theme == .dark)
        #expect(mergedSettings.receiptMaskingEnabled == false)
    }

    @Test func blocker1aReceiptMergePreservesAISuggestionAndConfirmedSubfields() {
        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let winner = KMReceipt(
            id: "r-b1a",
            createdAt: t2,
            updatedAt: t2,
            image: nil,
            extraction: nil,
            aiFlowId: " ",
            itemCategories: [nil],
            reviewedWarnings: [1],
            classificationAttempt: nil,
            aiSuggestion: .init(
                categoryId: nil,
                source: .unclassified,
                probabilities: nil,
                model: nil,
                attemptedAt: nil,
                flowId: nil,
                categoryRules: nil
            ),
            confirmedValue: .init(
                merchant: "勝者ストア",
                purchasedDate: KMDate(rawValue: "2026-10-10"),
                purchasedTime: " ",
                totalAmountYen: 1200,
                categoryId: "cat-food",
                accountId: "acc-cash",
                excludedFromSpending: nil,
                memo: "",
                taxAmountYen: nil,
                items: [.init(id: "i1", name: "りんご", amountYen: 1200, quantity: nil, unitPriceYen: nil, categoryId: nil, taxRatePercent: nil)],
                adjustments: [],
                taxes: []
            ),
            registration: .init(status: .applied, actualTransactionId: "tx-1", lastError: nil)
        )
        let loser = KMReceipt(
            id: "r-b1a",
            createdAt: t1,
            updatedAt: t1,
            image: .init(blobId: "blob-1", contentType: "image/jpeg", sizeBytes: 1024),
            extraction: nil,
            aiFlowId: "flow-loser",
            itemCategories: ["cat-food"],
            reviewedWarnings: [2],
            classificationAttempt: nil,
            aiSuggestion: .init(
                categoryId: "cat-food",
                source: .jev,
                probabilities: ["cat-food": 0.9],
                model: "jev-v1",
                attemptedAt: t1,
                flowId: "flow-loser",
                categoryRules: nil
            ),
            confirmedValue: .init(
                merchant: "敗者ストア",
                purchasedDate: KMDate(rawValue: "2026-10-10"),
                purchasedTime: "12:34",
                totalAmountYen: 999,
                categoryId: "cat-other",
                accountId: "acc-bank",
                excludedFromSpending: true,
                memo: "大切メモ",
                taxAmountYen: 96,
                items: [.init(id: "i1", name: "りんご", amountYen: 999, quantity: 2, unitPriceYen: 600, categoryId: "cat-food", taxRatePercent: 8)],
                adjustments: [.init(id: "a1", label: "割引", amountYen: -50, targetItemId: "i1")],
                taxes: [.init(ratePercent: 8, taxableAmountYen: 1112, taxAmountYen: 88)]
            ),
            registration: .init(status: .applied, actualTransactionId: nil, lastError: nil)
        )

        let merged = KMSwiftDataStore.mergeReceiptDomainForTesting(winner, loser)
        #expect(merged.createdAt == t1)
        #expect(merged.updatedAt == t2)
        #expect(merged.aiFlowId == "flow-loser")
        #expect(merged.itemCategories == ["cat-food"])
        #expect(merged.reviewedWarnings == [1, 2])
        #expect(merged.aiSuggestion.source == .jev)
        #expect(merged.aiSuggestion.categoryId == "cat-food")
        #expect(merged.aiSuggestion.model == "jev-v1")
        #expect(merged.aiSuggestion.flowId == "flow-loser")
        #expect(merged.confirmedValue?.merchant == "勝者ストア")
        #expect(merged.confirmedValue?.totalAmountYen == 1200)
        #expect(merged.confirmedValue?.purchasedTime == "12:34")
        #expect(merged.confirmedValue?.excludedFromSpending == true)
        #expect(merged.confirmedValue?.memo == "大切メモ")
        #expect(merged.confirmedValue?.taxAmountYen == 96)
        #expect(merged.confirmedValue?.items?.first?.amountYen == 1200)
        #expect(merged.confirmedValue?.items?.first?.unitPriceYen == 600)
        #expect(merged.confirmedValue?.items?.first?.categoryId == "cat-food")
        #expect(merged.confirmedValue?.items?.first?.taxRatePercent == 8)
        #expect(merged.confirmedValue?.adjustments?.count == 1)
        #expect(merged.confirmedValue?.taxes?.count == 1)
    }

    @Test func blocker1bPayrollMergePreservesAllSevenDeductionsWarningsAndAllowances() {
        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let winner = KMPayrollRecord(
            id: "pay-b1b",
            actualTransactionId: nil,
            status: .pending,
            confirmed: .init(
                documentKind: .paySlip,
                employerName: "",
                paymentDate: KMDate(rawValue: "2026-10-25"),
                payPeriod: " ",
                payType: .salary,
                grossPayYen: nil,
                netPayYen: 250_000,
                deductions: .init(
                    incomeTaxYen: nil,
                    residentTaxYen: nil,
                    healthInsuranceYen: nil,
                    pensionYen: nil,
                    employmentInsuranceYen: nil,
                    otherYen: nil,
                    totalYen: nil
                ),
                allowances: [.init(name: "通勤手当", amountYen: nil)],
                warnings: []
            ),
            categoryId: "",
            accountId: "",
            extractionModel: "",
            promptVersion: "",
            createdAt: t2,
            updatedAt: t2
        )
        let loser = KMPayrollRecord(
            id: "pay-b1b",
            actualTransactionId: "tx-pay-1",
            status: .applied,
            confirmed: .init(
                documentKind: .paySlip,
                employerName: "株式会社テスト",
                paymentDate: KMDate(rawValue: "2026-10-25"),
                payPeriod: "2026-10",
                payType: .salary,
                grossPayYen: 320_000,
                netPayYen: 250_000,
                deductions: .init(
                    incomeTaxYen: 10_000,
                    residentTaxYen: 15_000,
                    healthInsuranceYen: 16_000,
                    pensionYen: 25_000,
                    employmentInsuranceYen: 2_000,
                    otherYen: 2_000,
                    totalYen: 70_000
                ),
                allowances: [.init(name: "通勤手当", amountYen: 15_000)],
                warnings: [.init(field: .deductions, code: .uncertain)]
            ),
            categoryId: "cat-income",
            accountId: "acc-bank",
            extractionModel: "model-v1",
            promptVersion: "prompt-v1",
            createdAt: t1,
            updatedAt: t1
        )

        let merged = KMSwiftDataStore.mergePayrollDomainForTesting(winner, loser)
        #expect(merged.status == .applied)
        #expect(merged.actualTransactionId == "tx-pay-1")
        #expect(merged.categoryId == "cat-income")
        #expect(merged.accountId == "acc-bank")
        #expect(merged.extractionModel == "model-v1")
        #expect(merged.promptVersion == "prompt-v1")
        #expect(merged.confirmed.employerName == "株式会社テスト")
        #expect(merged.confirmed.payPeriod == "2026-10")
        #expect(merged.confirmed.grossPayYen == 320_000)
        #expect(merged.confirmed.deductions.incomeTaxYen == 10_000)
        #expect(merged.confirmed.deductions.residentTaxYen == 15_000)
        #expect(merged.confirmed.deductions.healthInsuranceYen == 16_000)
        #expect(merged.confirmed.deductions.pensionYen == 25_000)
        #expect(merged.confirmed.deductions.employmentInsuranceYen == 2_000)
        #expect(merged.confirmed.deductions.otherYen == 2_000)
        #expect(merged.confirmed.deductions.totalYen == 70_000)
        #expect(merged.confirmed.allowances.first?.amountYen == 15_000)
        #expect(merged.confirmed.warnings == [.init(field: .deductions, code: .uncertain)])
    }

    @Test func blocker1cArtifactMergeDuplicatePreservesMetadataAndPayloadPair() {
        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let payload = Data("receipt-bytes".utf8)
        let meta = Data("{\"id\":\"art-1\"}".utf8)

        let winner = SDArtifact(
            recordId: "art-1",
            ownerKind: "",
            ownerId: "",
            contentType: "",
            createdAt: t1,
            metadataJSON: Data(),
            payload: payload,
            sha256: ""
        )
        let loser = SDArtifact(
            recordId: "art-1",
            ownerKind: "receipt",
            ownerId: "r-1",
            contentType: "image/jpeg",
            createdAt: t2,
            metadataJSON: meta,
            payload: Data(),
            sha256: ""
        )
        KMSwiftDataStore.mergeArtifactDuplicateForTesting(winner: winner, loser: loser)
        #expect(winner.ownerKind == "receipt")
        #expect(winner.ownerId == "r-1")
        #expect(winner.contentType == "image/jpeg")
        #expect(winner.metadataJSON == meta)
        #expect(winner.payload == payload)
        #expect(winner.sha256 == KMMigrationVerifier.sha256Hex(payload))
        #expect(winner.createdAt == t2)

        let emptyWinner = SDArtifact(recordId: "art-2", ownerKind: "receipt", ownerId: "r-2", contentType: "image/png", createdAt: t2, metadataJSON: meta, payload: Data(), sha256: "")
        let fullLoser = SDArtifact(recordId: "art-2", ownerKind: "", ownerId: "", contentType: "", createdAt: t1, metadataJSON: Data(), payload: payload, sha256: "")
        KMSwiftDataStore.mergeArtifactDuplicateForTesting(winner: emptyWinner, loser: fullLoser)
        #expect(emptyWinner.payload == payload)
        #expect(emptyWinner.sha256 == KMMigrationVerifier.sha256Hex(payload))
    }

    @Test func blocker2ReceiptDeletedNeverResurrectsAndUndoWinsWhenNewer() {
        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let t3 = Date(timeIntervalSince1970: 1_760_000_300)

        func makeReceipt(status: KMReceipt.RegistrationStatus, updatedAt: Date, txId: String? = "tx-1") -> KMReceipt {
            KMReceipt(
                id: "r-b2",
                createdAt: t1,
                updatedAt: updatedAt,
                image: nil,
                extraction: nil,
                aiFlowId: nil,
                itemCategories: nil,
                reviewedWarnings: nil,
                classificationAttempt: nil,
                aiSuggestion: .init(categoryId: nil, source: .unclassified, probabilities: nil, model: nil, attemptedAt: nil, flowId: nil, categoryRules: nil),
                confirmedValue: nil,
                registration: .init(status: status, actualTransactionId: txId, lastError: nil)
            )
        }

        // Deleted winner (t2) must NOT resurrect to older applied loser (t1).
        let caseA = KMSwiftDataStore.mergeReceiptDomainForTesting(
            makeReceipt(status: .deleted, updatedAt: t2, txId: nil),
            makeReceipt(status: .applied, updatedAt: t1, txId: "tx-1")
        )
        #expect(caseA.registration.status == .deleted)
        #expect(caseA.registration.actualTransactionId == "tx-1")

        // Applied winner (t1) must yield to equal-or-newer deleted loser (t2).
        let caseB = KMSwiftDataStore.mergeReceiptDomainForTesting(
            makeReceipt(status: .applied, updatedAt: t1, txId: "tx-1"),
            makeReceipt(status: .deleted, updatedAt: t2, txId: nil)
        )
        #expect(caseB.registration.status == .deleted)
        #expect(caseB.registration.actualTransactionId == "tx-1")

        // Restored applied receipt from undoTransactionDeletion (t3 > t2) stays applied.
        let caseC = KMSwiftDataStore.mergeReceiptDomainForTesting(
            makeReceipt(status: .applied, updatedAt: t3, txId: "tx-1"),
            makeReceipt(status: .deleted, updatedAt: t2, txId: nil)
        )
        #expect(caseC.registration.status == .applied)
    }

    @Test func blocker4aRefreshObservedSnapshotDetectsUntouchedCollectionDrift() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try await seedLegacyStore(in: dir)
        guard case .migrated(let storeId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir) else {
            Issue.record("Expected migration to succeed")
            return
        }
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        _ = try await store.categories()

        var injected = false
        store.afterCommitSaveForTesting = {
            guard !injected else { return }
            injected = true
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            directContext.insert(
                SDCategory(
                    recordId: "cat-ext-4a",
                    ordinal: 99,
                    name: "外部追加カテゴリ",
                    isIncome: false,
                    hidden: false,
                    groupId: "grp-exp",
                    updatedAt: Date()
                )
            )
            try directContext.save()
        }

        _ = try await store.saveManual(.init(
            kind: .expense,
            amountYen: 300,
            date: KMDate(rawValue: "2026-10-28"),
            payeeName: "テスト",
            categoryId: "cat-food",
            accountId: "acc-cash",
            memo: "b4a",
            importedId: "b4a-tx-1"
        ))
        store.afterCommitSaveForTesting = nil
        #expect(injected)

        let cats = try await store.categories()
        #expect(cats.contains(where: { $0.id == "cat-ext-4a" }))
    }

    @Test func blocker4bConcurrentExternalCommitBeforeSaveIsNotSwallowed() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try await seedLegacyStore(in: dir)
        guard case .migrated(let storeId, _, _) = try KMSwiftDataMigrator.migrateIfNeeded(baseDirectory: dir) else {
            Issue.record("Expected migration to succeed")
            return
        }
        let storeDir = KMSwiftDataMigrator.swiftDataStoreDirectory(baseDirectory: dir, storeId: storeId)
        let store = try KMSwiftDataStore(baseDirectory: dir, cloudKitPolicy: .disabled)
        _ = try await store.categories()

        var injected = false
        store.beforeCommitSaveForTesting = {
            guard !injected else { return }
            injected = true
            let directContainer = try makeDirectSyncContainer(storeDir: storeDir)
            let directContext = ModelContext(directContainer)
            directContext.insert(
                SDCategory(
                    recordId: "cat-ext-4b",
                    ordinal: 98,
                    name: "直前外部追加カテゴリ",
                    isIncome: false,
                    hidden: false,
                    groupId: "grp-exp",
                    updatedAt: Date()
                )
            )
            try directContext.save()
        }

        var localSettings = try await store.settings()
        localSettings.theme = .dark
        try await store.saveSettings(localSettings)
        store.beforeCommitSaveForTesting = nil
        #expect(injected)

        let cats = try await store.categories()
        #expect(cats.contains(where: { $0.id == "cat-ext-4b" }))
    }

}
