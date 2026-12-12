import Foundation
import Testing
@testable import KakeiMatch

// MARK: - Test Doubles

private final class InMemoryRelaySecrets: KMRelaySecretStorage, @unchecked Sendable {
    private var storage: [KMRelaySecretKey: String] = [:]

    func read(for key: KMRelaySecretKey) -> String? { storage[key] }
    func save(_ value: String, for key: KMRelaySecretKey) { storage[key] = value }
    func delete(for key: KMRelaySecretKey) { storage.removeValue(forKey: key) }
    func deleteAll() { storage.removeAll() }
}

private final class MockRelayBiometric: KMRelayBiometricAuthenticating, @unchecked Sendable {
    var shouldSucceed = true
    var callCount = 0

    func authenticate(reason: String) async -> Bool {
        callCount += 1
        return shouldSucceed
    }
}

private final class MockRelayAPIClient: KMRelayAPIClientProtocol, @unchecked Sendable {
    var pendingCommands: [KMRelayPendingItem] = []
    var submittedResults: [KMRelayCommandResult] = []
    var pushedSnapshots: [Data] = []
    var deleteRelayDataCallCount = 0
    var killSwitchCalls: [Bool] = []
    var syncPermissionsCalls: [(consent: Bool, killSwitch: Bool, permissions: [String: String])] = []

    func checkDiagnostics(baseURL: URL, authToken: String?) async throws -> KMRelayDiagnosticsResponse {
        KMRelayDiagnosticsResponse(ok: true, version: "1.0.0", snapshotCached: !pushedSnapshots.isEmpty)
    }

    func redeemPairing(
        baseURL: URL,
        token: String,
        enableConsent: Bool,
        authToken: String?
    ) async throws -> KMRelayPairingRedeemResponse {
        KMRelayPairingRedeemResponse(
            ok: true,
            app: "kakeimatch",
            tokenId: "tid-1",
            relayUrl: baseURL.absoluteString,
            redeemedAt: "2026-12-12T10:00:00Z",
            consentEnabled: enableConsent
        )
    }

    func syncPermissions(
        baseURL: URL,
        authToken: String?,
        consentEnabled: Bool,
        killSwitch: Bool,
        permissions: [String: String]
    ) async throws {
        syncPermissionsCalls.append((consentEnabled, killSwitch, permissions))
    }

    func setKillSwitch(baseURL: URL, authToken: String?, enabled: Bool) async throws {
        killSwitchCalls.append(enabled)
    }

    func pushSnapshot(baseURL: URL, authToken: String?, data: Data) async throws {
        pushedSnapshots.append(data)
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?) async throws -> [KMRelayPendingItem] {
        pendingCommands
    }

    func submitCommandResult(baseURL: URL, authToken: String?, result: KMRelayCommandResult) async throws {
        submittedResults.append(result)
    }

    func submitBatchResults(baseURL: URL, authToken: String?, results: [KMRelayCommandResult]) async throws {
        submittedResults.append(contentsOf: results)
    }

    func deleteRelayData(baseURL: URL, authToken: String?) async throws {
        deleteRelayDataCallCount += 1
    }
}

@MainActor
struct KMRelayIntegrationTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "jp.kakeimatch.relay.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    private func makeRepositories() -> KMRepositories {
        let store = KMInMemoryStore(
            accounts: [
                KMAccount(id: "cash", name: "現金", closed: false, accountType: .cash, balanceYen: 10000, offbudget: false),
                KMAccount(id: "bank", name: "銀行", closed: false, accountType: .bank, balanceYen: 100000, offbudget: false),
                KMAccount(id: "closed-card", name: "解約カード", closed: true, accountType: .creditCard, balanceYen: 0, offbudget: false),
            ],
            categories: [
                KMCategory(id: "food", name: "食費", isIncome: false, hidden: false, groupName: "生活費", groupId: "living"),
                KMCategory(id: "daily", name: "日用品", isIncome: false, hidden: false, groupName: "生活費", groupId: "living"),
                KMCategory(id: "salary", name: "給与", isIncome: true, hidden: false, groupName: "収入", groupId: "income"),
            ]
        )
        return KMRepositories(inMemory: store)
    }

    private func makeEnvelope(
        commandId: String,
        type: String,
        idempotencyKey: String,
        payload: [String: KMRelayJSONValue],
        baseUpdatedAt: String? = nil
    ) -> KMRelayCommandEnvelope {
        KMRelayCommandEnvelope(
            commandId: commandId,
            issuedAt: "2026-12-12T10:00:00+09:00",
            origin: "mcp-test",
            type: type,
            payload: payload,
            baseUpdatedAt: baseUpdatedAt,
            idempotencyKey: idempotencyKey
        )
    }

    private func makePendingItem(_ envelope: KMRelayCommandEnvelope) -> KMRelayPendingItem {
        KMRelayPendingItem(
            envelope: envelope,
            expiresAt: "2099-12-19T10:00:00+09:00",
            state: .pendingApproval
        )
    }

    // MARK: - 1. transaction.add: expense, K5 nil payeeName/categoryId, RYW, closed account CONFLICT

    @Test func transactionAddSupportsK5NilFieldsAndRejectsClosedAccount() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let repos = makeRepositories()
        let idempotency = KMRelayIdempotencyStore(userDefaults: defaults, storageKey: "idem.\(suite)")
        let trash = KMRelayTrashRetentionService(userDefaults: defaults, storageKey: "trash.\(suite)")
        let applier = KMRelayCommandApplier(repositories: repos, idempotencyStore: idempotency, trashService: trash)

        // K5: payeeName=nil and categoryId=nil allowed
        let env = makeEnvelope(
            commandId: "cmd-k5",
            type: "transaction.add",
            idempotencyKey: "idem-k5",
            payload: [
                "type": .string("expense"),
                "date": .string("2026-12-10"),
                "amountYen": .int(850),
                "accountId": .string("cash"),
            ]
        )
        let res = await applier.apply(env)
        #expect(res.status == .applied)
        #expect(res.transaction?.amountYen == 850)
        #expect(res.transaction?.payeeName == nil)
        #expect(res.transaction?.categoryId == nil)

        // Closed account returns CONFLICT
        let closedEnv = makeEnvelope(
            commandId: "cmd-closed",
            type: "transaction.add",
            idempotencyKey: "idem-closed",
            payload: [
                "type": .string("expense"),
                "date": .string("2026-12-10"),
                "amountYen": .int(500),
                "accountId": .string("closed-card"),
            ]
        )
        let closedRes = await applier.apply(closedEnv)
        #expect(closedRes.error?.code == .CONFLICT)
    }

    // MARK: - 2. Transfer 2-row expansion (<key>:out / <key>:in) & K6 excludedFromSpending constraint

    @Test func transactionAddTransferExpandsTwoRowsAndEnforcesK6Constraint() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let repos = makeRepositories()
        let idempotency = KMRelayIdempotencyStore(userDefaults: defaults, storageKey: "idem.\(suite)")
        let trash = KMRelayTrashRetentionService(userDefaults: defaults, storageKey: "trash.\(suite)")
        let applier = KMRelayCommandApplier(repositories: repos, idempotencyStore: idempotency, trashService: trash)

        let transferEnv = makeEnvelope(
            commandId: "cmd-tr",
            type: "transaction.add",
            idempotencyKey: "idem-tr-1",
            payload: [
                "type": .string("transfer"),
                "date": .string("2026-12-11"),
                "amountYen": .int(30000),
                "accountId": .string("bank"),
                "transferAccountId": .string("cash"),
                "memo": .string("ATM 引き出し"),
            ]
        )
        let res = await applier.apply(transferEnv)
        #expect(res.status == .applied)
        #expect(res.transaction?.amountYen == 30000)

        let allTxs = try await repos.transactions.transactions(matching: KMTransactionQuery(limit: nil, includeIncomingTransfers: true))
        #expect(allTxs.count == 2)
        let outRow = try #require(allTxs.first { $0.importedId == "\(KMRelayCommandApplier.cliImportedIdPrefix)idem-tr-1:out" })
        let inRow = try #require(allTxs.first { $0.importedId == "\(KMRelayCommandApplier.cliImportedIdPrefix)idem-tr-1:in" })
        #expect(outRow.amountYen == -30000)
        #expect(inRow.amountYen == 30000)
        #expect(outRow.transferId == inRow.id && inRow.transferId == outRow.id)

        // K6: excludedFromSpending=true on transfer is INVALID_ARGUMENT
        let badK6 = makeEnvelope(
            commandId: "cmd-tr-k6",
            type: "transaction.add",
            idempotencyKey: "idem-tr-k6",
            payload: [
                "type": .string("transfer"),
                "date": .string("2026-12-11"),
                "amountYen": .int(1000),
                "accountId": .string("bank"),
                "transferAccountId": .string("cash"),
                "excludedFromSpending": .bool(true),
            ]
        )
        let k6Res = await applier.apply(badK6)
        #expect(k6Res.error?.code == .INVALID_ARGUMENT)
    }

    // MARK: - 3. Splits 5 Rules

    @Test func transactionAddEnforcesSplits5Rules() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let repos = makeRepositories()
        let idempotency = KMRelayIdempotencyStore(userDefaults: defaults, storageKey: "idem.\(suite)")
        let trash = KMRelayTrashRetentionService(userDefaults: defaults, storageKey: "trash.\(suite)")
        let applier = KMRelayCommandApplier(repositories: repos, idempotencyStore: idempotency, trashService: trash)

        // Valid splits (sum matches amountYen, no top-level categoryId)
        let validSplits = makeEnvelope(
            commandId: "cmd-sp-ok",
            type: "transaction.add",
            idempotencyKey: "idem-sp-ok",
            payload: [
                "type": .string("expense"),
                "date": .string("2026-12-12"),
                "amountYen": .int(1500),
                "accountId": .string("cash"),
                "splits": .array([
                    .object(["amountYen": .int(1000), "categoryId": .string("food")]),
                    .object(["amountYen": .int(500), "categoryId": .string("daily")]),
                ]),
            ]
        )
        let okRes = await applier.apply(validSplits)
        #expect(okRes.status == .applied)
        #expect(okRes.transaction?.splits?.count == 2)

        // Rule: sum mismatch -> INVALID_ARGUMENT
        let mismatchSplits = makeEnvelope(
            commandId: "cmd-sp-bad-sum",
            type: "transaction.add",
            idempotencyKey: "idem-sp-bad-sum",
            payload: [
                "type": .string("expense"),
                "date": .string("2026-12-12"),
                "amountYen": .int(1500),
                "accountId": .string("cash"),
                "splits": .array([
                    .object(["amountYen": .int(1000), "categoryId": .string("food")]),
                    .object(["amountYen": .int(400), "categoryId": .string("daily")]),
                ]),
            ]
        )
        let sumRes = await applier.apply(mismatchSplits)
        #expect(sumRes.error?.code == .INVALID_ARGUMENT)

        // Rule: top-level categoryId forbidden when splits present
        let topCatSplits = makeEnvelope(
            commandId: "cmd-sp-bad-cat",
            type: "transaction.add",
            idempotencyKey: "idem-sp-bad-cat",
            payload: [
                "type": .string("expense"),
                "date": .string("2026-12-12"),
                "amountYen": .int(1000),
                "accountId": .string("cash"),
                "categoryId": .string("food"),
                "splits": .array([
                    .object(["amountYen": .int(1000), "categoryId": .string("food")]),
                ]),
            ]
        )
        let topCatRes = await applier.apply(topCatSplits)
        #expect(topCatRes.error?.code == .INVALID_ARGUMENT)

        // Rule: splits forbidden on transfer
        let transferSplits = makeEnvelope(
            commandId: "cmd-sp-bad-tr",
            type: "transaction.add",
            idempotencyKey: "idem-sp-bad-tr",
            payload: [
                "type": .string("transfer"),
                "date": .string("2026-12-12"),
                "amountYen": .int(1000),
                "accountId": .string("bank"),
                "transferAccountId": .string("cash"),
                "splits": .array([
                    .object(["amountYen": .int(1000), "categoryId": .string("food")]),
                ]),
            ]
        )
        let trSplitRes = await applier.apply(transferSplits)
        #expect(trSplitRes.error?.code == .INVALID_ARGUMENT)
    }

    // MARK: - 4. K7 Duplicate Warning & K8/C-12 Idempotency Even After Deletion

    @Test func duplicateWarningAndIdempotencySurviveTransactionDeletion() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let repos = makeRepositories()
        let idempotency = KMRelayIdempotencyStore(userDefaults: defaults, storageKey: "idem.\(suite)")
        let trash = KMRelayTrashRetentionService(userDefaults: defaults, storageKey: "trash.\(suite)")
        let applier = KMRelayCommandApplier(repositories: repos, idempotencyStore: idempotency, trashService: trash)

        let firstEnv = makeEnvelope(
            commandId: "cmd-1",
            type: "transaction.add",
            idempotencyKey: "idem-dup-1",
            payload: [
                "type": .string("expense"),
                "date": .string("2026-12-12"),
                "amountYen": .int(2200),
                "accountId": .string("cash"),
                "payeeName": .string("カフェB"),
                "categoryId": .string("food"),
            ]
        )
        let firstRes = await applier.apply(firstEnv)
        #expect(firstRes.status == .applied)
        let createdId = try #require(firstRes.transaction?.id)
        let createdUpdatedAt = try #require(firstRes.transaction?.updatedAt)

        // K7: Same date/amount/account/payee with different idempotencyKey succeeds with POSSIBLE_DUPLICATE warning
        let secondEnv = makeEnvelope(
            commandId: "cmd-2",
            type: "transaction.add",
            idempotencyKey: "idem-dup-2",
            payload: firstEnv.payload
        )
        let secondRes = await applier.apply(secondEnv)
        #expect(secondRes.status == .applied)
        #expect(secondRes.warnings.contains { $0.code == .POSSIBLE_DUPLICATE })

        // Delete the first transaction (30-day trash)
        let delEnv = makeEnvelope(
            commandId: "cmd-del-1",
            type: "transaction.delete",
            idempotencyKey: "idem-del-1",
            payload: ["id": .string(createdId)],
            baseUpdatedAt: createdUpdatedAt
        )
        let delRes = await applier.apply(delEnv)
        #expect(delRes.status == .applied)
        #expect(trash.activeItems().count == 1)

        // C-12: Replaying idem-dup-1 with same payload after deletion still returns cached result without recreating
        let replayRes = await applier.apply(firstEnv)
        #expect(replayRes.status == .applied)
        #expect(replayRes.idempotentReplay == true)
        #expect(replayRes.transaction?.id == createdId)

        // C-12: Replaying idem-dup-1 with different payload returns IDEMPOTENCY_CONFLICT
        var modifiedPayload = firstEnv.payload
        modifiedPayload["amountYen"] = .int(9999)
        let conflictEnv = makeEnvelope(
            commandId: "cmd-conflict",
            type: "transaction.add",
            idempotencyKey: "idem-dup-1",
            payload: modifiedPayload
        )
        let conflictRes = await applier.apply(conflictEnv)
        #expect(conflictRes.error?.code == .IDEMPOTENCY_CONFLICT)

        // Restore from 30-day trash
        let trashEntryId = try #require(trash.activeItems().first?.id)
        try await trash.restore(id: trashEntryId, into: repos.transactions)
        #expect(trash.activeItems().isEmpty)
    }

    // MARK: - 5. Coordinator: Face ID Batch Approval, Kill Switch Batch Deny, Consent Revocation

    @Test func coordinatorHandlesBatchApproveKillSwitchAndConsentRevocation() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let secrets = InMemoryRelaySecrets()
        let config = KMRelayConfigurationStore(userDefaults: defaults, secrets: secrets, keyPrefix: "cfg.\(suite)")
        config.relayBaseURLString = "https://relay.example.com"
        config.isPaired = true
        config.saveAuthToken("secret-token")

        let perms = KMRelayPermissionStore(userDefaults: defaults, keyPrefix: "perm.\(suite)")
        perms.grantConsent()
        perms.setLevel(.approvalRequired, for: .transactionAdd)

        let api = MockRelayAPIClient()
        let bio = MockRelayBiometric()
        let idem = KMRelayIdempotencyStore(userDefaults: defaults, storageKey: "idem.\(suite)")
        let trash = KMRelayTrashRetentionService(userDefaults: defaults, storageKey: "trash.\(suite)")
        let audit = KMRelayAuditLogStore(userDefaults: defaults, storageKey: "audit.\(suite)")
        let pusher = KMRelaySnapshotPusher(apiClient: api, permissionStore: perms, configStore: config)
        let coordinator = KMRelayApprovalCoordinator(
            apiClient: api,
            permissionStore: perms,
            configStore: config,
            snapshotPusher: pusher,
            idempotencyStore: idem,
            trashService: trash,
            auditLog: audit,
            biometricAuth: bio
        )

        let repos = makeRepositories()
        let pendingEnv = makeEnvelope(
            commandId: "cmd-batch-1",
            type: "transaction.add",
            idempotencyKey: "idem-batch-1",
            payload: [
                "type": .string("expense"),
                "date": .string("2026-12-12"),
                "amountYen": .int(500),
                "accountId": .string("cash"),
            ]
        )
        api.pendingCommands = [makePendingItem(pendingEnv)]

        await coordinator.refreshPendingCommands(repositories: repos)
        #expect(coordinator.pendingItems.count == 1)

        // Batch approve invokes Face ID once and applies command
        let approvedResults = await coordinator.approve(commandIds: ["cmd-batch-1"], repositories: repos)
        #expect(approvedResults.count == 1)
        #expect(approvedResults.first?.status == .applied)
        #expect(bio.callCount == 1)
        #expect(coordinator.pendingItems.isEmpty)
        #expect(api.submittedResults.last?.status == .applied)

        // Kill switch denies all pending commands immediately
        let killEnv = makeEnvelope(
            commandId: "cmd-kill-1",
            type: "transaction.add",
            idempotencyKey: "idem-kill-1",
            payload: pendingEnv.payload
        )
        api.pendingCommands = [makePendingItem(killEnv)]
        await coordinator.activateKillSwitch()
        #expect(perms.killSwitchEnabled == true)
        #expect(api.killSwitchCalls.last == true)
        #expect(api.submittedResults.contains { $0.commandId == "cmd-kill-1" && $0.status == .denied })

        // Consent revocation calls DELETE relay-data and resets all 13 capabilities to denied
        await coordinator.revokeConsentAndDeleteRelayData()
        #expect(perms.consentEnabled == false)
        #expect(api.deleteRelayDataCallCount == 1)
        for cap in KMRelayCapability.allCases {
            #expect(perms.level(for: cap) == .denied)
        }
    }
}
