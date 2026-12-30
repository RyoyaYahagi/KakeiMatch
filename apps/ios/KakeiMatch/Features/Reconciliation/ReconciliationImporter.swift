import SwiftUI
import UniformTypeIdentifiers

struct ReconciliationImporter: View {
    @Bindable var model: KMReconciliationModel
    var repositories: KMRepositories?
    @Binding var provider: KMStatementProvider
    @Binding var selectedData: Data?
    @Binding var filename: String?
    var onImported: () -> Void = {}
    @State private var showsFiles = false
    @State private var selectedAccountId = ""

    private var accountChoices: [KMAccount] {
        model.importAccountChoices(for: provider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("PayPayカード、三井住友カード、楽天カード、イオンカードのCSVに対応しています。ファイルはこの端末で処理します。")
                .font(KMTypography.body(14)).foregroundStyle(KMColor.muted).lineSpacing(5)
            Text("どのカード？")
            Menu {
                Picker("明細サービス", selection: $provider) {
                    ForEach(KMStatementDownload.providers, id: \.self) { value in Text(KMStatementDownload.label(value)).tag(value) }
                }
            } label: {
                HStack { Text(KMStatementDownload.label(provider)); Spacer(); KMIcon(name: "chevronDown", size: 18) }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }.foregroundStyle(KMColor.text).accessibilityLabel("明細サービス、\(KMStatementDownload.label(provider))")
                .accessibilityIdentifier("statement-provider")
                .padding(.horizontal, 12).background(KMColor.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).stroke(KMColor.borderStrong, lineWidth: 1) }
            if accountChoices.count > 1 {
                let selectedName = accountChoices.first { $0.id == selectedAccountId }?.name
                Text("どの支払元（カード）？")
                Text("同じ会社のカードが複数あります。別のカードの同じ日・同じ金額の買い物を区別するため、対象を選んでください。")
                    .font(KMTypography.note).foregroundStyle(KMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Menu {
                    Picker("対象の支払元", selection: $selectedAccountId) {
                        Text("カードを選択してください").tag("")
                        ForEach(accountChoices) { account in Text(account.name).tag(account.id) }
                    }
                } label: {
                    HStack {
                        Text(selectedName ?? "カードを選択してください")
                            .foregroundStyle(selectedName == nil ? KMColor.muted : KMColor.text)
                            .lineLimit(1)
                        Spacer()
                        KMIcon(name: "chevronDown", size: 18)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .foregroundStyle(KMColor.text)
                .accessibilityLabel("対象の支払元、\(selectedName ?? "未選択")")
                .accessibilityIdentifier("statement-account")
                .padding(.horizontal, 12).background(KMColor.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).stroke(KMColor.borderStrong, lineWidth: 1) }
                if let accountError = model.importAccountError {
                    Text(accountError)
                        .font(KMTypography.note)
                        .foregroundStyle(KMColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("statement-account.error")
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("CSVをお持ちでない場合").foregroundStyle(KMColor.muted).font(KMTypography.body(14))
                Link(destination: KMStatementDownload.help(provider).url) {
                    Text("公式サイトで明細CSVを取得 ↗").underline().foregroundStyle(KMColor.primary)
                }.frame(minHeight: 44).accessibilityIdentifier("statement-download-link")
                Text(KMStatementDownload.help(provider).note)
                    .font(KMTypography.body(14)).foregroundStyle(KMColor.muted)
                    .accessibilityIdentifier("statement-download-note")
            }
            Text("CSVファイル")
            Button { showsFiles = true } label: {
                HStack { Text("ファイルを選択"); Text(filename ?? "選択されていません").foregroundStyle(KMColor.muted).lineLimit(1) }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }.buttonStyle(.plain).accessibilityIdentifier("statement-file")
                .padding(.horizontal, 12).background(KMColor.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).stroke(KMColor.borderStrong, lineWidth: 1) }
            if let fileError = model.importFileError {
                Text(fileError)
                    .font(KMTypography.note)
                    .foregroundStyle(KMColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("statement-file.error")
            }
            Button(model.isBusy ? "取り込み中…" : "取り込んで照合") {
                guard let data = selectedData else {
                    model.importFileError = "CSVファイルを選択してください。"
                    return
                }
                let accountId = accountChoices.count > 1 ? (selectedAccountId.isEmpty ? nil : selectedAccountId) : nil
                Task {
                    if await model.importCSV(data, provider: provider, accountId: accountId, repositories: repositories) {
                        selectedData = nil; filename = nil
                        onImported()
                    }
                }
            }.buttonStyle(KMButtonStyle(role: .primary)).fixedSize(horizontal: true, vertical: false)
                .accessibilityIdentifier("reconciliation.importButton")
                .disabled(model.isBusy || (accountChoices.count > 1 && selectedAccountId.isEmpty))
            if model.importReconciliationFailed || model.hasPendingReconciliation {
                Button("もう一度照合する") {
                    Task { await model.rerun(repositories) }
                }
                .buttonStyle(KMButtonStyle(role: .secondary))
                .disabled(model.isBusy)
                .accessibilityIdentifier("reconciliation.importerRetryButton")
            }
        }
        .onChange(of: provider) { _, _ in
            selectedAccountId = ""
            model.importAccountError = nil
        }
        .onChange(of: selectedAccountId) { _, _ in
            model.importAccountError = nil
        }
        .foregroundStyle(KMColor.text).padding(.bottom, 16)
        .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.commaSeparatedText, .plainText, .data]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= KMStatementParser.maxBytes else { throw KMDataError.invalidData("CSVファイルが大きすぎます。ファイルを確認してください。") }
                selectedData = try Data(contentsOf: url); filename = url.lastPathComponent
                model.importFileError = nil
                model.errorMessage = nil
            } catch {
                model.importFileError = "CSVファイルを読み込めませんでした。\(error.localizedDescription)"
            }
        }
    }
}
