# App Privacy（収集データ型の正本）

iOSアプリが `PrivacyInfo.xcprivacy` の `NSPrivacyCollectedDataTypes` と App Store Connect の「Appのプライバシー」で申告する内容の正本。プライバシーポリシーの文面も、この表と矛盾させない。

`apps/ios/KakeiMatch/PrivacyInfo.xcprivacy` とこの文書の「申告する収集データ型」の表は、`scripts/check-privacy-manifest.mjs` が機械的に突き合わせる（CIの `ci` で実行）。収集の実態を変えるときは、先にこの文書を直し、マニフェストを合わせる。

## 方針

- 申告は安全側に倒す。AIで処理する中身（画像・レシートの内容・カテゴリ名）は、ゲートウェイが保存しなくても「収集する」と申告する。外部のAI（Google Gemini）へ送る時点で、開発者側の外へ出るため。
- 目的はすべて `App Functionality`（アプリの機能を動かすため）。広告・分析・商品のパーソナライズには使わない。
- トラッキングはしない。`NSPrivacyTracking` は `false`、`NSPrivacyTrackingDomains` は空。
- 外部の送り先は、自分たちのゲートウェイ（Cloudflare Workers、`kakeimatch.yhgry.workers.dev`）と、そこから先の Google Gemini だけ。

- `NSPrivacyTracking`: `false`

## 申告する収集データ型

`linked` は「利用者のIDにひも付けて収集するか」。`tracking` は常に `false`。表の最初の4列は照合スクリプトが読むので、列の順と書式（バッククォートで囲んだ識別子、`true` / `false`）を変えない。

| 型（Appleの識別子） | linked | tracking | 目的 | 中身 | 実態の裏付け |
|---|---|---|---|---|---|
| `NSPrivacyCollectedDataTypeUserID` | `true` | `false` | `NSPrivacyCollectedDataTypePurposeAppFunctionality` | ゲスト利用者ID | `POST /api/native/guest` がゲスト用の利用者IDを発行する（`workers/ai-gateway/src/native-auth.ts`、`native_app_keys.guest_user_id`）。利用状況の画面に「サポートID」として表示する（`GET /api/ai/usage` の `supportId`）。 |
| `NSPrivacyCollectedDataTypeDeviceID` | `true` | `false` | `NSPrivacyCollectedDataTypePurposeAppFunctionality` | App Attestの鍵IDと証明 | `POST /api/native/attest` で鍵ID・公開鍵・証明のレシートを送り、`native_app_keys` に保存する。AI呼び出しの前にアプリ本体であることを確かめるのに使う。 |
| `NSPrivacyCollectedDataTypeProductInteraction` | `true` | `false` | `NSPrivacyCollectedDataTypePurposeAppFunctionality` | AIの利用回数（日・月の件数） | `ai_receipt_flows` に利用者IDごとの処理の記録を残して件数を数え、、上限の判定と `GET /api/ai/usage` の表示に使う。 |
| `NSPrivacyCollectedDataTypePhotosorVideos` | `false` | `false` | `NSPrivacyCollectedDataTypePurposeAppFunctionality` | レシート画像 | 端末内で個人情報をマスキング（`KMVisionRedactor`）した画像を `POST /api/ai/gemini` で送る。利用者が設定の「レシートのマスキング」をオフにした場合は、マスキングせず、メタデータ除去のみの画像を送る（既定はオン）。ゲートウェイは画像を保存せず、Geminiへの要求は `store: false`。 |
| `NSPrivacyCollectedDataTypeOtherFinancialInfo` | `false` | `false` | `NSPrivacyCollectedDataTypePurposeAppFunctionality` | 給与明細画像 | マスキング済みであること（`maskingConfirmed: true`）を条件に、`POST /api/ai/payroll` で送る。保存せず、Geminiへの要求は `store: false`。 |
| `NSPrivacyCollectedDataTypePurchaseHistory` | `false` | `false` | `NSPrivacyCollectedDataTypePurposeAppFunctionality` | レシートの中身（店名・合計・品目名と金額） | カテゴリ分類のため `POST /api/ai/jev` で送る。ゲートウェイは中身を保存せず、記録するのはトークン数と費用の概算だけ（`ai_provider_cost_events`）。Geminiの `/v1beta/decisions` への要求には `store` の指定が無く、保持の扱いはGoogle側の規定による。 |
| `NSPrivacyCollectedDataTypeOtherUserContent` | `false` | `false` | `NSPrivacyCollectedDataTypePurposeAppFunctionality` | 元のカテゴリ名とカテゴリ候補 | カテゴリの提案のため `POST /api/ai/category-suggestion`（と `/api/ai/jev` の `categories`）で送る。保存しない。 |

`linked` が `false` の4型は、中身を利用者IDと結ぶ形で保存しない（要求の処理が終われば、ゲートウェイには残らない）。ただし、同じ要求は利用者IDつきのセッションで届くため、処理中と、件数・費用の記録は利用者IDに結びつく。この点は、ポリシー文面にも「送信するが保存しない」と書く。

## 申告しないもの

| 項目 | 申告しない理由 |
|---|---|
| IPアドレス | 日ごとにHMAC化（東京の暦日を鍵に含める）した値だけを、ゲストの1日あたりの作成数の制限に使う。元のアドレスは保存せず、日をまたいで結べず、位置の推定にも使わない。型（Coarse Location など）には当たらない。ポリシー文面には書く。 |
| 課金（Purchase History の課金分） | StoreKitの購入同期（`POST /api/native/storekit/transactions`）はサンドボックスとXcodeのテストに限る（`KMStoreKitSandboxUI` が `NO` の提出用ビルドでは動かない）。本番の課金を始めるときに、この文書とマニフェストへ追加する。 |
| サポートへの問い合わせ | アプリ内の問い合わせは、メールアプリを開く `mailto:` のリンクだけ。アプリは文面も診断内容も送らない（診断内容は、利用者が手でコピーして貼る）。ゲートウェイの問い合わせ経路（`/api/contact`）はウェブ版のもので、iOSアプリは呼ばない。 |
| パスキー・アカウント | `/api/native/passkey/*`・`/api/native/account/*` はゲートウェイ側で退役済み（410）。 |
| クラッシュ・性能・分析のデータ | 取得しない。分析・広告のSDKは入れていない（Swiftの依存は `ZIPFoundation` だけ、`apps/ios/project.yml`）。 |

## 実態を変えるとき

1. 送信・保存するものが増える、または変わるときは、先にこの文書の表と「申告しないもの」を直す。
2. `PrivacyInfo.xcprivacy` を合わせる。`node scripts/check-privacy-manifest.mjs` が一致を確かめる。
3. App Store Connect の申告と、公開中のプライバシーポリシー（アプリ情報のリンク先）を合わせる。これは提出の直前に人が行う。
4. 提出用ビルドは `apps/ios/scripts/verify-build-flavor.sh` が、ビルド成果物の `PrivacyInfo.xcprivacy` がリポジトリのものと一致することを確かめる。
