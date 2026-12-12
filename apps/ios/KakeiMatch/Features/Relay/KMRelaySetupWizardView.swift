import SwiftUI

/// リレー URL・配置モード・通知方式・E2EE 鍵・ペアリングトークンを設定するセットアップ画面
struct KMRelaySetupWizardView: View {
    var onBack: () -> Void
    @State private var configStore = KMRelayConfigurationStore.shared
    @State private var permissionStore = KMRelayPermissionStore.shared
    @State private var coordinator = KMRelayApprovalCoordinator.shared

    @State private var relayURLInput = ""
    @State private var pairingTokenInput = ""
    @State private var authTokenInput = ""
    @State private var e2eeKeyInput = ""
    @State private var ntfyURLInput = ""
    @State private var ntfyTopicInput = ""
    @State private var isWorking = false
    @State private var feedbackMessage: String?
    @State private var isError = false

    var body: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space4) {
            HStack {
                Button("戻る") { onBack() }
                    .buttonStyle(KMButtonStyle(role: .text))
                Spacer()
            }

            Text("リレー接続セットアップ")
                .font(KMTypography.body(22, weight: .black))
                .foregroundStyle(KMColor.text)

            if let feedbackMessage {
                KMBanner(status: isError ? .danger : .success, title: feedbackMessage, detail: nil)
            }

            VStack(alignment: .leading, spacing: KMSpacing.space3) {
                Text("配置モード")
                    .font(KMTypography.body(13, weight: .bold))
                    .foregroundStyle(KMColor.muted)
                Picker("配置モード", selection: $configStore.deploymentMode) {
                    ForEach(KMRelayDeploymentMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                if configStore.deploymentMode.requiresE2EE {
                    Text("Cloudflare Workers + D1 配置では snapshot とコマンドの E2EE（AES-256-GCM）が必須です。")
                        .font(KMTypography.note)
                        .foregroundStyle(KMColor.warning)
                }

                labeledField("リレー URL", text: $relayURLInput, placeholder: "https://relay.example.com")
                labeledField("ペアリングトークン", text: $pairingTokenInput, placeholder: "pairing_token_...")
                labeledField("認証トークン（任意）", text: $authTokenInput, placeholder: "Bearer / X-Internal-Auth")

                VStack(alignment: .leading, spacing: KMSpacing.space1) {
                    HStack {
                        Text("E2EE 鍵（Base64 32バイト）")
                            .font(KMTypography.body(13, weight: .bold))
                            .foregroundStyle(KMColor.muted)
                        Spacer()
                        Button("新規生成") {
                            e2eeKeyInput = KMRelayCrypto.generateE2EEKeyBase64()
                        }
                        .font(KMTypography.body(12, weight: .medium))
                    }
                    TextField("Base64 鍵", text: $e2eeKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                Text("通知方式")
                    .font(KMTypography.body(13, weight: .bold))
                    .foregroundStyle(KMColor.muted)
                Picker("通知方式", selection: $configStore.notificationTransport) {
                    ForEach(KMRelayNotificationTransport.allCases) { transport in
                        Text(transport.displayName).tag(transport)
                    }
                }
                .pickerStyle(.segmented)

                if configStore.notificationTransport == .ntfy {
                    labeledField("ntfy サーバー URL", text: $ntfyURLInput, placeholder: "https://ntfy.sh")
                    labeledField("ntfy トピック名", text: $ntfyTopicInput, placeholder: "kakeimatch-your-topic")
                }
            }
            .padding(KMSpacing.space3)
            .background(KMColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))

            Button(isWorking ? "ペアリング中..." : "設定を保存してペアリング") {
                Task { await performPairing() }
            }
            .buttonStyle(KMButtonStyle(role: .primary))
            .disabled(isWorking)
        }
        .onAppear {
            if let deepLink = coordinator.pendingPairDeepLink {
                relayURLInput = deepLink.relayURL.absoluteString
                pairingTokenInput = deepLink.token
                coordinator.pendingPairDeepLink = nil
            } else {
                relayURLInput = configStore.relayBaseURLString
            }
            authTokenInput = configStore.readAuthToken() ?? ""
            e2eeKeyInput = configStore.readE2EEKey() ?? ""
            ntfyURLInput = configStore.ntfyBaseURLString
            ntfyTopicInput = configStore.ntfyTopic
        }
        .accessibilityIdentifier("relay.setup")
    }

    private func labeledField(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(KMTypography.body(13, weight: .bold))
                .foregroundStyle(KMColor.muted)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        }
    }

    private func performPairing() async {
        guard let url = KMRelayURLValidator.validate(relayURLInput) else {
            isError = true
            feedbackMessage = "有効な http/https のリレー URL を入力してください。"
            return
        }
        if configStore.deploymentMode.requiresE2EE {
            guard (try? KMRelayCrypto.parseKey(base64: e2eeKeyInput)) != nil else {
                isError = true
                feedbackMessage = "Cloudflare Workers + D1 配置では有効な 32 バイト Base64 の E2EE 鍵が必要です。"
                return
            }
        }

        configStore.relayBaseURLString = url.absoluteString
        configStore.ntfyBaseURLString = ntfyURLInput
        configStore.ntfyTopic = ntfyTopicInput
        configStore.saveAuthToken(authTokenInput)
        configStore.saveE2EEKey(e2eeKeyInput)

        let trimmedToken = pairingTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            isError = false
            feedbackMessage = "設定を保存しました（ペアリングトークン未入力のため接続テストのみ完了）。"
            return
        }

        isWorking = true
        defer { isWorking = false }

        do {
            let response = try await KMRelayAPIClient.shared.redeemPairing(
                baseURL: url,
                token: trimmedToken,
                enableConsent: permissionStore.consentEnabled,
                authToken: configStore.readAuthToken()
            )
            configStore.markPaired(
                relayURL: url,
                tokenId: response.tokenId,
                authToken: configStore.readAuthToken()
            )
            KMRelayAuditLogStore.shared.record(
                action: "pairing.redeemed",
                status: "paired",
                summary: "リレーとのペアリングを完了しました（\(url.host ?? url.absoluteString)）"
            )
            isError = false
            feedbackMessage = "ペアリングが完了しました（tokenId: \(response.tokenId)）。"
        } catch {
            isError = true
            feedbackMessage = error.localizedDescription
        }
    }
}
