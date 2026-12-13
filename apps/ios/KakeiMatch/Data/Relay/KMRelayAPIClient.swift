import Foundation

struct KMRelayDiagnosticsResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let version: String?
    let checkedAt: String?
    let snapshotCached: Bool
    let snapshotGeneratedAt: String?
    let snapshotAgeSeconds: Int?
    let pendingCommandsCount: Int
    let consentEnabled: Bool
    let killSwitch: Bool
    let notifierProvider: String?
    let notifierConfigured: Bool

    init(
        ok: Bool,
        version: String? = nil,
        checkedAt: String? = nil,
        snapshotCached: Bool = false,
        snapshotGeneratedAt: String? = nil,
        snapshotAgeSeconds: Int? = nil,
        pendingCommandsCount: Int = 0,
        consentEnabled: Bool = false,
        killSwitch: Bool = false,
        notifierProvider: String? = nil,
        notifierConfigured: Bool = false
    ) {
        self.ok = ok
        self.version = version
        self.checkedAt = checkedAt
        self.snapshotCached = snapshotCached
        self.snapshotGeneratedAt = snapshotGeneratedAt
        self.snapshotAgeSeconds = snapshotAgeSeconds
        self.pendingCommandsCount = pendingCommandsCount
        self.consentEnabled = consentEnabled
        self.killSwitch = killSwitch
        self.notifierProvider = notifierProvider
        self.notifierConfigured = notifierConfigured
    }

    private enum CodingKeys: String, CodingKey {
        case ok, version, checkedAt
        case snapshotCached, snapshotGeneratedAt, snapshotAgeSeconds
        case pendingCommandsCount, consentEnabled, killSwitch
        case notifierProvider, notifierConfigured
        case apps, notifier
    }

    private struct AppsContainer: Decodable {
        let kakeimatch: AppDiagnostics?
    }

    private struct AppDiagnostics: Decodable {
        let consentEnabled: Bool?
        let killSwitch: Bool?
        let snapshotCached: Bool?
        let snapshotGeneratedAt: String?
        let snapshotAgeSeconds: Int?
        let pendingCommandsCount: Int?
        let snapshot: SnapshotSection?
    }

    private struct SnapshotSection: Decodable {
        let cached: Bool?
        let generatedAt: String?
        let ageSeconds: Int?
    }

    private struct NotifierSection: Decodable {
        let provider: String?
        let configured: Bool?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.version = try container.decodeIfPresent(String.self, forKey: .version)
        self.checkedAt = try container.decodeIfPresent(String.self, forKey: .checkedAt)

        let apps = try container.decodeIfPresent(AppsContainer.self, forKey: .apps)
        let appDiag = apps?.kakeimatch
        let notifier = try container.decodeIfPresent(NotifierSection.self, forKey: .notifier)

        self.snapshotCached =
            try appDiag?.snapshotCached
            ?? appDiag?.snapshot?.cached
            ?? container.decodeIfPresent(Bool.self, forKey: .snapshotCached)
            ?? false
        self.snapshotGeneratedAt =
            try appDiag?.snapshotGeneratedAt
            ?? appDiag?.snapshot?.generatedAt
            ?? container.decodeIfPresent(String.self, forKey: .snapshotGeneratedAt)
        self.snapshotAgeSeconds =
            try appDiag?.snapshotAgeSeconds
            ?? appDiag?.snapshot?.ageSeconds
            ?? container.decodeIfPresent(Int.self, forKey: .snapshotAgeSeconds)
        self.pendingCommandsCount =
            try appDiag?.pendingCommandsCount
            ?? container.decodeIfPresent(Int.self, forKey: .pendingCommandsCount)
            ?? 0
        self.consentEnabled =
            try appDiag?.consentEnabled
            ?? container.decodeIfPresent(Bool.self, forKey: .consentEnabled)
            ?? false
        self.killSwitch =
            try appDiag?.killSwitch
            ?? container.decodeIfPresent(Bool.self, forKey: .killSwitch)
            ?? false
        self.notifierProvider =
            try notifier?.provider
            ?? container.decodeIfPresent(String.self, forKey: .notifierProvider)
        self.notifierConfigured =
            try notifier?.configured
            ?? container.decodeIfPresent(Bool.self, forKey: .notifierConfigured)
            ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ok, forKey: .ok)
        try container.encodeIfPresent(version, forKey: .version)
        try container.encodeIfPresent(checkedAt, forKey: .checkedAt)
        try container.encode(snapshotCached, forKey: .snapshotCached)
        try container.encodeIfPresent(snapshotGeneratedAt, forKey: .snapshotGeneratedAt)
        try container.encodeIfPresent(snapshotAgeSeconds, forKey: .snapshotAgeSeconds)
        try container.encode(pendingCommandsCount, forKey: .pendingCommandsCount)
        try container.encode(consentEnabled, forKey: .consentEnabled)
        try container.encode(killSwitch, forKey: .killSwitch)
        try container.encodeIfPresent(notifierProvider, forKey: .notifierProvider)
        try container.encode(notifierConfigured, forKey: .notifierConfigured)
    }
}

struct KMRelayPairingRedeemResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let app: String
    let tokenId: String
    let relayUrl: String
    let redeemedAt: String
    let consentEnabled: Bool
}

enum KMRelayAPIError: Error, LocalizedError, Equatable, Sendable {
    case notConfigured
    case invalidURL
    case unauthorized
    case httpError(statusCode: Int, code: String?, message: String)
    case decodingFailed
    case network(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "リレー接続が設定されていません。"
        case .invalidURL: return "リレー URL の形式が正しくありません。"
        case .unauthorized: return "リレーの認証に失敗しました。トークンを確認してください。"
        case .httpError(let statusCode, let code, let message):
            if let code, !code.isEmpty {
                return "リレーエラー (\(statusCode) / \(code)): \(message)"
            }
            return "リレーエラー (\(statusCode)): \(message)"
        case .decodingFailed: return "リレーからの応答の解析に失敗しました。"
        case .network(let detail): return "通信エラーが発生しました: \(detail)"
        }
    }
}

protocol KMRelayAPIClientProtocol: Sendable {
    func checkDiagnostics(baseURL: URL, authToken: String?) async throws -> KMRelayDiagnosticsResponse
    func redeemPairing(
        baseURL: URL,
        token: String,
        enableConsent: Bool,
        authToken: String?
    ) async throws -> KMRelayPairingRedeemResponse
    func syncPermissions(
        baseURL: URL,
        authToken: String?,
        consentEnabled: Bool,
        killSwitch: Bool,
        permissions: [String: String]
    ) async throws
    func setKillSwitch(baseURL: URL, authToken: String?, enabled: Bool) async throws
    func pushSnapshot(baseURL: URL, authToken: String?, data: Data) async throws
    func fetchPendingCommands(baseURL: URL, authToken: String?) async throws -> [KMRelayPendingItem]
    func submitCommandResult(baseURL: URL, authToken: String?, result: KMRelayCommandResult) async throws
    func submitBatchResults(baseURL: URL, authToken: String?, results: [KMRelayCommandResult]) async throws
    func deleteRelayData(baseURL: URL, authToken: String?) async throws

    // HMAC 署名・E2EE 結果送信用オーバーロード（既存モック互換のためデフォルト実装あり）
    func checkDiagnostics(baseURL: URL, authToken: String?, hmacSecret: String?) async throws -> KMRelayDiagnosticsResponse
    func syncPermissions(
        baseURL: URL,
        authToken: String?,
        consentEnabled: Bool,
        killSwitch: Bool,
        permissions: [String: String],
        hmacSecret: String?
    ) async throws
    func setKillSwitch(baseURL: URL, authToken: String?, enabled: Bool, hmacSecret: String?) async throws
    func pushSnapshot(baseURL: URL, authToken: String?, data: Data, hmacSecret: String?) async throws
    func fetchPendingCommands(baseURL: URL, authToken: String?, hmacSecret: String?) async throws -> [KMRelayPendingItem]
    func submitCommandResult(baseURL: URL, authToken: String?, result: KMRelayCommandResult, hmacSecret: String?) async throws
    func submitBatchResults(baseURL: URL, authToken: String?, results: [KMRelayCommandResult], hmacSecret: String?) async throws
    func submitEncryptedCommandResult(
        baseURL: URL,
        authToken: String?,
        encryptedResult: KMRelayEncryptedCommandResultWire,
        hmacSecret: String?
    ) async throws
    func submitEncryptedBatchResults(
        baseURL: URL,
        authToken: String?,
        results: [KMRelayEncryptedCommandResultWire],
        hmacSecret: String?
    ) async throws
    func deleteRelayData(baseURL: URL, authToken: String?, hmacSecret: String?) async throws
}

extension KMRelayAPIClientProtocol {
    func checkDiagnostics(baseURL: URL, authToken: String?, hmacSecret: String?) async throws -> KMRelayDiagnosticsResponse {
        try await checkDiagnostics(baseURL: baseURL, authToken: authToken)
    }

    func syncPermissions(
        baseURL: URL,
        authToken: String?,
        consentEnabled: Bool,
        killSwitch: Bool,
        permissions: [String: String],
        hmacSecret: String?
    ) async throws {
        try await syncPermissions(
            baseURL: baseURL,
            authToken: authToken,
            consentEnabled: consentEnabled,
            killSwitch: killSwitch,
            permissions: permissions
        )
    }

    func setKillSwitch(baseURL: URL, authToken: String?, enabled: Bool, hmacSecret: String?) async throws {
        try await setKillSwitch(baseURL: baseURL, authToken: authToken, enabled: enabled)
    }

    func pushSnapshot(baseURL: URL, authToken: String?, data: Data, hmacSecret: String?) async throws {
        try await pushSnapshot(baseURL: baseURL, authToken: authToken, data: data)
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?, hmacSecret: String?) async throws -> [KMRelayPendingItem] {
        try await fetchPendingCommands(baseURL: baseURL, authToken: authToken)
    }

    func submitCommandResult(baseURL: URL, authToken: String?, result: KMRelayCommandResult, hmacSecret: String?) async throws {
        try await submitCommandResult(baseURL: baseURL, authToken: authToken, result: result)
    }

    func submitBatchResults(baseURL: URL, authToken: String?, results: [KMRelayCommandResult], hmacSecret: String?) async throws {
        try await submitBatchResults(baseURL: baseURL, authToken: authToken, results: results)
    }

    func submitEncryptedCommandResult(
        baseURL: URL,
        authToken: String?,
        encryptedResult: KMRelayEncryptedCommandResultWire,
        hmacSecret: String?
    ) async throws {
        throw KMRelayAPIError.network("Encrypted result submission is not supported by this client.")
    }

    func submitEncryptedBatchResults(
        baseURL: URL,
        authToken: String?,
        results: [KMRelayEncryptedCommandResultWire],
        hmacSecret: String?
    ) async throws {
        for item in results {
            try await submitEncryptedCommandResult(
                baseURL: baseURL,
                authToken: authToken,
                encryptedResult: item,
                hmacSecret: hmacSecret
            )
        }
    }

    func deleteRelayData(baseURL: URL, authToken: String?, hmacSecret: String?) async throws {
        try await deleteRelayData(baseURL: baseURL, authToken: authToken)
    }
}

/// クロスオリジンリダイレクトによる認証ヘッダー（X-Internal-Auth / Authorization）漏洩を防ぐデリゲート
private final class KMRelaySameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if KMRelayURLValidator.isSameOrigin(task.originalRequest?.url, request.url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

final class KMRelayAPIClient: KMRelayAPIClientProtocol, @unchecked Sendable {
    static let shared = KMRelayAPIClient()
    static let defaultTimeoutInterval: TimeInterval = 15

    private let session: URLSession
    private let timeoutInterval: TimeInterval

    init(
        session: URLSession? = nil,
        timeoutInterval: TimeInterval = KMRelayAPIClient.defaultTimeoutInterval
    ) {
        self.timeoutInterval = timeoutInterval
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = timeoutInterval
            config.timeoutIntervalForResource = timeoutInterval
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(
                configuration: config,
                delegate: KMRelaySameOriginRedirectDelegate(),
                delegateQueue: nil
            )
        }
    }

    func checkDiagnostics(baseURL: URL, authToken: String?) async throws -> KMRelayDiagnosticsResponse {
        try await checkDiagnostics(baseURL: baseURL, authToken: authToken, hmacSecret: nil)
    }

    func checkDiagnostics(baseURL: URL, authToken: String?, hmacSecret: String?) async throws -> KMRelayDiagnosticsResponse {
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/diagnostics",
            method: "GET",
            authToken: authToken,
            hmacSecret: hmacSecret,
            body: nil
        )
        let data = try await perform(request)
        do {
            return try JSONDecoder().decode(KMRelayDiagnosticsResponse.self, from: data)
        } catch {
            throw KMRelayAPIError.decodingFailed
        }
    }

    func redeemPairing(
        baseURL: URL,
        token: String,
        enableConsent: Bool,
        authToken: String?
    ) async throws -> KMRelayPairingRedeemResponse {
        let payload = PairingRedeemRequest(app: "kakeimatch", token: token, enableConsent: enableConsent)
        let body = try encodeJSON(payload)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/pairing/redeem",
            method: "POST",
            authToken: authToken,
            body: body
        )
        let data = try await perform(request)
        do {
            return try JSONDecoder().decode(KMRelayPairingRedeemResponse.self, from: data)
        } catch {
            throw KMRelayAPIError.decodingFailed
        }
    }

    func syncPermissions(
        baseURL: URL,
        authToken: String?,
        consentEnabled: Bool,
        killSwitch: Bool,
        permissions: [String: String]
    ) async throws {
        try await syncPermissions(
            baseURL: baseURL,
            authToken: authToken,
            consentEnabled: consentEnabled,
            killSwitch: killSwitch,
            permissions: permissions,
            hmacSecret: nil
        )
    }

    func syncPermissions(
        baseURL: URL,
        authToken: String?,
        consentEnabled: Bool,
        killSwitch: Bool,
        permissions: [String: String],
        hmacSecret: String?
    ) async throws {
        let payload = PermissionsSyncRequest(
            consentEnabled: consentEnabled,
            killSwitch: killSwitch,
            permissions: permissions
        )
        let body = try encodeJSON(payload)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/kakeimatch/permissions",
            method: "PUT",
            authToken: authToken,
            hmacSecret: hmacSecret,
            body: body
        )
        _ = try await perform(request)
    }

    func setKillSwitch(baseURL: URL, authToken: String?, enabled: Bool) async throws {
        try await setKillSwitch(baseURL: baseURL, authToken: authToken, enabled: enabled, hmacSecret: nil)
    }

    func setKillSwitch(baseURL: URL, authToken: String?, enabled: Bool, hmacSecret: String?) async throws {
        let payload = KillSwitchRequest(killSwitch: enabled)
        let body = try encodeJSON(payload)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/kakeimatch/kill-switch",
            method: "POST",
            authToken: authToken,
            hmacSecret: hmacSecret,
            body: body
        )
        _ = try await perform(request)
    }

    func pushSnapshot(baseURL: URL, authToken: String?, data: Data) async throws {
        try await pushSnapshot(baseURL: baseURL, authToken: authToken, data: data, hmacSecret: nil)
    }

    func pushSnapshot(baseURL: URL, authToken: String?, data: Data, hmacSecret: String?) async throws {
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/kakeimatch/snapshot",
            method: "PUT",
            authToken: authToken,
            hmacSecret: hmacSecret,
            body: data
        )
        _ = try await perform(request)
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?) async throws -> [KMRelayPendingItem] {
        try await fetchPendingCommands(baseURL: baseURL, authToken: authToken, hmacSecret: nil)
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?, hmacSecret: String?) async throws -> [KMRelayPendingItem] {
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/kakeimatch/commands/pending",
            method: "GET",
            authToken: authToken,
            hmacSecret: hmacSecret,
            body: nil
        )
        let data = try await perform(request)
        do {
            let decoded = try JSONDecoder().decode(PendingCommandsWireResponse.self, from: data)
            return decoded.resolvedItems
        } catch {
            throw KMRelayAPIError.decodingFailed
        }
    }

    func submitCommandResult(baseURL: URL, authToken: String?, result: KMRelayCommandResult) async throws {
        try await submitCommandResult(baseURL: baseURL, authToken: authToken, result: result, hmacSecret: nil)
    }

    func submitCommandResult(
        baseURL: URL,
        authToken: String?,
        result: KMRelayCommandResult,
        hmacSecret: String?
    ) async throws {
        let encodedCommandId = try validatedEncodedCommandId(result.commandId)
        let body = try encodeJSON(result)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/kakeimatch/commands/\(encodedCommandId)/result",
            method: "POST",
            authToken: authToken,
            hmacSecret: hmacSecret,
            body: body
        )
        _ = try await perform(request)
    }

    func submitBatchResults(baseURL: URL, authToken: String?, results: [KMRelayCommandResult]) async throws {
        try await submitBatchResults(baseURL: baseURL, authToken: authToken, results: results, hmacSecret: nil)
    }

    func submitBatchResults(
        baseURL: URL,
        authToken: String?,
        results: [KMRelayCommandResult],
        hmacSecret: String?
    ) async throws {
        let payload = BatchCommandResultsRequest(results: results)
        let body = try encodeJSON(payload)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/kakeimatch/commands/results",
            method: "POST",
            authToken: authToken,
            hmacSecret: hmacSecret,
            body: body
        )
        _ = try await perform(request)
    }

    func submitEncryptedCommandResult(
        baseURL: URL,
        authToken: String?,
        encryptedResult: KMRelayEncryptedCommandResultWire,
        hmacSecret: String?
    ) async throws {
        let encodedCommandId = try validatedEncodedCommandId(encryptedResult.commandId)
        let body = try encodeJSON(encryptedResult)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/kakeimatch/commands/\(encodedCommandId)/result",
            method: "POST",
            authToken: authToken,
            hmacSecret: hmacSecret,
            body: body
        )
        _ = try await perform(request)
    }

    func submitEncryptedBatchResults(
        baseURL: URL,
        authToken: String?,
        results: [KMRelayEncryptedCommandResultWire],
        hmacSecret: String?
    ) async throws {
        let payload = EncryptedBatchCommandResultsRequest(results: results)
        let body = try encodeJSON(payload)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/kakeimatch/commands/results",
            method: "POST",
            authToken: authToken,
            hmacSecret: hmacSecret,
            body: body
        )
        _ = try await perform(request)
    }

    func deleteRelayData(baseURL: URL, authToken: String?) async throws {
        try await deleteRelayData(baseURL: baseURL, authToken: authToken, hmacSecret: nil)
    }

    func deleteRelayData(baseURL: URL, authToken: String?, hmacSecret: String?) async throws {
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/kakeimatch/relay-data",
            method: "DELETE",
            authToken: authToken,
            hmacSecret: hmacSecret,
            body: nil
        )
        _ = try await perform(request)
    }

    // MARK: - Private Helpers

    private func validatedEncodedCommandId(_ commandId: String) throws -> String {
        let trimmed = commandId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..")
        else {
            throw KMRelayAPIError.invalidURL
        }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed),
              !encoded.isEmpty
        else {
            throw KMRelayAPIError.invalidURL
        }
        return encoded
    }

    private func buildRequest(
        baseURL: URL,
        path: String,
        method: String,
        authToken: String?,
        hmacSecret: String? = nil,
        body: Data?
    ) throws -> URLRequest {
        guard let endpointURL = resolveEndpointURL(baseURL: baseURL, path: path) else {
            throw KMRelayAPIError.invalidURL
        }

        var request = URLRequest(url: endpointURL, timeoutInterval: timeoutInterval)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if let rawToken = authToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawToken.isEmpty {
            request.setValue(rawToken, forHTTPHeaderField: "X-Internal-Auth")
            request.setValue("Bearer \(rawToken)", forHTTPHeaderField: "Authorization")
        }

        if let body {
            request.httpBody = body
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }

        if let rawSecret = hmacSecret?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSecret.isEmpty {
            let timestamp = String(Int(Date().timeIntervalSince1970))
            let signature = KMRelayCrypto.hmacSHA256Hex(
                timestamp: timestamp,
                body: body ?? Data(),
                secret: rawSecret
            )
            request.setValue(timestamp, forHTTPHeaderField: "X-Relay-Timestamp")
            request.setValue(signature, forHTTPHeaderField: "X-Relay-Signature")
        }

        return request
    }

    private func resolveEndpointURL(baseURL: URL, path: String) -> URL? {
        guard let validated = KMRelayURLValidator.validate(baseURL.absoluteString),
              var components = URLComponents(url: validated, resolvingAgainstBaseURL: false)
        else {
            return nil
        }

        let trimmedBasePath = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast())
            : components.percentEncodedPath
        let normalizedSuffix = path.hasPrefix("/") ? path : "/\(path)"
        components.percentEncodedPath = trimmedBasePath + normalizedSuffix
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try JSONEncoder().encode(value)
        } catch {
            throw KMRelayAPIError.decodingFailed
        }
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw KMRelayAPIError.network(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw KMRelayAPIError.network("HTTP レスポンスを取得できませんでした。")
        }

        let statusCode = httpResponse.statusCode
        if (200..<300).contains(statusCode) {
            return data
        }

        let parsedError = try? JSONDecoder().decode(RelayErrorWireEnvelope.self, from: data)
        let errorCode = parsedError?.error?.code
        let errorMessage = parsedError?.error?.message
            ?? HTTPURLResponse.localizedString(forStatusCode: statusCode)

        if statusCode == 401 || errorCode == "UNAUTHORIZED" {
            throw KMRelayAPIError.unauthorized
        }

        throw KMRelayAPIError.httpError(
            statusCode: statusCode,
            code: errorCode,
            message: errorMessage
        )
    }
}

// MARK: - Wire DTOs

private struct PairingRedeemRequest: Encodable {
    let app: String
    let token: String
    let enableConsent: Bool
}

private struct PermissionsSyncRequest: Encodable {
    let consentEnabled: Bool
    let killSwitch: Bool
    let permissions: [String: String]
}

private struct KillSwitchRequest: Encodable {
    let killSwitch: Bool
}

private struct BatchCommandResultsRequest: Encodable {
    let results: [KMRelayCommandResult]
}

private struct EncryptedBatchCommandResultsRequest: Encodable {
    let results: [KMRelayEncryptedCommandResultWire]
}

private struct RelayErrorWireEnvelope: Decodable {
    struct Body: Decodable {
        let code: String?
        let message: String?
    }
    let ok: Bool?
    let error: Body?
}

private struct PendingCommandsWireResponse: Decodable {
    let items: [PendingCommandWireItem]?

    var resolvedItems: [KMRelayPendingItem] {
        items?.map(\.pendingItem) ?? []
    }
}

private struct PendingCommandWireItem: Decodable {
    let pendingItem: KMRelayPendingItem

    private enum CodingKeys: String, CodingKey {
        case envelope
        case encryptedEnvelope
        case commandId, idempotencyKey, issuedAt, origin, type, payload, baseUpdatedAt
        case expiresAt, state, status
        case signature, signatureTimestamp, timestamp, signedBody
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt) ?? ""
        let state =
            try container.decodeIfPresent(KMRelayCommandStatus.self, forKey: .state)
            ?? container.decodeIfPresent(KMRelayCommandStatus.self, forKey: .status)
            ?? .pendingApproval
        let signature = try container.decodeIfPresent(String.self, forKey: .signature)
        let signatureTimestamp =
            try container.decodeIfPresent(String.self, forKey: .signatureTimestamp)
            ?? container.decodeIfPresent(String.self, forKey: .timestamp)
        let rawSignedBody = try container.decodeIfPresent(String.self, forKey: .signedBody)

        if let encrypted = try container.decodeIfPresent(KMRelayEncryptedEnvelope.self, forKey: .encryptedEnvelope) {
            let outerCommandId = try container.decode(String.self, forKey: .commandId)
            let canonicalBody: Data?
            if let rawSignedBody {
                canonicalBody = Data(rawSignedBody.utf8)
            } else {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                canonicalBody = try? encoder.encode(encrypted)
            }
            let placeholderEnvelope = KMRelayCommandEnvelope(
                commandId: outerCommandId,
                issuedAt: "",
                origin: "",
                type: "",
                payload: [:]
            )
            self.pendingItem = KMRelayPendingItem(
                envelope: placeholderEnvelope,
                expiresAt: expiresAt,
                state: state,
                signature: signature,
                signatureTimestamp: signatureTimestamp,
                encryptedEnvelope: encrypted,
                outerCommandId: outerCommandId,
                signedBodyData: canonicalBody
            )
            return
        }

        if let envelope = try container.decodeIfPresent(KMRelayCommandEnvelope.self, forKey: .envelope) {
            let canonicalBody: Data?
            if let rawSignedBody {
                canonicalBody = Data(rawSignedBody.utf8)
            } else {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                canonicalBody = try? encoder.encode(envelope)
            }
            self.pendingItem = KMRelayPendingItem(
                envelope: envelope,
                expiresAt: expiresAt,
                state: state,
                signature: signature,
                signatureTimestamp: signatureTimestamp,
                encryptedEnvelope: nil,
                outerCommandId: envelope.commandId,
                signedBodyData: canonicalBody
            )
            return
        }

        let commandId = try container.decode(String.self, forKey: .commandId)
        let type = try container.decode(String.self, forKey: .type)
        let issuedAt = try container.decodeIfPresent(String.self, forKey: .issuedAt) ?? ""
        let origin = try container.decodeIfPresent(String.self, forKey: .origin) ?? ""
        let payload = try container.decodeIfPresent([String: KMRelayJSONValue].self, forKey: .payload) ?? [:]
        let baseUpdatedAt = try container.decodeIfPresent(String.self, forKey: .baseUpdatedAt)
        let idempotencyKey = try container.decodeIfPresent(String.self, forKey: .idempotencyKey)

        let envelope = KMRelayCommandEnvelope(
            commandId: commandId,
            issuedAt: issuedAt,
            origin: origin,
            type: type,
            payload: payload,
            baseUpdatedAt: baseUpdatedAt,
            idempotencyKey: idempotencyKey
        )
        let canonicalBody: Data?
        if let rawSignedBody {
            canonicalBody = Data(rawSignedBody.utf8)
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            canonicalBody = try? encoder.encode(envelope)
        }
        self.pendingItem = KMRelayPendingItem(
            envelope: envelope,
            expiresAt: expiresAt,
            state: state,
            signature: signature,
            signatureTimestamp: signatureTimestamp,
            encryptedEnvelope: nil,
            outerCommandId: commandId,
            signedBodyData: canonicalBody
        )
    }
}
