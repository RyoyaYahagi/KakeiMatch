import SwiftUI

/// リレー URL・配置モード・通知方式・E2EE 鍵・HMAC 鍵・ペアリングトークンを設定するセットアップ画面
struct KMRelaySetupWizardView: View {
    var onBack: () -> Void
    @State private var configStore = KMRelayConfigurationStore.shared
    @State private var permissionStore = KMRelayPermissionStore.shared
    @State private var coordinator = KMRelayApprovalCoordinator.shared

    @State private var draft = KMRelaySetupDraft()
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

            if configStore.pendingRemoteDeletion {
                KMBanner(
                    status: .danger,
                    title: "以前のリレー上のデータ削除が未完了です",
                    detail: "先にリレー管理画面で「削除を再試行」して完了させてから、新しい接続先を設定してください。"
                )
            }

            if let feedbackMessage {
                KMBanner(status: isError ? .danger : .success, title: feedbackMessage, detail: nil)
            }

            VStack(alignment: .leading, spacing: KMSpacing.space3) {
                Text("配置モード")
                    .font(KMTypography.body(13, weight: .bold))
                    .foregroundStyle(KMColor.muted)
                Picker("配置モード", selection: $draft.deploymentMode) {
                    ForEach(KMRelayDeploymentMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                if draft.deploymentMode.requiresE2EE {
                    Text("Cloudflare Workers + D1 配置では snapshot とコマンド・結果の E2EE（AES-256-GCM）が必須です。")
                        .font(KMTypography.note)
                        .foregroundStyle(KMColor.warning)
                }

                labeledField("リレー URL", text: $draft.relayURLInput, placeholder: "https://relay.example.com")
                labeledField("ペアリングトークン", text: $draft.pairingTokenInput, placeholder: "pairing_token_...")
                labeledField("認証トークン（任意）", text: $draft.authTokenInput, placeholder: "Bearer / X-Internal-Auth")
                labeledField(
                    "HMAC 署名シークレット（16文字以上・必須）",
                    text: $draft.hmacSecretInput,
                    placeholder: "リレーと共有する署名シークレット"
                )

                VStack(alignment: .leading, spacing: KMSpacing.space1) {
                    HStack {
                        Text("E2EE 鍵（Base64 32バイト）")
                            .font(KMTypography.body(13, weight: .bold))
                            .foregroundStyle(KMColor.muted)
                        Spacer()
                        Button("新規生成") {
                            draft.e2eeKeyInput = KMRelayCrypto.generateE2EEKeyBase64()
                        }
                        .font(KMTypography.body(12, weight: .medium))
                    }
                    TextField("Base64 鍵", text: $draft.e2eeKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                Text("通知方式")
                    .font(KMTypography.body(13, weight: .bold))
                    .foregroundStyle(KMColor.muted)
                Picker("通知方式", selection: $draft.notificationTransport) {
                    ForEach(KMRelayNotificationTransport.allCases) { transport in
                        Text(transport.displayName).tag(transport)
                    }
                }
                .pickerStyle(.segmented)

                if draft.notificationTransport == .ntfy {
                    labeledField("ntfy サーバー URL", text: $draft.ntfyBaseURLString, placeholder: "https://ntfy.sh")
                    labeledField("ntfy トピック名", text: $draft.ntfyTopic, placeholder: "kakeimatch-your-topic")
                }
            }
            .padding(KMSpacing.space3)
            .background(KMColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))
            .disabled(configStore.pendingRemoteDeletion)

            Button(isWorking ? "ペアリング中..." : "設定を保存してペアリング") {
                Task { await performPairing() }
            }
            .buttonStyle(KMButtonStyle(role: .primary))
            .disabled(isWorking || configStore.pendingRemoteDeletion)
        }
        .onAppear {
            loadInitialDraft()
        }
        .onChange(of: coordinator.pendingPairDeepLink) { _, newRequest in
            if let newRequest {
                draft.applyDeepLink(newRequest)
                coordinator.pendingPairDeepLink = nil
            }
        }
        .onChange(of: draft.relayURLInput) { _, newValue in
            draft.handleRelayURLChanged(newValue)
        }
        .accessibilityIdentifier("relay.setup")
    }

    private func loadInitialDraft() {
        var initial = KMRelaySetupDraft.loaded(
            relayBaseURLString: configStore.relayBaseURLString,
            authToken: configStore.readAuthToken(),
            e2eeKey: configStore.readE2EEKey(),
            hmacSecret: configStore.readHMACSecret(),
            deploymentMode: configStore.deploymentMode,
            notificationTransport: configStore.notificationTransport,
            ntfyBaseURLString: configStore.ntfyBaseURLString,
            ntfyTopic: configStore.ntfyTopic
        )
        if let deepLink = coordinator.pendingPairDeepLink {
            // DeepLink 経由時は既存トークン・E2EE鍵・HMAC鍵を必ずクリアして攻撃ホストへの送信を防ぐ
            initial.applyDeepLink(deepLink)
            coordinator.pendingPairDeepLink = nil
        }
        draft = initial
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
        let validated: KMRelaySetupValidatedInput
        switch draft.validateForSubmission(
            isCurrentlyPaired: configStore.isPaired,
            existingRelayURL: configStore.validatedRelayBaseURL,
            pendingRemoteDeletion: configStore.pendingRemoteDeletion
        ) {
        case .success(let input):
            validated = input
        case .failure(let error):
            isError = true
            feedbackMessage = error.localizedDescription
            return
        }

        // 同一オリジンかつ既にペアリング済みで、ペアリングトークン未入力の場合は設定更新のみ永続化
        guard let pairingToken = validated.pairingToken else {
            configStore.deploymentMode = validated.deploymentMode
            configStore.notificationTransport = validated.notificationTransport
            configStore.ntfyBaseURLString = validated.ntfyBaseURLString
            configStore.ntfyTopic = validated.ntfyTopic
            if let authToken = validated.authToken {
                configStore.saveAuthToken(authToken)
            }
            configStore.saveHMACSecret(validated.hmacSecret)
            if let e2eeKey = validated.e2eeKey {
                configStore.saveE2EEKey(e2eeKey)
            }
            isError = false
            feedbackMessage = "接続先の設定を更新しました。"
            return
        }

        isWorking = true
        defer { isWorking = false }

        // redeemPairing 成功前は configStore / Keychain へ一切永続化しない
        do {
            let response = try await KMRelayAPIClient.shared.redeemPairing(
                baseURL: validated.relayURL,
                token: pairingToken,
                enableConsent: permissionStore.consentEnabled,
                authToken: validated.authToken
            )
            configStore.markPaired(
                relayURL: validated.relayURL,
                tokenId: response.tokenId,
                authToken: validated.authToken,
                hmacSecret: validated.hmacSecret,
                e2eeKey: validated.e2eeKey,
                deploymentMode: validated.deploymentMode,
                notificationTransport: validated.notificationTransport,
                ntfyBaseURLString: validated.ntfyBaseURLString,
                ntfyTopic: validated.ntfyTopic,
                updateSecrets: true
            )
            KMRelayAuditLogStore.shared.record(
                action: "pairing.redeemed",
                status: "paired",
                summary: "リレーとのペアリングを完了しました（\(validated.relayURL.host ?? validated.relayURL.absoluteString)）"
            )
            isError = false
            feedbackMessage = "ペアリングが完了しました（tokenId: \(response.tokenId)）。"
        } catch {
            isError = true
            feedbackMessage = error.localizedDescription
        }
    }
}
