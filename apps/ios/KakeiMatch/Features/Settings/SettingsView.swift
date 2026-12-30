import SwiftUI
import UIKit

private enum KMSettingsPage: Equatable {
    case root
    case advanced
    case photoPrivacy
    case theme
    case budget
    case recurring
    case categoryRules
    case categories
    case accounts
    case reconciliationAutoMatch
    case backup
    case cleanup
    case relay
#if KM_PERSONAL
    case museExport
    case reconciliationAnalytics
#endif
    case ai
    case appInfo
}

struct SettingsView: View {
    var initialBudgetMonth: KMYearMonth? = nil
    var initialAccounts = false
    var initialBackup = false
    var initialRecurring = false
    var onBudgetBack: () -> Void = {}
    var onAccountsBack: () -> Void = {}
    var onBackupBack: () -> Void = {}
    var onRecurringBack: () -> Void = {}
    var onOpenMoneyForward: () -> Void = {}
    var onOpenBudgetCategory: ((KMYearMonth, String) -> Void)? = nil
    var onDataRestored: () -> Void = {}
    var onImagesCleaned: () -> Void = {}
    @Environment(\.repositories) private var repositories
    @State private var model = KMSettingsModel()
    @State private var auth = KMNativeAuthModel()
    @State private var page = KMSettingsPage.root
    @State private var supportIdCopied = false
    @State private var confirmsDisablingMasking = false
#if KM_PERSONAL
    @AppStorage(KMReconciliationAnalysisRecording.defaultsKey) private var recordsReconciliationAnalysis = true
#endif

    init(initialBudgetMonth: KMYearMonth? = nil, initialAccounts: Bool = false, initialBackup: Bool = false, initialRecurring: Bool = false,
         onBudgetBack: @escaping () -> Void = {}, onAccountsBack: @escaping () -> Void = {},
         onBackupBack: @escaping () -> Void = {},
         onRecurringBack: @escaping () -> Void = {},
         onOpenMoneyForward: @escaping () -> Void = {},
         onOpenBudgetCategory: ((KMYearMonth, String) -> Void)? = nil,
         onDataRestored: @escaping () -> Void = {},
         onImagesCleaned: @escaping () -> Void = {}) {
        self.initialBudgetMonth = initialBudgetMonth
        self.initialAccounts = initialAccounts
        self.initialBackup = initialBackup
        self.initialRecurring = initialRecurring
        self.onBudgetBack = onBudgetBack
        self.onAccountsBack = onAccountsBack
        self.onBackupBack = onBackupBack
        self.onRecurringBack = onRecurringBack
        self.onOpenMoneyForward = onOpenMoneyForward
        self.onOpenBudgetCategory = onOpenBudgetCategory
        self.onDataRestored = onDataRestored
        self.onImagesCleaned = onImagesCleaned
        let initialPage: KMSettingsPage = initialAccounts ? .accounts
            : initialBackup ? .backup
            : initialRecurring ? .recurring
            : (initialBudgetMonth == nil ? .root : .budget)
        _page = State(initialValue: initialPage)
    }

    var body: some View {
        Group {
            switch page {
            case .root: settingsRoot
            case .advanced: advancedSettings
            case .photoPrivacy: photoPrivacySettings
            case .theme: themePage
            case .reconciliationAutoMatch: reconciliationAutoMatchPage
            case .appInfo: KMAppInformationView(onBack: { page = .root })
            case .budget: KMBudgetView(initialMonth: initialBudgetMonth,
                onBack: { page = .root; onBudgetBack() }, onOpenCategorySearch: onOpenBudgetCategory)
            case .recurring: KMRecurringView(onBack: { page = .root; onRecurringBack() })
            case .categoryRules: KMMasterManagementView(initialPage: .rules, onBack: { page = .advanced })
            case .categories: KMMasterManagementView(initialPage: .categories, onBack: { page = .root })
            case .accounts: KMMasterManagementView(initialPage: .accounts, onBack: { page = .root; onAccountsBack() })
            case .backup: KMBackupView(onBack: { page = .root; onBackupBack() }, onDataRestored: {
                Task { await model.load(repositories) }
                onDataRestored()
            })
            case .cleanup: KMReceiptImageCleanupView(onBack: { page = .root }, onImagesCleaned: onImagesCleaned)
            case .relay:
#if KM_PERSONAL
                KMRelayHubView(onBack: { page = .advanced })
#else
                EmptyView()
#endif
#if KM_PERSONAL
            case .museExport: KMMuseExportView(now: museExportNow, onBack: { page = .advanced })
            case .reconciliationAnalytics: KMReconciliationAnalyticsView(onBack: { page = .advanced })
#endif
            case .ai: KMNativeAuthView(model: auth, onBack: { page = .photoPrivacy })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            if !model.loaded { await model.load(repositories) }
            await auth.refresh()
        }
        .onChange(of: page) { _, value in
            guard value == .root || value == .advanced || value == .photoPrivacy else { return }
            supportIdCopied = false
            Task { await auth.refresh() }
        }
        .onChange(of: auth.supportId) { _, _ in
            supportIdCopied = false
        }
    }

#if KM_PERSONAL
    /// UI fixtures keep the bundled reference date; a normal launch uses the real clock so a
    /// screen opened after a month or year rollover does not show the launch month as "today".
    private var museExportNow: () -> Date {
        guard let repositories, repositories.fixtureName != nil else { return { Date() } }
        let reference = repositories.referenceDate
        return { KMFixtureClock.now(reference: reference) }
    }
#endif

    private var baselineSections: [KMSettingsSection] {
        let autoMatch = KMSettingsPresentation.reconciliationAutoMatchValue(
            requireSamePaymentSource: model.settings.requireSamePaymentSourceForAutoMatch)
#if KM_PERSONAL
        let relayStatus: String = {
            if !KMRelayConfigurationStore.shared.isPaired { return "未設定" }
            if KMRelayPermissionStore.shared.killSwitchEnabled { return "一時停止" }
            return KMRelayPermissionStore.shared.consentEnabled ? "有効" : "未同意"
        }()
        return KMSettingsPresentation.sections(theme: model.settings.theme, aiUsageValue: auth.settingsRowValue,
            reconciliationAutoMatchValue: autoMatch, supportId: auth.supportId, relayStatusValue: relayStatus,
            reconciliationAnalyticsRecording: recordsReconciliationAnalysis)
#else
        return KMSettingsPresentation.sections(theme: model.settings.theme, aiUsageValue: auth.settingsRowValue,
            reconciliationAutoMatchValue: autoMatch, supportId: auth.supportId)
#endif
    }

    private var settingsRoot: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("設定")
                .font(KMTypography.body(22, weight: .black))
                .foregroundStyle(KMColor.text)
                .padding(.vertical, KMSpacing.space2)
                .accessibilityAddTraits(.isHeader)
            settingsSections(KMSettingsPresentation.familySections(from: baselineSections, advanced: false))
            Text(KMSettingsPresentation.settingsFooter)
                .font(KMTypography.note)
                .foregroundStyle(KMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, KMSpacing.space1)
                .padding(.vertical, KMSpacing.space4)
                .accessibilityIdentifier("settings.footer")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.screen")
    }

    private var advancedSettings: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            familySettingsBack("詳しい設定", to: .root)
            Text("家族が管理するときに使います。ふだんは開かなくて大丈夫です。")
                .font(KMTypography.note).foregroundStyle(KMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            settingsSections(KMSettingsPresentation.familySections(from: baselineSections, advanced: true))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.advanced.screen")
    }

    private var photoPrivacySettings: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            familySettingsBack("写真の読み取り", to: .advanced)
            settingsSections(baselineSections.filter { $0.title == "写真の読み取り" }.map {
                KMSettingsSection(title: "", rows: $0.rows, footer: $0.footer)
            })
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.photoPrivacy.screen")
        .alert("レシートのマスキングをオフにしますか？", isPresented: $confirmsDisablingMasking) {
            Button("オフにする", role: .destructive) { Task { await model.setReceiptMaskingEnabled(false) } }
            Button("キャンセル", role: .cancel) {}
        } message: { Text(KMSettingsPresentation.receiptMaskingFooter) }
    }

    private func familySettingsBack(_ title: String, to destination: KMSettingsPage) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            Button { page = destination } label: {
                HStack(spacing: KMSpacing.space1) {
                    KMIcon(name: "chevronLeft", size: 18)
                    Text(destination == .root ? "設定へ戻る" : "詳しい設定へ戻る")
                }
            }
            .buttonStyle(KMButtonStyle(role: .text))
            .accessibilityIdentifier("settings.back")
            Text(title).font(KMTypography.body(22, weight: .black))
                .foregroundStyle(KMColor.text).accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(destination == .root ? "settings.advanced.title" : "settings.photoPrivacy.title")
        }
    }

    private func settingsSections(_ sections: [KMSettingsSection]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(sections) { section in
                if !section.title.isEmpty {
                    Text(section.title)
                        .font(KMTypography.body(13, weight: .bold))
                        .foregroundStyle(KMColor.muted)
                        .padding(.horizontal, KMSpacing.space1)
                        .padding(.top, KMSpacing.space5)
                        .padding(.bottom, KMSpacing.space2)
                        .accessibilityAddTraits(.isHeader)
                }

                if section.rows.contains(where: { $0.destination == .backup }),
                   KMSettingsPresentation.shouldRemindBackup(lastExportAt: model.settings.lastBackupSavedAt, now: Date()) {
                    Text(KMSettingsPresentation.backupReminder)
                        .font(KMTypography.body(14))
                        .foregroundStyle(KMColor.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, KMSpacing.space3)
                        .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
                        .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
                        .accessibilityIdentifier("backup-reminder")
                }

                VStack(spacing: 0) {
                    Rectangle().fill(KMColor.border).frame(height: 1)
                    ForEach(Array(section.rows.enumerated()), id: \.element.id) { index, row in
                        settingsRow(row)
                        if index < section.rows.count - 1 {
                            Rectangle().fill(KMColor.border).frame(height: 1)
                        }
                    }
                    Rectangle().fill(KMColor.border).frame(height: 1)
                }
                if let footer = section.footer {
                    Text(footer)
                        .font(KMTypography.note)
                        .foregroundStyle(KMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, KMSpacing.space1)
                        .padding(.top, KMSpacing.space2)
                }
                if section.rows.contains(where: { $0.destination == .receiptMasking }),
                   let error = model.receiptMaskingError {
                    Text(error)
                        .font(KMTypography.note)
                        .foregroundStyle(KMColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, KMSpacing.space1)
                        .padding(.top, KMSpacing.space1)
                        .accessibilityIdentifier("settings.receiptMasking.error")
                }
            }

        }
    }

    @ViewBuilder
    private func settingsRow(_ row: KMSettingsRow) -> some View {
        if row.destination == .receiptMasking {
            Toggle(isOn: Binding(
                get: { model.settings.receiptMaskingEnabled },
                set: { enabled in
                    if enabled { Task { await model.setReceiptMaskingEnabled(true) } }
                    else if model.settings.receiptMaskingEnabled { confirmsDisablingMasking = true }
                }
            )) {
                Text(row.title)
                    .font(KMTypography.text)
                    .foregroundStyle(KMColor.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .tint(KMColor.primary)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .accessibilityIdentifier(row.id)
        } else {
            settingsDestinationRow(row)
        }
    }

    @ViewBuilder
    private func settingsDestinationRow(_ row: KMSettingsRow) -> some View {
#if KM_PERSONAL
        if row.destination == .reconciliationAnalyticsRecording {
            Toggle(isOn: $recordsReconciliationAnalysis) {
                Text(row.title)
                    .font(KMTypography.text)
                    .foregroundStyle(KMColor.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .tint(KMColor.primary)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .accessibilityIdentifier(row.id)
        } else {
            settingsButtonRow(row)
        }
#else
        settingsButtonRow(row)
#endif
    }

    private func settingsButtonRow(_ row: KMSettingsRow) -> some View {
        Button {
            switch row.destination {
            case .theme: page = .theme
            case .reconciliationAutoMatch: page = .reconciliationAutoMatch
            case .budget: page = .budget
            case .recurring: page = .recurring
            case .categoryRules: page = .categoryRules
            case .categories: page = .categories
            case .accounts: page = .accounts
            case .backup: page = .backup
            case .cleanup: page = .cleanup
            case .relay:
#if KM_PERSONAL
                page = .relay
#else
                break
#endif
#if KM_PERSONAL
            case .museExport: page = .museExport
            case .reconciliationAnalyticsRecording: break
            case .reconciliationAnalytics: page = .reconciliationAnalytics
#endif
            case .ai: page = .ai
            case .advanced: page = .advanced
            case .photoPrivacy: page = .photoPrivacy
            case .moneyForward: onOpenMoneyForward()
            case .receiptMasking: break
            case .appInfo: page = .appInfo
            case .copySupportId:
                if let value = row.value {
                    UIPasteboard.general.string = value
                    supportIdCopied = true
                }
            case .unimplemented: break
            }
        } label: {
            if row.destination == .copySupportId, let value = row.value {
                VStack(alignment: .leading, spacing: KMSpacing.space1) {
                    HStack(spacing: KMSpacing.space2) {
                        VStack(alignment: .leading, spacing: KMSpacing.space1) {
                            Text(row.title)
                                .font(KMTypography.text)
                                .foregroundStyle(KMColor.text)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            if let detail = row.detail {
                                Text(detail).font(KMTypography.note).foregroundStyle(KMColor.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: KMSpacing.space2)
                        Text(supportIdCopied ? "コピーしました" : "コピー")
                            .font(KMTypography.body(14, weight: .medium))
                            .foregroundStyle(supportIdCopied ? KMColor.success : KMColor.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(value)
                        .font(KMTypography.number(13, weight: .regular))
                        .foregroundStyle(KMColor.muted)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, KMSpacing.space2)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .contentShape(Rectangle())
            } else {
                HStack(spacing: KMSpacing.space2) {
                    Text(row.title)
                        .font(KMTypography.text)
                        .foregroundStyle(row.isDestructive ? KMColor.danger : KMColor.text)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: KMSpacing.space2)
                    if let value = row.value {
                        Text(value)
                            .font(KMTypography.body(14))
                            .foregroundStyle(KMColor.muted)
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(row.id == "settings.theme" ? "theme-row-value" : row.id)
                    }
                    Text("›")
                        .font(KMTypography.body(22, weight: .regular))
                        .foregroundStyle(KMColor.muted)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(row.id)
        .accessibilityHint(row.destination == .unimplemented ? "移動先は別の画面の実装待ちです。" : row.destination == .copySupportId ? "タップしてサポートIDをコピーします" : "")
    }

    private var themePage: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            settingsBackButton(to: .root)
            Text("外観")
                .font(KMTypography.heading)
                .foregroundStyle(KMColor.text)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("settings-page-theme-title")

            Text("表示モード")
                .font(KMTypography.body(14))
                .foregroundStyle(KMColor.text)
                .padding(.top, KMSpacing.space2)

            Picker("表示モード", selection: Binding(
                get: { model.settings.theme },
                set: { selected in Task { await model.setTheme(selected) } }
            )) {
                ForEach(KMThemePreference.allCases, id: \.rawValue) { preference in
                    Text(KMSettingsPresentation.themeLabel(preference)).tag(preference)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .padding(.horizontal, KMSpacing.space3)
            .background(KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.md))
            .overlay(RoundedRectangle(cornerRadius: KMRadius.md).stroke(KMColor.borderStrong, lineWidth: 1))
            .accessibilityLabel("表示モード")
            .accessibilityIdentifier("theme-preference")

            Text("「システム」は端末の外観設定に合わせて切り替えます。この設定はこの端末に保存されます。")
                .font(KMTypography.note)
                .foregroundStyle(KMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("theme-description")

            if let error = model.error {
                Text(error)
                    .font(KMTypography.note)
                    .foregroundStyle(KMColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("theme-status")
            }
            Spacer(minLength: 0)
        }
    }

    private var reconciliationAutoMatchPage: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            settingsBackButton(to: .advanced)
            Text("照合の自動一致")
                .font(KMTypography.heading)
                .foregroundStyle(KMColor.text)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("settings-page-reconciliation-title")

            Toggle("支払元が一致した記録だけ自動で一致させる", isOn: Binding(
                get: { model.settings.requireSamePaymentSourceForAutoMatch },
                set: { enabled in Task { await model.setRequireSamePaymentSourceForAutoMatch(enabled) } }
            ))
            .tint(KMColor.primary)
            .frame(minHeight: KMLayout.minimumHit)
            .accessibilityIdentifier("reconciliation-auto-match-toggle")

            Text("オフのときは、金額・日付・店名が合えば自動で一致させます。オンにすると、支払元が一致した記録だけを自動で一致させ、ほかは確認へ回します。候補の表示と手動の照合は変わりません。変更は次に照合したときに反映されます。")
                .font(KMTypography.note)
                .foregroundStyle(KMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("reconciliation-auto-match-description")

            if let error = model.error {
                Text(error)
                    .font(KMTypography.note)
                    .foregroundStyle(KMColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("reconciliation-auto-match-status")
            }
            Spacer(minLength: 0)
        }
    }

    private func settingsBackButton(to destination: KMSettingsPage) -> some View {
        Button { page = destination } label: {
            HStack(spacing: 2) {
                KMIcon(name: "chevronLeft", size: 20)
                Text(destination == .root ? "設定" : "詳しい設定")
            }
            .frame(minHeight: KMLayout.minimumHit)
        }
        .buttonStyle(KMButtonStyle(role: .text))
        .accessibilityLabel(destination == .root ? "設定へ戻る" : "詳しい設定へ戻る")
        .accessibilityIdentifier("settings.back")
    }
}

#if DEBUG
#Preview { KMFixturePreview("migration") { SettingsView() } }
#endif
