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
                "transactionId": .string("tx-exist"),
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
            payload: ["transactionId": .string("tx-exist")],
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
            payload: ["categoryId": .string("food"), "name": .string("食費・外食")],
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
}
