import SwiftUI

struct ReconciliationView: View {
    var onCreateRecord: (KMEntryInitialValues) -> Void = { _ in }
    var onOpenBackup: () -> Void = {}
    var onOpenReceipt: (String) -> Void = { _ in }
    var onInboxChanged: () -> Void = {}
    @Environment(\.repositories) private var repositories
    @State private var model = KMReconciliationModel()
    private enum Page: Equatable { case inbox, operations, importCSV, result }
    @State private var page = Page.inbox
    @State private var importReturn = Page.inbox
    @State private var requestedRow: String?
    @State private var pendingToDelete: KMReceipt?
    @State private var provider: KMStatementProvider = .paypayCard
    @State private var selectedData: Data?
    @State private var filename: String?
    @State private var matchedExpanded = false
    @State private var ignoredExpanded = false
    @State private var suspectedExpanded = false
    /// 履歴の中のグループの開閉。キーは `<履歴ID>.<グループID>`。履歴を開くたびに先頭だけを入れ直す。
    @State private var openHistoryGroups: Set<String> = []
    @AppStorage("km.reconciliation.historyGrouping") private var historyGroupingRaw = KMReconciliationHistoryGrouping.month.rawValue
    @State private var expandedRows: Set<String> = []
    @State private var confirmation: Confirmation?
    @State private var selectedLinkAccountId = ""
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private struct Confirmation: Identifiable {
        let id = UUID()
        var title: String
        var message: String
        var action: KMReconciliationModel.Action
    }
    private enum History: String, CaseIterable {
        case suspected, ignored, matched
    }
    var body: some View {
        ScrollViewReader { scroll in
            VStack(alignment: .leading, spacing: KMSpacing.space3) {
                pageHeading.id("reconciliation-top")
                undoToast
                failures
                reconciledProtectionNoticeSection
                if let error = model.errorMessage,
                   !(page == .importCSV && model.importFileError == error) {
                    KMBanner(status: .danger, title: "照合情報を確認してください", detail: error,
                             actionTitle: model.importReconciliationFailed ? "もう一度照合する" : "もう一度読み込む",
                             action: {
                                 Task {
                                     if model.importReconciliationFailed { await model.rerun(repositories) }
                                     else { await model.load(repositories) }
                                 }
                             })
                        .id("reconciliation-error")
                        .accessibilityIdentifier("reconciliation.error")
                }
                if let message = model.message, page != .result {
                    Text(message).font(KMTypography.note).accessibilityIdentifier("message")
                }
                if model.isLoading {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    switch page {
                    case .inbox: inbox
                    case .operations: operations(scroll)
                    case .importCSV: importer
                    case .result: importResult
                    }
                }
            }
            .disabled(model.isBusy)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain).accessibilityIdentifier("reconciliation.screen")
            .onChange(of: page) { _, _ in
                Task { @MainActor in
                    await Task.yield()
                    scroll.scrollTo(requestedRow ?? "reconciliation-top", anchor: .top)
                    requestedRow = nil
                }
            }
            .onChange(of: model.errorMessage) { _, error in
                guard error != nil else { return }
                scroll.scrollTo("reconciliation-error", anchor: .top)
            }
            .onChange(of: model.undoNotice?.id) { _, id in
                guard id != nil, let message = model.undoNotice?.message else { return }
                scroll.scrollTo("reconciliation-undo", anchor: .top)
                AccessibilityNotification.Announcement(message).post()
            }
        }
        .task { await model.load(repositories); onInboxChanged() }
        .onChange(of: model.familyInboxCount) { _, _ in onInboxChanged() }
        .onChange(of: model.run?.runId) { _, _ in
            expandedRows = []; matchedExpanded = false; ignoredExpanded = false
            suspectedExpanded = false; openHistoryGroups = []
        }
        .onChange(of: historyGroupingRaw) { _, _ in
            openHistoryGroups = []
            for history in History.allCases where isExpanded(history) { openFirstGroup(history) }
        }
        .onChange(of: model.accountLinkPrompt) { _, _ in selectedLinkAccountId = "" }
        .alert(item: $confirmation) { value in
            Alert(title: Text(value.title), message: Text(value.message),
                primaryButton: .default(Text(value.title)) { perform(value.action) }, secondaryButton: .cancel(Text("キャンセル")))
        }
        .confirmationDialog("「\(pendingToDelete.map(KMRecordsPresentation.pendingTitle) ?? "")」を削除しますか？このレシート画像と確認待ちの内容も削除されます。",
            isPresented: Binding(get: { pendingToDelete != nil }, set: { if !$0 { pendingToDelete = nil } }),
            titleVisibility: .visible) {
                if let receipt = pendingToDelete {
                    Button("削除", role: .destructive) {
                        pendingToDelete = nil
                        Task { await model.deleteUnregisteredReceipt(receipt, repositories: repositories) }
                    }
                }
                Button("キャンセル", role: .cancel) { pendingToDelete = nil }
            }
    }

    private var pageHeading: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space1) {
            if page != .inbox {
                Button {
                    page = page == .importCSV ? importReturn : .inbox
                } label: {
                    HStack(spacing: KMSpacing.space1) {
                        KMIcon(name: "chevronLeft", size: 18)
                        Text(page == .importCSV && importReturn == .operations ? "明細の取り込みと履歴へ戻る" : "確認へ戻る")
                    }
                }
                .buttonStyle(KMButtonStyle(role: .text))
                .accessibilityIdentifier("reconciliation.subpageBack")
            }
            Text(pageTitle).font(KMTypography.body(22, weight: .bold)).foregroundStyle(KMColor.text)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var pageTitle: String {
        switch page {
        case .inbox: "確認"
        case .operations: "明細の取り込みと履歴"
        case .importCSV: "カード明細を取り込む"
        case .result: "明細の取り込み結果"
        }
    }

    @ViewBuilder private var inbox: some View {
        accountLinkPromptSection
        unreconciledBanner
        if model.familyInboxCount == 0 {
            if !model.hasPendingReconciliation {
                VStack(spacing: KMSpacing.space3) {
                    Image(systemName: "checkmark")
                        .font(KMTypography.body(32, weight: .semibold))
                        .foregroundStyle(KMColor.success)
                        .frame(width: 76, height: 76)
                        .background(KMColor.successSoft, in: Circle())
                        .accessibilityHidden(true)
                    Text("確認することはありません").font(KMTypography.body(17, weight: .bold))
                        .accessibilityIdentifier("reconciliation.empty")
                    Text("カード明細を取り込むと、記録と合わないものだけをここに出します。")
                        .font(KMTypography.text).foregroundStyle(KMColor.muted)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, KMSpacing.space4)
            }
            importEntry(returnTo: .inbox)
            if model.errorMessage == nil,
               let day = KMReconciliationPresentation.lastNewStatementImportDay(model.imports.map(\.value)) {
                Text("前回の新規取り込み：\(day)")
                    .font(KMTypography.note).foregroundStyle(KMColor.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("reconciliation.lastNewStatementImport")
            }
        } else {
            ForEach(model.unregisteredReceipts) { receipt in pendingReceiptRow(receipt) }
            pendingSection
        }
        Button { page = .operations } label: {
            HStack {
                Text("明細の取り込みと履歴")
                Spacer(minLength: 0)
                KMIcon(name: "chevronRight", size: 18)
            }
            .frame(minHeight: KMLayout.minimumHit)
        }
        .buttonStyle(KMButtonStyle(role: .secondary))
        .accessibilityIdentifier("reconciliation.operations")
    }

    private func importEntry(returnTo: Page) -> some View {
        Button {
            importReturn = returnTo
            page = .importCSV
        } label: {
            HStack(spacing: KMSpacing.space2) {
                KMIcon(name: "upload", size: 20)
                Text("カード明細を取り込む")
            }.frame(maxWidth: .infinity, minHeight: KMLayout.minimumHit)
        }
        .buttonStyle(KMButtonStyle(role: .primary))
        .accessibilityIdentifier("reconciliation.importCsvButton")
    }

    private func operations(_ scroll: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            unreconciledBanner
            importEntry(returnTo: .operations)
            if model.canRerun { rerunButton }
            if let run = model.run {
                Text(model.runFeedback ?? "最終照合 \(KMReconciliationPresentation.timestamp(run.completedAt))。記録を追加・修正したら、もう一度照合できます。")
                    .font(KMTypography.note).foregroundStyle(KMColor.muted)
                    .lineSpacing(5).accessibilityIdentifier("reconciliation.runStatus")
                tiles(scroll)
                attention(scroll)
                if model.presentation.waiting > 0 {
                    Text("明細待ちの支出 \(model.presentation.waiting)件（明細を取り込むと照合します）")
                        .font(KMTypography.body(14)).foregroundStyle(KMColor.muted)
                }
                histories
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reconciliation.operations.screen")
    }

    private var importResult: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            if let message = model.message {
                Text(message).font(KMTypography.text)
                    .accessibilityIdentifier("message")
            }
            accountLinkPromptSection
            Text("現在の照合結果").font(KMTypography.note).foregroundStyle(KMColor.muted)
            Text("記録と合ったもの：\(model.presentation.matched.count)件")
            Text("カード明細で確認が必要なもの：\(model.presentation.pending.count)件")
            if model.presentation.failures.count > 0 {
                Text("家計簿への反映待ち：\(model.presentation.failures.count)件")
            }
            Button(model.familyInboxCount == 0 ? "確認に戻る" : "確認する（\(model.familyInboxCount)件）") {
                page = .inbox
            }
            .buttonStyle(KMButtonStyle(role: .primary))
            .accessibilityIdentifier("reconciliation.returnAfterImport")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reconciliation.importResult")
    }

    private func pendingReceiptRow(_ receipt: KMReceipt) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space1) {
            Button { onOpenReceipt(receipt.id) } label: {
                HStack(spacing: KMSpacing.space2) {
                    KMIcon(name: "receipt", size: 20).foregroundStyle(KMColor.warning)
                        .frame(width: KMLayout.recordIcon, height: KMLayout.recordIcon)
                        .background(KMColor.warningSoft, in: Circle())
                    VStack(alignment: .leading, spacing: KMSpacing.space1) {
                        Text("未登録のレシート").font(KMTypography.note).foregroundStyle(KMColor.muted)
                        Text(KMRecordsPresentation.pendingTitle(receipt))
                            .font(KMTypography.body(16, weight: .medium)).foregroundStyle(KMColor.text)
                        Text("内容を確認して登録してください").font(KMTypography.note).foregroundStyle(KMColor.muted)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    KMIcon(name: "chevronRight", size: 18).foregroundStyle(KMColor.muted)
                }
                .frame(minHeight: 60).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("records.pending.\(receipt.id)")
            if KMReconciliationBadgeCount.canDeleteUnregisteredReceipt(receipt) {
                Button("削除") { pendingToDelete = receipt }.buttonStyle(KMButtonStyle(role: .destructive))
                    .accessibilityLabel("削除: \(KMRecordsPresentation.pendingTitle(receipt))")
            }
            rule
        }
    }

    private var rule: some View { Rectangle().fill(KMColor.border).frame(height: 1) }

    @ViewBuilder private var undoToast: some View {
        if let notice = model.undoNotice {
            KMToast(message: notice.message, actionTitle: notice.action == nil ? nil : "元に戻す", isBusy: model.isBusy) {
                if let action = notice.action { perform(action) }
            }
            .id("reconciliation-undo")
            .accessibilityIdentifier("reconciliation.undoToast")
        }
    }

    private var rerunButton: some View {
        Button { Task { await model.rerun(repositories) } } label: {
            HStack(spacing: 4) { KMIcon(name: "repeat", size: 18); Text("もう一度照合する") }
        }.buttonStyle(KMButtonStyle(role: .secondary))
            .accessibilityIdentifier("reconciliation.runAgain")
    }
    @ViewBuilder private var unreconciledBanner: some View {
        if model.hasPendingReconciliation {
            KMBanner(
                status: .warning,
                title: model.unreconciledStatementCount > 0
                    ? "未照合の明細が\(model.unreconciledStatementCount)件あります"
                    : "未照合の明細があります",
                detail: "明細の保存は終わっていますが、照合が完了していません。もう一度照合してください。",
                actionTitle: "もう一度照合する",
                action: { Task { await model.rerun(repositories) } }
            )
            .accessibilityIdentifier("reconciliation.unreconciledBanner")
        }
    }

    private var importer: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            unreconciledBanner
            ReconciliationImporter(model: model, repositories: repositories, provider: $provider,
                selectedData: $selectedData, filename: $filename, onImported: {
                    page = .result
                    onInboxChanged()
                })
        }
    }

    private func perform(_ action: KMReconciliationModel.Action) {
        Task { await model.perform(action, repositories: repositories) }
    }
    private var failures: some View {
        ForEach(model.presentation.failures) { decision in
            KMBanner(status: .danger,
                title: decision.undoRequestedAt != nil ? "一致の取り消しが完了していません。判断内容は保存されています。" : "家計簿への反映が完了していません。判断内容は保存されています。",
                actionTitle: decision.undoRequestedAt != nil ? "取り消しを再試行する" : "反映を再試行する",
                action: { perform(.retry(decision)) })
        }
    }
    @ViewBuilder private var reconciledProtectionNoticeSection: some View {
        if let copy = model.reconciledProtectionNoticeCopy {
            KMReconciledProtectionNoticeCard(
                copy: copy,
                identifierPrefix: "reconciliation.reconciledProtectionNotice",
                onAction: onOpenBackup,
                onDismiss: { model.dismissReconciledImportNotice() }
            )
        }
    }
    @ViewBuilder private var accountLinkPromptSection: some View {
        if let prompt = model.accountLinkPrompt, !model.linkableAccounts.isEmpty {
            let providerLabel = KMStatementDownload.label(prompt.provider)
            let selectedName = model.linkableAccounts.first { $0.id == selectedLinkAccountId }?.name
            VStack(alignment: .leading, spacing: KMSpacing.space2) {
                Text("\(providerLabel)の支払元が未設定です")
                    .font(KMTypography.body(15, weight: .bold))
                    .foregroundStyle(KMColor.text)
                Text("支払元を選んで紐付けると、記録の作成時に自動で入力されます。")
                    .font(KMTypography.note)
                    .foregroundStyle(KMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Menu {
                    Picker("支払元", selection: $selectedLinkAccountId) {
                        Text("支払元を選択してください").tag("")
                        ForEach(model.linkableAccounts) { account in
                            Text(account.name).tag(account.id)
                        }
                    }
                } label: {
                    HStack {
                        Text(selectedName ?? "支払元を選択してください")
                            .foregroundStyle(selectedName == nil ? KMColor.muted : KMColor.text)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        KMIcon(name: "chevronDown", size: 18)
                            .foregroundStyle(KMColor.muted)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .accessibilityLabel("支払元、\(selectedName ?? "未選択")")
                .accessibilityIdentifier("reconciliation.accountLinkPrompt.account")
                .padding(.horizontal, 12)
                .background(KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.md))
                .overlay { RoundedRectangle(cornerRadius: KMRadius.md).stroke(KMColor.borderStrong, lineWidth: 1) }
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: KMSpacing.space2) {
                            linkPromptButtons
                        }
                    } else {
                        HStack(spacing: KMSpacing.space2) {
                            linkPromptButtons
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(KMSpacing.space3)
            .background(KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.md))
            .overlay { RoundedRectangle(cornerRadius: KMRadius.md).stroke(KMColor.border, lineWidth: 1) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("reconciliation.accountLinkPrompt")
        }
    }
    @ViewBuilder private var linkPromptButtons: some View {
        Button("紐付ける") {
            let accountId = selectedLinkAccountId
            Task { await model.linkAccount(id: accountId, repositories: repositories) }
        }
        .buttonStyle(KMButtonStyle(role: .primary))
        .disabled(selectedLinkAccountId.isEmpty || model.isBusy)
        .accessibilityIdentifier("reconciliation.accountLinkPrompt.save")
        Button("後で") {
            model.dismissAccountLinkPrompt()
        }
        .buttonStyle(KMButtonStyle(role: .secondary))
        .accessibilityIdentifier("reconciliation.accountLinkPrompt.dismiss")
    }
    private func tiles(_ scroll: ScrollViewProxy) -> some View {
        let p = model.presentation
        return VStack(spacing: 0) {
            tile("要確認", count: p.needsReview, status: .warning) { revealPending(.needsReview, scroll) }
            rule
            tile("記録なし", count: p.unmatched, status: .missing) { revealPending(.unmatchedStatement, scroll) }
            rule
            tile("一致", count: p.matched.count, status: .success) { openHistory(.matched); scroll.scrollTo("reconciliation-matched", anchor: .top) }
            rule
            tile("不正利用？", count: p.suspected.count, status: .warning) { openHistory(.suspected); scroll.scrollTo("reconciliation-suspected", anchor: .top) }
        }
            .accessibilityElement(children: .contain).accessibilityLabel(p.resultLabel)
            .accessibilityIdentifier("reconciliation.counts")
    }
    private func revealPending(_ status: KMReconciliationStatementResult.Status, _ scroll: ScrollViewProxy) {
        if let row = model.presentation.pending.first(where: { $0.status == status }) {
            if page == .inbox { scroll.scrollTo(row.id, anchor: .top) }
            else { requestedRow = row.id; page = .inbox }
        }
    }
    private func tile(_ label: String, count: Int, status: KMStatus, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: KMSpacing.space3) {
                KMIcon(name: status == .warning ? "warning" : status == .missing ? "unmatched" : "check", size: 18)
                    .foregroundStyle(reconciliationSummaryForeground(status))
                    .frame(width: 30, height: 30)
                    .background(reconciliationSummaryBackground(status), in: Circle())
                Text(label).font(KMTypography.body(15, weight: .medium)).foregroundStyle(KMColor.text)
                Spacer(minLength: 0)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(String(count)).font(KMTypography.number(21, weight: .bold))
                    Text("件").font(KMTypography.body(13, weight: .medium))
                }.foregroundStyle(reconciliationSummaryForeground(status))
                KMIcon(name: "chevronRight", size: 16).foregroundStyle(KMColor.muted)
            }
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("\(label) \(count)件")
            .accessibilityIdentifier("reconciliation.count.\(label)")
    }
    @ViewBuilder private func attention(_ scroll: ScrollViewProxy) -> some View {
        if !model.attention.isEmpty {
            let isOpen = model.attention.contains { !model.acknowledgedAttention.contains($0.key) }
            DisclosureGroup(isExpanded: Binding(get: { isOpen }, set: { expanded in
                model.acknowledgedAttention = expanded ? [] : Set(model.attention.map(\.key))
            })) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("少額決済などの確認パターンに該当しています。不正利用と判定したものではありません。心当たりや利用先を確認してください。")
                    ForEach(model.attention, id: \.statementId) { warning in
                        if let statement = model.statements.first(where: { $0.id == warning.statementId }) {
                            Button("\(KMReconciliationPresentation.shortDay(statement.usedDate)) · \(statement.merchant) · \(KMAmountFormatter.yen(statement.amountYen))を確認する") {
                                openSuspectedHistory(revealing: statement.id)
                                expandedRows.insert(statement.id); scroll.scrollTo(statement.id, anchor: .top)
                            }.buttonStyle(KMButtonStyle(role: .text))
                        }
                    }
                    Button("注意文を確認した") { model.acknowledgedAttention = Set(model.attention.map(\.key)) }
                        .buttonStyle(KMButtonStyle(role: .text))
                }
            } label: { Text("△ 確認をおすすめする明細 \(model.attention.count)件").font(KMTypography.body(14, weight: .bold)) }
                .padding(12).background(KMColor.warningSoft, in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(KMColor.warning)
        }
    }
    @ViewBuilder private var pendingSection: some View {
        if !model.presentation.pending.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("確認してください").font(KMTypography.body(16, weight: .bold)).padding(.top, 12).padding(.bottom, 4)
                ForEach(model.presentation.pending) { row in
                    VStack(spacing: 0) {
                        rule
                        rowButton(statement: row.statement, note: row.reason, status: row.status == .needsReview ? .warning : .missing)
                        if expandedRows.contains(row.id) {
                            ReconciliationReviewBody(row: row, model: model, perform: perform, suspect: {
                                confirmation = Confirmation(title: "不正利用？", message: "心当たりがない利用としてマークしますか？不正利用と確定する操作ではありません。", action: .suspect(row.id))
                            }, createRecord: { statement in
                                Task {
                                    onCreateRecord(await model.entryInitialValues(for: statement, repositories: repositories))
                                }
                            })
                        }
                    }.id(row.id)
                }
                rule
            }.id("reconciliation-pending").accessibilityElement(children: .contain).accessibilityIdentifier("reconciliation-pending")
        } else if model.presentation.isClear {
            KMStatusLabel(status: .success, message: "確認が必要な明細はありません")
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(KMColor.successSoft, in: RoundedRectangle(cornerRadius: 16))
        }
    }
    private func rowButton(statement: KMStatementTransaction, note: String, status: KMStatus?, identifier: String? = nil) -> some View {
        Button { toggle(statement.id) } label: { ReconciliationSummaryRow(statement: statement, note: note, status: status) }
            .buttonStyle(.plain).accessibilityIdentifier(identifier ?? "review-statement-\(statement.id)")
            .accessibilityValue(expandedRows.contains(statement.id) ? "展開中" : "折りたたみ")
    }
    private func toggle(_ id: String) { if expandedRows.contains(id) { expandedRows.remove(id) } else { expandedRows.insert(id) } }
    private func historyHeader(_ title: String, expanded: Binding<Bool>, identifier: String, completed: Bool = false) -> some View {
        Button { expanded.wrappedValue.toggle() } label: {
            HStack(spacing: 8) {
                if completed { KMCompletedStamp() } else { KMIcon(name: identifier == "reconciliation-suspected" ? "warning" : "eyeOff", size: 20).foregroundStyle(KMColor.muted).frame(width: 26) }
                Text(title).font(KMTypography.body(16, weight: .medium)); Spacer(minLength: 0)
                KMIcon(name: "chevronDown", size: 20).rotationEffect(.degrees(expanded.wrappedValue ? 180 : 0))
                    .transaction { $0.animation = nil; $0.disablesAnimations = true }.foregroundStyle(KMColor.muted)
            }.frame(minHeight: 52).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(KMColor.primary)
            .overlay(alignment: .top) { rule }.accessibilityIdentifier(identifier)
            .accessibilityValue(expanded.wrappedValue ? "展開中" : "折りたたみ")
    }
    // MARK: 履歴のグループ分け

    private var historyGrouping: KMReconciliationHistoryGrouping {
        KMReconciliationHistoryGrouping(rawValue: historyGroupingRaw) ?? .month
    }
    private var statementsById: [String: KMStatementTransaction] {
        Dictionary(model.statements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    private func suspectedGroups(_ statements: [String: KMStatementTransaction]) -> [KMReconciliationHistoryGroup<KMSuspectedStatement>] {
        KMReconciliationHistoryGroups.make(model.presentation.suspected, statement: { statements[$0.statementId] }, by: historyGrouping)
    }
    private func ignoredGroups(_ statements: [String: KMStatementTransaction]) -> [KMReconciliationHistoryGroup<KMReconciliationResolution>] {
        KMReconciliationHistoryGroups.make(model.presentation.ignored, statement: { statements[$0.statementId] }, by: historyGrouping)
    }
    private func matchedGroups(_ statements: [String: KMStatementTransaction]) -> [KMReconciliationHistoryGroup<KMReconciliationResolution>] {
        KMReconciliationHistoryGroups.make(model.presentation.matched, statement: { statements[$0.statementId] }, by: historyGrouping)
    }
    private func groupIds(_ history: History) -> [String] {
        let statements = statementsById
        switch history {
        case .suspected: return suspectedGroups(statements).map(\.id)
        case .ignored: return ignoredGroups(statements).map(\.id)
        case .matched: return matchedGroups(statements).map(\.id)
        }
    }
    private func historyGroupKey(_ history: History, _ groupId: String) -> String { "\(history.rawValue).\(groupId)" }
    private func isExpanded(_ history: History) -> Bool {
        switch history {
        case .suspected: return suspectedExpanded
        case .ignored: return ignoredExpanded
        case .matched: return matchedExpanded
        }
    }
    private func clearGroups(_ history: History) {
        openHistoryGroups = openHistoryGroups.filter { !$0.hasPrefix(history.rawValue + ".") }
    }
    /// 履歴を開いたときの状態：先頭のグループだけを開く。
    private func openFirstGroup(_ history: History) {
        clearGroups(history)
        if let first = groupIds(history).first { openHistoryGroups.insert(historyGroupKey(history, first)) }
    }
    private func setExpanded(_ history: History, _ expanded: Bool) {
        switch history {
        case .suspected: suspectedExpanded = expanded
        case .ignored: ignoredExpanded = expanded
        case .matched: matchedExpanded = expanded
        }
        if expanded { openFirstGroup(history) } else { clearGroups(history) }
    }
    private func historyBinding(_ history: History) -> Binding<Bool> {
        Binding(get: { isExpanded(history) }, set: { setExpanded(history, $0) })
    }
    /// 件数の枠からの移動。すでに開いている履歴の開閉は変えない。
    private func openHistory(_ history: History) {
        if !isExpanded(history) { setExpanded(history, true) }
    }
    /// 「確認をおすすめする明細」からの移動。行が不正利用？の履歴にあるときは、その行のグループも開く。
    private func openSuspectedHistory(revealing statementId: String) {
        openHistory(.suspected)
        guard model.presentation.suspected.contains(where: { $0.statementId == statementId }),
              let statement = statementsById[statementId] else { return }
        let groupId = KMReconciliationHistoryGroups.groupId(for: statement, by: historyGrouping)
        openHistoryGroups.insert(historyGroupKey(.suspected, groupId))
    }
    private var groupingPicker: some View {
        Picker("履歴のまとめ方", selection: Binding(get: { historyGrouping.rawValue }, set: { historyGroupingRaw = $0 })) {
            ForEach(KMReconciliationHistoryGrouping.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
        }.pickerStyle(.segmented).accessibilityIdentifier("reconciliation.history.grouping")
    }
    private func historyGroupHeader<Item>(_ history: History, _ group: KMReconciliationHistoryGroup<Item>) -> some View {
        let key = historyGroupKey(history, group.id)
        let isOpen = openHistoryGroups.contains(key)
        return Button {
            if isOpen { openHistoryGroups.remove(key) } else { openHistoryGroups.insert(key) }
        } label: {
            HStack(spacing: 8) {
                Text(group.headerLabel).font(KMTypography.body(14, weight: .bold)).foregroundStyle(KMColor.muted)
                Spacer(minLength: 0)
                KMIcon(name: "chevronDown", size: 20).rotationEffect(.degrees(isOpen ? 180 : 0))
                    .transaction { $0.animation = nil; $0.disablesAnimations = true }.foregroundStyle(KMColor.muted)
            }.padding(.leading, 26).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .overlay(alignment: .top) { rule }
            .accessibilityLabel(group.accessibilityLabel)
            .accessibilityIdentifier("reconciliation.history.\(history.rawValue).group.\(group.id)")
            .accessibilityValue(isOpen ? "展開中" : "折りたたみ")
    }
    /// グループが2つ以上のときは見出し付きで、1つだけのときは見出しなしで行を並べる。
    @ViewBuilder private func historyRows<Item, Row: View>(_ history: History, _ groups: [KMReconciliationHistoryGroup<Item>],
                                                         @ViewBuilder row: @escaping (Item) -> Row) -> some View {
        if groups.count == 1, let only = groups.first {
            ForEach(Array(only.items.enumerated()), id: \.offset) { _, item in row(item) }
        } else {
            ForEach(groups, id: \.id) { group in
                historyGroupHeader(history, group)
                if openHistoryGroups.contains(historyGroupKey(history, group.id)) {
                    ForEach(Array(group.items.enumerated()), id: \.offset) { _, item in row(item) }
                }
            }
        }
    }

    @ViewBuilder private var histories: some View {
        let statements = statementsById
        if !model.presentation.suspected.isEmpty || !model.presentation.ignored.isEmpty || !model.presentation.matched.isEmpty {
            groupingPicker
        }
        if !model.presentation.suspected.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                historyHeader("不正利用？の明細（\(model.presentation.suspected.count)件）", expanded: historyBinding(.suspected), identifier: "reconciliation-suspected")
                if suspectedExpanded {
                    Text("あなたが心当たりのない利用としてマークした明細です。KakeiMatchは不正利用と断定しません。")
                        .font(KMTypography.note).foregroundStyle(KMColor.muted)
                    historyRows(.suspected, suspectedGroups(statements)) { flag in
                        if let statement = statements[flag.statementId] {
                            VStack(alignment: .leading, spacing: 0) {
                                rule
                                rowButton(statement: statement, note: "不正利用？", status: .warning)
                                if expandedRows.contains(statement.id) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text("明細：\(statement.usedDate.rawValue) · \(statement.merchant) · \(KMAmountFormatter.yen(statement.amountYen))")
                                        Text("カード：\(KMStatementDownload.label(statement.provider))")
                                        Text("マークした日時：\(KMReconciliationPresentation.timestamp(flag.markedAt))（日本時間）")
                                        Text("カード会社の公式アプリやカード裏面の連絡先から、利用内容を確認してください。")
                                        if let support = KMStatementDownload.support(statement.provider) {
                                            Link("カード会社の公式案内", destination: support).frame(minHeight: 44)
                                        }
                                        ForEach(["不正利用？を解除する", "自分の利用だった"], id: \.self) { title in
                                            Button(title) { perform(.clearSuspected(statement.id)) }.buttonStyle(KMButtonStyle(role: .secondary))
                                        }
                                        Text("解除すると要確認・記録なしに戻ります。既存の記録と照合するか、支出・振替として登録してください。")
                                            .font(KMTypography.note).foregroundStyle(KMColor.muted)
                                    }.padding(.bottom, 16)
                                }
                            }.id(statement.id)
                        }
                    }
                }
            }.id("reconciliation-suspected")
        }
        if !model.presentation.ignored.isEmpty {
            VStack(spacing: 0) {
                historyHeader("登録しないと判断した明細（\(model.presentation.ignored.count)件）", expanded: historyBinding(.ignored), identifier: "reconciliation.ignoredGroup")
                if ignoredExpanded {
                    historyRows(.ignored, ignoredGroups(statements)) { decision in
                        if let statement = statements[decision.statementId] {
                            VStack(alignment: .leading, spacing: 0) {
                                rule
                                rowButton(statement: statement, note: "登録しない", status: nil, identifier: "reconciliation.ignoredItem.\(statement.id)")
                                if expandedRows.contains(statement.id) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text("この明細は家計簿に登録していません。取り消すと、要確認・記録なしの一覧に戻ります。")
                                            .font(KMTypography.note).foregroundStyle(KMColor.muted)
                                        Button("判断を取り消して確認に戻す") { perform(.undoIgnore(decision.id)) }
                                            .buttonStyle(KMButtonStyle(role: .secondary))
                                            .accessibilityIdentifier("reconciliation.undoIgnore.\(statement.id)")
                                    }.padding(.bottom, 16)
                                }
                            }
                        }
                    }
                }
            }
        }
        if !model.presentation.matched.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                historyHeader("一致した内容を見る（\(model.presentation.matched.count)件）", expanded: historyBinding(.matched), identifier: "reconciliation-matched", completed: true)
                if matchedExpanded {
                    historyRows(.matched, matchedGroups(statements)) { decision in
                        if let statement = statements[decision.statementId] {
                            VStack(alignment: .leading, spacing: 0) {
                                rule
                                rowButton(statement: statement, note: decision.source == .automatic ? "自動" : "手動", status: .success, identifier: "reconciliation.matchedItem.\(statement.id)")
                                if expandedRows.contains(statement.id) {
                                    ReconciliationMatchedBody(decision: decision, statement: statement, model: model) {
                                        confirmation = Confirmation(title: "一致を取り消す", message: "一致を取り消しますか？一致時に変更した金額と照合状態を戻し、もう一度候補を確認できます。", action: .undo(decision.id))
                                    }
                                }
                            }
                        }
                    }
                }
            }.id("reconciliation-matched")
        }
    }
}

private func reconciliationSummaryForeground(_ status: KMStatus) -> Color {
    switch status {
    case .warning: KMColor.cUtil
    case .missing, .danger: KMColor.muted
    case .success: KMColor.cDaily
    }
}

private func reconciliationSummaryBackground(_ status: KMStatus) -> Color {
    switch status {
    case .warning: KMColor.cUtilSoft
    case .missing, .danger: KMColor.sunken
    case .success: KMColor.cDailySoft
    }
}

struct ReconciliationSummaryRow: View {
    var statement: KMStatementTransaction
    var note: String
    var status: KMStatus?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: KMSpacing.space1) {
                    HStack(alignment: .top, spacing: 12) {
                        statusIcon
                        VStack(alignment: .leading, spacing: 2) {
                            Text(statement.merchant).font(KMTypography.body(16, weight: .medium)).foregroundStyle(KMColor.text).lineLimit(2)
                            noteText.lineLimit(2)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    KMAmount(yen: statement.amountYen, size: 16)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.vertical, KMSpacing.space2)
            } else {
                HStack(spacing: 12) {
                    statusIcon
                    VStack(alignment: .leading, spacing: 2) {
                        Text(statement.merchant).font(KMTypography.body(16, weight: .medium)).foregroundStyle(KMColor.text).lineLimit(1)
                        noteText.lineLimit(1)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    KMAmount(yen: statement.amountYen, size: 16)
                }
            }
        }.frame(minHeight: 64).contentShape(Rectangle())
            .accessibilityElement(children: .combine)
    }

    private var statusIcon: some View {
        KMIcon(name: status == .warning ? "warning" : status == .success ? "check" : status == nil ? "eyeOff" : "unmatched", size: 22)
            .foregroundStyle(status.map(reconciliationSummaryForeground) ?? KMColor.muted)
            .frame(width: 36, height: 36).background(status.map(reconciliationSummaryBackground) ?? KMColor.sunken, in: Circle())
    }

    private var noteText: some View {
        // PWA's later .record-note CSS rule overrides the note tone.
        Text("\(KMReconciliationPresentation.shortDay(statement.usedDate)) · \(note)")
            .font(KMTypography.body(13, weight: .medium)).foregroundStyle(KMColor.muted)
    }
}
