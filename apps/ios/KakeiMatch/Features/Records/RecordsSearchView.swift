import SwiftUI

struct KMRecordsSearchView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var model: KMRecordsModel
    var initialSearch: KMRecordsSearchDraft? = nil
    @State private var appliedInitialSearch = false
    @State private var advanced = false
    @FocusState private var focused: String?
    @State private var isDateSheetPresented = false
    @State private var activeDateField: SearchDateField = .start
    @State private var pendingStartDate = ""
    @State private var pendingEndDate = ""
    @State private var selectedDate = Date()

    private enum SearchDateField: String, Identifiable {
        case start, end
        var id: String { rawValue }
        var title: String { self == .start ? "開始日" : "終了日" }
    }

    private var searchBackTarget: CGFloat {
        // Give the accessibility label a little extra room without moving the
        // default-size header or relying on the button style's outer frame.
        dynamicTypeSize.isAccessibilitySize ? KMLayout.minimumHit + KMSpacing.space1 : KMLayout.minimumHit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { focused = nil; Task { await model.showList() } } label: {
                HStack(spacing: 2) { KMIcon(name: "chevronLeft", size: 20); Text("記録") }
                    .frame(minWidth: searchBackTarget, minHeight: searchBackTarget, alignment: .leading)
                    .contentShape(.interaction, Rectangle())
            }
            .buttonStyle(KMButtonStyle(role: .text))
            .contentShape(.accessibility, Rectangle())
            .accessibilityLabel("検索を閉じる")
            .accessibilityIdentifier("records.searchBack").padding(.bottom, KMSpacing.space2)
            Text("記録を検索").font(KMTypography.body(22, weight: .bold)).foregroundStyle(KMColor.text)
                .padding(.bottom, KMSpacing.space3)
            HStack(spacing: KMSpacing.space2) {
                KMIcon(name: "search", size: 20).foregroundStyle(KMColor.muted)
                TextField("店名・メモ・品目で検索", text: $model.search.keyword)
                    .accessibilityLabel("キーワード").accessibilityIdentifier("transaction-search-keyword")
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focused, equals: "keyword")
                    .submitLabel(.search).onSubmit { focused = nil; advanced = false; Task { await model.performSearch() } }
            }
            .padding(.horizontal, KMSpacing.space3).frame(minHeight: 48)
            .background(KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.lg))
            .overlay { RoundedRectangle(cornerRadius: KMRadius.lg).stroke(KMColor.primary, lineWidth: 2) }
            KMSegmentedControl(
                options: KMRecordsFilter.allCases.map { KMSegment(id: $0.rawValue, label: $0.label) },
                selection: Binding(get: { model.search.kind.isEmpty ? KMRecordsFilter.all.rawValue : model.search.kind },
                    set: { value in
                        model.search.kind = value == KMRecordsFilter.all.rawValue ? "" : value
                    }),
                identifier: "records.filter"
            )
            .padding(.top, KMSpacing.space2)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: KMSpacing.space2) {
                    chip("期間", value: period, field: "start")
                    chip("カテゴリ", value: model.categories.first { $0.id == model.appliedSearch.categoryId }?.name ?? "", field: "category")
                }
                HStack(spacing: KMSpacing.space2) {
                    chip("口座", value: model.accounts.first { $0.id == model.appliedSearch.accountId }?.name ?? "", field: "account")
                    chip("金額", value: amountRange, field: "minimum")
                }
            }.padding(.top, KMSpacing.space3)
            Button { advanced.toggle(); focused = nil } label: {
                HStack(spacing: KMSpacing.space2) {
                    Text(advanced ? "▾" : "▸")
                    Text("詳細条件")
                }.frame(minHeight: 44)
            }
            .buttonStyle(KMButtonStyle(role: .secondary)).accessibilityIdentifier("records.advanced")
            .accessibilityValue(advanced ? "展開" : "折りたたみ").padding(.top, KMSpacing.space2)
            if advanced { fields }
            Button { focused = nil; advanced = false; Task { await model.performSearch(clear: true) } } label: {
                HStack(spacing: KMSpacing.space1) { KMIcon(name: "close", size: 20); Text("条件をすべて解除") }
            }
            .buttonStyle(KMButtonStyle(role: .secondary)).accessibilityIdentifier("records.searchClear")
            .padding(.top, KMSpacing.space3)
            HStack {
                Text("\(model.searchRows.count)件").font(KMTypography.body(14)).foregroundStyle(KMColor.muted)
                    .accessibilityIdentifier("transaction-search-count")
                Spacer()
                if !model.searchRows.isEmpty && model.searchTotal != 0 {
                    Text(KMAmountFormatter.signed(model.searchTotal, kind: .expense)).font(KMTypography.number())
                        .accessibilityIdentifier("records.searchTotal")
                }
            }.padding(.horizontal, KMSpacing.space1).padding(.top, KMSpacing.space4).padding(.bottom, KMSpacing.space2)
            let accountsById = Dictionary(model.accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let showsEmpty = model.searchRows.isEmpty && !model.busy && !model.searching && model.error == nil
            LazyVStack(spacing: 0) {
                if showsEmpty {
                    Text("条件に一致する記録はありません。").font(KMTypography.body(14)).foregroundStyle(KMColor.muted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, KMSpacing.space3)
                }
                ForEach(model.searchRows) { row in
                    KMRecordRow(record: KMRecordsPresentation.summary(row, accountsById: accountsById, receipt: nil, search: true),
                        identifier: "records.row.\(row.id)") { focused = nil; Task { await model.open(row) } }
                        .accessibilityAddTraits(.isButton)
                }
            }
            .overlay(alignment: .top) {
                if showsEmpty || !model.searchRows.isEmpty {
                    Rectangle().fill(KMColor.border).frame(height: 1)
                }
            }
        }
        .foregroundStyle(KMColor.text)
        .disabled(model.busy)
        .accessibilityElement(children: .contain).accessibilityIdentifier("records.searchScreen")
        .task {
            guard let initialSearch, !appliedInitialSearch else { return }
            appliedInitialSearch = true
            await model.applyInitialSearch(initialSearch)
        }
        .sheet(isPresented: $isDateSheetPresented) {
            VStack(spacing: KMSpacing.space3) {
                Text("期間").font(KMTypography.body(17, weight: .bold))
                HStack(spacing: KMSpacing.space2) {
                    dateTab(.start, value: pendingStartDate)
                    dateTab(.end, value: pendingEndDate)
                }
                DatePicker(activeDateField.title, selection: datePickerBinding, displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .environment(\.calendar, KMDate.calendar)
                    .environment(\.timeZone, KMDate.calendar.timeZone)
                    .environment(\.locale, Locale(identifier: "ja_JP"))
                    .accessibilityIdentifier("records.search.calendar")
                HStack {
                    Button("指定を解除") {
                        applyPendingDate("", to: activeDateField)
                        commitPendingDates()
                        isDateSheetPresented = false
                    }
                    .accessibilityIdentifier("records.search.dateClear")
                    Spacer()
                    Button("キャンセル") { isDateSheetPresented = false }
                    Button("設定する") {
                        let current = activeDateField == .start ? pendingStartDate : pendingEndDate
                        if current.isEmpty {
                            applyPendingDate(KMDate(instant: selectedDate).rawValue, to: activeDateField)
                        }
                        commitPendingDates()
                        isDateSheetPresented = false
                    }.accessibilityIdentifier("records.search.dateApply")
                }.buttonStyle(KMButtonStyle(role: .text))
            }
            .padding(KMSpacing.space4)
            .presentationDetents([.height(600), .large])
        }
    }

    private var period: String {
        let draft = model.appliedSearch
        if draft.startDate.isEmpty && draft.endDate.isEmpty { return "" }
        return draft.startDate.dropFirst(5).replacingOccurrences(of: "-", with: "/") + "〜" + draft.endDate.dropFirst(5).replacingOccurrences(of: "-", with: "/")
    }
    private var amountRange: String {
        let draft = model.appliedSearch
        return draft.minimum.isEmpty && draft.maximum.isEmpty ? "" : draft.minimum + "〜" + draft.maximum + "円"
    }
    @ViewBuilder private func chip(_ label: String, value: String, field: String) -> some View {
        if field == "category" {
            Menu {
                Picker(label, selection: $model.search.categoryId) {
                    Text("すべて").tag("")
                    ForEach(model.categories) { Text($0.name + ($0.hidden ? " · 非表示" : "")).tag($0.id) }
                }
            } label: { chipLabel(label, value: value) }
            .accessibilityIdentifier("records.chip.category")
        } else if field == "account" {
            Menu {
                Picker(label, selection: $model.search.accountId) {
                    Text("すべて").tag("")
                    ForEach(model.accounts) { Text($0.name + ($0.closed ? " · 利用終了" : "")).tag($0.id) }
                }
            } label: { chipLabel(label, value: value) }
            .accessibilityIdentifier("records.chip.account")
        } else {
            Button {
                focused = nil
                if field == "start" { openDate(.start) }
                else { advanced = true; focused = field }
            } label: { chipLabel(label, value: value) }
            .buttonStyle(.plain)
            .accessibilityIdentifier("records.chip.\(field)")
        }
    }

    private func chipLabel(_ label: String, value: String) -> some View {
        HStack(spacing: KMSpacing.space1) {
            Text(value.isEmpty ? label : "\(label)：\(value)").lineLimit(1)
            KMIcon(name: "chevronDown", size: 14)
        }
        .font(KMTypography.body(14, weight: value.isEmpty ? .medium : .bold))
        .padding(.horizontal, KMSpacing.space4).frame(height: 36)
        .background(value.isEmpty ? KMColor.surface : KMColor.primarySoft, in: Capsule())
        .overlay { Capsule().stroke(value.isEmpty ? KMColor.borderStrong : KMColor.primary, lineWidth: value.isEmpty ? 1 : 2) }
        .frame(minHeight: 44).contentShape(Rectangle())
        .foregroundStyle(value.isEmpty ? KMColor.text : KMColor.primary)
        .accessibilityAddTraits(value.isEmpty ? [] : .isSelected)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            Text("金額は分割品目の金額ではなく、記録全体の金額です。").font(KMTypography.note).padding(.vertical, KMSpacing.space2)
            dateInput(.start, value: model.search.startDate)
            dateInput(.end, value: model.search.endDate)
            picker("種類", id: "kind", selection: $model.search.kind) {
                Text("すべて").tag("")
                ForEach(KMRecordsFilter.allCases.filter { $0 != .all }, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            picker("カテゴリ（非表示を含む）", id: "category", selection: $model.search.categoryId) {
                Text("すべて").tag("")
                ForEach(model.categories) { Text($0.name + ($0.hidden ? " · 非表示" : "")).tag($0.id) }
            }
            picker("口座（利用終了を含む）", id: "account", selection: $model.search.accountId) {
                Text("すべて").tag("")
                ForEach(model.accounts) { Text($0.name + ($0.closed ? " · 利用終了" : "")).tag($0.id) }
            }
            field("金額の下限（円）", id: "minimum", text: $model.search.minimum, hint: "下限なし", numeric: true)
            field("金額の上限（円）", id: "maximum", text: $model.search.maximum, hint: "上限なし", numeric: true)
        }
    }

    private var datePickerBinding: Binding<Date> {
        Binding(
            get: { selectedDate },
            set: { newValue in
                selectedDate = newValue
                applyPendingDate(KMDate(instant: newValue).rawValue, to: activeDateField)
            }
        )
    }

    private func openDate(_ field: SearchDateField) {
        focused = nil
        pendingStartDate = model.search.startDate
        pendingEndDate = model.search.endDate
        activeDateField = field
        selectedDate = initialPickerDate(for: field)
        isDateSheetPresented = true
    }

    private func initialPickerDate(for field: SearchDateField) -> Date {
        let primary = field == .start ? pendingStartDate : pendingEndDate
        let fallback = field == .start ? pendingEndDate : pendingStartDate
        return (try? KMDate(primary)).map(KMEntryPresentation.dateValue)
            ?? (try? KMDate(fallback)).map(KMEntryPresentation.dateValue)
            ?? model.now
    }

    private func switchDateField(_ field: SearchDateField) {
        activeDateField = field
        selectedDate = initialPickerDate(for: field)
    }

    private func applyPendingDate(_ value: String, to field: SearchDateField) {
        var draft = KMRecordsSearchDraft(startDate: pendingStartDate, endDate: pendingEndDate)
        if field == .start { draft.setStartDate(value) }
        else { draft.setEndDate(value) }
        pendingStartDate = draft.startDate
        pendingEndDate = draft.endDate
    }

    private func commitPendingDates() {
        var next = model.search
        next.startDate = pendingStartDate
        next.endDate = pendingEndDate
        model.search = next
    }

    private func dateTab(_ field: SearchDateField, value: String) -> some View {
        let selected = activeDateField == field
        return Button { switchDateField(field) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(field.title)
                    .font(KMTypography.body(12, weight: selected ? .bold : .medium))
                    .foregroundStyle(selected ? KMColor.primary : KMColor.muted)
                Text(value.isEmpty ? "指定なし" : value)
                    .font(KMTypography.body(14, weight: .semibold))
                    .foregroundStyle(KMColor.text)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, KMSpacing.space3)
            .padding(.vertical, KMSpacing.space2)
            .frame(minHeight: 48)
            .background(selected ? KMColor.primarySoft : KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.md))
            .overlay {
                RoundedRectangle(cornerRadius: KMRadius.md)
                    .stroke(selected ? KMColor.primary : KMColor.borderStrong, lineWidth: selected ? 2 : 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(field.title)
        .accessibilityValue(value.isEmpty ? "指定なし" : value)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("records.search.dateTab.\(field.rawValue)")
    }

    private func dateInput(_ field: SearchDateField, value: String) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            Text(field.title).font(KMTypography.text)
            Button { openDate(field) } label: {
                HStack {
                    Text(value.isEmpty ? "指定なし" : value)
                    Spacer()
                    KMIcon(name: "chevronDown", size: 14)
                }
                .padding(KMSpacing.space3).frame(minHeight: 48)
                .background(KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.md))
                .overlay { RoundedRectangle(cornerRadius: KMRadius.md).stroke(KMColor.borderStrong) }
            }
            .buttonStyle(.plain).accessibilityLabel(field.title)
            .accessibilityValue(value.isEmpty ? "指定なし" : value)
            .accessibilityIdentifier("records.search.\(field.rawValue)")
        }.padding(.top, KMSpacing.space2)
    }

    private func field(_ label: String, id: String, text: Binding<String>, hint: String, numeric: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            Text(label).font(KMTypography.text)
            TextField(hint, text: text).keyboardType(numeric ? .numberPad : .asciiCapable)
                .focused($focused, equals: id).accessibilityLabel(label).accessibilityIdentifier("records.search.\(id)")
                .padding(KMSpacing.space3).frame(minHeight: 48)
                .background(KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.md))
                .overlay { RoundedRectangle(cornerRadius: KMRadius.md).stroke(KMColor.borderStrong) }
        }.padding(.top, KMSpacing.space2)
    }

    private func picker<Options: View>(_ label: String, id: String, selection: Binding<String>, @ViewBuilder options: () -> Options) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            Text(label)
            Picker(label, selection: selection, content: options).labelsHidden().pickerStyle(.menu)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .padding(.horizontal, KMSpacing.space3).background(KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.md))
                .overlay { RoundedRectangle(cornerRadius: KMRadius.md).stroke(KMColor.borderStrong) }
                .accessibilityIdentifier("records.search.\(id)")
        }.padding(.top, KMSpacing.space2)
    }
}
