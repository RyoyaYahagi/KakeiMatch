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
