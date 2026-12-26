import Foundation
import Testing
@testable import KakeiMatchCore

struct SettingsPresentationTests {
    /// The Muse export row exists only in the personal builds (KM_PERSONAL); the submitted Release build has none.
#if KM_PERSONAL
    private static let dataRowTitles = ["バックアップと復元", "レシート写真の整理", "AIアシスタント向けの書き出し"]
#else
    private static let dataRowTitles = ["バックアップと復元", "レシート写真の整理"]
#endif

    @Test func familySettingsSeparatesEverydayAndAdvancedRoutesAndKeepsReleaseRelayHidden() {
        let baseline = KMSettingsPresentation.sections(theme: .system, supportId: "sup_fixture", relayStatusValue: "有効")
        let ordinary = KMSettingsPresentation.familySections(from: baseline, advanced: false).flatMap(\.rows)
        let advanced = KMSettingsPresentation.familySections(from: baseline, advanced: true).flatMap(\.rows)
        #expect(ordinary.map(\.destination) == [.budget, .recurring, .categories, .accounts, .backup, .cleanup, .theme, .appInfo, .advanced])
        #expect(ordinary.first(where: { $0.destination == .accounts })?.detail == "口座の残高もここで見ます")
        #expect(advanced.prefix(5).map(\.destination) == [.photoPrivacy, .reconciliationAutoMatch, .categoryRules, .moneyForward, .copySupportId])
        #expect(!advanced.contains { $0.destination == .backup || $0.destination == .cleanup })
        #expect(!ordinary.contains { $0.destination == .relay || $0.destination == .ai || $0.destination == .receiptMasking })
#if KM_PERSONAL
        #expect(advanced.contains { $0.destination == .relay && $0.value == "有効" })
#else
        #expect(!advanced.contains { $0.destination == .relay })
#endif
    }

    @Test func settingRowsKeepPWAOrderAndExcludeAccountAndContactUI() throws {
        let sections = KMSettingsPresentation.sections(theme: .system)
#if KM_PERSONAL
        #expect(sections.map(\.title) == ["家計簿", "データ", "分析用データ", "写真の読み取り", "アプリ"])
        #expect(sections.map { $0.rows.map(\.title) } == [
            ["分類ルール", "カテゴリ", "支払元", "照合の自動一致", "予算設定", "定期登録"],
            Self.dataRowTitles,
            ["照合の分析を記録する", "照合の分析"],
            ["利用状況", "レシートのマスキング"],
            ["外観", "アプリ情報"],
        ])
#else
        #expect(sections.map(\.title) == ["家計簿", "データ", "写真の読み取り", "アプリ"])
        #expect(sections.map { $0.rows.map(\.title) } == [
            ["分類ルール", "カテゴリ", "支払元", "照合の自動一致", "予算設定", "定期登録"],
            Self.dataRowTitles,
            ["利用状況", "レシートのマスキング"],
            ["外観", "アプリ情報"],
        ])
#endif
        #expect(!sections.flatMap(\.rows).contains { $0.title.contains("同期") || $0.title.contains("ログイン") || $0.title.contains("お問い合わせ") })
        #expect(sections[0].rows[3].destination == .reconciliationAutoMatch)
        #expect(sections[0].rows[3].value == "支払元が一致したもの")
        let legacyMode = KMSettingsPresentation.sections(
            theme: .system,
            reconciliationAutoMatchValue: KMSettingsPresentation.reconciliationAutoMatchValue(requireSamePaymentSource: false))
        #expect(legacyMode[0].rows[3].value == "従来どおり")
        #expect(sections[1].rows[0].value == nil)
        #expect(sections[1].rows[1].id == "settings.cleanup")
        #expect(sections[1].rows[1].destination == .cleanup)
        #expect(!sections[1].rows[1].isDestructive)
#if KM_PERSONAL
        #expect(sections[1].rows[2].destination == .museExport)
        #expect(!sections[1].rows[2].isDestructive)
        let analyticsSection = try #require(sections.first { $0.title == "分析用データ" })
        #expect(analyticsSection.rows.map(\.id) == [
            "settings.reconciliationAnalytics.recording",
            "settings.reconciliationAnalytics",
        ])
        #expect(analyticsSection.rows[0].destination == .reconciliationAnalyticsRecording)
        #expect(analyticsSection.rows[1].destination == .reconciliationAnalytics)
        #expect(analyticsSection.rows[1].value == "記録中")
        #expect(analyticsSection.footer == "端末内だけに保存します。自動では送りません。")
#endif
        // 端末データの全削除は未実装のため出さない。レシート写真の整理は写真だけを扱う非破壊の入口。
        #expect(!sections.flatMap(\.rows).contains { $0.isDestructive || $0.title.contains("全削除") })
        let aiSection = try #require(sections.first { $0.title == "写真の読み取り" })
        #expect(aiSection.rows[0].destination == .ai)
        #expect(aiSection.rows[0].value == nil)
        #expect(aiSection.rows[1].id == "settings.receiptMasking")
        #expect(aiSection.rows[1].destination == .receiptMasking)
        #expect(aiSection.rows[1].value == nil)
        #expect(aiSection.footer == KMSettingsPresentation.receiptMaskingFooter)
        let appSection = try #require(sections.first { $0.title == "アプリ" })
        #expect(appSection.rows[0].value == "システム")
        #expect(appSection.rows[1].destination == .appInfo)
        #expect(!KMSettingsPresentation.settingsFooter.contains("ログアウト"))
    }

#if KM_PERSONAL
    @Test func reconciliationAnalyticsRecordingBindingReflectsDefaultsAndRowValue() throws {
        let suiteName = "km.test.settings.reconciliationAnalyticsRecording.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(defaults.object(forKey: KMReconciliationAnalysisRecording.defaultsKey) == nil)
        let initialEnabled = KMReconciliationAnalysisRecording.isEnabled(defaults: defaults)
        #expect(initialEnabled == true)
        let initialSections = KMSettingsPresentation.sections(
            theme: .system,
            reconciliationAnalyticsRecording: initialEnabled
        )
        let initialSection = try #require(initialSections.first { $0.title == "分析用データ" })
        #expect(initialSection.rows.map(\.id) == [
            "settings.reconciliationAnalytics.recording",
            "settings.reconciliationAnalytics",
        ])
        #expect(initialSection.rows[1].value == "記録中")

        KMReconciliationAnalysisRecording.setEnabled(false, defaults: defaults)
        #expect(defaults.object(forKey: KMReconciliationAnalysisRecording.defaultsKey) as? Bool == false)
        let disabledSections = KMSettingsPresentation.sections(
            theme: .system,
            reconciliationAnalyticsRecording: KMReconciliationAnalysisRecording.isEnabled(defaults: defaults)
        )
        let disabledSection = try #require(disabledSections.first { $0.title == "分析用データ" })
        #expect(disabledSection.rows[1].value == "停止中")
    }
#endif

    @Test func museExportRowExistsOnlyInPersonalBuilds() {
        let sections = KMSettingsPresentation.sections(theme: .system)
        let ids = sections[1].rows.map(\.id)
#if KM_PERSONAL
        #expect(ids == ["settings.backup", "settings.cleanup", "settings.museExport"])
        #expect(sections.contains { $0.title == "分析用データ" })
#else
        #expect(ids == ["settings.backup", "settings.cleanup"])
        #expect(!ids.contains("settings.museExport"))
        #expect(!sections.contains { $0.title == "分析用データ" })
#endif
    }

    @Test func supportIdRowIsHiddenWhenAbsentOrBlankAndAppendedWhenPresent() throws {
        for missing in [nil, "", "   \n\t "] {
            let sections = KMSettingsPresentation.sections(theme: .system, supportId: missing)
            let appSection = try #require(sections.first { $0.title == "アプリ" })
            #expect(appSection.rows.map(\.id) == ["settings.theme", "settings.appInfo"])
        }

        let sections = KMSettingsPresentation.sections(theme: .system, supportId: "  sup_12345  ")
        let appSection = try #require(sections.first { $0.title == "アプリ" })
        #expect(appSection.rows.map(\.id) == ["settings.theme", "settings.appInfo", "settings.supportId"])
        let supportRow = appSection.rows[2]
        #expect(supportRow.title == "サポートID")
        #expect(supportRow.value == "sup_12345")
        #expect(supportRow.destination == .copySupportId)
    }

    /// The toggle is part of the shared sections, so Release and Personal builds both show it.
    @Test func receiptMaskingRowIsInThePhotoReadingSectionAndExplainsOffInShortCopy() throws {
        let sections = KMSettingsPresentation.sections(theme: .system)
        let aiSection = try #require(sections.first { $0.title == "写真の読み取り" })
        #expect(aiSection.rows.map(\.title) == ["利用状況", "レシートのマスキング"])
        let footer = try #require(aiSection.footer)
        #expect(footer.contains("オフにすると"))
        #expect(footer.contains("黒塗り"))
        #expect(sections.filter { $0.footer == footer }.count == 1)
    }

    @Test func themeLabelsMatchPWAStateMeaning() {
        #expect(KMSettingsPresentation.themeLabel(.light) == "ライト")
        #expect(KMSettingsPresentation.themeLabel(.dark) == "ダーク")
        #expect(KMSettingsPresentation.themeLabel(.system) == "システム")
    }

    @Test func backupReminderMatchesPWAThirtyDayBoundary() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(KMSettingsPresentation.shouldRemindBackup(lastExportAt: nil, now: now))
        #expect(!KMSettingsPresentation.shouldRemindBackup(
            lastExportAt: now.addingTimeInterval(-KMSettingsPresentation.backupReminderAge + 1), now: now))
        #expect(KMSettingsPresentation.shouldRemindBackup(
            lastExportAt: now.addingTimeInterval(-KMSettingsPresentation.backupReminderAge), now: now))
        #expect(!KMSettingsPresentation.shouldRemindBackup(lastExportAt: now.addingTimeInterval(1), now: now))
        #expect(KMSettingsPresentation.shouldRemindBackup(
            lastExportAt: Date(timeIntervalSince1970: .nan), now: now))
    }
}
