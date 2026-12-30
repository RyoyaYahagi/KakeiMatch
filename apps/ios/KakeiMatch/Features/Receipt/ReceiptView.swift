import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private enum KMReceiptCategoryTarget: Identifiable {
    case allItems
    case item(String)

    var id: String {
        switch self {
        case .allItems: "all-items"
        case .item(let itemId): "item:\(itemId)"
        }
    }
}

struct ReceiptView: View {
    var source: KMEntryDestination? = nil
    var receiptID: String? = nil
    /// PWA receiptEditor edit mode: an applied receipt opens as "支出の記録を編集".
    var editing = false
    /// The tapped detail row decides the first pane (category -> items).
    var initialPane: String? = nil
    var onSaved: (() -> Void)? = nil
    var onPosted: ((KMReceiptPosting) -> Void)? = nil
    @State private var addingAccount = false
    @Environment(\.repositories) private var repositories
    @State private var model = KMReceiptModel()
    @State private var photo: PhotosPickerItem?
    @State private var showsPhotos = false
    @State private var showsCamera = false
    @State private var showsImage = false
    @State private var confirmsReread = false
    @State private var optionalExpanded = false
    @State private var expandedItemID: String?
    @State private var expandedAdjustmentID: String?
    @State private var categoryTarget: KMReceiptCategoryTarget?
    @FocusState private var focusedField: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let totalResult = model.totalResult
        let totalCheck: KMReceiptPresentation.TotalCheck? = switch totalResult {
        case .success(let value): value
        case .failure: nil
        }
        let totalError: String? = switch totalResult {
        case .success: nil
        case .failure(let error): error.localizedDescription
        }
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: KMSpacing.space3) {
                        Text(editing ? "支出の記録を編集" : "レシートを登録する").font(KMTypography.body(22, weight: .bold)).accessibilityAddTraits(.isHeader)
                        tabs
                        if model.loading { ProgressView("レシートを読み込んでいます。") }
                        else if model.pane == "overview" { overview(totalCheck: totalCheck) }
                        else { itemList(totalCheck: totalCheck) }
                    }
                    .foregroundStyle(KMColor.text)
                    .padding(.horizontal, KMSpacing.space4).padding(.bottom, KMSpacing.space3)
                }
                .onChange(of: focusedField) { _, field in
                    if let field { scroll.scrollTo(field, anchor: .center) }
                }
                if model.pane == "overview" || model.didSave || model.isReading || isFailed || model.error != nil || model.status != nil || totalError != nil {
                    VStack(alignment: .leading, spacing: KMSpacing.space2) {
                        if let totalError {
                            Text("! \(totalError)").font(KMTypography.note).foregroundStyle(KMColor.danger)
                        }
                        if let error = separateEditorError {
                            Text("! \(error)").font(KMTypography.note).foregroundStyle(KMColor.danger)
                                .accessibilityIdentifier("receipt.error")
                            if model.blockedByUnclassifiedItems {
                                Button(model.pane == "items" ? "未選択の品目へ移動" : "品目一覧でカテゴリを選ぶ") {
                                    jumpToFirstUnclassifiedItem(scroll: scroll)
                                }
                                .buttonStyle(KMButtonStyle(role: .text))
                                .accessibilityIdentifier("receipt.jumpToUnclassified")
                            }
                        }
                    if let status = model.status {
                        Text(status).font(KMTypography.note).foregroundStyle(KMColor.muted)
                            .accessibilityIdentifier("receipt-save-state")
                    }
                    if model.didSave {
                        Button(editing ? "記録詳細へ" : "記録一覧へ") { onSaved?() }.buttonStyle(KMButtonStyle(role: .primary))
                            .accessibilityIdentifier("receipt.recordsButton")
                    } else if model.isReading {
                        Button(model.phase == .categorizing ? "分類を待っています…" : "読み取り中…") {}
                            .buttonStyle(KMButtonStyle(role: .primary)).disabled(true)
                        Button(model.phase == .categorizing ? "分類を待たずに自分で選ぶ" : "待たずに手で入力する") { model.stopWaiting() }
                            .buttonStyle(KMButtonStyle(role: .text)).accessibilityIdentifier("receipt.stopWaiting")
                    } else if case .failed(let failure) = model.phase {
                        readingFailureActions(failure)
                    } else if model.pane == "overview" {
                        if model.accounts.isEmpty {
                            Text("支払元を追加すると登録できます。").font(KMTypography.note)
                                .accessibilityIdentifier("receipt.accountRequired")
                        }
                        saveButton
                    }
                }
                .padding(.horizontal, KMSpacing.space4).padding(.vertical, KMSpacing.space3)
                .frame(maxWidth: .infinity, alignment: .leading).background(KMColor.bg)
                .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
                }
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("receipt.screen")
        .task {
            await model.load(repositories, receiptID: receiptID, editing: editing)
            if let initialPane { model.pane = initialPane }
            if receiptID == nil && repositories?.fixtureName != "receipt" { openSource() }
        }
        .onDisappear {
            if !showsImage && !showsCamera && !showsPhotos { model.stopWaiting() }
            Task { await model.flushDraft() }
        }
        .sheet(item: $model.redactionPreview) { preview in
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("写真の送信を止めました。隠した箇所を確認し、写真を撮り直すか、手で入力してください。")
                        if let image = UIImage(data: preview.data) {
                            Image(uiImage: image).resizable().scaledToFit()
                                .accessibilityLabel("マスク処理後のレシート写真")
                        }
                    }
                    .padding()
                }
                .navigationTitle("写真の確認")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("閉じる") { model.redactionPreview = nil }
                    }
                }
            }
        }
        .onChange(of: model.draftSnapshot) { _, _ in model.scheduleDraftSave() }
        .sheet(isPresented: $addingAccount) {
            KMQuickAccountForm(bankOnly: false) { account in
                model.accounts.append(account)
                model.accountId = account.id
            }
        }
        .onChange(of: model.didSave) { _, saved in
            // PWA local-ui.ts: an edited receipt returns to its detail after the save.
            // Keep the editor open when the ledger saved but the learning write failed.
            if saved && editing && model.error == nil { onSaved?() }
            if saved && !editing && model.error == nil, let posting = model.posting { onPosted?(posting) }
        }
        .onChange(of: model.phase) { _, phase in
            let message: String
            switch phase {
            case .reading: message = "文字を読み取っています"
            case .categorizing: message = "品目をカテゴリに分けています"
            case .failed(let failure):
                let view = KMReceiptPresentation.readingFailure(failure, guest: model.failedAsGuest)
                let title = view.title.hasPrefix("! ") ? String(view.title.dropFirst(2)) : view.title
                message = "\(title)。\(view.message)"
            case .idle: message = model.status ?? "入力できます"
            }
            UIAccessibility.post(notification: .announcement, argument: message)
        }
        .alert("もう一度読み取りますか？", isPresented: $confirmsReread) {
            Button("読み取る") { requestReceiptAIReading() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text(model.receiptMaskingEnabled
                ? "もう一度読み取るとAIの利用枠を消費し、入力内容を読み取り結果で置き換えます。続けますか？"
                : "現在マスキングはオフのため、個人情報を隠さず写真をそのまま送信します。AIの利用枠を消費し、入力内容を読み取り結果で置き換えます。続けますか？")
        }
        .overlay {
            if model.needsGuestStart { guestStartDialog }
        }
        .photosPicker(isPresented: $showsPhotos, selection: $photo, matching: .images, preferredItemEncoding: .current)
        .onChange(of: photo) { _, value in
            Task {
                do {
                    guard let value, let data = try await value.loadTransferable(type: Data.self) else { return }
                    let mime = value.supportedContentTypes.first?.preferredMIMEType ?? ""
                    await model.selectImage(data, contentType: mime)
                } catch { model.error = "写真を開けませんでした。もう一度選んでください。" }
            }
        }
        .fullScreenCover(isPresented: $showsCamera) {
            KMReceiptCamera { data in
                showsCamera = false
                if let data { Task { await model.selectImage(data, contentType: "image/jpeg") } }
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showsImage) {
            if let data = model.imageData, let image = UIImage(data: data) { KMReceiptImageViewer(image: image) }
        }
        .fullScreenCover(item: $categoryTarget) { target in
            KMBottomSheet(title: "カテゴリを選ぶ", isPresented: Binding(
                get: { categoryTarget != nil },
                set: { if !$0 { categoryTarget = nil } }
            )) {
                categoryPicker(for: target)
            }
            .presentationBackground(.clear)
        }
    }

    private var guestStartDialog: some View {
        KMGuestStartDialog(identifierPrefix: "receipt", cancel: { model.cancelGuestStart() }, start: { await model.confirmGuestStart() })
    }

    private var separateEditorError: String? {
        guard let error = model.error else { return nil }
        if case .failed(let failure) = model.phase,
           (error == KMReceiptPresentation.failureMessage(failure, isGuest: model.failedAsGuest)
                || error == KMReceiptPresentation.failureMessage(failure)) {
            return nil
        }
        return error
    }

    private func requestReceiptAIReading() {
        Task {
            let maskingEnabled = (try? await repositories?.settings.settings())?.receiptMaskingEnabled ?? true
            model.receiptMaskingEnabled = maskingEnabled
            KMNativeAIConsent.shared.request(purpose: .receipt, receiptMaskingEnabled: maskingEnabled) {
                model.startReading()
            }
        }
    }

    private func readingFailureActions(_ failure: KMAPIError) -> some View {
        let presentation = KMReceiptPresentation.readingFailure(failure, guest: model.failedAsGuest)
        return VStack(alignment: .leading, spacing: KMSpacing.space2) {
            Text(presentation.title)
                .font(KMTypography.body(15, weight: .bold)).foregroundStyle(KMColor.danger)
                .accessibilityIdentifier("receipt.failureTitle")
            Text(presentation.message).font(KMTypography.note).fixedSize(horizontal: false, vertical: true)
            Text(model.imageIsSaved ? "写真と入力した内容はこの端末に残っています。" : "入力した内容はそのままです。")
                .font(KMTypography.note).foregroundStyle(KMColor.muted)
            Button("手で入力して続ける") { model.stopWaiting(); model.error = nil }
                .buttonStyle(KMButtonStyle(role: .primary)).accessibilityIdentifier("receipt.manualButton")
            if KMReceiptPresentation.retryable(failure) {
                Button("もう一度読み取る") {
                    confirmsReread = model.receipt?.extraction != nil
                    if !confirmsReread { requestReceiptAIReading() }
                }
                .buttonStyle(KMButtonStyle(role: .secondary)).accessibilityIdentifier("receipt.retryButton")
            }
            if presentation.photoProblem {
                Button("撮り直す") { openCamera() }
                    .buttonStyle(KMButtonStyle(role: .secondary)).accessibilityIdentifier("receipt.retakeButton")
            }
        }
        .padding(KMSpacing.space3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(KMColor.dangerSoft, in: RoundedRectangle(cornerRadius: KMRadius.lg))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("receipt.failure")
    }

    private var saveButton: some View {
        Button { focusedField = nil; Task { await model.save() } } label: {
            Text(model.saving ? (editing ? "保存しています…" : "登録しています…") : (editing ? "変更を保存する" : "登録する"))
                .font(KMTypography.body(17, weight: .bold)).frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(KMButtonStyle(role: .primary)).accessibilityIdentifier("receipt.saveButton")
        .disabled(model.saving || !model.canSave || model.isReading || model.didSave || model.accounts.isEmpty)
    }

    private var tabs: some View {
        let unclassifiedCount = model.unclassifiedItemCount
        return HStack(spacing: KMSpacing.space1) {
            tab("全体", pane: "overview", identifier: "receipt.overviewTab")
            tab(
                unclassifiedCount > 0 ? "品目一覧（△\(unclassifiedCount)）" : "品目一覧",
                pane: "items",
                identifier: "receipt.itemsTab",
                emphasizedWarning: unclassifiedCount > 0,
                accessibilityLabel: unclassifiedCount > 0 ? "品目一覧、未選択\(unclassifiedCount)件" : "品目一覧"
            )
        }
        .padding(.horizontal, KMSpacing.space1)
        .background(KMColor.sunken, in: RoundedRectangle(cornerRadius: KMRadius.lg))
    }
    private func tab(_ title: String, pane: String, identifier: String,
                     emphasizedWarning: Bool = false, accessibilityLabel: String? = nil) -> some View {
        Button { focusedField = nil; model.pane = pane } label: {
            Text(title).font(KMTypography.body(14, weight: model.pane == pane ? .bold : .medium))
                .foregroundStyle(emphasizedWarning ? KMColor.warning : (model.pane == pane ? KMColor.text : KMColor.muted))
                // Keep the 44pt target while the scaled label grows past 36pt.
                .frame(maxWidth: .infinity, minHeight: dynamicTypeSize.isAccessibilitySize ? 44 : 36)
                .background(model.pane == pane ? KMColor.surface : .clear, in: RoundedRectangle(cornerRadius: KMRadius.sm))
                .frame(minHeight: 44)
        }.buttonStyle(.plain).accessibilityIdentifier(identifier)
            .accessibilityLabel(accessibilityLabel ?? title)
            .accessibilityAddTraits(model.pane == pane ? .isSelected : [])
    }

    private func overview(totalCheck: KMReceiptPresentation.TotalCheck?) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            if let image = model.previewImage {
                GeometryReader { geometry in
                    let ratio = image.size.width / image.size.height
                    let width = max(0, min(geometry.size.width, 280 * ratio))
                    Button { showsImage = true } label: {
                        Image(uiImage: image).resizable().scaledToFit()
                            .frame(width: width, height: width / ratio)
                            .overlay(alignment: .bottomTrailing) {
                                Image(systemName: "magnifyingglass").padding(8).background(KMColor.surface, in: Circle()).padding(8)
                            }
                            .overlay { if model.isReading { KMScanBand() } }
                            .overlay(alignment: .topTrailing) {
                                if model.isReading {
                                    Text("読み取り中").font(KMTypography.body(12, weight: .bold)).foregroundStyle(KMColor.bg)
                                        .padding(.vertical, 2).padding(.horizontal, KMSpacing.space3)
                                        .background(KMColor.text, in: Capsule()).padding(KMSpacing.space2)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("レシート画像を拡大して見る").accessibilityIdentifier("receipt.imagePreview")
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }.frame(height: 280)
            } else if model.isDecodingPreview {
                // Reserves the preview height so the layout does not jump when the image appears.
                RoundedRectangle(cornerRadius: KMRadius.md).fill(KMColor.surface)
                    .frame(height: 280).accessibilityHidden(true)
            } else if model.receipt?.availableImage != nil {
                Text("レシート画像の原本はありません。原本の確認・再解析はできません。保存済みの内容は利用できます。")
                    .font(KMTypography.note).foregroundStyle(KMColor.muted)
            } else if !editing {
                VStack(alignment: .leading, spacing: KMSpacing.space2) {
                    if model.receipt?.image?.retention == .removed {
                        Text("アプリ内のレシート写真は削除されています。入力した内容や読み取り結果は残っています。必要なら写真を選び直してください。")
                            .font(KMTypography.note)
                            .foregroundStyle(KMColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("receipt.imageRemovedNotice")
                    }
                    HStack {
                        Button("レシートを撮る") { openCamera() }.accessibilityIdentifier("receipt.cameraButton")
                        Button("写真から") { showsPhotos = true }.accessibilityIdentifier("receipt.imageInput")
                    }.buttonStyle(KMButtonStyle(role: .text))
                }
            }
            if !editing { warningBand }
            if !editing, model.imageData != nil {
                Text("写真は登録まで端末に保存し、登録後にアプリから削除します（未登録も30日で自動削除）。")
                    .font(KMTypography.body(14)).foregroundStyle(KMColor.muted)
                if model.isReading { progress }
                if !model.isReading && !isFailed {
                    if !model.receiptMaskingEnabled {
                        Text("△ マスキングがオフのため、個人情報を隠さずに写真をそのまま送信します。")
                            .font(KMTypography.note)
                            .foregroundStyle(KMColor.warning)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("receipt.maskingOffWarning")
                    }
                    Button(model.receipt?.extraction == nil ? "AIで読み取る" : "再読み取り") {
                        if model.receipt?.extraction != nil { confirmsReread = true }
                        else { requestReceiptAIReading() }
                    }
                        .buttonStyle(KMButtonStyle(role: .text)).accessibilityIdentifier("receipt.aiButton")
                        .disabled(!model.imageIsSaved || model.didSave)
                    if !model.imageIsSaved {
                        Text("写真はまだ保存されていません。画像は記録に添付されません。手入力した内容を登録できます。")
                            .font(KMTypography.note).foregroundStyle(KMColor.muted)
                    }
                }
            }
            VStack(spacing: 0) {
                row("金額", field: .totalAmountYen, id: "receipt-amount") {
                    TextField("", text: field($model.amount, review: .totalAmountYen))
                        .font(KMTypography.number(30, weight: .bold)).keyboardType(.numberPad)
                        .accessibilityLabel("金額（円）").accessibilityIdentifier("receipt-amount")
                        .focused($focusedField, equals: "receipt-amount")
                    if let check = totalCheck {
                        Text(check.label).font(KMTypography.note).foregroundStyle(check.matches ? KMColor.success : KMColor.warning)
                            .accessibilityLabel(check.accessibleLabel).accessibilityIdentifier("receipt-total-check")
                    }
                }
                row("店名", field: .merchant, id: "receipt-merchant") {
                    TextField("", text: field($model.merchant, review: .merchant)).textInputAutocapitalization(.never)
                        .accessibilityLabel("店名").accessibilityIdentifier("receipt-merchant").focused($focusedField, equals: "receipt-merchant")
                }
                row("日付", field: .purchasedDate, id: "receipt-date") {
                    HStack(spacing: 0) {
                        DatePicker("日付", selection: dateBinding, displayedComponents: .date).labelsHidden()
                            .environment(\.timeZone, TimeZone(identifier: "Asia/Tokyo")!).environment(\.locale, Locale(identifier: "ja_JP"))
                            .accessibilityIdentifier("receipt-date")
                        Spacer(minLength: 0)
                    }
                }
                row("カテゴリ", id: "receipt-category") {
                    if !model.items.isEmpty {
                        let summary = model.categorySummaryDisplay
                        let unclassifiedCount = model.unclassifiedItemCount
                        Button { model.pane = "items" } label: {
                            VStack(alignment: .leading, spacing: KMSpacing.space1) {
                                HStack {
                                    Text("品目ごと").font(KMTypography.body(14, weight: .semibold))
                                    Spacer()
                                    Text("\(summary.count)カテゴリ ›").font(KMTypography.note).foregroundStyle(KMColor.primary)
                                }
                                if unclassifiedCount > 0 {
                                    Text("△ 未選択 \(unclassifiedCount)件")
                                        .font(KMTypography.body(12, weight: .semibold))
                                        .foregroundStyle(KMColor.warning)
                                        .padding(.horizontal, KMSpacing.space2)
                                        .padding(.vertical, 2)
                                        .background(KMColor.warningSoft, in: Capsule())
                                        .accessibilityIdentifier("receipt.overviewUnclassified")
                                }
                                Text(summary.text).font(KMTypography.note).foregroundStyle(KMColor.muted).lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(unclassifiedCount > 0
                            ? "品目ごと。未選択\(unclassifiedCount)件。\(summary.text)。品目一覧を開く"
                            : "品目ごと。\(summary.text)。品目一覧を開く")
                        .accessibilityIdentifier("receipt.categoryItems")
                    } else {
                        Picker("カテゴリ", selection: $model.categoryId) {
                            Text("選択してください").tag("")
                            ForEach(model.categories) { Text($0.name).tag($0.id) }
                        }.accessibilityIdentifier("receipt-category")
                    }
                }
                row("支払元", id: "receipt-account") {
                    Picker("支払元", selection: $model.accountId) {
                        Text(model.accounts.isEmpty ? "まだありません" : "選択してください").tag("")
                        ForEach(model.accounts) { Text($0.name).tag($0.id) }
                    }.accessibilityIdentifier("receipt-account")
                    if !dynamicTypeSize.isAccessibilitySize { addAccountButton }
                }
                DisclosureGroup("時刻・メモ", isExpanded: $optionalExpanded) {
                    row("時刻", field: .purchasedTime, id: "receipt-time") {
                        TextField("HH:MM", text: field($model.time, review: .purchasedTime)).keyboardType(.numbersAndPunctuation)
                            .accessibilityIdentifier("receipt-time").focused($focusedField, equals: "receipt-time")
                    }
                    row("メモ", id: "receipt-memo") {
                        TextField("", text: $model.memo, axis: .vertical).accessibilityLabel("メモ").accessibilityIdentifier("receipt-memo")
                    }
                }.padding(.vertical, KMSpacing.space2).frame(minHeight: 52).disabled(model.isReading)
                Button { model.pane = "items" } label: {
                    HStack { Text("品目").foregroundStyle(KMColor.muted); Spacer(); Text("\(model.items.count)品目"); Image(systemName: "chevron.right") }
                        .frame(minHeight: 52)
                }.buttonStyle(.plain).accessibilityIdentifier("receipt.itemsEntry")
                Toggle("支出の計算に含めない", isOn: $model.excluded).frame(minHeight: 52).disabled(model.isReading)
                    .accessibilityIdentifier("manual-transaction-excluded")
            }
            .disabled(model.saving || model.didSave)
        }
    }
    private var isFailed: Bool { if case .failed = model.phase { true } else { false } }

    private var progress: some View {
        TimelineView(.periodic(from: model.startedReading, by: 1)) { timeline in
            VStack(alignment: .leading, spacing: 0) {
                progressRow(model.imageIsSaved ? .done : .failed, model.imageIsSaved ? "写真を保存しました" : "写真はまだ保存されていません", note: model.imageIsSaved ? "この端末に。読み取れなくても消えません" : "手で入力して続けられます")
                progressRow(isFailed ? .failed : model.phase == .categorizing ? .done : .now,
                    isFailed ? "読み取れませんでした" : model.phase == .categorizing ? "文字を読み取りました" : "文字を読み取っています",
                    note: isFailed ? (model.imageIsSaved ? "写真は残っています" : "入力した内容はそのままです") : model.phase == .reading ? KMReceiptPresentation.readingNote(elapsed: timeline.date.timeIntervalSince(model.startedReading)) : "")
                progressRow(model.phase == .categorizing ? .now : .todo, model.phase == .categorizing ? "品目をカテゴリに分けています" : "品目をカテゴリに分けます", note: "")
            }
            .animation(KMMotion.animation(reduceMotion), value: model.phase == .categorizing)
        }.accessibilityIdentifier("receipt.readingProgress")
    }
    private func progressRow(_ mark: KMStepMark.Phase, _ title: String, note: String) -> some View {
        HStack(alignment: .top, spacing: KMSpacing.space3) {
            KMStepMark(phase: mark)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(KMTypography.body(14)); if !note.isEmpty { Text(note).font(KMTypography.note).foregroundStyle(KMColor.muted) }
            }
            Spacer()
        }.padding(.vertical, KMSpacing.space2).overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

    @ViewBuilder private var warningBand: some View {
        if !model.warnings.isEmpty {
            VStack(alignment: .leading, spacing: KMSpacing.space2) {
                Text("△ 画像と照らし合わせてほしいところが\(model.warnings.count)件あります")
                    .bold().accessibilityIdentifier("receipt-review-title")
                ForEach(model.warnings) { warning in
                    HStack(alignment: .top) {
                        Button { showWarning(warning) } label: {
                            VStack(alignment: .leading, spacing: 4) { Text(warning.label).bold(); Text(warning.message) }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain).accessibilityIdentifier("receipt.warning.\(warning.id)")
                        Button("確認した") { Task { await model.review(warning) } }
                            .accessibilityLabel("\(warning.label)を確認した").accessibilityIdentifier("receipt.warningDone.\(warning.id)")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
            }.font(KMTypography.note).foregroundStyle(KMColor.text).padding(KMSpacing.space3)
                .background(KMColor.warningSoft, in: RoundedRectangle(cornerRadius: KMRadius.md))
                .disabled(model.isReading || model.saving || model.didSave)
        }
    }

    private func itemList(totalCheck: KMReceiptPresentation.TotalCheck?) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            Button("全品目を同じカテゴリにする") { categoryTarget = .allItems }
                .font(KMTypography.body(14, weight: .semibold)).foregroundStyle(KMColor.primary)
                .frame(minHeight: 44, alignment: .leading)
                .accessibilityIdentifier("receipt.applyCategoryToAll")
                .disabled(model.items.isEmpty || model.isReading || model.saving || model.didSave)
            Text("購入内容").font(KMTypography.body(17, weight: .bold)).padding(.top, KMSpacing.space4)
            VStack(spacing: 0) {
                ForEach(model.items) { item in itemRow(item) }
            }
            Button("＋ 品目を追加") {
                expandedItemID = model.addItem()
                expandedAdjustmentID = nil
            }
            .font(KMTypography.body(15, weight: .semibold)).foregroundStyle(KMColor.primary)
            .frame(minHeight: 44, alignment: .leading).accessibilityIdentifier("receipt.addItem")
            .disabled(model.isReading || model.saving || model.didSave)

            Text("値引き・調整").font(KMTypography.body(17, weight: .bold))
            ForEach(model.adjustments) { adjustment in
                adjustmentRow(adjustment)
            }
            Button("＋ 値引き・調整を追加") {
                expandedAdjustmentID = model.addAdjustment()
                expandedItemID = nil
            }
            .font(KMTypography.body(15, weight: .semibold)).foregroundStyle(KMColor.primary)
            .frame(minHeight: 44, alignment: .leading).accessibilityIdentifier("receipt.addAdjustment")
            .disabled(model.isReading || model.saving || model.didSave)

            taxSection
            if let check = totalCheck, !check.matches {
                Text("購入内容との差額は\(check.difference < 0 ? "−" : "+")\(KMAmountFormatter.yen(check.difference))です。入力した合計金額を保ちます。値引きや税額を確認してください。")
                    .font(KMTypography.note).foregroundStyle(KMColor.warning).accessibilityIdentifier("receipt-difference")
            }
            if !model.isReading && !model.didSave {
                saveButton.padding(.top, KMSpacing.space2)
            }
        }
    }

    @ViewBuilder private var taxSection: some View {
        if model.hasMultipleTaxRates {
            VStack(spacing: 0) {
                ForEach(Array(model.taxes.enumerated()), id: \.offset) { index, entry in
                    let rateLabel = KMReceiptPresentation.taxRateLabel(entry.ratePercent)
                    let fieldID = "receipt-tax-\(index)"
                    row("税額（\(rateLabel)）", field: index == 0 ? .taxAmountYen : nil, id: fieldID) {
                        TextField("", text: taxRateAmountBinding(at: index))
                            .keyboardType(.numberPad)
                            .accessibilityLabel("税額 \(rateLabel)（円）")
                            .accessibilityIdentifier(fieldID)
                            .focused($focusedField, equals: fieldID)
                    }
                }
            }
            .disabled(model.isReading || model.saving || model.didSave)
        } else {
            row("税額（任意）", field: .taxAmountYen, id: "receipt-tax") {
                TextField("", text: singleTaxBinding).keyboardType(.numberPad)
                    .accessibilityLabel("税額（円・任意）").accessibilityIdentifier("receipt-tax").focused($focusedField, equals: "receipt-tax")
            }.disabled(model.isReading || model.saving || model.didSave)
        }
    }

    private func itemRow(_ item: KMReceiptItem) -> some View {
        VStack(spacing: 0) {
            Button {
                focusedField = nil
                KMMotion.perform(reduceMotion) {
                    expandedAdjustmentID = nil
                    expandedItemID = expandedItemID == item.id ? nil : item.id
                }
            } label: {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: KMSpacing.space1) {
                            HStack(alignment: .top, spacing: KMSpacing.space2) {
                                itemTitle(item).lineLimit(2)
                                Spacer(minLength: KMSpacing.space1)
                                itemChevron(item)
                            }
                            HStack(spacing: KMSpacing.space2) {
                                itemAmount(item)
                                Spacer(minLength: 0)
                                itemCategoryBadge(item.categoryId, lineLimit: 2)
                            }
                            if model.hasUnreviewedItemWarning(item.id) {
                                Text("△ 写真と確認").font(KMTypography.note).foregroundStyle(KMColor.warning)
                            }
                        }
                    } else {
                        HStack(spacing: KMSpacing.space2) {
                            VStack(alignment: .leading, spacing: 2) {
                                itemTitle(item).lineLimit(1)
                                if model.hasUnreviewedItemWarning(item.id) { Text("△ 写真と確認").font(KMTypography.note).foregroundStyle(KMColor.warning) }
                            }
                            Spacer(minLength: KMSpacing.space1)
                            itemAmount(item)
                            itemCategoryBadge(item.categoryId, lineLimit: 1)
                            itemChevron(item)
                        }
                    }
                }
                .font(KMTypography.body(14)).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("receipt.row.\(item.id)")

            if expandedItemID == item.id {
                VStack(spacing: 0) {
                    row("品目名", id: "receipt-item-name-\(item.id)") {
                        TextField("品目名", text: itemNameBinding(item.id))
                            .accessibilityLabel("品目名").accessibilityIdentifier("receipt.item.name.\(item.id)")
                    }
                    row("金額（円）", id: "receipt-item-amount-\(item.id)") {
                        TextField("金額", text: itemAmountBinding(item.id)).keyboardType(.numberPad)
                            .accessibilityLabel("金額（円）").accessibilityIdentifier("receipt.item.amount.\(item.id)")
                    }
                    row("数量（任意）", id: "receipt-item-quantity-\(item.id)") {
                        TextField("任意", text: itemQuantityBinding(item.id)).keyboardType(.decimalPad)
                            .accessibilityLabel("数量（任意）").accessibilityIdentifier("receipt.item.quantity.\(item.id)")
                    }
                    row("単価（円・任意）", id: "receipt-item-unit-\(item.id)") {
                        TextField("任意", text: itemUnitPriceBinding(item.id)).keyboardType(.numberPad)
                            .accessibilityLabel("単価（円・任意）").accessibilityIdentifier("receipt.item.unitPrice.\(item.id)")
                    }
                    Button { categoryTarget = .item(item.id) } label: {
                        HStack {
                            Text("カテゴリ").font(KMTypography.note).foregroundStyle(KMColor.muted)
                            Spacer()
                            if KMReceiptPresentation.isUnclassifiedCategory(item.categoryId) {
                                unselectedCategoryPill
                            } else {
                                Text(itemCategoryName(item.categoryId)).font(KMTypography.body(14)).foregroundStyle(KMColor.text)
                            }
                            Image(systemName: "chevron.right").font(KMTypography.note).foregroundStyle(KMColor.muted)
                        }.frame(minHeight: 44)
                            .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
                    }
                    .buttonStyle(.plain).accessibilityLabel("カテゴリ、\(itemCategoryName(item.categoryId))")
                    .accessibilityIdentifier("receipt.item.category.\(item.id)")
                    Button("品目を削除") {
                        model.removeItem(item.id)
                        expandedItemID = nil
                    }
                    .font(KMTypography.body(14)).foregroundStyle(KMColor.danger).frame(minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("receipt.item.delete.\(item.id)")
                }
                .padding(.leading, KMSpacing.space3)
                .transition(.opacity)
            }
            Rectangle().fill(KMColor.border).frame(height: 1)
        }
        .id("receipt-item-row-\(item.id)")
        .disabled(model.isReading || model.saving || model.didSave)
    }

    @ViewBuilder private func itemCategoryBadge(_ categoryId: String?, lineLimit: Int) -> some View {
        if KMReceiptPresentation.isUnclassifiedCategory(categoryId) {
            unselectedCategoryPill
        } else {
            Text(itemCategoryName(categoryId)).font(KMTypography.note).foregroundStyle(KMColor.muted).lineLimit(lineLimit)
        }
    }

    private var unselectedCategoryPill: some View {
        Text("△ 未選択")
            .font(KMTypography.body(12, weight: .semibold))
            .foregroundStyle(KMColor.warning)
            .padding(.horizontal, KMSpacing.space2)
            .padding(.vertical, 2)
            .background(KMColor.warningSoft, in: Capsule())
            .lineLimit(1)
    }

    private func jumpToFirstUnclassifiedItem(scroll: ScrollViewProxy) {
        focusedField = nil
        let switchedPane = model.pane != "items"
        model.pane = "items"
        if let targetId = model.firstUnclassifiedItemId {
            expandedAdjustmentID = nil
            expandedItemID = targetId
            let rowID = "receipt-item-row-\(targetId)"
            if switchedPane {
                Task { @MainActor in scroll.scrollTo(rowID, anchor: .center) }
            } else {
                scroll.scrollTo(rowID, anchor: .center)
            }
        }
    }

    private func itemTitle(_ item: KMReceiptItem) -> some View {
        Text(item.name.isEmpty ? "品目を入力" : item.name)
    }

    @ViewBuilder private func itemAmount(_ item: KMReceiptItem) -> some View {
        if let yen = item.amountYen { KMAmount(yen: yen) } else { Text("金額未入力").font(KMTypography.note) }
    }

    private func itemChevron(_ item: KMReceiptItem) -> some View {
        Image(systemName: "chevron.right")
            .font(KMTypography.note).foregroundStyle(KMColor.muted)
            .rotationEffect(.degrees(expandedItemID == item.id ? 90 : 0))
    }

    private func adjustmentRow(_ adjustment: KMReceiptAdjustment) -> some View {
        VStack(spacing: 0) {
            Button {
                focusedField = nil
                KMMotion.perform(reduceMotion) {
                    expandedItemID = nil
                    expandedAdjustmentID = expandedAdjustmentID == adjustment.id ? nil : adjustment.id
                }
            } label: {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: KMSpacing.space1) {
                            HStack(alignment: .top, spacing: KMSpacing.space2) {
                                adjustmentTitle(adjustment).lineLimit(2)
                                Spacer(minLength: KMSpacing.space1)
                                adjustmentChevron(adjustment)
                            }
                            HStack(spacing: KMSpacing.space2) {
                                Text(model.adjustmentDisplayAmount(for: adjustment.id)).font(KMTypography.number(14))
                                Spacer(minLength: 0)
                                adjustmentKindLabel(adjustment)
                            }
                        }
                    } else {
                        HStack(spacing: KMSpacing.space2) {
                            adjustmentTitle(adjustment).lineLimit(1)
                            Spacer(minLength: KMSpacing.space1)
                            Text(model.adjustmentDisplayAmount(for: adjustment.id)).font(KMTypography.number(14))
                            adjustmentKindLabel(adjustment)
                            adjustmentChevron(adjustment)
                        }
                    }
                }
                .font(KMTypography.body(14)).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityElement(children: .combine)
            .accessibilityIdentifier("receipt.adjustment.row.\(adjustment.id)")
            if expandedAdjustmentID == adjustment.id {
                VStack(spacing: 0) {
                    row("内容", id: "receipt-adjustment-label-\(adjustment.id)") {
                        TextField("内容", text: adjustmentLabelBinding(adjustment.id))
                            .accessibilityLabel("値引き・調整の内容").accessibilityIdentifier("receipt.adjustment.label.\(adjustment.id)")
                    }
                    row("種類", id: "receipt-adjustment-kind-\(adjustment.id)") {
                        Picker("種類", selection: adjustmentKindBinding(adjustment.id)) {
                            Text("値引き").tag(false)
                            Text("その他の調整（加算）").tag(true)
                        }.accessibilityIdentifier("receipt.adjustment.kind.\(adjustment.id)")
                    }
                    row(model.adjustmentIsAddition(for: adjustment.id) ? "調整額（円）" : "値引き額（円）", id: "receipt-adjustment-amount-\(adjustment.id)") {
                        TextField("金額", text: adjustmentAmountBinding(adjustment.id)).keyboardType(.numberPad)
                            .accessibilityLabel("値引き・調整額（円）").accessibilityIdentifier("receipt.adjustment.amount.\(adjustment.id)")
                    }
                    row("対象の品目（任意）", id: "receipt-adjustment-target-\(adjustment.id)") {
                        Picker("対象の品目（任意）", selection: adjustmentTargetBinding(adjustment.id)) {
                            Text("指定しない").tag("")
                            ForEach(model.items) { item in Text(item.name.isEmpty ? "品目を入力" : item.name).tag(item.id) }
                        }.accessibilityIdentifier("receipt.adjustment.target.\(adjustment.id)")
                    }
                    Button("値引き・調整を削除") {
                        model.removeAdjustment(adjustment.id)
                        expandedAdjustmentID = nil
                    }
                    .font(KMTypography.body(14)).foregroundStyle(KMColor.danger).frame(minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("receipt.adjustment.delete.\(adjustment.id)")
                }
                .padding(.leading, KMSpacing.space3)
                .transition(.opacity)
            }
            Rectangle().fill(KMColor.border).frame(height: 1)
        }
        .disabled(model.isReading || model.saving || model.didSave)
    }

    private func adjustmentTitle(_ adjustment: KMReceiptAdjustment) -> some View {
        Text(adjustment.label.isEmpty ? (model.adjustmentIsAddition(for: adjustment.id) ? "調整" : "値引き") : adjustment.label)
    }

    private func adjustmentKindLabel(_ adjustment: KMReceiptAdjustment) -> some View {
        Text(model.adjustmentIsAddition(for: adjustment.id) ? "その他の調整" : "値引き")
            .font(KMTypography.note).foregroundStyle(KMColor.muted)
    }

    private func adjustmentChevron(_ adjustment: KMReceiptAdjustment) -> some View {
        Image(systemName: "chevron.right")
            .font(KMTypography.note).foregroundStyle(KMColor.muted)
            .rotationEffect(.degrees(expandedAdjustmentID == adjustment.id ? 90 : 0))
    }

    @ViewBuilder private func categoryPicker(for target: KMReceiptCategoryTarget) -> some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: KMSpacing.space2), count: 4), spacing: KMSpacing.space2) {
                categoryChoice(nil, label: "未選択", target: target)
                ForEach(model.categories) { category in categoryChoice(category, label: category.name, target: target) }
            }
            .padding(.horizontal, KMSpacing.space4).padding(.vertical, KMSpacing.space3)
            .accessibilityElement(children: .contain).accessibilityIdentifier("receipt.categoryPicker")
        }
    }

    private func categoryChoice(_ category: KMCategory?, label: String, target: KMReceiptCategoryTarget) -> some View {
        let selected = isCategorySelected(category?.id, target: target)
        let visual = KMCategoryTone.visual(name: category?.name ?? label, id: category?.id)
        return Button {
            switch target {
            case .allItems: model.setAllItemCategories(category?.id)
            case .item(let itemId): model.setItemCategory(itemId, categoryId: category?.id)
            }
            categoryTarget = nil
        } label: {
            VStack(spacing: KMSpacing.space1) {
                KMIcon(name: visual.icon, size: 20).foregroundStyle(visual.tone.foreground)
                    .frame(width: 30, height: 30).background(visual.tone.background, in: Circle())
                Text(label).font(KMTypography.body(13, weight: selected ? .bold : .medium))
                    .foregroundStyle(KMColor.text).lineLimit(2).minimumScaleFactor(0.8).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .frame(maxWidth: .infinity, minHeight: 68).padding(.horizontal, KMSpacing.space1)
            .background(selected ? KMColor.primarySoft : KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.lg))
            .overlay(RoundedRectangle(cornerRadius: KMRadius.lg).stroke(selected ? KMColor.primary : KMColor.border, lineWidth: selected ? 2 : 1))
        }
        .buttonStyle(.plain).accessibilityLabel(label).accessibilityValue(selected ? "選択中" : "")
        .accessibilityIdentifier("receipt.categoryChoice.\(category?.id ?? "unselected")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func isCategorySelected(_ categoryId: String?, target: KMReceiptCategoryTarget) -> Bool {
        switch target {
        case .allItems: return !model.items.isEmpty && model.items.allSatisfy { $0.categoryId == categoryId }
        case .item(let itemId): return model.items.first(where: { $0.id == itemId })?.categoryId == categoryId
        }
    }

    private func itemCategoryName(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "未選択" }
        return model.categories.first(where: { $0.id == id })?.name ?? "カテゴリを選び直してください"
    }

    private func itemNameBinding(_ id: String) -> Binding<String> {
        Binding(get: { model.items.first(where: { $0.id == id })?.name ?? "" }, set: { model.setItemName(id, value: $0) })
    }
    private func itemAmountBinding(_ id: String) -> Binding<String> {
        Binding(get: { model.items.first(where: { $0.id == id })?.amountYen.map(String.init) ?? "" }, set: { model.setItemAmount(id, value: $0) })
    }
    private func itemQuantityBinding(_ id: String) -> Binding<String> {
        Binding(get: { model.items.first(where: { $0.id == id })?.quantity.map { NSDecimalNumber(decimal: $0).stringValue } ?? "" }, set: { model.setItemQuantity(id, value: $0) })
    }
    private func itemUnitPriceBinding(_ id: String) -> Binding<String> {
        Binding(get: { model.items.first(where: { $0.id == id })?.unitPriceYen.map(String.init) ?? "" }, set: { model.setItemUnitPrice(id, value: $0) })
    }
    private func adjustmentLabelBinding(_ id: String) -> Binding<String> {
        Binding(get: { model.adjustments.first(where: { $0.id == id })?.label ?? "" }, set: { model.setAdjustmentLabel(id, value: $0) })
    }
    private func adjustmentAmountBinding(_ id: String) -> Binding<String> {
        Binding(get: { model.adjustmentAmountText(for: id) }, set: { model.setAdjustmentAmount(id, value: $0) })
    }
    private func adjustmentKindBinding(_ id: String) -> Binding<Bool> {
        Binding(get: { model.adjustmentIsAddition(for: id) }, set: { model.setAdjustmentKind(id, isAddition: $0) })
    }
    private func adjustmentTargetBinding(_ id: String) -> Binding<String> {
        Binding(get: { model.adjustments.first(where: { $0.id == id })?.targetItemId ?? "" }, set: { model.setAdjustmentTarget(id, itemId: $0.isEmpty ? nil : $0) })
    }
    private var singleTaxBinding: Binding<String> {
        Binding(
            get: { model.tax },
            set: { value in
                model.setSingleTax(value)
                Task { await model.reviewField(.taxAmountYen) }
            }
        )
    }
    private func taxRateAmountBinding(at index: Int) -> Binding<String> {
        Binding(
            get: { model.taxAmountText(at: index) },
            set: { value in
                model.setTaxAmount(at: index, value: value)
                Task { await model.reviewField(.taxAmountYen) }
            }
        )
    }

    private var addAccountButton: some View {
        Button("＋ 追加") { focusedField = nil; addingAccount = true }
            .frame(minHeight: KMLayout.minimumHit).accessibilityIdentifier("receipt.addAccount")
    }

    private func row<Content: View>(_ title: String, field: KMReceiptExtraction.WarningField? = nil, id: String, @ViewBuilder content: () -> Content) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: KMSpacing.space1) {
                    HStack(spacing: KMSpacing.space2) {
                        rowTitle(title)
                        if id == "receipt-account" { Spacer(); addAccountButton }
                        if let field, model.warnings.contains(where: { $0.field == field }) {
                            warningMark
                        }
                    }
                    pendingValue(id: id, content: content)
                }
            } else {
                HStack(spacing: KMSpacing.space3) {
                    rowTitle(title).frame(width: 72, alignment: .leading)
                    pendingValue(id: id, content: content)
                    if let field, model.warnings.contains(where: { $0.field == field }) {
                        warningMark
                    }
                }
            }
        }
        .disabled(model.isReading && id != "receipt-account")
            .frame(minHeight: title == "金額" ? 64 : 52)
            .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }.id(id)
    }

    /// PWA input.ai-pending: the fields AI fills show a shining band instead of stale values while it reads.
    private static let aiFilledRows: Set<String> = ["receipt-amount", "receipt-merchant", "receipt-date"]
    private func pendingValue<Content: View>(id: String, @ViewBuilder content: () -> Content) -> some View {
        let pending = model.isReading && Self.aiFilledRows.contains(id)
        return content()
            .opacity(pending ? 0 : 1)
            .overlay(alignment: .leading) { if pending { KMPendingBand().transition(.opacity) } }
            .animation(KMMotion.animation(reduceMotion), value: pending)
    }

    private func rowTitle(_ title: String) -> some View {
        Text(title).font(KMTypography.note).foregroundStyle(KMColor.muted)
    }

    private var warningMark: some View {
        Text("△ 写真と確認").font(KMTypography.body(11)).foregroundStyle(KMColor.warning)
    }
    private func field(_ binding: Binding<String>, review: KMReceiptExtraction.WarningField) -> Binding<String> {
        Binding(get: { binding.wrappedValue }, set: { value in
            binding.wrappedValue = value; Task { await model.reviewField(review) }
        })
    }
    @MainActor private static let purchasedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
    private var dateBinding: Binding<Date> {
        Binding(get: {
            Self.purchasedDateFormatter.date(from: model.date) ?? repositories?.currentDate ?? Date()
        }, set: { value in model.date = KMDate(instant: value).rawValue; Task { await model.reviewField(.purchasedDate) } })
    }
    private func showWarning(_ warning: KMReceiptPresentation.Warning) {
        switch warning.field {
        case .items, .adjustments: model.pane = "items"
        case .taxAmountYen:
            model.pane = "items"
            focusedField = model.hasMultipleTaxRates ? "receipt-tax-0" : "receipt-tax"
        case .merchant: focusedField = "receipt-merchant"
        case .totalAmountYen: focusedField = "receipt-amount"
        case .purchasedDate: focusedField = "receipt-date"
        case .purchasedTime: optionalExpanded = true; focusedField = "receipt-time"
        case nil: showsImage = model.imageData != nil
        }
    }
    private func openSource() { if source == .photo { showsPhotos = true } else if source == .receipt { openCamera() } }
    private func openCamera() {
        if UIImagePickerController.isSourceTypeAvailable(.camera) { showsCamera = true }
        else { model.error = "この端末では撮影できません。「写真から」で画像を選んでください。"; showsPhotos = true }
    }
}
