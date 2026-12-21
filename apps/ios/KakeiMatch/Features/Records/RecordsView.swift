import SwiftUI

/// A route supplies either search filters or a canonical ledger ID, never both.
enum KMRecordsInitialRoute: Equatable {
    case search(KMRecordsSearchDraft)
    case detail(String)

    var searchDraft: KMRecordsSearchDraft? {
        if case .search(let draft) = self { return draft }
        return nil
    }

    var recordID: String? {
        if case .detail(let id) = self { return id }
        return nil
    }
}

struct RecordsView: View {
    var refreshToken = 0
    var initialRoute: KMRecordsInitialRoute?
    var onConsumeInitialRoute: (KMRecordsInitialRoute) -> Void = { _ in }
    var onDeleted: (KMTransactionDeletion) -> Void = { _ in }
    @Environment(\.repositories) private var repositories
    @Environment(\.unsavedWork) private var unsavedWork
    @State private var model: KMRecordsModel
    @State private var openingInitialDetail: Bool
    @State private var deferredRefresh = false

    init(refreshToken: Int = 0,
         initialRoute: KMRecordsInitialRoute? = nil,
         onConsumeInitialRoute: @escaping (KMRecordsInitialRoute) -> Void = { _ in },
         onDeleted: @escaping (KMTransactionDeletion) -> Void = { _ in }) {
        self.refreshToken = refreshToken
        self.initialRoute = initialRoute
        self.onConsumeInitialRoute = onConsumeInitialRoute
        self.onDeleted = onDeleted
        _model = State(initialValue: KMRecordsModel(initialSearch: initialRoute?.searchDraft))
        _openingInitialDetail = State(initialValue: initialRoute?.recordID != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = model.error {
                KMBanner(status: .danger, title: "操作を完了できませんでした。", detail: error,
                    actionTitle: model.page == .list ? "もう一度読み込む" : nil,
                    action: model.page == .list ? { Task { await model.reload() } } : nil)
                    .padding(.bottom, KMSpacing.space3)
            }
            if let message = model.message, !(model.page == .detail && message == "変更を保存しました。") {
                Text(message).font(KMTypography.note).foregroundStyle(KMColor.muted)
                    .accessibilityIdentifier("records.message").padding(.vertical, KMSpacing.space2)
            }
            if openingInitialDetail {
                ProgressView("記録を読み込んでいます。")
                    .frame(maxWidth: .infinity).padding(.vertical, KMSpacing.space6)
                    .accessibilityIdentifier("records.openingDetail")
            } else {
                switch model.page {
                case .list: list
                case .search: KMRecordsSearchView(model: model)
                case .detail: KMRecordDetailView(model: model, onDeleted: onDeleted)
                case .pending: EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("records.screen")
        .task {
            let route = initialRoute
            await model.configure(repositories)
            guard !Task.isCancelled else { return }
            let openedRequestedRecord: Bool
            if let id = route?.recordID {
                openedRequestedRecord = model.loaded ? await model.open(id: id) == .opened : false
            } else {
                openedRequestedRecord = true
            }
            guard !Task.isCancelled else { return }
            openingInitialDetail = false
            if let route { onConsumeInitialRoute(route) }
            if deferredRefresh {
                deferredRefresh = false
                // A refresh must not erase the explanation when the requested ID could not be opened.
                if openedRequestedRecord { await model.reload() }
            }
        }
        // タブ切替や「＋」でこの画面ごと消えるとき、AppShellが編集中かを聞いて確認を出す。
        .onAppear {
            let records = model
            unsavedWork?.registerRecordEdit(isDirty: { records.hasUnsavedEdit }, save: { await records.saveEdits() })
        }
        .onChange(of: refreshToken) { _, _ in
            if openingInitialDetail { deferredRefresh = true }
            else { Task { await model.reload() } }
        }

    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("記録").font(KMTypography.body(22, weight: .bold)).foregroundStyle(KMColor.text)
                Spacer()
                Button { Task { await model.showSearch() } } label: {
                    KMIcon(name: "search", size: 20).foregroundStyle(KMColor.text)
                        .frame(width: 44, height: 44).background(KMColor.surface, in: Circle())
                        .overlay { Circle().strokeBorder(KMColor.borderStrong, lineWidth: 1).allowsHitTesting(false) }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain).accessibilityLabel("検索・絞り込み")
                .accessibilityIdentifier("records.search").disabled(model.busy)
            }
            .padding(.top, KMSpacing.space2).padding(.bottom, KMSpacing.space3)
            if model.busy && !model.loaded { ProgressView("記録を読み込んでいます。").padding(.vertical, KMSpacing.space6) }
            VStack(spacing: KMSpacing.space2) {
                ForEach(model.days) { day in
                    VStack(spacing: 0) {
                        dayHeader(KMRecordsPresentation.dayLabel(day.date), total: day.balanceYen)
                        ForEach(day.records) { row in
                            KMRecordRow(record: KMRecordsPresentation.summary(row, accounts: model.accounts,
                                receipt: model.receipts.first { $0.registration.actualTransactionId == row.id },
                                filter: model.filter, needsReview: model.reviewIDs.contains(row.id)), identifier: "records.row.\(row.id)") {
                                    Task { await model.open(row) }
                                }
                                .disabled(model.busy)
                                .overlay(alignment: .bottom) {
                                    if row.id == day.records.last?.id { Rectangle().fill(KMColor.bg).frame(height: 1) }
                                }
                                .accessibilityAddTraits(.isButton)
                        }
                    }
                }
            }.padding(.top, KMSpacing.space2)
            if model.loaded && model.days.isEmpty {
                Text(model.filter == .all ? "まだ記録がありません。" : "この種類の記録はありません。")
                    .font(KMTypography.text).foregroundStyle(KMColor.muted)
                    .padding(.top, KMSpacing.space6).accessibilityIdentifier("records.empty")
                if model.filter == .all {
                    Text("下の＋から記録を追加できます。")
                        .font(KMTypography.text).foregroundStyle(KMColor.muted)
                        .padding(.bottom, KMSpacing.space6).accessibilityIdentifier("records.emptyHint")
                }
            }
        }
    }

    private func dayHeader(_ label: String, total: Int) -> some View {
        HStack(spacing: KMSpacing.space2) {
            Text(label).font(KMTypography.body(13, weight: .bold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if total != 0 {
                Text(KMAmountFormatter.signed(total, kind: .expense)).font(KMTypography.number(13, weight: .bold))
            }
        }
        .foregroundStyle(KMColor.muted)
        .padding(.top, KMSpacing.space3).padding(.bottom, KMSpacing.space1)
        .frame(minHeight: 36)
        .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

}
