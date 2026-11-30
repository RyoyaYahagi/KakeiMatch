// Reconciliation analytics settings page: compiled only into personal builds (Debug, Personal), never into Release. See project.yml KM_PERSONAL.
#if KM_PERSONAL
import SwiftUI
import UniformTypeIdentifiers

struct KMReconciliationAnalyticsView: View {
    let onBack: () -> Void
    @Environment(\.repositories) private var repositories
    @AppStorage(KMReconciliationAnalysisRecording.defaultsKey) private var recordsReconciliationAnalysis = true
    @State private var model = KMReconciliationAnalyticsModel()
    @State private var exportingAnalysis = false
    @State private var analysisDocument: AnalysisDocument?
    @State private var analysisFilename = "reconciliation-analysis"

    private struct AnalysisDocument: FileDocument {
        static var readableContentTypes: [UTType] { [.json] }
        var data: Data
        init(data: Data) { self.data = data }
        init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            backButton
            Text("照合の分析")
                .font(KMTypography.heading)
                .foregroundStyle(KMColor.text)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("reconciliationAnalytics.title")

            if let error = model.errorMessage {
                KMBanner(status: .danger, title: "分析データを読み込めませんでした", detail: error,
                         actionTitle: "もう一度読み込む", action: { Task { await model.load(repositories) } })
                    .accessibilityIdentifier("reconciliationAnalytics.error")
            }
            if let message = model.message {
                Text(message)
                    .font(KMTypography.note)
                    .foregroundStyle(KMColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("reconciliationAnalytics.message")
            }

            if model.isLoading {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                VStack(alignment: .leading, spacing: KMSpacing.space2) {
                    ForEach(KMReconciliationAnalytics.summarize(model.analysisRuns).lines, id: \.self) { line in
                        Text(line)
                            .font(KMTypography.body(14))
                            .foregroundStyle(KMColor.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("1位の採用率は、人が「同じ支出」と判断して反映できた候補が対象です。自動一致や未確認は正解として数えません。候補なしは誤判定を意味しません。取り消した判断は採用率から除きます。反映の失敗率は判断の最新状態で集計し、再試行で成功したものと「登録しない」は失敗に数えません。")
                        .font(KMTypography.note)
                        .foregroundStyle(KMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if let counts = model.cardCounts {
                        Text("カード別の件数（確認用）")
                            .font(KMTypography.body(16, weight: .bold))
                            .foregroundStyle(KMColor.text)
                            .padding(.top, KMSpacing.space2)
                        if counts.isEmpty {
                            Text("取り込んだ明細はまだありません。")
                                .font(KMTypography.body(14))
                                .foregroundStyle(KMColor.text)
                                .accessibilityIdentifier("reconciliationAnalytics.cardCounts.empty")
                        }
                        ForEach(counts) { count in
                            Text(count.line)
                                .font(KMTypography.body(14))
                                .foregroundStyle(KMColor.text)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("reconciliationAnalytics.cardCounts.\(count.provider.rawValue)")
                        }
                        Text("明細は、端末に保存した明細の行数です（取り込み時に対象外・要確認だった行は含みません）。家計簿の記録は、そのカードの支払い元に紐付けた口座の支出の件数で、閉じた口座と手入力の記録も含みます。2つは別々に数えた総数で、照合の結果とは関係ありません。数が違っても異常とは限りません。")
                            .font(KMTypography.note)
                            .foregroundStyle(KMColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("履歴は端末内に保存します。匿名化版には店名・取引日・取引額・支払元名を含めません。差額・日付差・操作日時は含みます。詳細版には照合時点の内容を含めます。")
                        .font(KMTypography.note)
                        .foregroundStyle(KMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("匿名化版を書き出す") { exportAnalysis(detailed: false) }
                        .buttonStyle(KMButtonStyle(role: .secondary))
                        .accessibilityIdentifier("reconciliation.analysis.exportAnonymous")
                    Button("詳細版を書き出す（店名・金額を含む）") { exportAnalysis(detailed: true) }
                        .buttonStyle(KMButtonStyle(role: .secondary))
                        .accessibilityIdentifier("reconciliation.analysis.exportDetailed")

                    Text("テスト再照合")
                        .font(KMTypography.body(16, weight: .bold))
                        .foregroundStyle(KMColor.text)
                        .padding(.top, KMSpacing.space2)
                    Text("判断済みの明細と照合済みの支出も対象にします。家計簿や通常の判断は変更しません。現在の記録・支払元設定・学習済み店名で再計算するため、当時の再現や正解率の測定ではありません。明細から作成した支出も候補に含まれます。")
                        .font(KMTypography.note)
                        .foregroundStyle(KMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if !recordsReconciliationAnalysis {
                        Text("記録が停止中のため、新しい照合の分析コピーとテスト再照合は実行されません。設定の「分析用データ」から再開できます。")
                            .font(KMTypography.note)
                            .foregroundStyle(KMColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("reconciliation.analysis.recordingStoppedNotice")
                    }
                    Button("テスト再照合する") { Task { await model.testReplay(repositories) } }
                        .buttonStyle(KMButtonStyle(role: .secondary))
                        .disabled(model.isBusy || !recordsReconciliationAnalysis)
                        .accessibilityIdentifier("reconciliation.analysis.testReplay")
                    if let latest = model.testRuns.max(by: { $0.completedAt < $1.completedAt }) {
                        Text("保存したテスト：\(model.testRuns.count)回。最新の対象明細\(latest.statementResults.count)件、候補\(latest.candidates.count)件。")
                            .font(KMTypography.body(14))
                            .foregroundStyle(KMColor.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("reconciliation.analysis.testStatus")
                        Button("テストの匿名化版を書き出す") { exportAnalysis(detailed: false, test: true) }
                            .buttonStyle(KMButtonStyle(role: .secondary))
                            .accessibilityIdentifier("reconciliation.analysis.exportTestAnonymous")
                        Button("テストの詳細版を書き出す（店名・金額を含む）") { exportAnalysis(detailed: true, test: true) }
                            .buttonStyle(KMButtonStyle(role: .secondary))
                            .accessibilityIdentifier("reconciliation.analysis.exportTestDetailed")
                    } else {
                        Text("テスト結果はまだありません。")
                            .font(KMTypography.note)
                            .foregroundStyle(KMColor.muted)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .disabled(model.isBusy)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reconciliationAnalytics.screen")
        .fileExporter(isPresented: $exportingAnalysis, document: analysisDocument, contentType: .json, defaultFilename: analysisFilename) { result in
            if case .failure = result { model.message = "分析データを書き出せませんでした。もう一度お試しください。" }
        }
        .task { await model.load(repositories) }
    }

    private func exportAnalysis(detailed: Bool, test: Bool = false) {
        do {
            analysisDocument = AnalysisDocument(data: try KMReconciliationAnalytics.export(test ? model.testRuns : model.analysisRuns, detailed: detailed, at: Date(), test: test))
            analysisFilename = "reconciliation-\(test ? "test-" : "")analysis-\(detailed ? "detailed" : "anonymous")"
            exportingAnalysis = true
        } catch {
            model.message = "分析データを書き出せませんでした。もう一度お試しください。"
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
}
#endif
