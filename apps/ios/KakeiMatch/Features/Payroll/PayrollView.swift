import PhotosUI
import SwiftUI

struct PayrollView: View {
    var onCancel: () -> Void = {}
    var onSaved: () -> Void = {}
    var onPosted: ((KMTransaction?) -> Void)?
    @State private var addingAccount = false
    @Environment(\.repositories) private var repositories
    @Environment(\.unsavedWork) private var unsavedWork
    @State private var model = KMPayrollModel()
    @State private var photo: PhotosPickerItem?
    @State private var showsCamera = false
    @State private var showsDetails = false
    @State private var showsDuplicateConfirmation = false
    @FocusState private var focusedField: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: KMSpacing.space3) {
                    Text(model.comparing ? "写真と見比べてください" : model.hasPhoto ? "見せたくない所を隠す" : model.manual ? "給与を入力" : "給与明細から入力")
                        .font(KMTypography.body(22, weight: .bold)).foregroundStyle(KMColor.text)
                        .accessibilityAddTraits(.isHeader)
                    Text("写真は保存しません。氏名・社員番号・マイナンバー・住所・生年月日・口座番号・支店番号・QRコードを隠してから読み取ります。")
                        .font(KMTypography.body(14)).foregroundStyle(KMColor.muted).fixedSize(horizontal: false, vertical: true)
                    if model.loading {
                        ProgressView("給与明細を読み込んでいます。")
                    } else {
                        if model.hasPhoto {
                            photoStep
                        } else if !model.showsForm {
                            photoControls.disabled(photo != nil)
                        } else if model.manual && !model.hasPendingRecord {
                            Button("戻る") { model.manual = false }.accessibilityIdentifier("payroll.back")
                        }
                        if !model.hasPhoto || model.comparing { feedback }
                        if model.showsForm { form }
                    }
                }
                .foregroundStyle(KMColor.text)
                .padding(.horizontal, KMSpacing.space4).padding(.bottom, KMSpacing.space3)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("payroll.screen")
        .overlay {
            if model.needsGuestStart {
                KMGuestStartDialog(identifierPrefix: "payroll", cancel: { model.cancelGuestStart() }, start: { await model.confirmGuestStart() })
            }
        }
        .task { await model.load(repositories) }
        .onAppear {
            let payroll = model
            unsavedWork?.registerEntry(.payroll) { payroll.hasUnsavedInput }
        }
        .onDisappear { if !showsCamera { model.cancel() } }
        .onChange(of: model.reviewFingerprint) { _, _ in
            if !model.hasPendingRecord && !model.saved && !model.isDraftPreview { model.reviewed = false }
        }
        .onChange(of: model.saved) { _, saved in
            if saved { onPosted?(model.savedTransaction) }
        }
        .sheet(isPresented: $addingAccount) {
            KMQuickAccountForm(bankOnly: true) { account in
                model.accounts.append(account)
                model.accountId = account.id
            }
        }
        .task(id: photo) {
            guard let item = photo else { return }
            defer { if photo == item { photo = nil } }
            do {
                let type = item.supportedContentTypes.first?.preferredMIMEType ?? ""
                guard ["image/jpeg", "image/png", "image/webp"].contains(type),
                      let data = try await item.loadTransferable(type: Data.self) else {
                    throw KMAPIError.invalidRequest
                }
                guard !Task.isCancelled, photo == item else { return }
                model.selectImage(data, contentType: type)
            } catch {
                guard !Task.isCancelled else { return }
                model.error = "写真を開けませんでした。JPEG・PNG・WebPを選んでください。"
            }
        }
        .fullScreenCover(isPresented: $showsCamera) {
            KMReceiptCamera { data in
                showsCamera = false
                if let data { model.selectImage(data, contentType: "image/jpeg") }
            }
            .ignoresSafeArea()
        }
        .confirmationDialog("同じ月の給与・定期給与を確認してください。", isPresented: $showsDuplicateConfirmation, titleVisibility: .visible) {
            Button("それでも登録", role: .destructive) { Task { await model.save(allowDuplicate: true) } }
            Button("キャンセル", role: .cancel) {}
        } message: { Text(model.duplicateMessage ?? "") }
    }

    private var photoControls: some View {
        VStack(spacing: KMSpacing.space3) {
            Text("写真は登録すると消えます。").font(KMTypography.note)
            Button("給与明細を撮る") { showsCamera = true }
                .buttonStyle(KMButtonStyle(role: .primary)).accessibilityIdentifier("payroll.cameraButton")
            PhotosPicker(selection: $photo, matching: .images, photoLibrary: .shared()) {
                Text("写真を選ぶ").font(KMTypography.body(16, weight: .bold)).foregroundStyle(KMColor.primary)
                    .frame(minHeight: KMLayout.minimumHit)
            }
            .buttonStyle(KMButtonStyle(role: .secondary))
            .accessibilityIdentifier("payroll.photoButton")
            manualButton
        }
    }

    private var manualButton: some View {
        Button(model.error == nil ? "写真を使わず入力する" : "手で入力する") {
            model.chooseAgain(manual: true)
        }.buttonStyle(KMButtonStyle(role: .text)).accessibilityIdentifier("payroll.manual")
    }

    @ViewBuilder private var photoStep: some View {
        if !model.hasPendingRecord {
            Button(model.comparing ? "隠す所を直す" : "写真を選び直す") {
                if model.comparing { model.comparing = false; model.reviewed = false }
                else { model.chooseAgain() }
            }.disabled(model.reading || model.saving).accessibilityIdentifier("payroll.changePhoto")
        }
        if !model.comparing { feedback }
        if let image = model.previewImage {
            maskingPreview(image)
            if model.comparing {
                Text("この写真は端末の中だけにあり、登録すると消えます。").font(KMTypography.note)
            } else {
                HStack {
                    Button("1つ戻す") { model.changeMasks(Array(model.masks.dropLast())) }
                        .accessibilityIdentifier("payroll.undoMask")
                    Button("すべて消す") { model.changeMasks([]) }
                        .accessibilityIdentifier("payroll.clearMasks")
                }.buttonStyle(KMButtonStyle(role: .secondary)).disabled(model.masks.isEmpty || !model.canMask)
                Text(model.masks.isEmpty ? "まだ隠していません。" : "\(model.masks.count)か所を隠しています。")
                checkbox("不要な個人情報を隠しました。必要な部分をAIへ送信します", isOn: model.reviewed,
                         toggle: { model.reviewed.toggle() }, id: "payroll.maskingConsent").disabled(!model.canMask)
                Button(model.reading ? "読み取り中…" : model.error == nil ? "AIで読み取る" : "もう一度読み取る") {
                    KMNativeAIConsent.shared.request(purpose: .payroll) { model.readImage() }
                }.buttonStyle(KMButtonStyle(role: .primary))
                    .disabled(!model.canMask || !model.reviewed || model.firstMaskPoint != nil)
                    .accessibilityIdentifier("payroll.aiButton")
                manualButton.disabled(!model.canMask)
            }
        } else { ProgressView("写真を開いています。").frame(maxWidth: .infinity) }
    }

    @ViewBuilder private var feedback: some View {
        if let warning = model.warningText {
            Text(warning).font(KMTypography.note).foregroundStyle(KMColor.warning)
                .accessibilityIdentifier("payroll.warning")
        }
        if let status = model.status {
            Text(status).font(KMTypography.note).foregroundStyle(KMColor.muted)
                .accessibilityIdentifier("payroll.status")
        }
        if let error = model.error {
            Text("! \(error)").font(KMTypography.note).foregroundStyle(KMColor.danger)
                .accessibilityIdentifier("payroll.error")
        }
    }

    private func maskingPreview(_ image: UIImage) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            if !model.comparing {
                Text("氏名・社員番号・住所・口座番号などを、指で囲んでください。")
                .font(KMTypography.note).foregroundStyle(KMColor.muted).fixedSize(horizontal: false, vertical: true)
            }
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    Image(uiImage: image).resizable().scaledToFit()
                    ForEach(Array(model.masks.enumerated()), id: \.offset) { _, rect in
                        Rectangle().fill(.black)
                            .frame(width: max(0.005, rect.width) * geometry.size.width, height: max(0.005, rect.height) * geometry.size.height)
                            .offset(x: rect.minX * geometry.size.width, y: rect.minY * geometry.size.height)
                    }
                    if let point = model.firstMaskPoint {
                        Circle().fill(KMColor.primary).frame(width: 12, height: 12)
                            .position(x: point.x * geometry.size.width, y: point.y * geometry.size.height)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped().contentShape(Rectangle())
                .highPriorityGesture(DragGesture(minimumDistance: 2).onEnded { value in
                    guard model.canMask, geometry.size.width > 0, geometry.size.height > 0 else { return }
                    func normalized(_ p: CGPoint) -> CGPoint {
                        CGPoint(x: min(1, max(0, p.x / geometry.size.width)), y: min(1, max(0, p.y / geometry.size.height)))
                    }
                    model.addMaskPoint(normalized(value.startLocation))
                    model.addMaskPoint(normalized(value.location))
                    model.status = nil
                })
                .allowsHitTesting(model.canMask)
                .accessibilityLabel(model.comparing ? "読み取った給与明細の写真" : "給与明細の写真。隠す範囲を指で囲む")
                .accessibilityIdentifier("payroll.maskingImage")
            }
            .aspectRatio(image.size, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .clipped()
        }
    }

    /// Rows, notice, required checkbox and the primary button stay in one column like the PWA form.
    private var form: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            fields
                .disabled(model.hasPendingRecord || model.saved)
            Text(model.manual || model.hasPendingRecord ? "手取りだけを収入に登録します。控除から支出は作りません。" : "手取りだけを収入に登録します。控除から支出は作りません。写真と照らし合わせて、違うところを直してください。")
                .font(KMTypography.body(14)).foregroundStyle(KMColor.muted).fixedSize(horizontal: false, vertical: true)
            checkbox("勤務先・支給日・手取りと内訳を確認しました", isOn: model.reviewed, toggle: { model.reviewed.toggle() }, id: "payroll.reviewed")
                .disabled(model.hasPendingRecord || model.saved)
            if let message = model.duplicateMessage {
                Text(message).font(KMTypography.note).foregroundStyle(KMColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("payroll.duplicateWarning")
            }
            if model.saved {
                Button("記録一覧へ", action: onSaved).buttonStyle(KMButtonStyle(role: .primary))
                    .accessibilityIdentifier("payroll.recordsButton")
            } else {
                Button(model.saving ? "登録しています…" : model.hasPendingRecord ? "登録結果を確認する" : "登録する") {
                    Task {
                        await model.save()
                        if model.duplicateMessage != nil { showsDuplicateConfirmation = true }
                    }
                }
                .buttonStyle(KMButtonStyle(role: .primary))
                .disabled(model.saving || model.loading || model.reading || !model.reviewed)
                .accessibilityIdentifier("payroll.saveButton")
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            KMInputRow(label: "勤務先", value: $model.employerName, identifier: "payroll.employerName", hint: "入力してください")
            HStack(spacing: KMSpacing.space3) {
                Text("支給日").font(KMTypography.body(13, weight: .medium)).foregroundStyle(KMColor.muted)
                    .frame(width: KMLayout.entryKeyWidth, alignment: .leading)
                DatePicker("支給日", selection: dateSelection, displayedComponents: .date)
                    .labelsHidden()
                    .environment(\.calendar, KMDate.calendar)
                    .environment(\.timeZone, KMDate.calendar.timeZone)
                    .environment(\.locale, Locale(identifier: "ja_JP"))
                    .accessibilityLabel("支給日").accessibilityIdentifier("payroll.paymentDate")
                Spacer(minLength: 0)
            }
            .frame(minHeight: KMLayout.entryHeight)
            .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
            KMInputRow(label: "手取り（円）", value: $model.netPay, identifier: "payroll.netPayYen", hint: "必須", isAmount: true)
            pickerRow("カテゴリ", selection: $model.categoryId, choices: model.categories.map { ($0.id, $0.name) }, prompt: "選択してください", id: "payroll.category")
            pickerRow("入金先", selection: $model.accountId, choices: model.accounts.map { ($0.id, $0.name) }, prompt: "銀行口座を選んでください", id: "payroll.account")
            Button("＋ 入金先を追加") { addingAccount = true }
                .frame(minHeight: KMLayout.minimumHit).accessibilityIdentifier("payroll.addAccount")

            DisclosureGroup("内訳", isExpanded: $showsDetails) {
                VStack(spacing: 0) {
                    Picker("種類", selection: $model.payType) {
                        Text("給与").tag(KMPayrollRecord.Confirmed.PayType.salary)
                        Text("賞与").tag(KMPayrollRecord.Confirmed.PayType.bonus)
                        Text("その他").tag(KMPayrollRecord.Confirmed.PayType.other)
                    }
                    .accessibilityIdentifier("payroll.payType")
                    KMInputRow(label: "対象期間", value: $model.payPeriod, identifier: "payroll.payPeriod")
                    KMInputRow(label: "総支給（円）", value: $model.grossPay, identifier: "payroll.grossPayYen", isAmount: true)
                    ForEach(KMPayrollPresentation.deductionFields, id: \.key) { item in
                        KMInputRow(label: "\(item.label)（円）", value: deductionBinding(item.key), identifier: "payroll.\(item.key)", isAmount: true)
                    }
                    ForEach($model.allowances) { $allowance in
                        KMInputRow(label: "支給項目", value: $allowance.name, identifier: "payroll.allowance.\(allowance.id).name")
                        KMInputRow(label: "金額（円）", value: $allowance.amount, identifier: "payroll.allowance.\(allowance.id).amount", isAmount: true)
                    }
                }
            }
            .font(KMTypography.body(15, weight: .bold))
            .accessibilityIdentifier("payroll.details")
        }
    }

    private func pickerRow(_ label: String, selection: Binding<String>, choices: [(String, String)], prompt: String, id: String) -> some View {
        HStack(spacing: KMSpacing.space3) {
            Text(label).font(KMTypography.body(13, weight: .medium)).foregroundStyle(KMColor.muted)
                .frame(width: KMLayout.entryKeyWidth, alignment: .leading)
            Picker(label, selection: selection) {
                Text(prompt).tag("")
                ForEach(choices, id: \.0) { value in Text(value.1).tag(value.0) }
            }
            .pickerStyle(.menu).accessibilityIdentifier(id)
            Spacer(minLength: 0)
        }
        .frame(minHeight: KMLayout.entryHeight)
        .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

    private func deductionBinding(_ key: String) -> Binding<String> {
        Binding(get: { model.deductions[key, default: ""] }, set: { model.deductions[key] = $0 })
    }

    /// PWA uses a checkbox; the same square-check control as the other iOS entry rows.
    private func checkbox(_ title: String, isOn: Bool, toggle: @escaping () -> Void, id: String) -> some View {
        Button(action: toggle) {
            HStack(spacing: KMSpacing.space2) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(isOn ? KMColor.primary : KMColor.muted)
                Text(title).font(KMTypography.body(14)).foregroundStyle(KMColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(minHeight: KMLayout.minimumHit, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Rebuild the square when the state flips; a cached label would keep the old symbol.
        .id(isOn)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "選択中" : "未選択")
        .accessibilityIdentifier(id)
    }

    private var tokyoCalendar: Calendar { KMDate.calendar }

    private var dateSelection: Binding<Date> {
        Binding(get: {
            let parts = model.paymentDate.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { return repositories?.currentDate ?? Date() }
            return tokyoCalendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) ?? Date()
        }, set: { date in
            let parts = tokyoCalendar.dateComponents([.year, .month, .day], from: date)
            if let year = parts.year, let month = parts.month, let day = parts.day {
                model.paymentDate = String(format: "%04d-%02d-%02d", year, month, day)
            }
        })
    }
}
