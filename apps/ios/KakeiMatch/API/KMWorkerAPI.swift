import CryptoKit
import Foundation

/// Cloud-only adapter. Does not read/write household repositories or retry paid requests.
actor KMWorkerAPI {
    enum Identity: String, Sendable { case account, guest }
    private struct Failure: Codable { let error: String }
    private let configuration: KMAPIConfiguration
    private let session: URLSession
    private let credentials: any KMCloudCredentialStore
    private let now: @Sendable () -> Date
    private let appAttest: any KMAppAttesting
    private let passkeyAuthorizer: (any KMPasskeyAuthorizing)?
    /// Read once at construction so the account UI can explain an unsupported
    /// device before any network request. App Attest cannot be simulated.
    nonisolated let appAttestSupported: Bool
    private var cachedToken: (value: KMAIToken, identity: Identity)?
    private var credentialRevision = 0
    private var appAttestEnrollment: (revision: Int, task: Task<String, Error>)?

    init(configuration: KMAPIConfiguration, session: URLSession? = nil,
         credentials: (any KMCloudCredentialStore)? = nil,
         appAttest: (any KMAppAttesting)? = nil,
         passkeyAuthorizer: (any KMPasskeyAuthorizing)? = nil,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration
        self.credentials = credentials ?? KMKeychainCredentials(service: configuration.credentialService)
        self.now = now
        let attest = appAttest ?? KMLiveAppAttest()
        self.appAttest = attest
        self.appAttestSupported = attest.isSupported
        self.passkeyAuthorizer = passkeyAuthorizer
        if let session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil; config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.httpCookieStorage = nil; config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 45; config.timeoutIntervalForResource = 60
            self.session = URLSession(configuration: config, delegate: KMNoRedirects(), delegateQueue: nil)
        }
    }

    func currentIdentity() -> Identity? { cachedToken?.identity }

    /// The identity of the last AI request. Used to word a failure, never for authorization.
    func isGuest() -> Bool { cachedToken?.identity == .guest }

    private struct NativeChallenge: Decodable {
        let challengeId: UUID
        let challenge: String
        let expiresAt: Int
    }
    private struct NativeSessionResponse: Codable { let sessionToken: String; let expiresAt: Int }
    private struct NativeAIResponse: Decodable { let token: String; let expiresAt: Int }

    private func nativeAccessToken(allowGuest: Bool) async throws -> String {
        let seconds = Int(now().timeIntervalSince1970)
        if let cachedToken, cachedToken.value.expiresAt > seconds + 30,
           allowGuest || cachedToken.identity == .account { return cachedToken.value.token }
        try credentials.write(nil, key: "ai-token")
        cachedToken = nil
        let revision = credentialRevision
        if let account = try nativeSessionAuthorization(required: false) {
            do {
                return try await exchangeNativeAIToken(sessionAuthorization: account, identity: .account, revision: revision)
            } catch KMAPIError.authenticationRequired {
                try requireCredentialRevision(revision)
                try credentials.write(nil, key: "session")
                try clearAccessToken()
                guard allowGuest else { throw KMAPIError.nativeAuthenticationRequired }
                return try await nativeAccessToken(allowGuest: true)
            }
        }

        guard allowGuest else { throw KMAPIError.nativeAuthenticationRequired }
        let guest: NativeSessionResponse?
        do { guest = try credentials.read("guest").map { try KMJSON.decoder().decode(NativeSessionResponse.self, from: $0) } }
        catch { throw KMAPIError.credentialStorage }
        guard let guest, guest.expiresAt > Int(now().timeIntervalSince1970),
              guest.sessionToken.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else {
            throw KMAPIError.nativeAuthenticationRequired
        }
        do {
            return try await exchangeNativeAIToken(sessionAuthorization: "Native \(guest.sessionToken)", identity: .guest, revision: revision)
        } catch KMAPIError.authenticationRequired {
            try requireCredentialRevision(revision)
            try credentials.write(nil, key: "guest")
            throw KMAPIError.nativeAuthenticationRequired
        }
    }

    private func exchangeNativeAIToken(sessionAuthorization: String, identity: Identity, revision: Int) async throws -> String {
        let keyID = try await ensureNativeAttested()
        try requireCredentialRevision(revision)
        let challenge = try await nativeChallenge(purpose: "token", keyID: keyID, sessionToken: String(sessionAuthorization.dropFirst(7)))
        try requireCredentialRevision(revision)
        let clientDataHash = try KMNativeCrypto.clientDataHash(challenge: challenge.challenge)
        let assertion = try await appAttest.assertion(keyID: keyID, clientDataHash: clientDataHash)
        try requireCredentialRevision(revision)
        let body = try KMAPIValidation.request(NativeAssertionBody(challengeId: challenge.challengeId, keyId: keyID,
                                                                   assertion: assertion.base64EncodedString()),
            shape: .object(["challengeId": .text(max: 36), "keyId": .text(max: 200), "assertion": .text(max: 65536)]))
        let value: NativeAIResponse = try await nativeSend("POST", "/api/native/ai/token", body: body,
            authorization: sessionAuthorization, shape: .object(["token": .text(max: 43), "expiresAt": .integer()]))
        try requireCredentialRevision(revision)
        let seconds = Int(now().timeIntervalSince1970)
        guard value.token.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil,
              value.expiresAt > seconds, value.expiresAt <= seconds + 600 else { throw KMAPIError.invalidResponse }
        return try cache(KMAIToken(token: value.token, expiresAt: value.expiresAt), identity: identity, revision: revision)
    }

    /// Public native configuration is the only native route that permits an unavailable service.
    func nativeConfiguration() async throws -> KMNativeConfiguration {
        let result: KMNativeConfiguration = try await nativeSend("GET", "/api/native/config", shape: .object([
            "available": .boolean, "rpId": .nullable(.text(max: 253)),
            "appAttestEnvironment": .nullable(.values(["development", "production"]))
        ]))
        guard result.available ? (result.rpId == configuration.baseURL.host && result.appAttestEnvironment != nil) : (result.rpId == nil && result.appAttestEnvironment == nil) else {
            throw KMAPIError.invalidResponse
        }
        return result
    }

    /// Generates at most one App Attest key per host. Concurrent calls share the same enrollment.
    func ensureNativeAttested() async throws -> String {
        let revision = credentialRevision
        if let current = appAttestEnrollment, current.revision == revision {
            let keyID = try await current.task.value
            try requireCredentialRevision(revision)
            return keyID
        }
        let enrollment = Task { try await self.loadOrEnrollNativeAttestation(revision: revision) }
        appAttestEnrollment = (revision: revision, task: enrollment)
        defer {
            if appAttestEnrollment?.revision == revision {
                appAttestEnrollment = nil
            }
        }
        let keyID = try await enrollment.value
        try requireCredentialRevision(revision)
        return keyID
    }

    /// Failed enrollment never silently rotates the persisted App Attest key.
    private func loadOrEnrollNativeAttestation(revision: Int) async throws -> String {
        let config = try await nativeConfiguration()
        try requireCredentialRevision(revision)
        guard config.available else { throw KMAPIError.notConfigured }
        guard appAttest.isSupported else { throw KMAPIError.nativeUnsupported }
        guard let environment = config.appAttestEnvironment else { throw KMAPIError.invalidResponse }
        guard let data = try credentials.read("app-attest-key-id"), let keyID = String(data: data, encoding: .utf8) else {
            let keyID = try await appAttest.generateKey()
            try requireCredentialRevision(revision)
            guard validAppAttestKeyID(keyID) else { throw KMAPIError.invalidResponse }
            try credentials.write(Data(keyID.utf8), key: "app-attest-key-id")
            return try await attestNewKey(keyID, environment: environment, revision: revision)
        }
        guard validAppAttestKeyID(keyID) else { throw KMAPIError.credentialStorage }
        if try credentials.read("app-attest-registered") == Data([1]) { return keyID }
        return try await attestNewKey(keyID, environment: environment, revision: revision)
    }

    private func validAppAttestKeyID(_ value: String) -> Bool {
        guard let decoded = Data(base64Encoded: value) else { return false }
        return decoded.count == 32 && decoded.base64EncodedString() == value
    }

    private func attestNewKey(_ keyID: String, environment _: String, revision: Int) async throws -> String {
        let challenge = try await nativeChallenge(purpose: "attest", keyID: keyID)
        try requireCredentialRevision(revision)
        let clientDataHash = try KMNativeCrypto.clientDataHash(challenge: challenge.challenge)
        let attestation = try await appAttest.attest(keyID: keyID, clientDataHash: clientDataHash)
        try requireCredentialRevision(revision)
        let body = try KMAPIValidation.request(AttestBody(challengeId: challenge.challengeId, keyId: keyID,
                                                          attestation: attestation.base64EncodedString()),
                                               shape: .object(["challengeId": .text(max: 36), "keyId": .text(max: 200), "attestation": .text(max: 65536)]))
        let result: Registered = try await nativeSend("POST", "/api/native/attest", body: body,
                                                       shape: .object(["registered": .boolean]))
        try requireCredentialRevision(revision)
        guard result.registered else { throw KMAPIError.invalidResponse }
        try credentials.write(Data([1]), key: "app-attest-registered")
        return keyID
    }

    private struct AttestBody: Encodable { let challengeId: UUID; let keyId: String; let attestation: String }
    private struct Registered: Decodable { let registered: Bool }
    private struct NativeChallengeBody: Encodable { let purpose: String; let keyId: String }
    private struct NativeAssertionBody: Encodable { let challengeId: UUID; let keyId: String; let assertion: String }

    private func nativeChallenge(purpose: String, keyID: String, sessionToken: String? = nil) async throws -> NativeChallenge {
        let body = try KMAPIValidation.request(NativeChallengeBody(purpose: purpose, keyId: keyID),
                                               shape: .object(["purpose": .values(["attest", "guest", "token"]), "keyId": .text(max: 200)]))
        let auth = sessionToken.map { "Native \($0)" }
        let result: NativeChallenge = try await nativeSend("POST", "/api/native/challenge", body: body, authorization: auth,
            shape: .object(["challengeId": .text(max: 36), "challenge": .text(max: 100), "expiresAt": .integer()]))
        guard result.expiresAt > Int(now().timeIntervalSince1970), result.expiresAt <= Int(now().timeIntervalSince1970) + 120 else {
            throw KMAPIError.invalidResponse
        }
        _ = try KMNativeCrypto.decodeChallenge(result.challenge)
        return result
    }

    /// Creates a native guest session only after App Attest; no Turnstile or web fallback exists.
    func createNativeGuest() async throws {
        let revision = credentialRevision
        let keyID = try await ensureNativeAttested()
        try requireCredentialRevision(revision)
        let challenge = try await nativeChallenge(purpose: "guest", keyID: keyID)
        try requireCredentialRevision(revision)
        let clientDataHash = try KMNativeCrypto.clientDataHash(challenge: challenge.challenge)
        let assertion = try await appAttest.assertion(keyID: keyID, clientDataHash: clientDataHash)
        try requireCredentialRevision(revision)
        let body = try KMAPIValidation.request(NativeAssertionBody(challengeId: challenge.challengeId, keyId: keyID,
                                                                   assertion: assertion.base64EncodedString()),
            shape: .object(["challengeId": .text(max: 36), "keyId": .text(max: 200), "assertion": .text(max: 65536)]))
        let result: NativeSessionResponse = try await nativeSend("POST", "/api/native/guest", body: body,
            shape: .object(["sessionToken": .text(max: 43), "expiresAt": .integer()]))
        try requireCredentialRevision(revision)
        try validateNativeSession(result)
        try requireCredentialRevision(revision)
        try credentials.write(try KMJSON.encoder().encode(result), key: "guest")
        try clearAccessToken()
    }

    /// Authenticates or registers with a platform passkey. Invitation context remains opaque.
    func performNativePasskey(kind: KMPasskeyKind, context: String? = nil, name: String? = nil) async throws {
        let revision = credentialRevision
        let keyID = try await ensureNativeAttested()
        try requireCredentialRevision(revision)
        if let context { guard !context.isEmpty, context.utf8.count <= 4096 else { throw KMAPIError.invalidRequest } }
        if let name { guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf16.count <= 100 else { throw KMAPIError.invalidRequest } }
        let body = try KMAPIValidation.request(PasskeyOptionsBody(kind: kind == .register ? "register" : "authenticate", keyId: keyID,
                                                                 context: context, name: name),
            shape: .object(["kind": .values(["authenticate", "register"]), "keyId": .text(max: 200),
                            "context": .text(max: 4096), "name": .text(max: 100)], optional: ["context", "name"]))
        let options = try await nativeSendJSON("POST", "/api/native/passkey/options", body: body,
            authorization: kind == .register && context == nil ? try nativeSessionAuthorization(required: true) : nil)
        try requireCredentialRevision(revision)
        guard case .object(let outer) = options, case .object(let optionObject)? = outer["options"] else {
            throw KMAPIError.invalidResponse
        }
        let (challengeBytes, rpID) = try validatedPasskeyParameters(optionObject)
        let userID: Data?
        let username: String?
        let allowedCredentialIDs: [Data]?
        if kind == .register {
            guard case .object(let user)? = optionObject["user"], case .string(let id)? = user["id"],
                  case .string(let userName)? = user["name"], !userName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  userName.utf16.count <= 100 else { throw KMAPIError.invalidResponse }
            let decodedUserID = try KMNativeCrypto.decodeBase64URL(id)
            guard !decodedUserID.isEmpty, decodedUserID.count <= 64 else { throw KMAPIError.invalidResponse }
            userID = decodedUserID; username = userName; allowedCredentialIDs = nil
        } else {
            userID = nil; username = nil
            if case .array(let credentials)? = optionObject["allowCredentials"] {
                guard credentials.count <= 100 else { throw KMAPIError.invalidResponse }
                allowedCredentialIDs = try credentials.map { credential in
                    guard case .object(let object) = credential, case .string(let id)? = object["id"] else { throw KMAPIError.invalidResponse }
                    let decodedID = try KMNativeCrypto.decodeBase64URL(id)
                    guard decodedID.count <= 1024 else { throw KMAPIError.invalidResponse }
                    return decodedID
                }
            } else if optionObject["allowCredentials"] == nil {
                allowedCredentialIDs = nil
            } else { throw KMAPIError.invalidResponse }
        }
        let configuredAuthorizer = passkeyAuthorizer
        let adapter = await MainActor.run { configuredAuthorizer ?? KMLivePasskeyAuthorizer() }
        let response = try await adapter.perform(kind: kind, relyingPartyID: rpID, challenge: challengeBytes,
                                                 userID: userID, username: username, allowedCredentialIDs: allowedCredentialIDs)
        try requireCredentialRevision(revision)
        let assertionChallenge = Data(SHA256.hash(data: challengeBytes))
        let attestation = try await appAttest.assertion(keyID: keyID, clientDataHash: assertionChallenge)
        try requireCredentialRevision(revision)
        let passkeyResponse = try JSONDecoder().decode(KMAPIJSON.self, from: response)
        guard case .object = passkeyResponse else { throw KMAPIError.invalidResponse }
        let ceremonyID = try optionsValue(outer, "ceremonyId")
        guard UUID(uuidString: ceremonyID) != nil else { throw KMAPIError.invalidResponse }
        let verify = try KMAPIValidation.request(PasskeyVerifyBody(ceremonyId: ceremonyID,
                                                                   response: passkeyResponse,
                                                                   name: name, assertion: attestation.base64EncodedString()),
            shape: .object(["ceremonyId": .text(max: 36), "response": .any, "name": .text(max: 100), "assertion": .text(max: 65536)], optional: ["name"]))
        let result: NativeSessionResponse = try await nativeSend("POST", "/api/native/passkey/verify", body: verify,
            shape: .object(["sessionToken": .text(max: 43), "expiresAt": .integer()]))
        try requireCredentialRevision(revision)
        try validateNativeSession(result)
        try credentials.write(try KMJSON.encoder().encode(result), key: "session")
        try clearAccessToken()
    }

    private struct PasskeyOptionsBody: Encodable { let kind: String; let keyId: String; let context: String?; let name: String? }
    private struct PasskeyVerifyBody: Encodable { let ceremonyId: String; let response: KMAPIJSON; let name: String?; let assertion: String }
    private func optionsValue(_ object: [String: KMAPIJSON], _ key: String) throws -> String {
        guard case .string(let value)? = object[key] else { throw KMAPIError.invalidResponse }; return value
    }

    private func validatedPasskeyParameters(_ options: [String: KMAPIJSON]) throws -> (Data, String) {
        guard case .string(let challenge)? = options["challenge"] else { throw KMAPIError.invalidResponse }
        let challengeBytes = try KMNativeCrypto.decodeChallenge(challenge)
        var relyingPartyID: String?
        if let value = options["rpId"] {
            guard case .string(let id) = value else { throw KMAPIError.invalidResponse }
            relyingPartyID = id
        }
        if let value = options["rp"] {
            guard case .object(let rp) = value, case .string(let id)? = rp["id"] else { throw KMAPIError.invalidResponse }
            if let relyingPartyID, relyingPartyID != id { throw KMAPIError.invalidResponse }
            relyingPartyID = id
        }
        guard let relyingPartyID, relyingPartyID == configuration.baseURL.host else { throw KMAPIError.invalidResponse }
        return (challengeBytes, relyingPartyID)
    }

    private func requireCredentialRevision(_ revision: Int) throws {
        guard revision == credentialRevision else { throw CancellationError() }
    }

    private func validateNativeSession(_ value: NativeSessionResponse) throws {
        let seconds = Int(now().timeIntervalSince1970)
        guard value.sessionToken.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil,
              value.expiresAt > seconds, value.expiresAt <= seconds + 14 * 86400 + 60 else { throw KMAPIError.invalidResponse }
    }

    private func nativeSessionAuthorization(required: Bool) throws -> String? {
        let stored: NativeSessionResponse?
        do { stored = try credentials.read("session").map { try KMJSON.decoder().decode(NativeSessionResponse.self, from: $0) } }
        catch { throw KMAPIError.credentialStorage }
        guard let stored, stored.expiresAt > Int(now().timeIntervalSince1970),
              stored.sessionToken.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else {
            if required { throw KMAPIError.nativeAuthenticationRequired }; return nil
        }
        return "Native \(stored.sessionToken)"
    }

    private func nativeSendJSON(_ method: String, _ path: String, body: Data? = nil,
                                authorization: String? = nil) async throws -> KMAPIJSON {
        try Task.checkCancellation()
        guard appAttest.isSupported else { throw KMAPIError.nativeUnsupported }
        var request = URLRequest(url: configuration.baseURL.appendingPathComponent(String(path.dropFirst())))
        request.httpMethod = method; request.httpBody = body; request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        let revision = credentialRevision
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(for: request) }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw KMAPIError.network
        }
        try Task.checkCancellation()
        guard revision == credentialRevision else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse, http.url == request.url, data.count <= 1024 * 1024,
              http.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "application/json" else { throw KMAPIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let code = try KMAPIValidation.decode(Failure.self, data: data, shape: .object(["error": .text(max: 100)])).error
            throw KMAPIError.from(status: http.statusCode, code: code)
        }
        guard case .object(let object) = try JSONDecoder().decode(KMAPIJSON.self, from: data),
              Set(object.keys) == ["ceremonyId", "options"],
              case .string(let ceremonyID)? = object["ceremonyId"], UUID(uuidString: ceremonyID) != nil,
              case .object(let options)? = object["options"], options.count <= 64 else { throw KMAPIError.invalidResponse }
        _ = try validatedPasskeyParameters(options)
        return .object(object)
    }

    private func nativeSend<T: Decodable>(_ method: String, _ path: String, body: Data? = nil,
        authorization: String? = nil, shape: KMAPIShape) async throws -> T {
        try Task.checkCancellation()
        guard path == "/api/native/config" || appAttest.isSupported else { throw KMAPIError.nativeUnsupported }
        var request = URLRequest(url: configuration.baseURL.appendingPathComponent(String(path.dropFirst())))
        request.httpMethod = method; request.httpBody = body; request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        let revision = credentialRevision
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(for: request) }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw KMAPIError.network
        }
        try Task.checkCancellation()
        guard revision == credentialRevision else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse, http.url == request.url, data.count <= 1024 * 1024,
              http.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "application/json" else { throw KMAPIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let code = try KMAPIValidation.decode(Failure.self, data: data, shape: .object(["error": .text(max: 100)])).error
            throw KMAPIError.from(status: http.statusCode, code: code)
        }
        return try KMAPIValidation.decode(T.self, data: data, shape: shape)
    }

    func accessToken(allowGuest: Bool = true) async throws -> String {
        try await nativeAccessToken(allowGuest: allowGuest)
    }

    private struct StoreKitTransactionBody: Encodable {
        let signedTransactionInfo: String
    }

    private static let storeKitTransactionResponseShape: KMAPIShape = .oneOf([
        .object([
            "synced": .boolean,
            "status": .values(["active", "in_grace_period", "in_billing_retry", "expired", "revoked"]),
            "expiresAt": .nullable(.integer()),
            "productId": .text(max: 128),
        ]),
        .object([
            "synced": .boolean,
            "reason": .values(["stale_owner_transfer", "owner_change_rate_limited", "stale_transaction"]),
        ]),
    ])

    /// Submits a verified StoreKit 2 JWS transaction to the Worker using the
    /// active Native session (account session if present, otherwise guest session).
    func submitStoreKitTransaction(jws: String) async throws -> KMStoreKitTransactionResponse {
        let trimmed = jws.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, jws.utf8.count <= 48 * 1024 else {
            throw KMAPIError.invalidRequest
        }
        let body = try KMAPIValidation.request(
            StoreKitTransactionBody(signedTransactionInfo: jws),
            shape: .object(["signedTransactionInfo": .text(max: 48 * 1024)])
        )
        let revision = credentialRevision
        if let accountAuthorization = try nativeSessionAuthorization(required: false) {
            do {
                let result: KMStoreKitTransactionResponse = try await nativeSend(
                    "POST",
                    "/api/native/storekit/transactions",
                    body: body,
                    authorization: accountAuthorization,
                    shape: Self.storeKitTransactionResponseShape
                )
                try validateStoreKitTransactionResponse(result)
                return result
            } catch KMAPIError.authenticationRequired {
                try requireCredentialRevision(revision)
                try credentials.write(nil, key: "session")
                try clearAccessToken()
            }
        }
        let guestRevision = credentialRevision
        let guestAuthorization = try nativeGuestAuthorization()
        do {
            let result: KMStoreKitTransactionResponse = try await nativeSend(
                "POST",
                "/api/native/storekit/transactions",
                body: body,
                authorization: guestAuthorization,
                shape: Self.storeKitTransactionResponseShape
            )
            try validateStoreKitTransactionResponse(result)
            return result
        } catch KMAPIError.authenticationRequired {
            try requireCredentialRevision(guestRevision)
            try credentials.write(nil, key: "guest")
            throw KMAPIError.nativeAuthenticationRequired
        }
    }

    private func nativeGuestAuthorization() throws -> String {
        let guest: NativeSessionResponse?
        do {
            guest = try credentials.read("guest").map { try KMJSON.decoder().decode(NativeSessionResponse.self, from: $0) }
        } catch {
            throw KMAPIError.credentialStorage
        }
        guard let guest, guest.expiresAt > Int(now().timeIntervalSince1970),
              guest.sessionToken.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else {
            throw KMAPIError.nativeAuthenticationRequired
        }
        return "Native \(guest.sessionToken)"
    }

    private func validateStoreKitTransactionResponse(_ response: KMStoreKitTransactionResponse) throws {
        if response.reason != nil && response.synced {
            throw KMAPIError.invalidResponse
        }
    }

    func usage(as identity: Identity = .account) async throws -> KMAIUsage {
        var authorization: String?
        if identity == .guest {
            let guest: NativeSessionResponse?
            do { guest = try credentials.read("guest").map { try KMJSON.decoder().decode(NativeSessionResponse.self, from: $0) } }
            catch { throw KMAPIError.credentialStorage }
            guard let guest, guest.expiresAt > Int(now().timeIntervalSince1970),
                  guest.sessionToken.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else { throw KMAPIError.nativeAuthenticationRequired }
            authorization = "Native \(guest.sessionToken)"
        } else {
            authorization = try nativeSessionAuthorization(required: true)
        }
        let result: KMAIUsage = try await send("GET", "/api/ai/usage", authorization: authorization, shape: KMAPIShapes.accountUsage)
        if let limit = result.limit {
            guard result.remaining == max(0, limit - result.used) else { throw KMAPIError.invalidResponse }
        } else {
            guard result.remaining == nil else { throw KMAPIError.invalidResponse }
        }
        return result
    }

    func readReceipt(image: KMRedactedReceiptImage, flowID: UUID = UUID()) async throws -> KMReceiptExtraction {
        let body = try imageBody(image.upload, flowID: flowID, maskingConfirmed: nil)
        let token = try await accessToken()
        let result: KMReceiptExtraction = try await send("POST", "/api/ai/gemini", body: body, authorization: "Bearer \(token)",
                                                         headers: ["X-KakeiMatch-Receipt-Schema": "2"], shape: KMAPIShapes.receipt)
        try KMAPIShapes.validateReceipt(result)
        return result
    }

    func readPayroll(image: KMMaskedPayrollImage, flowID: UUID = UUID()) async throws -> KMPayrollResponse {
        let body = try imageBody(image.upload, flowID: flowID, maskingConfirmed: true)
        let token = try await accessToken()
        return try await send("POST", "/api/ai/payroll", body: body, authorization: "Bearer \(token)", shape: KMAPIShapes.payroll)
    }

    /// The extraction must be the same validated Gemini output bound to this flow.
    /// Local learning runs first; only unresolved first-30 item indexes should be passed.
    func classify(extraction: KMReceiptExtraction, flowID: UUID, categories: [KMCategoryOption], itemIndexes: [Int]? = nil) async throws -> KMCategoryAnswers {
        try KMAPIValidation.flow(flowID); try KMAPIShapes.validateOptions(categories)
        // Do not accept callers' malformed domain values merely because Codable encoded them.
        _ = try KMAPIValidation.request(extraction, shape: KMAPIShapes.receipt.encodingShape)
        try KMAPIShapes.validateReceipt(extraction)
        let items = extraction.items.prefix(KMReceipt.maximumClassificationItems).map { KMCategoryRequest.Receipt.Item(name: String($0.name.trimmingCharacters(in: .whitespacesAndNewlines).utf16Prefix(200)), amountYen: $0.amountYen) }
        let merchant = extraction.merchant.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).utf16Prefix(200)) }
        guard merchant != nil || !items.isEmpty else { throw KMAPIError.invalidRequest }
        if let indexes = itemIndexes {
            guard !indexes.isEmpty, Set(indexes).count == indexes.count, indexes.allSatisfy({ (0..<items.count).contains($0) }) else { throw KMAPIError.invalidRequest }
        }
        let body = try KMAPIValidation.request(KMCategoryRequest(flowId: flowID.uuidString, receipt: .init(merchant: merchant, totalAmountYen: extraction.totalAmountYen, items: items), categories: categories, itemIndexes: itemIndexes), shape: KMAPIShapes.categoryRequest)
        let token = try await accessToken()
        let result: KMCategoryAnswers = try await send("POST", "/api/ai/jev", body: body, authorization: "Bearer \(token)", shape: KMAPIShapes.categoryAnswers)
        let expected = items.isEmpty ? ["category"] : (itemIndexes ?? Array(items.indices)).map { "item_\($0)" }
        guard Set(result.answers.keys) == Set(expected) else { throw KMAPIError.invalidResponse }
        let ids = Set(categories.map(\.id))
        for answer in result.answers.values {
            guard ids.contains(answer.choice), Set(answer.probabilities.keys) == ids,
                  abs(answer.probabilities.values.reduce(0, +) - 1) <= Decimal(string: "0.02")!,
                  answer.probabilities[answer.choice] == answer.probabilities.values.max() else { throw KMAPIError.invalidResponse }
        }
        return result
    }

    func suggestCategory(sourceCategoryName: String, categories: [KMCategoryOption], flowID: UUID = UUID()) async throws -> KMCategorySuggestion {
        try KMAPIValidation.flow(flowID); try KMAPIShapes.validateOptions(categories)
        let body = try KMAPIValidation.request(KMCategorySuggestionRequest(flowId: flowID.uuidString, sourceCategoryName: sourceCategoryName, categories: categories), shape: .object(["flowId": .text(max: 36), "sourceCategoryName": .text(max: 200), "categories": KMAPIShapes.categoryOptions]))
        let token = try await accessToken()
        let result: KMCategorySuggestion = try await send("POST", "/api/ai/category-suggestion", body: body, authorization: "Bearer \(token)", shape: .object(["categoryId": .nullable(.text(max: 128))]))
        guard result.categoryId == nil || categories.contains(where: { $0.id == result.categoryId }) else { throw KMAPIError.invalidResponse }
        return result
    }

    func clearAccessToken() throws {
        credentialRevision += 1; cachedToken = nil
        // Drop any in-flight enrollment tied to the old revision so post-logout calls do not join it.
        appAttestEnrollment?.task.cancel()
        appAttestEnrollment = nil
        try credentials.write(nil, key: "ai-token")
    }

    private func cache(_ token: KMAIToken, identity: Identity, revision: Int) throws -> String {
        guard revision == credentialRevision else { throw CancellationError() }
        let seconds = Int(now().timeIntervalSince1970)
        guard token.expiresAt > seconds, token.expiresAt <= seconds + 600,
              token.token.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else { throw KMAPIError.invalidResponse }
        cachedToken = (token, identity)
        return token.token
    }

    private func imageBody(_ image: KMUploadImage, flowID: UUID, maskingConfirmed: Bool?) throws -> Data {
        try KMAPIValidation.flow(flowID)
        return try JSONEncoder().encode(KMImageRequest(flowId: flowID.uuidString, imageBase64: image.data.base64EncodedString(), contentType: image.contentType, maskingConfirmed: maskingConfirmed))
    }

    private func send<T: Decodable>(_ method: String, _ path: String, body: Data? = nil, authorization: String? = nil,
                                    headers: [String: String] = [:], query: [URLQueryItem] = [], shape: KMAPIShape) async throws -> T {
        try Task.checkCancellation()
        if !appAttest.isSupported { throw KMAPIError.nativeUnsupported }
        var components = URLComponents(url: configuration.baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/api/native" + String(path.dropFirst(4)); components.queryItems = query.isEmpty ? nil : query
        var request = URLRequest(url: components.url!)
        request.httpMethod = method; request.httpBody = body; request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        var requestAuthorization = authorization
        if requestAuthorization == nil { requestAuthorization = try nativeSessionAuthorization(required: false) }
        request.setValue(requestAuthorization, forHTTPHeaderField: "Authorization")
        let revision = credentialRevision
        let data: Data; let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw KMAPIError.network
        }
        try Task.checkCancellation()
        guard revision == credentialRevision else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw KMAPIError.invalidResponse }
        if http.statusCode == 401, authorization?.hasPrefix("Bearer ") == true {
            try clearAccessToken()
        }
        guard data.count <= 1024 * 1024,
              http.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "application/json" else { throw KMAPIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let code = try KMAPIValidation.decode(Failure.self, data: data, shape: .object(["error": .text(max: 100)])).error
            throw KMAPIError.from(status: http.statusCode, code: code)
        }
        return try KMAPIValidation.decode(T.self, data: data, shape: shape)
    }
}

private extension String {
    func utf16Prefix(_ length: Int) -> String {
        // Never split a surrogate pair. JS .slice(0, 200) can; native rejects that edge instead.
        var result = ""
        for scalar in unicodeScalars {
            guard result.utf16.count + scalar.utf16.count <= length else { break }
            result.unicodeScalars.append(scalar)
        }
        return result
    }
}
