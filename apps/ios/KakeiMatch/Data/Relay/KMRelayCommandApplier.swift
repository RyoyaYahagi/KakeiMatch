import Foundation

/// 全7書込操作を KakeiMatch リポジトリへ適用するサービス（K2〜K8, K追加1〜2, C-3, C-12 準拠）
@MainActor
final class KMRelayCommandApplier {
    static let cliImportedIdPrefix = "kakeimatch:cli:"

    private let repositories: KMRepositories
    private let idempotencyStore: KMRelayIdempotencyStore
    private let trashService: KMRelayTrashRetentionService
    private let pendingEnvelopes: [KMRelayCommandEnvelope]

    init(
        repositories: KMRepositories,
        idempotencyStore: KMRelayIdempotencyStore = .shared,
        trashService: KMRelayTrashRetentionService = .shared,
        pendingEnvelopes: [KMRelayCommandEnvelope] = []
    ) {
        self.repositories = repositories
        self.idempotencyStore = idempotencyStore
        self.trashService = trashService
        self.pendingEnvelopes = pendingEnvelopes
    }

    func apply(_ envelope: KMRelayCommandEnvelope, now: Date = Date()) async -> KMRelayCommandResult {
        let processedAt = Self.formatISO8601(now)

        // 1. 冪等キー検証 & 専用冪等性ストア照会（C-12: 取引削除後も重複防止）
        let idempotencyKey = envelope.idempotencyKey
        if let key = idempotencyKey {
            guard Self.isValidIdempotencyKey(key) else {
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .INVALID_ARGUMENT,
                    message: "idempotencyKey は1〜128文字の空白を含まない ASCII 印字可能文字列で指定してください。"
                )
            }
            let payloadHash = envelope.canonicalPayloadHash()
            switch idempotencyStore.lookup(key: key, payloadHash: payloadHash) {
            case .replay(let cached):
                return cached
            case .conflict:
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .IDEMPOTENCY_CONFLICT,
                    message: "同一の idempotencyKey で異なる内容のコマンドが送信されました。"
                )
            case .notFound:
                break
            }
        }

        // 2. コマンド種別ディスパッチ
        guard let capability = envelope.capability, capability.kind == .write else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .UNSUPPORTED_COMMAND,
                message: "未対応の書き込みコマンドです（\(envelope.type)）。"
            )
        }

        let result: KMRelayCommandResult
        switch capability {
        case .transactionAdd:
            result = await applyTransactionAdd(envelope, now: now, processedAt: processedAt)
        case .transactionUpdate:
            result = await applyTransactionUpdate(envelope, now: now, processedAt: processedAt)
        case .transactionDelete:
            result = await applyTransactionDelete(envelope, now: now, processedAt: processedAt)
        case .categoryAdd:
            result = await applyCategoryAdd(envelope, now: now, processedAt: processedAt)
        case .categoryRename:
            result = await applyCategoryRename(envelope, now: now, processedAt: processedAt)
        case .accountAdd:
            result = await applyAccountAdd(envelope, now: now, processedAt: processedAt)
        case .budgetSet:
            result = await applyBudgetSet(envelope, now: now, processedAt: processedAt)
        default:
            result = errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .UNSUPPORTED_COMMAND,
                message: "未対応のコマンドです（\(envelope.type)）。"
            )
        }

        // 3. 確定結果を専用冪等性ストアへ記録（C-12）
        if let key = idempotencyKey, result.status == .applied {
            idempotencyStore.record(
                key: key,
                payloadHash: envelope.canonicalPayloadHash(),
                result: result,
                at: now
            )
        }

        return result
    }

    // MARK: - 4.1 transaction.add

    private func applyTransactionAdd(
        _ envelope: KMRelayCommandEnvelope,
        now: Date,
        processedAt: String
    ) async -> KMRelayCommandResult {
        if let base = envelope.baseUpdatedAt, !base.isEmpty {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "transaction.add では baseUpdatedAt を null にしてください。"
            )
        }

        let p = envelope.payload
        // K追加1: type キーを正とする
        guard let rawType = p["type"]?.stringValue,
              let kind = KMTransactionKind(rawValue: rawType)
        else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "type は expense / income / transfer のいずれかを指定してください。"
            )
        }

        guard let rawDate = p["date"]?.stringValue,
              let date = try? KMDate(rawDate)
        else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "date は yyyy-MM-dd 形式の実在日を指定してください。"
            )
        }

        // K2: 正の整数円のみ許可（0 円・負数・小数禁止）
        guard let amountYen = p["amountYen"]?.intValue,
              amountYen >= 1,
              (try? KMYen.checked(amountYen)) != nil
        else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "amountYen は 1 以上の安全な整数円で指定してください。"
            )
        }

        guard let accountId = p["accountId"]?.stringValue, !accountId.isEmpty else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "accountId を指定してください。"
            )
        }

        // K6: excludedFromSpending 制約
        let excludedFromSpending: Bool
        if let rawExcluded = p["excludedFromSpending"], !rawExcluded.isNull {
            guard let boolVal = rawExcluded.boolValue else {
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .INVALID_ARGUMENT,
                    message: "excludedFromSpending は真偽値で指定してください。"
                )
            }
            excludedFromSpending = boolVal
        } else {
            excludedFromSpending = false
        }
        if excludedFromSpending && (kind == .income || kind == .transfer) {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "income または transfer では excludedFromSpending に true を指定できません。"
            )
        }

        // K5: payeeName / memo（nil をそのまま許容、上限検証あり）
        let payeeName: String?
        switch parseOptionalString(p["payeeName"], maxUTF16: 200, fieldName: "payeeName") {
        case .success(let value): payeeName = value
        case .failure(let msg):
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: msg)
        }

        let memo: String?
        switch parseOptionalString(p["memo"], maxUTF16: 2000, fieldName: "memo") {
        case .success(let value): memo = value
        case .failure(let msg):
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: msg)
        }

        // transferAccountId 検証
        let transferAccountId: String?
        if kind == .transfer {
            guard let destId = p["transferAccountId"]?.stringValue, !destId.isEmpty else {
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .INVALID_ARGUMENT,
                    message: "振替（transfer）では transferAccountId が必須です。"
                )
            }
            guard destId != accountId else {
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .INVALID_ARGUMENT,
                    message: "振替元口座と振替先口座には異なる口座を指定してください。"
                )
            }
            transferAccountId = destId
        } else {
            if let rawDest = p["transferAccountId"], !rawDest.isNull {
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .INVALID_ARGUMENT,
                    message: "transfer 以外では transferAccountId を指定できません。"
                )
            }
            transferAccountId = nil
        }

        // categoryId 検証（K5: nil 許容）
        let categoryId: String?
        if let rawCat = p["categoryId"], !rawCat.isNull {
            guard let catStr = rawCat.stringValue, !catStr.isEmpty else {
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .INVALID_ARGUMENT,
                    message: "categoryId の形式が不正です。"
                )
            }
            if kind == .transfer {
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .INVALID_ARGUMENT,
                    message: "transfer では categoryId を指定できません。"
                )
            }
            categoryId = catStr
        } else {
            categoryId = nil
        }

        // マスタ・既存取引読込
        let accounts: [KMAccount]
        let categories: [KMCategory]
        let existingTransactions: [KMTransaction]
        let existingPayees: [KMPayee]
        do {
            accounts = try await repositories.accounts.accounts(includeClosed: true)
            categories = try await repositories.categories.categories(includeHidden: true)
            existingTransactions = try await repositories.transactions.transactions(
                matching: KMTransactionQuery(limit: nil, includeIncomingTransfers: true)
            )
            existingPayees = try await repositories.payees.payees()
        } catch {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INTERNAL_ERROR,
                message: "ローカルデータの読込に失敗しました: \(error.localizedDescription)"
            )
        }

        // 口座存在確認（NOT_FOUND）& 閉鎖口座チェック（K追加2: CONFLICT）
        guard let sourceAccount = accounts.first(where: { $0.id == accountId }) else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .NOT_FOUND,
                message: "指定された口座（\(accountId)）が見つかりません。"
            )
        }
        if sourceAccount.closed {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .CONFLICT,
                message: "閉鎖済み口座（\(sourceAccount.name)）には取引を追加できません。"
            )
        }

        var destinationAccount: KMAccount?
        if let transferAccountId {
            guard let dest = accounts.first(where: { $0.id == transferAccountId }) else {
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .NOT_FOUND,
                    message: "指定された振替先口座（\(transferAccountId)）が見つかりません。"
                )
            }
            if dest.closed {
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .CONFLICT,
                    message: "閉鎖済みの振替先口座（\(dest.name)）には振替できません。"
                )
            }
            destinationAccount = dest
        }

        // 親カテゴリ存在確認
        let categoryById = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })
        if let categoryId, categoryById[categoryId] == nil {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .NOT_FOUND,
                message: "指定されたカテゴリ（\(categoryId)）が見つかりません。"
            )
        }

        // K4: splits[] 5ルール検証
        let validatedSplits: [KMTransactionSplit]?
        switch validateSplits(
            rawValue: p["splits"],
            kind: kind,
            parentAmountYen: amountYen,
            parentCategoryId: categoryId,
            categoryById: categoryById
        ) {
        case .success(let splits):
            validatedSplits = splits
        case .failure(let err):
            return errorResult(envelope: envelope, processedAt: processedAt, code: err.code, message: err.message)
        }

        // K8: importedId 重複ガード（専用ストア外で既に存在する場合）
        let baseImportedId = envelope.idempotencyKey.map { "\(Self.cliImportedIdPrefix)\($0)" }
        if let baseImportedId {
            let candidateIds = kind == .transfer
                ? ["\(baseImportedId):out", "\(baseImportedId):in"]
                : [baseImportedId]
            if existingTransactions.contains(where: { row in
                guard let imp = row.importedId else { return false }
                return candidateIds.contains(imp)
            }) {
                return errorResult(
                    envelope: envelope,
                    processedAt: processedAt,
                    code: .IDEMPOTENCY_CONFLICT,
                    message: "同じ冪等キーに紐づく取引がすでに登録されています。"
                )
            }
        }

        // K7: 重複疑い警告（適用は止めない）
        var warnings: [KMRelayWarningObject] = []
        if let dup = KMRelayDiffBuilder.detectDuplicateWarning(
            type: kind.rawValue,
            date: date.rawValue,
            amountYen: amountYen,
            accountId: accountId,
            payeeName: payeeName,
            excludingCommandId: envelope.commandId,
            transactions: existingTransactions,
            pendingEnvelopes: pendingEnvelopes
        ) {
            warnings.append(dup)
        }

        // 保存行構築
        let rowsToSave: [KMTransaction]
        var payeesToCommit: [KMPayee] = []

        if kind == .transfer, let dest = destinationAccount {
            // K3: 振替2行展開＋相互 transferId＋振替用 KMPayee＋<key>:out / <key>:in
            let outgoingId = UUID().uuidString
            let incomingId = UUID().uuidString

            let destPayee = existingPayees.first { $0.transferAccountId == dest.id }
                ?? KMPayee(id: UUID().uuidString, name: dest.name, transferAccountId: dest.id)
            let srcPayee = existingPayees.first { $0.transferAccountId == sourceAccount.id }
                ?? KMPayee(id: UUID().uuidString, name: sourceAccount.name, transferAccountId: sourceAccount.id)
            payeesToCommit = [destPayee, srcPayee]

            let outgoing = KMTransaction(
                id: outgoingId,
                date: date,
                amountYen: -amountYen,
                kind: .transfer,
                payeeName: destPayee.name,
                categoryName: nil,
                accountId: sourceAccount.id,
                cleared: false,
                excludedFromSpending: false,
                categoryId: nil,
                memo: memo,
                importedId: baseImportedId.map { "\($0):out" },
                isSplit: nil,
                transferAccountId: dest.id,
                transferId: incomingId,
                splits: nil,
                reconciled: nil,
                payeeId: destPayee.id,
                updatedAt: now
            )
            let incoming = KMTransaction(
                id: incomingId,
                date: date,
                amountYen: amountYen,
                kind: .transfer,
                payeeName: srcPayee.name,
                categoryName: nil,
                accountId: dest.id,
                cleared: false,
                excludedFromSpending: false,
                categoryId: nil,
                memo: memo,
                importedId: baseImportedId.map { "\($0):in" },
                isSplit: nil,
                transferAccountId: sourceAccount.id,
                transferId: outgoingId,
                splits: nil,
                reconciled: nil,
                payeeId: srcPayee.id,
                updatedAt: now
            )
            rowsToSave = [outgoing, incoming]
        } else {
            let signedAmount = kind == .expense ? -amountYen : amountYen
            var resolvedPayeeId: String? = nil
            if let payeeName {
                let matched = existingPayees.first { $0.name.lowercased() == payeeName.lowercased() }
                    ?? KMPayee(id: UUID().uuidString, name: payeeName)
                resolvedPayeeId = matched.id
                payeesToCommit.append(matched)
            }
            let isSplit = validatedSplits != nil
            let row = KMTransaction(
                id: UUID().uuidString,
                date: date,
                amountYen: signedAmount,
                kind: kind,
                payeeName: payeeName,
                categoryName: categoryId.flatMap { categoryById[$0]?.name },
                accountId: sourceAccount.id,
                cleared: false,
                excludedFromSpending: excludedFromSpending,
                categoryId: categoryId,
                memo: memo,
                importedId: baseImportedId,
                isSplit: isSplit ? true : nil,
                transferAccountId: nil,
                transferId: nil,
                splits: validatedSplits,
                reconciled: nil,
                payeeId: resolvedPayeeId,
                updatedAt: now
            )
            rowsToSave = [row]
        }

        do {
            let savedPrimary = try await repositories.transactions.saveRelayTransactions(rowsToSave, payees: payeesToCommit)
            let snapshot = makeTransactionSnapshot(savedPrimary, updatedAt: processedAt, deletedAt: nil)
            return KMRelayCommandResult(
                commandId: envelope.commandId,
                idempotencyKey: envelope.idempotencyKey,
                type: envelope.type,
                status: .applied,
                processedAt: processedAt,
                affectedId: savedPrimary.id,
                transaction: snapshot,
                warnings: warnings
            )
        } catch {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INTERNAL_ERROR,
                message: "取引の保存に失敗しました: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - 4.2 transaction.update

    private func applyTransactionUpdate(
        _ envelope: KMRelayCommandEnvelope,
        now: Date,
        processedAt: String
    ) async -> KMRelayCommandResult {
        guard let baseUpdatedAt = envelope.baseUpdatedAt, !baseUpdatedAt.isEmpty else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "transaction.update では baseUpdatedAt が必須です。"
            )
        }
        let p = envelope.payload
        guard let txId = p["id"]?.stringValue, !txId.isEmpty else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "更新対象の取引 id を指定してください。"
            )
        }
        if p["type"] != nil {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "取引種別（type）は変更できません。"
            )
        }

        let mutableKeys: Set<String> = [
            "date", "amountYen", "accountId", "transferAccountId",
            "categoryId", "payeeName", "memo", "excludedFromSpending", "splits"
        ]
        guard p.keys.contains(where: { mutableKeys.contains($0) }) else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "変更対象フィールドを1つ以上指定してください。"
            )
        }

        let accounts: [KMAccount]
        let categories: [KMCategory]
        let existingTransactions: [KMTransaction]
        do {
            accounts = try await repositories.accounts.accounts(includeClosed: true)
            categories = try await repositories.categories.categories(includeHidden: true)
            existingTransactions = try await repositories.transactions.transactions(
                matching: KMTransactionQuery(limit: nil, includeIncomingTransfers: true)
            )
        } catch {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INTERNAL_ERROR, message: error.localizedDescription)
        }

        guard var target = existingTransactions.first(where: { $0.id == txId }) else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .NOT_FOUND,
                message: "指定された取引（\(txId)）が見つかりません。"
            )
        }

        // 楽観ロック検証
        guard matchesOptimisticLock(current: target.updatedAt, expected: baseUpdatedAt) else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .CONFLICT,
                message: "取引が他の操作で更新されています（baseUpdatedAt 不一致）。"
            )
        }

        let categoryById = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })

        if let rawDate = p["date"] {
            guard let s = rawDate.stringValue, let d = try? KMDate(s) else {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "date が不正です。")
            }
            target.date = d
        }
        if let rawAmount = p["amountYen"] {
            guard let amt = rawAmount.intValue, amt >= 1, (try? KMYen.checked(amt)) != nil else {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "amountYen は 1 以上の整数で指定してください。")
            }
            target.amountYen = target.kind == .income ? amt : -amt
        }
        if let rawAcc = p["accountId"] {
            guard let accId = rawAcc.stringValue, !accId.isEmpty else {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "accountId が不正です。")
            }
            guard let acc = accounts.first(where: { $0.id == accId }) else {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .NOT_FOUND, message: "口座が見つかりません。")
            }
            if acc.closed {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .CONFLICT, message: "閉鎖済み口座は指定できません。")
            }
            target.accountId = accId
        }
        if let rawExcluded = p["excludedFromSpending"], !rawExcluded.isNull {
            guard let boolVal = rawExcluded.boolValue else {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "excludedFromSpending が不正です。")
            }
            if boolVal && (target.kind == .income || target.kind == .transfer) {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "income / transfer で excludedFromSpending: true は指定できません。")
            }
            target.excludedFromSpending = boolVal
        }
        if let rawPayee = p["payeeName"] {
            switch parseOptionalString(rawPayee, maxUTF16: 200, fieldName: "payeeName") {
            case .success(let val): target.payeeName = val
            case .failure(let msg):
                return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: msg)
            }
        }
        if let rawMemo = p["memo"] {
            switch parseOptionalString(rawMemo, maxUTF16: 2000, fieldName: "memo") {
            case .success(let val): target.memo = val
            case .failure(let msg):
                return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: msg)
            }
        }
        if let rawCat = p["categoryId"] {
            if rawCat.isNull {
                target.categoryId = nil
                target.categoryName = nil
            } else if let catId = rawCat.stringValue, !catId.isEmpty {
                guard let cat = categoryById[catId] else {
                    return errorResult(envelope: envelope, processedAt: processedAt, code: .NOT_FOUND, message: "カテゴリが見つかりません。")
                }
                target.categoryId = catId
                target.categoryName = cat.name
            } else {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "categoryId が不正です。")
            }
        }
        if let rawSplits = p["splits"] {
            switch validateSplits(
                rawValue: rawSplits,
                kind: target.kind,
                parentAmountYen: abs(target.amountYen),
                parentCategoryId: target.categoryId,
                categoryById: categoryById
            ) {
            case .success(let splits):
                target.splits = splits
                target.isSplit = splits != nil ? true : nil
            case .failure(let err):
                return errorResult(envelope: envelope, processedAt: processedAt, code: err.code, message: err.message)
            }
        }

        target.updatedAt = now

        var rowsToSave = [target]
        if target.kind == .transfer, let peerId = target.transferId,
           var peer = existingTransactions.first(where: { $0.id == peerId }) {
            peer.date = target.date
            peer.amountYen = -target.amountYen
            peer.memo = target.memo
            peer.updatedAt = now
            rowsToSave.append(peer)
        }

        do {
            let saved = try await repositories.transactions.saveRelayTransactions(rowsToSave, payees: [])
            let snapshot = makeTransactionSnapshot(saved, updatedAt: processedAt, deletedAt: nil)
            return KMRelayCommandResult(
                commandId: envelope.commandId,
                idempotencyKey: envelope.idempotencyKey,
                type: envelope.type,
                status: .applied,
                processedAt: processedAt,
                affectedId: saved.id,
                transaction: snapshot
            )
        } catch {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INTERNAL_ERROR, message: error.localizedDescription)
        }
    }

    // MARK: - 4.3 transaction.delete (30-day trash)

    private func applyTransactionDelete(
        _ envelope: KMRelayCommandEnvelope,
        now: Date,
        processedAt: String
    ) async -> KMRelayCommandResult {
        guard let baseUpdatedAt = envelope.baseUpdatedAt, !baseUpdatedAt.isEmpty else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "transaction.delete では baseUpdatedAt が必須です。"
            )
        }
        guard let txId = envelope.payload["id"]?.stringValue, !txId.isEmpty else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .INVALID_ARGUMENT,
                message: "削除対象の取引 id を指定してください。"
            )
        }

        let existingTransactions: [KMTransaction]
        do {
            existingTransactions = try await repositories.transactions.transactions(
                matching: KMTransactionQuery(limit: nil, includeIncomingTransfers: true)
            )
        } catch {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INTERNAL_ERROR, message: error.localizedDescription)
        }

        guard let target = existingTransactions.first(where: { $0.id == txId }) else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .NOT_FOUND,
                message: "指定された取引（\(txId)）が見つかりません。"
            )
        }

        guard matchesOptimisticLock(current: target.updatedAt, expected: baseUpdatedAt) else {
            return errorResult(
                envelope: envelope,
                processedAt: processedAt,
                code: .CONFLICT,
                message: "取引が他の操作で更新されています（baseUpdatedAt 不一致）。"
            )
        }

        var rowsForTrash = [target]
        if target.kind == .transfer, let peerId = target.transferId,
           let peer = existingTransactions.first(where: { $0.id == peerId }) {
            rowsForTrash.append(peer)
        }

        do {
            try await repositories.transactions.deleteTransaction(id: target.id)
            trashService.moveToTrash(transactions: rowsForTrash, at: now)
            let snapshot = makeTransactionSnapshot(target, updatedAt: processedAt, deletedAt: processedAt)
            return KMRelayCommandResult(
                commandId: envelope.commandId,
                idempotencyKey: envelope.idempotencyKey,
                type: envelope.type,
                status: .applied,
                processedAt: processedAt,
                affectedId: target.id,
                transaction: snapshot
            )
        } catch {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INTERNAL_ERROR, message: error.localizedDescription)
        }
    }

    // MARK: - 4.4 category.add

    private func applyCategoryAdd(
        _ envelope: KMRelayCommandEnvelope,
        now: Date,
        processedAt: String
    ) async -> KMRelayCommandResult {
        if let base = envelope.baseUpdatedAt, !base.isEmpty {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "category.add では baseUpdatedAt を null にしてください。")
        }
        let p = envelope.payload
        guard let rawName = p["name"]?.stringValue else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "カテゴリ名（name）を指定してください。")
        }
        let trimmedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.utf16.count <= 200 else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "カテゴリ名は 1〜200 文字で指定してください。")
        }
        guard let isIncome = p["isIncome"]?.boolValue else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "isIncome（真偽値）を指定してください。")
        }
        let hidden = p["hidden"]?.boolValue ?? false
        let groupId = p["groupId"]?.stringValue

        do {
            let groups = try await repositories.categories.categoryGroups()
            if let groupId, !groups.contains(where: { $0.id == groupId }) {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .NOT_FOUND, message: "指定されたグループ（\(groupId)）が見つかりません。")
            }
            let existingCategories = try await repositories.categories.categories(includeHidden: true)
            let newCategory = KMCategory(
                id: UUID().uuidString,
                name: trimmedName,
                isIncome: isIncome,
                hidden: hidden,
                groupName: groups.first(where: { $0.id == groupId })?.name ?? (isIncome ? "収入" : "支出"),
                groupId: groupId,
                tone: nil,
                usageCount: 0,
                updatedAt: now
            )
            try await repositories.categories.saveCategory(newCategory)
            let updatedAll = try await repositories.categories.categories(includeHidden: true)
            let saved = updatedAll.first(where: { $0.id == newCategory.id }) ?? newCategory
            let sortOrder = p["sortOrder"]?.intValue ?? existingCategories.count
            let snapshot = KMRelayCategorySnapshot(
                id: saved.id,
                name: saved.name,
                isIncome: saved.isIncome,
                hidden: saved.hidden,
                groupId: saved.groupId,
                groupName: saved.groupName,
                sortOrder: sortOrder,
                updatedAt: processedAt
            )
            return KMRelayCommandResult(
                commandId: envelope.commandId,
                idempotencyKey: envelope.idempotencyKey,
                type: envelope.type,
                status: .applied,
                processedAt: processedAt,
                affectedId: saved.id,
                category: snapshot
            )
        } catch {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INTERNAL_ERROR, message: error.localizedDescription)
        }
    }

    // MARK: - 4.5 category.rename

    private func applyCategoryRename(
        _ envelope: KMRelayCommandEnvelope,
        now: Date,
        processedAt: String
    ) async -> KMRelayCommandResult {
        guard let baseUpdatedAt = envelope.baseUpdatedAt, !baseUpdatedAt.isEmpty else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "category.rename では baseUpdatedAt が必須です。")
        }
        let p = envelope.payload
        guard let categoryId = p["categoryId"]?.stringValue, !categoryId.isEmpty,
              let rawNewName = p["newName"]?.stringValue else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "categoryId と newName を指定してください。")
        }
        let trimmedName = rawNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.utf16.count <= 200 else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "newName は 1〜200 文字で指定してください。")
        }

        do {
            let categories = try await repositories.categories.categories(includeHidden: true)
            guard let index = categories.firstIndex(where: { $0.id == categoryId }) else {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .NOT_FOUND, message: "指定されたカテゴリが見つかりません。")
            }
            var target = categories[index]
            guard matchesOptimisticLock(current: target.updatedAt, expected: baseUpdatedAt) else {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .CONFLICT, message: "カテゴリが他の操作で更新されています。")
            }
            target.name = trimmedName
            target.updatedAt = now
            try await repositories.categories.saveCategory(target)
            let snapshot = KMRelayCategorySnapshot(
                id: target.id,
                name: target.name,
                isIncome: target.isIncome,
                hidden: target.hidden,
                groupId: target.groupId,
                groupName: target.groupName,
                sortOrder: index,
                updatedAt: processedAt
            )
            return KMRelayCommandResult(
                commandId: envelope.commandId,
                idempotencyKey: envelope.idempotencyKey,
                type: envelope.type,
                status: .applied,
                processedAt: processedAt,
                affectedId: target.id,
                category: snapshot
            )
        } catch {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INTERNAL_ERROR, message: error.localizedDescription)
        }
    }

    // MARK: - 4.6 account.add

    private func applyAccountAdd(
        _ envelope: KMRelayCommandEnvelope,
        now: Date,
        processedAt: String
    ) async -> KMRelayCommandResult {
        if let base = envelope.baseUpdatedAt, !base.isEmpty {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "account.add では baseUpdatedAt を null にしてください。")
        }
        let p = envelope.payload
        guard let rawName = p["name"]?.stringValue else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "口座名（name）を指定してください。")
        }
        let trimmedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.utf16.count <= 200 else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "口座名は 1〜200 文字で指定してください。")
        }
        let offBudget = p["offBudget"]?.boolValue ?? false
        let initialBalance = p["initialBalanceYen"]?.intValue ?? 0
        guard (try? KMYen.checked(initialBalance)) != nil else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "initialBalanceYen が安全整数範囲外です。")
        }

        let newAccount = KMAccount(
            id: UUID().uuidString,
            name: trimmedName,
            closed: false,
            accountType: .other,
            balanceYen: 0,
            statementProvider: nil,
            offbudget: offBudget,
            updatedAt: now
        )
        do {
            try await repositories.accounts.createAccount(
                newAccount,
                startingBalanceYen: initialBalance,
                startingDate: KMDate(instant: now)
            )
            let snapshot = KMRelayAccountSnapshot(
                id: newAccount.id,
                name: newAccount.name,
                offBudget: offBudget,
                closed: false,
                balanceYen: initialBalance,
                updatedAt: processedAt
            )
            return KMRelayCommandResult(
                commandId: envelope.commandId,
                idempotencyKey: envelope.idempotencyKey,
                type: envelope.type,
                status: .applied,
                processedAt: processedAt,
                affectedId: newAccount.id,
                account: snapshot
            )
        } catch {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INTERNAL_ERROR, message: error.localizedDescription)
        }
    }

    // MARK: - 4.7 budget.set

    private func applyBudgetSet(
        _ envelope: KMRelayCommandEnvelope,
        now: Date,
        processedAt: String
    ) async -> KMRelayCommandResult {
        let p = envelope.payload
        guard let rawMonth = p["month"]?.stringValue,
              let yearMonth = try? KMYearMonth(rawMonth) else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "month は yyyy-MM 形式で指定してください。")
        }
        guard let categoryId = p["categoryId"]?.stringValue, !categoryId.isEmpty else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "categoryId を指定してください。")
        }
        guard let amountYen = p["amountYen"]?.intValue,
              amountYen >= 0,
              (try? KMYen.checked(amountYen)) != nil else {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INVALID_ARGUMENT, message: "amountYen は 0 以上の安全な整数円で指定してください。")
        }

        do {
            let categories = try await repositories.categories.categories(includeHidden: true)
            guard categories.contains(where: { $0.id == categoryId }) else {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .NOT_FOUND, message: "指定されたカテゴリ（\(categoryId)）が見つかりません。")
            }
            var settings = try await repositories.budgets.budgetSettings()
            let existingOverride = settings.monthlyOverrides[yearMonth.rawValue]?[categoryId]
            if existingOverride != nil, envelope.baseUpdatedAt == nil {
                return errorResult(envelope: envelope, processedAt: processedAt, code: .CONFLICT, message: "既存予算の上書きには baseUpdatedAt が必要です。")
            }
            var monthMap = settings.monthlyOverrides[yearMonth.rawValue] ?? [:]
            monthMap[categoryId] = .amount(amountYen)
            settings.monthlyOverrides[yearMonth.rawValue] = monthMap
            let validated = try settings.validated(for: settings.budgetId)
            try await repositories.budgets.saveBudgetSettings(validated)

            let snapshot = KMRelayBudgetSnapshot(
                month: yearMonth.rawValue,
                categoryId: categoryId,
                amountYen: amountYen,
                updatedAt: processedAt
            )
            return KMRelayCommandResult(
                commandId: envelope.commandId,
                idempotencyKey: envelope.idempotencyKey,
                type: envelope.type,
                status: .applied,
                processedAt: processedAt,
                affectedId: "\(yearMonth.rawValue):\(categoryId)",
                budget: snapshot
            )
        } catch {
            return errorResult(envelope: envelope, processedAt: processedAt, code: .INTERNAL_ERROR, message: error.localizedDescription)
        }
    }

    // MARK: - Validation Helpers

    private struct SplitValidationFailure: Error {
        let code: KMRelayErrorCode
        let message: String
    }

    private func validateSplits(
        rawValue: KMRelayJSONValue?,
        kind: KMTransactionKind,
        parentAmountYen: Int,
        parentCategoryId: String?,
        categoryById: [String: KMCategory]
    ) -> Result<[KMTransactionSplit]?, SplitValidationFailure> {
        guard let rawValue, !rawValue.isNull else {
            return .success(nil)
        }
        guard let rawArray = rawValue.arrayValue else {
            return .failure(SplitValidationFailure(code: .INVALID_ARGUMENT, message: "splits は配列で指定してください。"))
        }
        if rawArray.isEmpty {
            return .success(nil)
        }

        // K4-⑤: expense のみ許可
        guard kind == .expense else {
            return .failure(SplitValidationFailure(code: .INVALID_ARGUMENT, message: "splits は支出（expense）のみ指定できます。"))
        }
        // K4-①: 親 categoryId 指定禁止
        if parentCategoryId != nil {
            return .failure(SplitValidationFailure(code: .INVALID_ARGUMENT, message: "splits 指定時は親の categoryId を指定できません。"))
        }
        // K4-②: 要素数 1 件は禁止
        guard rawArray.count >= 2 else {
            return .failure(SplitValidationFailure(code: .INVALID_ARGUMENT, message: "splits は 2 件以上で指定してください（1 件のみは禁止）。"))
        }
        // K4-④: 上限 101 件
        guard rawArray.count <= 101 else {
            return .failure(SplitValidationFailure(code: .INVALID_ARGUMENT, message: "splits の件数上限は 101 件です。"))
        }

        var splits: [KMTransactionSplit] = []
        var total = 0
        for item in rawArray {
            guard let dict = item.objectValue else {
                return .failure(SplitValidationFailure(code: .INVALID_ARGUMENT, message: "splits の各要素はオブジェクトで指定してください。"))
            }
            // K4-③: 子の amountYen は正の整数のみ
            guard let childAmt = dict["amountYen"]?.intValue,
                  childAmt >= 1,
                  let checked = try? KMYen.checked(childAmt),
                  let nextTotal = try? KMYen.add(total, checked)
            else {
                return .failure(SplitValidationFailure(code: .INVALID_ARGUMENT, message: "splits の各 amountYen は 1 以上の安全な整数で指定してください。"))
            }
            total = nextTotal

            let childCategoryId: String?
            if let rawCat = dict["categoryId"], !rawCat.isNull {
                guard let catId = rawCat.stringValue, !catId.isEmpty else {
                    return .failure(SplitValidationFailure(code: .INVALID_ARGUMENT, message: "splits の categoryId が不正です。"))
                }
                guard categoryById[catId] != nil else {
                    return .failure(SplitValidationFailure(code: .NOT_FOUND, message: "splits 内のカテゴリ（\(catId)）が見つかりません。"))
                }
                childCategoryId = catId
            } else {
                childCategoryId = nil
            }

            let childPayee: String?
            switch parseOptionalString(dict["payeeName"], maxUTF16: 200, fieldName: "splits[].payeeName") {
            case .success(let v): childPayee = v
            case .failure(let msg): return .failure(SplitValidationFailure(code: .INVALID_ARGUMENT, message: msg))
            }

            let childMemo: String?
            switch parseOptionalString(dict["memo"], maxUTF16: 2000, fieldName: "splits[].memo") {
            case .success(let v): childMemo = v
            case .failure(let msg): return .failure(SplitValidationFailure(code: .INVALID_ARGUMENT, message: msg))
            }

            splits.append(KMTransactionSplit(
                id: UUID().uuidString,
                categoryId: childCategoryId,
                amountYen: -checked,
                memo: childMemo,
                payeeName: childPayee
            ))
        }

        // K4 合計一致検証
        guard total == parentAmountYen else {
            return .failure(SplitValidationFailure(
                code: .INVALID_ARGUMENT,
                message: "splits の金額合計（\(total)円）が親取引の金額（\(parentAmountYen)円）と一致しません。"
            ))
        }

        return .success(splits)
    }

    private enum StringParseResult {
        case success(String?)
        case failure(String)
    }

    private func parseOptionalString(_ value: KMRelayJSONValue?, maxUTF16: Int, fieldName: String) -> StringParseResult {
        guard let value, !value.isNull else {
            return .success(nil)
        }
        guard let str = value.stringValue else {
            return .failure("\(fieldName) は文字列で指定してください。")
        }
        guard str.utf16.count <= maxUTF16 else {
            return .failure("\(fieldName) は \(maxUTF16) 文字以内で指定してください。")
        }
        return .success(str)
    }

    private func matchesOptimisticLock(current: Date?, expected: String) -> Bool {
        guard let expectedDate = Self.parseISO8601(expected) else { return false }
        guard let current else { return false }
        return abs(current.timeIntervalSince(expectedDate)) < 1.0
    }

    private func makeTransactionSnapshot(
        _ row: KMTransaction,
        updatedAt: String,
        deletedAt: String?
    ) -> KMRelayTransactionSnapshot {
        let splits: [KMRelayTransactionSplitSnapshot]? = row.splits?.map { split in
            KMRelayTransactionSplitSnapshot(
                amountYen: abs(split.amountYen),
                categoryId: split.categoryId,
                payeeName: split.payeeName,
                memo: split.memo
            )
        }
        return KMRelayTransactionSnapshot(
            id: row.id,
            type: row.kind.rawValue,
            date: row.date.rawValue,
            amountYen: abs(row.amountYen),
            accountId: row.accountId,
            transferAccountId: row.transferAccountId,
            categoryId: row.categoryId,
            payeeName: row.payeeName,
            memo: row.memo,
            excludedFromSpending: row.excludedFromSpending == true,
            updatedAt: updatedAt,
            deletedAt: deletedAt,
            splits: splits
        )
    }

    private func errorResult(
        envelope: KMRelayCommandEnvelope,
        processedAt: String,
        code: KMRelayErrorCode,
        message: String
    ) -> KMRelayCommandResult {
        let status: KMRelayCommandStatus = {
            switch code {
            case .CONFLICT: return .conflict
            case .PERMISSION_DENIED: return .denied
            case .EXPIRED: return .expired
            default: return .error
            }
        }()
        return KMRelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: envelope.idempotencyKey,
            type: envelope.type,
            status: status,
            processedAt: processedAt,
            error: KMRelayErrorObject(code: code, message: message)
        )
    }

    static func isValidIdempotencyKey(_ key: String) -> Bool {
        guard (1...128).contains(key.count) else { return false }
        return key.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x21 && scalar.value <= 0x7E
        }
    }

    static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func parseISO8601(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}
