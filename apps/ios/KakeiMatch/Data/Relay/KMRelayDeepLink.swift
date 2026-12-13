import Foundation

/// リレーベース URL の検証（http/https のみ、ホスト必須、認証情報埋め込み禁止）
enum KMRelayURLValidator {
    static func validate(_ rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              let url = components.url
        else {
            return nil
        }
        return url
    }

    /// scheme + host + 実効ポート（http=80, https=443）で正規化したオリジン文字列を返す
    static func canonicalOrigin(for url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return nil
        }
        let defaultPort = (scheme == "https") ? 443 : 80
        let effectivePort = components.port ?? defaultPort
        return "\(scheme)://\(host):\(effectivePort)"
    }

    static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lo = canonicalOrigin(for: lhs), let ro = canonicalOrigin(for: rhs) else {
            return false
        }
        return lo == ro
    }

    static func isSameOrigin(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs else { return false }
        return isSameOrigin(lhs, rhs)
    }
}

/// DeepLink から渡されたペアリング要求（UI `.onChange` 検知用に一意 ID を保持）
struct KMRelayPairRequest: Equatable, Identifiable, Sendable {
    let id: UUID
    let relayURL: URL
    let token: String
    let tokenId: String?

    init(id: UUID = UUID(), relayURL: URL, token: String, tokenId: String? = nil) {
        self.id = id
        self.relayURL = relayURL
        self.token = token
        self.tokenId = tokenId
    }
}

/// セットアップ画面の入力バリデーションエラー
enum KMRelaySetupValidationError: Error, LocalizedError, Equatable, Sendable {
    case pendingRemoteDeletionBlocked
    case invalidRelayURL
    case missingOrInvalidE2EEKey
    case missingOrInvalidHMACSecret
    case pairingTokenRequiredForNewOrChangedHost

    var errorDescription: String? {
        switch self {
        case .pendingRemoteDeletionBlocked:
            return "以前のリレー上のデータ削除が未完了です。先に削除を再試行して完了させてください。"
        case .invalidRelayURL:
            return "有効な http/https のリレー URL を入力してください。"
        case .missingOrInvalidE2EEKey:
            return "Cloudflare Workers + D1 配置では有効な 32 バイト Base64 の E2EE 鍵が必要です。"
        case .missingOrInvalidHMACSecret:
            return "コマンド署名検証用の HMAC 秘密鍵（16 文字以上）を入力してください。"
        case .pairingTokenRequiredForNewOrChangedHost:
            return "新しい接続先または未ペアリングの接続先にはペアリングトークンが必要です。"
        }
    }
}

/// 検証済みのセットアップ入力（redeemPairing 実行と成功後の永続化にのみ使用）
struct KMRelaySetupValidatedInput: Equatable, Sendable {
    let relayURL: URL
    let pairingToken: String?
    let authToken: String?
    let e2eeKey: String?
    let hmacSecret: String
    let deploymentMode: KMRelayDeploymentMode
    let notificationTransport: KMRelayNotificationTransport
    let ntfyBaseURLString: String
    let ntfyTopic: String
}

/// セットアップ画面のローカルドラフト状態（ホスト変更・DeepLink 受信時に既存シークレットを自動クリア）
struct KMRelaySetupDraft: Equatable, Sendable {
    var relayURLInput: String = ""
    var pairingTokenInput: String = ""
    var authTokenInput: String = ""
    var e2eeKeyInput: String = ""
    var hmacSecretInput: String = ""
    var deploymentMode: KMRelayDeploymentMode = .homeHost
    var notificationTransport: KMRelayNotificationTransport = .ntfy
    var ntfyBaseURLString: String = "https://ntfy.sh"
    var ntfyTopic: String = ""
    var baselineOrigin: String?

    static func loaded(
        relayBaseURLString: String,
        authToken: String?,
        e2eeKey: String?,
        hmacSecret: String?,
        deploymentMode: KMRelayDeploymentMode,
        notificationTransport: KMRelayNotificationTransport,
        ntfyBaseURLString: String,
        ntfyTopic: String
    ) -> KMRelaySetupDraft {
        let origin = KMRelayURLValidator.validate(relayBaseURLString)
            .flatMap { KMRelayURLValidator.canonicalOrigin(for: $0) }
        return KMRelaySetupDraft(
            relayURLInput: relayBaseURLString,
            pairingTokenInput: "",
            authTokenInput: authToken ?? "",
            e2eeKeyInput: e2eeKey ?? "",
            hmacSecretInput: hmacSecret ?? "",
            deploymentMode: deploymentMode,
            notificationTransport: notificationTransport,
            ntfyBaseURLString: ntfyBaseURLString,
            ntfyTopic: ntfyTopic,
            baselineOrigin: origin
        )
    }

    /// DeepLink 受信時は攻撃先ホストへの既存トークン・鍵漏洩を防ぐためシークレット入力を強制クリアする
    mutating func applyDeepLink(_ request: KMRelayPairRequest) {
        relayURLInput = request.relayURL.absoluteString
        pairingTokenInput = request.token
        authTokenInput = ""
        e2eeKeyInput = ""
        hmacSecretInput = ""
        baselineOrigin = KMRelayURLValidator.canonicalOrigin(for: request.relayURL)
    }

    /// 手動でリレー URL を編集した際、オリジンが変化したら既存トークン・鍵をクリアする
    mutating func handleRelayURLChanged(_ newValue: String) {
        relayURLInput = newValue
        let newOrigin = KMRelayURLValidator.validate(newValue)
            .flatMap { KMRelayURLValidator.canonicalOrigin(for: $0) }
        if let baseline = baselineOrigin {
            if newOrigin != baseline {
                authTokenInput = ""
                e2eeKeyInput = ""
                hmacSecretInput = ""
                baselineOrigin = newOrigin
            }
        } else if let newOrigin {
            baselineOrigin = newOrigin
        }
    }

    func validateForSubmission(
        isCurrentlyPaired: Bool,
        existingRelayURL: URL?,
        pendingRemoteDeletion: Bool = false
    ) -> Result<KMRelaySetupValidatedInput, KMRelaySetupValidationError> {
        if pendingRemoteDeletion {
            return .failure(.pendingRemoteDeletionBlocked)
        }
        guard let url = KMRelayURLValidator.validate(relayURLInput) else {
            return .failure(.invalidRelayURL)
        }
        let trimmedE2EE = e2eeKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if deploymentMode.requiresE2EE {
            guard (try? KMRelayCrypto.parseKey(base64: trimmedE2EE)) != nil else {
                return .failure(.missingOrInvalidE2EEKey)
            }
        } else if !trimmedE2EE.isEmpty, (try? KMRelayCrypto.parseKey(base64: trimmedE2EE)) == nil {
            return .failure(.missingOrInvalidE2EEKey)
        }

        let trimmedHMAC = hmacSecretInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedHMAC.count >= 16 else {
            return .failure(.missingOrInvalidHMACSecret)
        }

        let trimmedPairing = pairingTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPairing.isEmpty {
            let canUpdateInPlace = isCurrentlyPaired
                && existingRelayURL.map { KMRelayURLValidator.isSameOrigin($0, url) } == true
            guard canUpdateInPlace else {
                return .failure(.pairingTokenRequiredForNewOrChangedHost)
            }
        }

        let trimmedAuth = authTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(KMRelaySetupValidatedInput(
            relayURL: url,
            pairingToken: trimmedPairing.isEmpty ? nil : trimmedPairing,
            authToken: trimmedAuth.isEmpty ? nil : trimmedAuth,
            e2eeKey: trimmedE2EE.isEmpty ? nil : trimmedE2EE,
            hmacSecret: trimmedHMAC,
            deploymentMode: deploymentMode,
            notificationTransport: notificationTransport,
            ntfyBaseURLString: ntfyBaseURLString,
            ntfyTopic: ntfyTopic
        ))
    }
}

/// KakeiMatch リレー用 URL Scheme パーサー（kakeimatch://pair, kakeimatch://approve, kakeimatch://relay/approve）
enum KMRelayDeepLink: Equatable, Sendable {
    case pair(relayURL: URL, token: String, tokenId: String?)
    case approve(commandId: String?)

    static func parse(_ url: URL) -> KMRelayDeepLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "kakeimatch"
        else {
            return nil
        }

        let host = components.host?.lowercased() ?? ""
        let pathSegments = components.path
            .split(separator: "/")
            .map { String($0).lowercased() }

        let queryItems = components.queryItems ?? []
        func queryValue(_ name: String) -> String? {
            guard let raw = queryItems.first(where: { $0.name == name })?.value else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        if (host == "pair" && pathSegments.isEmpty) || (host.isEmpty && pathSegments == ["pair"]) {
            guard let rawRelay = queryValue("relay"),
                  let relayURL = KMRelayURLValidator.validate(rawRelay),
                  let token = queryValue("token")
            else {
                return nil
            }
            return .pair(relayURL: relayURL, token: token, tokenId: queryValue("tokenId"))
        }

        let isApproveRoute =
            (host == "relay" && pathSegments == ["approve"]) ||
            (host == "approve" && pathSegments.isEmpty) ||
            (host.isEmpty && (pathSegments == ["approve"] || pathSegments == ["relay", "approve"]))

        if isApproveRoute {
            return .approve(commandId: queryValue("commandId"))
        }

        return nil
    }
}
