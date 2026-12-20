import SwiftUI

enum KMEntryDestination: String, CaseIterable {
    case receipt, photo, expense, income, transfer, payroll
    var title: String {
        switch self {
        case .receipt: "レシートを撮る"
        case .photo: "写真から"
        case .expense: "支出を手入力"
        case .income: "収入"
        case .transfer: "口座間の振替"
        case .payroll: "給与明細から入力"
        }
    }
    var hint: String {
        switch self {
        case .receipt: "写真を残して、品目まで読み取れます"
        case .photo: "保存したレシート"
        case .expense: "レシートなし"
        case .income: "給与明細の撮影・臨時収入"
        case .transfer: "現金の引き出しなど"
        case .payroll: "写真を読み取り、手取りを収入に登録します"
        }
    }
    var icon: String {
        switch self { case .receipt, .payroll: "camera"; case .photo: "image"; case .expense: "pencil"; case .income: "income"; case .transfer: "transfer" }
    }
}

/// Capture is the primary entry, manual spending the second, and the photo picker is an outlined-free text action.
struct RecordChooserView: View {
    let choose: (KMEntryDestination) -> Void
    /// A quiet warning only when at most one AI read remains. Manual entry never needs AI.
    var aiQuota: KMNativeAuthPresentation.ChooserQuota? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            entry(.receipt, hint: "品目まで読み取れます", primary: true)
            entry(.expense, hint: "レシートがないとき")
            Button { choose(.photo) } label: {
                HStack(spacing: KMSpacing.space2) {
                    KMIcon(name: "image", size: 20)
                    Text("保存した写真から選ぶ")
                }
                .frame(maxWidth: .infinity, minHeight: KMLayout.minimumHit)
            }
            .buttonStyle(KMButtonStyle(role: .text))
            .accessibilityIdentifier("chooser.photo")

            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: KMSpacing.space2) { income; transfer }
            } else {
                HStack(spacing: KMSpacing.space2) { income; transfer }
            }
            if let aiQuota {
                Text(aiQuota.remainingText)
                    .font(KMTypography.note)
                    .foregroundStyle(KMColor.muted)
                    .accessibilityIdentifier("chooser.aiRemaining")
                if let notice = aiQuota.limitNotice {
                    Text(notice)
                        .font(KMTypography.note).foregroundStyle(KMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chooser.aiLimitNotice")
                }
            }
        }
    }

    private var income: some View { entry(.income, hint: KMEntryDestination.income.hint, compact: true) }
    private var transfer: some View { entry(.transfer, hint: KMEntryDestination.transfer.hint, compact: true) }

    private func entry(_ destination: KMEntryDestination, hint: String, primary: Bool = false, compact: Bool = false) -> some View {
        Button { choose(destination) } label: {
            HStack(spacing: primary ? KMSpacing.space4 : KMSpacing.space2) {
                KMIcon(name: destination.icon, size: primary ? 28 : 20)
                    .foregroundStyle(primary ? KMColor.onPrimary : KMColor.primary)
                    .frame(width: primary ? 52 : 24, height: primary ? 52 : 24)
                    .background(primary ? KMColor.primary : Color.clear, in: RoundedRectangle(cornerRadius: KMRadius.md))
                VStack(alignment: .leading, spacing: KMSpacing.space1) {
                    Text(destination.title)
                        .font(KMTypography.body(primary ? 18 : 16, weight: .bold))
                        .foregroundStyle(KMColor.text)
                    Text(hint).font(KMTypography.note).foregroundStyle(KMColor.muted)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if !compact { KMIcon(name: "chevronRight").foregroundStyle(KMColor.muted) }
            }
            .padding(primary ? KMSpacing.space4 : KMSpacing.space3)
            .frame(maxWidth: .infinity, minHeight: primary ? 84 : compact ? 56 : 64)
            .background(KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.lg))
            .overlay { RoundedRectangle(cornerRadius: KMRadius.lg).stroke(KMColor.border, lineWidth: 1).allowsHitTesting(false) }
            .contentShape(RoundedRectangle(cornerRadius: KMRadius.lg))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(destination.title)
        .accessibilityIdentifier("chooser." + destination.rawValue)
    }
}
