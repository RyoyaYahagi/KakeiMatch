import SwiftUI

/// 明示的同意シート（送信先・送信範囲・既定オフ・撤回時即時停止＆リレーデータ削除を明示）
struct KMRelayConsentSheet: View {
    let relayEndpoint: String
    let deploymentMode: KMRelayDeploymentMode
    let onAccept: () -> Void
    let onDecline: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: KMSpacing.space4) {
                    Text("AI リレー連携への明示的同意")
                        .font(KMTypography.body(20, weight: .black))
                        .foregroundStyle(KMColor.text)

                    Text("この機能は既定でオフです。明示的に同意した場合のみ、選択したリレーへ最小化データを送信します。")
                        .font(KMTypography.body(14))
                        .foregroundStyle(KMColor.muted)

                    consentCard(
                        title: "送信先（リレー）",
                        lines: [
                            "エンドポイント: \(relayEndpoint.isEmpty ? "未設定（セットアップで指定）" : relayEndpoint)",
                            "配置モード: \(deploymentMode.displayName)",
                            deploymentMode.requiresE2EE
                                ? "暗号化: AES-256-GCM による端末間暗号化（E2EE）必須"
                                : "暗号化: 自宅ホスト配置（E2EE は任意設定）"
                        ]
                    )

                    consentCard(
                        title: "送信範囲（最小化スナップショット）",
                        lines: [
                            "・口座一覧（名称・残高・予算内外・閉鎖状態）",
                            "・カテゴリ一覧（ID・名称・収支区分・グループ・表示順）",
                            "・取引データ（日付・金額・口座・支払先・カテゴリ・メモ・分割明細）",
                            "・月次収支サマリー（収入・支出・カテゴリ別集計）",
                            "※レシート原本画像や明細原本ファイルは送信しません。"
                        ]
                    )

                    consentCard(
                        title: "権限と撤回時の扱い",
                        lines: [
                            "・同意直後も全 13 能力は「不可（denied）」のまま開始します。必要な能力だけを個別に許可してください。",
                            "・取引の編集・削除は常に「承認制（Face ID 必須）」が上限です。",
                            "・いつでも同意を撤回でき、撤回時は送信を即時停止し、リレー上のキャッシュ・コマンド・結果データを即時削除します。"
                        ]
                    )

                    VStack(spacing: KMSpacing.space2) {
                        Button("上記を確認し、同意して有効化する") {
                            onAccept()
                        }
                        .buttonStyle(KMButtonStyle(role: .primary))

                        Button("同意しない（オフのままにする）") {
                            onDecline()
                        }
                        .buttonStyle(KMButtonStyle(role: .secondary))
                    }
                }
                .padding(KMSpacing.space4)
            }
            .background(KMColor.bg)
            .navigationTitle("データ送信の同意")
            .navigationBarTitleDisplayMode(.inline)
        }
        .accessibilityIdentifier("relay.consentSheet")
    }

    private func consentCard(title: String, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: KMSpacing.space2) {
            Text(title)
                .font(KMTypography.body(14, weight: .bold))
                .foregroundStyle(KMColor.text)
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .font(KMTypography.body(13))
                    .foregroundStyle(KMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(KMSpacing.space3)
        .background(KMColor.surface)
        .clipShape(RoundedRectangle(cornerRadius: KMRadius.md))
    }
}
