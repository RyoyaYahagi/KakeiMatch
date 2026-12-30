import SwiftUI
import UIKit

struct AppShell: View {
    @State private var tab: KMTab = .home
    @State private var showsChooser = false
    @State private var entry: KMEntryDestination? = nil
    @State private var registration: KMRegistration?
    @State private var nextExpense: KMEntryInitialValues?
    @State private var entryInitialValues: KMEntryInitialValues?
    @State private var entryReceiptID: String?
    @State private var budgetRouteMonth: KMYearMonth?
    @State private var settingsAccountsRoute = false
    @State private var settingsBackupRoute = false
    @State private var settingsRecurringRoute = false
    @State private var recordsInitialRoute: KMRecordsInitialRoute?
    @State private var recordsRefreshToken = 0
    @State private var deletionNotice = KMDeletionNoticeModel()
    @State private var moneyForwardRoute = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.repositories) private var repositories
    @State private var reviewCount = 0
    @State private var hasUnreconciledStatements = false
    @State private var reviewCountGeneration = 0
    @State private var reviewCountError: String?
    @State private var recurringFailure: String?
    @State private var homeRevision = 0
    @AppStorage(KMAppSettingsPreferences.themePreferenceKey) private var themePreferenceRaw = KMThemePreference.system.rawValue
    @State private var networkMonitor = KMNetworkMonitor()
    @State private var recordedInitialDiagnostic = false
    @State private var aiConsent = KMNativeAIConsent.shared
    @State private var aiUsage = KMNativeAuthModel()
#if KM_PERSONAL
    @State private var relayCoordinator = KMRelayApprovalCoordinator.shared
#endif
    @State private var unsavedWork = KMUnsavedWork()
    @State private var leaveBlocker: KMLeaveBlocker?
    @State private var pendingLeave: (@MainActor () -> Void)?
    @State private var showsLeaveAlert = false

    var body: some View {
        ZStack {
            KMColor.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                deletionFeedback
                if let entry {
                    VStack(spacing: 0) {
                        if let reviewCountError {
                            KMBanner(status: .danger, title: "確認の件数を読み込めませんでした", detail: reviewCountError)
                                .accessibilityIdentifier("shell.reviewCountError")
                                .padding(.horizontal, KMSpacing.space4)
                        }
                        if let recurringFailure {
                            KMBanner(status: .danger, title: "定期登録を確認してください", detail: recurringFailure)
                                .accessibilityIdentifier("shell.recurringFailure")
                                .padding(.horizontal, KMSpacing.space4)
                        }
                        HStack {
                            Button(entryReceiptID == nil ? "キャンセル" : "確認一覧へ戻る") { cancelEntry() }
                                .buttonStyle(KMButtonStyle(role: .text))
                                .accessibilityIdentifier(entryReceiptID == nil ? "entry.cancel" : "records.pendingBackButton")
                            Spacer()
                        }
                        .padding(.horizontal, KMSpacing.space4)
                        entryScreen(entry)
                    }
                    .padding(.bottom, KMSpacing.space8)
                    .frame(maxWidth: KMLayout.contentMax, alignment: .leading)
                    .frame(maxWidth: .infinity)
                } else {
                    // The import screen pins its actions with safeAreaInset, so it needs its own
                    // scroll view instead of the shared ScrollView. Keep the settings page alive
                    // underneath so going back returns to the advanced settings page.
                    ZStack(alignment: .top) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: KMSpacing.space3) {
                                if let reviewCountError {
                                    KMBanner(status: .danger, title: "確認の件数を読み込めませんでした", detail: reviewCountError)
                                        .accessibilityIdentifier("shell.reviewCountError")
                                }
                                if let recurringFailure {
                                    KMBanner(status: .danger, title: "定期登録を確認してください", detail: recurringFailure)
                                        .accessibilityIdentifier("shell.recurringFailure")
                                }
                                if let entry {
                                    HStack {
                                        Button("キャンセル") { cancelEntry() }
                                            .buttonStyle(KMButtonStyle(role: .text))
                                            .accessibilityIdentifier("entry.cancel")
                                        Spacer()
                                    }
                                    entryScreen(entry)
                                } else {
                                    switch tab {
                                    case .home: HomeView(onNavigate: { tab = $0 }, onOpenBudget: { month in
                                        budgetRouteMonth = month
                                        settingsAccountsRoute = false
                                        settingsBackupRoute = false
                                        tab = .settings
                                    }, onOpenMonthRecords: { month in
                                        recordsInitialRoute = .search(.forMonth(month))
                                        tab = .records
                                    }, confirmationCount: reviewCount,
                                       hasUnreconciledStatements: hasUnreconciledStatements,
                                       onOpenRecord: { id in
                                        recordsInitialRoute = .detail(id)
                                        tab = .records
                                    })
                                    // Home loads once on appear, so a catch-up that finishes later needs a new identity to be shown.
                                    .id(homeRevision)
                                    case .records: RecordsView(refreshToken: recordsRefreshToken,
                                        initialRoute: recordsInitialRoute,
                                        onConsumeInitialRoute: { route in
                                            if recordsInitialRoute == route { recordsInitialRoute = nil }
                                        },
                                        onDeleted: { deletionNotice.show($0) },
                                        registration: $registration,
                                        onContinue: { values in
                                            nextExpense = values
                                            entry = .expense
                                        },
                                        onChoose: { showsChooser = true },
                                        onUndo: { Task { await refreshReviewCount() } })
                                    case .reconciliation: ReconciliationView(onCreateRecord: { initialValues in
                                        entryReceiptID = nil
                                        entryInitialValues = initialValues
                                        entry = .expense
                                    }, onOpenBackup: {
                                        budgetRouteMonth = nil
                                        settingsAccountsRoute = false
                                        settingsBackupRoute = true
                                        tab = .settings
                                    }, onOpenReceipt: { id in
                                        entryInitialValues = nil
                                        entryReceiptID = id
                                        entry = .receipt
                                    }, onInboxChanged: { Task { await refreshReviewCount() } })
                                    case .settings: SettingsView(initialBudgetMonth: budgetRouteMonth,
                                        initialAccounts: settingsAccountsRoute,
                                        initialBackup: settingsBackupRoute,
                                        initialRecurring: settingsRecurringRoute,
                                        onBudgetBack: {
                                            if budgetRouteMonth != nil { tab = .home }
                                            budgetRouteMonth = nil
                                        },
                                        onAccountsBack: { settingsAccountsRoute = false },
                                        onBackupBack: { settingsBackupRoute = false },
                                        onRecurringBack: { settingsRecurringRoute = false },
                                        onOpenMoneyForward: { moneyForwardRoute = true },
                                        onOpenBudgetCategory: { month, categoryID in
                                            budgetRouteMonth = nil
                                            recordsInitialRoute = .search(.forCategory(categoryID, in: month))
                                            tab = .records
                                        },
                                        onDataRestored: { Task { await runRecurringCatchUp() } },
                                        onImagesCleaned: { recordsRefreshToken += 1 })
                                    }
                                }
                    }
                            // On portrait iPhones the OS top inset already exceeds 16pt:
                            // PWA main uses max(16px, safe-area-inset-top), not their sum.
                            .padding(.horizontal, KMSpacing.space4)
                            .padding(.bottom, KMSpacing.space8)
                            .frame(maxWidth: KMLayout.contentMax, alignment: .leading)
                            .frame(maxWidth: .infinity)
                        }
                        .opacity(moneyForwardRoute ? 0 : 1)
                        .allowsHitTesting(!moneyForwardRoute)
                        .accessibilityHidden(moneyForwardRoute)

                        if moneyForwardRoute {
                            KMMoneyForwardView(onBack: { moneyForwardRoute = false })
                                .padding(.horizontal, KMSpacing.space4)
                                .frame(maxWidth: KMLayout.contentMax, alignment: .leading)
                                .frame(maxWidth: .infinity)
                                .background(KMColor.bg)
                        }
                    }
                }
                KMBottomNavigation(selection: Binding(get: { tab }, set: { destination in
                    // 記録タブを選び直すだけなら詳細は残るので、編集中の確認は要らない（入力画面は離れるので要る）。
                    requestLeave(staysOnRecords: destination == .records, staysOnSettings: destination == .settings) {
                        selectTab(destination)
                    }
                }), reviewCount: reviewCount, add: { showsChooser = true })
            }
        }
        // Keep only the raised add button in the root overlay. The four tabs and
        // bar material remain in their original 64pt row; the measured anchor
        // tracks safe-area and width changes without screen-height arithmetic.
        // Isolate the raised tile in a dedicated hit-tested UIViewController so
        // SwiftUI's root hosting view cannot expand button slop onto neighbor tabs.
        .overlayPreferenceValue(KMBottomNavigationBoundsKey.self) { anchor in
            GeometryReader { proxy in
                if let anchor {
                    let row = proxy[anchor]
                    if row.width > 0, row.height > 0 {
                        KMRaisedTilePlacement(origin: CGPoint(x: row.midX - KMLayout.addSize / 2, y: row.minY - 22)) {
                            KMRaisedAddTile { showsChooser = true }
                                .frame(width: KMLayout.addSize, height: KMLayout.addSize)
                                .contentShape(.interaction, KMRaisedAddTileShape.shape)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
        .font(KMTypography.text)
        .tint(KMColor.primary)
        .environment(\.unsavedWork, unsavedWork)
        .preferredColorScheme(selectedColorScheme)
        .alert(leaveBlocker?.title ?? "", isPresented: $showsLeaveAlert) {
            switch leaveBlocker {
            case .recordEdit:
                Button("変更を保存") { resolveLeave(.save) }
                Button("保存せずに戻る", role: .destructive) { resolveLeave(.discard) }
                Button("編集を続ける", role: .cancel) { resolveLeave(.stay) }
            case .entryDraft, .budgetDraft, .none:
                Button("破棄する", role: .destructive) { resolveLeave(.discard) }
                Button("入力に戻る", role: .cancel) { resolveLeave(.stay) }
            }
        } message: {
            Text(leaveBlocker?.message ?? "")
        }
        .alert("AIへの送信について", isPresented: $aiConsent.isPresented) {
            Button("同意して続ける") { aiConsent.accept() }
            Button("同意しない", role: .cancel) { aiConsent.decline() }
        } message: {
            Text(aiConsent.currentDisclosure)
        }
        // A transparent native modal host traps accessibility focus without changing
        // the PWA-shaped sheet or removing the underlying page from the screen.
        // 確認が要るときは先に選択シートを閉じ、閉じ終わってから確認を出す（シートの上には出せない）。
        .fullScreenCover(isPresented: $showsChooser, onDismiss: { presentPendingLeaveAlert() }) {
            KMBottomSheet(title: "何を記録しますか？", isPresented: $showsChooser) {
                RecordChooserView(choose: { destination in
                    requestLeave {
                        settingsRecurringRoute = false
                        tab = .records
                        entryReceiptID = nil
                        entryInitialValues = nil
                        entry = destination
                        showsChooser = false
                    }
                }, aiQuota: aiUsage.usage.flatMap {
                    KMNativeAuthPresentation.familyChooserQuota(plan: $0.plan.rawValue, period: $0.period.rawValue, remaining: $0.remaining)
                })
            }
            .presentationBackground(.clear)
        }
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
        // 開くたびに取り直す。取得できなければ usage が nil になり、残回数は出ない。
        .onChange(of: showsChooser) { _, shown in
            if shown { Task { await aiUsage.refresh() } }
        }
        .onChange(of: entry) { _, destination in
            if destination != .expense { nextExpense = nil }
            if destination != nil { registration = nil }
        }
        .onChange(of: tab) { _, newTab in
            if newTab != .records { registration = nil }
            let target = Self.diagnosticTarget(for: newTab)
            KMContactDiagnosticRecorder.shared.recordAction(target.action, screen: target.screen)
            KMContactDiagnosticRecorder.shared.recordScreen(target.screen)
            Task { await refreshReviewCount() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task {
                    await runRecurringCatchUp()
                    await purgeExpiredReceiptImagesIfIdle()
                    await refreshReviewCount()
#if KM_PERSONAL
                    if let repositories {
                        await relayCoordinator.refreshPendingCommands(repositories: repositories)
                    }
#endif
                }
            }
        }
#if KM_PERSONAL
        .sheet(isPresented: $relayCoordinator.isApprovalSheetPresented) {
            KMRelayApprovalSheet()
        }
        .sheet(isPresented: $relayCoordinator.isSetupWizardPresented) {
            NavigationStack {
                ScrollView {
                    KMRelaySetupWizardView(onBack: {
                        relayCoordinator.isSetupWizardPresented = false
                    })
                    .padding(KMSpacing.space4)
                }
                .background(KMColor.bg)
            }
        }
#endif
        .task {
            networkMonitor.start { online in
                Task { @MainActor in KMContactDiagnosticRecorder.shared.recordNetwork(online) }
            }
            if !recordedInitialDiagnostic {
                recordedInitialDiagnostic = true
                KMContactDiagnosticRecorder.shared.recordAction(.navigateHome, screen: .home)
                KMContactDiagnosticRecorder.shared.recordScreen(.home)
            }
#if KM_PERSONAL
            relayCoordinator.onDataApplied = {
                homeRevision += 1
                recordsRefreshToken += 1
            }
            if let repositories {
                repositories.localStore?.onWriteCommitted = { [repositories] in
                    Task {
                        _ = await KMRelaySnapshotPusher.shared.pushIfNeeded(repositories: repositories)
                    }
                }
            }
#endif
            await runRecurringCatchUp()
            await purgeExpiredReceiptImagesIfIdle()
            await refreshReviewCount()
            await deletionNotice.configure(repositories)
#if KM_PERSONAL
            if let repositories {
                await relayCoordinator.refreshPendingCommands(repositories: repositories)
            }
#endif
        }
    }

    /// PWA keeps the deletion notice above the tab content, so it remains while tabs change.
    @ViewBuilder private var deletionFeedback: some View {
        if deletionNotice.deletion != nil || deletionNotice.restored || deletionNotice.failure != nil {
            VStack(alignment: .leading, spacing: KMSpacing.space1) {
                if deletionNotice.deletion != nil {
                    KMToast(message: KMDeletionNoticeText.deleted,
                            actionTitle: KMDeletionNoticeText.undo,
                            trailingMessage: KMDeletionNoticeText.hint,
                            isBusy: deletionNotice.busy) {
                        Task { await undoDeletion() }
                    }
                    .accessibilityIdentifier("shell.deletionToast")
                } else if deletionNotice.restored {
                    // PWA replaces the toast text with this, and it has no timer.
                    KMToast(message: KMDeletionNoticeText.restored)
                        .accessibilityIdentifier("shell.deletionRestored")
                }
                if let failure = deletionNotice.failure {
                    Text(failure).font(KMTypography.body(14)).foregroundStyle(KMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("shell.deletionStatus")
                }
            }
            .padding(.horizontal, KMSpacing.space4)
            .padding(.top, KMSpacing.space2)
            .frame(maxWidth: KMLayout.contentMax, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    @MainActor private func undoDeletion() async {
        guard await deletionNotice.undo() else { return }
        recordsRefreshToken += 1
        // PWA's undo handler returns to the records page after restoring. 入力画面に未登録の入力があるときは
        // その画面を閉じない（元に戻した記録は、次に記録一覧を開いたときに載っている）。
        guard !unsavedWork.hasUnsavedEntry(entry) else { return }
        entry = nil
        entryReceiptID = nil
        settingsAccountsRoute = false
        settingsBackupRoute = false
        if recordsInitialRoute?.searchDraft != nil { recordsInitialRoute = nil }
        tab = .records
    }

    private enum LeaveChoice { case save, discard, stay }

    /// 画面を離れる操作の入口。未保存の作業があれば確認を出し、利用者が選ぶまで `leave` を実行しない。
    /// 破棄する・保存して続ける・戻る、のどれでも `pendingLeave` は一度きりで消す。
    @MainActor private func requestLeave(staysOnRecords: Bool = false, staysOnSettings: Bool = false,
        _ leave: @escaping @MainActor () -> Void) {
        let blocker = unsavedWork.blocker(entry: entry,
            recordsVisible: entry == nil && tab == .records && !staysOnRecords,
            settingsVisible: entry == nil && tab == .settings && !staysOnSettings)
        guard let blocker else { leave(); return }
        leaveBlocker = blocker
        pendingLeave = leave
        if showsChooser { showsChooser = false } else { showsLeaveAlert = true }
    }

    @MainActor private func presentPendingLeaveAlert() {
        if pendingLeave != nil { showsLeaveAlert = true }
    }

    @MainActor private func resolveLeave(_ choice: LeaveChoice) {
        let leave = pendingLeave
        pendingLeave = nil
        switch choice {
        case .stay: break
        case .discard: leave?()
        // 保存に失敗したら離れない。失敗の理由は記録画面側に出ている。
        case .save: Task { if await unsavedWork.saveRecordEdit() { leave?() } }
        }
    }

    @MainActor private func cancelEntry() {
        requestLeave {
            let wasInboxReceipt = entryReceiptID != nil
            entry = nil; entryReceiptID = nil; entryInitialValues = nil
            if !wasInboxReceipt { showsChooser = true }
        }
    }

    @MainActor private func selectTab(_ destination: KMTab) {
        if destination != .settings {
            settingsAccountsRoute = false
            settingsBackupRoute = false
            settingsRecurringRoute = false
        }
        if destination != .records { recordsInitialRoute = nil }
        deletionNotice.clearTransientStatus()
        tab = destination
        entry = nil; entryReceiptID = nil; entryInitialValues = nil // Reselecting the current tab also leaves an entry, like PWA.
        moneyForwardRoute = false
    }

    private static func diagnosticTarget(for tab: KMTab)
        -> (action: KMContactPresentation.DiagnosticAction, screen: KMContactPresentation.DiagnosticScreen) {
        switch tab {
        case .home: return (action: .navigateHome, screen: .home)
        case .records: return (action: .navigateRecords, screen: .records)
        case .reconciliation: return (action: .navigateReconciliation, screen: .reconciliation)
        case .settings: return (action: .navigateSettings, screen: .settings)
        }
    }

    private var selectedColorScheme: ColorScheme? {
        #if DEBUG
        if let override = testColorSchemeOverride { return override }
        #endif
        return switch KMThemePreference(rawValue: themePreferenceRaw) ?? .system {
        case .light: .light
        case .dark: .dark
        case .system: nil
        }
    }

    #if DEBUG
    private var testColorSchemeOverride: ColorScheme? {
        switch ProcessInfo.processInfo.environment["KM_UI_TEST_APPEARANCE"] {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }
    #endif

    /// Generates due recurring transactions. There is no background timer, so app start, foreground return
    /// and restore are the only moments a due date can be picked up without opening the recurring screen.
    @MainActor private func runRecurringCatchUp() async {
        guard let repositories else { return }
        do {
            let now = repositories.currentDate
            let result = try await repositories.recurring.runRecurring(through: KMDate(instant: now), at: now)
            recurringFailure = result.failures.isEmpty ? nil : KMRecurringPresentation.runFailureMessage(result.failures)
            if result.changed {
                homeRevision += 1
                recordsRefreshToken += 1
            }
        } catch {
            recurringFailure = "定期登録を自動で登録できませんでした。\(error.localizedDescription)"
        }
    }

    /// Deletes expired unregistered receipt image bytes only when no receipt entry flow is open.
    /// In-flight (`processing`) receipts, metadata, drafts, and registered images are never touched.
    @MainActor private func purgeExpiredReceiptImagesIfIdle() async {
        guard let repositories, entry == nil else { return }
        let excluded = entryReceiptID.map { Set([$0]) } ?? []
        do {
            let result = try await repositories.receipts.purgeExpiredReceiptImages(
                excludingReceiptIds: excluded,
                at: repositories.currentDate
            )
            if result.didChange { recordsRefreshToken += 1 }
        } catch {
            KMContactDiagnosticRecorder.shared.recordFailure(error, screen: .settings)
        }
    }

    @MainActor private func refreshReviewCount() async {
        reviewCountGeneration += 1
        let generation = reviewCountGeneration
        guard let repositories else {
            reviewCountError = "家計簿を読み込めません。アプリを開き直してください。"
            return
        }
        do {
            let run = try await repositories.reconciliation.latestRun()
            let resolutions = try await repositories.reconciliation.resolutions()
            let suspected = try await repositories.reconciliation.suspectedStatements()
            let allStatements = try await repositories.statements.statementTransactions()
            let statementIDs: Set<String> = run == nil ? [] : Set(allStatements.map(\.id))
            let receipts = try await repositories.receipts.receipts()
            let unreconciledCount = KMReconciliationPresentation.unreconciledStatementIds(
                statements: allStatements, run: run, resolutions: resolutions, suspected: suspected
            ).count
            guard !Task.isCancelled, generation == reviewCountGeneration else { return }
            reviewCount = KMReconciliationBadgeCount.familyInboxCount(
                run: run, resolutions: resolutions, suspected: suspected, receipts: receipts, statementIDs: statementIDs)
            hasUnreconciledStatements = unreconciledCount > 0
            reviewCountError = nil
        } catch {
            guard !Task.isCancelled, generation == reviewCountGeneration else { return }
            reviewCountError = "照合情報を再取得してください。\(error.localizedDescription)"
        }
    }

    @MainActor private func rerunAfterUnmatchedEntry() {
        Task {
            guard let repositories else {
                reviewCountError = "記録は保存されましたが、照合情報を読み込めませんでした。"
                entry = nil; entryInitialValues = nil
                return
            }
            do {
                let at = repositories.currentDate
                _ = try await repositories.reconciliation.runReconciliation(id: UUID().uuidString, at: at)
                reviewCountError = nil
            } catch {
                reviewCountError = "記録は保存されましたが、照合をやり直せませんでした。\(error.localizedDescription)"
            }
            entry = nil; entryInitialValues = nil
            await refreshReviewCount()
        }
    }

    private func finishRegistration(_ result: KMRegistration) {
        registration = result
        recordsInitialRoute = nil
        entry = nil
        entryInitialValues = nil
        entryReceiptID = nil
        tab = .records
        Task { await refreshReviewCount() }
    }

    private func manualEntryKind(_ destination: KMEntryDestination) -> KMEntryKind? {
        switch destination {
        case .expense: .expense
        case .income: .income
        case .transfer: .transfer
        case .receipt, .photo, .payroll: nil
        }
    }

    @ViewBuilder private func entryScreen(_ destination: KMEntryDestination) -> some View {
        switch destination {
        case .receipt, .photo:
            ReceiptView(source: destination, receiptID: entryReceiptID, onSaved: {
                finishRegistration(KMRegistration(source: .receipt))
            }, onPosted: { result in
                finishRegistration(KMRegistration(source: .receipt, inserted: result.inserted))
            })
        case .expense:
            if let entryInitialValues {
                ManualEntryView(initialValues: entryInitialValues, onSaved: rerunAfterUnmatchedEntry)
            } else {
                KMEntryFormView(kind: .expense, initialValues: nextExpense, onPosted: { result, status in
                    let values = result.receipt.confirmedValue.map {
                        KMEntryInitialValues(amountYen: 0, payee: "", date: $0.purchasedDate, accountId: $0.accountId)
                    }
                    finishRegistration(KMRegistration(source: .expense, inserted: result.inserted,
                                                      next: values, status: status ?? "登録しました。"))
                })
            }
        case .income: IncomeView(onPayroll: { requestLeave { entry = .payroll } })
        case .transfer: TransferView()
        case .payroll: PayrollView(onCancel: { requestLeave { entry = .income } }, onPosted: { row in
            finishRegistration(KMRegistration(source: .payroll, inserted: row, status: "収入を登録しました。"))
        })
        }
    }
}

private struct KMRaisedTilePlacement: Layout {
    let origin: CGPoint

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = proposal.replacingUnspecifiedDimensions()
        return CGSize(width: max(0, size.width), height: max(0, size.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let target = CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y)
        let tileProposal = ProposedViewSize(width: KMLayout.addSize, height: KMLayout.addSize)
        for subview in subviews {
            subview.place(at: target, anchor: .topLeading, proposal: tileProposal)
        }
    }
}

/// Hosts the raised add button in its own UIKit hit-test gate so taps outside the
/// 56x56pt rounded tile fall through to neighboring tabs and underlying list rows.
private struct KMRaisedAddTile: UIViewControllerRepresentable {
    let action: @MainActor () -> Void

    func makeUIViewController(context: Context) -> KMRaisedAddTileController {
        KMRaisedAddTileController(action: action)
    }

    func updateUIViewController(_ uiViewController: KMRaisedAddTileController, context: Context) {
        uiViewController.action = action
        let style: UIUserInterfaceStyle = context.environment.colorScheme == .dark ? .dark : .light
        if uiViewController.overrideUserInterfaceStyle != style {
            uiViewController.overrideUserInterfaceStyle = style
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: KMRaisedAddTileController, context: Context) -> CGSize? {
        CGSize(width: KMLayout.addSize, height: KMLayout.addSize)
    }
}

@MainActor
private final class KMRaisedAddTileController: UIViewController {
    var action: @MainActor () -> Void
    private var hosting: UIHostingController<KMAddTileButton>?

    init(action: @escaping @MainActor () -> Void) {
        self.action = action
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = KMAddTileHitTestView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.clipsToBounds = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true

        let child = UIHostingController(rootView: KMAddTileButton { [weak self] in self?.action() })
        child.safeAreaRegions = []
        child.view.backgroundColor = .clear
        child.view.clipsToBounds = false
        child.view.translatesAutoresizingMaskIntoConstraints = false
        child.view.isAccessibilityElement = false
        child.view.accessibilityElementsHidden = true

        addChild(child)
        view.addSubview(child.view)
        NSLayoutConstraint.activate([
            child.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            child.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            child.view.topAnchor.constraint(equalTo: view.topAnchor),
            child.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        child.didMove(toParent: self)
        hosting = child
    }
}

/// Single corner-curve definition shared by the raised add tile's glass surface and UIKit hit-test gate.
enum KMRaisedAddTileShape {
    static let shape = RoundedRectangle(cornerRadius: KMRadius.xl, style: .continuous)

    static func contains(_ point: CGPoint, in bounds: CGRect) -> Bool {
        guard !bounds.isEmpty else { return false }
        return shape.path(in: bounds).contains(point)
    }
}

@MainActor
final class KMAddTileHitTestView: UIView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        KMRaisedAddTileShape.contains(point, in: bounds)
    }
}

private struct KMAddTileButton: View {
    let action: @MainActor () -> Void

    var body: some View {
        Button { action() } label: {
            KMIcon(name: "add", size: 28)
                .foregroundStyle(KMColor.onPrimary)
                .frame(width: KMLayout.addSize, height: KMLayout.addSize)
                .glassEffect(.regular.tint(KMColor.primary).interactive(),
                             in: KMRaisedAddTileShape.shape)
                .contentShape(.interaction, KMRaisedAddTileShape.shape)
        }
        .frame(width: KMLayout.addSize, height: KMLayout.addSize)
        .buttonStyle(.plain)
        .accessibilityHidden(true)
    }
}
