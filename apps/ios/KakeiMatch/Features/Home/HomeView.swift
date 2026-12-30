import SwiftUI

struct HomeView: View {
    @Environment(\.repositories) private var repositories
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var dashboard: KMHomeDashboard?
    @State private var accounts: [String: String] = [:]
    @State private var selectedMonth: KMYearMonth?
    @State private var errorMessage: String?
    @State private var showsIncome = false
    @State private var incomeRows: [KMHomeIncomeCategory]?
    @State private var incomeTotal = 0
    @State private var incomeError: String?
    @State private var categoryRequest: CategoryRequest?
    @State private var categoryResult: CategoryResult = .loading
    @State private var visibleCategoryRecordCount = HomeView.categoryPageSize
    var onNavigate: (KMTab) -> Void = { _ in }
    var onOpenBudget: (KMYearMonth) -> Void = { _ in }
    var onOpenMonthRecords: (KMYearMonth) -> Void = { _ in }
    var confirmationCount: Int? = nil
    var hasUnreconciledStatements = false
    var onOpenRecord: ((String) -> Void)? = nil

    private static let categoryPageSize = 10

    private struct CategoryRequest {
        let selection: KMHomeCategorySelection
        let id = UUID()
    }

    private enum CategoryResult {
        case loading
        case loaded(KMHomeCategoryRecords)
        case failed(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space4) {
            if showsIncome, let month = selectedMonth {
                incomeDetails(month)
            } else {
                if let selectedMonth { monthSelector(selectedMonth) }
                if let errorMessage {
                    KMBanner(status: .danger, title: "ホームを読み込めませんでした", detail: errorMessage,
                        actionTitle: "もう一度読み込む", action: { Task { await load() } })
                        .accessibilityIdentifier("home.error")
                } else if let dashboard, dashboard.snapshot.summary.yearMonth == selectedMonth {
                    totals(dashboard.snapshot.summary)
                    budget(dashboard.snapshot.budget, scale: dashboard.budgetScale)
                    if hasUnreconciledStatements {
                        unreconciledNotice
                    }
                    attentionSection(dashboard.attention)
                    categoryBreakdown(dashboard)
                    monthRecords(dashboard.snapshot)
                } else {
                    ProgressView().tint(KMColor.primary).frame(maxWidth: .infinity).padding(.vertical, KMSpacing.space8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.screen")
        .task(id: selectedMonth?.rawValue) { await load() }
        .task(id: categoryRequest?.id) {
            guard let request = categoryRequest else { return }
            await loadCategoryRecords(request)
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
            if let repositories, month != KMDate(instant: repositories.currentDate).yearMonth {
                Button("当月へ戻る") { selectMonth(KMDate(instant: repositories.currentDate).yearMonth) }
                    .font(KMTypography.note).foregroundStyle(KMColor.primary)
                    .frame(minHeight: KMLayout.minimumHit)
                    .accessibilityIdentifier("home.month.current")
            }
        }
    }

    private func selectMonth(_ month: KMYearMonth) {
        guard month != selectedMonth else { return }
        closeCategory()
        selectedMonth = month
    }

    private func totals(_ summary: KMMonthlySummary) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            VStack(alignment: .leading, spacing: 0) {
                Text(summary.yearMonth == currentMonth ? "今月使ったお金" : "この月に使ったお金")
                    .font(KMTypography.body(14)).foregroundStyle(KMColor.muted)
                Text(KMAmountFormatter.yen(summary.expenseYen))
                    .font(KMTypography.number(42, weight: .bold)).tracking(-1.68)
                    .foregroundStyle(KMColor.text)
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .accessibilityIdentifier("home.monthly.expense")
            }
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: KMSpacing.space2))
                : AnyLayout(HStackLayout(spacing: KMSpacing.space3))
            layout {
                Button {
                    closeCategory()
                    incomeRows = nil; incomeError = nil; showsIncome = true
                } label: {
                    totalCell(title: "収入 ›", amount: summary.incomeYen, color: KMColor.income, signed: false)
                }
                .buttonStyle(KMButtonStyle(role: .secondary))
                .accessibilityIdentifier("home.monthly.income")
                .accessibilityLabel("収入の内訳を見る")
                .accessibilityValue(KMAmountFormatter.yen(summary.incomeYen))
                totalCell(title: "収支", amount: summary.balanceYen, color: KMColor.text, signed: true)
            }
        }
    }

    private func totalCell(title: String, amount: Int, color: Color, signed: Bool) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space1) {
            Text(title).font(KMTypography.note).foregroundStyle(KMColor.muted)
            Text("\(amount > 0 && signed ? "+" : amount < 0 ? "−" : "")\(KMAmountFormatter.yen(amount))")
                .font(KMTypography.number(17, weight: .semibold)).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, KMSpacing.space2)
    }

    private func budget(_ summary: KMMonthlyBudgetSummary, scale: KMHomeBudgetScale) -> some View {
        Button { onOpenBudget(summary.yearMonth) } label: {
            VStack(alignment: .leading, spacing: KMSpacing.space2) {
                HStack(spacing: KMSpacing.space2) {
                    Text(summary.budgetConfigured ? "予算 \(KMAmountFormatter.yen(summary.budgetYen))" : "予算を設定する")
                        .font(KMTypography.body(14, weight: .medium))
                    Spacer(minLength: 0)
                    if summary.budgetConfigured {
                        Text(summary.remainingYen < 0 ? "超過 \(KMAmountFormatter.yen(summary.remainingYen))" : "残り \(KMAmountFormatter.yen(summary.remainingYen))")
                            .foregroundStyle(scale.isOverBudget ? KMColor.danger : KMColor.text)
                            .font(KMTypography.note)
                    }
                    KMIcon(name: "chevronRight", size: 18)
                }
                if summary.budgetConfigured {
                    let fill = min(1, max(0, Double(summary.spentYen) / Double(max(1, summary.budgetYen))))
                    let target = min(1, max(0, Double(scale.elapsedDayCount) / Double(max(1, scale.dayCount))))
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(KMColor.sunken)
                            Capsule().fill(scale.isOverBudget ? KMColor.danger : KMColor.primary)
                                .frame(width: proxy.size.width * CGFloat(fill))
                            if scale.paceDifferenceYen != nil {
                                Rectangle().fill(KMColor.text).frame(width: 2)
                                    .offset(x: max(0, proxy.size.width - 2) * CGFloat(target))
                            }
                        }
                    }
                    .frame(height: 8)
                    .accessibilityHidden(true)
                    Text(budgetCaption(summary, scale: scale))
                        .font(KMTypography.note).foregroundStyle(KMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("home.budget.caption")
                }
            }
            .foregroundStyle(KMColor.text)
            .frame(minHeight: KMLayout.minimumHit)
        }
        .buttonStyle(KMButtonStyle(role: .secondary))
        .accessibilityIdentifier(summary.budgetConfigured ? "home.budget.details" : "home.budget.setup")
    }

    private func budgetCaption(_ summary: KMMonthlyBudgetSummary, scale: KMHomeBudgetScale) -> String {
        if let gap = scale.paceDifferenceYen {
            if gap == 0 { return "今日は\(scale.elapsedDayCount)日。目安どおりです。" }
            return "今日は\(scale.elapsedDayCount)日。目安より \(KMAmountFormatter.yen(gap)) \(gap > 0 ? "多め" : "少なめ")です。"
        }
        return "この月の支出は \(KMAmountFormatter.yen(summary.spentYen)) です。"
    }

    private var unreconciledNotice: some View {
        Button { onNavigate(.reconciliation) } label: {
            HStack(spacing: KMSpacing.space2) {
                KMIcon(name: "warning", size: 18)
                    .foregroundStyle(KMColor.warning)
                    .accessibilityHidden(true)
                Text("照合が終わっていません")
                    .font(KMTypography.body(15, weight: .bold))
                    .foregroundStyle(KMColor.text)
                Spacer(minLength: 0)
                Text("確認する")
                    .font(KMTypography.note)
                    .foregroundStyle(KMColor.primary)
            }
            .frame(maxWidth: .infinity, minHeight: KMLayout.minimumHit, alignment: .leading)
            .padding(.horizontal, KMSpacing.space3)
            .padding(.vertical, KMSpacing.space2)
            .background(KMColor.warningSoft, in: RoundedRectangle(cornerRadius: KMRadius.md))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("照合が終わっていません。確認する")
        .accessibilityIdentifier("home.unreconciledNotice")
    }

    @ViewBuilder private func attentionSection(_ attention: KMHomeAttention) -> some View {
        let count = confirmationCount ?? attention.count
        if count > 0 {
            VStack(alignment: .leading, spacing: KMSpacing.space2) {
                Text("確認することが \(count)件あります")
                    .font(KMTypography.body(16, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("home.attention.count")
                ForEach(attention.items.prefix(min(3, count))) { item in
                    HStack(alignment: .top) {
                        let title = item.statementDate.map {
                            "\(KMReconciliationPresentation.shortDay($0)) \(item.merchant)"
                        } ?? item.merchant
                        Text(title).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Text(KMAmountFormatter.yen(item.amountYen))
                    }.font(KMTypography.note).foregroundStyle(KMColor.muted)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("home.attention.row.\(item.id)")
                }
                Button("確認する") { onNavigate(.reconciliation) }
                    .buttonStyle(KMButtonStyle(role: .primary))
                    .accessibilityIdentifier("home.attention.open")
            }
            .padding(KMSpacing.space3)
            .background(KMColor.warningSoft, in: RoundedRectangle(cornerRadius: KMRadius.md))
        }
    }

    private func categoryBreakdown(_ dashboard: KMHomeDashboard) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            Text("支出の内訳").font(KMTypography.body(15, weight: .bold)).accessibilityAddTraits(.isHeader)
            categoryContent(dashboard.snapshot.summary, slices: dashboard.categorySlices, rows: dashboard.categoryRows,
                month: dashboard.snapshot.summary.yearMonth)
        }
        .padding(.top, KMSpacing.space3)
        .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

    @ViewBuilder private func categoryContent(_ summary: KMMonthlySummary, slices: [KMHomeCategorySlice],
                                              rows: [KMHomeCategoryRow], month: KMYearMonth) -> some View {
        if summary.expenseYen == 0 {
            Text("この月の支出はありません。")
                .font(KMTypography.body(15)).foregroundStyle(KMColor.muted)
        } else if slices.isEmpty {
            Text("この月は返金・調整だけです。").font(KMTypography.body(15)).foregroundStyle(KMColor.muted)
        } else {
            categoryChart(slices, rows: rows, month: month)
        }
    }

    private func categoryChart(_ slices: [KMHomeCategorySlice], rows: [KMHomeCategoryRow], month: KMYearMonth) -> some View {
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
            LazyVStack(alignment: .leading, spacing: KMSpacing.space1) {
                ForEach(rows) { row in
                    let selection = KMHomeCategorySelection(month: month, direction: .expense, categoryID: row.categoryId)
                    let identifier = row.categoryId.map { "home.category.slice.\($0)" } ?? "home.category.uncategorized"
                    let tone = slices.first { $0.categoryId != nil && $0.categoryId == row.categoryId }?.tone
                    categoryDisclosure(selection, name: row.name, identifier: identifier, role: .plain) { expanded in
                        categoryLegend(row, tone: tone, expanded: expanded)
                    }
                }
            }
        }
    }

    private func categoryLegend(_ row: KMHomeCategoryRow, tone: KMCategoryTone?, expanded: Bool) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: KMSpacing.space1))
            : AnyLayout(HStackLayout(spacing: KMSpacing.space2))
        return layout {
            HStack(spacing: KMSpacing.space2) {
                Circle().fill(tone?.foreground ?? KMColor.cOtherSoft).frame(width: 10, height: 10).accessibilityHidden(true)
                Text(row.name).font(KMTypography.body(14)).fixedSize(horizontal: false, vertical: true)
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            HStack(spacing: KMSpacing.space2) {
                Text(row.amountYen < 0 ? "−\(KMAmountFormatter.yen(row.amountYen))" : KMAmountFormatter.yen(row.amountYen))
                    .font(KMTypography.number(14, weight: .semibold))
                Text(row.percentage).font(KMTypography.note).foregroundStyle(KMColor.muted)
                disclosureChevron(expanded)
            }
        }
        .foregroundStyle(KMColor.text)
    }

    private enum CategoryButtonRole: Equatable { case plain, secondary }

    @ViewBuilder private func categoryDisclosure<Title: View>(
        _ selection: KMHomeCategorySelection, name: String, identifier: String, role: CategoryButtonRole,
        @ViewBuilder title: (Bool) -> Title
    ) -> some View {
        let expanded = categoryRequest?.selection == selection
        let button = Button {
            if expanded { closeCategory() }
            else { openCategory(selection) }
        } label: {
            title(expanded).frame(maxWidth: .infinity, minHeight: KMLayout.minimumHit, alignment: .leading)
                .contentShape(.interaction, Rectangle())
        }
        .accessibilityIdentifier(identifier)
        .accessibilityValue(expanded ? "展開中" : "折りたたみ")
        .accessibilityHint(expanded ? "このカテゴリの記録を閉じます" : "このカテゴリの記録をその場で展開します")
        if role == .plain { button.buttonStyle(.plain) }
        else { button.buttonStyle(KMButtonStyle(role: .secondary)) }
        if expanded { categoryRecords(name: name, selection: selection) }
    }

    private func disclosureChevron(_ expanded: Bool) -> some View {
        KMIcon(name: "chevronDown", size: 15)
            .rotationEffect(.degrees(expanded ? 180 : 0))
            .accessibilityHidden(true)
    }

    private func openCategory(_ selection: KMHomeCategorySelection) {
        categoryResult = .loading
        visibleCategoryRecordCount = Self.categoryPageSize
        categoryRequest = CategoryRequest(selection: selection)
    }

    private func closeCategory() {
        categoryRequest = nil
        categoryResult = .loading
    }

    @ViewBuilder private func categoryRecords(name: String, selection: KMHomeCategorySelection) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            switch categoryResult {
            case .loading:
                ProgressView("記録を読み込んでいます。")
                    .accessibilityIdentifier("home.category.inline.loading")
            case .failed(let reason):
                KMBanner(status: .danger, title: "記録を読み込めませんでした", detail: reason,
                         actionTitle: "もう一度読み込む", action: { openCategory(selection) })
                    .accessibilityIdentifier("home.category.inline.error")
            case .loaded(let records):
                if records.rows.isEmpty {
                    Text("このカテゴリの記録はありません。").font(KMTypography.note)
                        .foregroundStyle(KMColor.muted).accessibilityIdentifier("home.category.inline.empty")
                } else {
                    Text("\(selection.month.month)月の\(selection.direction.title) · \(records.rows.count)件")
                        .font(KMTypography.note).foregroundStyle(KMColor.muted)
                        .accessibilityIdentifier("home.category.inline.count")
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(records.rows.prefix(visibleCategoryRecordCount)) { row in
                            KMRecordRow(record: categoryRecordSummary(row, name: name, selection: selection),
                                        identifier: "home.category.inline.row.\(row.id)") {
                                onOpenRecord?(row.id)
                            }
                            .disabled(onOpenRecord == nil)
                            .accessibilityAddTraits(.isButton)
                        }
                    }
                    if records.rows.contains(where: \.isSplitPart) {
                        Text("分割した記録は、このカテゴリに含まれる金額を表示しています。")
                            .font(KMTypography.note).foregroundStyle(KMColor.muted)
                    }
                    if records.rows.count > visibleCategoryRecordCount {
                        Button("さらに表示（残り\(records.rows.count - visibleCategoryRecordCount)件）") {
                            visibleCategoryRecordCount += Self.categoryPageSize
                        }
                        .buttonStyle(KMButtonStyle(role: .secondary))
                        .accessibilityIdentifier("home.category.inline.more")
                    }
                }
            }
        }
        .padding(.leading, KMSpacing.space3)
        .padding(.vertical, KMSpacing.space2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(name)の記録")
        .accessibilityIdentifier("home.category.inline.records")
    }

    private func categoryRecordSummary(_ row: KMHomeCategoryRecord, name: String,
                                       selection: KMHomeCategorySelection) -> KMRecordSummary {
        let transaction = row.transaction
        return KMRecordSummary(kind: selection.direction == .expense ? .expense : .income,
                               amountYen: selection.direction.contribution(row.contributionYen),
                               date: transaction.date.rawValue, payeeName: transaction.payeeName,
                               categoryName: name, categoryID: selection.categoryID, accountName: accounts[transaction.accountId],
                               memo: transaction.memo, excludedFromSpending: transaction.excludedFromSpending == true)
    }

    @MainActor private func loadCategoryRecords(_ request: CategoryRequest) async {
        guard let repositories else {
            if categoryRequest?.id == request.id { categoryResult = .failed("家計データを読み込めません。") }
            return
        }
        do {
            let transactions = try await repositories.transactions.transactions(matching: request.selection.query)
            try Task.checkCancellation()
            let accountRows = try await repositories.accounts.accounts(includeClosed: true)
            let records = try KMHomeCategoryRecordsBuilder.make(transactions, selection: request.selection,
                offbudgetAccountIDs: Set(accountRows.filter { $0.offbudget == true }.map(\.id)))
            guard !Task.isCancelled, categoryRequest?.id == request.id, request.selection.month == selectedMonth else { return }
            categoryResult = .loaded(records)
        } catch {
            guard !Task.isCancelled, categoryRequest?.id == request.id, request.selection.month == selectedMonth else { return }
            categoryResult = .failed(error.localizedDescription)
        }
    }

    private static let monthRecordLimit = 3

    static func showsAllMonthRecordsButton(totalCount: Int) -> Bool { totalCount > 0 }

    private func monthRecords(_ snapshot: KMHomeSnapshot) -> some View {
        let month = snapshot.summary.yearMonth
        let heading = month == currentMonth ? "今月の記録" : "\(month.month)月の記録"
        return VStack(alignment: .leading, spacing: 0) {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: KMSpacing.space1))
                : AnyLayout(HStackLayout(spacing: KMSpacing.space2))
            layout {
                Text(heading).font(KMTypography.body(18, weight: .bold)).foregroundStyle(KMColor.text)
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("home.monthRecords")
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                if Self.showsAllMonthRecordsButton(totalCount: snapshot.monthRecordCount) {
                    Button("すべて見る ›") { onOpenMonthRecords(month) }
                        .buttonStyle(KMButtonStyle(role: .text))
                        .accessibilityLabel("この月の記録をすべて見る、全\(snapshot.monthRecordCount)件")
                        .accessibilityIdentifier("home.monthRecords.all")
                }
            }
            if snapshot.monthRecords.isEmpty {
                Text("この月の記録はありません。").font(KMTypography.text).foregroundStyle(KMColor.muted)
            } else {
                ForEach(snapshot.monthRecords.prefix(Self.monthRecordLimit)) { transaction in
                    KMRecordRow(record: recordSummary(transaction), identifier: "home.monthRecords.row.\(transaction.id)") {
                        onOpenMonthRecords(month)
                    }
                }
            }
        }
        .padding(.top, KMSpacing.space3)
        .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

    private func incomeDetails(_ month: KMYearMonth) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            Button("‹ ホームへ戻る") { closeCategory(); showsIncome = false }
                .buttonStyle(KMButtonStyle(role: .text)).accessibilityIdentifier("home.income.back")
            Text("\(month.month)月の収入の内訳")
                .font(KMTypography.body(22, weight: .bold)).accessibilityAddTraits(.isHeader)
            if let incomeError {
                KMBanner(status: .danger, title: "収入を読み込めませんでした", detail: incomeError,
                    actionTitle: "もう一度読み込む", action: { Task { await loadIncome(month) } })
            } else if let incomeRows {
                Text("収入の合計 \(KMAmountFormatter.yen(incomeTotal))")
                    .font(KMTypography.body(17, weight: .bold)).accessibilityIdentifier("home.income.total")
                if let homeTotal = dashboard?.snapshot.summary.incomeYen, homeTotal != incomeTotal {
                    Text("ホームの収入合計と差があります。記録で分類を確認してください。")
                        .font(KMTypography.note).foregroundStyle(KMColor.muted).fixedSize(horizontal: false, vertical: true)
                }
                if incomeRows.isEmpty {
                    Text("この月の収入はありません。").font(KMTypography.note).foregroundStyle(KMColor.muted)
                }
                LazyVStack(alignment: .leading, spacing: KMSpacing.space1) {
                    ForEach(incomeRows) { row in
                        let selection = KMHomeCategorySelection(month: month, direction: .income, categoryID: row.categoryID)
                        let identifier = row.categoryID.map { "home.income.category.\($0)" } ?? "home.income.uncategorized"
                        categoryDisclosure(selection, name: row.name, identifier: identifier, role: .secondary) { expanded in
                            incomeRow(row, expanded: expanded)
                        }
                    }
                }
            } else {
                ProgressView("収入を読み込んでいます。").padding(.vertical, KMSpacing.space4)
            }
        }
        .task(id: month.rawValue) { await loadIncome(month) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.income.screen")
    }

    private func incomeRow(_ row: KMHomeIncomeCategory, expanded: Bool) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: KMSpacing.space1))
            : AnyLayout(HStackLayout(spacing: KMSpacing.space2))
        return layout {
            Text(row.name).fixedSize(horizontal: false, vertical: true)
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            HStack(spacing: KMSpacing.space2) {
                Text(row.amountYen < 0 ? "−\(KMAmountFormatter.yen(row.amountYen))" : KMAmountFormatter.yen(row.amountYen))
                    .font(KMTypography.number(15, weight: .semibold)).foregroundStyle(KMColor.income)
                disclosureChevron(expanded)
            }
        }
    }

    @MainActor private func loadIncome(_ month: KMYearMonth) async {
        guard let repositories else { incomeError = "家計データを読み込めません。"; return }
        do {
            let income = try await repositories.transactions.transactions(matching:
                KMTransactionQuery(kind: .income, startDate: month.firstDay, endDate: month.lastDay, limit: nil))
            let accounts = try await repositories.accounts.accounts(includeClosed: true)
            let categories = try await repositories.categories.categories(includeHidden: true)
            let items = try KMHomeIncomeCategory.make(transactions: income, categories: categories,
                offbudgetAccountIDs: Set(accounts.filter { $0.offbudget == true }.map(\.id)), month: month)
            let total = try items.reduce(0) { try KMYen.add($0, $1.amountYen) }
            guard !Task.isCancelled, month == selectedMonth else { return }
            incomeRows = items
            incomeTotal = total
            incomeError = nil
        } catch {
            guard !Task.isCancelled, month == selectedMonth else { return }
            incomeError = error.localizedDescription
        }
    }

    private func recordSummary(_ transaction: KMTransaction) -> KMRecordSummary {
        KMRecordSummary(kind: transaction.kind == .expense ? .expense : transaction.kind == .income ? .income : .transfer,
                        amountYen: transaction.amountYen, date: transaction.date.rawValue,
                        payeeName: transaction.payeeName, categoryName: transaction.categoryName,
                        categoryID: transaction.categoryId, accountName: accounts[transaction.accountId],
                        memo: transaction.memo, excludedFromSpending: transaction.excludedFromSpending == true)
    }

    private var currentMonth: KMYearMonth? {
        repositories.map { KMDate(instant: $0.currentDate).yearMonth }
    }

    private var today: KMDate {
        KMDate(instant: repositories?.currentDate ?? Date())
    }

    @MainActor private func load() async {
        guard let repositories else {
            errorMessage = "家計データを読み込めません。"
            return
        }
        guard let month = selectedMonth else {
            selectedMonth = KMDate(instant: repositories.currentDate).yearMonth
            return
        }
        do {
            let data = try await repositories.transactions.homeDashboard(month: month, today: today)
            let accountRows = try await repositories.accounts.accounts(includeClosed: true)
            guard !Task.isCancelled, month == selectedMonth else { return }
            dashboard = data
            accounts = Dictionary(uniqueKeysWithValues: accountRows.map { ($0.id, $0.name) })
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
