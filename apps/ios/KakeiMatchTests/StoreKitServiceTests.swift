import Foundation
import StoreKit
import StoreKitTest
import Synchronization
import Testing
@testable import KakeiMatch

private final class StoreKitTestBundleToken {}

private final class StoreKitAPIStub: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status = 200
        var body: String
        var contentType = "application/json; charset=utf-8"
    }

    struct State: Sendable {
        var handler: @Sendable (URLRequest) throws -> Reply = { _ in throw URLError(.notConnectedToInternet) }
        var requests: [URLRequest] = []
    }

    static let state = Mutex(State())

    static func reset(_ handler: @escaping @Sendable (URLRequest) throws -> Reply) {
        state.withLock { $0 = State(handler: handler) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private static func materializedRequest(_ request: URLRequest) throws -> URLRequest {
        guard request.httpBody == nil, let stream = request.httpBodyStream else { return request }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        var copy = request
        copy.httpBodyStream = nil
        copy.httpBody = data
        return copy
    }

    override func startLoading() {
        do {
            let captured = try Self.materializedRequest(request)
            let handler = Self.state.withLock { state in
                state.requests.append(captured)
                return state.handler
            }
            let reply = try handler(captured)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: reply.status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": reply.contentType]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class StoreKitTestCredentials: KMCloudCredentialStore, Sendable {
    let values = Mutex<[String: Data]>([:])
    func read(_ key: String) -> Data? { values.withLock { $0[key] } }
    func write(_ data: Data?, key: String) { values.withLock { $0[key] = data } }
}

private final class StoreKitFakeAppAttest: KMAppAttesting {
    let isSupported: Bool
    init(isSupported: Bool = true) { self.isSupported = isSupported }
    func generateKey() async throws -> String { Data(repeating: 0x33, count: 32).base64EncodedString() }
    func attest(keyID _: String, clientDataHash _: Data) async throws -> Data { Data("attest".utf8) }
    func assertion(keyID _: String, clientDataHash _: Data) async throws -> Data { Data("assert".utf8) }
}

private actor FakeStoreKitService: KMStoreKitServicing {
    let sandbox: Bool
    var products: [KMStoreKitProduct]
    var purchaseOutcome: KMStoreKitPurchaseOutcome
    var entitlements: [KMStoreKitVerifiedTransaction]

    private(set) var isSandboxChecked = false
    private(set) var fetchCount = 0
    private(set) var finishedTransactionIDs: [UInt64] = []
    private(set) var observerStarted = false
    private var updateHandler: (@Sendable (KMStoreKitVerifiedTransaction) async -> Void)?

    init(
        sandbox: Bool = true,
        products: [KMStoreKitProduct] = [
            KMStoreKitProduct(
                id: KMStoreKitConfiguration.proMonthlyProductID,
                displayName: "Pro プラン（月額）",
                description: "AI読み取りの月間上限を増やす月額プランです。",
                displayPrice: "¥480"
            )
        ],
        purchaseOutcome: KMStoreKitPurchaseOutcome = .purchased(
            KMStoreKitVerifiedTransaction(
                transactionID: 1001,
                productID: KMStoreKitConfiguration.proMonthlyProductID,
                jwsRepresentation: "header.payload.signature",
                isSandboxOrXcode: true
            )
        ),
        entitlements: [KMStoreKitVerifiedTransaction] = []
    ) {
        self.sandbox = sandbox
        self.products = products
        self.purchaseOutcome = purchaseOutcome
        self.entitlements = entitlements
    }

    func isSandboxEnvironment() async -> Bool {
        isSandboxChecked = true
        return sandbox
    }

    func fetchProducts() async throws -> [KMStoreKitProduct] {
        fetchCount += 1
        return products
    }

    func purchase(productID _: String) async throws -> KMStoreKitPurchaseOutcome {
        purchaseOutcome
    }

    func syncAndCollectEntitlements() async throws -> [KMStoreKitVerifiedTransaction] {
        entitlements
    }

    func currentEntitlements() async -> [KMStoreKitVerifiedTransaction] {
        entitlements
    }

    func finishTransaction(id: UInt64) async {
        finishedTransactionIDs.append(id)
    }

    func startObservingUpdates(onTransaction: @escaping @Sendable (KMStoreKitVerifiedTransaction) async -> Void) {
        observerStarted = true
        updateHandler = onTransaction
    }

    func stopObservingUpdates() {
        observerStarted = false
        updateHandler = nil
    }

    func emitObservedTransaction(_ transaction: KMStoreKitVerifiedTransaction) async {
        await updateHandler?(transaction)
    }
}

private actor UnsyncedResponseAuthService: KMNativeAuthService {
    nonisolated let appAttestSupported = true
    let response: KMStoreKitTransactionResponse

    init(response: KMStoreKitTransactionResponse) {
        self.response = response
    }

    func nativeConfiguration() async throws -> KMNativeConfiguration {
        .init(available: true, rpId: "preview.example.test", appAttestEnvironment: "development")
    }
    func signInWithPasskey() async throws {}
    func registerPasskey(context _: String, name _: String) async throws {}
    func addPasskey(name _: String) async throws {}
    func startGuest() async throws {}
    func accountUsage() async throws -> KMAIUsage { throw KMAPIError.nativeAuthenticationRequired }
    func guestUsage() async throws -> KMAIUsage {
        .init(plan: .guest, period: .day, month: nil, day: try KMDate("2026-10-14"),
              used: 2, limit: 5, remaining: 3, supportId: nil)
    }
    func issueAccountAIToken() async throws { throw KMAPIError.nativeAuthenticationRequired }
    func submitStoreKitTransaction(jws _: String) async throws -> KMStoreKitTransactionResponse {
        response
    }
}

private actor RecordingStoreKitAuthService: KMNativeAuthService {
    nonisolated let appAttestSupported = true
    private var queuedResults: [Result<KMStoreKitTransactionResponse, any Error>]
    private let fallbackResult: Result<KMStoreKitTransactionResponse, any Error>
    private(set) var submittedJWS: [String] = []

    init(
        results: [Result<KMStoreKitTransactionResponse, any Error>],
        fallback: Result<KMStoreKitTransactionResponse, any Error> = .success(
            KMStoreKitTransactionResponse(
                synced: true,
                status: .active,
                expiresAt: nil,
                productId: KMStoreKitConfiguration.proMonthlyProductID
            )
        )
    ) {
        self.queuedResults = results
        self.fallbackResult = fallback
    }

    func nativeConfiguration() async throws -> KMNativeConfiguration {
        .init(available: true, rpId: "preview.example.test", appAttestEnvironment: "development")
    }
    func signInWithPasskey() async throws {}
    func registerPasskey(context _: String, name _: String) async throws {}
    func addPasskey(name _: String) async throws {}
    func startGuest() async throws {}
    func accountUsage() async throws -> KMAIUsage { throw KMAPIError.nativeAuthenticationRequired }
    func guestUsage() async throws -> KMAIUsage {
        .init(plan: .guest, period: .day, month: nil, day: try KMDate("2026-10-14"),
              used: 2, limit: 5, remaining: 3, supportId: nil)
    }
    func issueAccountAIToken() async throws { throw KMAPIError.nativeAuthenticationRequired }
    func submitStoreKitTransaction(jws: String) async throws -> KMStoreKitTransactionResponse {
        submittedJWS.append(jws)
        let next = queuedResults.isEmpty ? fallbackResult : queuedResults.removeFirst()
        return try next.get()
    }
}

@Suite(.serialized)
struct StoreKitAPIClientTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_764_000_000)
    private static let validGuestToken = String(repeating: "g", count: 43)
    private static let validAccountToken = String(repeating: "a", count: 43)

    private func makeAPI(
        credentials: StoreKitTestCredentials = StoreKitTestCredentials(),
        appAttestSupported: Bool = true
    ) throws -> KMWorkerAPI {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [StoreKitAPIStub.self]
        let session = URLSession(configuration: sessionConfig)
        let config = try KMAPIConfiguration(baseURL: URL(string: "https://native.example.test")!)
        return KMWorkerAPI(
            configuration: config,
            session: session,
            credentials: credentials,
            appAttest: StoreKitFakeAppAttest(isSupported: appAttestSupported),
            now: { Self.fixedNow }
        )
    }

    private func seedSession(_ credentials: StoreKitTestCredentials, key: String, token: String) {
        let expiresAt = Int(Self.fixedNow.timeIntervalSince1970) + 3600
        let payload = Data(#"{"sessionToken":"\#(token)","expiresAt":\#(expiresAt)}"#.utf8)
        credentials.write(payload, key: key)
    }

    @Test func submitStoreKitTransactionPostsSignedTransactionInfoAndDecodesActiveResponse() async throws {
        let credentials = StoreKitTestCredentials()
        seedSession(credentials, key: "guest", token: Self.validGuestToken)
        let api = try makeAPI(credentials: credentials)
        StoreKitAPIStub.reset { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/api/native/storekit/transactions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Native \(Self.validGuestToken)")
            let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: String]
            #expect(body == ["signedTransactionInfo": "aaa.bbb.ccc"])
            return .init(body: #"{"synced":true,"status":"active","expiresAt":1767225600,"productId":"jp.kakeimatch.pro.monthly"}"#)
        }

        let response = try await api.submitStoreKitTransaction(jws: "aaa.bbb.ccc")
        #expect(response == KMStoreKitTransactionResponse(
            synced: true,
            status: .active,
            expiresAt: 1_767_225_600,
            productId: KMStoreKitConfiguration.proMonthlyProductID
        ))
    }

    @Test(arguments: [
        ("stale_owner_transfer", KMStoreKitTransactionResponse.SkipReason.staleOwnerTransfer),
        ("owner_change_rate_limited", KMStoreKitTransactionResponse.SkipReason.ownerChangeRateLimited),
        ("stale_transaction", KMStoreKitTransactionResponse.SkipReason.staleTransaction),
    ])
    func submitStoreKitTransactionDecodesSkipReasons(rawReason: String, expected: KMStoreKitTransactionResponse.SkipReason) async throws {
        let credentials = StoreKitTestCredentials()
        seedSession(credentials, key: "guest", token: Self.validGuestToken)
        let api = try makeAPI(credentials: credentials)
        StoreKitAPIStub.reset { _ in
            .init(body: #"{"synced":false,"reason":"\#(rawReason)"}"#)
        }

        let response = try await api.submitStoreKitTransaction(jws: "aaa.bbb.ccc")
        #expect(response == KMStoreKitTransactionResponse(synced: false, reason: expected))
    }

    @Test func submitStoreKitTransactionRejectsInconsistentSyncedTrueWithReason() async throws {
        let credentials = StoreKitTestCredentials()
        seedSession(credentials, key: "guest", token: Self.validGuestToken)
        let api = try makeAPI(credentials: credentials)
        StoreKitAPIStub.reset { _ in
            .init(body: #"{"synced":true,"reason":"stale_transaction"}"#)
        }

        await #expect(throws: KMAPIError.invalidResponse) {
            _ = try await api.submitStoreKitTransaction(jws: "aaa.bbb.ccc")
        }
    }

    @Test(arguments: [
        (403, "invalid_jws", KMAPIError.storeKitInvalidJWS),
        (403, "environment_not_allowed", KMAPIError.storeKitEnvironmentNotAllowed),
        (403, "unsupported_ownership_type", KMAPIError.storeKitUnsupportedOwnershipType),
        (422, "unknown_product", KMAPIError.storeKitUnknownProduct),
        (503, "not_configured", KMAPIError.notConfigured),
    ])
    func submitStoreKitTransactionMapsWorkerErrorCodes(status: Int, code: String, expected: KMAPIError) async throws {
        let credentials = StoreKitTestCredentials()
        seedSession(credentials, key: "guest", token: Self.validGuestToken)
        let api = try makeAPI(credentials: credentials)
        StoreKitAPIStub.reset { _ in
            .init(status: status, body: #"{"error":"\#(code)"}"#)
        }

        await #expect(throws: expected) {
            _ = try await api.submitStoreKitTransaction(jws: "aaa.bbb.ccc")
        }
    }

    @Test func submitStoreKitTransactionRejectsEmptyAndOversizedJWSWithoutNetworkCall() async throws {
        let credentials = StoreKitTestCredentials()
        seedSession(credentials, key: "guest", token: Self.validGuestToken)
        let api = try makeAPI(credentials: credentials)
        StoreKitAPIStub.reset { _ in
            Issue.record("Network request should not be sent for invalid JWS")
            return .init(status: 500, body: #"{"error":"unexpected"}"#)
        }

        await #expect(throws: KMAPIError.invalidRequest) {
            _ = try await api.submitStoreKitTransaction(jws: "   ")
        }
        let oversized = String(repeating: "x", count: 48 * 1024 + 1)
        await #expect(throws: KMAPIError.invalidRequest) {
            _ = try await api.submitStoreKitTransaction(jws: oversized)
        }
    }

    @Test func submitStoreKitTransactionRequiresSessionAndFallsBackFromExpiredAccountToGuest() async throws {
        let emptyCredentials = StoreKitTestCredentials()
        let unauthenticatedAPI = try makeAPI(credentials: emptyCredentials)
        await #expect(throws: KMAPIError.nativeAuthenticationRequired) {
            _ = try await unauthenticatedAPI.submitStoreKitTransaction(jws: "aaa.bbb.ccc")
        }

        let credentials = StoreKitTestCredentials()
        seedSession(credentials, key: "session", token: Self.validAccountToken)
        seedSession(credentials, key: "guest", token: Self.validGuestToken)
        let api = try makeAPI(credentials: credentials)
        StoreKitAPIStub.reset { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Native \(Self.validAccountToken)" {
                return .init(status: 401, body: #"{"error":"unauthorized"}"#)
            }
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Native \(Self.validGuestToken)")
            return .init(body: #"{"synced":true,"status":"active","expiresAt":null,"productId":"jp.kakeimatch.pro.monthly"}"#)
        }

        let response = try await api.submitStoreKitTransaction(jws: "aaa.bbb.ccc")
        #expect(response.synced == true)
        #expect(credentials.read("session") == nil)
    }
}

@MainActor
@Suite
struct StoreKitNativeAuthModelTests {
    @Test func featureFlagOffNeverShowsSectionOrTouchesStoreKit() async {
        let storeKit = FakeStoreKitService(sandbox: true)
        let model = KMNativeAuthModel(
            service: KMFakeNativeAuthService(initial: .guest),
            storeKit: storeKit,
            storeKitSandboxFlagEnabled: false
        )

        await model.loadStoreKitSandboxIfNeeded()

        #expect(model.showStoreKitSandboxSection == false)
        #expect(await storeKit.isSandboxChecked == false)
        #expect(await storeKit.fetchCount == 0)
        #expect(await storeKit.observerStarted == false)
    }

    @Test func featureFlagOnStillHidesSectionOutsideSandboxEnvironment() async {
        let storeKit = FakeStoreKitService(sandbox: false)
        let model = KMNativeAuthModel(
            service: KMFakeNativeAuthService(initial: .guest),
            storeKit: storeKit,
            storeKitSandboxFlagEnabled: true
        )

        await model.loadStoreKitSandboxIfNeeded()

        #expect(model.showStoreKitSandboxSection == false)
        #expect(await storeKit.isSandboxChecked == true)
        #expect(await storeKit.fetchCount == 0)
    }

    @Test func purchaseSubmitsJWSFinishesTransactionAndRefreshesUsage() async {
        let apiService = KMFakeNativeAuthService(initial: .guest)
        let storeKit = FakeStoreKitService(sandbox: true)
        let model = KMNativeAuthModel(
            service: apiService,
            storeKit: storeKit,
            storeKitSandboxFlagEnabled: true
        )

        await model.loadStoreKitSandboxIfNeeded()
        #expect(model.showStoreKitSandboxSection == true)
        #expect(model.storeKitProducts.map(\.id) == [KMStoreKitConfiguration.proMonthlyProductID])

        await model.purchaseStoreKitProduct(id: KMStoreKitConfiguration.proMonthlyProductID)

        #expect(await apiService.submittedStoreKitJWS == ["header.payload.signature"])
        #expect(await storeKit.finishedTransactionIDs == [1001])
        #expect(model.hasLoaded == true)
        #expect(model.storeKitErrorMessage == nil)
        #expect(model.storeKitStatusMessage != nil)
    }

    @Test func restoreSubmitsCurrentEntitlementsAndStartsGuestIfUnauthenticated() async {
        let apiService = KMFakeNativeAuthService(initial: .signedOut)
        let tx = KMStoreKitVerifiedTransaction(
            transactionID: 2002,
            productID: KMStoreKitConfiguration.proMonthlyProductID,
            jwsRepresentation: "restored.jws.token",
            isSandboxOrXcode: true
        )
        let storeKit = FakeStoreKitService(sandbox: true, entitlements: [tx])
        let model = KMNativeAuthModel(
            service: apiService,
            storeKit: storeKit,
            storeKitSandboxFlagEnabled: true
        )

        await model.loadStoreKitSandboxIfNeeded()
        await model.restoreStoreKitPurchases()

        #expect(await apiService.submittedStoreKitJWS == ["restored.jws.token"])
        #expect(await storeKit.finishedTransactionIDs == [2002])
        #expect(model.hasLoaded == true)
        #expect(model.storeKitErrorMessage == nil)
    }

    @Test func unsyncedResponseWithoutReasonShowsNeutralStatusInsteadOfSuccess() async {
        let unsyncedWithoutReason = KMStoreKitTransactionResponse(
            synced: false,
            status: .active,
            expiresAt: nil,
            productId: KMStoreKitConfiguration.proMonthlyProductID,
            reason: nil
        )
        let purchaseStoreKit = FakeStoreKitService(sandbox: true)
        let purchaseModel = KMNativeAuthModel(
            service: UnsyncedResponseAuthService(response: unsyncedWithoutReason),
            storeKit: purchaseStoreKit,
            storeKitSandboxFlagEnabled: true
        )
        await purchaseModel.loadStoreKitSandboxIfNeeded()
        await purchaseModel.purchaseStoreKitProduct(id: KMStoreKitConfiguration.proMonthlyProductID)

        #expect(purchaseModel.storeKitErrorMessage == nil)
        #expect(purchaseModel.storeKitStatusMessage == "取引はまだ反映されていません。時間をおいて再度お試しください。")
        #expect(purchaseModel.storeKitStatusMessage != "購入を確認し、利用状況を更新しました。")

        let restoredTx = KMStoreKitVerifiedTransaction(
            transactionID: 3003,
            productID: KMStoreKitConfiguration.proMonthlyProductID,
            jwsRepresentation: "unsynced.restore.jws",
            isSandboxOrXcode: true
        )
        let restoreStoreKit = FakeStoreKitService(sandbox: true, entitlements: [restoredTx])
        let restoreModel = KMNativeAuthModel(
            service: UnsyncedResponseAuthService(response: unsyncedWithoutReason),
            storeKit: restoreStoreKit,
            storeKitSandboxFlagEnabled: true
        )
        await restoreModel.loadStoreKitSandboxIfNeeded()
        await restoreModel.restoreStoreKitPurchases()

        #expect(restoreModel.storeKitErrorMessage == nil)
        #expect(restoreModel.storeKitStatusMessage == "取引はまだ反映されていません。時間をおいて再度お試しください。")
        #expect(restoreModel.storeKitStatusMessage != "購入を復元し、利用状況を更新しました。")

        let staleResponse = KMStoreKitTransactionResponse(synced: false, reason: .staleTransaction)
        let staleStoreKit = FakeStoreKitService(sandbox: true)
        let staleModel = KMNativeAuthModel(
            service: UnsyncedResponseAuthService(response: staleResponse),
            storeKit: staleStoreKit,
            storeKitSandboxFlagEnabled: true
        )
        await staleModel.loadStoreKitSandboxIfNeeded()
        await staleModel.purchaseStoreKitProduct(id: KMStoreKitConfiguration.proMonthlyProductID)
        #expect(staleModel.storeKitStatusMessage == "より新しい取引が既に反映されています。")
    }

    @Test(arguments: [
        KMStoreKitTransactionResponse(synced: false, status: .active, expiresAt: nil, productId: KMStoreKitConfiguration.proMonthlyProductID, reason: nil),
        KMStoreKitTransactionResponse(synced: false, reason: .ownerChangeRateLimited),
        KMStoreKitTransactionResponse(synced: false, reason: .staleOwnerTransfer),
        KMStoreKitTransactionResponse(synced: false, reason: .staleTransaction),
    ])
    func unsyncedResponseDoesNotFinishTransactionOnPurchaseRestoreOrObservedUpdate(
        response: KMStoreKitTransactionResponse
    ) async {
        let purchaseStoreKit = FakeStoreKitService(sandbox: true)
        let purchaseModel = KMNativeAuthModel(
            service: UnsyncedResponseAuthService(response: response),
            storeKit: purchaseStoreKit,
            storeKitSandboxFlagEnabled: true
        )
        await purchaseModel.loadStoreKitSandboxIfNeeded()
        await purchaseModel.purchaseStoreKitProduct(id: KMStoreKitConfiguration.proMonthlyProductID)
        #expect(await purchaseStoreKit.finishedTransactionIDs.isEmpty)

        let restoredTx = KMStoreKitVerifiedTransaction(
            transactionID: 3003,
            productID: KMStoreKitConfiguration.proMonthlyProductID,
            jwsRepresentation: "unsynced.restore.jws",
            isSandboxOrXcode: true
        )
        let restoreStoreKit = FakeStoreKitService(sandbox: true, entitlements: [restoredTx])
        let restoreModel = KMNativeAuthModel(
            service: UnsyncedResponseAuthService(response: response),
            storeKit: restoreStoreKit,
            storeKitSandboxFlagEnabled: true
        )
        await restoreModel.loadStoreKitSandboxIfNeeded()
        await restoreModel.restoreStoreKitPurchases()
        #expect(await restoreStoreKit.finishedTransactionIDs.isEmpty)

        let observedTx = KMStoreKitVerifiedTransaction(
            transactionID: 4004,
            productID: KMStoreKitConfiguration.proMonthlyProductID,
            jwsRepresentation: "unsynced.observed.jws",
            isSandboxOrXcode: true
        )
        let observedStoreKit = FakeStoreKitService(sandbox: true)
        let observedModel = KMNativeAuthModel(
            service: UnsyncedResponseAuthService(response: response),
            storeKit: observedStoreKit,
            storeKitSandboxFlagEnabled: true
        )
        await observedModel.loadStoreKitSandboxIfNeeded()
        await observedStoreKit.emitObservedTransaction(observedTx)
        #expect(await observedStoreKit.finishedTransactionIDs.isEmpty)
    }

    enum RetryableFirstLaunchOutcome: Sendable {
        case networkError
        case apiError
        case unsyncedWithoutReason
        case staleOwnerTransfer
        case ownerChangeRateLimited

        var firstResult: Result<KMStoreKitTransactionResponse, any Error> {
            switch self {
            case .networkError:
                return .failure(URLError(.notConnectedToInternet))
            case .apiError:
                return .failure(KMAPIError.invalidResponse)
            case .unsyncedWithoutReason:
                return .success(
                    KMStoreKitTransactionResponse(
                        synced: false,
                        status: .active,
                        expiresAt: nil,
                        productId: KMStoreKitConfiguration.proMonthlyProductID,
                        reason: nil
                    )
                )
            case .staleOwnerTransfer:
                return .success(KMStoreKitTransactionResponse(synced: false, reason: .staleOwnerTransfer))
            case .ownerChangeRateLimited:
                return .success(KMStoreKitTransactionResponse(synced: false, reason: .ownerChangeRateLimited))
            }
        }
    }

    @Test func permanentlySkippedObservedTransactionIsNotResubmittedAcrossRestarts() async throws {
        let suiteName = "KMStoreKitSkippedObserved-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let staleTx = KMStoreKitVerifiedTransaction(
            transactionID: 5001,
            productID: KMStoreKitConfiguration.proMonthlyProductID,
            jwsRepresentation: "stale.observed.jws",
            isSandboxOrXcode: true
        )
        let firstService = RecordingStoreKitAuthService(results: [
            .success(KMStoreKitTransactionResponse(synced: false, reason: .staleTransaction))
        ])
        let firstStoreKit = FakeStoreKitService(sandbox: true)
        let firstModel = KMNativeAuthModel(
            service: firstService,
            storeKit: firstStoreKit,
            storeKitSandboxFlagEnabled: true,
            skippedTransactionStore: KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        )
        await firstModel.loadStoreKitSandboxIfNeeded()
        await firstStoreKit.emitObservedTransaction(staleTx)

        #expect(await firstService.submittedJWS == ["stale.observed.jws"])
        #expect(await firstStoreKit.finishedTransactionIDs.isEmpty)

        // Simulate next app launch with a fresh model and store backed by the same UserDefaults.
        let secondService = RecordingStoreKitAuthService(results: [
            .success(KMStoreKitTransactionResponse(synced: false, reason: .staleTransaction))
        ])
        let secondStoreKit = FakeStoreKitService(sandbox: true)
        let secondModel = KMNativeAuthModel(
            service: secondService,
            storeKit: secondStoreKit,
            storeKitSandboxFlagEnabled: true,
            skippedTransactionStore: KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        )
        await secondModel.loadStoreKitSandboxIfNeeded()
        await secondStoreKit.emitObservedTransaction(staleTx)

        #expect(await secondService.submittedJWS.isEmpty)
        #expect(await secondStoreKit.finishedTransactionIDs.isEmpty)
        #expect(secondModel.storeKitStatusMessage == nil)
        #expect(secondModel.storeKitErrorMessage == nil)
    }

    @Test func permanentlySkippedPurchaseTransactionIsNotResubmittedOnNextLaunch() async throws {
        let suiteName = "KMStoreKitSkippedPurchase-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let staleTx = KMStoreKitVerifiedTransaction(
            transactionID: 5002,
            productID: KMStoreKitConfiguration.proMonthlyProductID,
            jwsRepresentation: "stale.purchase.jws",
            isSandboxOrXcode: true
        )
        let firstService = RecordingStoreKitAuthService(results: [
            .success(KMStoreKitTransactionResponse(synced: false, reason: .staleTransaction))
        ])
        let firstStoreKit = FakeStoreKitService(sandbox: true, purchaseOutcome: .purchased(staleTx))
        let firstModel = KMNativeAuthModel(
            service: firstService,
            storeKit: firstStoreKit,
            storeKitSandboxFlagEnabled: true,
            skippedTransactionStore: KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        )
        await firstModel.loadStoreKitSandboxIfNeeded()
        await firstModel.purchaseStoreKitProduct(id: KMStoreKitConfiguration.proMonthlyProductID)

        #expect(await firstService.submittedJWS == ["stale.purchase.jws"])
        #expect(await firstStoreKit.finishedTransactionIDs.isEmpty)

        let secondService = RecordingStoreKitAuthService(results: [])
        let secondStoreKit = FakeStoreKitService(sandbox: true)
        let secondModel = KMNativeAuthModel(
            service: secondService,
            storeKit: secondStoreKit,
            storeKitSandboxFlagEnabled: true,
            skippedTransactionStore: KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        )
        await secondModel.loadStoreKitSandboxIfNeeded()
        await secondStoreKit.emitObservedTransaction(staleTx)

        #expect(await secondService.submittedJWS.isEmpty)
        #expect(await secondStoreKit.finishedTransactionIDs.isEmpty)
    }

    @Test(arguments: [
        RetryableFirstLaunchOutcome.networkError,
        RetryableFirstLaunchOutcome.apiError,
        RetryableFirstLaunchOutcome.unsyncedWithoutReason,
        RetryableFirstLaunchOutcome.staleOwnerTransfer,
        RetryableFirstLaunchOutcome.ownerChangeRateLimited,
    ])
    func temporaryFailureAndNonPermanentSkipsAreRetriedOnNextLaunch(
        outcome: RetryableFirstLaunchOutcome
    ) async throws {
        let suiteName = "KMStoreKitRetryable-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tx = KMStoreKitVerifiedTransaction(
            transactionID: 5101,
            productID: KMStoreKitConfiguration.proMonthlyProductID,
            jwsRepresentation: "retryable.observed.jws",
            isSandboxOrXcode: true
        )
        let firstService = RecordingStoreKitAuthService(results: [outcome.firstResult])
        let firstStoreKit = FakeStoreKitService(sandbox: true)
        let firstModel = KMNativeAuthModel(
            service: firstService,
            storeKit: firstStoreKit,
            storeKitSandboxFlagEnabled: true,
            skippedTransactionStore: KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        )
        await firstModel.loadStoreKitSandboxIfNeeded()
        await firstStoreKit.emitObservedTransaction(tx)

        #expect(await firstService.submittedJWS == ["retryable.observed.jws"])
        #expect(await firstStoreKit.finishedTransactionIDs.isEmpty)

        let secondService = RecordingStoreKitAuthService(results: [
            .success(
                KMStoreKitTransactionResponse(
                    synced: true,
                    status: .active,
                    expiresAt: nil,
                    productId: KMStoreKitConfiguration.proMonthlyProductID
                )
            )
        ])
        let secondStoreKit = FakeStoreKitService(sandbox: true)
        let secondModel = KMNativeAuthModel(
            service: secondService,
            storeKit: secondStoreKit,
            storeKitSandboxFlagEnabled: true,
            skippedTransactionStore: KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        )
        await secondModel.loadStoreKitSandboxIfNeeded()
        await secondStoreKit.emitObservedTransaction(tx)

        #expect(await secondService.submittedJWS == ["retryable.observed.jws"])
        #expect(await secondStoreKit.finishedTransactionIDs == [5101])
    }

    @Test func explicitRestoreStillSubmitsPermanentlySkippedTransactionAndClearsRecordWhenSynced() async throws {
        let suiteName = "KMStoreKitExplicitRestore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tx = KMStoreKitVerifiedTransaction(
            transactionID: 5201,
            productID: KMStoreKitConfiguration.proMonthlyProductID,
            jwsRepresentation: "restore.recovery.jws",
            isSandboxOrXcode: true
        )
        let store = KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        store.record(transactionID: tx.transactionID)

        let restoreService = RecordingStoreKitAuthService(results: [
            .success(
                KMStoreKitTransactionResponse(
                    synced: true,
                    status: .active,
                    expiresAt: nil,
                    productId: KMStoreKitConfiguration.proMonthlyProductID
                )
            )
        ])
        let restoreStoreKit = FakeStoreKitService(sandbox: true, entitlements: [tx])
        let model = KMNativeAuthModel(
            service: restoreService,
            storeKit: restoreStoreKit,
            storeKitSandboxFlagEnabled: true,
            skippedTransactionStore: store
        )
        await model.loadStoreKitSandboxIfNeeded()
        await model.restoreStoreKitPurchases()

        #expect(await restoreService.submittedJWS == ["restore.recovery.jws"])
        #expect(await restoreStoreKit.finishedTransactionIDs == [5201])
        #expect(store.contains(transactionID: 5201) == false)
    }

    @Test func permanentlySkippedTransactionDoesNotBlockOtherTransactionIDs() async throws {
        let suiteName = "KMStoreKitOtherTx-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        store.record(transactionID: 5301)

        let otherTx = KMStoreKitVerifiedTransaction(
            transactionID: 5302,
            productID: KMStoreKitConfiguration.proMonthlyProductID,
            jwsRepresentation: "other.tx.jws",
            isSandboxOrXcode: true
        )
        let service = RecordingStoreKitAuthService(results: [
            .success(
                KMStoreKitTransactionResponse(
                    synced: true,
                    status: .active,
                    expiresAt: nil,
                    productId: KMStoreKitConfiguration.proMonthlyProductID
                )
            )
        ])
        let storeKit = FakeStoreKitService(sandbox: true)
        let model = KMNativeAuthModel(
            service: service,
            storeKit: storeKit,
            storeKitSandboxFlagEnabled: true,
            skippedTransactionStore: store
        )
        await model.loadStoreKitSandboxIfNeeded()
        await storeKit.emitObservedTransaction(otherTx)

        #expect(await service.submittedJWS == ["other.tx.jws"])
        #expect(await storeKit.finishedTransactionIDs == [5302])
    }

    @Test func concurrentObservedUpdateAndPurchaseShareSingleSubmission() async throws {
        let tx = KMStoreKitVerifiedTransaction(
            transactionID: 6001,
            productID: KMStoreKitConfiguration.proMonthlyProductID,
            jwsRepresentation: "concurrent.tx.jws",
            isSandboxOrXcode: true
        )
        let service = GatedStoreKitAuthService()
        let storeKit = FakeStoreKitService(sandbox: true, purchaseOutcome: .purchased(tx))
        let model = KMNativeAuthModel(
            service: service,
            storeKit: storeKit,
            storeKitSandboxFlagEnabled: true
        )
        await model.loadStoreKitSandboxIfNeeded()

        let observedTask = Task { await storeKit.emitObservedTransaction(tx) }
        await service.waitForSubmitEntry()

        // Both a duplicate update and an explicit purchase for the same transaction ID must join/skip instead of resubmitting.
        let duplicateObservedTask = Task { await storeKit.emitObservedTransaction(tx) }
        let purchaseTask = Task { @MainActor in
            await model.purchaseStoreKitProduct(id: KMStoreKitConfiguration.proMonthlyProductID)
        }
        await duplicateObservedTask.value
        for _ in 0..<10 { await Task.yield() }

        await service.releaseSubmit()
        await observedTask.value
        await purchaseTask.value

        #expect(await service.submittedJWS == ["concurrent.tx.jws"])
        #expect(await storeKit.finishedTransactionIDs == [6001])
        #expect(model.storeKitErrorMessage == nil)
    }

    @Test func stopObservingStoreKitUpdatesStopsObserverAndAllowsRestart() async throws {
        let storeKit = FakeStoreKitService(sandbox: true)
        let model = KMNativeAuthModel(
            service: RecordingStoreKitAuthService(results: []),
            storeKit: storeKit,
            storeKitSandboxFlagEnabled: true
        )

        await model.loadStoreKitSandboxIfNeeded()
        #expect(await storeKit.observerStarted == true)

        await model.stopObservingStoreKitUpdates()
        #expect(await storeKit.observerStarted == false)

        await model.loadStoreKitSandboxIfNeeded()
        #expect(await storeKit.observerStarted == true)
    }
}

private actor GatedStoreKitAuthService: KMNativeAuthService {
    nonisolated let appAttestSupported = true
    private(set) var submittedJWS: [String] = []
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var continuation: CheckedContinuation<Void, Never>?

    func waitForSubmitEntry() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func releaseSubmit() {
        continuation?.resume()
        continuation = nil
    }

    func nativeConfiguration() async throws -> KMNativeConfiguration {
        .init(available: true, rpId: "preview.example.test", appAttestEnvironment: "development")
    }
    func signInWithPasskey() async throws {}
    func registerPasskey(context _: String, name _: String) async throws {}
    func addPasskey(name _: String) async throws {}
    func startGuest() async throws {}
    func accountUsage() async throws -> KMAIUsage { throw KMAPIError.nativeAuthenticationRequired }
    func guestUsage() async throws -> KMAIUsage {
        .init(plan: .guest, period: .day, month: nil, day: try KMDate("2026-10-14"),
              used: 2, limit: 5, remaining: 3, supportId: nil)
    }
    func issueAccountAIToken() async throws { throw KMAPIError.nativeAuthenticationRequired }
    func submitStoreKitTransaction(jws: String) async throws -> KMStoreKitTransactionResponse {
        submittedJWS.append(jws)
        entered = true
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        await withCheckedContinuation { continuation = $0 }
        return KMStoreKitTransactionResponse(
            synced: true,
            status: .active,
            expiresAt: nil,
            productId: KMStoreKitConfiguration.proMonthlyProductID
        )
    }
}

@Suite
struct StoreKitSkippedTransactionStoreTests {
    @Test func persistsAcrossInstancesDeduplicatesAndRemoves() throws {
        let suiteName = "KMStoreKitStorePersist-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let writer = KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        writer.record(transactionID: 7001)
        writer.record(transactionID: 7001)
        writer.record(transactionID: UInt64.max)

        let reader = KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        #expect(reader.contains(transactionID: 7001) == true)
        #expect(reader.contains(transactionID: UInt64.max) == true)
        #expect(reader.contains(transactionID: 7002) == false)
        #expect(defaults.stringArray(forKey: KMUserDefaultsStoreKitSkippedTransactionStore.defaultsKey)?.count == 2)

        reader.remove(transactionID: 7001)
        let afterRemove = KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        #expect(afterRemove.contains(transactionID: 7001) == false)
        #expect(afterRemove.contains(transactionID: UInt64.max) == true)
    }

    @Test func evictsOldestEntriesWhenExceedingMaxEntries() throws {
        let suiteName = "KMStoreKitStoreEviction-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults, maxEntries: 3)
        store.record(transactionID: 1)
        store.record(transactionID: 2)
        store.record(transactionID: 3)
        // Re-recording 1 refreshes its recency so 2 becomes the oldest.
        store.record(transactionID: 1)
        store.record(transactionID: 4)

        let reloaded = KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults, maxEntries: 3)
        #expect(reloaded.contains(transactionID: 2) == false)
        #expect(reloaded.contains(transactionID: 1) == true)
        #expect(reloaded.contains(transactionID: 3) == true)
        #expect(reloaded.contains(transactionID: 4) == true)
    }

    @Test func recoversGracefullyFromCorruptedUserDefaultsValues() throws {
        let suiteName = "KMStoreKitStoreCorrupt-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let key = KMUserDefaultsStoreKitSkippedTransactionStore.defaultsKey
        defaults.set(42, forKey: key)
        let store = KMUserDefaultsStoreKitSkippedTransactionStore(defaults: defaults)
        #expect(store.contains(transactionID: 42) == false)

        defaults.set(["not-a-number", "7009"], forKey: key)
        #expect(store.contains(transactionID: 7009) == true)
        store.record(transactionID: 7010)
        #expect(store.contains(transactionID: 7009) == true)
        #expect(store.contains(transactionID: 7010) == true)
    }
}

@Suite(.serialized)
struct StoreKitLocalConfigurationTests {
    @Test func environmentGuardAllowsOnlySandboxAndXcode() {
        #expect(KMStoreKitEnvironmentGuard.isAllowed(.sandbox) == true)
        #expect(KMStoreKitEnvironmentGuard.isAllowed(.xcode) == true)
        #expect(KMStoreKitEnvironmentGuard.isAllowed(.production) == false)
    }

    @Test func localStoreKitSessionLoadsAndPurchasesProMonthlyProduct() async throws {
        let configURL = try #require(
            Bundle(for: StoreKitTestBundleToken.self)
                .url(forResource: "KakeiMatchSandbox", withExtension: "storekit")
        )
        let session = try SKTestSession(contentsOf: configURL)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()

        let service = KMStoreKitService()
        let products = try await service.fetchProducts()
        #expect(products.map(\.id) == [KMStoreKitConfiguration.proMonthlyProductID])

        let outcome = try await service.purchase(productID: KMStoreKitConfiguration.proMonthlyProductID)
        guard case .purchased(let transaction) = outcome else {
            Issue.record("Expected purchased outcome, got \(outcome)")
            return
        }
        #expect(transaction.productID == KMStoreKitConfiguration.proMonthlyProductID)
        #expect(!transaction.jwsRepresentation.isEmpty)
        #expect(transaction.isSandboxOrXcode == true)

        await service.finishTransaction(id: transaction.transactionID)

        let entitlements = await service.currentEntitlements()
        #expect(entitlements.contains(where: { $0.productID == KMStoreKitConfiguration.proMonthlyProductID }))
    }

    @Test func outOfScopeProductIsNotRetainedInPendingTransactions() async throws {
        let configURL = try #require(
            Bundle(for: StoreKitTestBundleToken.self)
                .url(forResource: "KakeiMatchSandbox", withExtension: "storekit")
        )
        let session = try SKTestSession(contentsOf: configURL)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()

        let purchasingService = KMStoreKitService()
        let outcome = try await purchasingService.purchase(productID: KMStoreKitConfiguration.proMonthlyProductID)
        guard case .purchased(let transaction) = outcome else {
            Issue.record("Expected purchased outcome, got \(outcome)")
            return
        }
        await purchasingService.finishTransaction(id: transaction.transactionID)

        let filteredService = KMStoreKitService(productIDs: ["jp.kakeimatch.unrelated.product"])
        let entitlements = await filteredService.currentEntitlements()
        #expect(entitlements.isEmpty)
        #expect(await filteredService.pendingTransactionCountForTesting == 0)
    }
}
