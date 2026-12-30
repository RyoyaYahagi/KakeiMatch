import CoreGraphics
import Foundation
import ImageIO
import Observation
import UIKit

@MainActor @Observable
final class KMReceiptModel {
    enum Phase: Equatable { case idle, reading, categorizing, failed(KMAPIError) }
    var phase = Phase.idle
    var receipt: KMReceipt?
    var merchant = ""
    var amount = ""
    var date = ""
    var time = ""
    var memo = ""
    var tax = ""
    var taxes: [KMReceiptTax] = []
    var taxAmountTexts: [String] = []
    var excluded = false
    var categoryId = ""
    var accountId = ""
    var items: [KMReceiptItem] = []
    var adjustments: [KMReceiptAdjustment] = []
    var adjustmentIsAddition: [String: Bool] = [:]
    var warningItemIDs: [Int: String] = [:]
    var reviewed: [Int] = []
    var categories: [KMCategory] = []
    var accounts: [KMAccount] = []
    var imageData: Data?
    var previewImage: UIImage?
    /// True while the preview for the current `imageData` is decoding; the previous image stays until then.
    var isDecodingPreview = false
    var imageIsSaved = false
    var pane = "overview"
    var loading = true
    var saving = false
    var didSave = false
    var posting: KMReceiptPosting?
    struct RedactionPreview: Identifiable {
        let id = UUID()
        let data: Data
    }

    var redactionPreview: RedactionPreview?
    var error: String?
    var blockedByUnclassifiedItems = false
    var status: String?
    var needsGuestStart = false
    var startingGuest = false
    /// Reflects the persisted masking toggle so the screen can warn right before an unmasked AI send.
    var receiptMaskingEnabled = true
    /// Whether the failed read used the guest identity, so the band can add the sign-in hint.
    var failedAsGuest = false
    var startedReading = Date()
    /// PWA local-ui.ts: receiptEditor opens an applied receipt as "支出の記録を編集".
    var editing = false
    @ObservationIgnored private var requiresExistingReceipt = false
    @ObservationIgnored private(set) var repositories: KMRepositories?
    @ObservationIgnored private var reviewTask: Task<Void, Never>?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var draftTask: Task<Void, Never>?
    @ObservationIgnored private var previewTask: Task<CGImage?, Never>?
    @ObservationIgnored private var previewRevision = UUID()
    /// Snapshot currently on screen from load/extraction; unchanged values are not re-saved.
    @ObservationIgnored private var displayedDraft: KMReceiptDraft?
    /// After the first user edit, even returning to the original values must replace the draft.
    @ObservationIgnored private var draftSavedOnce = false
    @ObservationIgnored private var revision = UUID()
    typealias ReceiptUploadPreparer = @Sendable (Data, String, Bool) async throws -> KMRedactedReceiptImage

    @ObservationIgnored private var api: KMWorkerAPI?
    @ObservationIgnored private let prepareReceiptUpload: ReceiptUploadPreparer
    /// Item IDs whose category was manually assigned in this editing session, ordered by most recent edit.
    @ObservationIgnored private var manualCategoryItemOrder: [String] = []

    init(
        api: KMWorkerAPI? = nil,
        prepareReceiptUpload: @escaping ReceiptUploadPreparer = {
            try await KMRedactedReceiptImage.prepare(data: $0, contentType: $1, maskingEnabled: $2)
        }
    ) {
        self.api = api
        self.prepareReceiptUpload = prepareReceiptUpload
    }

    var canSave: Bool { !loading && (!requiresExistingReceipt || receipt != nil) }
    var isReading: Bool { phase == .reading || phase == .categorizing }
    var hasMultipleTaxRates: Bool { taxes.count > 1 }
    var warnings: [KMReceiptPresentation.Warning] { KMReceiptPresentation.warnings(receipt?.extraction, reviewed: reviewed) }
    var totalResult: Result<KMReceiptPresentation.TotalCheck?, Error> {
        Result { try KMReceiptPresentation.totalCheck(total: Int(amount), items: items, adjustments: adjustments, tax: Int(tax)) }
    }
    var totalCheck: KMReceiptPresentation.TotalCheck? {
        if case .success(let value) = totalResult { return value }; return nil
    }
    var totalError: String? {
        if case .failure(let error) = totalResult { return error.localizedDescription }; return nil
    }
    var unclassifiedItemCount: Int { KMReceiptPresentation.unclassifiedItemCount(items: items) }
    var hasUnclassifiedItems: Bool { unclassifiedItemCount > 0 }
    var firstUnclassifiedItemId: String? {
        items.first(where: { KMReceiptPresentation.isUnclassifiedCategory($0.categoryId) })?.id
    }
    var categorySummary: Result<[KMReceiptPresentation.CategoryTotal], Error> {
        Result { try KMReceiptPresentation.categoryTotals(items: items, categories: categories) }
    }
    var categoryCount: Int {
        if case .success(let totals) = categorySummary { return totals.count }
        return 0
    }
    var categorySummaryText: String {
        guard case .success(let totals) = categorySummary else { return "カテゴリ別の金額を確認できません" }
        return totals.map { "\($0.name) \(KMAmountFormatter.yen($0.amountYen))" }.joined(separator: "　")
    }
    struct CategorySummaryDisplay {
        let count: Int
        let text: String
    }
    var categorySummaryDisplay: CategorySummaryDisplay {
        switch categorySummary {
        case .success(let totals):
            return .init(
                count: totals.count,
                text: totals.map { "\($0.name) \(KMAmountFormatter.yen($0.amountYen))" }.joined(separator: "　")
            )
        case .failure:
            return .init(count: 0, text: "カテゴリ別の金額を確認できません")
        }
    }
    var today: KMDate { KMDate(instant: repositories?.currentDate ?? Date()) }
    var now: Date { repositories?.currentDate ?? Date() }
    /// PWA local-ui.ts:read — the unfinished form, raw text included, saved after a short delay.
    var draftSnapshot: KMReceiptDraft {
        .init(merchant: merchant, purchasedDate: date, purchasedTime: time.isEmpty ? nil : time,
              totalAmountText: amount, categoryId: categoryId, accountId: accountId,
              items: items, adjustments: adjustments, taxAmountText: tax,
              memo: memo.isEmpty ? nil : memo, excludedFromSpending: excluded,
              taxes: taxes.isEmpty ? nil : taxes)
    }

    func load(_ repositories: KMRepositories?, receiptID: String?, editing: Bool = false) async {
        guard loading else { return }
        self.repositories = repositories
        self.editing = editing
        requiresExistingReceipt = receiptID != nil
        defer { loading = false }
        guard let repositories else { error = "家計簿を読み込めません。アプリを開き直してください。"; return }
        do {
            let visibleCategories = try await repositories.categories.categories(includeHidden: false).filter { !$0.isIncome }
            let history = try await repositories.transactions.transactions(matching: KMTransactionQuery(limit: nil))
            categories = KMReceiptPresentation.categoryChoices(categories: visibleCategories, transactions: history)
            accounts = try await repositories.accounts.accounts(includeClosed: false)
            receiptMaskingEnabled = (try? await repositories.settings.settings())?.receiptMaskingEnabled ?? true
            date = today.rawValue
            if let receiptID {
                guard let existing = try await repositories.receipts.receipt(id: receiptID),
                      existing.registration.status == (editing ? .applied : .pending) else {
                    throw KMDataError.invalidData(editing ? "登録済みのレシートが見つかりません。記録一覧を開き直してください。"
                        : "確認待ちのレシートが見つかりません。記録一覧を開き直してください。")
                }
                try await display(existing)
            }
            #if DEBUG
            if !editing, repositories.fixtureName == "receipt", ProcessInfo.processInfo.arguments.contains("-ReceiptScenario") {
                try await configureFixture()
            }
            #endif
        } catch { self.error = error.localizedDescription }
    }

    #if DEBUG
    func loadFixtureReceipt(warning: Bool) async throws {
        guard let repositories, repositories.fixtureName == "receipt", var value = try await repositories.receipts.receipts().first else { return }
        if warning {
            value.extraction?.totalAmountYen = 2238
            value.extraction?.warnings = [.init(field: .totalAmountYen, code: "uncertain", message: "合計金額が不鮮明です。写真と照らし合わせてください。")]
            try await repositories.receipts.saveReceipt(value)
        }
        try await display(value)
    }
    #endif

    func display(_ receipt: KMReceipt) async throws {
        if let extraction = receipt.extraction { try KMReceiptPresentation.validateExtraction(extraction) }
        receiptMaskingEnabled = (try? await repositories?.settings.settings())?.receiptMaskingEnabled ?? true
        self.receipt = receipt
        reviewed = receipt.reviewedWarnings ?? []
        applyValues(receipt)
        // PWA prefers a useful unfinished draft over confirmed/extracted values on reopen.
        if let draft = try await repositories?.receipts.receiptDraft(receiptId: receipt.id), draft.isUseful {
            applyValues(draft)
        }
        if let image = receipt.availableImage {
            imageData = try await repositories?.receipts.receiptImage(blobId: image.blobId)
            imageIsSaved = imageData != nil
            await updatePreviewImage(for: imageData)
        } else {
            imageData = nil
            imageIsSaved = false
            await updatePreviewImage(for: nil)
        }
        displayedDraft = draftSnapshot
    }

    private func applyValues(_ draft: KMReceiptDraft) {
        blockedByUnclassifiedItems = false
        manualCategoryItemOrder = []
        merchant = draft.merchant
        amount = draft.totalAmountText
        if !draft.purchasedDate.isEmpty { date = draft.purchasedDate }
        time = draft.purchasedTime ?? ""
        let resolvedTaxes = KMReceiptPresentation.groupedTaxes(draft.taxes ?? [])
        taxes = resolvedTaxes
        taxAmountTexts = resolvedTaxes.map { String($0.taxAmountYen) }
        tax = draft.taxAmountText
        memo = draft.memo ?? ""
        excluded = draft.excludedFromSpending
        categoryId = draft.categoryId
        accountId = draft.accountId
        items = draft.items
        adjustments = draft.adjustments
        adjustmentIsAddition = Dictionary(uniqueKeysWithValues: adjustments.map { ($0.id, $0.amountYen > 0) })
    }

    private func applyValues(_ receipt: KMReceipt) {
        blockedByUnclassifiedItems = false
        manualCategoryItemOrder = []
        let confirmed = receipt.confirmedValue
        let extraction = receipt.extraction?.documentKind == .receipt ? receipt.extraction : nil
        merchant = confirmed?.merchant ?? extraction?.merchant ?? ""
        amount = (confirmed?.totalAmountYen ?? extraction?.totalAmountYen).map(String.init) ?? ""
        date = (confirmed?.purchasedDate ?? extraction?.purchasedDate ?? today).rawValue
        time = confirmed?.purchasedTime ?? extraction?.purchasedTime ?? ""
        let sourceTaxes = confirmed != nil ? (confirmed?.taxes ?? []) : (extraction?.taxes ?? [])
        let resolvedTaxes = KMReceiptPresentation.groupedTaxes(sourceTaxes)
        taxes = resolvedTaxes
        taxAmountTexts = resolvedTaxes.map { String($0.taxAmountYen) }
        let resolvedTaxYen: Int?
        if let confirmed {
            resolvedTaxYen = confirmed.taxAmountYen ?? (try? KMReceiptPresentation.totalTaxYen(resolvedTaxes))
        } else if resolvedTaxes.count > 1 {
            resolvedTaxYen = try? KMReceiptPresentation.totalTaxYen(resolvedTaxes)
        } else {
            resolvedTaxYen = extraction?.taxAmountYen ?? (try? KMReceiptPresentation.totalTaxYen(resolvedTaxes))
        }
        tax = resolvedTaxYen.map(String.init) ?? ""
        memo = confirmed?.memo ?? ""; excluded = confirmed?.excludedFromSpending ?? false
        categoryId = confirmed?.categoryId ?? receipt.aiSuggestion.categoryId ?? ""
        accountId = confirmed?.accountId ?? accountId
        let rawItems = confirmed?.items ?? (extraction?.items ?? []).enumerated().map { i, item in
            KMReceiptItem(id: "receipt-item:\(receipt.id):\(i)", name: item.name, amountYen: item.amountYen,
                quantity: item.quantity, unitPriceYen: item.unitPriceYen,
                categoryId: receipt.itemCategories.flatMap { $0.indices.contains(i) ? $0[i] : nil },
                taxRatePercent: item.taxRatePercent)
        }
        items = KMReceiptPresentation.resolvedItemsForDisplay(
            rawItems, status: receipt.registration.status, confirmedCategoryId: confirmed?.categoryId
        )
        adjustments = confirmed?.adjustments ?? (extraction?.adjustments ?? []).enumerated().map { i, adjustment in
            KMReceiptAdjustment(id: "receipt-adjustment:\(receipt.id):\(i)", label: adjustment.label, amountYen: adjustment.amountYen,
                targetItemId: adjustment.targetItemIndex.flatMap { items.indices.contains($0) ? items[$0].id : nil })
        }
        adjustmentIsAddition = Dictionary(uniqueKeysWithValues: adjustments.map { ($0.id, $0.amountYen > 0) })
        warningItemIDs = (receipt.extraction?.warnings ?? []).reduce(into: [:]) { ids, warning in
            guard warning.field == .items, let index = warning.index, items.indices.contains(index) else { return }
            ids[index] = items[index].id
        }
    }

    func hasUnreviewedItemWarning(_ itemId: String) -> Bool {
        warnings.contains { warning in
            warning.field == .items && warning.index.flatMap { warningItemIDs[$0] } == itemId
        }
    }

    private func recordManualItemCategory(_ itemId: String, categoryId: String?) {
        manualCategoryItemOrder.removeAll { $0 == itemId }
        if !KMReceiptPresentation.isUnclassifiedCategory(categoryId) {
            manualCategoryItemOrder.append(itemId)
        }
    }

    func setItemCategory(_ itemId: String, categoryId: String?) {
        guard let index = items.firstIndex(where: { $0.id == itemId }) else { return }
        items[index].categoryId = categoryId
        recordManualItemCategory(itemId, categoryId: categoryId)
        clearUnclassifiedBlockIfResolved()
    }

    func setAllItemCategories(_ categoryId: String?) {
        items = items.map { item in
            var updated = item
            updated.categoryId = categoryId
            return updated
        }
        // A bulk setting is not a per-item choice: it applies to this receipt only and never becomes an instant rule.
        manualCategoryItemOrder = []
        clearUnclassifiedBlockIfResolved()
    }

    private func clearUnclassifiedBlockIfResolved() {
        if blockedByUnclassifiedItems && !hasUnclassifiedItems {
            blockedByUnclassifiedItems = false
            error = nil
        }
    }

    func setItemName(_ itemId: String, value: String) {
        guard let index = items.firstIndex(where: { $0.id == itemId }) else { return }
        items[index].name = String(value.prefix(200))
    }

    func setItemAmount(_ itemId: String, value: String) {
        guard let index = items.firstIndex(where: { $0.id == itemId }) else { return }
        if value.isEmpty { items[index].amountYen = nil }
        else if let amount = Int(value), amount >= 0, amount <= KMYen.maxSafe { items[index].amountYen = amount }
    }

    func setItemQuantity(_ itemId: String, value: String) {
        guard let index = items.firstIndex(where: { $0.id == itemId }) else { return }
        if value.isEmpty { items[index].quantity = nil }
        else if let quantity = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")), quantity >= 0 {
            items[index].quantity = quantity
        }
    }

    func setItemUnitPrice(_ itemId: String, value: String) {
        guard let index = items.firstIndex(where: { $0.id == itemId }) else { return }
        if value.isEmpty { items[index].unitPriceYen = nil }
        else if let amount = Int(value), amount >= 0, amount <= KMYen.maxSafe { items[index].unitPriceYen = amount }
    }

    func addItem() -> String {
        let id = "receipt-item:\(UUID().uuidString)"
        items.append(.init(id: id, name: "", amountYen: nil))
        return id
    }

    func removeItem(_ itemId: String) {
        items.removeAll { $0.id == itemId }
        manualCategoryItemOrder.removeAll { $0 == itemId }
        adjustments = adjustments.map { adjustment in
            guard adjustment.targetItemId == itemId else { return adjustment }
            var updated = adjustment
            updated.targetItemId = nil
            return updated
        }
        clearUnclassifiedBlockIfResolved()
    }

    func adjustmentIsAddition(for adjustmentId: String) -> Bool {
        adjustmentIsAddition[adjustmentId] ?? adjustments.first(where: { $0.id == adjustmentId }).map { $0.amountYen > 0 } ?? false
    }

    func adjustmentAmountText(for adjustmentId: String) -> String {
        guard let adjustment = adjustments.first(where: { $0.id == adjustmentId }) else { return "" }
        return String(adjustment.amountYen.magnitude)
    }

    func adjustmentDisplayAmount(for adjustmentId: String) -> String {
        guard let adjustment = adjustments.first(where: { $0.id == adjustmentId }),
              let amount = Int(exactly: adjustment.amountYen.magnitude) else { return "" }
        return (adjustment.amountYen < 0 ? "−" : "+") + KMAmountFormatter.yen(amount)
    }

    func setAdjustmentLabel(_ adjustmentId: String, value: String) {
        guard let index = adjustments.firstIndex(where: { $0.id == adjustmentId }) else { return }
        adjustments[index].label = String(value.prefix(100))
    }

    func setAdjustmentKind(_ adjustmentId: String, isAddition: Bool) {
        guard let index = adjustments.firstIndex(where: { $0.id == adjustmentId }) else { return }
        adjustmentIsAddition[adjustmentId] = isAddition
        let amount = Int(adjustments[index].amountYen.magnitude)
        adjustments[index].amountYen = isAddition ? amount : -amount
    }

    func setAdjustmentAmount(_ adjustmentId: String, value: String) {
        guard let index = adjustments.firstIndex(where: { $0.id == adjustmentId }) else { return }
        let amount = value.isEmpty ? 0 : Int(value)
        guard let amount, amount >= 0, amount <= KMYen.maxSafe else { return }
        adjustments[index].amountYen = adjustmentIsAddition(for: adjustmentId) ? amount : -amount
    }

    func setAdjustmentTarget(_ adjustmentId: String, itemId: String?) {
        guard let index = adjustments.firstIndex(where: { $0.id == adjustmentId }) else { return }
        adjustments[index].targetItemId = itemId
    }

    func addAdjustment() -> String {
        let id = "receipt-adjustment:\(UUID().uuidString)"
        adjustments.append(.init(id: id, label: "値引き", amountYen: 0))
        adjustmentIsAddition[id] = false
        return id
    }

    func removeAdjustment(_ adjustmentId: String) {
        adjustments.removeAll { $0.id == adjustmentId }
        adjustmentIsAddition.removeValue(forKey: adjustmentId)
    }

    func taxAmountText(at index: Int) -> String {
        if taxAmountTexts.indices.contains(index) { return taxAmountTexts[index] }
        guard taxes.indices.contains(index) else { return "" }
        return String(taxes[index].taxAmountYen)
    }

    func setTaxAmount(at index: Int, value: String) {
        guard taxes.indices.contains(index) else { return }
        if taxAmountTexts.count != taxes.count {
            taxAmountTexts = taxes.map { String($0.taxAmountYen) }
        }
        taxAmountTexts[index] = value
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            taxes[index].taxAmountYen = 0
        } else if let parsed = try? KMEntryPresentation.parseAmountYen(trimmed, allowsZero: true) {
            taxes[index].taxAmountYen = parsed
        }
        syncCombinedTaxFromRates()
    }

    func setSingleTax(_ value: String) {
        tax = value
        guard taxes.count == 1 else { return }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            taxes[0].taxAmountYen = 0
            taxAmountTexts = [""]
        } else if let parsed = try? KMEntryPresentation.parseAmountYen(trimmed, allowsZero: true) {
            taxes[0].taxAmountYen = parsed
            taxAmountTexts = [value]
        } else {
            taxAmountTexts = [value]
        }
    }

    private func syncCombinedTaxFromRates() {
        guard !taxes.isEmpty else { return }
        if taxAmountTexts.count == taxes.count,
           taxAmountTexts.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            tax = ""
            return
        }
        if let sum = try? KMReceiptPresentation.totalTaxYen(taxes) {
            tax = String(sum)
        }
    }

    /// PWA local-ui.ts:saveImage — save the original before any AI read, then edit that receipt.
    func selectImage(_ data: Data, contentType: String) async {
        stopWaiting()
        guard let repositories else { error = "家計簿を読み込めません。アプリを開き直してください。"; return }
        if let current = receipt, current.registration.status != .pending || current.registration.actualTransactionId != nil {
            error = "登録済みのレシート画像は変更できません。"; return
        }
        do {
            let saved = try await repositories.receipts.saveReceiptImage(data: data, contentType: contentType,
                replacingReceiptId: receipt?.id, at: now)
            receipt = saved
            imageData = data; imageIsSaved = true
            await updatePreviewImage(for: data)
            applyValues(saved)
            // PWA replaces a pending receipt and opens a fresh editor for the new photo.
            categoryId = ""; taxes = []; taxAmountTexts = []; items = []; adjustments = []; adjustmentIsAddition = [:]
            manualCategoryItemOrder = []
            reviewed = []; status = nil; error = nil; blockedByUnclassifiedItems = false
            displayedDraft = draftSnapshot; draftSavedOnce = false
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func updatePreviewImage(for data: Data?) async {
        previewRevision = UUID()
        let token = previewRevision
        previewTask?.cancel()
        guard let data else {
            previewTask = nil
            isDecodingPreview = false
            previewImage = nil
            return
        }
        isDecodingPreview = true
        let task = Task.detached(priority: .userInitiated) {
            Self.decodePreviewCGImage(from: data)
        }
        previewTask = task
        let cgImage = await task.value
        // A newer call owns the state; otherwise always resolve the flag, even if this caller was cancelled.
        guard previewRevision == token else { return }
        isDecodingPreview = false
        previewImage = cgImage.map { UIImage(cgImage: $0) }
    }

    nonisolated private static func decodePreviewCGImage(from data: Data, maxPixelSize: Int = 1200) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    func review(_ warning: KMReceiptPresentation.Warning) async {
        let previous = reviewTask
        let task = Task { await previous?.value; await persistReview(warning) }
        reviewTask = task
        await task.value
    }

    private func persistReview(_ warning: KMReceiptPresentation.Warning) async {
        guard !reviewed.contains(warning.id), var receipt, let repositories else { return }
        do {
            try await ensureCurrent(receipt)
            var indexes = reviewed; indexes.append(warning.id)
            receipt.reviewedWarnings = indexes; receipt.updatedAt = now
            try await repositories.receipts.saveReceipt(receipt)
            guard let saved = try await repositories.receipts.receipt(id: receipt.id) else { throw KMDataError.notFound("レシートを再取得できませんでした。") }
            self.receipt = saved; reviewed = saved.reviewedWarnings ?? []
        } catch { self.error = error.localizedDescription }
    }

    func reviewField(_ field: KMReceiptExtraction.WarningField) async {
        for warning in warnings.filter({ $0.field == field }) { await review(warning) }
    }

    /// PWA local-ui.ts:scheduleDraft — debounce 350 ms; the latest edit wins.
    func scheduleDraftSave() {
        guard !loading, !saving, !didSave, let receipt, !receipt.id.isEmpty,
              draftSnapshot != displayedDraft || draftSavedOnce else { return }
        draftTask?.cancel()
        draftTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await self?.saveDraft()
        }
    }

    /// Writes the current form to the draft record. A deleted pending receipt is not recreated.
    func saveDraft() async {
        guard !saving else { return }
        await persistDraft()
    }

    private func persistDraft() async {
        guard let receipt, let repositories, !didSave else { return }
        do {
            try await repositories.receipts.saveReceiptDraft(draftSnapshot, receiptId: receipt.id, at: now)
            displayedDraft = draftSnapshot; draftSavedOnce = true
            // Same text as main; assigned only when it changes so repeated saves do not re-render the view.
            let savedMessage = "入力内容を端末に保存しました。"
            if status != savedMessage { status = savedMessage }
        } catch let failure as KMDataError {
            // PWA local-ui.ts:putIfRecordExists shows this exact message instead of recreating.
            if case .notFound = failure { status = "この確認待ちレシートは削除されています。画面を開き直してください。" }
            else { error = failure.localizedDescription }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func flushDraft() async {
        draftTask?.cancel(); draftTask = nil
        await saveDraft()
    }

    @discardableResult
    func startReading() -> Task<Void, Never>? {
        guard !isReading, !saving, !didSave else { return nil }
        guard imageIsSaved, let imageData, let image = receipt?.availableImage else {
            error = "先にレシートの写真を選んでください。手で入力して続けられます。"; return nil
        }
        // A saved photo (up to 10 MiB) is shrunk before it is sent, so its stored size no longer decides whether
        // it can be read; only the shrunk image must fit the 6 MiB upload limit.
        revision = UUID(); let token = revision
        phase = .reading; startedReading = Date(); error = nil; blockedByUnclassifiedItems = false; status = nil
        redactionPreview = nil
        KMContactDiagnosticRecorder.shared.recordAction(.receiptAIStarted, screen: .records)
        operation = Task {
            do {
                await saveDraft()
                try Task.checkCancellation()
                let sourceData = imageData
                let sourceType = image.contentType
                // Read the switch per photo; an unreadable setting keeps the check on.
                let maskingEnabled = (try? await repositories?.settings.settings())?.receiptMaskingEnabled ?? true
                let prepareUpload = self.prepareReceiptUpload
                let upload = try await Task.detached(priority: .userInitiated) {
                    try await prepareUpload(sourceData, sourceType, maskingEnabled)
                }.value
                try Task.checkCancellation()
                guard revision == token else { return }
                let client = try workerClient()
                let flow = UUID()
                let extraction = try await client.readReceipt(image: upload, flowID: flow)
                try KMReceiptPresentation.validateExtraction(extraction)
                guard revision == token, !Task.isCancelled, var receipt, let repositories else { return }
                try await ensureCurrent(receipt)
                guard revision == token, !Task.isCancelled else { return }
                receipt.extraction = extraction
                if extraction.documentKind == .receipt { receipt.confirmedValue = nil }
                receipt.itemCategories = nil
                receipt.aiFlowId = flow.uuidString; receipt.reviewedWarnings = []; receipt.updatedAt = now
                receipt.aiSuggestion = .init(source: .unclassified)
                try await repositories.receipts.saveReceipt(receipt)
                guard revision == token else { return }
                guard let saved = try await repositories.receipts.receipt(id: receipt.id) else { throw KMDataError.notFound("レシートを再取得できませんでした。") }
                self.receipt = saved; reviewed = []
                guard extraction.documentKind == .receipt else {
                    phase = .idle; status = "レシートとして読み取れませんでした。写真を確認するか、手で入力してください。"; return
                }
                applyValues(saved)
                displayedDraft = draftSnapshot
                phase = .categorizing
                let learning = KMReceiptPresentation.categoryLearning(
                    merchant: extraction.merchant, itemNames: extraction.items.map(\.name),
                    rules: try await repositories.categoryLearning.categoryRules(), categories: categories
                )
                guard revision == token, !Task.isCancelled, var learnedReceipt = self.receipt else { return }
                learnedReceipt.itemCategories = learning.itemCategoryIds
                learnedReceipt.aiSuggestion = .init(categoryId: extraction.items.isEmpty ? learning.categoryId : nil,
                    source: learning.appliedRules.isEmpty ? .unclassified : .learnedRule,
                    flowId: flow.uuidString, categoryRules: learning.appliedRules.isEmpty ? nil : learning.appliedRules)
                learnedReceipt.updatedAt = now
                try await repositories.receipts.saveReceipt(learnedReceipt)
                guard revision == token, !Task.isCancelled else { return }
                guard let savedWithLearning = try await repositories.receipts.receipt(id: learnedReceipt.id) else {
                    throw KMDataError.notFound("レシートを再取得できませんでした。")
                }
                self.receipt = savedWithLearning
                applyValues(savedWithLearning)
                displayedDraft = draftSnapshot
                if !learning.appliedRules.isEmpty { status = "いつもの分類を適用しました。" }

                // PWA only sends the first 30 items; an index beyond that cannot be in the request.
                let itemIndexes = learning.itemIndexesToClassify.filter { $0 < KMReceipt.maximumClassificationItems }
                let needsClassification = extraction.items.isEmpty
                    ? extraction.merchant != nil && learning.categoryId == nil
                    : !itemIndexes.isEmpty
                guard needsClassification else { phase = .idle; return }
                do {
                    let answers = try await client.classify(extraction: extraction, flowID: flow,
                        categories: categories.map { .init(id: $0.id, name: $0.name) },
                        itemIndexes: extraction.items.isEmpty ? nil : itemIndexes)
                    guard revision == token, !Task.isCancelled, var updated = self.receipt else { return }
                    try await ensureCurrent(updated)
                    guard revision == token, !Task.isCancelled else { return }
                    if extraction.items.isEmpty {
                        updated.aiSuggestion = .init(categoryId: answers.answers["category"]?.suggestedCategoryID,
                            source: .jev, model: answers.model, attemptedAt: now, flowId: flow.uuidString)
                    } else {
                        let categoriesByItem = extraction.items.indices.map { index in
                            learning.itemCategoryIds[index] ?? answers.answers["item_\(index)"]?.suggestedCategoryID
                        }
                        updated.itemCategories = categoriesByItem
                        updated.aiSuggestion = .init(categoryId: nil,
                            source: .jev, model: answers.model, attemptedAt: now, flowId: flow.uuidString,
                            categoryRules: learning.appliedRules.isEmpty ? nil : learning.appliedRules)
                    }
                    updated.updatedAt = now
                    try await repositories.receipts.saveReceipt(updated)
                    guard revision == token else { return }
                    guard let saved = try await repositories.receipts.receipt(id: updated.id) else { throw KMDataError.notFound("レシートを再取得できませんでした。") }
                    self.receipt = saved; applyValues(saved)
                    displayedDraft = draftSnapshot
                } catch {
                    guard revision == token else { return }
                    KMContactDiagnosticRecorder.shared.recordFailure(error, screen: .records)
                    self.error = "カテゴリを提案できませんでした。読み取った内容は編集できます。"
                }
                guard revision == token else { return }
                phase = .idle
            } catch {
                guard revision == token, !Task.isCancelled else { return }
                if let failure = error as? KMVisionRedactor.Failure {
                    phase = .idle
                    redactionPreview = failure.preview.map { RedactionPreview(data: $0) }
                    self.error = "隠した内容を確認できなかったため、写真の送信を止めました。写真を撮り直すか、手で入力してください。"
                    return
                }
                KMContactDiagnosticRecorder.shared.recordFailure(error, screen: .records)
                if let failure = error as? KMAPIError {
                    if failure == .nativeAuthenticationRequired || failure == .authenticationRequired {
                        // The PWA shows its bot check before the first guest AI
                        // request. Native replaces Turnstile with App Attest, so the
                        // same dialog explains the device check before creating the
                        // guest session.
                        phase = .idle
                        self.error = nil
                        needsGuestStart = true
                        return
                    }
                    let guest = await isGuestReading()
                    guard revision == token, !Task.isCancelled else { return }
                    failedAsGuest = guest
                    phase = .failed(failure)
                    self.error = KMReceiptPresentation.failureMessage(failure, isGuest: guest)
                } else {
                    phase = .idle
                    self.error = error.localizedDescription
                }
            }
        }
        return operation
    }

    /// Native equivalent of the PWA guest bot check: create the guest session
    /// behind the explanatory dialog, then retry the same saved photo. The
    /// dialog stays visible until the check finishes, like the Turnstile widget.
    /// Cancelling leaves the photo and does not start the reading.
    /// A failure never deletes the receipt image.
    func confirmGuestStart() async {
        guard !startingGuest else { return }
        startingGuest = true
        defer { startingGuest = false }
        do {
            let client = try workerClient()
            try await client.createNativeGuest()
            guard needsGuestStart else { return }
            needsGuestStart = false
            startReading()
        } catch let failure as KMAPIError {
            guard needsGuestStart else { return }
            needsGuestStart = false
            failedAsGuest = false
            phase = .failed(failure)
            error = KMReceiptPresentation.failureMessage(failure)
        } catch {
            guard needsGuestStart else { return }
            needsGuestStart = false
            phase = .idle
            self.error = "AI機能を準備できませんでした。家計簿の利用は続けられます。"
        }
    }

    private func isGuestReading() async -> Bool {
        (await api?.isGuest()) ?? false
    }

    /// PWA bot-check "やめる". The check runs in the background and its result is
    /// kept for the next attempt, but the reading only starts while the dialog
    /// is still open.
    func cancelGuestStart() {
        needsGuestStart = false
        status = KMNativeAuthPresentation.guestStartCancelled
    }

    private func workerClient() throws -> KMWorkerAPI {
        if let api { return api }
        let client = try KMSharedWorkerAPI.current()
        api = client
        return client
    }

    func stopWaiting() {
        let wasCategorizing = phase == .categorizing
        revision = UUID(); operation?.cancel(); operation = nil
        if isReading {
            status = wasCategorizing ? "読み取った内容を表示しました。カテゴリは自分で選べます。" : "読み取りを待たずに入力できます。読み取りが終わっても、入力した内容はそのままです。"
        }
        phase = .idle
    }

    private func ensureCurrent(_ receipt: KMReceipt) async throws {
        let expectedStatus: KMReceipt.RegistrationStatus = editing ? .applied : .pending
        guard let saved = try await repositories?.receipts.receipt(id: receipt.id),
              saved.updatedAt == receipt.updatedAt, saved.registration.status == expectedStatus else {
            throw KMDataError.invalidData("レシートが変更されています。記録一覧から開き直してください。")
        }
    }

    func save() async {
        guard canSave, !saving, !didSave, !isReading, let repositories else { return }
        // Set before the first await so concurrent taps cannot pass the guard while flushing the draft.
        saving = true; error = nil; blockedByUnclassifiedItems = false
        KMContactDiagnosticRecorder.shared.recordAction(.receiptSaveStarted, screen: .records)
        defer { saving = false }
        // Keep the latest edit before validation/registration; failed saves leave this draft for retry.
        draftTask?.cancel(); draftTask = nil
        await persistDraft()
        error = nil
        await reviewTask?.value
        do {
            let total = try KMEntryPresentation.parseAmountYen(amount, allowsZero: receipt?.image != nil)
            let purchasedDate = try KMDate(date)
            guard !merchant.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, merchant.utf16.count <= 200 else {
                throw KMDataError.invalidData("店名を200文字以内で入力してください。")
            }
            guard accounts.contains(where: { $0.id == accountId }) else { throw KMDataError.invalidData("支払元を選んでください。") }
            guard memo.utf16.count <= 2000 else { throw KMDataError.invalidData("メモは2000文字以内で入力してください。") }
            if !time.isEmpty, time.range(of: #"^([01]\d|2[0-3]):[0-5]\d$"#, options: .regularExpression) == nil {
                throw KMDataError.invalidData("時刻を確認してください。")
            }
            let resolvedTax = try KMReceiptPresentation.reconciledTaxesForSave(
                taxes: taxes, taxAmountTexts: taxAmountTexts, singleTaxText: tax
            )
            let taxYen = resolvedTax.taxAmountYen
            let confirmedTaxes = resolvedTax.taxes
            // The repository owns allocation validation and posting, including mixed-category splits.
            if !items.isEmpty {
                let unclassified = unclassifiedItemCount
                guard unclassified == 0 else {
                    blockedByUnclassifiedItems = true
                    throw KMDataError.invalidData("カテゴリが未選択の品目が\(unclassified)件あります。品目一覧でカテゴリを選択してください。")
                }
            }
            let fallback = categoryId.isEmpty ? items.compactMap(\.categoryId).first ?? "" : categoryId
            guard categories.contains(where: { $0.id == fallback }) else { throw KMDataError.invalidData("カテゴリを選択してください。") }
            let confirmed = KMConfirmedReceipt(merchant: merchant, purchasedDate: purchasedDate,
                purchasedTime: time.isEmpty ? nil : time, totalAmountYen: total, categoryId: fallback,
                accountId: accountId, excludedFromSpending: excluded, memo: memo.isEmpty ? nil : memo,
                taxAmountYen: taxYen, items: items, adjustments: adjustments, taxes: confirmedTaxes)
            if editing {
                guard let current = receipt else { throw KMDataError.invalidData("登録済みのレシートを確認できません。記録一覧を開き直してください。") }
                try await ensureCurrent(current)
                // PWA local-receipts.ts:edit rejects a stale updatedAt before touching the ledger.
                let saved = try await repositories.receipts.editReceipt(id: current.id, value: confirmed,
                    expectedUpdatedAt: current.updatedAt, at: now)
                receipt = saved
                await saveLearning(receiptId: saved.id, fallback: fallback, repositories: repositories,
                    successMessage: "変更は保存しましたが、カテゴリの学習を保存できませんでした。")
                didSave = true; status = "変更を保存しました。"
                return
            }
            var updated = receipt ?? KMReceipt(id: "receipt:\(UUID().uuidString)", createdAt: now, updatedAt: now,
                aiSuggestion: .init(source: .unclassified), registration: .init(status: .pending))
            if receipt != nil { try await ensureCurrent(updated) }
            updated.image?.retention = .untilRegistration
            updated.confirmedValue = confirmed
            updated.reviewedWarnings = reviewed; updated.updatedAt = now
            try await repositories.receipts.saveReceipt(updated)
            // Retain the pending snapshot if posting fails, so a retry never creates a second receipt.
            receipt = updated
            guard let pending = try await repositories.receipts.receipt(id: updated.id) else { throw KMDataError.notFound("レシートを再取得できませんでした。") }
            receipt = pending
            let result = try await repositories.receipts.postReceipt(id: updated.id, at: now)
            let registered = result.receipt
            if registered.image?.retention == .removed {
                imageData = nil
                imageIsSaved = false
                redactionPreview = nil
                await updatePreviewImage(for: nil)
            }
            guard let saved = try await repositories.receipts.receipt(id: updated.id), saved.registration.status == .applied else {
                throw KMDataError.invalidData("登録結果を確認できませんでした。記録一覧を確認してください。")
            }
            receipt = saved; status = "登録しました。"
            await saveLearning(receiptId: saved.id, fallback: fallback, repositories: repositories,
                successMessage: "レシートは登録しましたが、カテゴリの学習を保存できませんでした。")
            posting = result
            didSave = true
        } catch {
            KMContactDiagnosticRecorder.shared.recordFailure(error, screen: .records)
            self.error = error.localizedDescription
        }
    }

    private func saveLearning(receiptId: String, fallback: String, repositories: KMRepositories, successMessage: String) async {
        let availableCategoryIds = Set(categories.map(\.id))
        let observation = KMCategoryLearningService.observation(
            receiptId: receiptId, merchant: merchant, defaultCategoryId: fallback,
            items: items.map { (name: $0.name, categoryId: $0.categoryId) },
            availableCategoryIds: availableCategoryIds, confirmedAt: now
        )
        let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let manualItems = manualCategoryItemOrder.compactMap { id -> (name: String, categoryId: String?)? in
            guard let item = itemsByID[id] else { return nil }
            return (name: item.name, categoryId: item.categoryId)
        }
        guard observation != nil || !manualItems.isEmpty else { return }
        do {
            // Rules the user disabled or deleted must not be revived by a manual classification.
            var manualOverrides: [KMCategoryRuleOverride] = []
            if !manualItems.isEmpty {
                let existingRules = try await repositories.categoryLearning.categoryRules()
                manualOverrides = KMCategoryLearningService.manualItemOverrides(
                    items: manualItems,
                    availableCategoryIds: availableCategoryIds,
                    existingRules: existingRules
                )
            }
            if let observation {
                try await repositories.categoryLearning.saveCategoryObservation(observation)
            }
            for override in manualOverrides {
                try await repositories.categoryLearning.setCategoryRuleOverride(override)
            }
        } catch {
            // PWA local-ui.ts reports the same failure for both edit and register saves.
            KMContactDiagnosticRecorder.shared.recordFailure(error, screen: .records)
            self.error = "\(successMessage)\(error.localizedDescription)"
        }
    }
}
