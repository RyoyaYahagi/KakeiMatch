import SwiftUI

/// リレー連携の監査履歴一覧画面
struct KMRelayAuditHistoryView: View {
    var onBack: () -> Void
    @State private var auditLog = KMRelayAuditLogStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space4) {
            HStack {
                Button("戻る") { onBack() }
                    .buttonStyle(KMButtonStyle(role: .text))
                Spacer()
                if !auditLog.entries.isEmpty {
                    Button("履歴を消去") {
                        auditLog.clear()
                    }
                    .buttonStyle(KMButtonStyle(role: .text))
                }
            }

            Text("監査履歴")
                .font(KMTypography.body(22, weight: .black))
                .foregroundStyle(KMColor.text)

            if auditLog.entries.isEmpty {
                Text("まだ監査履歴はありません。")
                    .font(KMTypography.body(14))
                    .foregroundStyle(KMColor.muted)
                    .padding(.vertical, KMSpacing.space4)
            } else {
                VStack(spacing: KMSpacing.space2) {
                    ForEach(auditLog.entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(entry.action)
                                    .font(KMTypography.body(12, weight: .bold))
                                    .foregroundStyle(KMColor.primary)
                                Spacer()
                                Text(entry.timestamp.formatted(date: .abbreviated, time: .shortened))
                                    .font(KMTypography.note)
                                    .foregroundStyle(KMColor.muted)
                            }
                            Text(entry.summary)
                                .font(KMTypography.body(13))
                                .foregroundStyle(KMColor.text)
                            if let type = entry.commandType {
                                Text("種別: \(type) / 状態: \(entry.status)")
                                    .font(KMTypography.note)
                                    .foregroundStyle(KMColor.muted)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(KMSpacing.space3)
                        .background(KMColor.surface)
                        .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))
                    }
                }
            }
        }
        .accessibilityIdentifier("relay.audit")
    }
}
