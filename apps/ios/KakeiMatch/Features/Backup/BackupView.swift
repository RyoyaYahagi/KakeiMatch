import SwiftUI
import UniformTypeIdentifiers

struct KMBackupCounts {
    let last: KMDate?
    let records: Int
    let receipts: Int
    let accounts: Int
    var latest: String { last?.rawValue ?? "なし" }

    init(transactions: [KMTransaction], receipts: Int, accounts: Int) {
        let rows = transactions.filter { $0.kind != .transfer || $0.amountYen < 0 }
        last = rows.map(\.date).max()
        records = rows.count
        self.receipts = receipts
        self.accounts = accounts
    }

    @MainActor static func current(_ repositories: KMRepositories) async throws -> Self {
        let rows = try await repositories.transactions.transactions(matching: .init(limit: nil))
        let receipts = try await repositories.receipts.receipts()
        let accounts = try await repositories.accounts.accounts(includeClosed: true)
        return Self(transactions: rows, receipts: receipts.count, accounts: accounts.count)
    }
}

private struct KMBackupPendingImport: Identifiable {
    let id = UUID()
    let url: URL
    let displayName: String
    let current: KMBackupCounts
    let incoming: KMBackupCounts
    let timestamp: String
}

private struct KMBackupShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

/// The iOS share sheet for the generated backup. `ShareLink` cannot be presented from code after
/// an async export, so the export button opens this sheet itself once the file exists.
private struct KMBackupShareSheet: UIViewControllerRepresentable {
    let url: URL
    let onFinish: (Bool, (any Error)?) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, error in onFinish(completed, error) }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// PWA `settings-page-ledger` backup/restore page. The PWA exports `.kmb`; iOS exports an
/// iOS-only `.kmib` and can import both `.kmib` and PWA `.kmb`. Device-to-device sync is
/// intentionally absent. See apps/pwa/src/local-backup-ui.ts and docs/UX.md.
struct KMBackupView: View {
    let onBack: () -> Void
    var onDataRestored: () -> Void = {}
    @Environment(\.repositories) private var repositories
    @State private var model = KMBackupModel()
    @State private var showsAbout = false
    @State private var showsImporter = false
    @State private var reselecting = false
    @State private var pendingImport: KMBackupPendingImport?
    @State private var completion: String?
    @State private var showsGenerations = false
    @State private var restoring = false
    @State private var pendingGeneration: KMBackupGenerationSummary?
    @State private var importError: String?
    @State private var shareItem: KMBackupShareItem?

    var body: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            backButton
            Text(KMBackupPresentation.title)
                .font(KMTypography.heading)
                .foregroundStyle(KMColor.text)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("backup.title")

            Text("最後に書き出した日").font(KMTypography.note)
            if let date = model.lastExportAt {
                Text(KMBackupPresentation.generationTimestampText(date)).font(KMTypography.heading)
                    .accessibilityIdentifier("backup.lastExport")
                Text("月に1回を目安に書き出してください。").font(KMTypography.note)
            } else {
                Text(KMBackupPresentation.noExport).font(KMTypography.text)
                    .accessibilityIdentifier("backup.lastExport")
            }

            Text(KMBackupPresentation.lastSavedText(model.lastBackupSavedAt))
                .font(KMTypography.body(14))
                .foregroundStyle(KMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("backup.lastSaved")

            if let estimate = model.backupSizeEstimate {
                Text(KMBackupPresentation.sizeSummaryText(estimate))
                    .font(KMTypography.note)
                    .foregroundStyle(estimate.isOverLimit ? KMColor.danger : KMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("backup.sizeSummary")
            }

            if let copy = model.reconciledProtectionNoticeCopy {
                KMReconciledProtectionNoticeCard(
                    copy: copy,
                    identifierPrefix: "backup.reconciledProtectionNotice"
                )
            }

            actions

            if let completion {
                Text(completion).foregroundStyle(KMColor.success).accessibilityIdentifier("backup.completion")
                if let previous = model.previousGeneration {
                    Button("\(KMBackupPresentation.generationTimestampText(previous.lastUpdatedAt))のデータに戻す") {
                        pendingGeneration = previous
                    }.disabled(model.isWorking).accessibilityIdentifier("backup.undoRestore")
                }
            }
            if let importError {
                statusText(importError, isFailure: true, id: "backup.importError")
            }
            if model.isWorking {
                statusText(KMBackupPresentation.processing, isFailure: false, id: "backup.progress")
            }
            if let status = model.exportStatus {
                let isSuccess = status == KMBackupPresentation.exported || status == KMBackupPresentation.shareCompleted
                statusText(status, isFailure: !isSuccess, id: "backup.status")
            }
            if let status = model.importStatus, status != KMBackupPresentation.restored {
                statusText(status, isFailure: true, id: "backup.restoreStatus")
            }
            if let summary = model.restoreSummary, model.previousStatus == nil {
                statusText(summary, isFailure: false, id: "backup.restoreSummary")
            }

            aboutSection
            storageSection
            Spacer(minLength: 0)
                .alert("データの切り替え", isPresented: Binding(
                    get: { pendingGeneration != nil },
                    set: { if !$0 { pendingGeneration = nil } }
                ), presenting: pendingGeneration) { target in
                    Button("キャンセル", role: .cancel) { pendingGeneration = nil }
                    Button("切り替える") {
                        let id = target.id
                        pendingGeneration = nil
                        Task {
                            let restored = await model.switchGeneration(id: id, repositories: repositories)
                            if restored {
                                completion = "\(KMBackupPresentation.generationTimestampText(target.lastUpdatedAt))のデータに切り替えました。"
                                onDataRestored()
                            }
                        }
                    }
                } message: { target in
                    Text(KMBackupPresentation.switchConfirm(to: target))
                    if let current = model.generations.first(where: { $0.role == .current }) {
                        Text("使用中　" + KMBackupPresentation.generationRowText(current))
                    }
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("backup.screen")
        .task { await model.load(repositories) }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: ["kmib", "kmb"].compactMap { UTType(filenameExtension: $0) }, allowsMultipleSelection: false) { result in
            handlePickedFile(result)
        }
        .sheet(item: $shareItem) { item in
            KMBackupShareSheet(url: item.url) { completed, error in
                Task { @MainActor in
                    shareItem = nil
                    await model.handleShareCompletion(completed: completed, error: error, repositories: repositories)
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $pendingImport, onDismiss: {
            if reselecting { reselecting = false; showsImporter = true }
        }) { item in
            ScrollView {
                VStack(alignment: .leading, spacing: KMSpacing.space4) {
                    Button("ファイルを選び直す") { reselecting = true; discardPendingImport() }
                        .accessibilityIdentifier("backup.reselect")
                    Text("\(item.timestamp)のデータに復元しますか？").font(KMTypography.heading)
                    Text(item.displayName).font(KMTypography.note)
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 14) {
                        GridRow { Text(""); Text("今のデータ"); Text("復元するデータ") }
                        GridRow { Text("最後の記録"); Text(item.current.latest); Text(item.incoming.latest) }
                        GridRow { Text("取引"); Text("\(item.current.records)件"); Text("\(item.incoming.records)件") }
                        GridRow { Text("レシート"); Text("\(item.current.receipts)件"); Text("\(item.incoming.receipts)件") }
                        GridRow { Text("支払元"); Text("\(item.current.accounts)件"); Text("\(item.incoming.accounts)件") }
                    }.monospacedDigit().accessibilityIdentifier("backup.comparison")
                    if let date = item.current.last, item.incoming.last.map({ $0 < date }) ?? true {
                        Text("今の最新の記録日（\(date.rawValue)）までの記録は含まれていません。").foregroundStyle(KMColor.warning)
                    }
                    Text(KMBackupPresentation.restoreConfirm(hasPreviousProfile: model.canRestorePrevious))
                    Button("\(item.timestamp)のデータに復元する") {
                        guard !restoring else { return }
                        restoring = true
                        Task {
                            let restored = await model.restore(from: item.url, repositories: repositories, confirmed: true)
                            discardPendingImport()
                            restoring = false
                            if restored {
                                completion = "\(item.timestamp)のデータに復元しました。"
                                showsGenerations = true
                                onDataRestored()
                            }
                        }
                    }.buttonStyle(KMButtonStyle(role: .primary)).accessibilityIdentifier("backup.confirm")
                    Button("やめる") { discardPendingImport() }.buttonStyle(KMButtonStyle(role: .text))
                        .accessibilityIdentifier("backup.cancel")
                }.padding().disabled(restoring)
            }.interactiveDismissDisabled()
        }
    }

    private var backButton: some View {
        Button(action: onBack) {
            HStack(spacing: 2) {
                KMIcon(name: "chevronLeft", size: 20)
                Text("設定")
            }
            .frame(minHeight: KMLayout.minimumHit)
        }
        .buttonStyle(KMButtonStyle(role: .text))
        .accessibilityLabel("設定へ戻る")
        .accessibilityIdentifier("settings.back")
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            Button {
                Task {
                    if let url = await model.export(repositories) { shareItem = KMBackupShareItem(url: url) }
                }
            } label: {
                Text(KMBackupPresentation.exportButton)
                    .frame(maxWidth: .infinity, minHeight: 52)
            }
            .buttonStyle(KMButtonStyle(role: .primary))
            .disabled(model.isWorking)
            .accessibilityIdentifier("backup.export")
            Text("ファイルアプリやパソコンなど、この端末の外にも保存してください。").font(KMTypography.note)
            Divider()
            Text("データを戻す").font(KMTypography.text)

            Button {
                importError = nil
                showsImporter = true
            } label: {
                HStack(spacing: KMSpacing.space1) {
                    KMIcon(name: "upload", size: 18)
                    VStack(alignment: .leading) {
                        Text(importError == nil ? "バックアップから復元する" : "別のファイルを選ぶ")
                        Text("書き出したファイルを選びます").font(KMTypography.note)
                    }
                    Spacer()
                }
                .frame(minHeight: KMLayout.minimumHit)
            }
            .buttonStyle(KMButtonStyle(role: .secondary))
            .disabled(model.isWorking)
            .accessibilityLabel(importError == nil ? "バックアップを復元する" : "別のファイルを選ぶ")
            .accessibilityIdentifier("backup.import")
        }
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            if let current = model.generations.first(where: { $0.role == .current }) {
                Button { showsGenerations.toggle() } label: {
                    VStack(alignment: .leading) {
                        Text("この端末に残っているデータ")
                        Text("✓ 使用中　" + KMBackupPresentation.generationRowText(current)).font(KMTypography.note)
                    }.frame(maxWidth: .infinity, minHeight: KMLayout.minimumHit, alignment: .leading)
                }.accessibilityIdentifier("backup.generations")
            }
            if showsGenerations && !model.switchableGenerations.isEmpty {
                VStack(alignment: .leading, spacing: KMSpacing.space2) {
                    Text("保存されている別のデータに切り替える")
                        .font(KMTypography.body(14, weight: .bold))
                        .foregroundStyle(KMColor.text)
                    ForEach(model.switchableGenerations) { generation in
                        Button {
                            pendingGeneration = generation
                        } label: {
                            HStack(spacing: KMSpacing.space2) {
                                KMIcon(name: "repeat", size: 16)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(generation.role == .previous ? "変更前のデータ" : "保存済みの別のデータ")
                                        .font(KMTypography.body(14, weight: .bold))
                                        .foregroundStyle(KMColor.text)
                                    Text(KMBackupPresentation.generationRowText(generation))
                                        .font(KMTypography.note)
                                        .foregroundStyle(KMColor.muted)
                                }
                                Spacer(minLength: 0)
                                Text("切り替える")
                                    .font(KMTypography.note)
                                    .foregroundStyle(KMColor.primary)
                            }
                            .frame(maxWidth: .infinity, minHeight: KMLayout.minimumHit, alignment: .leading)
                        }
                        .buttonStyle(KMButtonStyle(role: .secondary))
                        .disabled(model.isWorking)
                        .accessibilityIdentifier(generation.role == .previous ? "backup.restorePrevious" : "backup.generation.\(generation.id.uuidString)")
                    }
                }
            }
            if let status = model.previousStatus, status != KMBackupPresentation.previousRestored {
                statusText(status, isFailure: status != KMBackupPresentation.previousRestored && status != KMBackupPresentation.olderRestored, id: "backup.previousStatus")
            }

            VStack(spacing: 0) {
                if model.canRestorePrevious || model.previousStatus != nil {
                    Rectangle().fill(KMColor.border).frame(height: 1).padding(.bottom, KMSpacing.space2)
                }
                Button {
                    showsAbout.toggle()
                } label: {
                    HStack(spacing: KMSpacing.space2) {
                        Text(showsAbout ? "▾" : "▸")
                            .font(KMTypography.body(15, weight: .bold))
                            .foregroundStyle(KMColor.primary)
                            .frame(width: 16)
                            .accessibilityHidden(true)
                        Text(KMBackupPresentation.aboutSummary)
                            .font(KMTypography.body(16, weight: .medium))
                            .foregroundStyle(KMColor.primary)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: KMLayout.minimumHit, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("backup.about")
            }
            .padding(.top, model.canRestorePrevious || model.previousStatus != nil ? KMSpacing.space2 : 0)

            if showsAbout {
                VStack(alignment: .leading, spacing: KMSpacing.space2) {
                    disclosureText(KMBackupPresentation.exportedContent, id: "backup.about.exportedContent")
                    disclosureText(KMBackupPresentation.formatNotice, id: "backup.about.format")
                    disclosureText(KMBackupPresentation.iosOnlyNotice, id: "backup.about.iosOnly")
                    disclosureText(KMBackupPresentation.restoreNotice, id: "backup.about.restore")
                    disclosureText(KMBackupPresentation.restoreFormats, id: "backup.about.restoreFormats")
                }
            }
        }
        .padding(.vertical, KMSpacing.space3)
        .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

    private var storageSection: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            Text(KMBackupPresentation.storageTitle)
                .font(KMTypography.body(16, weight: .bold))
                .foregroundStyle(KMColor.text)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("backup.storage-title")
            HStack(spacing: KMSpacing.space2) {
                KMIcon(name: "phone", size: 24)
                    .foregroundStyle(KMColor.primary)
                Text(KMBackupPresentation.storageDevice)
                    .font(KMTypography.body(18, weight: .bold))
                    .foregroundStyle(KMColor.text)
                    .accessibilityIdentifier("backup.storage-device")
            }
            Text(KMBackupPresentation.storageDescription)
                .font(KMTypography.text)
                .foregroundStyle(KMColor.text)
                .fixedSize(horizontal: false, vertical: true)
            Text(KMBackupPresentation.storageCloud)
                .font(KMTypography.text)
                .foregroundStyle(KMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            Text(KMBackupPresentation.storageRisk)
                .font(KMTypography.text)
                .foregroundStyle(KMColor.text)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, KMSpacing.space1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, KMSpacing.space4)
        .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }


    private func disclosureText(_ value: String, id: String) -> some View {
        Text(value)
            .font(KMTypography.body(14))
            .foregroundStyle(KMColor.muted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id)
    }

    private func statusText(_ value: String, isFailure: Bool, id: String) -> some View {
        Text(value)
            .font(KMTypography.note)
            .foregroundStyle(isFailure ? KMColor.danger : KMColor.primary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id)
    }

    /// The picker URL is security-scoped; copy it into our temp directory while the scope is
    /// open, so the confirmation alert can wait without holding Files access. The original
    /// file is never modified or deleted.
    private func handlePickedFile(_ result: Result<[URL], any Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("KakeiMatchImport-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                let copy = directory.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.copyItem(at: url, to: copy)
                importError = nil
                completion = nil
                Task {
                    do {
                        guard let repositories else { throw KMDataError.notFound(KMBackupPresentation.storeUnavailable) }
                        let current = try await KMBackupCounts.current(repositories)
                        let decoded = try KMSwiftDataStore.decodeBackup(copy)
                        let incoming = KMBackupCounts(transactions: decoded.snapshot.transactions,
                                                      receipts: decoded.snapshot.receipts.count, accounts: decoded.snapshot.accounts.count)
                        pendingImport = KMBackupPendingImport(url: copy, displayName: url.lastPathComponent,
                            current: current, incoming: incoming,
                            timestamp: KMBackupPresentation.generationTimestampText(decoded.exportedAt))
                    } catch {
                        try? FileManager.default.removeItem(at: directory)
                        importError = "このファイルは読み込めませんでした。今のデータは変わっていません。\n" + KMBackupPresentation.importFailure(error)
                    }
                }
            } catch {
                try? FileManager.default.removeItem(at: directory)
                importError = KMBackupPresentation.importFailure(error)
            }
        case .failure(let error):
            if (error as? CocoaError)?.code == .userCancelled { return }
            importError = KMBackupPresentation.importFailure(error)
        }
    }

    private func discardPendingImport() {
        if let pendingImport {
            try? FileManager.default.removeItem(at: pendingImport.url.deletingLastPathComponent())
        }
        pendingImport = nil
    }
}

#if DEBUG
#Preview { KMFixturePreview("migration") { KMBackupView(onBack: {}) } }
#endif
