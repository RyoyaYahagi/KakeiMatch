import Foundation

/// Wording for AI failures on screens that are not the receipt reader. Each cause gets its own sentence so a
/// person can tell "wait a bit" from "use up for today" from "offline", instead of one catch-all line.
enum KMAIFailureMessage {
    static func message(_ error: KMAPIError, isGuest: Bool = false) -> String {
        switch error {
        case .nativeUnsupported: "この端末ではAI機能を利用できません。手で入力して続けられます。"
        case .guestLimitReached: "この接続からの利用が多いため、今日はこれ以上始められません。手で入力して続けられます。"
        case .quotaExceeded:
            isGuest ? "今日のAI利用（登録なしで1日3回）を使い切りました。明日の0時に戻ります。手で入力して続けられます。" : "AI利用上限に達しました。手動で入力できます。"
        case .rateLimited: "AIへの要求が集中しています。しばらく待つか、手動で入力してください。"
        case .invalidResponse: "AIの応答を確認できませんでした。もう一度お試しください。"
        case .notConfigured: "AI機能を現在利用できません。後でもう一度お試しください。"
        case .aiTemporarilyPaused, .providerUnavailable, .providerTimeout:
            "AI機能は一時的に利用できません。時間をおいて再度お試しください。手入力で続けられます。"
        case .authenticationRequired, .nativeAuthenticationRequired, .botCheckFailed:
            "AI機能を利用できませんでした。手で入力して続けられます。"
        case .invalidRequest: "送信できない内容でした。内容を確認して、もう一度お試しください。"
        default: "通信できないか、一時的に処理できませんでした。接続を確認して再試行してください。"
        }
    }

    /// The first AI use needs a guest session; every other failure is reported by cause.
    static func needsGuestStart(_ error: KMAPIError) -> Bool {
        error == .nativeAuthenticationRequired || error == .authenticationRequired
    }
}
