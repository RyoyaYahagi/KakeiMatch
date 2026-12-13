import Foundation
import Testing
@testable import KakeiMatchCore

struct KMRelayCoreTests {
    // MARK: - 1. Capability Catalog (13 capabilities) & D1 Clamp

    @Test func capabilityCatalogHas13CapabilitiesAllDefaultDeniedAndD1Clamped() {
        #expect(KMRelayCapability.allCases.count == 13)
        let reads = KMRelayCapability.allCases.filter { $0.kind == .read }
        let writes = KMRelayCapability.allCases.filter { $0.kind == .write }
        #expect(reads.count == 6)
        #expect(writes.count == 7)

        for cap in KMRelayCapability.allCases {
            #expect(cap.defaultLevel == .denied)
        }

        // D1: transaction.update / transaction.delete cannot be allowed (max approval_required)
        #expect(KMRelayCapability.transactionUpdate.isD1Capped)
        #expect(KMRelayCapability.transactionDelete.isD1Capped)
        #expect(KMRelayCapability.transactionUpdate.maxAllowedLevel == .approvalRequired)
        #expect(KMRelayCapability.transactionDelete.maxAllowedLevel == .approvalRequired)
        #expect(!KMRelayCapability.transactionUpdate.selectableLevels.contains(.allowed))
        #expect(!KMRelayCapability.transactionDelete.selectableLevels.contains(.allowed))
        #expect(KMRelayCapability.transactionUpdate.clamped(.allowed) == .approvalRequired)
        #expect(KMRelayCapability.transactionDelete.clamped(.allowed) == .approvalRequired)
        #expect(KMRelayCapability.transactionUpdate.clamped(.denied) == .denied)

        // Non-D1 writes allow all three levels
        #expect(!KMRelayCapability.transactionAdd.isD1Capped)
        #expect(KMRelayCapability.transactionAdd.clamped(.allowed) == .allowed)
        #expect(KMRelayCapability.transactionAdd.selectableLevels == [.denied, .approvalRequired, .allowed])

        // Destructive hint only on transaction.delete
        #expect(KMRelayCapability.transactionDelete.isDestructive)
        #expect(!KMRelayCapability.transactionUpdate.isDestructive)
        #expect(!KMRelayCapability.transactionAdd.isDestructive)
    }

    // MARK: - 2. Crypto (HMAC-SHA256 + 300s Window + AES-GCM E2EE)

    @Test func hmacSignAndVerifyRespects300SecondWindowAndDetectsTamper() throws {
        let secret = "test-relay-hmac-secret-0123456789"
        let body = Data("{\"hello\":\"world\"}".utf8)
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let tsNow = String(Int(now.timeIntervalSince1970))

        let sig = try KMRelayCrypto.signHMAC(
            method: "POST",
            path: "/v1/apps/kakeimatch/snapshot",
            timestamp: tsNow,
            body: body,
            secret: secret
        )

        // Valid within window
        try KMRelayCrypto.verifyHMAC(
            method: "POST",
            path: "/v1/apps/kakeimatch/snapshot",
            timestamp: tsNow,
            body: body,
            signature: sig,
            secret: secret,
            now: now.addingTimeInterval(299)
        )

        // Expired beyond 300s window
        #expect(throws: KMRelayCryptoError.timestampOutOfWindow) {
            try KMRelayCrypto.verifyHMAC(
                method: "POST",
                path: "/v1/apps/kakeimatch/snapshot",
                timestamp: tsNow,
                body: body,
                signature: sig,
                secret: secret,
                now: now.addingTimeInterval(301)
            )
        }

        // Tampered body fails verification
        #expect(throws: KMRelayCryptoError.invalidSignature) {
            try KMRelayCrypto.verifyHMAC(
                method: "POST",
                path: "/v1/apps/kakeimatch/snapshot",
                timestamp: tsNow,
                body: Data("{\"hello\":\"tampered\"}".utf8),
                signature: sig,
                secret: secret,
                now: now
            )
        }
    }

    @Test func e2eeRoundTripAndTamperDetection() throws {
        let keyBase64 = KMRelayCrypto.generateE2EEKeyBase64()
        let plaintext = Data("{\"schemaVersion\":1,\"source\":\"ios-app\"}".utf8)
        let aad = "kakeimatch:snapshot:v1"

        let envelope = try KMRelayCrypto.encrypt(plaintext: plaintext, keyBase64: keyBase64, aad: aad)
        #expect(envelope.version == 1)
        #expect(envelope.algorithm == "AES-256-GCM")

        let decrypted = try KMRelayCrypto.decrypt(envelope: envelope, keyBase64: keyBase64, expectedAAD: aad)
        #expect(decrypted == plaintext)

        // Wrong AAD fails
        #expect(throws: KMRelayCryptoError.decryptionFailed) {
            _ = try KMRelayCrypto.decrypt(envelope: envelope, keyBase64: keyBase64, expectedAAD: "wrong-aad")
        }

        // Wrong key fails
        let otherKey = KMRelayCrypto.generateE2EEKeyBase64()
        #expect(throws: KMRelayCryptoError.decryptionFailed) {
            _ = try KMRelayCrypto.decrypt(envelope: envelope, keyBase64: otherKey, expectedAAD: aad)
        }

        // Invalid key length fails
        #expect(throws: KMRelayCryptoError.invalidKey) {
            _ = try KMRelayCrypto.parseKey(base64: Data("short".utf8).base64EncodedString())
        }
    }

    // MARK: - 3. Deep Links & URL Validation

    @Test func deepLinkParsesPairAndApproveAndRejectsInvalidURLs() throws {
        let pairURL = try #require(URL(string: "kakeimatch://pair?relay=https://relay.example.com&token=tok_abc&tokenId=tid_1"))
        #expect(KMRelayDeepLink.parse(pairURL) == .pair(
            relayURL: try #require(URL(string: "https://relay.example.com")),
            token: "tok_abc",
            tokenId: "tid_1"
        ))

        let approveShort = try #require(URL(string: "kakeimatch://approve?commandId=cmd_123"))
        #expect(KMRelayDeepLink.parse(approveShort) == .approve(commandId: "cmd_123"))

        let approveRelayPath = try #require(URL(string: "kakeimatch://relay/approve?commandId=cmd_456"))
        #expect(KMRelayDeepLink.parse(approveRelayPath) == .approve(commandId: "cmd_456"))

        let approveNoId = try #require(URL(string: "kakeimatch://approve"))
        #expect(KMRelayDeepLink.parse(approveNoId) == .approve(commandId: nil))

        // Reject credentials in URL or non-http(s) scheme
        let badCreds = try #require(URL(string: "kakeimatch://pair?relay=https://user:pass@relay.example.com&token=tok"))
        #expect(KMRelayDeepLink.parse(badCreds) == nil)
        #expect(KMRelayURLValidator.validate("javascript:alert(1)") == nil)
        #expect(KMRelayURLValidator.validate("ftp://relay.example.com") == nil)
        #expect(KMRelayURLValidator.validate("http://100.64.0.1:8787") != nil)
    }

    // MARK: - 4. Minimized Snapshot v1 (K9 7-field categories[]) & Fail-Closed Push Policy

    @Test func snapshotBuilderIncludesIndependentCategories7FieldsAndTokyoTimestamp() throws {
        let accounts: [KMAccount] = [
            KMAccount(id: "cash", name: "現金", closed: false, accountType: .cash, balanceYen: 15000, offbudget: false),
            KMAccount(id: "bank", name: "銀行", closed: false, accountType: .bank, balanceYen: 200000, offbudget: false),
        ]
        // Include a category with zero transactions to verify K9 independent categories[]
        let categories: [KMCategory] = [
            KMCategory(id: "food", name: "食費", isIncome: false, hidden: false, groupName: "生活費", groupId: "grp_living"),
            KMCategory(id: "unused", name: "医療費", isIncome: false, hidden: true, groupName: "生活費", groupId: "grp_living"),
            KMCategory(id: "salary", name: "給与", isIncome: true, hidden: false, groupName: "収入", groupId: "grp_income"),
        ]
        let txs: [KMTransaction] = [
            KMTransaction(
                id: "tx-1",
                date: try KMDate("2026-12-10"),
                amountYen: -1200,
                kind: .expense,
                payeeName: "テスト商店",
                accountId: "cash",
                categoryId: "food",
                memo: "ランチ"
            ),
        ]

        let fixedDate = Date(timeIntervalSince1970: 1_797_120_000)
        let snapshot = try KMRelaySnapshotBuilder.makeSnapshot(
            accounts: accounts,
            categories: categories,
            transactions: txs,
            generatedAt: fixedDate
        )

        #expect(snapshot.schemaVersion == 1)
        #expect(snapshot.source == "ios-app")
        #expect(snapshot.generatedAt.hasSuffix("+09:00"))
        #expect(snapshot.revision.count == 64)
        #expect(snapshot.categories.count == 3)

        let unusedCat = try #require(snapshot.categories.first { $0.id == "unused" })
        #expect(unusedCat.name == "医療費")
        #expect(unusedCat.isIncome == false)
        #expect(unusedCat.hidden == true)
        #expect(unusedCat.groupId == "grp_living")
        #expect(unusedCat.groupName == "生活費")
        #expect(unusedCat.sortOrder == 1)

        // Determinism: different generatedAt yields identical revision when content is unchanged
        let snapshotLater = try KMRelaySnapshotBuilder.makeSnapshot(
            accounts: accounts,
            categories: categories,
            transactions: txs,
            generatedAt: fixedDate.addingTimeInterval(3600)
        )
        #expect(snapshot.revision == snapshotLater.revision)
    }

    @Test func snapshotPushPolicyIsFailClosed() throws {
        let url = try #require(URL(string: "https://relay.example.com"))

        // Consent off -> false even with force
        #expect(!KMRelaySnapshotPushPolicy.shouldPush(
            consentEnabled: false, killSwitchEnabled: false, isPaired: true,
            baseURL: url, fingerprint: "fp1", lastPushedFingerprint: nil, force: true
        ))

        // Kill switch on -> false even with force
        #expect(!KMRelaySnapshotPushPolicy.shouldPush(
            consentEnabled: true, killSwitchEnabled: true, isPaired: true,
            baseURL: url, fingerprint: "fp1", lastPushedFingerprint: nil, force: true
        ))

        // Workers+D1 without E2EE key -> false even with force
        #expect(!KMRelaySnapshotPushPolicy.shouldPush(
            consentEnabled: true, killSwitchEnabled: false, isPaired: true,
            baseURL: url, deploymentMode: .cloudflareWorkers, hasE2EEKey: false,
            fingerprint: "fp1", lastPushedFingerprint: nil, force: true
        ))

        // Same fingerprint -> skipped unless force
        #expect(!KMRelaySnapshotPushPolicy.shouldPush(
            consentEnabled: true, killSwitchEnabled: false, isPaired: true,
            baseURL: url, fingerprint: "fp1", lastPushedFingerprint: "fp1", force: false
        ))
        #expect(KMRelaySnapshotPushPolicy.shouldPush(
            consentEnabled: true, killSwitchEnabled: false, isPaired: true,
            baseURL: url, fingerprint: "fp1", lastPushedFingerprint: "fp1", force: true
        ))
    }

    // MARK: - 5. DiffBuilder (All 7 Write Ops + Splits + Duplicate Warning Preview)

    @Test func diffBuilderProducesBeforeAfterSplitsAndDuplicateWarning() throws {
        let accounts = [
            KMAccount(id: "cash", name: "現金", accountType: .cash),
            KMAccount(id: "bank", name: "銀行", accountType: .bank),
        ]
        let categories = [
            KMCategory(id: "food", name: "食費"),
            KMCategory(id: "daily", name: "日用品"),
        ]
        let existingTx = KMTransaction(
            id: "tx-exist",
            date: try KMDate("2026-12-10"),
            amountYen: -1500,
            kind: .expense,
            payeeName: "スーパーA",
            accountId: "cash",
            categoryId: "food",
            memo: "元のメモ"
        )

        // 1) transaction.add with splits & duplicate warning
        let addEnvelope = KMRelayCommandEnvelope(
            commandId: "cmd-add",
            issuedAt: "2026-12-12T10:00:00+09:00",
            origin: "mcp-test",
            type: "transaction.add",
            payload: [
                "type": .string("expense"),
                "date": .string("2026-12-10"),
                "amountYen": .int(1500),
                "accountId": .string("cash"),
                "payeeName": .string("スーパーA"),
                "splits": .array([
                    .object(["amountYen": .int(1000), "categoryId": .string("food")]),
                    .object(["amountYen": .int(500), "categoryId": .string("daily")]),
                ]),
            ],
            idempotencyKey: "idem-add"
        )
        let addDiff = KMRelayDiffBuilder.build(
            envelope: addEnvelope,
            transactions: [existingTx],
            accounts: accounts,
            categories: categories
        )
        #expect(addDiff.splits.count == 2)
        #expect(addDiff.duplicateWarning?.code == .POSSIBLE_DUPLICATE)
        #expect(addDiff.duplicateWarning?.details?.matchedTransactionIds == ["tx-exist"])

        // 2) transaction.update shows before -> after
        let updateEnvelope = KMRelayCommandEnvelope(
            commandId: "cmd-upd",
            issuedAt: "2026-12-12T10:00:00+09:00",
            origin: "mcp-test",
            type: "transaction.update",
            payload: [
                "id": .string("tx-exist"),
                "amountYen": .int(1800),
                "memo": .string("修正メモ"),
            ],
            idempotencyKey: "idem-upd"
        )
        let updDiff = KMRelayDiffBuilder.build(
            envelope: updateEnvelope,
            transactions: [existingTx],
            accounts: accounts,
            categories: categories
        )
        let amountChange = updDiff.changes.first { $0.label == "金額" }
        #expect(amountChange?.before == "¥1,500")
        #expect(amountChange?.after == "¥1,800")
        let memoChange = updDiff.changes.first { $0.label == "メモ" }
        #expect(memoChange?.before == "元のメモ")
        #expect(memoChange?.after == "修正メモ")

        // 3) transaction.delete marks destructive
        let delEnvelope = KMRelayCommandEnvelope(
            commandId: "cmd-del",
            issuedAt: "2026-12-12T10:00:00+09:00",
            origin: "mcp-test",
            type: "transaction.delete",
            payload: ["id": .string("tx-exist")],
            idempotencyKey: "idem-del"
        )
        let delDiff = KMRelayDiffBuilder.build(
            envelope: delEnvelope,
            transactions: [existingTx],
            accounts: accounts,
            categories: categories
        )
        #expect(delDiff.isDestructive)

        // 4) category.rename shows before -> after
        let renEnvelope = KMRelayCommandEnvelope(
            commandId: "cmd-ren",
            issuedAt: "2026-12-12T10:00:00+09:00",
            origin: "mcp-test",
            type: "category.rename",
            payload: ["categoryId": .string("food"), "newName": .string("食費・外食")],
            idempotencyKey: "idem-ren"
        )
        let renDiff = KMRelayDiffBuilder.build(
            envelope: renEnvelope,
            transactions: [],
            accounts: accounts,
            categories: categories
        )
        let renameChange = renDiff.changes.first { $0.before == "食費" }
        #expect(renameChange?.after == "食費・外食")

        // 5) Settings presentation exposes relay row when relayStatusValue is passed
        let sections = KMSettingsPresentation.sections(theme: .system, relayStatusValue: "未設定")
        let dataSection = try #require(sections.first { $0.title == "データ" })
        #expect(dataSection.rows.contains { $0.destination == .relay && $0.value == "未設定" })
    }

    // MARK: - Negative Tests (Blockers 1, 3, 4, 5, 6)

    @Test("Blocker 1: DeepLink and host-change clear existing secrets and block unsafe submission")
    func setupDraftClearsSecretsOnDeepLinkAndHostChange() throws {
        var draft = KMRelaySetupDraft.loaded(
            relayBaseURLString: "https://trusted.example.com",
            authToken: "secret-auth-token",
            e2eeKey: KMRelayCrypto.generateE2EEKeyBase64(),
            hmacSecret: "hmac-secret-1234567890",
            deploymentMode: .cloudflareWorkers,
            notificationTransport: .ntfy,
            ntfyBaseURLString: "https://ntfy.sh",
            ntfyTopic: "topic-a"
        )
        let attackerURL = try #require(URL(string: "https://attacker.evil.example"))
        draft.applyDeepLink(KMRelayPairRequest(relayURL: attackerURL, token: "pair-evil", tokenId: nil))
        #expect(draft.relayURLInput == "https://attacker.evil.example")
        #expect(draft.authTokenInput.isEmpty)
        #expect(draft.e2eeKeyInput.isEmpty)
        #expect(draft.hmacSecretInput.isEmpty)

        // 手動でオリジン変更した場合も既存シークレットを自動クリア
        var manualDraft = KMRelaySetupDraft.loaded(
            relayBaseURLString: "https://trusted.example.com",
            authToken: "secret-auth-token",
            e2eeKey: KMRelayCrypto.generateE2EEKeyBase64(),
            hmacSecret: "hmac-secret-1234567890",
            deploymentMode: .homeHost,
            notificationTransport: .ntfy,
            ntfyBaseURLString: "https://ntfy.sh",
            ntfyTopic: "topic-a"
        )
        manualDraft.handleRelayURLChanged("https://other-host.example.com")
        #expect(manualDraft.authTokenInput.isEmpty)
        #expect(manualDraft.e2eeKeyInput.isEmpty)
        #expect(manualDraft.hmacSecretInput.isEmpty)

        // 新ホストでペアリングトークンなしは拒否
        manualDraft.hmacSecretInput = "new-hmac-secret-1234567890"
        let existingURL = try #require(URL(string: "https://trusted.example.com"))
        let hostChangeResult = manualDraft.validateForSubmission(
            isCurrentlyPaired: true,
            existingRelayURL: existingURL,
            pendingRemoteDeletion: false
        )
        #expect(hostChangeResult == .failure(.pairingTokenRequiredForNewOrChangedHost))

        // pendingRemoteDeletion 中は提出拒否
        manualDraft.pairingTokenInput = "pair-ok"
        let pendingDeleteResult = manualDraft.validateForSubmission(
            isCurrentlyPaired: true,
            existingRelayURL: existingURL,
            pendingRemoteDeletion: true
        )
        #expect(pendingDeleteResult == .failure(.pendingRemoteDeletionBlocked))

        // HMAC シークレット短すぎは拒否
        manualDraft.hmacSecretInput = "short"
        let shortHMACResult = manualDraft.validateForSubmission(
            isCurrentlyPaired: true,
            existingRelayURL: existingURL,
            pendingRemoteDeletion: false
        )
        #expect(shortHMACResult == .failure(.missingOrInvalidHMACSecret))
    }

    @Test("Blocker 3: Snapshot filters strictly by read capabilities and enforces limits")
    func snapshotEnforcesReadCapabilitiesAndLimits() throws {
        let now = Date(timeIntervalSince1970: 1_775_980_800) // 2026-04-12T08:00:00Z
        let account = KMAccount(id: "acc-1", name: "銀行", accountType: .bank, balanceYen: 50_000)
        let category = KMCategory(id: "cat-1", name: "食費")
        let recentTx = KMTransaction(
            id: "tx-recent",
            date: try KMDate("2026-04-01"),
            amountYen: -1_200,
            kind: .expense,
            payeeName: "スーパー",
            accountId: "acc-1",
            categoryId: "cat-1"
        )
        let oldTx = KMTransaction(
            id: "tx-old",
            date: try KMDate("2024-01-01"),
            amountYen: -3_000,
            kind: .expense,
            payeeName: "古い取引",
            accountId: "acc-1",
            categoryId: "cat-1"
        )

        // 全 read 能力 denied -> fail-closed
        #expect(throws: KMRelaySnapshotError.noAllowedReadCapabilities) {
            _ = try KMRelaySnapshotBuilder.makeSnapshot(
                accounts: [account],
                categories: [category],
                transactions: [recentTx, oldTx],
                allowedReadCapabilities: [],
                generatedAt: now
            )
        }
        let url = try #require(URL(string: "https://relay.example.com"))
        #expect(!KMRelaySnapshotPushPolicy.shouldPush(
            consentEnabled: true,
            killSwitchEnabled: false,
            isPaired: true,
            baseURL: url,
            deploymentMode: .homeHost,
            hasE2EEKey: false,
            hasHMACSecret: true,
            pendingRemoteDeletion: false,
            allowedReadCapabilities: [],
            fingerprint: "fp-1",
            lastPushedFingerprint: nil
        ))
        #expect(!KMRelaySnapshotPushPolicy.shouldPush(
            consentEnabled: true,
            killSwitchEnabled: false,
            isPaired: true,
            baseURL: url,
            deploymentMode: .homeHost,
            hasE2EEKey: false,
            hasHMACSecret: false,
            pendingRemoteDeletion: false,
            allowedReadCapabilities: [.readCategories],
            fingerprint: "fp-1",
            lastPushedFingerprint: nil
        ))

        // readMonthly のみ許可: transactions は空、monthly は生成される
        let monthlyOnly = try KMRelaySnapshotBuilder.makeSnapshot(
            accounts: [account],
            categories: [category],
            transactions: [recentTx, oldTx],
            allowedReadCapabilities: [.readMonthly],
            generatedAt: now
        )
        #expect(monthlyOnly.transactions.isEmpty)
        #expect(monthlyOnly.accounts.isEmpty)
        #expect(monthlyOnly.categories.isEmpty)
        #expect(monthlyOnly.summary == nil)
        #expect(monthlyOnly.monthly.contains { $0.month == "2026-04" && $0.expenseYen == 1_200 })

        // lookback / maxTransactions / maxPayloadBytes 上限
        let limited = try KMRelaySnapshotBuilder.makeSnapshot(
            accounts: [account],
            categories: [category],
            transactions: [recentTx, oldTx],
            allowedReadCapabilities: [.readTransactions],
            limits: KMRelaySnapshotLimits(
                transactionLookbackMonths: 12,
                maxTransactions: 1,
                monthlyLookbackMonths: 12,
                maxPayloadBytes: 2_097_152
            ),
            generatedAt: now
        )
        #expect(limited.transactions.map(\.id) == ["tx-recent"])
        #expect(limited.truncation?.transactionsTruncated == true)
        #expect(throws: KMRelaySnapshotError.payloadTooLarge(actualBytes: try KMRelaySnapshotBuilder.encodeJSONData(limited).count, limitBytes: 10)) {
            _ = try KMRelaySnapshotBuilder.encodeJSONData(limited, maxBytes: 10)
        }
    }

    @Test("Blocker 4 & 5: Approval digest detects tampering and crypto rejects invalid HMAC/AAD")
    func approvalDigestAndCryptoNegativeCases() throws {
        let baseEnv = KMRelayCommandEnvelope(
            commandId: "cmd-1",
            issuedAt: "2026-04-12T08:00:00Z",
            origin: "mcp",
            type: "transaction.add",
            payload: ["amountYen": .int(1_000)]
        )
        let tamperedEnv = KMRelayCommandEnvelope(
            commandId: "cmd-1",
            issuedAt: "2026-04-12T08:00:00Z",
            origin: "mcp",
            type: "transaction.add",
            payload: ["amountYen": .int(99_999)]
        )
        let itemA = KMRelayPendingItem(envelope: baseEnv, expiresAt: "2026-04-19T08:00:00Z", state: .pendingApproval)
        let itemB = KMRelayPendingItem(envelope: tamperedEnv, expiresAt: "2026-04-19T08:00:00Z", state: .pendingApproval)
        #expect(KMRelayApprovalDigest.digest(for: itemA) != KMRelayApprovalDigest.digest(for: itemB))

        // HMAC 改ざん・期限切れ拒否
        let now = Date(timeIntervalSince1970: 1_775_980_800)
        let body = Data("{\"hello\":\"world\"}".utf8)
        let secret = "super-secret-hmac-key-123456"
        let validTs = String(Int(now.timeIntervalSince1970))
        let validSig = KMRelayCrypto.hmacSHA256Hex(timestamp: validTs, body: body, secret: secret)
        #expect(KMRelayCrypto.verifyHMACSHA256(timestamp: validTs, body: body, signatureHex: validSig, secret: secret, now: now))
        #expect(!KMRelayCrypto.verifyHMACSHA256(timestamp: validTs, body: Data("tampered".utf8), signatureHex: validSig, secret: secret, now: now))
        #expect(!KMRelayCrypto.verifyHMACSHA256(timestamp: String(Int(now.timeIntervalSince1970) - 600), body: body, signatureHex: validSig, secret: secret, now: now))

        // E2EE AAD 不一致拒否
        let key = KMRelayCrypto.generateE2EEKeyBase64()
        let enc = try KMRelayCrypto.encrypt(plaintext: body, keyBase64: key, aad: "kakeimatch:command:v1:cmd-1")
        #expect(throws: Error.self) {
            _ = try KMRelayCrypto.decrypt(envelope: enc, keyBase64: key, expectedAAD: "kakeimatch:command:v1:cmd-2")
        }
    }

    @Test("Blocker 6: TransactionUpdatePlanner preserves transfer/split invariants and rejects corrupt updates")
    func transactionUpdatePlannerNegativeCases() throws {
        let now = Date(timeIntervalSince1970: 1_775_980_800)
        let accounts = [
            KMAccount(id: "acc-a", name: "口座A", accountType: .bank, balanceYen: 100_000),
            KMAccount(id: "acc-b", name: "口座B", accountType: .bank, balanceYen: 50_000),
            KMAccount(id: "acc-c", name: "口座C", accountType: .cash, balanceYen: 10_000),
        ]
        let categories = [
            KMCategory(id: "cat-food", name: "食費"),
            KMCategory(id: "cat-daily", name: "日用品"),
        ]
        let outLeg = KMTransaction(
            id: "tr-out",
            date: try KMDate("2026-04-10"),
            amountYen: -10_000,
            kind: .transfer,
            payeeName: "口座B へ振替",
            accountId: "acc-a",
            transferAccountId: "acc-b",
            transferId: "tr-in",
            updatedAt: now
        )
        let inLeg = KMTransaction(
            id: "tr-in",
            date: try KMDate("2026-04-10"),
            amountYen: 10_000,
            kind: .transfer,
            payeeName: "口座A から振替",
            accountId: "acc-b",
            transferAccountId: "acc-a",
            transferId: "tr-out",
            updatedAt: now
        )

        // 1) 入金側(inLeg)の金額・相手口座変更で符号(+15,000 / -15,000)とペア口座が保たれる
        let inLegUpdate = KMRelayCommandEnvelope(
            commandId: "cmd-tr-1",
            issuedAt: "2026-04-12T08:00:00Z",
            origin: "mcp",
            type: "transaction.update",
            payload: [
                "id": .string("tr-in"),
                "amountYen": .int(15_000),
                "transferAccountId": .string("acc-c"),
            ]
        )
        let trPlan = try KMRelayTransactionUpdatePlanner.plan(
            envelope: inLegUpdate,
            accounts: accounts,
            categories: categories,
            existingTransactions: [outLeg, inLeg],
            now: now,
            requireOptimisticLock: false
        ).get()
        #expect(trPlan.after.amountYen == 15_000)
        #expect(trPlan.peerAfter?.amountYen == -15_000)
        #expect(trPlan.after.transferAccountId == "acc-c")
        #expect(trPlan.peerAfter?.accountId == "acc-c")

        // 2) 振替に対する自己振替・categoryId指定は拒否
        let selfTransferEnv = KMRelayCommandEnvelope(
            commandId: "cmd-tr-self",
            issuedAt: "2026-04-12T08:00:00Z",
            origin: "mcp",
            type: "transaction.update",
            payload: ["id": .string("tr-out"), "transferAccountId": .string("acc-a")]
        )
        if case .failure(let err) = KMRelayTransactionUpdatePlanner.plan(
            envelope: selfTransferEnv,
            accounts: accounts,
            categories: categories,
            existingTransactions: [outLeg, inLeg],
            now: now,
            requireOptimisticLock: false
        ) {
            #expect(err.code == .INVALID_ARGUMENT)
        } else {
            Issue.record("自己振替は拒否されるべき")
        }

        let transferCatEnv = KMRelayCommandEnvelope(
            commandId: "cmd-tr-cat",
            issuedAt: "2026-04-12T08:00:00Z",
            origin: "mcp",
            type: "transaction.update",
            payload: ["id": .string("tr-out"), "categoryId": .string("cat-food")]
        )
        if case .failure(let err) = KMRelayTransactionUpdatePlanner.plan(
            envelope: transferCatEnv,
            accounts: accounts,
            categories: categories,
            existingTransactions: [outLeg, inLeg],
            now: now,
            requireOptimisticLock: false
        ) {
            #expect(err.code == .INVALID_ARGUMENT)
        } else {
            Issue.record("振替への categoryId 指定は拒否されるべき")
        }

        // 3) 分割取引の amountYen 単独変更（合計不整合）や splits: null 暗黙削除を拒否
        let splitTx = KMTransaction(
            id: "tx-split",
            date: try KMDate("2026-04-10"),
            amountYen: -2_000,
            kind: .expense,
            accountId: "acc-a",
            isSplit: true,
            splits: [
                KMTransactionSplit(id: "sp-1", categoryId: "cat-food", amountYen: 1_200, memo: "食材"),
                KMTransactionSplit(id: "sp-2", categoryId: "cat-daily", amountYen: 800, memo: "洗剤"),
            ],
            updatedAt: now
        )
        let mismatchAmtEnv = KMRelayCommandEnvelope(
            commandId: "cmd-sp-amt",
            issuedAt: "2026-04-12T08:00:00Z",
            origin: "mcp",
            type: "transaction.update",
            payload: ["id": .string("tx-split"), "amountYen": .int(2_500)]
        )
        if case .failure(let err) = KMRelayTransactionUpdatePlanner.plan(
            envelope: mismatchAmtEnv,
            accounts: accounts,
            categories: categories,
            existingTransactions: [splitTx],
            now: now,
            requireOptimisticLock: false
        ) {
            #expect(err.code == .INVALID_ARGUMENT)
        } else {
            Issue.record("分割取引の合計不整合更新は拒否されるべき")
        }

        let wipeSplitsEnv = KMRelayCommandEnvelope(
            commandId: "cmd-sp-null",
            issuedAt: "2026-04-12T08:00:00Z",
            origin: "mcp",
            type: "transaction.update",
            payload: ["id": .string("tx-split"), "splits": .null]
        )
        if case .failure(let err) = KMRelayTransactionUpdatePlanner.plan(
            envelope: wipeSplitsEnv,
            accounts: accounts,
            categories: categories,
            existingTransactions: [splitTx],
            now: now,
            requireOptimisticLock: false
        ) {
            #expect(err.code == .INVALID_ARGUMENT)
        } else {
            Issue.record("分割取引の splits: null 暗黙削除は拒否されるべき")
        }
    }

    @Test("Blocker 6: TransactionUpdatePlanner allows CLI/manual/transfer importedIds and locks receipt/system importedIds")
    func transactionUpdatePlannerImportedIdNamespaceLock() throws {
        let now = Date(timeIntervalSince1970: 1_797_120_000)
        let accounts = [
            KMAccount(id: "bank", name: "銀行", accountType: .bank, balanceYen: 100_000),
            KMAccount(id: "cash", name: "現金", accountType: .cash, balanceYen: 20_000),
        ]
        let categories = [
            KMCategory(id: "food", name: "食費"),
        ]

        // 1) Relay/CLI 作成の振替ペア (`kakeimatch:cli:...`) は金額更新を許可
        let cliOut = KMTransaction(
            id: "tr-out",
            date: try KMDate("2026-12-12"),
            amountYen: -5_000,
            kind: .transfer,
            payeeName: "現金 へ振替",
            accountId: "bank",
            importedId: "kakeimatch:cli:idem-tr-add:out",
            transferAccountId: "cash",
            transferId: "tr-in",
            updatedAt: now
        )
        let cliIn = KMTransaction(
            id: "tr-in",
            date: try KMDate("2026-12-12"),
            amountYen: 5_000,
            kind: .transfer,
            payeeName: "銀行 から振替",
            accountId: "cash",
            importedId: "kakeimatch:cli:idem-tr-add:in",
            transferAccountId: "bank",
            transferId: "tr-out",
            updatedAt: now
        )
        let cliUpdateEnv = KMRelayCommandEnvelope(
            commandId: "cmd-cli-tr-upd",
            issuedAt: "2026-12-12T00:01:00Z",
            origin: "mcp",
            type: "transaction.update",
            payload: ["id": .string("tr-in"), "amountYen": .int(7_500)]
        )
        let cliPlan = try KMRelayTransactionUpdatePlanner.plan(
            envelope: cliUpdateEnv,
            accounts: accounts,
            categories: categories,
            existingTransactions: [cliOut, cliIn],
            now: now,
            requireOptimisticLock: false
        ).get()
        #expect(cliPlan.after.amountYen == 7_500)
        #expect(cliPlan.peerAfter?.amountYen == -7_500)

        // 2) 手動入力 (`kakeimatch:manual:...`) も構造変更を許可
        let manualTx = KMTransaction(
            id: "tx-manual",
            date: try KMDate("2026-12-12"),
            amountYen: -1_000,
            kind: .expense,
            accountId: "cash",
            categoryId: "food",
            importedId: "kakeimatch:manual:11111111-1111-1111-1111-111111111111",
            updatedAt: now
        )
        let manualUpdateEnv = KMRelayCommandEnvelope(
            commandId: "cmd-manual-upd",
            issuedAt: "2026-12-12T00:01:00Z",
            origin: "mcp",
            type: "transaction.update",
            payload: ["id": .string("tx-manual"), "amountYen": .int(1_500)]
        )
        let manualPlan = try KMRelayTransactionUpdatePlanner.plan(
            envelope: manualUpdateEnv,
            accounts: accounts,
            categories: categories,
            existingTransactions: [manualTx],
            now: now,
            requireOptimisticLock: false
        ).get()
        #expect(manualPlan.after.amountYen == -1_500)

        // 3) レシート・明細・給与・定期スケジュールは引き続き .CONFLICT で保護
        let protectedImportedIds = [
            "kakeimatch:receipt-abc",
            "kakeimatch:receipt:r-1",
            "kakeimatch:statement:s-1",
            "kakeimatch:payroll:11111111-1111-1111-1111-111111111111",
            "kakeimatch:schedule:sched-1:2026-12-12",
        ]
        for (idx, importedId) in protectedImportedIds.enumerated() {
            let tx = KMTransaction(
                id: "tx-prot-\(idx)",
                date: try KMDate("2026-12-12"),
                amountYen: -1_000,
                kind: .expense,
                accountId: "cash",
                categoryId: "food",
                importedId: importedId,
                updatedAt: now
            )
            let env = KMRelayCommandEnvelope(
                commandId: "cmd-prot-\(idx)",
                issuedAt: "2026-12-12T00:01:00Z",
                origin: "mcp",
                type: "transaction.update",
                payload: ["id": .string(tx.id), "amountYen": .int(2_000)]
            )
            if case .failure(let err) = KMRelayTransactionUpdatePlanner.plan(
                envelope: env,
                accounts: accounts,
                categories: categories,
                existingTransactions: [tx],
                now: now,
                requireOptimisticLock: false
            ) {
                #expect(err.code == .CONFLICT)
            } else {
                Issue.record("保護対象 importedId (\(importedId)) の金額変更は .CONFLICT で拒否されるべき")
            }
        }

        // 4) Relay/CLI 取引であっても reconciled == true なら .CONFLICT で保護
        let reconciledCliTx = KMTransaction(
            id: "tx-cli-rec",
            date: try KMDate("2026-12-12"),
            amountYen: -1_000,
            kind: .expense,
            accountId: "cash",
            categoryId: "food",
            importedId: "kakeimatch:cli:idem-rec",
            reconciled: true,
            updatedAt: now
        )
        let recEnv = KMRelayCommandEnvelope(
            commandId: "cmd-cli-rec",
            issuedAt: "2026-12-12T00:01:00Z",
            origin: "mcp",
            type: "transaction.update",
            payload: ["id": .string("tx-cli-rec"), "amountYen": .int(2_000)]
        )
        if case .failure(let err) = KMRelayTransactionUpdatePlanner.plan(
            envelope: recEnv,
            accounts: accounts,
            categories: categories,
            existingTransactions: [reconciledCliTx],
            now: now,
            requireOptimisticLock: false
        ) {
            #expect(err.code == .CONFLICT)
        } else {
            Issue.record("照合済み CLI 取引の金額変更は .CONFLICT で拒否されるべき")
        }
    }
}
