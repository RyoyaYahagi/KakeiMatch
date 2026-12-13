import SwiftUI

/// 実差分表示＋Face ID 単一／バッチ承認・却下シート
struct KMRelayApprovalSheet: View {
    @Environment(\.repositories) private var repositories
    @Environment(\.dismiss) private var dismiss
    @State private var coordinator = KMRelayApprovalCoordinator.shared
    @State private var selectedIds: Set<String> = []
    @State private var diffsByCommandId: [String: KMRelayDiffSummary] = [:]

    private var displayedItems: [KMRelayPendingItem] {
        coordinator.activeApprovalSession?.items ?? []
    }

    private var selectedDigests: [String: KMRelayApprovalDigest] {
        guard let session = coordinator.activeApprovalSession else { return [:] }
        var result: [String: KMRelayApprovalDigest] = [:]
        for item in session.items where selectedIds.contains(item.id) {
            if let digest = session.digestsByCommandId[item.id] {
                result[item.id] = digest
            }
        }
        return result
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: KMSpacing.space4) {
                    if let error = coordinator.lastErrorMessage {
                        KMBanner(status: .danger, title: "承認エラー", detail: error)
                    }

                    if coordinator.newlyArrivedCountDuringSession > 0 {
                        VStack(alignment: .leading, spacing: KMSpacing.space2) {
                            KMBanner(
                                status: .warning,
                                title: "新しい操作が \(coordinator.newlyArrivedCountDuringSession) 件届いています",
                                detail: "表示中の選択には自動追加されません。内容を確認する場合は一覧を更新してください。"
                            )
                            Button("一覧を更新して新着を確認") {
                                coordinator.reloadApprovalSession()
                                selectedIds = []
                                Task { await rebuildDiffs() }
                            }
                            .buttonStyle(KMButtonStyle(role: .secondary))
                        }
                    }

                    if displayedItems.isEmpty {
                        Text("承認待ちの操作はありません。")
                            .font(KMTypography.body(14))
                            .foregroundStyle(KMColor.muted)
                            .padding(.vertical, KMSpacing.space6)
                    } else {
                        HStack {
                            Text("承認する操作を選択し、Face ID で承認または却下してください。")
                                .font(KMTypography.body(13))
                                .foregroundStyle(KMColor.muted)
                            Spacer()
                            Button(selectedIds.count == displayedItems.count ? "全解除" : "全選択") {
                                if selectedIds.count == displayedItems.count {
                                    selectedIds = []
                                } else {
                                    selectedIds = Set(displayedItems.map(\.id))
                                }
                            }
                            .font(KMTypography.body(12, weight: .bold))
                        }

                        ForEach(displayedItems) { item in
                            pendingCard(item)
                        }
                    }
                }
                .padding(KMSpacing.space4)
            }
            .background(KMColor.bg)
            .navigationTitle("AI 操作の承認（\(displayedItems.count) 件）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") {
                        coordinator.closeApprovalSheet()
                        dismiss()
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let session = coordinator.activeApprovalSession, !displayedItems.isEmpty {
                    let digests = selectedDigests
                    VStack(spacing: KMSpacing.space2) {
                        Button("Face ID で選択中 \(digests.count) 件を承認して適用") {
                            guard let repositories, !digests.isEmpty else { return }
                            Task {
                                _ = await coordinator.approve(
                                    sessionId: session.id,
                                    selectedDigests: digests,
                                    repositories: repositories
                                )
                                selectedIds.subtract(digests.keys)
                            }
                        }
                        .buttonStyle(KMButtonStyle(role: .primary))
                        .disabled(coordinator.isLoading || coordinator.isAuthenticating || digests.isEmpty)

                        Button("選択中（\(digests.count) 件）を却下") {
                            guard !digests.isEmpty else { return }
                            Task {
                                _ = await coordinator.reject(
                                    sessionId: session.id,
                                    selectedDigests: digests
                                )
                                selectedIds.subtract(digests.keys)
                            }
                        }
                        .buttonStyle(KMButtonStyle(role: .destructive))
                        .disabled(coordinator.isLoading || coordinator.isAuthenticating || digests.isEmpty)
                    }
                    .padding(KMSpacing.space4)
                    .background(KMColor.surface)
                }
            }
            .task {
                if coordinator.activeApprovalSession == nil && !coordinator.pendingItems.isEmpty {
                    coordinator.openApprovalSheet()
                }
                selectedIds = []
                await rebuildDiffs()
            }
            .onChange(of: coordinator.activeApprovalSession?.id) { _, _ in
                selectedIds = []
                Task { await rebuildDiffs() }
            }
            .onDisappear {
                coordinator.closeApprovalSheet()
            }
        }
        .accessibilityIdentifier("relay.approvalSheet")
    }

    private func pendingCard(_ item: KMRelayPendingItem) -> some View {
        let diff = diffsByCommandId[item.id]
        let isSelected = selectedIds.contains(item.id)

        return VStack(alignment: .leading, spacing: KMSpacing.space2) {
            HStack(alignment: .top) {
                Button {
                    if isSelected {
                        selectedIds.remove(item.id)
                    } else {
                        selectedIds.insert(item.id)
                    }
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? KMColor.primary : KMColor.muted)
                        .font(.title3)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 2) {
                    Text(diff?.title ?? item.envelope.capability?.displayName ?? item.envelope.type)
                        .font(KMTypography.body(15, weight: .bold))
                        .foregroundStyle(diff?.isDestructive == true ? KMColor.danger : KMColor.text)
                    if let subtitle = diff?.subtitle {
                        Text(subtitle)
                            .font(KMTypography.body(13))
                            .foregroundStyle(KMColor.muted)
                    }
                }
                Spacer()
            }

            if let warning = diff?.duplicateWarning {
                KMBanner(status: .warning, title: "重複の可能性があります", detail: warning.message)
            }

            if let changes = diff?.changes, !changes.isEmpty {
                VStack(alignment: .leading, spacing: KMSpacing.space1) {
                    ForEach(changes) { change in
                        HStack(alignment: .top) {
                            Text(change.label)
                                .font(KMTypography.body(12, weight: .bold))
                                .foregroundStyle(KMColor.muted)
                                .frame(width: 88, alignment: .leading)
                            if let before = change.before, let after = change.after {
                                Text("\(before) → \(after)")
                                    .font(KMTypography.body(13))
                                    .foregroundStyle(KMColor.text)
                            } else if let after = change.after {
                                Text(after)
                                    .font(KMTypography.body(13))
                                    .foregroundStyle(KMColor.text)
                            } else if let before = change.before {
                                Text(before)
                                    .font(KMTypography.body(13))
                                    .foregroundStyle(KMColor.danger)
                            }
                            Spacer()
                        }
                    }
                }
            }

            if let splits = diff?.splits, !splits.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("分割明細（\(splits.count) 件）")
                        .font(KMTypography.body(12, weight: .bold))
                        .foregroundStyle(KMColor.muted)
                    ForEach(splits) { split in
                        HStack {
                            Text(split.categoryLabel)
                                .font(KMTypography.body(12))
                            if let memo = split.memo, !memo.isEmpty {
                                Text("(\(memo))")
                                    .font(KMTypography.body(12))
                                    .foregroundStyle(KMColor.muted)
                            }
                            Spacer()
                            Text(split.amountLabel)
                                .font(KMTypography.number(12, weight: .medium))
                        }
                    }
                }
                .padding(KMSpacing.space2)
                .background(KMColor.bg)
                .clipShape(RoundedRectangle(cornerRadius: KMRadius.sm))
            }

            if let notes = diff?.notes {
                ForEach(notes, id: \.self) { note in
                    Text("・\(note)")
                        .font(KMTypography.note)
                        .foregroundStyle(KMColor.muted)
                }
            }
        }
        .padding(KMSpacing.space3)
        .background(KMColor.surface)
        .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))
    }

    private func rebuildDiffs() async {
        guard let repositories else { return }
        let transactions = (try? await repositories.transactions.transactions(
            matching: KMTransactionQuery(limit: nil, includeIncomingTransfers: true)
        )) ?? []
        let accounts = (try? await repositories.accounts.accounts(includeClosed: true)) ?? []
        let categories = (try? await repositories.categories.categories(includeHidden: true)) ?? []
        let budgetSettings = try? await repositories.budgets.budgetSettings()
        let sessionItems = displayedItems
        let allPending = sessionItems.map(\.envelope)

        var built: [String: KMRelayDiffSummary] = [:]
        for item in sessionItems {
            built[item.id] = KMRelayDiffBuilder.build(
                envelope: item.envelope,
                transactions: transactions,
                accounts: accounts,
                categories: categories,
                budgetSettings: budgetSettings,
                pendingEnvelopes: allPending
            )
        }
        diffsByCommandId = built
    }
}
