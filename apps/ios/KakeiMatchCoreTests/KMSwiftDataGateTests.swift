import Foundation
import Testing
@testable import KakeiMatchCore

struct KMSwiftDataGateTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("km-gate-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func storageStateAtomicPersistenceRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(try KMStorageState.load(from: dir) == nil)

        let legacyId = UUID()
        let storeId = UUID()
        let now = Date(timeIntervalSince1970: 1_797_123_456)
        let initial = KMStorageState.initial(legacyProfileId: legacyId, now: now)
        try initial.saveAtomically(to: dir)

        let loadedInitial = try #require(try KMStorageState.load(from: dir))
        #expect(loadedInitial.activeBackend == .sqlite)
        #expect(loadedInitial.legacyProfileId == legacyId)
        #expect(loadedInitial.verificationPassed == false)
        #expect(loadedInitial.cloudKitGate == .disabled)
        #expect(loadedInitial.isMigratedToSwiftData == false)

        let migrated = loadedInitial.transitioningToSwiftData(
            storeId: storeId,
            legacyProfileId: legacyId,
            verifiedAt: now.addingTimeInterval(60)
        )
        try migrated.saveAtomically(to: dir)

        let loadedMigrated = try #require(try KMStorageState.load(from: dir))
        #expect(loadedMigrated.activeBackend == .swiftData)
        #expect(loadedMigrated.swiftDataStoreId == storeId)
        #expect(loadedMigrated.legacyProfileId == legacyId)
        #expect(loadedMigrated.verificationPassed == true)
        #expect(loadedMigrated.cloudKitGate == .disabled)
        #expect(loadedMigrated.isMigratedToSwiftData == true)

        let optedIn = loadedMigrated.enablingCloudKitSync(at: now.addingTimeInterval(120))
        try optedIn.saveAtomically(to: dir)
        let loadedOptedIn = try #require(try KMStorageState.load(from: dir))
        #expect(loadedOptedIn.cloudKitGate == .eligible)
    }

    @Test func cloudKitGateEnforcesNoneUntilAllConditionsMet() {
        let legacyId = UUID()
        let storeId = UUID()
        let now = Date(timeIntervalSince1970: 1_797_123_456)
        let containerID = "iCloud.jp.kakeimatch.ios"

        let enabledPolicy = KMCloudKitPolicy(
            isEnabled: true,
            hasEntitlement: true,
            containerIdentifier: containerID
        )

        // 1. Before migration (SQLite active, unverified) -> MUST be .none even if policy is enabled
        let sqliteState = KMStorageState.initial(legacyProfileId: legacyId, now: now)
        #expect(KMCloudKitGate.resolve(role: .householdSync, state: sqliteState, policy: enabledPolicy) == .none)
        #expect(KMCloudKitGate.canActivateSync(state: sqliteState, policy: enabledPolicy) == false)

        // 2. SwiftData active but verificationPassed == false -> MUST be .none even if gate is manually set
        var unverifiedSwiftData = sqliteState.transitioningToSwiftData(
            storeId: storeId,
            legacyProfileId: legacyId,
            verifiedAt: now
        )
        unverifiedSwiftData.verificationPassed = false
        unverifiedSwiftData.cloudKitGate = .eligible
        #expect(KMCloudKitGate.resolve(role: .householdSync, state: unverifiedSwiftData, policy: enabledPolicy) == .none)

        // 3. SwiftData verified immediately after migration (cloudKitGate == .disabled by default) -> MUST be .none
        let migratedDefaultState = sqliteState.transitioningToSwiftData(
            storeId: storeId,
            legacyProfileId: legacyId,
            verifiedAt: now
        )
        #expect(migratedDefaultState.cloudKitGate == .disabled)
        #expect(KMCloudKitGate.resolve(role: .householdSync, state: migratedDefaultState, policy: enabledPolicy) == .none)
        #expect(KMCloudKitGate.canActivateSync(state: migratedDefaultState, policy: enabledPolicy) == false)

        // 4. Fully verified SwiftData state after explicit opt-in
        let verifiedState = migratedDefaultState.enablingCloudKitSync(at: now.addingTimeInterval(30))
        #expect(verifiedState.cloudKitGate == .eligible)

        // Policy disabled -> .none
        #expect(KMCloudKitGate.resolve(role: .householdSync, state: verifiedState, policy: .disabled) == .none)

        // Policy enabled but missing entitlement -> .none
        let noEntitlementPolicy = KMCloudKitPolicy(isEnabled: true, hasEntitlement: false, containerIdentifier: containerID)
        #expect(KMCloudKitGate.resolve(role: .householdSync, state: verifiedState, policy: noEntitlementPolicy) == .none)

        // Policy enabled + entitlement but empty containerID -> .none
        let emptyContainerPolicy = KMCloudKitPolicy(isEnabled: true, hasEntitlement: true, containerIdentifier: "   ")
        #expect(KMCloudKitGate.resolve(role: .householdSync, state: verifiedState, policy: emptyContainerPolicy) == .none)

        // 5. household-local and migration-staging are ALWAYS .none even when everything is eligible & enabled
        #expect(KMCloudKitGate.resolve(role: .householdLocal, state: verifiedState, policy: enabledPolicy) == .none)
        #expect(KMCloudKitGate.resolve(role: .migrationStaging, state: verifiedState, policy: enabledPolicy) == .none)

        // 6. All AND conditions satisfied for householdSync -> .privateContainer(containerID)
        #expect(
            KMCloudKitGate.resolve(role: .householdSync, state: verifiedState, policy: enabledPolicy)
                == .privateContainer(containerID)
        )
        #expect(KMCloudKitGate.canActivateSync(state: verifiedState, policy: enabledPolicy) == true)
    }

    @Test func stateMachineStoreSwitchingAndIdempotency() throws {
        let legacyId = UUID()
        let firstStore = UUID()
        let secondStore = UUID()
        let t0 = Date(timeIntervalSince1970: 1_797_123_456)

        let s0 = KMStorageState.initial(legacyProfileId: legacyId, now: t0)
        let s1 = s0.transitioningToSwiftData(storeId: firstStore, legacyProfileId: legacyId, verifiedAt: t0)
        #expect(s1.isMigratedToSwiftData)
        #expect(s1.previousSwiftDataStoreId == nil)
        #expect(s1.cloudKitGate == .disabled)

        let s1Eligible = s1.enablingCloudKitSync(at: t0.addingTimeInterval(5))
        #expect(s1Eligible.cloudKitGate == .eligible)

        // Switching active SwiftData store (e.g. backup import or profile restore) resets cloudKitGate to .disabled
        let s2 = s1Eligible.switchingSwiftDataStore(to: secondStore, at: t0.addingTimeInterval(10))
        #expect(s2.activeBackend == .swiftData)
        #expect(s2.swiftDataStoreId == secondStore)
        #expect(s2.previousSwiftDataStoreId == firstStore)
        #expect(s2.verificationPassed == true)
        #expect(s2.cloudKitGate == .disabled)

        // Migration state persistence contains only non-sensitive metadata and failure code
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let failedState = KMMigrationState(
            status: .failed,
            attemptId: UUID(),
            legacyProfileId: legacyId,
            backupDirectoryName: "20261213-000000Z-\(legacyId.uuidString)",
            failureCode: .verificationAmountMismatch,
            updatedAt: t0
        )
        try failedState.saveAtomically(to: dir)
        let reloaded = try #require(try KMMigrationState.load(from: dir))
        #expect(reloaded == failedState)
    }

    @Test func migrationDoesNotAutoEnableCloudKitGateAndRequiresExplicitVerifiedOptIn() {
        let legacyId = UUID()
        let storeId = UUID()
        let t0 = Date(timeIntervalSince1970: 1_797_123_456)
        let containerID = "iCloud.jp.kakeimatch.ios"
        let enabledPolicy = KMCloudKitPolicy(
            isEnabled: true,
            hasEntitlement: true,
            containerIdentifier: containerID
        )

        // Unmigrated state cannot opt in to CloudKit even if enablingCloudKitSync is called
        let initial = KMStorageState.initial(legacyProfileId: legacyId, now: t0)
        let attemptedEarlyOptIn = initial.enablingCloudKitSync(at: t0.addingTimeInterval(10))
        #expect(attemptedEarlyOptIn.cloudKitGate == .disabled)
        #expect(KMCloudKitGate.resolve(role: .householdSync, state: attemptedEarlyOptIn, policy: enabledPolicy) == .none)

        // Migrated state stays .disabled until explicit opt-in, and can be disabled again
        let migrated = initial.transitioningToSwiftData(storeId: storeId, legacyProfileId: legacyId, verifiedAt: t0)
        #expect(migrated.cloudKitGate == .disabled)
        #expect(KMCloudKitGate.resolve(role: .householdSync, state: migrated, policy: enabledPolicy) == .none)

        let optedIn = migrated.enablingCloudKitSync(at: t0.addingTimeInterval(20))
        #expect(optedIn.cloudKitGate == .eligible)
        #expect(
            KMCloudKitGate.resolve(role: .householdSync, state: optedIn, policy: enabledPolicy)
                == .privateContainer(containerID)
        )

        let optedOut = optedIn.disablingCloudKitSync(at: t0.addingTimeInterval(30))
        #expect(optedOut.cloudKitGate == .disabled)
        #expect(KMCloudKitGate.resolve(role: .householdSync, state: optedOut, policy: enabledPolicy) == .none)
    }
}
