import Foundation
import Observation

@MainActor @Observable final class KMReconciliationModel {
    private let noticeStore: KMReconciledImportNoticeStore
    var run: KMReconciliationRun?
    var statements: [KMStatementTransaction] = []
    var imports: [KMLocalRecord<KMStatementImport>] = []
    var receipts: [KMReceipt] = []
    var accounts: [KMAccount] = []
    var categories: [KMCategory] = []
    var transactions: [String: KMTransaction] = [:]
    var presentation = KMReconciliationPresentation()
    var attention: [KMStatementAttention] = []
    var isLoading = true
    var isBusy = false
    var errorMessage: String?
    var importFileError: String?
    var importAccountError: String?
    var importReconciliationFailed = false
    var message: String?
    var runFeedback: String?
    private(set) var importAwaitingReconciliation = false
    private(set) var unreconciledStatementCount = 0
    var hasPendingReconciliation: Bool { importAwaitingReconciliation || unreconciledStatementCount > 0 }
    var canRerun: Bool { run != nil || !imports.isEmpty || hasPendingReconciliation }
    // This acknowledgement intentionally lasts only for this screen. Repository has no persistence API.
    var acknowledgedAttention: Set<String> = []
    var categoryRules: [KMCategoryLearningRule] = []
    struct AccountLinkPrompt: Equatable {
        var importId: String
        var provider: KMStatementProvider
    }
    var accountLinkPrompt: AccountLinkPrompt?
    /// 「別の支出」「登録しない」を押した直後に出す、取り消しの案内。次の判断が成功するまで残す。
    /// 時間で消さない：消えた後は履歴の行からしか戻せず、見逃した人には取り消せないのと同じになるため。
    struct UndoNotice: Identifiable {
        let id = UUID()
        var message: String
        /// nil は取り消しが終わった知らせ。ボタンは出さない。
        var action: Action?
    }
    private(set) var undoNotice: UndoNotice?
    var dismissedLinkPromptImportIds: Set<String> = []
    private(set) var reconciledImportImpact: KMReconciledImportImpact?
    private(set) var isReconciledNoticeDismissed = false
    @ObservationIgnored private let started = ProcessInfo.processInfo.systemUptime

    init(noticeStore: KMReconciledImportNoticeStore = KMReconciledImportNoticeStore()) {
        self.noticeStore = noticeStore
    }

    var reconciledProtectionNoticeCopy: KMReconciledProtectionNoticeCopy? {
        guard let impact = reconciledImportImpact, !isReconciledNoticeDismissed else { return nil }
        return .reconciliation(affectedCount: impact.totalAffectedCount)
    }

    func dismissReconciledImportNotice() {
        guard let impact = reconciledImportImpact else { return }
        noticeStore.dismiss(profileId: impact.profileId)
        isReconciledNoticeDismissed = true
    }
    private func now(_ repositories: KMRepositories) -> Date {
        repositories.fixtureName == nil ? Date() : repositories.referenceDate.addingTimeInterval(ProcessInfo.processInfo.systemUptime - started)
    }

    var linkableAccounts: [KMAccount] {
        accounts.filter { !$0.closed && $0.accountType != .cash }
    }

    func canResolveAccount(for provider: KMStatementProvider, importId: String? = nil) -> Bool {
        if let importId,
           let importedId = imports.first(where: { $0.id == importId })?.value.accountId,
           accounts.contains(where: { !$0.closed && $0.id == importedId }) {
            return true
        }
        let open = linkableAccounts
        let mapped = open.filter { $0.statementProvider == provider }
        if !mapped.isEmpty { return true }
        let standardName = KMStatementDownload.label(provider)
        let named = open.filter { $0.name == standardName }
        return named.count == 1 && named[0].statementProvider == nil
    }

    func dismissAccountLinkPrompt() {
        guard let prompt = accountLinkPrompt else { return }
        dismissedLinkPromptImportIds.insert(prompt.importId)
        accountLinkPrompt = nil
    }

    func linkAccount(id accountId: String, repositories: KMRepositories?) async {
        guard let repositories, !isBusy, let prompt = accountLinkPrompt else { return }
        guard var account = linkableAccounts.first(where: { $0.id == accountId }) else { return }
        isBusy = true; errorMessage = nil
        defer { isBusy = false }
        account.statementProvider = prompt.provider
        do {
            try await repositories.accounts.saveAccount(account)
            try await reload(repositories)
            accountLinkPrompt = nil
            message = "「\(account.name)」を\(KMStatementDownload.label(prompt.provider))の支払元として紐付けました。"
        } catch {
            errorMessage = "支払元を保存できませんでした。\(error.localizedDescription)"
        }
    }

    func entryInitialValues(for statement: KMStatementTransaction, repositories: KMRepositories?) async -> KMEntryInitialValues {
        let importedAccount = statement.accountId ?? imports.first { $0.id == statement.importId }?.value.accountId
        let accountId: String?
        if let importedId = importedAccount, accounts.contains(where: { !$0.closed && $0.id == importedId }) {
            accountId = importedId
        } else {
            let open = accounts.filter { !$0.closed && $0.accountType != .cash }
            let mapped = open.filter { $0.statementProvider == statement.provider }
            if mapped.count == 1 {
                accountId = mapped[0].id
            } else if mapped.isEmpty {
                let standardName = KMStatementDownload.label(statement.provider)
                let named = open.filter { $0.name == standardName }
                if named.count == 1, var candidate = named.first, candidate.statementProvider == nil {
                    candidate.statementProvider = statement.provider
                    if let repositories {
                        do {
                            try await repositories.accounts.saveAccount(candidate)
                            if let index = accounts.firstIndex(where: { $0.id == candidate.id }) {
                                accounts[index] = candidate
                            }
                        } catch {
                            // Keep opening manual entry with the resolved account, but tell the user the link was not saved.
                            errorMessage = "支払元の紐付けを保存できませんでした。\(error.localizedDescription)"
                        }
                    }
                    accountId = candidate.id
                } else {
                    accountId = nil
                }
            } else {
                accountId = nil
            }
        }
        let categoryId = KMReconciliationPresentation.suggestedCategory(
            merchant: statement.merchant, rules: categoryRules, categories: categories)
        return KMEntryInitialValues(amountYen: statement.amountYen, payee: statement.merchant,
            date: statement.usedDate, accountId: accountId, categoryId: categoryId)
    }

    /// Accounts to pick from when registering the statement; empty or one account needs no choice.
    func registrationChoices(for statementId: String) -> [KMAccount] {
        guard let provider = statements.first(where: { $0.id == statementId })?.provider else { return [] }
        return KMReconciliationPresentation.registrationCandidates(provider: provider, accounts: accounts)
    }

    /// Accounts mapped to a statement provider for scoping CSV imports when a company has multiple cards.
    func importAccountChoices(for provider: KMStatementProvider) -> [KMAccount] {
        KMReconciliationPresentation.registrationCandidates(provider: provider, accounts: accounts)
    }

    enum Action {
        case confirm(statement: String, receipt: String)
        case reject(statement: String, receipt: String)
        case ignore(String)
        case register(statement: String, category: String?, destination: String?, excluded: Bool, account: String?)
        case suspect(String), clearSuspected(String), retry(KMReconciliationResolution), undo(String)
        /// 「別の支出」と「登録しない」の取り消し。ignore の取り消しは判断の id で指す。
        case undoReject(statement: String, receipt: String), undoIgnore(String)
    }

    var unregisteredReceipts: [KMReceipt] {
        receipts.filter(KMReconciliationBadgeCount.isUnregisteredReceipt)
    }

    var familyInboxCount: Int { presentation.pending.count + unregisteredReceipts.count }

    func deleteUnregisteredReceipt(_ receipt: KMReceipt, repositories: KMRepositories?) async {
        guard let repositories, !isBusy else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            // Recheck after the confirmation; a copy may have registered the receipt meanwhile.
            guard let current = try await repositories.receipts.receipt(id: receipt.id),
                  KMReconciliationBadgeCount.canDeleteUnregisteredReceipt(current) else {
                try await reload(repositories)
                errorMessage = "このレシートの状態が変わりました。もう一度確認してください。"
                return
            }
            try await repositories.receipts.deleteReceipt(id: current.id)
            try await reload(repositories)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func load(_ repositories: KMRepositories?) async {
        guard let repositories else {
            reconciledImportImpact = nil
            isReconciledNoticeDismissed = false
            errorMessage = "家計簿を読み込めません。アプリを開き直してください。"; isLoading = false; return
        }
        do { try await reload(repositories); errorMessage = nil }
        catch {
            await refreshReconciledImportImpact(repositories)
            errorMessage = Self.errorText(error)
        }
        isLoading = false
    }

    private func refreshReconciledImportImpact(_ repositories: KMRepositories) async {
        let impact = await repositories.backupStore?.detectReconciledImportImpact()
        reconciledImportImpact = impact
        if let impact {
            isReconciledNoticeDismissed = noticeStore.isDismissed(for: impact.profileId)
        } else {
            isReconciledNoticeDismissed = false
        }
    }
    private func reload(_ repositories: KMRepositories) async throws {
        let run = try await repositories.reconciliation.latestRun()
        let resolutions = try await repositories.reconciliation.resolutions()
        let suspected = try await repositories.reconciliation.suspectedStatements()
        let statements = try await repositories.statements.statementTransactions()
        let imports = try await repositories.statements.statementImports()
        let receipts = try await repositories.receipts.receipts()
        let accounts = try await repositories.accounts.accounts(includeClosed: true)
        let categories = try await repositories.categories.categories(includeHidden: false)
        let groups = try await repositories.categories.categoryGroups()
        let categoryRules = try await repositories.categoryLearning.categoryRules()
        // Load exactly the candidate IDs in one batch, not the recent-100-record window or N+1 reads.
        let receiptsById = Dictionary(receipts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var candidateTransactionIds: Set<String> = []
        for candidate in run?.candidates ?? [] {
            let id = receiptsById[candidate.receiptId]?.registration.actualTransactionId
                ?? (candidate.receiptId.hasPrefix("actual:") ? String(candidate.receiptId.dropFirst(7)) : nil)
            if let id { candidateTransactionIds.insert(id) }
        }
        let transactions = try await repositories.transactions.transactions(ids: candidateTransactionIds)
        let projection = KMReconciliationPresentation.make(run: run, resolutions: resolutions, suspected: suspected,
                                                          statements: statements, receipts: receipts, transactions: transactions)
        let attention = try KMReconciliationReview.attention(statements: statements,
            unresolvedIds: Set(projection.pending.map(\.id) + suspected.map(\.statementId)))
        let unreconciledCount = KMReconciliationPresentation.unreconciledStatementIds(
            statements: statements, run: run, resolutions: resolutions, suspected: suspected
        ).count
        self.run = run; self.statements = statements; self.imports = imports; self.receipts = receipts
        self.accounts = accounts; self.transactions = transactions
        self.categories = KMReconciliationPresentation.categoryChoices(categories, groups: groups)
        self.categoryRules = categoryRules
        self.presentation = projection; self.attention = attention
        self.unreconciledStatementCount = unreconciledCount
        if unreconciledCount == 0 {
            self.importAwaitingReconciliation = false
            self.importReconciliationFailed = false
        }
        if let prompt = accountLinkPrompt,
           linkableAccounts.isEmpty || canResolveAccount(for: prompt.provider, importId: prompt.importId) {
            accountLinkPrompt = nil
        }
        await refreshReconciledImportImpact(repositories)
    }

    func rerun(_ repositories: KMRepositories?) async {
        guard let repositories, !isBusy else { return }
        isBusy = true; errorMessage = nil
        defer { isBusy = false }
        do {
            let before = presentation.matched.count
            KMContactDiagnosticRecorder.shared.recordAction(.reconciliationRunStarted, screen: .reconciliation)
            _ = try await repositories.reconciliation.runReconciliation(id: UUID().uuidString, at: now(repositories))
            try await reload(repositories)
            runFeedback = KMReconciliationPresentation.runFeedback(before: before, after: presentation.matched.count)
            importAwaitingReconciliation = false
            importReconciliationFailed = false
        } catch {
            KMContactDiagnosticRecorder.shared.recordFailure(error, screen: .reconciliation)
            errorMessage = Self.errorText(error)
        }
    }
    func perform(_ action: Action, repositories: KMRepositories?) async {
        guard let repositories, !isBusy, let run else { return }
        isBusy = true; errorMessage = nil
        defer { isBusy = false }
        do {
            let repo = repositories.reconciliation, at = now(repositories)
            // 書き込みに成功したときだけ undoNotice を置き換える。失敗した取り消しの案内は残し、もう一度押せるようにする。
            var notice: UndoNotice?
            switch action {
            case let .confirm(statement, receipt):
                _ = try await repo.confirmSameExpense(runId: run.runId, statementId: statement, receiptId: receipt, at: at)
            case let .reject(statement, receipt):
                try await repo.rejectCandidate(runId: run.runId, statementId: statement, receiptId: receipt)
                notice = UndoNotice(message: "「別の支出」にしました。", action: .undoReject(statement: statement, receipt: receipt))
            case .ignore(let id):
                let decision = try await repo.ignoreStatement(runId: run.runId, statementId: id, at: at)
                notice = UndoNotice(message: "登録しないことにしました。", action: .undoIgnore(decision.id))
            case let .undoReject(statement, receipt):
                try await repo.undoRejectCandidate(statementId: statement, receiptId: receipt)
                notice = UndoNotice(message: "「別の支出」を取り消しました。候補をもう一度確認できます。", action: nil)
            case .undoIgnore(let id):
                try await repo.undoIgnoreStatement(id: id, at: at)
                notice = UndoNotice(message: "判断を取り消しました。確認に戻しました。", action: nil)
            case let .register(statement, category, destination, excluded, account):
                guard destination != nil || category?.isEmpty == false else { throw KMDataError.invalidData("カテゴリを選択してください。") }
                guard account != nil || registrationChoices(for: statement).count < 2 else { throw KMDataError.invalidData("支払元を選択してください。") }
                _ = try await repo.registerStatement(runId: run.runId, statementId: statement, categoryId: category,
                    destinationAccountId: destination, excludedFromSpending: excluded, sourceAccountId: account,
                    newAccountId: UUID().uuidString, at: at)
            case .suspect(let id): try await repo.setSuspected(statementId: id, markedAt: at)
            case .clearSuspected(let id): try await repo.setSuspected(statementId: id, markedAt: nil)
            case .retry(let resolution):
                if resolution.undoRequestedAt != nil { try await repo.undoSameExpense(id: resolution.id, at: at) }
                else { try await repo.retryResolution(id: resolution.id, at: at) }
            case .undo(let id): try await repo.undoSameExpense(id: id, at: at)
            }
            // 書き込みが済んだ時点で案内を置く。この後の再照合や読み直しが失敗しても、保存した判断は取り消せるようにする。
            undoNotice = notice
            // Decisions invalidate the prepared input; always rerun before offering another decision.
            KMContactDiagnosticRecorder.shared.recordAction(.reconciliationRunStarted, screen: .reconciliation)
            _ = try await repo.runReconciliation(id: UUID().uuidString, at: at)
            try await reload(repositories)
            runFeedback = nil
        } catch {
            KMContactDiagnosticRecorder.shared.recordFailure(error, screen: .reconciliation)
            let message = Self.errorText(error)
            // A write can succeed before the follow-up run fails. Read saved failures/decisions back.
            do { try await reload(repositories) }
            catch { errorMessage = message + " 照合情報の再取得にも失敗しました。もう一度読み込んでください。"; return }
            errorMessage = message
        }
    }
    @discardableResult
    func importCSV(_ data: Data, provider: KMStatementProvider, accountId: String? = nil, repositories: KMRepositories?) async -> Bool {
        guard !isBusy else { return false }
        importFileError = nil
        importAccountError = nil
        importReconciliationFailed = false
        guard let repositories else {
            errorMessage = "家計簿を読み込めません。アプリを開き直してください。"
            return false
        }
        let choices = importAccountChoices(for: provider)
        let scopedAccountId: String?
        if choices.count > 1 {
            guard let accountId, choices.contains(where: { $0.id == accountId }) else {
                importAccountError = "取り込むカード（支払元）を選択してください。"
                return false
            }
            scopedAccountId = accountId
        } else {
            scopedAccountId = accountId?.isEmpty == false ? accountId : nil
        }
        isBusy = true; errorMessage = nil
        defer { isBusy = false }
        var saved = false
        KMContactDiagnosticRecorder.shared.recordAction(.statementImportStarted, screen: .statements)
        do {
            let result = try await repositories.statements.importStatement(data: data, provider: provider, accountId: scopedAccountId, at: now(repositories))
            saved = true
            importAwaitingReconciliation = true
            // Including duplicate-only reimports. Import alone does not update the run.
            KMContactDiagnosticRecorder.shared.recordAction(.reconciliationRunStarted, screen: .reconciliation)
            _ = try await repositories.reconciliation.runReconciliation(id: UUID().uuidString, at: now(repositories))
            try await reload(repositories)
            if !dismissedLinkPromptImportIds.contains(result.id)
                && !linkableAccounts.isEmpty
                && !canResolveAccount(for: provider, importId: result.id) {
                accountLinkPrompt = AccountLinkPrompt(importId: result.id, provider: provider)
            } else {
                accountLinkPrompt = nil
            }
            message = KMReconciliationPresentation.importFeedback(result); runFeedback = nil
            importAwaitingReconciliation = false
            importReconciliationFailed = false
            return true
        } catch {
            KMContactDiagnosticRecorder.shared.recordFailure(error, screen: saved ? .reconciliation : .statements)
            if saved {
                importReconciliationFailed = true
                try? await reload(repositories)
                errorMessage = "明細は保存しましたが、照合結果を更新できませんでした。下の「もう一度照合する」から再試行してください。 " + Self.errorText(error)
            } else {
                let message = Self.errorText(error)
                importFileError = message
                errorMessage = message
            }
            return false
        }
    }
    static func errorText(_ error: Error) -> String {
        guard let error = error as? KMReconciliationError else { return error.localizedDescription }
        switch error.code {
        case "stale_run": return "照合の後に記録が変更されました。もう一度照合してから確認してください。"
        case "account_mapping_ambiguous": return "同じ明細サービスに複数の支払元が対応しています。設定を確認してください。"
        case "split_amount_adjustment_unsupported": return "分割された記録の金額差は反映できません。別の候補を選ぶか、明細を確認してください。"
        case "category_unavailable": return "カテゴリを選択し直してください。"
        case "destination_unavailable": return "振替先を選択し直してください。"
        case "account_unavailable": return "支払元を選択し直してください。"
        case "duplicate_external_id_conflict": return "同じ取引番号に異なる明細が見つかりました。"
        default: return "照合の判断を反映できませんでした。もう一度照合して、内容を確認してください。"
        }
    }
}
