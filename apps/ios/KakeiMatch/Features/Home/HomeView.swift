import SwiftUI

struct HomeView: View {
    @Environment(\.repositories) private var repositories
    @State private var dashboard: KMHomeDashboard?
    @State private var accounts: [String: String] = [:]
    @State private var selectedMonth: KMYearMonth?
    @State private var budgetExpanded = false
    @State private var categoriesExpanded = false
    /// 「すべてのカテゴリ」で開いている行。同時に開けるのは1つだけ。
    @State private var expandedCategoryId: String?
    /// 開いたカテゴリの記録。選んでいる月の分だけ、カテゴリ ID ごとに覚える。
    @State private var categoryRecords: [String: CategoryRecordsState] = [:]
    @State private var offbudgetAccountIds: Set<String> = []
    /// 凡例から行へ送る先。行が描かれたあとにスクロールするため、いったん覚える。
    @State private var pendingCategoryScroll: String?
    @State private var errorMessage: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var onNavigate: (KMTab) -> Void = { _ in }
    var onOpenBudget: (KMYearMonth) -> Void = { _ in }
    var onOpenCategorySearch: (KMYearMonth, String) -> Void = { _, _ in }
    var onOpenMonthRecords: (KMYearMonth) -> Void = { _ in }

    private enum CategoryRecordsState: Equatable {
        case loading, loaded(KMHomeCategoryRecords), failed
    }
    /// 展開の中に並べる記録の最大行数。これを超えるときは記録画面へ進む。
    private static let categoryRecordLimit = 10

    var body: some View {
        ScrollViewReader { scroll in
            VStack(alignment: .leading, spacing: KMSpacing.space4) {
                if let month = selectedMonth {
                    monthSelector(month)
                }
                if let errorMessage {
                    Text(errorMessage).font(KMTypography.text).foregroundStyle(KMColor.danger)
                        .accessibilityIdentifier("home.error")
                } else if let dashboard {
                    totals(dashboard.snapshot.summary)
                    budget(dashboard.snapshot.budget, scale: dashboard.budgetScale)
                    attentionSection(dashboard.attention)
                    categoryBreakdown(dashboard)
                    monthRecords(dashboard.snapshot)
                } else {
                    ProgressView().tint(KMColor.primary).frame(maxWidth: .infinity).padding(.vertical, KMSpacing.space8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("home.screen")
            .task(id: selectedMonth?.rawValue) { await load() }
            .onChange(of: pendingCategoryScroll) { _, categoryId in
                // 開いた行が描かれてから送る（凡例から「すべてのカテゴリ」を開いた直後は、行がまだ無い）。
                guard let categoryId else { return }
                pendingCategoryScroll = nil
                Task { @MainActor in scroll.scrollTo(categoryRowId(categoryId), anchor: .top) }
            }
        }
    }

    private func monthSelector(_ month: KMYearMonth) -> some View {
        VStack(spacing: KMSpacing.space1) {
            HStack {
                Button { selectMonth(month.shifted(by: -1)) } label: {
                    KMIcon(name: "chevronLeft", size: 20).frame(width: 44, height: 44).background(KMColor.surface, in: Circle())
                }
                .accessibilityLabel("前月へ").accessibilityIdentifier("home.month.previous")
                Spacer()
                Text(String(format: "%d年%d月", month.year, month.month))
                    .font(KMTypography.body(18, weight: .bold)).foregroundStyle(KMColor.text)
                    .accessibilityIdentifier("home.month.label")
                Spacer()
                Button { selectMonth(month.shifted(by: 1)) } label: {
                    KMIcon(name: "chevronRight", size: 20).frame(width: 44, height: 44).background(KMColor.surface, in: Circle())
                }
                .accessibilityLabel("翌月へ").accessibilityIdentifier("home.month.next")
            }
            .buttonStyle(.plain).foregroundStyle(KMColor.text)
            .frame(minHeight: KMLayout.minimumHit)
            if let repositories, month != KMDate(instant: repositories.referenceDate).yearMonth {
                Button("当月へ戻る") { selectMonth(KMDate(instant: repositories.referenceDate).yearMonth) }
                    .font(KMTypography.note).foregroundStyle(KMColor.primary)
                    .frame(minHeight: KMLayout.minimumHit)
                    .accessibilityIdentifier("home.month.current")
            }
        }
    }

    private func selectMonth(_ month: KMYearMonth) { selectedMonth = month }

    private func totals(_ summary: KMMonthlySummary) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            VStack(alignment: .leading, spacing: 0) {
                Text(summary.yearMonth == currentMonth ? "今月の支出" : "支出")
                    .font(KMTypography.body(14)).foregroundStyle(KMColor.muted)
                Text(KMAmountFormatter.yen(summary.expenseYen))
                    .font(KMTypography.number(42, weight: .bold)).tracking(-1.68)
                    .foregroundStyle(KMColor.text)
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .accessibilityIdentifier("home.monthly.expense")
            }
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    // Side by side would truncate the balance at AX5; give each
                    // amount the full content width instead.
                    VStack(spacing: 0) {
                        totalCell(title: "収入", amount: summary.incomeYen, color: KMColor.income, showsPositiveSign: false)
                        Rectangle().fill(KMColor.border).frame(height: 1)
                        totalCell(title: "収支", amount: summary.balanceYen, color: KMColor.text, showsPositiveSign: true)
                    }
                } else {
                    HStack(spacing: 0) {
                        totalCell(title: "収入", amount: summary.incomeYen, color: KMColor.income, showsPositiveSign: false)
                        totalCell(title: "収支", amount: summary.balanceYen, color: KMColor.text, showsPositiveSign: true)
                            .padding(.leading, KMSpacing.space3)
                            .overlay(alignment: .leading) { Rectangle().fill(KMColor.border).frame(width: 1) }
                    }
                }
            }
            .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
            .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
        }
    }

    private func totalCell(title: String, amount: Int, color: Color, showsPositiveSign: Bool) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space1) {
            Text(title).font(KMTypography.note).foregroundStyle(KMColor.muted)
            Text("\(amount > 0 && showsPositiveSign ? "+" : amount < 0 ? "−" : "")\(KMAmountFormatter.yen(amount))")
                .font(KMTypography.number(17, weight: .semibold)).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, KMSpacing.space2)
    }

    private func budget(_ summary: KMMonthlyBudgetSummary, scale: KMHomeBudgetScale) -> some View {
        Group {
            if summary.budgetConfigured {
                VStack(alignment: .leading, spacing: KMSpacing.space2) {
                    Button { budgetExpanded.toggle() } label: {
                        VStack(alignment: .leading, spacing: KMSpacing.space2) {
                            Group {
                                if dynamicTypeSize.isAccessibilitySize {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: KMSpacing.space2) {
                                            Text("予算 \(KMAmountFormatter.yen(summary.budgetYen))").foregroundStyle(KMColor.muted)
                                            Spacer(minLength: 0)
                                            Text("›").foregroundStyle(KMColor.muted)
                                        }
                                        Text(summary.remainingYen < 0 ? "超過 \(KMAmountFormatter.yen(-summary.remainingYen))" : "残り \(KMAmountFormatter.yen(summary.remainingYen))")
                                            .foregroundStyle(summary.remainingYen < 0 ? KMColor.danger : KMColor.muted)
                                    }
                                } else {
                                    HStack {
                                        Text("予算 \(KMAmountFormatter.yen(summary.budgetYen))").foregroundStyle(KMColor.muted)
                                        Spacer()
                                        Text(summary.remainingYen < 0 ? "超過 \(KMAmountFormatter.yen(-summary.remainingYen))" : "残り \(KMAmountFormatter.yen(summary.remainingYen))")
                                            .foregroundStyle(summary.remainingYen < 0 ? KMColor.danger : KMColor.muted)
                                        Text("›").foregroundStyle(KMColor.muted)
                                    }
                                }
                            }
                            .font(KMTypography.number(14, weight: .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .accessibilityLabel("\(summary.yearMonth.month)月の予算 \(KMAmountFormatter.yen(summary.budgetYen))、使用額 \(KMAmountFormatter.yen(summary.spentYen))、\(summary.remainingYen < 0 ? "超過" : "残り") \(KMAmountFormatter.yen(abs(summary.remainingYen)))")
                            if summary.budgetYen > 0 {
                                GeometryReader { geometry in
                                    ZStack(alignment: .leading) {
                                        HStack(spacing: 2) {
                                            ForEach(1...scale.dayCount, id: \.self) { day in
                                                RoundedRectangle(cornerRadius: 2)
                                                    .fill(tickColor(day: day, scale: scale))
                                                    .frame(width: tickWidth(in: geometry.size.width, days: scale.dayCount), height: 26)
                                            }
                                        }
                                        if scale.elapsedDayCount > 0 && scale.elapsedDayCount < scale.dayCount {
                                            Rectangle().fill(KMColor.text).frame(width: 2, height: 36)
                                                .offset(x: geometry.size.width * CGFloat(scale.elapsedDayCount) / CGFloat(scale.dayCount) - 1, y: -5)
                                        }
                                    }
                                }
                                .frame(height: 26)
                                .accessibilityHidden(true)
                                if let gap = scale.paceDifferenceYen {
                                    Group {
                                        if dynamicTypeSize.isAccessibilitySize {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text("今日\(scale.elapsedDayCount)日 · \(paceText(gap))")
                                                HStack(spacing: 4) {
                                                    Text("1日")
                                                    Spacer(minLength: 0)
                                                    Text("\(scale.dayCount)日")
                                                }
                                            }
                                        } else {
                                            HStack(spacing: 4) {
                                                Text("1日")
                                                Spacer(minLength: 0)
                                                Text("今日\(scale.elapsedDayCount)日 · \(paceText(gap))").lineLimit(1).minimumScaleFactor(0.75)
                                                Spacer(minLength: 0)
                                                Text("\(scale.dayCount)日")
                                            }
                                        }
                                    }
                                    .font(KMTypography.body(12)).foregroundStyle(KMColor.muted)
                                }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("home.budget.details")
                    if budgetExpanded { budgetDetails(summary) }
                }
                .accessibilityIdentifier("home.budget")
            } else {
                HStack {
                    Text("予算").foregroundStyle(KMColor.muted)
                    Spacer()
                    Button("予算を設定する") { onOpenBudget(selectedMonth ?? currentMonth ?? KMDate(instant: Date()).yearMonth) }
                        .font(KMTypography.body(14)).foregroundStyle(KMColor.muted)
                        .frame(minHeight: KMLayout.minimumHit)
                        .accessibilityIdentifier("home.budget.setup")
                }
                .font(KMTypography.body(14))
            }
        }
        .padding(.vertical, KMSpacing.space2)
        .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

    private func budgetDetails(_ summary: KMMonthlyBudgetSummary) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            Text("\(summary.overallBudgetConfigured ? "全体予算" : "予算対象カテゴリの合計")：\(KMBudgetPresentation.amountLine(budget: summary.budgetYen, spent: summary.spentYen, remaining: summary.remainingYen, usageRatio: summary.usageRatio))")
                .font(KMTypography.note).foregroundStyle(KMColor.muted)
            if summary.breakdownEnabled {
                ForEach(summary.categories.filter { $0.budgetYen != nil }) { category in
                    VStack(alignment: .leading, spacing: KMSpacing.space1) {
                        Text("\(category.categoryName) · \(KMBudgetPresentation.amountLine(budget: category.budgetYen ?? 0, spent: category.spentYen, remaining: category.remainingYen, usageRatio: category.usageRatio))")
                            .font(KMTypography.note).foregroundStyle(KMColor.muted)
                        if let budget = category.budgetYen, budget > 0 {
                            ProgressView(value: Double(max(0, min(category.spentYen, budget))), total: Double(budget))
                                .tint(KMColor.primary)
                        }
                    }
                }
            } else {
                Text("カテゴリ別の内訳は設定していません。")
                    .font(KMTypography.note).foregroundStyle(KMColor.muted)
            }
            Button("この月の予算を変更") { onOpenBudget(summary.yearMonth) }
                .font(KMTypography.body(14, weight: .medium)).foregroundStyle(KMColor.primary)
                .frame(minHeight: KMLayout.minimumHit, alignment: .leading)
        }
        .padding(.top, KMSpacing.space2)
    }

    private func tickColor(day: Int, scale: KMHomeBudgetScale) -> Color {
        if scale.isOverBudget { return KMColor.danger }
        guard day <= scale.filledDayCount else { return KMColor.sunken }
        return day <= scale.elapsedDayCount ? KMColor.primary : KMColor.warning
    }

    private func tickWidth(in width: CGFloat, days: Int) -> CGFloat {
        max(0, (width - CGFloat(max(0, days - 1) * 2)) / CGFloat(days))
    }

    private func paceText(_ gap: Int) -> String {
        guard gap != 0 else { return "目安どおり" }
        return "目安より \(KMAmountFormatter.yen(abs(gap))) \(gap > 0 ? "多め" : "少なめ")"
    }

    private func attentionSection(_ attention: KMHomeAttention) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if attention.count > 0 {
                VStack(spacing: 0) {
                    HStack {
                        Text("確認すること").font(KMTypography.body(15, weight: .black)).foregroundStyle(KMColor.text)
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button { onNavigate(.reconciliation) } label: {
                            Text("照合へ").font(KMTypography.body(14, weight: .medium)).foregroundStyle(KMColor.primary)
                                .frame(minWidth: KMLayout.minimumHit, minHeight: KMLayout.minimumHit).contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("home.attention.open")
                    }
                    .frame(minHeight: 48)
                    .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
                    ForEach(attention.items) { item in
                        Button { onNavigate(.reconciliation) } label: {
                            Group {
                                if dynamicTypeSize.isAccessibilitySize {
                                    VStack(alignment: .leading, spacing: KMSpacing.space1) {
                                        Text(item.merchant).font(KMTypography.body(15, weight: .medium)).foregroundStyle(KMColor.text).lineLimit(2)
                                        reasonLine(item)
                                        KMAmount(yen: item.amountYen, size: 15)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                } else {
                                    HStack(spacing: KMSpacing.space3) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.merchant).font(KMTypography.body(15, weight: .medium)).foregroundStyle(KMColor.text).lineLimit(1)
                                            reasonLine(item)
                                        }
                                        Spacer(minLength: KMSpacing.space2)
                                        KMAmount(yen: item.amountYen, size: 15)
                                    }
                                }
                            }
                            .frame(minHeight: 60)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .overlay(alignment: .bottom) {
                            if item.id != attention.items.last?.id { Rectangle().fill(KMColor.border).frame(height: 1) }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(item.merchant) · \(item.reason) · \(KMAmountFormatter.yen(item.amountYen))")
                        .accessibilityIdentifier("home.attention.row.\(item.id)")
                    }
                }
                .padding(.horizontal, KMSpacing.space4)
                .padding(.vertical, KMSpacing.space1)
                .background(KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.xl))
                .overlay(RoundedRectangle(cornerRadius: KMRadius.xl).stroke(KMColor.border, lineWidth: 1))
            } else if attention.showsImportHint {
                Button { onNavigate(.reconciliation) } label: {
                    HStack {
                        Text("明細を取り込んで自動で照合する")
                        Spacer()
                        KMIcon(name: "chevronRight")
                    }
                    .font(KMTypography.body(16, weight: .medium)).foregroundStyle(KMColor.primary)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home.statement-import-hint")
            }
        }
    }

    private func reasonLine(_ item: KMHomeAttentionItem) -> some View {
        let itemStatus = status(for: item.severity)
        return HStack(spacing: KMSpacing.space1) {
            Text(itemStatus.symbol).font(KMTypography.body(11, weight: .black))
                .foregroundStyle(itemStatus.foreground).frame(width: 18, height: 18)
                .background(itemStatus.background, in: Circle())
            Text(item.reason).font(KMTypography.body(13, weight: .medium)).foregroundStyle(KMColor.muted)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
        }
    }

    private func status(for severity: KMHomeAttentionSeverity) -> KMStatus {
        switch severity {
        case .danger: .danger
        case .warning: .warning
        case .missing: .missing
        }
    }

    private func categoryBreakdown(_ dashboard: KMHomeDashboard) -> some View {
        let month = dashboard.snapshot.summary.yearMonth
        return VStack(alignment: .leading, spacing: KMSpacing.space3) {
            Text("支出の内訳").font(KMTypography.body(15, weight: .bold)).foregroundStyle(KMColor.text)
                .accessibilityAddTraits(.isHeader)
            categoryContent(dashboard.snapshot.summary, slices: dashboard.categorySlices, month: month)
            if !dashboard.categorySlices.isEmpty { allCategories(dashboard.categoryRows, month: month) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, KMSpacing.space4)
        .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

    @ViewBuilder private func categoryContent(_ summary: KMMonthlySummary, slices: [KMHomeCategorySlice], month: KMYearMonth) -> some View {
        if summary.expenseYen == 0 {
            Text("この月の支出はありません。")
                .font(KMTypography.body(15)).foregroundStyle(KMColor.muted)
        } else {
            if slices.isEmpty {
                Text("この月は返金・調整だけです。").font(KMTypography.body(15)).foregroundStyle(KMColor.muted)
            } else {
                categoryChart(slices, month: month)
            }
        }
    }

    private func categoryChart(_ slices: [KMHomeCategorySlice], month: KMYearMonth) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            GeometryReader { geometry in
                let availableWidth = max(0, geometry.size.width - CGFloat(max(0, slices.count - 1) * 2))
                HStack(spacing: 2) {
                    ForEach(Array(slices.enumerated()), id: \.offset) { _, slice in
                        Rectangle().fill(slice.tone?.foreground ?? KMColor.cOtherSoft)
                            .frame(width: availableWidth * CGFloat(NSDecimalNumber(decimal: slice.share).doubleValue))
                    }
                }
            }
            .frame(height: 12).clipShape(Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("支出の内訳：" + slices.map { "\($0.name) \($0.percentage)" }.joined(separator: "、"))
            LazyVGrid(columns: categoryColumns, alignment: .leading, spacing: KMSpacing.space1) {
                ForEach(Array(slices.enumerated()), id: \.offset) { _, slice in
                    if let categoryId = slice.categoryId, !categoryId.isEmpty {
                        Button { revealCategory(categoryId, month: month) } label: {
                            categorySliceLabel(slice)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("すべてのカテゴリを開いて、このカテゴリの記録を表示します")
                        .accessibilityIdentifier("home.category.slice.\(categoryId)")
                    } else {
                        categorySliceLabel(slice)
                    }
                }
            }
        }
    }

    private func categorySliceLabel(_ slice: KMHomeCategorySlice) -> some View {
        HStack(spacing: KMSpacing.space2) {
            Circle().fill(slice.tone?.foreground ?? KMColor.cOtherSoft).frame(width: 10, height: 10)
            Text(slice.name).lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1).font(KMTypography.body(14))
            Spacer(minLength: 0)
            Text(slice.percentage).font(KMTypography.number(14, weight: .semibold))
        }
        .foregroundStyle(KMColor.text)
        .frame(minHeight: KMLayout.minimumHit)
        .contentShape(Rectangle())
    }

    /// Two PWA columns at the default size; one column when text is large enough
    /// that category names and percentages would be squeezed.
    private var categoryColumns: [GridItem] {
        dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible()), GridItem(.flexible())]
    }

    private func allCategories(_ rows: [KMHomeCategoryRow], month: KMYearMonth) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { categoriesExpanded.toggle() } label: {
                HStack(spacing: KMSpacing.space2) {
                    Image(systemName: "triangle.fill")
                        .font(.system(size: 9))
                        .rotationEffect(.degrees(categoriesExpanded ? 180 : 90))
                    Text("すべてのカテゴリ").font(KMTypography.body(15, weight: .medium))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(KMColor.primary)
                .frame(minHeight: KMLayout.minimumHit, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home.categories.all")
            .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
            if categoriesExpanded {
                if rows.contains(where: { $0.amountYen < 0 }) {
                    Text("帯グラフは支出が正のカテゴリの構成です。返金・調整は一覧に表示します。")
                        .font(KMTypography.note).foregroundStyle(KMColor.muted)
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, category in
                        let sign = category.amountYen < 0 ? "−" : ""
                        let label = "\(category.name) · \(sign)\(KMAmountFormatter.yen(category.amountYen)) · \(category.percentage)"
                        VStack(alignment: .leading, spacing: 0) {
                            if let categoryId = category.categoryId, !categoryId.isEmpty {
                                let isOpen = expandedCategoryId == categoryId
                                Button { toggleCategory(categoryId, month: month) } label: {
                                    categoryRowLabel(label, expanded: isOpen)
                                }
                                .buttonStyle(.plain)
                                .id(categoryRowId(categoryId))
                                .accessibilityValue(isOpen ? "展開中" : "折りたたみ")
                                .accessibilityHint("この月の記録をこの下に表示します")
                                .accessibilityIdentifier("home.category.row.\(categoryId)")
                                if isOpen {
                                    categoryRecordsContent(categoryId: categoryId, month: month, categoryYen: category.amountYen)
                                        .transition(.opacity)
                                }
                            } else {
                                categoryRowLabel(label)
                            }
                        }
                        .clipped()
                        .overlay(alignment: .bottom) {
                            if index < rows.count - 1 { Rectangle().fill(KMColor.border).frame(height: 1) }
                        }
                    }
                }
            }
        }
    }

    /// `expanded` が nil の行は開けない行（未分類・その他）で、矢印を出さない。
    private func categoryRowLabel(_ label: String, expanded: Bool? = nil) -> some View {
        HStack(spacing: KMSpacing.space2) {
            Text(label)
                .font(KMTypography.body(15)).foregroundStyle(KMColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let expanded {
                KMIcon(name: "chevronDown", size: 16).foregroundStyle(KMColor.muted)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
        }
        .frame(maxWidth: .infinity, minHeight: KMLayout.minimumHit, alignment: .leading)
        .padding(.vertical, KMSpacing.space3)
        .contentShape(Rectangle())
    }

    // MARK: カテゴリの記録をその場で開く

    private func categoryRowId(_ categoryId: String) -> String { "home.category.row.\(categoryId)" }

    /// 行のタップ。開いている行をもう一度押すと閉じ、別の行を押すと前の行は閉じる。
    private func toggleCategory(_ categoryId: String, month: KMYearMonth) {
        KMMotion.perform(reduceMotion) {
            if expandedCategoryId == categoryId {
                expandedCategoryId = nil
            } else {
                expandedCategoryId = categoryId
                loadCategoryRecords(categoryId, month: month)
            }
        }
    }

    /// 凡例のタップ。「すべてのカテゴリ」を開き、そのカテゴリの行を開いて、行が上に来るまで送る。
    private func revealCategory(_ categoryId: String, month: KMYearMonth) {
        categoriesExpanded = true
        KMMotion.perform(reduceMotion) {
            expandedCategoryId = categoryId
            loadCategoryRecords(categoryId, month: month)
        }
        pendingCategoryScroll = categoryId
    }

    /// 同じ月の中では、読み込み済み・読み込み中の記録を使い回す。失敗していたら読み直す。
    private func loadCategoryRecords(_ categoryId: String, month: KMYearMonth) {
        if let state = categoryRecords[categoryId], state != .failed { return }
        categoryRecords[categoryId] = .loading
        Task { @MainActor in
            let result: CategoryRecordsState
            do {
                guard let repositories else { throw KMDataError.invalidData("家計データを読み込めません。") }
                let query = KMTransactionQuery(startDate: month.firstDay, endDate: month.lastDay, categoryId: categoryId, limit: nil)
                let rows = try await repositories.transactions.transactions(matching: query)
                result = .loaded(try KMHomeCategoryRecordsBuilder.make(rows, categoryId: categoryId, month: month,
                                                                      offbudgetAccountIds: offbudgetAccountIds))
            } catch {
                result = .failed
            }
            // 読み込み中に月が変わっていたら捨てる（`load()` の `guard month == selectedMonth` と同じ）。
            guard month == selectedMonth, categoryRecords[categoryId] == .loading else { return }
            KMMotion.perform(reduceMotion) { categoryRecords[categoryId] = result }
        }
    }

    private func retryCategoryRecords(_ categoryId: String, month: KMYearMonth) {
        KMMotion.perform(reduceMotion) { loadCategoryRecords(categoryId, month: month) }
    }

    private func categoryRecordsContent(categoryId: String, month: KMYearMonth, categoryYen: Int) -> some View {
        let idBase = "home.category.records.\(categoryId)"
        return VStack(alignment: .leading, spacing: 0) {
            switch categoryRecords[categoryId] ?? .loading {
            case .loading:
                ProgressView().controlSize(.small).tint(KMColor.primary)
                    .frame(maxWidth: .infinity, minHeight: KMLayout.minimumHit)
                    .accessibilityLabel("読み込み中")
            case .failed:
                Text("記録を読み込めませんでした。")
                    .font(KMTypography.body(14)).foregroundStyle(KMColor.danger)
                    .padding(.vertical, KMSpacing.space2)
                Button("もう一度読み込む") { retryCategoryRecords(categoryId, month: month) }
                    .buttonStyle(KMButtonStyle(role: .text))
                    .accessibilityIdentifier("\(idBase).retry")
            case .loaded(let records):
                ForEach(records.rows.prefix(Self.categoryRecordLimit)) { record in
                    // ホームでは `KMRecordRow` の識別子が階層に出ないため、この行だけ自前のコンテナで包み、設計の識別子を付ける。
                    // 中の行の識別子は別の値にして、同じ識別子が2つ並ばないようにする。
                    let rowId = "\(idBase).row.\(record.transaction.id)"
                    VStack(spacing: 0) {
                        KMRecordRow(record: categoryRecordSummary(record), identifier: "\(rowId).button") {
                            onOpenCategorySearch(month, categoryId)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(rowId)
                }
                if records.totalYen != categoryYen {
                    Text("一部の記録は記録画面で確認してください。")
                        .font(KMTypography.note).foregroundStyle(KMColor.muted)
                        .padding(.top, KMSpacing.space2)
                        .accessibilityIdentifier("\(idBase).note")
                }
                if records.rows.count > Self.categoryRecordLimit {
                    Button("このカテゴリの記録をすべて見る（全\(records.rows.count)件）") {
                        onOpenCategorySearch(month, categoryId)
                    }
                    .buttonStyle(KMButtonStyle(role: .text))
                    .accessibilityIdentifier("\(idBase).open")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, KMSpacing.space2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(idBase)
    }

    /// 金額はこのカテゴリへの寄与。分割取引の一部だけが当てはまるときは「分割の一部」と添える。
    private func categoryRecordSummary(_ record: KMHomeCategoryRecord) -> KMRecordSummary {
        let transaction = record.transaction
        return KMRecordSummary(kind: transaction.kind == .expense ? .expense : transaction.kind == .income ? .income : .transfer,
                               amountYen: -record.contributionYen, date: transaction.date.rawValue,
                               payeeName: transaction.payeeName, categoryName: record.isSplitPart ? "分割の一部" : nil,
                               categoryID: transaction.categoryId, accountName: accounts[transaction.accountId],
                               memo: transaction.memo, excludedFromSpending: transaction.excludedFromSpending == true)
    }

    private static let monthRecordLimit = 10

    static func showsAllMonthRecordsButton(totalCount: Int) -> Bool {
        totalCount > monthRecordLimit
    }

    private func monthRecords(_ snapshot: KMHomeSnapshot) -> some View {
        let month = snapshot.summary.yearMonth
        let records = snapshot.monthRecords
        let totalCount = snapshot.monthRecordCount
        let heading = month == currentMonth ? "今月の記録" : "\(month.month)月の記録"
        return VStack(alignment: .leading, spacing: 0) {
            Text(heading)
                .font(KMTypography.body(18, weight: .bold))
                .foregroundStyle(KMColor.text)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("home.monthRecords")
                .padding(.bottom, KMSpacing.space2)
            if records.isEmpty {
                Text("この月の記録はありません。")
                    .font(KMTypography.body(15))
                    .foregroundStyle(KMColor.muted)
                    .padding(.vertical, KMSpacing.space4)
            } else {
                ForEach(records) { transaction in
                    KMRecordRow(record: recordSummary(transaction), identifier: "home.monthRecords.row.\(transaction.id)") {
                        onOpenMonthRecords(month)
                    }
                }
                if Self.showsAllMonthRecordsButton(totalCount: totalCount) {
                    Button("この月の記録をすべて見る（全\(totalCount)件）") {
                        onOpenMonthRecords(month)
                    }
                    .buttonStyle(KMButtonStyle(role: .text))
                    .accessibilityIdentifier("home.monthRecords.all")
                }
            }
        }
        .padding(.top, KMSpacing.space4)
        .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

    private func recordSummary(_ transaction: KMTransaction) -> KMRecordSummary {
        KMRecordSummary(kind: transaction.kind == .expense ? .expense : transaction.kind == .income ? .income : .transfer,
                        amountYen: transaction.amountYen, date: transaction.date.rawValue,
                        payeeName: transaction.payeeName, categoryName: transaction.categoryName,
                        categoryID: transaction.categoryId, accountName: accounts[transaction.accountId],
                        memo: transaction.memo, excludedFromSpending: transaction.excludedFromSpending == true)
    }

    private var currentMonth: KMYearMonth? {
        repositories.map { KMDate(instant: $0.referenceDate).yearMonth }
    }

    private var today: KMDate {
        KMDate(instant: repositories?.referenceDate ?? Date())
    }

    @MainActor private func load() async {
        guard let repositories else {
            errorMessage = "家計データを読み込めません。"
            return
        }
        if selectedMonth == nil { selectedMonth = KMDate(instant: repositories.referenceDate).yearMonth }
        guard let month = selectedMonth else { return }
        // 月を切り替えたとき・読み込み直したときは、開いた行を閉じて、覚えた記録を捨てる。
        expandedCategoryId = nil
        categoryRecords = [:]
        do {
            let data = try await repositories.transactions.homeDashboard(month: month, today: today)
            let accountRows = try await repositories.accounts.accounts(includeClosed: true)
            guard month == selectedMonth else { return }
            dashboard = data
            // 読み込みを待つ間に前の月で開いた行と、その読み込み中の状態を捨てる（新しい月で `.loading` が残らないように）。
            expandedCategoryId = nil
            categoryRecords = [:]
            accounts = Dictionary(uniqueKeysWithValues: accountRows.map { ($0.id, $0.name) })
            offbudgetAccountIds = Set(accountRows.filter { $0.offbudget == true }.map(\.id))
            errorMessage = nil
        } catch {
            guard !Task.isCancelled, month == selectedMonth else { return }
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "ホームを読み込めませんでした。"
        }
    }

}

#if DEBUG
#Preview {
    KMFixturePreview("populated") { HomeView() }
}
#endif
