import SwiftUI
import UniformTypeIdentifiers

private struct KMBackupPendingImport: Identifiable {
    let id = UUID()
    let url: URL
    let displayName: String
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
    @State private var pendingImport: KMBackupPendingImport?
    @State private var showsRestoreConfirm = false
    @State private var showsPreviousConfirm = false
    @State private var showsOlderConfirm = false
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

            Text(KMBackupPresentation.lastExportText(model.lastExportAt))
                .font(KMTypography.body(14))
                .foregroundStyle(KMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("backup.lastExport")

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
            if let status = model.importStatus {
                statusText(status, isFailure: status != KMBackupPresentation.restored, id: "backup.restoreStatus")
            }
            if let summary = model.restoreSummary {
                statusText(summary, isFailure: false, id: "backup.restoreSummary")
            }

            aboutSection
                .alert("確認", isPresented: $showsPreviousConfirm) {
                    Button("キャンセル", role: .cancel) {}
                    Button("戻す") {
                        Task {
                            let restored = await model.restorePrevious(repositories)
                            if restored { onDataRestored() }
                        }
                    }
                } message: {
                    Text(KMBackupPresentation.previousConfirm(target: model.previousGeneration))
                }

            // 同じビューに alert を重ねると片方しか出ない版があるため、「さらに前」の確認は別のビューに付ける。
            storageSection
                .alert("確認", isPresented: $showsOlderConfirm) {
                    Button("キャンセル", role: .cancel) {}
                    Button("戻す") {
                        Task {
                            let restored = await model.restoreOlder(repositories)
                            if restored { onDataRestored() }
                        }
                    }
                } message: {
                    Text(KMBackupPresentation.olderConfirm(target: model.nextOlderGeneration))
                }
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
                            if restored { onDataRestored() }
                        }
                    }
                } message: { target in
                    Text(KMBackupPresentation.switchConfirm(to: target))
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("backup.screen")
        .task { await model.load(repositories) }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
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
        .alert("復元の確認", isPresented: $showsRestoreConfirm, presenting: pendingImport) { item in
            Button("キャンセル", role: .cancel) { discardPendingImport() }
            Button("復元する") {
                Task {
                    let restored = await model.restore(from: item.url, repositories: repositories, confirmed: true)
                    discardPendingImport()
                    if restored { onDataRestored() }
                }
            }
        } message: { item in
            // 変更前のデータが既にあるときは、復元でそれが「さらに前」へ移ることを確認文で伝える。
            Text("\(KMBackupPresentation.restoreConfirm(hasPreviousProfile: model.canRestorePrevious))\n\(item.displayName)")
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
        HStack(alignment: .center, spacing: KMSpacing.space2) {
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

            Button {
                importError = nil
                showsImporter = true
            } label: {
                HStack(spacing: KMSpacing.space1) {
                    KMIcon(name: "upload", size: 18)
                    Text(KMBackupPresentation.restoreButton)
                }
                .frame(minHeight: KMLayout.minimumHit)
            }
            .buttonStyle(KMButtonStyle(role: .secondary))
            .disabled(model.isWorking)
            .accessibilityLabel("バックアップを復元する")
            .accessibilityIdentifier("backup.import")
        }
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            if model.switchableGenerations.count >= 2 {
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
            } else {
                if model.canRestorePrevious {
                    Button {
                        showsPreviousConfirm = true
                    } label: {
                        HStack(spacing: KMSpacing.space1) {
                            KMIcon(name: "repeat", size: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(KMBackupPresentation.previousButton)
                                if let previous = model.previousGeneration {
                                    Text(KMBackupPresentation.generationRowText(previous))
                                        .font(KMTypography.note)
                                        .foregroundStyle(KMColor.muted)
                                }
                            }
                        }
                        .frame(minHeight: KMLayout.minimumHit)
                    }
                    .buttonStyle(KMButtonStyle(role: .secondary))
                    .disabled(model.isWorking)
                    .accessibilityIdentifier("backup.restorePrevious")
                }
                if model.canRestoreOlder {
                    Button {
                        showsOlderConfirm = true
                    } label: {
                        HStack(spacing: KMSpacing.space1) {
                            KMIcon(name: "repeat", size: 18)
                            Text(KMBackupPresentation.olderButton)
                        }
                        .frame(minHeight: KMLayout.minimumHit)
                    }
                    .buttonStyle(KMButtonStyle(role: .secondary))
                    .disabled(model.isWorking)
                    .accessibilityIdentifier("backup.restoreOlder")
                }
            }
            if let status = model.previousStatus {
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
            do {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("KakeiMatchImport-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                let copy = directory.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.copyItem(at: url, to: copy)
                importError = nil
                pendingImport = KMBackupPendingImport(url: copy, displayName: url.lastPathComponent)
                showsRestoreConfirm = true
            } catch {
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
