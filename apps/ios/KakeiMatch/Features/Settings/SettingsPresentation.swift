import Foundation

struct KMSettingsRow: Identifiable, Equatable {
    enum Destination: Equatable {
        case unimplemented
        case theme
        case budget
        case recurring
        case categoryRules
        case categories
        case accounts
        case reconciliationAutoMatch
        case backup
        case relay
#if KM_PERSONAL
        case museExport
        case reconciliationAnalyticsRecording
        case reconciliationAnalytics
#endif
        case ai
        case receiptMasking
        case appInfo
        case copySupportId
    }

    let id: String
    let title: String
    var value: String? = nil
    var isDestructive = false
    var destination: Destination = .unimplemented
}

struct KMSettingsSection: Identifiable, Equatable {
    let title: String
    let rows: [KMSettingsRow]
    var footer: String? = nil
    var id: String { title }
}

/// PWA settings labels, ordering, and display conditions without view or storage access.
enum KMSettingsPresentation {
    static let themePreferenceKey = KMAppSettingsPreferences.themePreferenceKey
    static let backupReminderAge: TimeInterval = 30 * 24 * 60 * 60

    static let backupReminder = "△ 復旧に備えてバックアップを書き出してください。目安は最終書き出しから30日です。"
    static let settingsFooter = "家計簿と画像はこの端末に保存されます。"
    static let receiptMaskingFooter = "オフにすると、レシートの写真を送る前の黒塗りと検査をしません。カード番号などが写っていても、そのまま送られます。"

    static func themeLabel(_ preference: KMThemePreference) -> String {
        switch preference {
        case .light: "ライト"
        case .dark: "ダーク"
        case .system: "システム"
        }
    }

    /// Mirrors shouldRemindLocalExport: missing/invalid timestamps remind; future timestamps do not.
    static func shouldRemindBackup(lastExportAt: Date?, now: Date) -> Bool {
        guard let lastExportAt else { return true }
        let exported = lastExportAt.timeIntervalSince1970
        let current = now.timeIntervalSince1970
        guard exported.isFinite, current.isFinite else { return true }
        guard exported <= current else { return false }
        return current - exported >= backupReminderAge
    }

    static func reconciliationAutoMatchValue(requireSamePaymentSource: Bool) -> String {
        requireSamePaymentSource ? "支払元が一致したもの" : "従来どおり"
    }

#if KM_PERSONAL
    static func reconciliationAnalyticsRecordingValue(isEnabled: Bool) -> String {
        isEnabled ? "記録中" : "停止中"
    }
#endif

    static func normalizedSupportId(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func sections(theme: KMThemePreference, aiUsageValue: String? = nil,
                         reconciliationAutoMatchValue: String = "支払元が一致したもの",
                         supportId: String? = nil,
                         relayStatusValue: String? = nil) -> [KMSettingsSection] {
#if KM_PERSONAL
        return sections(theme: theme, aiUsageValue: aiUsageValue,
                        reconciliationAutoMatchValue: reconciliationAutoMatchValue,
                        supportId: supportId,
                        relayStatusValue: relayStatusValue,
                        reconciliationAnalyticsRecording: true)
#else
        return buildSections(theme: theme, aiUsageValue: aiUsageValue,
                             reconciliationAutoMatchValue: reconciliationAutoMatchValue,
                             supportId: supportId,
                             relayStatusValue: relayStatusValue)
#endif
    }

#if KM_PERSONAL
    static func sections(theme: KMThemePreference, aiUsageValue: String? = nil,
                         reconciliationAutoMatchValue: String = "従来どおり",
                         supportId: String? = nil,
                         relayStatusValue: String? = nil,
                         reconciliationAnalyticsRecording: Bool) -> [KMSettingsSection] {
        buildSections(theme: theme, aiUsageValue: aiUsageValue,
                      reconciliationAutoMatchValue: reconciliationAutoMatchValue,
                      supportId: supportId,
                      relayStatusValue: relayStatusValue,
                      analyticsSection: KMSettingsSection(
                          title: "分析用データ",
                          rows: [
                              .init(id: "settings.reconciliationAnalytics.recording",
                                    title: "照合の分析を記録する",
                                    destination: .reconciliationAnalyticsRecording),
                              .init(id: "settings.reconciliationAnalytics",
                                    title: "照合の分析",
                                    value: reconciliationAnalyticsRecordingValue(isEnabled: reconciliationAnalyticsRecording),
                                    destination: .reconciliationAnalytics),
                          ],
                          footer: "端末内だけに保存します。自動では送りません。"
                      ))
    }
#endif

    private static func buildSections(theme: KMThemePreference, aiUsageValue: String?,
                                      reconciliationAutoMatchValue: String,
                                      supportId: String?,
                                      relayStatusValue: String? = nil,
                                      analyticsSection: KMSettingsSection? = nil) -> [KMSettingsSection] {
        var appRows: [KMSettingsRow] = [
            .init(id: "settings.theme", title: "外観", value: themeLabel(theme), destination: .theme),
            .init(id: "settings.appInfo", title: "アプリ情報", value: "診断・ライセンス", destination: .appInfo),
        ]
        if let supportId = normalizedSupportId(supportId) {
            appRows.append(.init(id: "settings.supportId", title: "サポートID", value: supportId, destination: .copySupportId))
        }
        // The Muse export row exists only in the personal builds; Release has no entry for it.
        // 「原本の整理・全削除」は処理が未実装なので出さない。動かない入口は誤操作と不信のもとになる。
        var dataRows: [KMSettingsRow] = [
            .init(id: "settings.backup", title: "バックアップと復元", destination: .backup),
        ]
        if let relayStatusValue {
            dataRows.append(.init(id: "settings.relay", title: "AI リレー連携", value: relayStatusValue, destination: .relay))
        }
#if KM_PERSONAL
        dataRows.append(.init(id: "settings.museExport", title: "AIアシスタント向けの書き出し", destination: .museExport))
#endif
        var result: [KMSettingsSection] = [
            KMSettingsSection(title: "家計簿", rows: [
                .init(id: "settings.categoryRules", title: "分類ルール", destination: .categoryRules),
                .init(id: "settings.categories", title: "カテゴリ", destination: .categories),
                .init(id: "settings.accounts", title: "支払元", destination: .accounts),
                .init(id: "settings.reconciliationAutoMatch", title: "照合の自動一致",
                      value: reconciliationAutoMatchValue, destination: .reconciliationAutoMatch),
                .init(id: "settings.budget", title: "予算設定", destination: .budget),
                .init(id: "settings.recurring", title: "定期登録", destination: .recurring),
            ]),
            KMSettingsSection(title: "データ", rows: dataRows),
        ]
        if let analyticsSection {
            result.append(analyticsSection)
        }
        result.append(contentsOf: [
            KMSettingsSection(title: "写真の読み取り", rows: [
                .init(id: "settings.aiUsage", title: "利用状況", value: aiUsageValue, destination: .ai),
                .init(id: "settings.receiptMasking", title: "レシートのマスキング", destination: .receiptMasking),
            ], footer: receiptMaskingFooter),
            KMSettingsSection(title: "アプリ", rows: appRows),
        ])
        return result
    }
}

enum KMMasterPresentation {
    static let accountTypeOrder: [KMAccountType] = [.creditCard, .bank, .cash, .other]

    static func accountBalanceLabel(type: KMAccountType, balanceYen: Int) -> String {
        let amount = "¥\(abs(balanceYen).formatted())"
        if type == .creditCard { return balanceYen < 0 ? "差引未払額 \(amount)" : "差引預り額 \(amount)" }
        return "\(balanceYen < 0 ? "−" : "")\(amount)"
    }

    static func accountDetailBalanceLabel(type: KMAccountType, balanceYen: Int) -> String {
        if type == .creditCard { return accountBalanceLabel(type: type, balanceYen: balanceYen) }
        if balanceYen == 0 { return "¥0" }
        return "\(balanceYen < 0 ? "−" : "+")¥\(abs(balanceYen).formatted())"
    }
}
