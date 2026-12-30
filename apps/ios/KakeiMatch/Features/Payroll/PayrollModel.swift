import Foundation
import ImageIO
import Observation
import PhotosUI

@MainActor @Observable
final class KMPayrollModel {
    var employerName = ""
    var paymentDate = ""
    var netPay = ""
    var categoryId = ""
    var accountId = ""
    var payType: KMPayrollRecord.Confirmed.PayType = .salary
    var payPeriod = ""
    var grossPay = ""
    var deductions = Dictionary(uniqueKeysWithValues: KMPayrollPresentation.deductionFields.map { ($0.key, "") })
    var allowances: [KMPayrollDraftAllowance] = []
    var categories: [KMCategory] = []
    var accounts: [KMAccount] = []
    var imageData: Data?
    var comparing = false
    var manual = false
    var savedTransaction: KMTransaction?
    var showsForm: Bool { comparing || manual || hasPendingRecord || isDraftPreview }
    var canMask: Bool { !reading && !needsGuestStart && !comparing && !saving }

    func changeMasks(_ newMasks: [CGRect]) {
        guard canMask else { return }
        masks = newMasks
        firstMaskPoint = nil
        reviewed = false
        status = nil
    }

    func chooseAgain(manual: Bool = false) {
        guard !reading, !saving, !hasPendingRecord else { return }
        discardPhoto()
        self.manual = manual
        reviewed = false
        error = nil
        status = nil
    }
    var contentType = ""
    var masks: [CGRect] = []
    var firstMaskPoint: CGPoint?
    var reviewed = false
    var loading = true
    var reading = false
    var saving = false
    var saved = false
    var duplicateMessage: String?
    var error: String?
    var status: String?
    var extractionModel = "manual"
    var hasPendingRecord: Bool { pendingRecord != nil }
    #if DEBUG
    /// Screenshot fixture: render the read-but-not-confirmed form from the fixture's pending values.
    var isDraftPreview: Bool { ProcessInfo.processInfo.arguments.contains("-PayrollDraft") }
    var isPhotoOpeningPreview: Bool { ProcessInfo.processInfo.arguments.contains("-PayrollPhotoOpening") }
    #else
    var isDraftPreview: Bool { false }
    var isPhotoOpeningPreview: Bool { false }
    #endif
    /// PWA unchecks the confirmation box whenever a confirmed field changes.
    var reviewFingerprint: String {
        let deductionValues = KMPayrollPresentation.deductionFields.map { deductions[$0.key] ?? "" }.joined(separator: "\u{1F}")
        let allowanceValues = allowances.map { "\($0.name)\u{1F}\($0.amount)" }.joined(separator: "\u{1E}")
        return [employerName, paymentDate, netPay, categoryId, accountId, payType.rawValue, payPeriod, grossPay, deductionValues, allowanceValues]
            .joined(separator: "\u{1D}")
    }

    @ObservationIgnored private var repositories: KMRepositories?
    /// 読み込み直後のフォームの指紋。保存済みの確認待ち給与を開いたときの値を「手つかず」の基準にする。
    @ObservationIgnored private var loadedFingerprint: String?
    @ObservationIgnored private var pendingRecord: KMPayrollRecord?
    @ObservationIgnored private var api: KMWorkerAPI?
    @ObservationIgnored private var readTask: Task<Void, Never>?

    /// Decoded once, off the main thread, and at screen size. The old computed property decoded the full photo
    /// (up to 20 MiB) on the main thread every time the view body ran.
    private(set) var previewImage: UIImage?
    var hasPhoto: Bool { imageData != nil }
    private var photoGeneration = 0
    /// What the last AI reading flagged, kept after `pendingRecord` is cleared so the warning stays visible.
    private struct ReadWarnings { var mismatch: Bool; var uncertain: Bool }
    private var readWarnings: ReadWarnings?
    private var extractionPromptVersion = "payroll-v1"

    var hasPayrollWarnings: Bool { warningText != nil }
    var warningText: String? {
        let mismatch: Bool, uncertain: Bool
        if let record = pendingRecord {
            mismatch = KMPayrollPresentation.mismatch(record.confirmed); uncertain = !record.confirmed.warnings.isEmpty
        } else if let readWarnings {
            mismatch = readWarnings.mismatch; uncertain = readWarnings.uncertain
        } else { return nil }
        if mismatch { return "△ 総支給額・控除合計・手取りが一致しません。印字された値を確認してください。" }
        if uncertain { return "△ 読み取りに不確かな項目があります。各項目を確認してください。" }
        return nil
    }

    /// 登録せずに画面を離れると失われる入力があるか。給与は写真の選択・AI読み取り・多数の項目入力が重く、
    /// 家計入力フォームと違って選択だけの変更も数えて、手つかず（読み込み直後と同じ）以外はすべて確認する。
    var hasUnsavedInput: Bool {
        guard !saved else { return false }
        if hasPhoto || reading || needsGuestStart { return true }
        guard let loadedFingerprint else { return false }
        return reviewFingerprint != loadedFingerprint
    }

    func load(_ repositories: KMRepositories?) async {
        guard loading else { return }
        self.repositories = repositories
        guard let repositories else {
            error = "家計簿を読み込めません。アプリを開き直してください。"
            loadedFingerprint = reviewFingerprint
            loading = false
            return
        }
        do {
            let allCategories = try await repositories.categories.categories(includeHidden: false)
            categories = allCategories.filter(\.isIncome)
            accounts = try await repositories.accounts.accounts(asOf: KMDate(instant: repositories.currentDate), includeClosed: false)
                .filter { $0.accountType == .bank }
            let records = try await repositories.payroll.payrollRecords()
            #if DEBUG
            if repositories.fixtureName != nil, isPhotoOpeningPreview {
                // Keep imageData non-nil without decoding previewImage because thumbnail decoding finishes too fast to capture in UI tests.
                imageData = Data([0xFF])
                contentType = "image/jpeg"
                previewImage = nil
            } else if let pending = records.first(where: { $0.status == .pending }) {
                // Screenshot fixture: show the read-but-not-confirmed form that the PWA reference
                // screenshot captures instead of the retry state.
                if isDraftPreview {
                    populate(pending.confirmed, model: pending.extractionModel)
                    reviewed = true
                    status = "写真から読み取りました。内容を確認してください。"
                } else {
                    populate(pending)
                }
            }
            #else
            if let pending = records.first(where: { $0.status == .pending }) {
                populate(pending)
            }
            #endif
            if categoryId.isEmpty { categoryId = categories.first(where: { $0.name == "給与" })?.id ?? "" }
            if accountId.isEmpty, accounts.count == 1 { accountId = accounts[0].id }
            if paymentDate.isEmpty { paymentDate = KMDate(instant: repositories.currentDate).rawValue }
        } catch {
            self.error = "給与明細を読み込めませんでした。\(error.localizedDescription)"
        }
        loadedFingerprint = reviewFingerprint
        loading = false
    }

    func selectImage(_ data: Data, contentType: String) {
        guard !reading, !saving, !hasPendingRecord else { return }
        manual = false
        comparing = false
        imageData = data
        self.contentType = contentType
        masks = []
        firstMaskPoint = nil
        reviewed = false
        error = nil
        status = nil
        readWarnings = nil
        previewImage = nil
        photoGeneration += 1
        let generation = photoGeneration
        Task {
            let image = await Self.thumbnail(of: data)
            guard generation == photoGeneration, imageData != nil else { return }
            if let image { previewImage = image }
            else {
                // A photo that cannot be shown cannot be masked, so it is not kept.
                imageData = nil
                error = "写真を開けませんでした。もう一度選んでください。"
            }
        }
    }

    /// Same transform as `KMMaskedPayrollImage.prepare`, so the normalized mask rectangles line up with what is sent.
    @concurrent
    private static func thumbnail(of data: Data) async -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1800,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    func addMaskPoint(_ point: CGPoint) {
        guard canMask else { return }
        reviewed = false
        guard firstMaskPoint == nil else {
            let first = firstMaskPoint!
            masks.append(CGRect(x: min(first.x, point.x), y: min(first.y, point.y),
                                width: abs(first.x - point.x), height: abs(first.y - point.y)))
            firstMaskPoint = nil
            status = "範囲を隠しました。ほかにも隠す場合は左上をタップしてください。"
            return
        }
        firstMaskPoint = point
        status = "隠す範囲の右下をタップしてください。"
    }

    init(api: KMWorkerAPI? = nil) { self.api = api }

    /// The first AI use needs a guest session. The already masked photo is held in memory only while that
    /// dialog is open (docs/LOCAL_PAYROLL.md: nothing is stored) and is dropped on cancel, failure or leaving the screen.
    private(set) var needsGuestStart = false
    @ObservationIgnored private var heldMasked: KMMaskedPayrollImage?
    @ObservationIgnored private var startingGuest = false

    private static let retryNote = "送信用の写真は破棄しました。元の写真と隠した所はこの画面に残っています。"

    @discardableResult
    func readImage() -> Task<Void, Never>? {
        guard canMask, let imageData else { return nil }
        guard reviewed, firstMaskPoint == nil else {
            error = "隠す範囲を確定し、個人情報を隠したことを確認してください。"
            return nil
        }
        reading = true
        error = nil
        status = "読み取り中です。"
        let source = imageData
        let sourceType = contentType
        let rectangles = masks
        readTask = Task {
            do {
                // Decoding and redrawing a photo of up to 20 MiB must not run on the main thread.
                let masked = try await Task.detached(priority: .userInitiated) {
                    try KMMaskedPayrollImage.prepare(data: source, contentType: sourceType, masks: rectangles, maskingConfirmed: true)
                }.value
                guard !Task.isCancelled else { reading = false; return }
                await send(masked)
            } catch {
                reading = false
                guard !Task.isCancelled else { return }
                self.error = "写真を読み込めませんでした。写真と隠した所は残っています。"
                status = nil
            }
        }
        return readTask
    }

    private func discardPhoto() {
        comparing = false
        imageData = nil; previewImage = nil; masks = []; firstMaskPoint = nil
        photoGeneration += 1
    }

    private func send(_ masked: KMMaskedPayrollImage) async {
        defer { reading = false }
        do {
            let client = try workerClient()
            let result = try await client.readPayroll(image: masked, flowID: UUID())
            guard !Task.isCancelled else { return }
            guard result.extraction.documentKind == .paySlip else { throw KMAPIError.invalidResponse }
            populate(result.extraction, model: result.model, promptVersion: result.promptVersion)
            pendingRecord = nil
            comparing = true
            reviewed = false
        } catch let failure as KMAPIError where KMAIFailureMessage.needsGuestStart(failure) {
            guard !Task.isCancelled else { return }
            heldMasked = masked
            needsGuestStart = true
            status = nil
        } catch let failure as KMAPIError {
            guard !Task.isCancelled else { return }
            let guest = await api?.isGuest() ?? false
            error = "\(KMAIFailureMessage.message(failure, isGuest: guest)) \(Self.retryNote)"
            status = nil
        } catch {
            guard !Task.isCancelled else { return }
            self.error = "給与明細を読み取れませんでした。\(Self.retryNote)"
            status = nil
        }
    }

    /// Creates the guest session behind the dialog, then sends the held photo.
    func confirmGuestStart() async {
        guard !startingGuest, needsGuestStart, let masked = heldMasked else { return }
        startingGuest = true
        defer { startingGuest = false }
        do {
            try await workerClient().createNativeGuest()
            guard needsGuestStart else { return }
            needsGuestStart = false; heldMasked = nil
            reading = true
            status = "読み取り中です。"
            // Closing KMGuestStartDialog cancels its `.task`, so run the AI read in a screen-owned task
            // (`readTask`) that survives dialog dismissal and is still cancelled by `cancel()` on disappear.
            let task = Task { await self.send(masked) }
            readTask = task
            await task.value
        } catch let failure as KMAPIError {
            guard needsGuestStart else { return }
            needsGuestStart = false; heldMasked = nil
            error = "\(KMAIFailureMessage.message(failure)) \(Self.retryNote)"
            status = nil
        } catch {
            guard needsGuestStart else { return }
            needsGuestStart = false; heldMasked = nil
            self.error = "AI機能を準備できませんでした。家計簿の利用は続けられます。\(Self.retryNote)"
            status = nil
        }
    }

    func cancelGuestStart() {
        needsGuestStart = false; heldMasked = nil
        discardPhoto()
        reviewed = false
        status = "写真を破棄しました。"
    }

    private func workerClient() throws -> KMWorkerAPI {
        if let api { return api }
        let client = try KMSharedWorkerAPI.current()
        api = client
        return client
    }

    func save(allowDuplicate: Bool = false) async {
        guard !saving, !saved, let repositories else { return }
        error = nil
        duplicateMessage = nil
        let confirmed: KMPayrollRecord.Confirmed
        do {
            confirmed = try KMPayrollPresentation.validate(employer: employerName, paymentDate: paymentDate,
                netPay: netPay, grossPay: grossPay, period: payPeriod, payType: payType,
                deductions: deductions, allowances: allowances)
        } catch {
            // Each validation failure has its own fixed sentence; show it instead of one line for all of them.
            self.error = (error as? KMDataError)?.errorDescription ?? "勤務先・支給日・整数の手取り額を確認してください。個人識別情報は入力できません。"
            return
        }
        guard reviewed else { error = "勤務先・支給日・手取りと内訳を確認してください。"; return }
        guard categories.contains(where: { $0.id == categoryId }), accounts.contains(where: { $0.id == accountId }) else {
            error = "銀行口座・収入カテゴリを選んでください。"
            return
        }

        // Set before the first await so concurrent taps cannot pass the guard during duplicate checks.
        saving = true
        defer { saving = false }

        let id = pendingRecord?.id ?? UUID().uuidString.lowercased()
        if pendingRecord == nil && !allowDuplicate {
            do {
                if try await hasDuplicate(confirmed, ownID: id, repositories: repositories) {
                    duplicateMessage = "△ この給与はすでに登録されている可能性があります。同じ月の給与・定期給与を確認してください。"
                    return
                }
            } catch { self.error = "処理できませんでした。入力を確認して、もう一度お試しください。"; return }
        }
        let timestamp = repositories.currentDate
        let previousPending = pendingRecord
        let record = previousPending ?? KMPayrollRecord(id: id, actualTransactionId: nil, status: .pending, confirmed: confirmed,
            categoryId: categoryId, accountId: accountId, extractionModel: extractionModel,
            promptVersion: extractionPromptVersion, createdAt: timestamp, updatedAt: timestamp)
        let input = KMManualTransactionInput(kind: .income, amountYen: record.confirmed.netPayYen,
            date: record.confirmed.paymentDate, payeeName: record.confirmed.employerName,
            categoryId: record.categoryId, accountId: record.accountId, memo: nil,
            importedId: "kakeimatch:payroll:\(id)")
        pendingRecord = record
        do {
            let applied = try await repositories.payroll.registerPayrollRecord(record, income: input)
            guard let readback = try await repositories.payroll.payrollRecords().first(where: { $0.id == applied.id }),
                  readback == applied,
                  let transactionID = applied.actualTransactionId,
                  let transaction = try await repositories.transactions.transaction(id: transactionID),
                  transaction.amountYen == confirmed.netPayYen, transaction.kind == .income,
                  transaction.importedId == input.importedId else {
                throw KMDataError.invalidData("給与の登録結果を読み戻せませんでした。")
            }
            pendingRecord = applied
            savedTransaction = previousPending == nil ? transaction : nil
            discardPhoto()
            saved = true
            status = "登録しました。"
        } catch {
            do {
                let persisted = try await repositories.payroll.payrollRecords().first(where: { $0.id == record.id })
                if let persisted, persisted.status == .applied { pendingRecord = persisted }
                else { pendingRecord = previousPending }
                self.error = previousPending == nil && persisted == nil
                    ? "登録できませんでした。銀行口座・収入カテゴリと重複の確認を見直してください。"
                    : "登録を完了できませんでした。内容を保持しています。「登録結果を確認する」で再試行してください。"
            } catch {
                pendingRecord = record
                self.error = "登録状態を確認できません。内容を保持しています。再試行してください。"
            }
        }
    }

    func cancel() {
        readTask?.cancel()
        readTask = nil
        needsGuestStart = false; heldMasked = nil; reading = false
        discardPhoto()
    }

    private func hasDuplicate(_ value: KMPayrollRecord.Confirmed, ownID: String, repositories: KMRepositories) async throws -> Bool {
        let month = value.paymentDate.yearMonth
        let transactions = try await repositories.transactions.transactions(matching: KMTransactionQuery(
            kind: .income, startDate: month.firstDay, endDate: month.lastDay, limit: nil))
        let name = normalized(value.employerName)
        if transactions.contains(where: { normalized($0.payeeName ?? "") == name && $0.importedId != "kakeimatch:payroll:\(ownID)" }) { return true }
        let schedules = try await repositories.recurring.recurringTransactions()
        if schedules.contains(where: { $0.kind == .income && !$0.completed && normalized($0.name) == name && $0.startDate.yearMonth <= month }) { return true }
        return try await repositories.payroll.payrollRecords().contains {
            $0.id != ownID && $0.status == .pending && $0.confirmed.paymentDate.yearMonth == month && normalized($0.confirmed.employerName) == name
        }
    }

    private func normalized(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace && $0 != "・" }
    }

    private func populate(_ record: KMPayrollRecord) {
        populate(record.confirmed, model: record.extractionModel)
        categoryId = record.categoryId
        accountId = record.accountId
        reviewed = true
        pendingRecord = record
    }

    /// Unreadable values stay blank (docs/LOCAL_PAYROLL.md): no payment date from today and no net pay of 0.
    private func populate(_ value: KMPayrollResponse.Extraction, model: String, promptVersion: String) {
        employerName = value.employerName ?? ""
        paymentDate = value.paymentDate?.rawValue ?? ""
        netPay = value.netPayYen.map(String.init) ?? ""
        grossPay = value.grossPayYen.map(String.init) ?? ""
        payPeriod = value.payPeriod ?? ""
        payType = value.payType
        deductions = ["incomeTaxYen": value.deductions.incomeTaxYen, "residentTaxYen": value.deductions.residentTaxYen,
            "healthInsuranceYen": value.deductions.healthInsuranceYen, "pensionYen": value.deductions.pensionYen,
            "employmentInsuranceYen": value.deductions.employmentInsuranceYen, "otherYen": value.deductions.otherYen,
            "totalYen": value.deductions.totalYen].mapValues { $0.map(String.init) ?? "" }
        allowances = value.allowances.map { .init(name: $0.name, amount: $0.amountYen.map(String.init) ?? "") }
        extractionModel = model
        extractionPromptVersion = promptVersion
        let mismatch = KMPayrollPresentation.mismatch(gross: value.grossPayYen, deductionTotal: value.deductions.totalYen, net: value.netPayYen)
        readWarnings = .init(mismatch: mismatch, uncertain: !value.warnings.isEmpty)
        status = warningText ?? "写真から読み取りました。内容を確認してください。"
    }

    private func populate(_ value: KMPayrollRecord.Confirmed, model: String) {
        employerName = value.employerName
        paymentDate = value.paymentDate.rawValue
        netPay = String(value.netPayYen)
        grossPay = value.grossPayYen.map(String.init) ?? ""
        payPeriod = value.payPeriod ?? ""
        payType = value.payType
        deductions = ["incomeTaxYen": value.deductions.incomeTaxYen, "residentTaxYen": value.deductions.residentTaxYen,
            "healthInsuranceYen": value.deductions.healthInsuranceYen, "pensionYen": value.deductions.pensionYen,
            "employmentInsuranceYen": value.deductions.employmentInsuranceYen, "otherYen": value.deductions.otherYen,
            "totalYen": value.deductions.totalYen].mapValues { $0.map(String.init) ?? "" }
        allowances = value.allowances.map { .init(name: $0.name, amount: $0.amountYen.map(String.init) ?? "") }
        extractionModel = model
    }
}
