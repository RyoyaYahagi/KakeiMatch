import Foundation
import Testing
@testable import KakeiMatch

struct AppInformationTests {
    @Test @MainActor func aiConsentMustBeAcceptedBeforeActionAndPersistsOnDevice() throws {
        let suiteName = "KMNativeAIConsentTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "km.nativeAIConsent.v1")
        let consent = KMNativeAIConsent(defaults: defaults)
        var actionCount = 0

        consent.request { actionCount += 1 }
        #expect(consent.isPresented)
        #expect(actionCount == 0)
        #expect(!consent.hasConsented)
        consent.decline()
        #expect(actionCount == 0)
        #expect(!consent.hasConsented)

        consent.request { actionCount += 1 }
        consent.accept()
        #expect(actionCount == 1)
        #expect(consent.hasConsented)
        #expect(defaults.integer(forKey: KMNativeAIConsent.preferenceKey) == KMNativeAIConsent.disclosureVersion)
        #expect(!consent.isPresented)

        let restored = KMNativeAIConsent(defaults: defaults)
        restored.request { actionCount += 1 }
        #expect(actionCount == 2)
        #expect(!restored.isPresented)
    }

    /// 版3までの説明文（マスキング設定に連動していない文言）に同意した端末が、版を上げた後も同意済みのまま
    /// 送信できてしまわないことを固定する。
    @Test @MainActor func consentGivenForPreviousDisclosureVersionIsAskedAgain() throws {
        let previousVersion = 3
        let suiteName = "KMNativeAIConsentTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(previousVersion, forKey: KMNativeAIConsent.preferenceKey)
        let consent = KMNativeAIConsent(defaults: defaults)
        var actionCount = 0

        #expect(KMNativeAIConsent.disclosureVersion == 4)
        #expect(!consent.hasConsented)
        consent.request { actionCount += 1 }
        #expect(consent.isPresented)
        #expect(actionCount == 0)

        consent.accept()
        #expect(actionCount == 1)
        #expect(!consent.isPresented)
        #expect(consent.hasConsented)
        #expect(defaults.integer(forKey: KMNativeAIConsent.preferenceKey) == KMNativeAIConsent.disclosureVersion)
    }

    /// マスキング無効時の同意文は黒塗り済みと誤認させず、マスクON同意とは別管理で再確認を求める。
    @Test @MainActor func unmaskedReceiptDisclosureExplainsUnmaskedSendAndRequiresSeparateConsent() throws {
        let suiteName = "KMNativeAIConsentTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let consent = KMNativeAIConsent(defaults: defaults)
        var maskedActions = 0
        var unmaskedActions = 0

        consent.request(receiptMaskingEnabled: true) { maskedActions += 1 }
        #expect(consent.isPresented)
        consent.accept()
        #expect(maskedActions == 1)
        #expect(consent.hasConsented)
        #expect(!consent.hasConsentedUnmasked)

        consent.request(receiptMaskingEnabled: false) { unmaskedActions += 1 }
        #expect(consent.isPresented)
        #expect(unmaskedActions == 0)
        let disclosure = consent.currentDisclosure
        #expect(disclosure.contains("マスキングはオフ"))
        #expect(disclosure.contains("黒塗りと検査をせず"))
        #expect(disclosure.contains("そのままGoogle Geminiへ送ります"))
        #expect(!disclosure.contains("端末内で隠した写真をGoogle Geminiへ送り"))

        consent.accept()
        #expect(unmaskedActions == 1)
        #expect(consent.hasConsentedUnmasked)
        #expect(defaults.integer(forKey: KMNativeAIConsent.unmaskedPreferenceKey) == KMNativeAIConsent.disclosureVersion)
    }

    // KMNativeAIConsent is @MainActor, so reading `disclosure` from a nonisolated test fails to compile.
    @Test @MainActor func receiptDisclosureDoesNotClaimPhoneNumbersAreMasked() {
        let disclosure = KMNativeAIConsent.disclosure
        #expect(!disclosure.contains("電話番号・カード番号などを端末内で隠した"))
        #expect(disclosure.contains("カード番号・会員番号・口座番号・お客様番号などを端末内で隠した"))
    }

    @Test @MainActor func receiptDisclosureStatesPhoneNumbersMayBeSentUnmasked() {
        let disclosure = KMNativeAIConsent.disclosure
        #expect(disclosure.contains("電話番号は専用の隠す対象ではなく"))
        #expect(disclosure.contains("形式によっては隠されずに送られます"))
    }

    @Test @MainActor func clearingDiagnosticsPreservesScreenAndNetwork() {
        let recorder = KMContactDiagnosticRecorder(now: { Date(timeIntervalSince1970: 1_800_000_000) })
        recorder.recordScreen(.settings)
        recorder.recordNetwork(false)
        #expect(!recorder.snapshot().events.isEmpty)
        recorder.clear()
        let snapshot = recorder.snapshot()
        #expect(snapshot.events.isEmpty)
        #expect(snapshot.currentScreen == "settings")
        #expect(snapshot.network == "offline")
    }

    /// The camera sheet is OS-provided UI inside this bundle. It follows the
    /// app development region, so "Use Photo" only becomes "写真を使用" when
    /// the bundle declares Japanese.
    @Test func systemProvidedCameraUsesJapanese() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "CFBundleDevelopmentRegion") as? String == "ja")
    }

    @Test func licenseResourcesAreBundled() throws {
        for resource in ["ActualLicense", "ThirdPartyLicenses"] {
            let url = try #require(Bundle.main.url(forResource: resource, withExtension: "txt"))
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(text.contains("MIT License"))
            #expect(text.contains("Permission is hereby granted"))
        }
    }
}
