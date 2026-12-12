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

        // 4. storage-state.json switched atomically to SwiftData + CloudKit gate eligible
        let storageState = try #require(try KMStorageState.load(from: dir))
        #expect(storageState.activeBackend == .swiftData)
        #expect(storageState.swiftDataStoreId == storeId)
        #expect(storageState.legacyProfileId == profileId)
        #expect(storageState.verificationPassed == true)
        #expect(storageState.cloudKitGate == .eligible)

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

        // CloudKit gate activates ONLY when verified + policy enabled + entitlement + containerID
        let enabledPolicy = KMCloudKitPolicy(
            isEnabled: true,
            hasEntitlement: true,
            containerIdentifier: "iCloud.jp.kakeimatch.ios"
        )
        #expect(
            KMCloudKitGate.resolve(role: .householdSync, state: storageState, policy: enabledPolicy)
                == .privateContainer("iCloud.jp.kakeimatch.ios")
        )
        #expect(KMCloudKitGate.resolve(role: .householdLocal, state: storageState, policy: enabledPolicy) == .none)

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
}
