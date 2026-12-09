import CoreGraphics
import Foundation
import ImageIO
import Observation
import Synchronization
import Testing
@testable import KakeiMatch

/// The first AI use on the MoneyForward and payroll screens must go through the guest check like the receipt
/// screen does, and a failure must say why. Synthetic transport only; no real network.
private final class AIStubProtocol: URLProtocol, @unchecked Sendable {
    static let responses = Mutex<[String: (status: Int, body: String)]>([:])
    static let requests = Mutex<[URLRequest]>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.withLock { $0.append(request) }
        let path = request.url?.path ?? ""
        let reply: (status: Int, body: String)
        switch path {
        case "/api/native/challenge":
            reply = (200, #"{"challengeId":"00000000-0000-4000-8000-000000000008","challenge":""# + KMNativeCrypto.base64URL(Data(repeating: 6, count: 32)) + #"","expiresAt":1800000060}"#)
        case "/api/native/guest": reply = (201, #"{"sessionToken":""# + String(repeating: "S", count: 43) + #"","expiresAt":1800001000}"#)
        case "/api/native/ai/token": reply = (200, #"{"token":""# + String(repeating: "T", count: 43) + #"","expiresAt":1800000600}"#)
        case "/api/native/config": reply = (200, #"{"available":true,"rpId":"synthetic.example.test","appAttestEnvironment":"development"}"#)
        default: reply = Self.responses.withLock { $0[path] } ?? (200, "{}")
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    static func count(_ path: String) -> Int { requests.withLock { $0.filter { $0.url?.path == path }.count } }
}

private final class AICredentials: KMCloudCredentialStore, Sendable {
    private let values = Mutex<[String: Data]>([:])
    func read(_ key: String) -> Data? { values.withLock { $0[key] } }
    func write(_ data: Data?, key: String) { values.withLock { $0[key] = data } }
}

private struct AIAttest: KMAppAttesting {
    static let keyID = Data(repeating: 0xa5, count: 32).base64EncodedString()
    var isSupported: Bool { true }
    func generateKey() async throws -> String { Self.keyID }
    func attest(keyID: String, clientDataHash: Data) async throws -> Data { Data([0x01]) }
    func assertion(keyID: String, clientDataHash: Data) async throws -> Data { Data([0x02]) }
}

@MainActor
struct AIGuestStartModelTests {
    private func api(guest: Bool) throws -> KMWorkerAPI {
        AIStubProtocol.responses.withLock { $0 = [:] }
        AIStubProtocol.requests.withLock { $0 = [] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AIStubProtocol.self]
        let credentials = AICredentials()
        credentials.write(Data(AIAttest.keyID.utf8), key: "app-attest-key-id")
        credentials.write(Data([1]), key: "app-attest-registered")
        if guest {
            credentials.write(Data(("{\"sessionToken\":\"" + String(repeating: "a", count: 43) + "\",\"expiresAt\":1800000600}").utf8), key: "guest")
        }
        return KMWorkerAPI(configuration: try KMAPIConfiguration(baseURL: URL(string: "https://synthetic.example.test")!),
                           session: URLSession(configuration: configuration), credentials: credentials, appAttest: AIAttest(),
                           now: { Date(timeIntervalSince1970: 1_800_000_000) })
    }

    // MARK: MoneyForward

    private static let unresolvedCSV = "日付,内容,金額（円）,保有金融機関,大項目,中項目,メモ,振替,計算対象\n2026/10/01,合成,-100,口座,現金・カード,,,0,1\n"

    private func moneyForward(guest: Bool) async throws -> (KMMoneyForwardModel, String) {
        let model = KMMoneyForwardModel(api: try api(guest: guest))
        let repositories = try KMFixtureLoader.load(named: "receipt")
        await model.load(repositories)
        await model.loadCSV(data: Data(Self.unresolvedCSV.utf8), name: "synthetic.csv", repositories: repositories)
        let key = try #require(model.categoryGroups.first?.key)
        try #require(model.categoryTags[key] == "unresolved")
        return (model, key)
    }

    @Test func firstSuggestionWaitsForTheGuestCheckInsteadOfFailing() async throws {
        let (model, key) = try await moneyForward(guest: false)
        AIStubProtocol.responses.withLock { $0["/api/native/ai/category-suggestion"] = (200, #"{"categoryId":null}"#) }
        await model.suggestCategory(for: key)
        #expect(model.needsGuestStart)
        #expect(AIStubProtocol.count("/api/native/ai/category-suggestion") == 0)

        await model.confirmGuestStart()
        #expect(!model.needsGuestStart)
        #expect(AIStubProtocol.count("/api/native/ai/category-suggestion") == 1)
        #expect(model.suggestionText(for: key) != nil)
    }

    @Test func categorySuggestionContinuesWhenGuestDialogTaskIsCancelledOnDismiss() async throws {
        let (model, key) = try await moneyForward(guest: false)
        AIStubProtocol.responses.withLock { $0["/api/native/ai/category-suggestion"] = (200, #"{"categoryId":null}"#) }
        await model.suggestCategory(for: key)
        #expect(model.needsGuestStart)

        // Simulate SwiftUI cancelling KMGuestStartDialog's `.task` as soon as `needsGuestStart` flips to `false`.
        let dialogTask = Mutex<Task<Void, Never>?>(nil)
        withObservationTracking {
            _ = model.needsGuestStart
        } onChange: {
            dialogTask.withLock { $0 }?.cancel()
        }
        let task = Task { @MainActor in
            await model.confirmGuestStart()
        }
        dialogTask.withLock { $0 = task }
        await task.value

        #expect(!model.needsGuestStart)
        #expect(model.statusMessage == nil)
        #expect(AIStubProtocol.count("/api/native/ai/category-suggestion") == 1)
        #expect(model.suggestionText(for: key) != nil)
    }

    @Test func cancellingTheGuestCheckSendsNothing() async throws {
        let (model, key) = try await moneyForward(guest: false)
        await model.suggestCategory(for: key)
        model.cancelGuestStart()
        #expect(!model.needsGuestStart)
        #expect(AIStubProtocol.count("/api/native/ai/category-suggestion") == 0)
    }

    @Test func aRepeatedSuggestionReusesTheAnswerInsteadOfSpendingAnotherUse() async throws {
        let (model, key) = try await moneyForward(guest: true)
        AIStubProtocol.responses.withLock { $0["/api/native/ai/category-suggestion"] = (200, #"{"categoryId":null}"#) }
        await model.suggestCategory(for: key)
        await model.suggestCategory(for: key)
        #expect(AIStubProtocol.count("/api/native/ai/category-suggestion") == 1)
        #expect(model.suggestionText(for: key) != nil)
    }

    @Test func failuresAreReportedByCauseNotAsOneSentence() async throws {
        let (model, key) = try await moneyForward(guest: true)
        AIStubProtocol.responses.withLock { $0["/api/native/ai/category-suggestion"] = (429, #"{"error":"rate_limited"}"#) }
        await model.suggestCategory(for: key)
        #expect(model.statusMessage == KMAIFailureMessage.message(.rateLimited))
        AIStubProtocol.responses.withLock { $0["/api/native/ai/category-suggestion"] = (429, #"{"error":"ai_quota_exceeded"}"#) }
        await model.suggestCategory(for: key)
        #expect(model.statusMessage == KMAIFailureMessage.message(.quotaExceeded, isGuest: true))
        // A failure is not cached: the person can try again.
        #expect(model.suggestionText(for: key) == nil)
    }

    // MARK: Payroll

    private static let blankPayroll = #"{"extraction":{"documentKind":"pay_slip","employerName":null,"paymentDate":null,"payPeriod":null,"payType":"salary","grossPayYen":310000,"netPayYen":null,"deductions":{"incomeTaxYen":null,"residentTaxYen":null,"healthInsuranceYen":null,"pensionYen":null,"employmentInsuranceYen":null,"otherYen":null,"totalYen":62000},"allowances":[],"warnings":[]},"model":"synthetic-model","promptVersion":"payroll-v1"}"#

    private static func jpeg() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func payroll(guest: Bool) async throws -> KMPayrollModel {
        let model = KMPayrollModel(api: try api(guest: guest))
        await model.load(try KMFixtureLoader.load(named: "receipt"))
        model.selectImage(try Self.jpeg(), contentType: "image/jpeg")
        model.reviewed = true
        return model
    }

    @Test func firstPayrollReadingWaitsForTheGuestCheckAndKeepsThePhotoForIt() async throws {
        let model = try await payroll(guest: false)
        AIStubProtocol.responses.withLock { $0["/api/native/ai/payroll"] = (200, Self.blankPayroll) }
        await model.readImage()?.value
        #expect(model.needsGuestStart)
        #expect(model.error == nil)
        #expect(AIStubProtocol.count("/api/native/ai/payroll") == 0)

        await model.confirmGuestStart()
        #expect(!model.needsGuestStart)
        #expect(AIStubProtocol.count("/api/native/ai/payroll") == 1)
    }

    @Test func payrollReadingContinuesWhenGuestDialogTaskIsCancelledOnDismiss() async throws {
        let model = try await payroll(guest: false)
        AIStubProtocol.responses.withLock { $0["/api/native/ai/payroll"] = (200, Self.blankPayroll) }
        await model.readImage()?.value
        #expect(model.needsGuestStart)

        // Simulate SwiftUI cancelling KMGuestStartDialog's `.task` as soon as `needsGuestStart` flips to `false`.
        let dialogTask = Mutex<Task<Void, Never>?>(nil)
        withObservationTracking {
            _ = model.needsGuestStart
        } onChange: {
            dialogTask.withLock { $0 }?.cancel()
        }
        let task = Task { @MainActor in
            await model.confirmGuestStart()
        }
        dialogTask.withLock { $0 = task }
        await task.value

        #expect(!model.needsGuestStart)
        #expect(model.error == nil)
        #expect(AIStubProtocol.count("/api/native/ai/payroll") == 1)
        #expect(model.grossPay == "310000")
    }

    @Test func cancellingThePayrollGuestCheckDiscardsThePhoto() async throws {
        let model = try await payroll(guest: false)
        await model.readImage()?.value
        model.cancelGuestStart()
        #expect(!model.needsGuestStart)
        #expect(model.imageData == nil)
        #expect(AIStubProtocol.count("/api/native/ai/payroll") == 0)
    }

    @Test func unreadableFieldsStayBlankInsteadOfBeingFilledIn() async throws {
        let model = try await payroll(guest: true)
        AIStubProtocol.responses.withLock { $0["/api/native/ai/payroll"] = (200, Self.blankPayroll) }
        await model.readImage()?.value
        // docs/LOCAL_PAYROLL.md: no payment date from today, no net pay computed or defaulted to 0.
        #expect(model.paymentDate.isEmpty)
        #expect(model.netPay.isEmpty)
        #expect(model.grossPay == "310000")
        // Net pay is unreadable, so there is nothing to compare: no false mismatch warning.
        #expect(model.status?.contains("一致しません") != true)
    }

    @Test func payrollFailureNamesTheCause() async throws {
        let model = try await payroll(guest: true)
        AIStubProtocol.responses.withLock { $0["/api/native/ai/payroll"] = (429, #"{"error":"rate_limited"}"#) }
        await model.readImage()?.value
        #expect(model.error?.contains(KMAIFailureMessage.message(.rateLimited)) == true)
        #expect(model.error?.contains("写真は破棄しました") == true)
    }

    @Test func resetCancelsPendingCategorySuggestionAndDiscardsStaleResult() async throws {
        let gate = MoneyForwardAsyncGate()
        let attest = GatedAIAttest(assertionGate: gate)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MoneyForwardSuggestionStubProtocol.self]
        let credentials = AICredentials()
        credentials.write(Data(AIAttest.keyID.utf8), key: "app-attest-key-id")
        credentials.write(Data([1]), key: "app-attest-registered")
        credentials.write(Data(("{\"sessionToken\":\"" + String(repeating: "a", count: 43) + "\",\"expiresAt\":1800000600}").utf8), key: "guest")
        let gatedAPI = KMWorkerAPI(
            configuration: try KMAPIConfiguration(baseURL: URL(string: "https://synthetic.example.test")!),
            session: URLSession(configuration: configuration), credentials: credentials, appAttest: attest,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let model = KMMoneyForwardModel(api: gatedAPI)
        let repositories = try KMFixtureLoader.load(named: "receipt")
        await model.load(repositories)
        await model.loadCSV(data: Data(Self.unresolvedCSV.utf8), name: "synthetic.csv", repositories: repositories)
        let key = try #require(model.categoryGroups.first?.key)

        let task = try #require(model.startCategorySuggestion(for: key))
        await gate.waitForEntry()
        #expect(model.isBusy == true)

        model.reset()
        #expect(model.phase == .select)
        #expect(model.isBusy == false)

        await gate.release()
        await task.value

        #expect(model.suggestionText(for: key) == nil)
        #expect(model.statusMessage == nil)
        #expect(model.isBusy == false)
    }

    @Test func busyConfirmBlocksConcurrentImportAndNavigationActions() async throws {
        let fixture = try KMFixtureLoader.load(named: "receipt")
        let gatedStatements = GatedStatementRepository(base: fixture.statements)
        let repositories = KMRepositories(
            transactions: fixture.transactions, accounts: fixture.accounts, categories: fixture.categories,
            payees: fixture.payees, receipts: fixture.receipts, statements: gatedStatements,
            reconciliation: fixture.reconciliation, budgets: fixture.budgets, recurring: fixture.recurring,
            payroll: fixture.payroll, categoryLearning: fixture.categoryLearning, settings: fixture.settings,
            referenceDate: fixture.referenceDate, fixtureName: fixture.fixtureName
        )

        let model = KMMoneyForwardModel(api: try api(guest: true))
        await model.load(repositories)
        await model.loadCSV(data: Data(Self.unresolvedCSV.utf8), name: "synthetic.csv", repositories: repositories)
        let key = try #require(model.categoryGroups.first?.key)
        model.setCategoryTag("unclassified", for: key)
        await model.preview(repositories)
        try #require(model.phase == .preview)

        gatedStatements.armImportGate()
        let first = Task { @MainActor in await model.confirm(repositories) }
        await gatedStatements.waitForImportGateEntry()
        #expect(model.isBusy == true)

        // Concurrent operations while an import is in-flight must be ignored.
        await model.confirm(repositories)
        await model.preview(repositories)
        model.backToMapping()
        model.reset()
        #expect(model.phase == .preview)

        gatedStatements.releaseImportGate()
        await first.value

        #expect(model.phase == .result)
        #expect(model.isBusy == false)
        #expect(gatedStatements.importCallCount == 1)
    }
}

private final class MoneyForwardSuggestionStubProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        let body: String
        switch path {
        case "/api/native/challenge":
            body = #"{"challengeId":"00000000-0000-4000-8000-000000000008","challenge":""# + KMNativeCrypto.base64URL(Data(repeating: 6, count: 32)) + #"","expiresAt":1800000060}"#
        case "/api/native/ai/token":
            body = #"{"token":""# + String(repeating: "T", count: 43) + #"","expiresAt":1800000600}"#
        case "/api/native/config":
            body = #"{"available":true,"rpId":"synthetic.example.test","appAttestEnvironment":"development"}"#
        case "/api/native/ai/category-suggestion":
            body = #"{"categoryId":null}"#
        default:
            body = "{}"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private actor MoneyForwardAsyncGate {
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var continuation: CheckedContinuation<Void, Never>?

    func suspend() async {
        entered = true
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        await withCheckedContinuation { continuation = $0 }
    }

    func waitForEntry() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private struct GatedAIAttest: KMAppAttesting {
    let assertionGate: MoneyForwardAsyncGate
    var isSupported: Bool { true }
    func generateKey() async throws -> String { AIAttest.keyID }
    func attest(keyID: String, clientDataHash: Data) async throws -> Data { Data([0x01]) }
    func assertion(keyID: String, clientDataHash: Data) async throws -> Data {
        await assertionGate.suspend()
        return Data([0x02])
    }
}

@MainActor
private final class GatedStatementRepository: StatementRepository {
    private let base: any StatementRepository
    private var armed = false
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var gateContinuation: CheckedContinuation<Void, Never>?
    private(set) var importCallCount = 0

    init(base: any StatementRepository) { self.base = base }

    func armImportGate() {
        armed = true
        entered = false
    }

    func waitForImportGateEntry() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func releaseImportGate() {
        gateContinuation?.resume()
        gateContinuation = nil
    }

    func statementImports() async throws -> [KMLocalRecord<KMStatementImport>] { try await base.statementImports() }
    func statementTransactions() async throws -> [KMStatementTransaction] { try await base.statementTransactions() }
    func importStatement(data: Data, provider: KMStatementProvider, at timestamp: Date) async throws -> KMStatementImportResult {
        try await base.importStatement(data: data, provider: provider, at: timestamp)
    }
    func previewMoneyForward(rows: [KMMoneyForwardRow], mappings: KMMoneyForwardMappings, choices: [String: KMMoneyForwardRecordChoice], at timestamp: Date) async throws -> [KMMoneyForwardPreview] {
        try await base.previewMoneyForward(rows: rows, mappings: mappings, choices: choices, at: timestamp)
    }
    func importMoneyForward(id: String, rows: [KMMoneyForwardRow], mappings: KMMoneyForwardMappings, choices: [String: KMMoneyForwardRecordChoice], rememberMappings: Bool, at timestamp: Date) async throws -> KMMoneyForwardBatch {
        importCallCount += 1
        if armed {
            armed = false
            entered = true
            entryWaiters.forEach { $0.resume() }
            entryWaiters.removeAll()
            await withCheckedContinuation { gateContinuation = $0 }
        }
        return try await base.importMoneyForward(id: id, rows: rows, mappings: mappings, choices: choices, rememberMappings: rememberMappings, at: timestamp)
    }
    func moneyForwardHistory() async throws -> [KMMoneyForwardBatch] { try await base.moneyForwardHistory() }
    func moneyForwardRules() async throws -> KMMoneyForwardMappings { try await base.moneyForwardRules() }
    func undoMoneyForward(id: String, at timestamp: Date) async throws { try await base.undoMoneyForward(id: id, at: timestamp) }
}
