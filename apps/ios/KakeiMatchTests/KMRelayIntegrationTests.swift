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
    var onAuthenticate: (@MainActor () async -> Void)?

    func authenticate(reason: String) async -> Bool {
        callCount += 1
        if let onAuthenticate {
            await onAuthenticate()
        }
        return shouldSucceed
    }
}

private final class MockRelayAPIClient: KMRelayAPIClientProtocol, @unchecked Sendable {
    var pendingCommands: [KMRelayPendingItem] = []
    var submittedResults: [KMRelayCommandResult] = []
    var submittedEncryptedResults: [KMRelayEncryptedCommandResultWire] = []
    var pushedSnapshots: [Data] = []
    var deleteRelayDataCallCount = 0
    var deleteRelayDataError: Error?
    var killSwitchCalls: [Bool] = []
    var syncPermissionsCalls: [(consent: Bool, killSwitch: Bool, permissions: [String: String])] = []
    var lastHMACSecret: String?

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

    func pushSnapshot(baseURL: URL, authToken: String?, data: Data, hmacSecret: String?) async throws {
        lastHMACSecret = hmacSecret
        pushedSnapshots.append(data)
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?) async throws -> [KMRelayPendingItem] {
        pendingCommands
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?, hmacSecret: String?) async throws -> [KMRelayPendingItem] {
        lastHMACSecret = hmacSecret
        return pendingCommands
    }

    func submitCommandResult(baseURL: URL, authToken: String?, result: KMRelayCommandResult) async throws {
        submittedResults.append(result)
    }

    func submitBatchResults(baseURL: URL, authToken: String?, results: [KMRelayCommandResult]) async throws {
        submittedResults.append(contentsOf: results)
    }

    func submitEncryptedCommandResult(
        baseURL: URL,
        authToken: String?,
        encryptedResult: KMRelayEncryptedCommandResultWire,
        hmacSecret: String?
    ) async throws {
        lastHMACSecret = hmacSecret
        submittedEncryptedResults.append(encryptedResult)
    }

    func submitEncryptedBatchResults(
        baseURL: URL,
        authToken: String?,
        results: [KMRelayEncryptedCommandResultWire],
        hmacSecret: String?
    ) async throws {
        lastHMACSecret = hmacSecret
        submittedEncryptedResults.append(contentsOf: results)
    }

    func deleteRelayData(baseURL: URL, authToken: String?) async throws {
        deleteRelayDataCallCount += 1
        if let deleteRelayDataError {
            throw deleteRelayDataError
        }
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
        let hmacSecret = "test-hmac-secret-123456"
        config.saveHMACSecret(hmacSecret)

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
        api.pendingCommands = [makeSignedPendingItem(pendingEnv, hmacSecret: hmacSecret)]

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

    // MARK: - Negative Integration Tests (Blockers 1-6)

    private func makeSignedPendingItem(
        _ envelope: KMRelayCommandEnvelope,
        hmacSecret: String,
        now: Date = Date(),
        expiresAt: String = "2027-12-19T10:00:00Z"
    ) -> KMRelayPendingItem {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(envelope)) ?? Data()
        let ts = String(Int(now.timeIntervalSince1970))
        let sig = KMRelayCrypto.hmacSHA256Hex(timestamp: ts, body: body, secret: hmacSecret)
        return KMRelayPendingItem(
            envelope: envelope,
            expiresAt: expiresAt,
            state: .pendingApproval,
            signature: sig,
            signatureTimestamp: ts,
            encryptedEnvelope: nil,
            outerCommandId: envelope.commandId,
            signedBodyData: body
        )
    }

    @Test("Blocker 1 & 2: Host change clears old secrets; failed revocation keeps retry credentials and blocks sync")
    func hostChangeClearsSecretsAndRevocationFailureEntersPendingRemoteDeletion() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let secrets = InMemoryRelaySecrets()
        let config = KMRelayConfigurationStore(userDefaults: defaults, secrets: secrets, keyPrefix: "cfg.\(suite)")
        let oldURL = try #require(URL(string: "https://old-relay.example.com"))
        let newURL = try #require(URL(string: "https://new-relay.example.com"))
        let hmacSecret = "hmac-secret-abcdefgh123456"

        config.markPaired(
            relayURL: oldURL,
            tokenId: "tid-old",
            authToken: "old-auth-token",
            hmacSecret: hmacSecret,
            e2eeKey: KMRelayCrypto.generateE2EEKeyBase64()
        )
        #expect(config.readAuthToken() == "old-auth-token")

        // 別オリジンへペアリングすると旧ホストの資格情報は引き継がれない
        config.markPaired(relayURL: newURL, tokenId: "tid-new", authToken: nil)
        #expect(config.readAuthToken() == nil)
        #expect(config.readE2EEKey() == nil)
        #expect(config.readHMACSecret() == nil)

        // 再ペアリング後に同意撤回のリモート削除を失敗させる
        config.markPaired(
            relayURL: newURL,
            tokenId: "tid-new2",
            authToken: "retry-auth-token",
            hmacSecret: hmacSecret,
            e2eeKey: KMRelayCrypto.generateE2EEKeyBase64()
        )
        let perms = KMRelayPermissionStore(userDefaults: defaults, keyPrefix: "perm.\(suite)")
        perms.grantConsent()
        perms.setLevel(.allowed, for: .readCategories)

        let api = MockRelayAPIClient()
        api.deleteRelayDataError = KMRelayAPIError.network("offline")
        let pusher = KMRelaySnapshotPusher(apiClient: api, permissionStore: perms, configStore: config)
        let coordinator = KMRelayApprovalCoordinator(
            apiClient: api,
            permissionStore: perms,
            configStore: config,
            snapshotPusher: pusher,
            idempotencyStore: KMRelayIdempotencyStore(userDefaults: defaults, storageKey: "idem.\(suite)"),
            trashService: KMRelayTrashRetentionService(userDefaults: defaults, storageKey: "trash.\(suite)"),
            auditLog: KMRelayAuditLogStore(userDefaults: defaults, storageKey: "audit.\(suite)"),
            biometricAuth: MockRelayBiometric()
        )

        let failedOutcome = await coordinator.revokeConsentAndDeleteRelayData()
        if case .remoteDeletionPending(_, let isUnauthorized) = failedOutcome {
            #expect(!isUnauthorized)
        } else {
            Issue.record("削除失敗時は remoteDeletionPending を返すべき")
        }
        // ローカル停止済み・資格情報は再試行用に保持・E2EE鍵は破棄・通常同期は遮断
        #expect(perms.consentEnabled == false)
        #expect(config.pendingRemoteDeletion == true)
        #expect(config.readAuthToken() == "retry-auth-token")
        #expect(config.readHMACSecret() == hmacSecret)
        #expect(config.readE2EEKey() == nil)
        #expect(!config.canEnableRelay)

        let repos = makeRepositories()
        let skippedPush = await pusher.pushIfNeeded(repositories: repos, force: true)
        #expect(skippedPush == .skipped)

        // ネットワーク復旧後の再試行で完全削除される
        api.deleteRelayDataError = nil
        let retryOutcome = await coordinator.retryPendingRemoteDeletion()
        #expect(retryOutcome == .completed)
        #expect(config.pendingRemoteDeletion == false)
        #expect(config.readAuthToken() == nil)
        #expect(config.readHMACSecret() == nil)
    }

    @Test("Blocker 3: SnapshotPusher skips when all read capabilities are denied and filters allowed ones")
    func snapshotPusherRespectsReadCapabilities() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let secrets = InMemoryRelaySecrets()
        let config = KMRelayConfigurationStore(userDefaults: defaults, secrets: secrets, keyPrefix: "cfg.\(suite)")
        config.markPaired(
            relayURL: try #require(URL(string: "https://relay.example.com")),
            tokenId: "tid-1",
            authToken: "tok",
            hmacSecret: "hmac-secret-1234567890"
        )
        let perms = KMRelayPermissionStore(userDefaults: defaults, keyPrefix: "perm.\(suite)")
        perms.grantConsent()

        let api = MockRelayAPIClient()
        let pusher = KMRelaySnapshotPusher(apiClient: api, permissionStore: perms, configStore: config)
        let repos = makeRepositories()

        // すべての read 能力が denied -> スキップされ送信しない
        let skipped = await pusher.pushIfNeeded(repositories: repos, force: true)
        #expect(skipped == .skipped)
        #expect(api.pushedSnapshots.isEmpty)

        // readCategories のみ許可 -> categories だけ含まれ accounts/transactions は空
        perms.setLevel(.allowed, for: .readCategories)
        let pushed = await pusher.pushIfNeeded(repositories: repos, force: true)
        if case .pushed(let txCount, _) = pushed {
            #expect(txCount == 0)
        } else {
            Issue.record("readCategories 許可時はプッシュされるべき")
        }
        let raw = try #require(api.pushedSnapshots.last)
        let doc = try JSONDecoder().decode(KMRelaySnapshotDocument.self, from: raw)
        #expect(!doc.categories.isEmpty)
        #expect(doc.accounts.isEmpty)
        #expect(doc.transactions.isEmpty)
    }

    @Test("Blocker 4: Approval rejects 0-selection, pins session against new arrivals, and blocks TOCTOU")
    func approvalRejectsEmptySelectionAndTOCTOU() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let hmacSecret = "hmac-secret-for-blocker4-123456"
        let config = KMRelayConfigurationStore(userDefaults: defaults, secrets: InMemoryRelaySecrets(), keyPrefix: "cfg.\(suite)")
        config.markPaired(
            relayURL: try #require(URL(string: "https://relay.example.com")),
            tokenId: "tid-4",
            authToken: "tok-4",
            hmacSecret: hmacSecret
        )
        let perms = KMRelayPermissionStore(userDefaults: defaults, keyPrefix: "perm.\(suite)")
        perms.grantConsent()
        perms.setLevel(.approvalRequired, for: .transactionAdd)

        let api = MockRelayAPIClient()
        let bio = MockRelayBiometric()
        let coordinator = KMRelayApprovalCoordinator(
            apiClient: api,
            permissionStore: perms,
            configStore: config,
            snapshotPusher: KMRelaySnapshotPusher(apiClient: api, permissionStore: perms, configStore: config),
            idempotencyStore: KMRelayIdempotencyStore(userDefaults: defaults, storageKey: "idem.\(suite)"),
            trashService: KMRelayTrashRetentionService(userDefaults: defaults, storageKey: "trash.\(suite)"),
            auditLog: KMRelayAuditLogStore(userDefaults: defaults, storageKey: "audit.\(suite)"),
            biometricAuth: bio
        )
        let repos = makeRepositories()

        let env1 = makeEnvelope(
            commandId: "cmd-a",
            type: "transaction.add",
            idempotencyKey: "idem-a",
            payload: ["type": .string("expense"), "date": .string("2026-12-12"), "amountYen": .int(500), "accountId": .string("cash")]
        )
        api.pendingCommands = [makeSignedPendingItem(env1, hmacSecret: hmacSecret)]
        await coordinator.refreshPendingCommands(repositories: repos)
        coordinator.openApprovalSheet()
        let session = try #require(coordinator.activeApprovalSession)

        // 1) 0件選択では承認・却下とも実行されず生体認証も呼ばれない
        let emptyApprove = await coordinator.approve(sessionId: session.id, selectedDigests: [:], repositories: repos)
        #expect(emptyApprove.isEmpty)
        #expect(bio.callCount == 0)

        // 2) シート表示中に新着コマンドが到着してもセッションには混入しない
        let env2 = makeEnvelope(
            commandId: "cmd-b",
            type: "transaction.add",
            idempotencyKey: "idem-b",
            payload: ["type": .string("expense"), "date": .string("2026-12-12"), "amountYen": .int(9_900), "accountId": .string("cash")]
        )
        api.pendingCommands = [
            makeSignedPendingItem(env1, hmacSecret: hmacSecret),
            makeSignedPendingItem(env2, hmacSecret: hmacSecret),
        ]
        await coordinator.refreshPendingCommands(repositories: repos)
        #expect(coordinator.activeApprovalSession?.items.map(\.id) == ["cmd-a"])
        #expect(coordinator.newlyArrivedCountDuringSession == 1)

        // 3) 生体認証中にキルスイッチが発動したら TOCTOU ガードで適用を中止する
        bio.onAuthenticate = {
            perms.setKillSwitch(true)
        }
        let digestA = try #require(session.digestsByCommandId["cmd-a"])
        let toctouResults = await coordinator.approve(
            sessionId: session.id,
            selectedDigests: ["cmd-a": digestA],
            repositories: repos
        )
        #expect(toctouResults.isEmpty)
        #expect(bio.callCount == 1)
        let txs = try await repos.transactions.transactions(matching: KMTransactionQuery(limit: nil, includeIncomingTransfers: true))
        #expect(txs.isEmpty)
    }

    @Test("Blocker 5: Unsigned/tampered commands and Workers plaintext downgrade are rejected; E2EE roundtrip succeeds")
    func hmacAndE2EEProductionWiringNegativeAndPositive() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let hmacSecret = "hmac-secret-for-blocker5-123456"
        let e2eeKey = KMRelayCrypto.generateE2EEKeyBase64()
        let config = KMRelayConfigurationStore(userDefaults: defaults, secrets: InMemoryRelaySecrets(), keyPrefix: "cfg.\(suite)")
        config.markPaired(
            relayURL: try #require(URL(string: "https://workers-relay.example.com")),
            tokenId: "tid-5",
            authToken: "tok-5",
            hmacSecret: hmacSecret,
            e2eeKey: e2eeKey,
            deploymentMode: .cloudflareWorkers
        )
        let perms = KMRelayPermissionStore(userDefaults: defaults, keyPrefix: "perm.\(suite)")
        perms.grantConsent()
        perms.setLevel(.approvalRequired, for: .transactionAdd)

        let api = MockRelayAPIClient()
        let bio = MockRelayBiometric()
        let coordinator = KMRelayApprovalCoordinator(
            apiClient: api,
            permissionStore: perms,
            configStore: config,
            snapshotPusher: KMRelaySnapshotPusher(apiClient: api, permissionStore: perms, configStore: config),
            idempotencyStore: KMRelayIdempotencyStore(userDefaults: defaults, storageKey: "idem.\(suite)"),
            trashService: KMRelayTrashRetentionService(userDefaults: defaults, storageKey: "trash.\(suite)"),
            auditLog: KMRelayAuditLogStore(userDefaults: defaults, storageKey: "audit.\(suite)"),
            biometricAuth: bio
        )
        let repos = makeRepositories()
        let now = Date()

        // 1) 未署名コマンドと平文ダウングレードコマンドは拒否されキューに入らない
        let unsignedEnv = makeEnvelope(
            commandId: "cmd-unsigned",
            type: "transaction.add",
            idempotencyKey: "idem-unsigned",
            payload: ["type": .string("expense"), "date": .string("2026-12-12"), "amountYen": .int(500), "accountId": .string("cash")]
        )
        let plaintextEnv = makeEnvelope(
            commandId: "cmd-plaintext",
            type: "transaction.add",
            idempotencyKey: "idem-plaintext",
            payload: ["type": .string("expense"), "date": .string("2026-12-12"), "amountYen": .int(500), "accountId": .string("cash")]
        )
        // 2) 正当に暗号化＋HMAC署名されたコマンドは復号されて承認キューに入り、結果も暗号化送信される
        let encryptedEnv = makeEnvelope(
            commandId: "cmd-e2ee-ok",
            type: "transaction.add",
            idempotencyKey: "idem-e2ee-ok",
            payload: ["type": .string("expense"), "date": .string("2026-12-12"), "amountYen": .int(800), "accountId": .string("cash")]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plainBytes = try encoder.encode(encryptedEnv)
        let encryptedPayload = try KMRelayCrypto.encrypt(
            plaintext: plainBytes,
            keyBase64: e2eeKey,
            aad: "kakeimatch:command:v1:cmd-e2ee-ok"
        )
        let signedBody = try encoder.encode(encryptedPayload)
        let ts = String(Int(now.timeIntervalSince1970))
        let sig = KMRelayCrypto.hmacSHA256Hex(timestamp: ts, body: signedBody, secret: hmacSecret)
        let encryptedPending = KMRelayPendingItem(
            envelope: KMRelayCommandEnvelope(commandId: "cmd-e2ee-ok", issuedAt: "", origin: "", type: "", payload: [:]),
            expiresAt: "2027-12-19T10:00:00Z",
            state: .pendingApproval,
            signature: sig,
            signatureTimestamp: ts,
            encryptedEnvelope: encryptedPayload,
            outerCommandId: "cmd-e2ee-ok",
            signedBodyData: signedBody
        )

        api.pendingCommands = [
            makePendingItem(unsignedEnv),
            makeSignedPendingItem(plaintextEnv, hmacSecret: hmacSecret, now: now),
            encryptedPending,
        ]
        await coordinator.refreshPendingCommands(repositories: repos, now: now)
        #expect(coordinator.pendingItems.map(\.id) == ["cmd-e2ee-ok"])
        #expect(api.submittedEncryptedResults.contains { $0.commandId == "cmd-unsigned" && $0.status == .denied })
        #expect(api.submittedEncryptedResults.contains { $0.commandId == "cmd-plaintext" && $0.status == .denied })

        let results = await coordinator.approve(commandIds: ["cmd-e2ee-ok"], repositories: repos, now: now)
        #expect(results.first?.status == .applied)
        let encResult = try #require(api.submittedEncryptedResults.first { $0.commandId == "cmd-e2ee-ok" })
        let decryptedResData = try KMRelayCrypto.decrypt(
            envelope: encResult.encryptedEnvelope,
            keyBase64: e2eeKey,
            expectedAAD: "kakeimatch:result:v1:cmd-e2ee-ok"
        )
        let decodedRes = try JSONDecoder().decode(KMRelayCommandResult.self, from: decryptedResData)
        #expect(decodedRes.status == .applied)
    }

    @Test("Blocker 6: CommandApplier preserves transfer pair signs/accounts and rejects corrupt split updates")
    func commandApplierPreservesTransferAndSplitInvariants() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let repos = makeRepositories()
        let applier = KMRelayCommandApplier(
            repositories: repos,
            idempotencyStore: KMRelayIdempotencyStore(userDefaults: defaults, storageKey: "idem.\(suite)"),
            trashService: KMRelayTrashRetentionService(userDefaults: defaults, storageKey: "trash.\(suite)")
        )
        let now = Date(timeIntervalSince1970: 1_797_120_000)

        // 振替を作成して入金側(in)の金額を更新しても符号が反転しないことを検証
        let addTransfer = makeEnvelope(
            commandId: "cmd-tr-add",
            type: "transaction.add",
            idempotencyKey: "idem-tr-add",
            payload: [
                "type": .string("transfer"),
                "date": .string("2026-12-12"),
                "amountYen": .int(5_000),
                "accountId": .string("bank"),
                "transferAccountId": .string("cash"),
            ]
        )
        let addRes = await applier.apply(addTransfer, now: now)
        #expect(addRes.status == .applied)

        let allTxs = try await repos.transactions.transactions(matching: KMTransactionQuery(limit: nil, includeIncomingTransfers: true))
        let inLeg = try #require(allTxs.first { $0.kind == .transfer && $0.amountYen > 0 })
        let baseUpdatedAt = KMRelayCommandApplier.formatISO8601(inLeg.updatedAt ?? now)

        let updateInLeg = makeEnvelope(
            commandId: "cmd-tr-upd",
            type: "transaction.update",
            idempotencyKey: "idem-tr-upd",
            payload: [
                "id": .string(inLeg.id),
                "amountYen": .int(7_500),
            ],
            baseUpdatedAt: baseUpdatedAt
        )
        let updRes = await applier.apply(updateInLeg, now: now.addingTimeInterval(60))
        #expect(updRes.status == .applied)

        let updatedTxs = try await repos.transactions.transactions(matching: KMTransactionQuery(limit: nil, includeIncomingTransfers: true))
        let updatedIn = try #require(updatedTxs.first { $0.id == inLeg.id })
        let updatedOut = try #require(updatedTxs.first { $0.id == inLeg.transferId })
        #expect(updatedIn.amountYen == 7_500)
        #expect(updatedOut.amountYen == -7_500)

        // 振替への categoryId 追加は拒否される
        let badTransferUpdate = makeEnvelope(
            commandId: "cmd-tr-bad",
            type: "transaction.update",
            idempotencyKey: "idem-tr-bad",
            payload: [
                "id": .string(updatedIn.id),
                "categoryId": .string("food"),
            ],
            baseUpdatedAt: KMRelayCommandApplier.formatISO8601(updatedIn.updatedAt ?? now)
        )
        let badRes = await applier.apply(badTransferUpdate, now: now.addingTimeInterval(120))
        #expect(badRes.status == .error)
        #expect(badRes.error?.code == .INVALID_ARGUMENT)
    }
}
