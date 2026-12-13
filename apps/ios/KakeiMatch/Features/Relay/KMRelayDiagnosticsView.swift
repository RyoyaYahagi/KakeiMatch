import SwiftUI

/// リレー接続診断・最小化スナップショット手動プッシュ画面
struct KMRelayDiagnosticsView: View {
    var onBack: () -> Void
    @Environment(\.repositories) private var repositories
    @State private var configStore = KMRelayConfigurationStore.shared
    @State private var diagnostics: KMRelayDiagnosticsResponse?
    @State private var isChecking = false
    @State private var isPushing = false
    @State private var message: String?
    @State private var isError = false

    var body: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space4) {
            HStack {
                Button("戻る") { onBack() }
                    .buttonStyle(KMButtonStyle(role: .text))
                Spacer()
            }

            Text("接続診断")
                .font(KMTypography.body(22, weight: .black))
                .foregroundStyle(KMColor.text)

            if let message {
                KMBanner(status: isError ? .danger : .success, title: message, detail: nil)
            }

            VStack(alignment: .leading, spacing: KMSpacing.space2) {
                diagRow("リレー URL", configStore.relayBaseURLString.isEmpty ? "未設定" : configStore.relayBaseURLString)
                diagRow("配置モード", configStore.deploymentMode.displayName)
                diagRow("HMAC 署名鍵", configStore.hasValidHMACSecret ? "設定済み" : "未設定")
                diagRow("E2EE 鍵", configStore.hasValidE2EEKey ? "設定済み" : "未設定")
                diagRow("最終スナップショット送信", configStore.lastSnapshotPushedAt?.formatted(date: .abbreviated, time: .shortened) ?? "未送信")
                if let diag = diagnostics {
                    Divider()
                    diagRow("リレー応答", diag.ok ? "正常" : "異常")
                    diagRow("キャッシュ済み", diag.snapshotCached ? "はい" : "いいえ")
                    if let age = diag.snapshotAgeSeconds {
                        diagRow("キャッシュ経過秒", "\(age) 秒")
                    }
                    diagRow("滞留コマンド", "\(diag.pendingCommandsCount) 件")
                    diagRow("通知設定", diag.notifierConfigured ? (diag.notifierProvider ?? "有効") : "未構成")
                }
            }
            .padding(KMSpacing.space3)
            .background(KMColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))

            Button(isChecking ? "診断中..." : "リレー接続を診断する") {
                Task { await runDiagnostics() }
            }
            .buttonStyle(KMButtonStyle(role: .primary))
            .disabled(isChecking || configStore.pendingRemoteDeletion)

            Button(isPushing ? "送信中..." : "最小化スナップショットを今すぐ送信") {
                Task { await pushNow() }
            }
            .buttonStyle(KMButtonStyle(role: .secondary))
            .disabled(isPushing || configStore.pendingRemoteDeletion)
        }
        .accessibilityIdentifier("relay.diagnostics")
    }

    private func diagRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(KMTypography.body(13))
                .foregroundStyle(KMColor.muted)
            Spacer()
            Text(value)
                .font(KMTypography.body(13, weight: .medium))
                .foregroundStyle(KMColor.text)
                .lineLimit(1)
        }
    }

    private func runDiagnostics() async {
        guard !configStore.pendingRemoteDeletion else {
            isError = true
            message = "リレー側データ削除が未完了のため診断を実行できません。"
            return
        }
        guard let baseURL = configStore.validatedRelayBaseURL else {
            isError = true
            message = "リレー URL が未設定です。"
            return
        }
        isChecking = true
        defer { isChecking = false }
        do {
            let result = try await KMRelayAPIClient.shared.checkDiagnostics(
                baseURL: baseURL,
                authToken: configStore.readAuthToken(),
                hmacSecret: configStore.readHMACSecret()
            )
            diagnostics = result
            configStore.lastDiagnosticsAt = Date()
            isError = false
            message = "リレーとの接続を確認しました。"
        } catch {
            isError = true
            message = error.localizedDescription
        }
    }

    private func pushNow() async {
        guard let repositories else { return }
        guard !configStore.pendingRemoteDeletion else {
            isError = true
            message = "リレー側データ削除が未完了のため送信できません。"
            return
        }
        isPushing = true
        defer { isPushing = false }
        let result = await KMRelaySnapshotPusher.shared.pushIfNeeded(repositories: repositories, force: true)
        switch result {
        case .pushed(let count, _):
            isError = false
            message = "最小化スナップショットを送信しました（取引 \(count) 件）。"
        case .skipped:
            isError = true
            message = "送信条件（明示的同意・ペアリング・許可済み読み取り権限・HMAC/E2EE鍵）を満たしていないためスキップされました。"
        case .failed(let detail):
            isError = true
            message = "送信に失敗しました: \(detail)"
        }
    }
}
