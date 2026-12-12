import SwiftUI

/// 設定画面から開く AI リレー連携ハブ画面
struct KMRelayHubView: View {
    var onBack: () -> Void
    @Environment(\.repositories) private var repositories
    @State private var configStore = KMRelayConfigurationStore.shared
    @State private var permissionStore = KMRelayPermissionStore.shared
    @State private var coordinator = KMRelayApprovalCoordinator.shared
    @State private var trashService = KMRelayTrashRetentionService.shared
    @State private var subpage: Subpage = .root
    @State private var showConsentSheet = false
    @State private var showRevokeConfirm = false
    @State private var statusMessage: String?

    private enum Subpage: Equatable {
        case root
        case setup
        case permissions
        case audit
        case diagnostics
    }

    var body: some View {
        Group {
            switch subpage {
            case .root:
                hubRoot
            case .setup:
                KMRelaySetupWizardView(onBack: { subpage = .root })
            case .permissions:
                KMRelayPermissionsView(onBack: { subpage = .root })
            case .audit:
                KMRelayAuditHistoryView(onBack: { subpage = .root })
            case .diagnostics:
                KMRelayDiagnosticsView(onBack: { subpage = .root })
            }
        }
        .sheet(isPresented: $showConsentSheet) {
            KMRelayConsentSheet(
                relayEndpoint: configStore.relayBaseURLString,
                deploymentMode: configStore.deploymentMode,
                onAccept: {
                    permissionStore.grantConsent()
                    showConsentSheet = false
                    Task {
                        if let baseURL = configStore.validatedRelayBaseURL {
                            try? await KMRelayAPIClient.shared.syncPermissions(
                                baseURL: baseURL,
                                authToken: configStore.readAuthToken(),
                                consentEnabled: true,
                                killSwitch: permissionStore.killSwitchEnabled,
                                permissions: permissionStore.permissionsPayloadForRelay()
                            )
                        }
                        if let repositories {
                            _ = await KMRelaySnapshotPusher.shared.pushIfNeeded(repositories: repositories, force: true)
                        }
                    }
                },
                onDecline: { showConsentSheet = false }
            )
        }
        .alert("同意を撤回して連携を解除しますか？", isPresented: $showRevokeConfirm) {
            Button("同意を撤回・データ削除", role: .destructive) {
                Task {
                    await coordinator.revokeConsentAndDeleteRelayData()
                    statusMessage = "同意を撤回し、リレー上のデータを削除しました。"
                }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("リレーへの送信を即時停止し、リレー上のスナップショット・未処理コマンド・結果データを削除します。すべての能力は「不可」にリセットされます。")
        }
    }

    private var hubRoot: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space4) {
            HStack {
                Button("戻る") { onBack() }
                    .buttonStyle(KMButtonStyle(role: .text))
                Spacer()
            }

            Text("AI リレー連携")
                .font(KMTypography.body(22, weight: .black))
                .foregroundStyle(KMColor.text)

            Text("iPhone アプリ本体を真実源としたまま、薄いリレー経由で AI アシスタントからの読み取り・承認付き書き込みを行います。")
                .font(KMTypography.body(14))
                .foregroundStyle(KMColor.muted)

            if let statusMessage {
                KMBanner(status: .success, title: statusMessage, detail: nil)
            }

            if permissionStore.killSwitchEnabled {
                KMBanner(
                    status: .danger,
                    title: "キルスイッチが有効です",
                    detail: "外部からのすべての読み取り・書き込みが遮断されています。"
                )
            }

            // 状態サマリー
            VStack(alignment: .leading, spacing: KMSpacing.space2) {
                statusRow(label: "接続先", value: configStore.isPaired ? configStore.relayBaseURLString : "未設定")
                statusRow(label: "配置モード", value: configStore.deploymentMode.displayName)
                statusRow(label: "明示的同意", value: permissionStore.consentEnabled ? "有効" : "オフ（既定）")
                statusRow(label: "有効な能力", value: "\(permissionStore.enabledCapabilitiesCount) / \(KMRelayCapability.allCases.count)")
                statusRow(label: "承認待ち", value: "\(coordinator.pendingItems.count) 件")
            }
            .padding(KMSpacing.space3)
            .background(KMColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))

            if !coordinator.pendingItems.isEmpty {
                Button("承認待ちの操作を確認する（\(coordinator.pendingItems.count) 件）") {
                    coordinator.isApprovalSheetPresented = true
                }
                .buttonStyle(KMButtonStyle(role: .primary))
            }

            // メニュー
            VStack(spacing: 0) {
                hubButton(title: "接続セットアップ", detail: configStore.isPaired ? "ペアリング済み" : "未設定") {
                    subpage = .setup
                }
                Divider()
                hubButton(title: "権限とキルスイッチ", detail: "\(permissionStore.enabledCapabilitiesCount) 能力有効") {
                    subpage = .permissions
                }
                Divider()
                hubButton(title: "接続診断・スナップショット", detail: configStore.lastSnapshotPushedAt != nil ? "送信済み" : "未送信") {
                    subpage = .diagnostics
                }
                Divider()
                hubButton(title: "監査履歴", detail: "\(KMRelayAuditLogStore.shared.entries.count) 件") {
                    subpage = .audit
                }
            }
            .background(KMColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))

            // ゴミ箱（30日保持）
            let activeTrash = trashService.activeItems()
            if !activeTrash.isEmpty {
                VStack(alignment: .leading, spacing: KMSpacing.space2) {
                    Text("リレー削除ゴミ箱（30日保持）")
                        .font(KMTypography.body(14, weight: .bold))
                        .foregroundStyle(KMColor.text)
                    ForEach(activeTrash) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.primaryTransaction?.payeeName ?? entry.primaryTransaction?.date.rawValue ?? "取引")
                                    .font(KMTypography.body(14, weight: .medium))
                                Text("\(entry.transactions.count) 行・削除日 \(entry.deletedAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(KMTypography.note)
                                    .foregroundStyle(KMColor.muted)
                            }
                            Spacer()
                            Button("復元") {
                                guard let repositories else { return }
                                Task {
                                    do {
                                        try await trashService.restore(id: entry.id, into: repositories.transactions)
                                        statusMessage = "ゴミ箱から取引を復元しました。"
                                    } catch {
                                        statusMessage = error.localizedDescription
                                    }
                                }
                            }
                            .buttonStyle(KMButtonStyle(role: .secondary))
                        }
                        .padding(.vertical, KMSpacing.space1)
                    }
                }
                .padding(KMSpacing.space3)
                .background(KMColor.surface)
                .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))
            }

            // 同意の有効化／撤回
            if permissionStore.consentEnabled {
                Button("同意を撤回してリレーデータを削除") {
                    showRevokeConfirm = true
                }
                .buttonStyle(KMButtonStyle(role: .destructive))
            } else {
                Button("明示的同意を確認して連携を有効化") {
                    showConsentSheet = true
                }
                .buttonStyle(KMButtonStyle(role: .primary))
            }
        }
        .accessibilityIdentifier("relay.hub")
    }

    private func statusRow(label: String, value: String) -> some View {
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

    private func hubButton(title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(KMTypography.text)
                    .foregroundStyle(KMColor.text)
                Spacer()
                Text(detail)
                    .font(KMTypography.body(13))
                    .foregroundStyle(KMColor.muted)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(KMColor.muted)
            }
            .padding(KMSpacing.space3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
