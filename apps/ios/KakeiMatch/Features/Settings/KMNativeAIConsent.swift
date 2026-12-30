import Foundation
import Observation

@MainActor @Observable
final class KMNativeAIConsent {
    enum Purpose: String, Sendable {
        case receipt
        case payroll
        case moneyForward
    }

    static let shared = KMNativeAIConsent()
    static let preferenceKey = "km.nativeAIConsent.disclosureVersion"
    static let unmaskedPreferenceKey = "km.nativeAIConsent.unmaskedDisclosureVersion"
    static let receiptMaskingStateKey = "km.nativeAIConsent.receiptMaskingState"
    static let payrollPreferenceKey = "km.nativeAIConsent.payrollDisclosureVersion"
    static let moneyForwardPreferenceKey = "km.nativeAIConsent.moneyForwardDisclosureVersion"
    // 説明文の内容が変わったら必ず上げる。hasConsented は保存値が現行版以上のときだけ真なので、
    // 上げないと旧文言に同意した端末が、新しい説明を見ないまま送信を続けてしまう。
    static let disclosureVersion = 5

    var isPresented = false
    var purpose: Purpose = .receipt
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
        hasConsented(purpose: .receipt, receiptMaskingEnabled: receiptMaskingEnabled)
    }

    func hasConsented(purpose: Purpose, receiptMaskingEnabled: Bool = true) -> Bool {
        switch purpose {
        case .receipt:
            let versionKey = receiptMaskingEnabled ? Self.preferenceKey : Self.unmaskedPreferenceKey
            guard defaults.integer(forKey: versionKey) >= Self.disclosureVersion else { return false }
            // Re-prompt whenever the user switches masking on ↔ off so actual behavior matches the disclosure wording.
            guard let storedState = defaults.object(forKey: Self.receiptMaskingStateKey) as? Bool else {
                return false
            }
            return storedState == receiptMaskingEnabled
        case .payroll:
            return defaults.integer(forKey: Self.payrollPreferenceKey) >= Self.disclosureVersion
        case .moneyForward:
            return defaults.integer(forKey: Self.moneyForwardPreferenceKey) >= Self.disclosureVersion
        }
    }

    var currentDisclosure: String {
        Self.disclosure(for: purpose, receiptMaskingEnabled: isReceiptMaskingEnabled)
    }

    func request(purpose: Purpose = .receipt, receiptMaskingEnabled: Bool = true, _ action: @escaping @MainActor () -> Void) {
        self.purpose = purpose
        isReceiptMaskingEnabled = receiptMaskingEnabled
        guard !hasConsented(purpose: purpose, receiptMaskingEnabled: receiptMaskingEnabled) else { action(); return }
        pendingAction = action
        isPresented = true
    }

    func accept() {
        guard isPresented else { return }
        switch purpose {
        case .receipt:
            let key = isReceiptMaskingEnabled ? Self.preferenceKey : Self.unmaskedPreferenceKey
            defaults.set(Self.disclosureVersion, forKey: key)
            defaults.set(isReceiptMaskingEnabled, forKey: Self.receiptMaskingStateKey)
        case .payroll:
            defaults.set(Self.disclosureVersion, forKey: Self.payrollPreferenceKey)
        case .moneyForward:
            defaults.set(Self.disclosureVersion, forKey: Self.moneyForwardPreferenceKey)
        }
        isPresented = false
        let action = pendingAction
        pendingAction = nil
        action?()
    }

    func decline() {
        isPresented = false
        pendingAction = nil
    }

    static func disclosure(for purpose: Purpose, receiptMaskingEnabled: Bool = true) -> String {
        switch purpose {
        case .receipt:
            return receiptDisclosure(maskingEnabled: receiptMaskingEnabled)
        case .payroll:
            return """
            同意すると、個人情報を隠した給与明細の画像をKakeiMatchのサーバー経由でGoogle Geminiへ送ります。拒否しても手入力で使い続けられます。

            この画面で確認・黒塗りした画像だけを送ります。

            この説明への同意は端末に保存します。説明の内容が変わったときは、次回の送信前に改めて確認します。
            """
        case .moneyForward:
            return """
            同意すると、取込元カテゴリ名と候補カテゴリをKakeiMatchのサーバー経由でGoogle Geminiへ送ります。拒否しても手動で選び続けられます。

            写真や取引の金額・店名は送りません。

            この説明への同意は端末に保存します。説明の内容が変わったときは、次回の送信前に改めて確認します。
            """
        }
    }

    static func disclosure(receiptMaskingEnabled: Bool) -> String {
        disclosure(for: .receipt, receiptMaskingEnabled: receiptMaskingEnabled)
    }

    private static func receiptDisclosure(maskingEnabled: Bool) -> String {
        let detail = maskingEnabled
            ? "カード番号・会員番号・口座番号・お客様番号などを端末内で隠した写真をGoogle Geminiへ送り、分類が必要な場合は店名・合計金額・品目名と各金額・候補カテゴリをGoogle Geminiにも送ります。電話番号は専用の隠す対象ではなく、形式によっては隠されずに送られます。"
            : "現在、マスキングはオフです。端末内での黒塗りと検査をせず、カード番号・会員番号・口座番号・お客様番号・電話番号などの個人情報を含め、写っている写真をそのままGoogle Geminiへ送ります。分類が必要な場合は店名・合計金額・品目名と各金額・候補カテゴリをGoogle Geminiにも送ります。"
        return """
        同意すると、レシートの情報をKakeiMatchのサーバー経由でGoogle Geminiへ送ります。拒否しても手入力で使い続けられます。

        \(detail)

        この説明への同意は端末に保存します。説明の内容やマスキング設定が変わったときは、次回の送信前に改めて確認します。
        """
    }

    static let disclosure = disclosure(for: .receipt, receiptMaskingEnabled: true)
}
