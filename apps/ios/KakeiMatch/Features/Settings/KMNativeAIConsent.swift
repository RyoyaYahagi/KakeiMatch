import Foundation
import Observation

@MainActor @Observable
final class KMNativeAIConsent {
    static let shared = KMNativeAIConsent()
    static let preferenceKey = "km.nativeAIConsent.disclosureVersion"
    static let unmaskedPreferenceKey = "km.nativeAIConsent.unmaskedDisclosureVersion"
    // 説明文の内容が変わったら必ず上げる。hasConsented は保存値が現行版以上のときだけ真なので、
    // 上げないと旧文言に同意した端末が、新しい説明を見ないまま送信を続けてしまう。
    static let disclosureVersion = 4

    var isPresented = false
    var isReceiptMaskingEnabled = true
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var pendingAction: (@MainActor () -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var hasConsented: Bool {
        defaults.integer(forKey: Self.preferenceKey) >= Self.disclosureVersion
    }

    var hasConsentedUnmasked: Bool {
        defaults.integer(forKey: Self.unmaskedPreferenceKey) >= Self.disclosureVersion
    }

    func hasConsented(receiptMaskingEnabled: Bool) -> Bool {
        receiptMaskingEnabled ? hasConsented : hasConsentedUnmasked
    }

    var currentDisclosure: String {
        Self.disclosure(receiptMaskingEnabled: isReceiptMaskingEnabled)
    }

    func request(receiptMaskingEnabled: Bool = true, _ action: @escaping @MainActor () -> Void) {
        isReceiptMaskingEnabled = receiptMaskingEnabled
        guard !hasConsented(receiptMaskingEnabled: receiptMaskingEnabled) else { action(); return }
        pendingAction = action
        isPresented = true
    }

    func accept() {
        guard isPresented else { return }
        let key = isReceiptMaskingEnabled ? Self.preferenceKey : Self.unmaskedPreferenceKey
        defaults.set(Self.disclosureVersion, forKey: key)
        isPresented = false
        let action = pendingAction
        pendingAction = nil
        action?()
    }

    func decline() {
        isPresented = false
        pendingAction = nil
    }

    static func disclosure(receiptMaskingEnabled: Bool) -> String {
        let receiptParagraph = receiptMaskingEnabled
            ? "レシート: カード番号・会員番号・口座番号・お客様番号などを端末内で隠した写真をGoogle Geminiへ送り、分類が必要な場合は店名・合計金額・品目名と各金額・候補カテゴリをGoogle Geminiにも送ります。電話番号は専用の隠す対象ではなく、形式によっては隠されずに送られます。"
            : "レシート（現在、マスキングはオフです）: 端末内での黒塗りと検査をせず、カード番号・会員番号・口座番号・お客様番号・電話番号などの個人情報を含め、写っている写真をそのままGoogle Geminiへ送ります。分類が必要な場合は店名・合計金額・品目名と各金額・候補カテゴリをGoogle Geminiにも送ります。"
        return """
        同意すると、次の情報をKakeiMatchのサーバー経由で外部AIへ送ります。拒否しても手入力で使い続けられます。

        \(receiptParagraph)
        給与明細: 個人情報を隠した画像をGoogle Geminiへ送ります。
        分類（MoneyForwardを含む）: 店名・金額・品目名と金額、または取込元カテゴリ名と候補カテゴリをGoogle Geminiへ送ります。

        この説明文の版への同意を端末に保存します。説明文の版やマスキング設定が変わると、次回の送信前に改めて確認します。
        """
    }

    static let disclosure = disclosure(receiptMaskingEnabled: true)
}
