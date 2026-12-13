import SwiftUI

/// 13 能力の個別権限設定（D1 選択制限＋キルスイッチ）
struct KMRelayPermissionsView: View {
    var onBack: () -> Void
    @Environment(\.repositories) private var repositories
    @State private var permissionStore = KMRelayPermissionStore.shared
    @State private var configStore = KMRelayConfigurationStore.shared
    @State private var coordinator = KMRelayApprovalCoordinator.shared
    @State private var syncError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space4) {
            HStack {
                Button("戻る") { onBack() }
                    .buttonStyle(KMButtonStyle(role: .text))
                Spacer()
            }

            Text("権限とキルスイッチ")
                .font(KMTypography.body(22, weight: .black))
                .foregroundStyle(KMColor.text)

            if let syncError {
                KMBanner(status: .danger, title: "リレー同期エラー", detail: syncError)
            }

            // キルスイッチ
            VStack(alignment: .leading, spacing: KMSpacing.space2) {
                Toggle(isOn: Binding(
                    get: { permissionStore.killSwitchEnabled },
                    set: { enabled in
                        Task {
                            if enabled {
                                await coordinator.activateKillSwitch()
                            } else {
                                permissionStore.setKillSwitch(false)
                                await syncToRelay()
                            }
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("緊急停止（キルスイッチ）")
                            .font(KMTypography.body(15, weight: .bold))
                            .foregroundStyle(KMColor.danger)
                        Text("オンにすると全能力を即時遮断し、承認待ちコマンドを一括拒否します。")
                            .font(KMTypography.note)
                            .foregroundStyle(KMColor.muted)
                    }
                }
                .tint(KMColor.danger)
            }
            .padding(KMSpacing.space3)
            .background(KMColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))

            // 読み取り能力（6種）
            capabilitySection(title: "読み取り能力（6種）", capabilities: KMRelayCapability.readCapabilities)

            // 書き込み能力（7種）
            capabilitySection(title: "書き込み能力（7種）", capabilities: KMRelayCapability.writeCapabilities)

            Button("すべての能力を「不可」にリセット") {
                permissionStore.resetAllToDenied()
                Task { await syncToRelay() }
            }
            .buttonStyle(KMButtonStyle(role: .secondary))
        }
        .accessibilityIdentifier("relay.permissions")
    }

    private func capabilitySection(title: String, capabilities: [KMRelayCapability]) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            Text(title)
                .font(KMTypography.body(14, weight: .bold))
                .foregroundStyle(KMColor.muted)

            VStack(spacing: KMSpacing.space3) {
                ForEach(capabilities) { capability in
                    VStack(alignment: .leading, spacing: KMSpacing.space1) {
                        HStack {
                            Text(capability.displayName)
                                .font(KMTypography.body(15, weight: .bold))
                                .foregroundStyle(KMColor.text)
                            Spacer()
                            if capability.isD1Capped {
                                Text("上限: 承認制")
                                    .font(KMTypography.note)
                                    .foregroundStyle(KMColor.warning)
                            }
                        }
                        Text(capability.summary)
                            .font(KMTypography.note)
                            .foregroundStyle(KMColor.muted)

                        Picker(capability.displayName, selection: Binding(
                            get: { permissionStore.level(for: capability) },
                            set: { newLevel in
                                permissionStore.setLevel(newLevel, for: capability)
                                Task {
                                    await syncToRelay(refreshSnapshot: capability.kind == .read)
                                }
                            }
                        )) {
                            ForEach(capability.selectableLevels) { level in
                                Text(level.displayName).tag(level)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(!permissionStore.consentEnabled || permissionStore.killSwitchEnabled || configStore.pendingRemoteDeletion)
                    }
                    if capability != capabilities.last {
                        Divider()
                    }
                }
            }
            .padding(KMSpacing.space3)
            .background(KMColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))
        }
    }

    private func syncToRelay(refreshSnapshot: Bool = false) async {
        guard !configStore.pendingRemoteDeletion,
              let baseURL = configStore.validatedRelayBaseURL,
              configStore.isPaired
        else { return }
        do {
            try await KMRelayAPIClient.shared.syncPermissions(
                baseURL: baseURL,
                authToken: configStore.readAuthToken(),
                consentEnabled: permissionStore.consentEnabled,
                killSwitch: permissionStore.killSwitchEnabled,
                permissions: permissionStore.permissionsPayloadForRelay(),
                hmacSecret: configStore.readHMACSecret()
            )
            syncError = nil
            if refreshSnapshot, let repositories {
                _ = await KMRelaySnapshotPusher.shared.pushIfNeeded(repositories: repositories, force: true)
            }
        } catch {
            syncError = error.localizedDescription
        }
    }
}
