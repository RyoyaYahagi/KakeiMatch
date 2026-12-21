import SwiftUI

struct KMBudgetView: View {
    @Environment(\.repositories) private var repositories
    @Environment(\.unsavedWork) private var unsavedWork
    @State private var model: KMBudgetModel
    @State private var total = ""
    @State private var breakdown = false
    @State private var pendingConfirmation: Confirmation?
    @State private var showingEditor = false
    @State private var allocations: [String: String] = [:]
    @State private var originalDraft: Draft?
    @State private var navigationRegistration = UUID()
    @FocusState private var focusedBudgetField: String?
    private let startingMonth: KMYearMonth?
    private let onBack: () -> Void
    private let onOpenCategorySearch: ((KMYearMonth, String) -> Void)?

    private enum Confirmation {
        case discard
        case reset(KMBudgetPresentation.ResetConfirmation)

        var title: String {
            switch self {
            case .discard: "予算の入力を破棄しますか？"
            case let .reset(details): details.title
            }
        }

        var message: String {
            switch self {
            case .discard: "保存済みの予算は変わりません。"
            case let .reset(details): details.message
            }
        }
    }

    private var showsConfirmation: Binding<Bool> {
        Binding(
            get: { pendingConfirmation != nil },
            set: { if !$0 { pendingConfirmation = nil } }
        )
    }

    private struct Draft: Equatable {
        let total: String
        let breakdown: Bool
        let allocations: [String: String]
    }

    init(initialMonth: KMYearMonth?, onBack: @escaping () -> Void,
         onOpenCategorySearch: ((KMYearMonth, String) -> Void)? = nil) {
        startingMonth = initialMonth
        _model = State(initialValue: KMBudgetModel(month: initialMonth ?? KMDate(instant: Date()).yearMonth, mode: .default))
        self.onBack = onBack
        self.onOpenCategorySearch = onOpenCategorySearch
    }

    private var dirty: Bool {
        showingEditor && originalDraft != Draft(total: total, breakdown: breakdown, allocations: allocations)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            Button {
                if !showingEditor { onBack() }
                else if dirty { pendingConfirmation = .discard }
                else { showingEditor = false }
            } label: {
                HStack(spacing: 4) { Text("‹"); Text(showingEditor ? "予算へ戻る" : "戻る") }
                    .font(KMTypography.body(15, weight: .medium))
                    .foregroundStyle(KMColor.primary)
                    .frame(minHeight: KMLayout.minimumHit)
            }
            .buttonStyle(.plain)
            .disabled(model.isSaving)
            .accessibilityIdentifier(showingEditor ? "budget.editor.back" : "settings.back")

            Text(showingEditor
                 ? (model.mode == .default ? "毎月の基本予算" : "\(KMBudgetPresentation.monthLabel(model.month))の予算")
                 : "予算")
                .font(KMTypography.heading).foregroundStyle(KMColor.text)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(showingEditor ? "budget-edit-month" : "budget.overview.title")

            if let error = model.error {
                KMBanner(status: .danger, title: "予算を確認してください", detail: error)
                    .accessibilityIdentifier("budget.error")
            }
            if model.saved {
                Text("予算を保存しました。")
                    .font(KMTypography.note).foregroundStyle(KMColor.primary).accessibilityIdentifier("budget.status")
            }
            if model.isLoading {
                ProgressView().tint(KMColor.primary).frame(maxWidth: .infinity).padding(.vertical, KMSpacing.space4)
            } else if let summary = model.summary, summary.yearMonth == model.month {
                if showingEditor { editorForm(summary) }
                else { overview(summary) }
            } else {
                Button("もう一度読み込む") { Task { await model.load(repositories) } }
                    .buttonStyle(KMButtonStyle(role: .secondary))
                    .accessibilityIdentifier("budget.retry")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityIdentifier("budget.screen")
        .alert(pendingConfirmation?.title ?? "", isPresented: showsConfirmation, presenting: pendingConfirmation) { confirmation in
            switch confirmation {
            case .discard:
                Button("入力に戻る", role: .cancel) {}
                Button("破棄する", role: .destructive) { showingEditor = false; model.error = nil }
            case let .reset(details):
                Button("キャンセル", role: .cancel) {}
                Button(details.confirmLabel, role: .destructive) {
                    Task {
                        await model.reset(repositories: repositories)
                        if model.saved { showingEditor = false }
                    }
                }
            }
        } message: { confirmation in Text(confirmation.message) }
        .task {
            if startingMonth == nil, let repositories {
                model.alignInitialMonth(KMDate(instant: repositories.currentDate).yearMonth)
            }
            await model.load(repositories)
        }
        .onAppear {
            unsavedWork?.registerBudgetEdit(id: navigationRegistration, isDirty: { dirty })
        }
        .onDisappear { unsavedWork?.unregisterBudgetEdit(id: navigationRegistration) }
    }

    private func overview(_ summary: KMMonthlyBudgetSummary) -> some View {
        let pace = KMHomeBudgetScale.make(summary: summary, today: KMDate(instant: repositories?.currentDate ?? Date()))
        let hasMonthlyPlan = model.settings?.hasExplicitMonthlyPlan(yearMonth: model.month) == true
        return VStack(alignment: .leading, spacing: KMSpacing.space3) {
            HStack {
                monthButton("予算の前月へ", symbol: "chevron.left", offset: -1)
                Spacer()
                Text(KMBudgetPresentation.monthLabel(model.month))
                    .font(KMTypography.body(16, weight: .bold)).foregroundStyle(KMColor.text)
                    .accessibilityIdentifier("budget.overview.month")
                Spacer()
                monthButton("予算の翌月へ", symbol: "chevron.right", offset: 1)
            }
            .accessibilityIdentifier("budget.month")

            if summary.budgetConfigured {
                Text(summary.remainingYen < 0 ? "超過 \(KMAmountFormatter.yen(summary.remainingYen))" : "残り \(KMAmountFormatter.yen(summary.remainingYen))")
                    .font(KMTypography.number(28, weight: .bold))
                    .foregroundStyle(summary.remainingYen < 0 ? KMColor.danger : KMColor.text)
                    .accessibilityIdentifier("budget.overview.remaining")
                Text("予算 \(KMAmountFormatter.yen(summary.budgetYen)) のうち \(KMAmountFormatter.yen(summary.spentYen)) 使用")
                    .font(KMTypography.note).foregroundStyle(KMColor.muted)
                progress(used: summary.spentYen, amount: summary.budgetYen, color: pace.isOverBudget ? KMColor.danger : KMColor.primary)
                if let difference = pace.paceDifferenceYen {
                    Text(difference == 0 ? "今日は\(pace.elapsedDayCount)日。目安どおりです。"
                        : "今日は\(pace.elapsedDayCount)日。目安より \(KMAmountFormatter.yen(difference)) \(difference > 0 ? "多め" : "少なめ")です。")
                        .font(KMTypography.note).foregroundStyle(KMColor.muted)
                }
            } else {
                Text("予算はまだ設定していません。").font(KMTypography.note).foregroundStyle(KMColor.muted)
            }
            if let totalYen = model.defaultPlan?.totalYen {
                Text("毎月の基本予算：\(KMAmountFormatter.yen(totalYen))")
                    .font(KMTypography.note).foregroundStyle(KMColor.muted)
                    .accessibilityIdentifier("budget.overview.default")
            }
            Button("毎月の予算を変える") { beginEditing(.default) }
                .buttonStyle(KMButtonStyle(role: .secondary)).accessibilityIdentifier("budget.mode.default")
            Button(hasMonthlyPlan ? "\(model.month.month)月だけの予算を直す ›" : "\(model.month.month)月だけ変える ›") {
                beginEditing(.monthly)
            }
            .buttonStyle(KMButtonStyle(role: .text)).accessibilityIdentifier("budget.mode.monthly")
            .accessibilityHint("毎月の基本予算は変更しません")

            Text("カテゴリごと").font(KMTypography.body(17, weight: .bold)).accessibilityAddTraits(.isHeader)
            if summary.breakdownEnabled {
                ForEach(summary.categories) { category in
                    if let onOpenCategorySearch {
                        Button { onOpenCategorySearch(model.month, category.categoryId) } label: {
                            categoryProgress(category, tappable: true)
                        }.buttonStyle(.plain).accessibilityIdentifier("budget.overview.category.\(category.categoryId)")
                    } else {
                        categoryProgress(category, tappable: false)
                    }
                }
            } else {
                Text("カテゴリ別の予算はまだ設定していません。毎月の予算を変えるときに設定できます。")
                    .font(KMTypography.note).foregroundStyle(KMColor.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("budget.overview")
    }

    private func categoryProgress(_ category: KMMonthlyBudgetCategory, tappable: Bool) -> some View {
        let visual = KMCategoryTone.visual(name: category.categoryName, id: category.categoryId)
        let amount = category.budgetYen
        let over = amount.map { category.spentYen > $0 } ?? false
        return VStack(alignment: .leading, spacing: KMSpacing.space2) {
            HStack {
                Circle().fill(visual.tone.foreground).frame(width: 9, height: 9).accessibilityHidden(true)
                Text(category.categoryName).font(KMTypography.body(15, weight: .medium))
                Spacer(minLength: 0)
                Text(KMAmountFormatter.yen(category.spentYen) + " / " + (amount.map(KMAmountFormatter.yen) ?? "未設定"))
                    .font(KMTypography.note).foregroundStyle(KMColor.muted)
                if tappable { KMIcon(name: "chevronRight", size: 16).foregroundStyle(KMColor.muted) }
            }
            if let amount {
                progress(used: category.spentYen, amount: amount, color: over ? KMColor.danger : visual.tone.foreground)
                Text(over ? "超過 \(KMAmountFormatter.yen(category.spentYen - amount))"
                    : "残り \(KMAmountFormatter.yen(amount - category.spentYen))")
                    .font(KMTypography.note).foregroundStyle(over ? KMColor.danger : KMColor.muted)
            }
        }
        .foregroundStyle(KMColor.text)
        .padding(.vertical, KMSpacing.space2).frame(minHeight: KMLayout.minimumHit)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

    private func progress(used: Int, amount: Int, color: Color) -> some View {
        let fraction = min(1, max(0, Double(used) / Double(max(1, amount))))
        return ProgressView(value: fraction)
            .tint(color)
            .accessibilityHidden(true) // Exact amounts are already announced by adjacent text.
    }

    private func beginEditing(_ mode: KMBudgetModel.Mode) {
        Task {
            await model.selectMode(mode, repositories: repositories)
            guard let summary = model.summary, summary.yearMonth == model.month, model.error == nil else { return }
            if mode == .default {
                total = model.defaultPlan?.totalYen.map(String.init) ?? ""
                breakdown = model.defaultPlan?.breakdownEnabled ?? false
                allocations = categoryAllocations(summary.categories, amounts: model.defaultPlan?.allocations ?? [:])
            } else {
                total = summary.budgetConfigured ? String(summary.budgetYen) : ""
                breakdown = summary.breakdownEnabled
                allocations = categoryAllocations(summary.categories,
                    amounts: Dictionary(uniqueKeysWithValues: summary.categories.compactMap { category in
                        category.budgetYen.map { (category.categoryId, $0) }
                    }))
            }
            originalDraft = Draft(total: total, breakdown: breakdown, allocations: allocations)
            showingEditor = true
        }
    }

    @ViewBuilder private func editorForm(_ summary: KMMonthlyBudgetSummary) -> some View {
        Text(model.mode == .default ? "月が変わっても同じ予算を使います。" : "この月だけ、この予算を使います。")
            .font(KMTypography.note).foregroundStyle(KMColor.muted)
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            HStack(spacing: KMSpacing.space2) {
                Text(model.mode == .default ? "1か月の全体予算" : "\(KMBudgetPresentation.monthLabel(model.month))の全体予算")
                    .font(KMTypography.body(14, weight: .medium)).foregroundStyle(KMColor.text)
                Spacer(minLength: 0)
                yenField("budget-overall-amount", value: $total, label: "全体予算", placeholder: "例：50000")
                    .frame(width: 132)
            }
            Button { breakdown.toggle() } label: {
                HStack(spacing: KMSpacing.space2) {
                    Image(systemName: breakdown ? "checkmark.square.fill" : "square")
                        .font(.system(size: 20)).foregroundStyle(breakdown ? KMColor.primary : KMColor.muted)
                    Text("カテゴリ別にも予算を設定する").font(KMTypography.body(14)).foregroundStyle(KMColor.text)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: KMLayout.minimumHit, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("budget.breakdown")
        }
        .padding(.vertical, KMSpacing.space2)
        .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }

        if breakdown {
            VStack(spacing: 0) {
                ForEach(Array(summary.categories.enumerated().sorted { left, right in
                    let leftRank = KMCategoryOrdering.rank(left.element.categoryName)
                    let rightRank = KMCategoryOrdering.rank(right.element.categoryName)
                    return leftRank == rightRank ? left.offset < right.offset : leftRank < rightRank
                }), id: \.element.id) { index, category in
                    HStack(spacing: KMSpacing.space2) {
                        let visual = KMCategoryTone.visual(name: category.categoryName, id: category.categoryId)
                        KMIcon(name: visual.icon, size: 20).foregroundStyle(visual.tone.foreground)
                            .frame(width: KMLayout.recordIcon, height: KMLayout.recordIcon)
                            .background(visual.tone.background, in: Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            Text(category.categoryName).font(KMTypography.body(14, weight: .medium)).foregroundStyle(KMColor.text)
                            Text("今月 \(KMAmountFormatter.yen(category.spentYen)) 使用").font(KMTypography.note).foregroundStyle(KMColor.muted)
                        }
                        Spacer(minLength: 4)
                        yenField("budget-amount-\(index)", value: allocationBinding(category.categoryId), label: "\(category.categoryName)の予算", placeholder: "0")
                            .frame(width: 132)
                    }
                    .frame(minHeight: 60).padding(.horizontal, KMSpacing.space3)
                    Rectangle().fill(KMColor.border).frame(height: 1)
                }
            }
            .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
            .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
            Text("カテゴリ別の合計：\(categoryTotal)").font(KMTypography.note).foregroundStyle(KMColor.muted).accessibilityIdentifier("budget.category-total")
        }

        Text("カテゴリ別に設定する場合は、カテゴリ別予算の合計と全体予算が一致したときだけ保存できます。")
            .font(KMTypography.note).foregroundStyle(KMColor.muted).fixedSize(horizontal: false, vertical: true)
        Button {
            focusedBudgetField = nil
            Task {
                await model.save(total: total, breakdown: breakdown, allocations: allocations, repositories: repositories)
                if model.saved { showingEditor = false }
            }
        } label: {
            Text(model.mode == .default ? "基本予算を保存" : "この月の予算を保存")
                .font(KMTypography.body(16, weight: .bold)).foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 48).background(KMColor.primary, in: RoundedRectangle(cornerRadius: 10))
        }
        .disabled(model.isSaving).accessibilityIdentifier(model.mode == .default ? "budget.save.default" : "budget.save.monthly")

        if (model.mode == .default && model.defaultPlan?.totalYen != nil) || (model.mode == .monthly && model.settings?.hasExplicitMonthlyPlan(yearMonth: model.month) == true) {
            // 保存ボタンの直下だと保存のつもりで押し損ねるため、間隔を空けて danger 色にし、実行は確認アラートを経由させる。
            Button(model.mode == .default ? "予算を未設定に戻す" : "基本予算に戻す") { pendingConfirmation = .reset(resetConfirmation) }
                .font(KMTypography.body(14, weight: .medium)).foregroundStyle(KMColor.danger).frame(maxWidth: .infinity, minHeight: 44)
                .disabled(model.isSaving)
                .padding(.top, KMSpacing.space6)
                .accessibilityIdentifier(model.mode == .default ? "budget.reset.default" : "budget.reset.monthly")
        }
    }

    private func monthButton(_ label: String, symbol: String, offset: Int) -> some View {
        Button { Task { await model.shiftMonth(offset, repositories: repositories) } } label: {
            Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(KMColor.text)
        .disabled(model.isLoading || model.isSaving || model.month.shifted(by: offset) == model.month)
        .accessibilityLabel(label).accessibilityIdentifier(offset < 0 ? "budget.month.previous" : "budget.month.next")
    }

    private func yenField(_ id: String, value: Binding<String>, label: String, placeholder: String) -> some View {
        let fieldValue = Binding<String>(
            get: { focusedBudgetField == id ? value.wrappedValue : KMBudgetPresentation.groupedYenInput(value.wrappedValue) },
            set: { value.wrappedValue = String($0.filter { $0 >= "0" && $0 <= "9" }) }
        )
        return HStack(spacing: 3) {
            Text("¥").foregroundStyle(KMColor.muted)
            TextField(placeholder, text: fieldValue).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                .font(KMTypography.number(15)).foregroundStyle(KMColor.text).accessibilityLabel(label).accessibilityIdentifier(id)
                .focused($focusedBudgetField, equals: id)
        }
        .padding(.horizontal, KMSpacing.space2).frame(minHeight: 44)
        .background(KMColor.bg, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(KMColor.border, lineWidth: 1))
    }

    private var resetConfirmation: KMBudgetPresentation.ResetConfirmation {
        KMBudgetPresentation.resetConfirmation(mode: model.mode, month: model.month)
    }

    private func allocationBinding(_ id: String) -> Binding<String> {
        Binding(get: { allocations[id] ?? "" }, set: { allocations[id] = $0 })
    }

    private func categoryAllocations(_ categories: [KMMonthlyBudgetCategory], amounts: [String: Int]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: categories.map { ($0.categoryId, String(amounts[$0.categoryId] ?? 0)) })
    }

    private var categoryTotal: String {
        let values = allocations.values.compactMap(Int.init)
        guard let sum = try? KMBudgetPresentation.checkedSum(values) else { return "—" }
        return KMAmountFormatter.yen(sum)
    }
}
