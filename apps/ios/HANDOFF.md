# Issue #240 iOS移行: Mac への引き継ぎ書

作成: 2026-10-25、更新: 2026-10-31（Mac 側）。Mac 側で進めた画面実装（Phase 3〜5）の結果と、残っている作業をまとめた引き継ぎ書です。
担当や実装状態が変わったときは「2. 現在の状態」と「4. Linux 側の作業終了後の実装境界」を更新します。

## 0. 前提（必ず読む）

- 移植時の参照実装は基準タグ内の `apps/pwa`。基準 tag は `pwa-swift-migration-baseline`（main `ae8c9b6`、push 済み）。
- 見た目・文言・導線・表示条件を PWA どおりに再現する。「iOS らしく」「モダンに」を理由に変えない。
- 例外は **Liquid Glass（iOS 26）** だけ。適用するのは下部ナビ、シートの枠、浮いたボタン、toast/banner、ナビゲーションバー。行・金額・状態色・カテゴリ色・文言・内容の余白は PWA のまま。deployment target は iOS 26.0。
- 作業ルールの正本は `apps/ios/AGENTS.md`（PR #278 で追加）。リポジトリ直下の `AGENTS.md` / `CONTRIBUTING.md` にも従う（main への直接 push・マージ禁止、PR まで）。
- 再現できなかった点とその代替は、PR 本文の「PWA との差分」にすべて書く。最後にまとめて利用者へ報告するので省略しない。

## 1. Mac の環境準備

画面実装は **PR #283 マージ後の `main`** から始める。#278〜#282 はマージ済み。#283 は端末内 DB・`.kmb` 取り込みとロジックの永続化を統合する。旧統合ブランチ `feature/ios-screens-base` は使わない。

```sh
xcode-select -p          # Xcode 26 以上
brew install xcodegen gh pnpm node
gh auth login
git clone https://github.com/RyoyaYahagi/KakeiMatch.git && cd KakeiMatch
git fetch origin && git switch main && git pull --ff-only
# PR #283 がマージ済みであることを確認する
# 参照スクショ・fixture は #279 で main に追加済み
cd apps/ios && xcodegen generate && open KakeiMatch.xcodeproj
```

画面 PR は #283 マージ後の `main` から作業 branch を切り、base も `main` にする。参照スクショは既存のものを使い、画面実装と無関係に更新しない。

### 1.1 Apple の署名とネイティブ認証の有効化（Mac で最初に行う）

利用者は Apple Developer Program に登録済み。Team ID は `2L6CD9CNHL`、Bundle ID は `jp.kakeimatch.ios`。

1. Xcode で `KakeiMatch` target の Signing & Capabilities を開き、Team に `2L6CD9CNHL` を選ぶ。署名は `project.yml` の `DEVELOPMENT_TEAM: $(KM_DEVELOPMENT_TEAM)` で外から渡す設計なので、Team ID を `project.yml` へ書かず、`xcodegen generate` 前に `export KM_DEVELOPMENT_TEAM=2L6CD9CNHL` するか Xcode の設定で選ぶ。
2. App ID `jp.kakeimatch.ios` は 2026-10-28 に App Store Connect API で登録済み（名前 `KakeiMatch`、リソース ID `7LL94P2KDH`、platform `UNIVERSAL`）。Associated Domains の capability は有効化済み。Xcode で **Associated Domains**（`webcredentials:kakeimatch.yhgry.workers.dev`。`KM_NATIVE_HOST` から生成される）を確認する。App Attest は App Store Connect API の capability 種別にはなく、App ID 側での有効化は不要。署名時にプロファイルへ entitlement が入るが、KakeiMatch のプロファイルは未作成のため、初回の実機署名で entitlement を確認する。
3. **App ID Prefix**（seedId）は `2L6CD9CNHL` と確認済み。
4. 本番 Worker のビルド変数に `NATIVE_APP_ID=2L6CD9CNHL.jp.kakeimatch.ios` を登録する。2026-10-28 に利用者の承認を得て、Mac から下のコマンドで登録済み。これで `NATIVE_APP_TEAM_ID`・`NATIVE_APP_ORIGIN`・`NATIVE_APP_RP_ID`・`NATIVE_APP_ATTEST_ENVIRONMENT` と合わせて 5 つがそろった。値を変えるときは本番の設定変更なので、実行前に利用者の承認を取る。

   ```sh
   # 本番 Worker `kakeimatch` のビルドトリガー: dd4b3c09-9880-47c0-850c-bc30ce881bc5
   cd "$(git rev-parse --show-toplevel)/workers/ai-gateway"
   npm exec -- cf builds triggers environment-variables upsert dd4b3c09-9880-47c0-850c-bc30ce881bc5 \
     --body '{"NATIVE_APP_ID":{"value":"<App ID Prefix>.jp.kakeimatch.ios","is_secret":false}}'
   ```

5. ビルド変数は次のビルドで反映される。main へ次の PR がマージされるのを待つか、`cf builds create dd4b3c09-9880-47c0-850c-bc30ce881bc5`（body の形は `cf schema builds create` で確認）で再ビルドする。
6. 反映後に `curl https://kakeimatch.yhgry.workers.dev/api/native/config` が `available:true`、`/.well-known/apple-app-site-association` が 200 で `webcredentials.apps` に `<App ID Prefix>.jp.kakeimatch.ios` を含むことを確認する。
7. 署名済みの実機で、App Attest によるゲスト利用、AI 読み取り、失効を確認する（Passkey によるログイン画面は S6 で撤去した）（Simulator は App Attest 非対応なので、クラウド機能が拒否され端末内機能は動くことを確認する）。この確認は利用者が行い、結果は Issue #240 にコメントする。`KMNativeAPIHost` は `Config/Info-*.plist` の `$(KM_NATIVE_HOST)` が生成plistへ展開されるため、実機ビルドで生成plistの値を確認する。

ローカルで生成済みのprojectから確認する場合（CIはビルド成果物を共有してテストを分割する。詳細とartifactの取得方法は `README.md` の「生成・ビルド・テスト」を参照。simulator 名は `xcrun simctl list devices available` で実在するものを使う）:

```sh
xcodebuild -project apps/ios/KakeiMatch.xcodeproj -scheme KakeiMatch \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

旧 PWA を横に並べる場合は、作業ツリーを基準タグへ切り替えてから以下の旧手順を使う（Mac の WebKit で `pnpm --dir apps/pwa screenshots:migration` を撮り直すと iPhone に近い基準になる。6 節参照）:

```sh
pnpm install --frozen-lockfile
pnpm --dir apps/pwa dev          # Safari / Playwright で 390x844 表示
```

参照スクショは `docs/screenshots/migration/<画面>/<状態>-<light|dark>.png`、状態一覧は同じ場所の `README.md`、操作と identifier の対応は `flows.md`。

## 2. 現在の状態（PR の地図）

| 内容 | branch | PR | 担当 | 状態 |
| --- | --- | --- | --- | --- |
| 土台: XcodeGen・App shell・DesignSystem・共通部品・ios.yml | `feature/ios-foundation` | #278 | Linux | マージ済み |
| Phase 0: PWA 参照スクショ・fixture.json・synthetic.kmb・flows.md | `test/pwa-migration-screenshots` | #279（main 起点） | Linux | マージ済み。27状態×light/dark 54枚 |
| ドメインモデル・Repository protocol・fixture 注入 | `feature/ios-domain` | #280（#278 上） | Linux | マージ済み |
| 明細 CSV・MoneyForward CSV 解析 | `feature/ios-statement-parsers` | #281（#280 上） | Linux | マージ済み・TS テスト対応表あり |
| 照合・重複検出・カテゴリ学習・定期・予算のロジック | `feature/ios-reconciliation` | #282（#280 上） | Linux | マージ済み・golden 273 件 TS と一致 |
| 端末内 DB（SQLite）・PWA `.kmb` 取り込み | `feature/ios-local-store` | #283 | Linux | マージ済み。設計は `docs/DATA_LAYER.md` |
| 画面実装の統合土台 | #283 マージ後の `main` | #283 | Linux | `feature/ios-screens-base` は使わない |
| iOS 専用バックアップの書き出し・復元 | `feature/ios-backup-export` | #284 | Linux | マージ済み。専用`.kmib`の書き出し・iOS間復元・原本同梱を追加。iOS→PWA書き出しは提供しない。詳細は `docs/DATA_LAYER.md` |
| Worker API クライアント（Gemini のレシート・給与・カテゴリ分類は Worker 経由） | `feature/ios-api-client` | #287 | Linux | マージ済み。typed通信・応答検証・Keychain・給与画像マスキング。native API adapter・App Attest 実装とstubテストを追加（Passkey 関連は S6 で撤去）。Workerとの契約は `../../docs/NATIVE_APP_AUTH.md`。署名済み実機から実Workerへの通信は未確認。`docs/API_LAYER.md` |
| Worker のネイティブ認証境界（専用 session・AASA・App Attest。Passkey は S7 で撤去） | `feature/ios-native-auth` | #292 | Linux | マージ済み・本番デプロイ済み。本番 D1 に migration 0018 適用済み。`NATIVE_APP_ID` は 2026-10-28 に登録済み。次の本番ビルドで反映される。反映後に 1.1 節 6 番で確認する |
| ロジックと DB のつなぎ込み（照合結果・学習履歴・定期処理済み日の保存） | `feature/ios-local-store` | #283 | Linux | schema v2・再open・両実装共通テストを追加 |
| Home | `feature/ios-home` | #295 | **Mac** | マージ済み（`be4a1df`） |
| 照合バッジと shell | `fix/ios-shell-review-badge` | #300 | **Mac** | マージ済み（`8ab3b14`） |
| 記録一覧 | `feature/ios-records` | #301 | **Mac** | マージ済み（`a15b0c8`） |
| 設定・テーマ | `feature/ios-settings`, `feature/ios-settings-shell` | #303, #305 | **Mac** | マージ済み（PWA準拠の設定、テーマ）。画面ロックは利用者の決定で後のPRにより削除 |
| 明細照合（CSV取り込み・判断履歴） | `feature/ios-reconciliation` | #304 | **Mac** | マージ済み |
| 手入力（支出・収入・振替） | `feature/ios-entry` | #307 | **Mac** | マージ済み |
| レシート登録（撮影・AI読み取り・警告確認・台帳登録） | `feature/ios-receipt` | #308 | **Mac** | マージ済み。撮影画像の新規保存と未完成入力の下書き保存は #331 で接続 |
| 予算 | `feature/ios-budget` | #309 | **Mac** | マージ済み |
| 問い合わせ | `feature/ios-contact`, `feature/ios-contact-diagnostics` | #310, #320 | **Mac** | マージ済み。同意時の診断情報添付まで接続 |
| 定期登録（追いつき履歴を含む） | `t3/ios-recurring-registration`, `t3/ios-recurring-catch-up` | #312, #315 | **Mac** | マージ済み |
| 品目一覧・カテゴリ修正 | `t3/receipt-items-category-correction` | #314 | **Mac** | マージ済み |
| カテゴリ / 支払元管理 | `t3/category-payment-source-management` | #316 | **Mac** | マージ済み |
| バックアップ / 復元 | `feature/ios-backup-screen-v2` | #317 | **Mac** | マージ済み（`.kmib` 書き出し、`.kmb` / `.kmib` 復元） |
| MoneyForward CSV 取り込み | `feature/ios-moneyforward-v2` | #318 | **Mac** | マージ済み |
| 画面13: 給与明細 | `feature/ios-payroll` | #319 | **Mac** | マージ済み（`e31be35`）。収入入力導線、AI読取、確認、手取り収入と内訳snapshotの一括保存 |
| 記録一覧の口座導線と削除取り消しのタブ横断表示 | `feature/ios-shell-account-undo` | #321 | **Mac** | マージ済み（`b403b3c`）。「口座・残高を見る」から設定の支払元・口座へ遷移し、取り消し通知は shell が保持してタブを移っても10秒表示 |
| 登録済みレシートの品目カテゴリ編集・画像拡大 | `feature/ios-receipt-item-category-edit` | #323 | **Mac** | マージ済み（`bfa5848`） |
| Visual regression（PWA と iOS のスクショ比較・差分 artifact） | `feature/ios-visual-regression` | #325 | **Mac** | マージ済み（`e91a9db`）。`ios` job の main push・手動実行で `ios-visual-regression` artifact を生成。差分率による合否判定はしない |
| Home の表示集計を Repository の1回の取得にまとめる | `feature/ios-home-summary-repository` | #326 | **Mac** | マージ済み（`6cbccec`）。`transactions.homeDashboard(month:today:)` で収支・予算・要確認・カテゴリ内訳をまとめて取得 |
| ローカル Simulator の JavaScriptCore クラッシュ修正 | `fix/ios-local-jsc-crash` | #328 | **Mac** | マージ済み（`fc4decd`）。原因と回避策は `docs/LOCAL_SIMULATOR_JSC.md` |
| 記録詳細の給与内訳 | `feature/ios-payroll-breakdown-detail` | #327 | **Mac** | マージ済み（`ce8afb3`）。登録済み給与の収入記録で、登録時に確認した内訳を折りたたみ表示 |
| AI 応答 schema 検証の監査 | `feature/ios-ai-response-validation` | #330 | **Mac** | マージ済み（`6aec4d6`）。レシート・分類・給与の3応答は `KMAPIShapes` で検証済みと確認し、不正応答の拒否テストを追加 |
| `.kmb` の有効 schedule と MoneyForward 履歴の投影 | `feature/ios-kmb-schedules-mf-history` | #333 | **Mac** | マージ済み（`66401c2`）。基本形 schedule を native 定期へ、旧 MoneyForward 履歴を native へ投影。複雑な schedule は取り込み全体を拒否 |
| 設定（ログイン・利用状況） | `feature/ios-native-auth-ui` | #322 | **Mac** | マージ済み（`bf2277a`）。S6（#456）で画面から撤去済み。撤去前の機能は初回Passkeyログイン・招待コード登録・Passkey追加/一覧/削除・ゲスト開始・AI利用回数・ログアウト・Cloud account削除。実機のPasskey / App Attestは未検証 |
| ネイティブ認証文書の更新 | `docs/native-app-auth-ios-ui` | #329 | **Mac** | マージ済み（`b6f047c`）。`docs/NATIVE_APP_AUTH.md` を #322 の画面と `KMNativeAPIHost` 注入に合わせて更新 |
| Dynamic Type 対応 | `feature/ios-dynamic-type` | #334 | **Mac** | マージ済み（`2ba3521`）。標準はPWAの固定サイズ、拡大時だけ `@ScaledMetric` で比例拡大。アクセシビリティXLをUIテストで確認 |
| 複数 scene の profile 排他と古い profile 書込み拒否 | `feature/ios-profile-exclusivity` | #332 | **Mac** | マージ済み（`69a11e1`）。`KMSerialQueue` で全操作を直列化し、COMMIT直前に `active.json` を再検査して `staleProfile` を返す |
| レシート撮影画像の新規保存と未完成入力の下書き保存 | `feature/ios-receipt-image-draft` | #331 | **Mac** | マージ済み（`e5166ec`）。撮影直後に原本を保存し、下書きを350msのdebounceで保存・再open時に復元 |

2026-10-31 時点で、3 節の画面はすべて main にマージ済みです。残る作業は 6 節の実機確認と、取り込み・Dynamic Type の未検証範囲です。

## 3. 画面ごとの実装（すべてマージ済み）

3 節の画面はすべて main にマージ済みです。以下は当時の進め方と完了条件の記録で、新しい画面を追加するときの基準として残します。

進め方は 1 画面 1 PR。`Features/<Name>/<Name>View.swift` を変更する。shell・共通部品を変えたいときは別の小さな PR に分ける。

| 順 | 画面 | 読む PWA ソース（`apps/pwa/src/`） | 参照スクショ |
| --- | --- | --- | --- |
| 1 | Home | `local-monthly-dashboard.ts`, `home-attention.ts`, `local-ui.ts`, `style.css` | `migration/home/*`, `docs/screenshots/apricot-home-*` |
| 2 | 記録一覧 | `records-list.ts`, `record-row.ts`, `local-transaction-search-ui.ts`, `inline-record-editor.ts` | `migration/records/*` |
| 3 | 手入力（支出・収入・振替・カテゴリシート・繰り返し） | `entry-form.ts`, `entry-recurrence.ts`, `category-picker.ts`, `local-transaction-ui.ts` | `migration/entry/*`, `apricot-entry-*` |
| 4 | レシート登録（撮影・AI 読み取り・全体・品目・警告） | `local-receipts.ts`, `receipt-reading-progress.ts`, `receipt-warnings.ts`, `receipt-image-viewer.ts`, `financial-image.ts` | `migration/receipt/*` |
| 5 | 品目一覧 / カテゴリ修正 | `local-receipts.ts`, `category-picker.ts`, `local-category-learning.ts` | `apricot-entry-items-375.png` |
| 6 | 明細照合 | `reconciliation-ui.ts`, `reconciliation-review.ts`, `local-statements.ts`, `statement-download-help.ts` | `migration/reconciliation/*` |
| 7 | 定期登録 | `local-recurring-ui.ts` | `migration/recurring/*` |
| 8 | 予算 | `local-monthly-budgets.ts`, `local-monthly-budget-service.ts` | `migration/budget/*` |
| 9 | カテゴリ / 支払い元管理 | `local-master-ui.ts`, `local-account-ui.ts`, `local-category-rules-ui.ts` | `migration/masters/*` |
| 10 | 設定（テーマ含む） | `settings-ui.ts`, `theme-settings.ts` | `migration/settings/*` |
| 11 | 問い合わせ | `contact-ui.ts`, `contact-diagnostics.ts` | `migration/contact/*` |
| 12 | バックアップ / 復元 | `local-backup-ui.ts` | `migration/backup/*` |
| 13 | 給与明細 | `payroll-ui.ts` | 既存 `docs/screenshots` を確認 |
| 14 | MoneyForward CSV 取り込み | `moneyforward-ui.ts` | 既存 `docs/screenshots` を確認 |

13・14 は Issue の画面リストに無いが、利用者の指示（2026-10-25）で第一段階の対象に含める。端末間同期（PWA の `device-link*.ts`）は利用者の決定（2026-10-26）で iOS 版では作らない。設定画面にある同期への入口も出さない。

バックアップ画面（12）は「PWA の `.kmb` を取り込む」と「iOS 用バックアップの書き出し・復元」を扱う。iOS → PWA の書き出しは作らない（利用者決定 2026-10-26）ので、PWA の画面にある書き出しの文言は iOS 用バックアップの説明に置き換え、差分として PR に書く。


各画面 PR の完了条件（Issue #240 Phase 3 より）:

- fixture.json と同じデータで表示できる（`-UITestFixture <name>` と `KMFixturePreview`。4 節）
- 文言・画面遷移・主な余白/サイズ/色/角丸が PWA と一致
- Light / Dark、safe area、横スクロールなし、44pt 以上のタップ領域、長い文字列で崩れない
- 参照スクショと同じ状態の iOS スクショを撮って並べて比べ、PR 本文に両方の画像と差分一覧を載せる
- `accessibilityIdentifier` は flows.md の表に合わせる
- XCUITest に、その画面の主要フローを 1 本以上
- ios.yml の CI と既存の `ci` check が成功

## 4. Linux 側の作業終了後の実装境界

- 2026-10-29 の利用者確認では、Linux 側は PR #294 のマージ後に作業しておらず、今後の作業予定もない。以後は `Data/`・`API/` を含む iOS の実装・変更を Mac 側で進めてよい。画面からは `@Environment(\.repositories)` の `KMRepositories` 経由で使う。
- 全 protocol は `@MainActor async throws`。返る値は snapshot なので、保存後に再取得する。通常起動は SQLite（`KMSQLiteStore`）、`-UITestFixture <name>` と Preview（`KMFixturePreview("migration") { HomeView() }`）は in-memory。fixture 名と内容は README の Data 節。
- fixture の「今日/今月」は `repositories.referenceDate` を使い、端末の実時計を使わない。
- Home は `transactions.homeDashboard(month:today:)` の1回で、「確認すること」の箱を出すかの判断と最大3行（件数は画面に出さない）、カテゴリ内訳、予算の日の目盛りまで取得する。表示用の計算は `Data/Aggregation/HomeAggregation.swift` にあり、Viewで再計算しない。`today` は `repositories.referenceDate` から渡す。
- 照合・重複検出・状態遷移・カテゴリ学習・定期・予算の計算は `Data/{Reconciliation,CategoryLearning,Recurring,Budget}/` にある。View に計算を書かない。照合の全操作は SQLite に接続済みで、run 入力 snapshot・候補却下・別名・取消履歴も再起動後に残る。カテゴリ学習は `saveCategoryObservation` で確認履歴を保存し、`categoryRules` で導出結果を取得する。レシート登録成功後、画面モデルが `KMCategoryLearningService.observation` で確認履歴を導出し、既存 Repository へ保存する。定期は `previewRecurringCatchUp` で未登録日を計算し、`saveRecurringForCatchUp` で自動実行せず予定を保存した後、`catchUpRecurring(id:dates:through:at:)` で選択日の取引・処理済み記録・生成履歴を一括保存する。`runRecurring(through:at:)` は保存済みの `nextDate` 以降を自動登録し、過去分の選択で飛ばした日を後から生成しない。予算設定も永続化済み。定期の生成snapshot/未編集分の取消/編集行の保持/自動到来分の処理も接続済み。`saveRecurring(_:at:)` にfixture時計を渡し、家計簿を開く時/復元後には `runRecurring(through:at:)` を呼ぶ。自動登録OFFでも追いつき登録可能。旧 v1/v2/v3 DB は v4 へ移行し、旧 run は表示を維持するが操作前に再照合する。
- 取引の書き込みは `Data/Ledger` に接続済み。手入力/振替は `saveManual` / `saveTransfer`（新規id:nil・編集は既存ID）。同一importedIdの同値再送は同じID、異値は既存保持でエラー。編集は既存importedId/cleared/reconciled、振替の対IDを維持する。支払先はmasterへ保存し、取引と同じtransactionで確定する。
- レシートは下書きの `saveReceipt` 後、`receipts.registerReceipt(id:at:)` で確認値を台帳へ登録する。編集は `editReceipt(id:value:expectedUpdatedAt:at:)`。子の合計検証・値引き/外税の按分・単一/分割の組み替えをViewで行わない。画像あり0円も扱う。登録済みsnapshotを `saveReceipt` で直接置換しない。画像の新規保存は `receipts.saveReceiptImage(data:contentType:replacingReceiptId:at:)`、未完成入力の下書きは `saveReceiptDraft` / `receiptDraft` で接続済み。登録後のカテゴリ学習は `KMCategoryLearningService.observation` と `categoryLearning.saveCategoryObservation` を使う。
- レシート分類では `categoryLearning.categoryRules()` の品目規則を店規則より優先して適用し、未解決の品目 index だけを `KMWorkerAPI.classify(..., itemIndexes:)` に渡す。登録後は画面モデルが確認値から学習観測を導出し、既存 Repository へ保存する。
- 削除は `transactions.deleteTransaction(id:expected:at:)` → `KMTransactionDeletion`。root/振替対/分割親子と関連レシート状態を一括で削除印にし、画像/品目/確認値は保持する。履歴IDで `undoTransactionDeletion(id:at:)` を呼ぶと10秒未満に同じIDで戻る。`transactionDeletions()` は再open後も取得できる。表示と期限の管理はshellの `KMDeletionNoticeModel` が持ち、別タブでも期限まで表示し、起動時は最新の未期限切れを復元する。旧 `deleteTransaction(id:)` も同じ削除処理だがUndoの戻り値はない。schema v1/v2/v3はv4へ移行し、編集/削除履歴は`.kmib`にも残る。
- 明細は `statements.importStatement(data:provider:at:)` で原本/履歴/行を一括保存。取り込み時に支出取引は作らず、サービスとCSVだけで受け付ける。再取り込みは判断を保ち、欠けた行だけ回復する。
- MoneyForwardは `StatementRepository` の `previewMoneyForward` → `importMoneyForward`。カテゴリ/口座の一括対応と候補へのkeep/separate判断を渡す。`moneyForwardHistory` / `moneyForwardRules` / `undoMoneyForward` を利用する。CSV原本は保存しない。失敗時は全体rollbackなので同じbatch IDで再送する。
- 口座の `createAccount(_:startingBalanceYen:startingDate:)` は開始残高を日付付きで計上。通常の `saveAccount` は残高を上書きせず、残高0円だけ利用終了可能（空口座も再開可能）。表示残高は今日まで、固定日は `accounts(asOf:includeClosed:)`。カテゴリは使用中削除を拒否し非表示を案内。グループhiddenも選択可否へ反映。グループ編集画面はPWAにないので追加しない。
- 定期取消は `recurringGenerations(scheduleId:)` → `undoRecurringGeneration(id:dates:at:)`。dates:nilなら未編集生成行だけ取消、編集行と独立した手入力は保持。日付配列なら選択行のsnapshotを再検査。取消済み日を再生成しない。
- 対象はKakeiMatch画面の操作結果。Actual専用rule/CRDTは再実装しない。`.kmb` の基本形scheduleはnative定期へ、旧PWAのMoneyForward履歴はnativeの移行履歴へ取り込み時に投影する（元記録はprovenanceに保持）。複雑なscheduleは取り込み全体を拒否する。詳細/テスト対応は `docs/DATA_LAYER.md`「書き込みの意味論」を参照する。
- `.kmb` 取り込みは `repositories.localStore` の `importBackup(from:)` / `returnToPreviousProfile()`。画面は利用者確認、security-scoped URL、エラー表示、成功後の再取得を担当する。
- APIは `KMWorkerAPI` actorのasync/awaitを使う。native modeはOrigin/Cookieを送らず `/api/native/*` 専用境界を使う。`.existingWorkerCompatibility` は旧Web API向けの明示オプションで、アプリ真正性の証明ではない。既存WebのOrigin/CSRF条件は変更しない。`KM_NATIVE_HOST` はbundleのAPI hostと `webcredentials:` entitlementの両方に使い、previewでは同じbuild settingをpreview hostへ上書きする。`project.yml` の `INFOPLIST_FILE`（`Config/Info-*.plist`）が `KMNativeAPIHost` を生成plistへ展開する（`INFOPLIST_KEY_` はcustom keyを反映しないため使わない。ビルドの後段で注入するとplist生成の順序次第で消えるため、plist生成そのものに含める）。App Attest非対応時はクラウド機能を拒否し、端末内機能は継続する。設定の「ログイン・利用状況」（初回Passkeyログイン・招待登録・Passkey管理）は S6 で撤去した。ゲスト開始はレシート読み取り前の確認へ接続している。実Worker・実Passkey・実App Attest・実機での `KMNativeAPIHost` 注入は未検証で、署名済み実機での確認は利用者が行う。診断recorderは問い合わせの同意時に動作する。音声の録音・文字起こしは作らない（利用者決定、2026-10-30）。契約と未検証範囲は `../../docs/NATIVE_APP_AUTH.md` / `docs/API_LAYER.md`。
- `readReceipt`は元画像を保持する責任を持たない。画面/Repository側で保存してから呼ぶ。給与は `KMMaskedPayrollImage.prepare` に利用者指定マスクと確認を渡し、同じ画像を見せて同意を取る。送信失敗・画面移動時の給与画像破棄も画面側で行う。contactのflowIdは結果不明時に勝手に再発行しない。
- 金額は Int（円）。日付は Asia/Tokyo を明示。表示用フォーマットは DesignSystem / Components の既存関数を使い、画面ごとに作らない。

## 5. 実装担当（モデル）の割り振り

- どのモデルがどの作業を担当するかは、利用者がその都度指示する。固定の割り振りは置かない。

## 6. 再現できない可能性が高い点（判明しているもの）

- **iOS → PWA 書き出しは提供しない（利用者決定、2026-10-26）。iOS のバックアップは iOS 同士でのみ復元できる。** PWA → iOS は既存の `.kmb` 取り込みを使う。

- **iOS の問い合わせに音声入力（録音・文字起こし）は作らない（利用者決定、2026-10-30）。** 設定行の「声でも送れます」と、問い合わせ画面の音声の文言・ボタンも表示しない。文章での送信だけを提供する。

- `docs/screenshots/migration` の参照スクショは Linux の Chromium で撮影しており、PWA の `--font-body`（-apple-system / Hiragino）と `--font-num`（ui-monospace / SF Mono）が代替フォントで描かれている。iPhone 上の PWA とは字形・字幅が違うので、iOS との比較ではレイアウト・色・余白・文言を見て、字形の差は無視する。Mac では `pnpm --dir apps/pwa screenshots:migration` を Playwright の WebKit で実行し直すと iPhone に近い基準を作れる（Mac 側で最初にやるとよい）

最後に利用者へまとめて報告するため、見つけたら PR に追記する。

- iOS → PWA の書き出しは提供しない（利用者決定 2026-10-26）。PWA の `.kmb` は iOS へ一方向に取り込める。iOS のバックアップは iOS 同士でのみ復元できる
- 端末間同期は iOS 版では作らない（利用者決定 2026-10-26）
- 認証: iOS native APIはWebのOrigin/Cookieを送らず、専用session/token境界を使う。旧WebのOrigin/CSRF検査を緩めない。Worker側のendpoint契約と未確認項目は `../../docs/NATIVE_APP_AUTH.md` に記載する。
- Cloud Passkey（S6 で撤去）: `ASAuthorizationPlatformPublicKeyCredentialProvider`、App Attest、`webcredentials:` entitlementを使うstub差し替え可能なAPI層を追加。previewは `KM_NATIVE_HOST` でAPI URLとAssociated Domainsを同時に切り替える。`KMNativeAPIHost` は `project.yml` の `INFOPLIST_FILE`（`Config/Info-*.plist`）が生成plistへ展開する。実端末のPasskey、App Attest、Associated Domains、署名済みentitlement、`KMNativeAPIHost` の注入とWorker統合は未検証で、署名済み実機での確認は利用者が行う。初回登録・ログイン・Passkey追加/一覧/削除・ログアウトの画面導線は設定の「ログイン・利用状況」に実装し、stubとXCUITestで確認した。
- ゲスト: Turnstileへのnative fallbackはせず、App Attest assertionから専用guest sessionを作る契約。端末合言葉はKeychain、native AI tokenはopaqueな短期値をメモリだけに保持し、30秒の期限余裕で更新する。App Attest非対応時も端末内利用は継続する。詳細・endpoint schemaは `../../docs/NATIVE_APP_AUTH.md` / `docs/API_LAYER.md`。
- 送信前画像: 通常レシートはPWAどおり元JPEG/PNG/WebPを送るため、HEIC変換や自動メタデータ除去を保証しない。給与だけは1800px以下への縮小・黒塗り・JPEG再描画を提供し、マスキングの指指定・同意チェック・送信後の画像破棄は `Features/Payroll` で接続済み。
- Dynamic Type: `KMTypography` は標準（Large）でPWAの固定サイズを保ち、拡大設定だけ `@ScaledMetric` で比例拡大する。SimulatorのアクセシビリティXL（AX3）は `DynamicTypeLayoutTests` で確認済み。実機、AX5までの全画面、ダーク外観のアクセシビリティサイズ、VoiceOver、横向きは未検証。
- `.kmb` 取り込み: PWAの基本形scheduleはnative定期へ、旧MoneyForward履歴はnativeの履歴へ投影する。複雑なActual schedule（可変金額・終了条件・休日調整・複数条件）は取り込み全体を拒否する（黙って落とさないための意図的な制約）。実機・実PWAで作成したschedule付き`.kmb`での手動確認はしていない。
- 複数scene: iPadの複数ウィンドウは有効で、全sceneが同じ `KMSQLiteStore` を共有する。`KMSerialQueue` で直列化し、profile切替後の古い書込みは `staleProfile` で拒否する。実機iPadでの複数ウィンドウ手動操作、大容量DBでの待機時間、強制終了時の挙動は未検証。profile切替後に他sceneが保持する表示snapshotは自動更新されない。
- レシート画像の保存・下書き: 撮影/写真選択の直後に原本を保存し、未完成入力は350msのdebounceで保存・再open時に復元する。署名済み実機のカメラ撮影・写真ライブラリ権限拒否・HEIC等の各形式、6 MiB超10 MiB以下の画像、実端末での再起動後の下書き復元、SQLiteの空き容量不足時の挙動は未検証。

- `.xcodeproj` はコミットせず、XcodeGen の `project.yml` から生成する（Issue の想定構成との差）
- Liquid Glass の枠部分は PWA と見た目が変わる（利用者の希望による意図的な差）
- フォントの描画・行間はブラウザーと完全一致しない可能性がある。PWA の金額は等幅フォント表示なので、iOS でも等幅（monospaced digits ではなく等幅書体）で合わせる
- CI の Simulator（iPhone 17）は幅 402pt、PWA の参照スクショは 390px。折り返し位置の差は幅の違いを考慮して判断する
- PWA 固有の機能（Service Worker 更新通知、ホーム画面追加の案内）は iOS ネイティブの同等機能（App Store 更新など）で代替が必要
