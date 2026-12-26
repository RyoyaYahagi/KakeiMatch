import SwiftUI

struct KMReceiptImageCleanupView: View {
    let onBack: () -> Void
    var onImagesCleaned: () -> Void = {}
    @Environment(\.repositories) private var repositories
    @State private var model = KMReceiptImageCleanupModel()
    @State private var showsConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space3) {
            backButton
            Text(KMReceiptImageRetentionPolicy.screenTitle)
                .font(KMTypography.heading)
                .foregroundStyle(KMColor.text)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("cleanup.title")

            if model.isLoading {
                ProgressView("写真の件数を確認しています。")
                    .accessibilityIdentifier("cleanup.loading")
            } else {
                summarySection
                actionSection
            }

            if let status = model.statusMessage {
                Text(status)
                    .font(KMTypography.note)
                    .foregroundStyle(KMColor.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cleanup.status")
            }

            if let error = model.errorMessage {
                Text(error)
                    .font(KMTypography.note)
                    .foregroundStyle(KMColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cleanup.error")
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cleanup.screen")
        .task { await model.load(repositories) }
        .alert(KMReceiptImageRetentionPolicy.confirmTitle, isPresented: $showsConfirmation) {
            Button(KMReceiptImageRetentionPolicy.cancelActionTitle, role: .cancel) {}
            Button(KMReceiptImageRetentionPolicy.confirmActionTitle, role: .destructive) {
                Task {
                    let changed = await model.removeRegisteredImages(repositories, confirmed: true)
                    if changed { onImagesCleaned() }
                }
            }
        } message: {
            Text(KMReceiptImageRetentionPolicy.confirmMessage(
                count: model.summary.registeredCount,
                totalBytes: model.summary.registeredTotalBytes
            ))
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

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            if model.summary.hasDeletableImages {
                Text("登録済みの写真：\(model.summary.registeredCount)件（約\(KMReceiptImageRetentionPolicy.formatBytes(model.summary.registeredTotalBytes))）")
                    .font(KMTypography.body(17, weight: .bold))
                    .foregroundStyle(KMColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cleanup.summary")
                Text("更新前などに登録したレシートの写真が端末に残っています。削除しても、金額・お店の名前・品目などの家計簿データはそのまま残ります。")
                    .font(KMTypography.text)
                    .foregroundStyle(KMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("削除できる登録済みのレシート写真はありません。")
                    .font(KMTypography.body(17, weight: .bold))
                    .foregroundStyle(KMColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cleanup.summary")
                Text("これから登録するレシートの写真は、登録ができた時点でアプリから自動で削除されます。")
                    .font(KMTypography.note)
                    .foregroundStyle(KMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.summary.unregisteredCount > 0 {
                Text(KMReceiptImageRetentionPolicy.unregisteredNote(
                    count: model.summary.unregisteredCount,
                    totalBytes: model.summary.unregisteredTotalBytes
                ))
                .font(KMTypography.note)
                .foregroundStyle(KMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, KMSpacing.space1)
                .accessibilityIdentifier("cleanup.unregisteredNote")
            }

            Text("写真アプリ（カメラロール）や、カード明細の記録は消えません。")
                .font(KMTypography.note)
                .foregroundStyle(KMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, KMSpacing.space1)
        }
        .padding(.vertical, KMSpacing.space3)
        .overlay(alignment: .top) { Rectangle().fill(KMColor.border).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(KMColor.border).frame(height: 1) }
    }

    private var actionSection: some View {
        Button {
            showsConfirmation = true
        } label: {
            Text(model.isDeleting ? "削除しています…" : KMReceiptImageRetentionPolicy.bulkButtonTitle)
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(KMButtonStyle(role: .destructive))
        .disabled(!model.summary.hasDeletableImages || model.isDeleting)
        .accessibilityIdentifier("cleanup.deleteButton")
    }
}
