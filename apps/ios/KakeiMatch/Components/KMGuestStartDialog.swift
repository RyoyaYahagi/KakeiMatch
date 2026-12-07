import SwiftUI

/// PWA `guest-ai.ts` bot-check dialog. App Attest has no widget to render, so the check starts as soon as
/// the dialog appears; "やめる" stays available while it runs. Shared by every screen that can be the first AI use.
struct KMGuestStartDialog: View {
    let identifierPrefix: String
    let cancel: () -> Void
    let start: () async -> Void

    var body: some View {
        ZStack {
            KMColor.scrim.ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { cancel() }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: KMSpacing.space3) {
                Text(KMNativeAuthPresentation.guestStartTitle)
                    .font(KMTypography.body(20, weight: .bold))
                    .foregroundStyle(KMColor.text)
                    .accessibilityAddTraits(.isHeader)
                Text(KMNativeAuthPresentation.guestStartMessage)
                    .font(KMTypography.text)
                    .foregroundStyle(KMColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                // PWA keeps a 65pt widget slot here; App Attest has no UI, so a spinner occupies the same space.
                ProgressView()
                    .tint(KMColor.primary)
                    .frame(maxWidth: .infinity, minHeight: 65)
                    .accessibilityLabel(KMNativeAuthPresentation.guestStartProgress)
                Button(KMNativeAuthPresentation.guestStartCancel) { cancel() }
                    .buttonStyle(KMButtonStyle(role: .secondary, width: .intrinsic))
                    .accessibilityIdentifier("\(identifierPrefix).guestStartCancel")
            }
            .padding(KMSpacing.space5)
            .frame(maxWidth: 420, alignment: .leading)
            .background(KMColor.surface, in: RoundedRectangle(cornerRadius: KMRadius.xl))
            .overlay {
                RoundedRectangle(cornerRadius: KMRadius.xl).strokeBorder(KMColor.border, lineWidth: 1)
            }
            .padding(.horizontal, KMSpacing.space4)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityIdentifier("\(identifierPrefix).guestStart")
        }
        .task { await start() }
    }
}
