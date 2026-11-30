# KakeiMatch iOS

Issue #240 の Phase 1・2。`apps/pwa` の baseline `pwa-swift-migration-baseline`（`ae8c9b6`）を正解とします。画面ごとの接続状況は [HANDOFF.md](HANDOFF.md) とこのREADMEの各節を参照してください。ホーム、記録一覧、手入力（支出・収入・振替）、レシート登録と品目編集、明細照合、定期登録、予算、カテゴリ / 支払元管理、設定（テーマ・マスタ管理）、問い合わせ（診断情報の添付）、バックアップ / 復元、給与明細、MoneyForward CSV 取り込みを Repository へ接続済みです。記録一覧は検索・詳細・編集・削除/取り消しまで接続しています。給与明細は収入入力から開き、AI読み取り、確認、手取り収入と内訳snapshotの一括保存を接続しています。レシートは撮影・写真選択から AI 読み取り、警告確認、台帳登録まで動き、撮影画像の新規保存と未完成入力の下書き保存も接続済みです。設定の「ログイン・利用状況」は S6 で画面から撤去しました。レシート読み取り前のゲスト確認（App Attest）は残ります。記録一覧とレシート詳細の接続範囲は下の「記録一覧の接続範囲」を参照してください。画面用ドメイン型、Repository protocol、メモリ上のfixture、月次集計を用意しています。通常起動は端末内SQLiteへ永続保存します。PWAの `.kmb` 取り込みと変更前profileへの切り戻しに加え、iOS専用`.kmib`の書き出し・iOS同士の復元をData層に用意しています。設定の「バックアップと復元」画面から `.kmib` の書き出しと `.kmb` / `.kmib` の復元を利用できます。iOSからPWAへの書き出しは提供しません。給与明細の画像は端末に保存せず、既存の `/api/ai/payroll` typed client を使います。APIクライアントの境界は [API_LAYER.md](docs/API_LAYER.md) にあります。PWA / Worker は変更しません。

## 生成・ビルド・テスト

macOS / Xcode 26以上 / XcodeGen 2.44.1以上を使います。CIと揃える場合はXcode 26.2、iPhone 17 / iOS 26.2を選びます。

ローカルでは対象を指定して `scripts/test-local.sh --only KakeiMatchTests/HomePresentationTests` を実行します。`--only` は複数指定でき、`--skip`、`--device <simulator udid>`、`--derived-data <path>`、`--no-build` も使えます。`--all` を指定すると、`--only` がない場合にscheme内の全テストを実行します。バックアップ・`.kmb` 取り込み系のテストも通常どおり実行対象です。全体の成否はCIで判断します。ローカルSimulatorでJavaScriptCoreごと落ちた事象は [docs/LOCAL_SIMULATOR_JSC.md](docs/LOCAL_SIMULATOR_JSC.md) に記録しています。

FoundationまたはCryptoKitだけで動く計算ロジックは、リポジトリrootで `swift test --package-path apps/ios` を実行します。iOS Simulatorの起動は不要です。Packageのdeployment targetはmacOS 15です。

```sh
brew install xcodegen
sudo xcode-select --switch /Applications/Xcode_26.2.app/Contents/Developer
swift test --package-path apps/ios
cd apps/ios
xcodegen generate
open KakeiMatch.xcodeproj

DESTINATION='platform=iOS Simulator,name=iPhone 17,OS=26.2'
xcodebuild -project KakeiMatch.xcodeproj -scheme KakeiMatch \
  -destination "$DESTINATION" -derivedDataPath DerivedData \
  build-for-testing CODE_SIGNING_ALLOWED=NO
xcodebuild -project KakeiMatch.xcodeproj -scheme KakeiMatch \
  -destination "$DESTINATION" -derivedDataPath DerivedData \
  -only-testing:KakeiMatchTests -resultBundlePath UnitTests.xcresult \
  test-without-building CODE_SIGNING_ALLOWED=NO
xcodebuild -project KakeiMatch.xcodeproj -scheme KakeiMatch \
  -destination "$DESTINATION" -derivedDataPath DerivedData \
  -only-testing:KakeiMatchUITests -parallel-testing-enabled NO \
  -resultBundlePath UITests.xcresult test-without-building CODE_SIGNING_ALLOWED=NO
xcrun xcresulttool export attachments --path UITests.xcresult --output-path /tmp/ios-screenshots
```

構成の正本は [`project.yml`](project.yml) です。Linux上でpbxprojを手書きして不整合を持ち込まないため、XcodeGenで生成する `KakeiMatch.xcodeproj` はgitignoreにしています。署名は既定で無効です。実機で使う場合はローカルの署名設定を指定してください。

[`ios.yml`](../../.github/workflows/ios.yml) はbuild jobでmacOS上のpackageテストをSimulatorなしで実行し、1回の `build-for-testing` の成果物を共有して、最大4つのUIテストshardを並列実行します。Simulatorで動かすSwift Testing（`KakeiMatchTests`）はshard 0がUIテストの前に同じシミュレーターで実行します。別ジョブにするとmacOS runnerの空き待ちとシミュレーターの起動がもう1回ずつ増えるためです。unit testだけが失敗した場合もUIテストは実行します。`ready-to-merge` ラベルのないPull Requestではui-testsが動かず、shard 0も動かないため、同じSwift Testingをbuild jobの末尾で実行します（ビルドの完了後にシミュレーターを起動し、パッケージ化と並行させます）。これで、追加したunit testが通らないままマージされることを防ぎます。ラベルあり・mainへのpush・手動実行では、従来どおりshard 0だけが実行し、二重には実行しません。別の `release-build` jobが署名なしでReleaseをビルドして `scripts/verify-build-flavor.sh` で検査し、Releaseでしか起きないコンパイルエラー（`#if KM_PERSONAL` の囲み漏れなど）をPRで見つけます。Personalのビルドと検査は、mainへのpushと手動実行でだけ行います。シミュレーターはバックグラウンドで起動し、テスト直前に起動完了を待って外観を設定します。最後の `ios` checkは全ジョブの成功を確認します。

UIテストは `scripts/shard-ui-tests.mjs` が `KakeiMatchUITests/*.swift` の `XCTestCase` サブクラスの `test` メソッドを自動検出し、過去の実測時間が長いメソッドから見積時間の短いshard（分割先）へ割り当てます。未計測のメソッドは30秒として扱います。各メソッドがちょうど1回割り当てられることをビルドジョブで検査し、その割り当て（`ui-shards.json`）をテスト成果物と一緒に各shardへ渡します。新しいテストを手作業で一覧に追加する必要はありません。matrixの分割先一覧も同じ割り当て結果から生成します。

Pull Requestでは、変更したファイルに関係するUIテストだけを実行します。起動とタブ移動の確認（`smokeClasses`）は常に実行し、加えて次のものを選びます。

| 変更したファイル | 実行するUIテスト |
|---|---|
| `KakeiMatch/Features/<画面>/` | その画面の `accessibilityIdentifier` を使うテストクラス。使うクラスがなければ全件 |
| `KakeiMatchUITests/<クラス>.swift` | そのクラス。テストクラスを含まない共通ファイルなら全件 |
| `KakeiMatch/{Data,API,Core}/`、`KakeiMatchTests/`、`KakeiMatchCoreTests/`、`test/fixtures/ios-parity/` | 追加なし（unit testは常に全件実行） |
| `*.md`、`scripts/testflight.sh` | 追加なし（これだけの変更ではiOS CI自体が動かない） |
| 上記以外（`App/`、`Components/`、`DesignSystem/`、`project.yml`、`scripts/`、`ios.yml` など） | 全件 |

選んだテストが少なければshardも減らします（1 shardあたり約5分）。画面をまたぐ影響の取りこぼしは、mainへのpushで全件を実行して見つけます。また、画面を開いて参照スクリーンショットを撮るだけのテスト（`shard-ui-tests.mjs` の `screenshotOnly`）もPull Requestでは飛ばします。mainへのpushと手動実行（`gh workflow run ios.yml --ref <branch>`）では全テストを実行し、統合した `ios-reference-screenshots` を作ります。スクリーンショット専用のテストを追加・改名したら `screenshotOnly` も直してください。一覧に存在しないテスト名があるとビルドジョブが失敗します。

artifact（CIの保存成果物）は次のとおりです。

| 名前 | 内容 | 保存期間 |
| --- | --- | --- |
| `ios-test-products` | 実行権限・シンボリックリンクを維持した `DerivedData/Build/Products` のtar。`.xctestrun` とアプリ・テストバンドルを含む | 1日 |
| `ios-build-results-attempt-<N>` | `Build.xcresult` | 14日 |
| `ios-test-results-attempt-<N>` | shard 0がSimulatorで実行したSwift Testingの `UnitTests.xcresult`。PRで成功したときは作らない | 14日 |
| `ios-build-unit-test-results-attempt-<N>` | ラベルのないPRでbuild jobが実行したSwift Testingの `UnitTests.xcresult`。失敗したときだけ作る | 14日 |
| `parity-report-attempt-<N>` | shard 0がSwift Testingの添付から集めた互換性検査のJSON。名前・形式は従来どおり | 14日 |
| `ios-test-results-shard-<S>-attempt-<N>` | 各shardの `UITests.xcresult` とテスト割り当て `shard-tests.txt`。PRで成功したshardは作らない | 14日 |
| `ios-reference-screenshots-shard-<S>-attempt-<N>` | 各shardのPNGと `manifest.json`。PRで成功したshardは作らない | 14日 |
| `ios-startup-shard-<S>-attempt-<N>` | 起動が180秒を超えたshardのシミュレータ・ホストのログ。起動が遅いときだけ作り、PRで成功したときも作る | 14日 |
| `ios-reference-screenshots-attempt-<N>` | 全shardのPNGと統合した `manifest.json`。mainへのpushと手動実行で全テストが成功したときに作成 | 14日 |
| `ios-visual-regression-attempt-<N>` | PWA参照画像とiOSスクリーンショットの並列画像・差分画像・`index.html` / `index.md` / `report.json`。mainへのpushと手動実行で作成 | 14日 |

`<N>` は実行の試行番号（`github.run_attempt`）、`<S>` はshard番号（0〜3）です。`ios-test-products` は接尾辞なしで、1日だけ保存します。

PRの実行でshardが成功したときは、xcresultと参照スクリーンショットを保存しません。失敗したshardは従来どおり保存します。mainへのpushと手動実行は省略しません。

mainへのpushと手動実行で全テストが成功した実行では、`gh run download <run-id> --pattern 'ios-reference-screenshots-attempt-*' -D /tmp/ios-results` で全PNGと統合manifestを取得できます。失敗した実行のスクリーンショットは `gh run download <run-id> --pattern 'ios-reference-screenshots-shard-*' -D /tmp/ios-results` で取得できます。artifactごとのディレクトリを保ち、PNGのUUIDと画面名は同じディレクトリの `manifest.json` で確認します。manifestを上書きするため、複数shardを同じディレクトリへ展開しないでください。失敗したジョブのxcresultと取得できた添付は、PR・main・手動実行のどれでも保存します。

DEBUGビルドだけ `KM_UI_TEST_APPEARANCE=light|dark` を受け付け、UIテストでOS設定を変えずに外観を固定します。通常起動とReleaseはシステム設定に従います。

runnerの公式一覧にmacos-15 / Xcode 26.2 / iOS 26.2 / iPhone 17が掲載されていることを確認して選定しています。[runner-images (2026/10), macOS 15 / Xcode・Installed Simulators]

### TestFlightへの送信

Macで `scripts/testflight.sh` を実行すると、今checkoutしているコードをReleaseでarchiveし、App Store Connect用に書き出してTestFlightへ送信します。マージ前のbranchからも送れます。ビルド番号は実行環境のタイムゾーンにかかわらず、既定で日本時間（`Asia/Tokyo`）の `YYYYMMDDHHMM` を自動生成するため、手で上げる必要はありません。`--build-number` で明示指定することもできます。`--flavor release`（既定）はApp Reviewに提出するビルドで、Muse向けの書き出しを含みません。`--flavor personal` はPersonal構成でarchiveする本人用ビルドで、Muse向けの書き出しを含み、ビルド番号の末尾に `.9`（`YYYYMMDDHHMM.9`）が付きます。どちらもarchive直後、アップロードの前に `scripts/verify-build-flavor.sh` で中身を検査し、合わなければ送信しません。回帰テストはリポジトリrootで `node --test scripts/testflight.test.mjs` を実行します。

```sh
export KM_DEVELOPMENT_TEAM=<Team ID> ASC_KEY_ID=<API key ID> ASC_ISSUER_ID=<Issuer ID>
apps/ios/scripts/testflight.sh             # 送信まで
apps/ios/scripts/testflight.sh --no-upload # ipaの書き出しまで
apps/ios/scripts/testflight.sh --flavor personal # 本人用（Muse書き出しあり、番号は末尾 .9）
```

API keyの `.p8` は `~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8` に置きます。`project.yml` で `ITSAppUsesNonExemptEncryption = NO`（OS標準の暗号だけを使う）を宣言しているので、App Store Connectの処理（通常5〜15分）が終われば輸出コンプライアンスの回答なしで内部テスターへ配られます。PRのCIは署名なしのReleaseビルドまで確認します。署名・書き出し・App Store Connectの受け付け条件で起きる失敗は、このスクリプトで見つかります。

## PWA との Visual regression

`scripts/visual-regression.mjs` は、CIが保存したiOSのスクリーンショットと、PWAの参照スクリーンショット `docs/screenshots/migration/<画面>/<状態>-<light|dark>.png` を同じ状態どうしで並べ、差分画像と一覧をartifact `ios-visual-regression` にまとめます。画素一致を合否にはしません。端末サイズ・フォント・OSの時計やsafe area・Liquid Glassの差は意図的に許容し、見比べるための材料を出す仕組みです。[HANDOFF.md 6節](HANDOFF.md)の方針どおり、字形の差は差分率に含まれます。

`ios` jobはmainへのpushと手動実行（`gh workflow run ios.yml --ref <branch>`）で、4 shardのPNGを統合したあとにこのレポートを作ります。Pull Requestではスクリーンショット専用テストを飛ばすため、レポートも作りません。処理はNodeの標準機能だけで、画像のデコード・拡縮・差分・PNG書き出しは `scripts/visual-regression-png.mjs` にあります。新しいnpm依存はありません。

### 状態の対応づけ

iOS側のXCTAttachment名とPWA参照画像の対応は [`scripts/visual-regression-pairs.json`](scripts/visual-regression-pairs.json) が正本です。キーは添付名から末尾の `-light` / `-dark` を除いたもの、値は `docs/screenshots/migration` からの `<画面>/<状態>` です。たとえば `home-populated-light` は `home/populated` に対応します。

`xcrun xcresulttool export attachments` の `manifest.json` は、添付名を `home-populated-light_0_<UUID>.png` の形で記録します。スクリプトはこの `_0_<UUID>` と拡張子を除いて状態名とテーマを取り出します。拡張子のない添付名（`settings.screen-dark`）は `settings_0_<UUID>.screen-dark` になるため、その形も復元します。表示名がない添付はUUIDのファイル名のままiOSのみとして一覧します。

対応表にないiOSの状態（例: `receipt-warnings`、`records-detail`、`settings-theme`）は「iOSのみ」、対応表はあるが今回の実行で撮れなかった状態は「iOS未取得」、PWAにしかない状態（例: `device-link/initial`、`moneyforward/initial`、`payroll/initial`）は「PWAのみ」として `index.html` / `index.md` に列挙します。状態名を変えたら対応表も更新してください。給与明細の `payroll-initial` はPWAのマスキング画面ではなく確認画面のため、対応表には載せていません。対応先の参照画像が見つからない場合は、誤対応を黙って見逃さずスクリプトが失敗します。

### ローカルでの実行

CIと同じ成果物を得るには、まず全shardのスクリーンショットを取得します。

```sh
gh run download <run-id> --pattern 'ios-reference-screenshots-shard-*' -D /tmp/ios-shards
cd apps/ios
node scripts/visual-regression.mjs \
  --ios /tmp/ios-shards/ios-reference-screenshots-shard-0 \
  --ios /tmp/ios-shards/ios-reference-screenshots-shard-1 \
  --ios /tmp/ios-shards/ios-reference-screenshots-shard-2 \
  --ios /tmp/ios-shards/ios-reference-screenshots-shard-3 \
  --reference ../../docs/screenshots/migration \
  --output /tmp/ios-visual-regression
open /tmp/ios-visual-regression/index.html
```

成功した実行の統合済み成果物を使う場合は `gh run download <run-id> -n ios-reference-screenshots -D /tmp/ios-results` のあと、`--ios /tmp/ios-results` だけを指定します。`--width`（既定390）は比較用に縮小する幅、`--threshold`（既定12）は差分とみなすRGB差の閾値です。出力は次のとおりです。

| パス | 内容 |
| --- | --- |
| `index.html` | 比較カード、差分画像、PWAのみ・iOSのみ・iOS未取得の一覧。ブラウザーでそのまま開ける |
| `index.md` | 同じ内容のMarkdown。PR本文やレビューで使う |
| `report.json` | 比較結果・差分率・元ファイル・テスト識別子の機械可読な一覧 |
| `images/*-side-by-side.png` | 左PWA・右iOSの並列画像（幅390に正規化） |
| `images/*-diff.png` | 差分画像。赤は閾値超え、橙は重なり外。位置ずれも赤になるため合否判定には使わない |
| `images/reference/` / `images/ios-only/` | PWAのみ・iOSのみの状態の画像 |

PWA参照画像はLinuxのChromiumで撮影されており、iOSの字形・字幅とは一致しません。差分率はレビューの目安であり、しきい値による失敗判定は行いません。テストは `node --test scripts/visual-regression.test.mjs` で、添付名の復元・対応づけ・PNGのround-trip・差分・レポート生成を確認します。

## 配置

- `App/AppShell.swift`: 4タブと追加シート、入力の戻り先、通常タブの本文ScrollViewを管理。通常タブの画面ViewはVStack等で本文を返します。手入力とレシートは各入力ViewがScrollView・左右16pt・固定の登録ボタンを持ちます。標準TabView / NavigationStack / List / Formによるナビ・余白の再解釈はしません。通常タブの左右16pt・本文下32ptをshellが持ち、縦向きiPhoneではOSの上safe areaがPWAの `max(16px, safe-area-inset-top)` を満たすため16ptを重ねて足しません。下部ナビは本文と別に64pt＋OS下safe areaです。削除の取り消し通知はshellの `KMDeletionNoticeModel` が持ち、タブを移ってもPWAと同じ10秒の期限まで表示します。
- `Features/Records/`: 記録一覧・全期間検索・詳細・編集・削除をRepositoryへ接続しています。画面内の表示状態は `RecordsModel.swift`、表示用の純関数は `RecordsPresentation.swift`、検索と詳細は専用Viewへ分けています。「口座・残高を見る」は設定の支払元・口座画面へ遷移します。
- `Features/{Home,Reconciliation,Settings}/`: ホーム集計、明細照合、設定（テーマ・マスタ管理）を実装済みです。shellの変更は画面PRと分けて行いました。
- `Features/{ManualEntry,Income,Transfer}`: 実装済みの `KMEntryFormView` を共有します。入力画面がScrollView・左右余白・固定の登録ボタンを持ちます。
- `Features/Receipt`: 撮影/写真選択と原本の新規保存、全体/品目表示、警告確認、AI読み取りと台帳登録、品目カテゴリの編集、未完成入力の下書き復元。残る差分は [RECEIPT_SCREEN.md](docs/RECEIPT_SCREEN.md) を参照してください。キャンセルで元タブの上に追加シートを開き直します。
- `Features/RecordChooser`: PWAと同じ選択肢・文言・2列配置。中央追加は選択中タブを変えません。
- `Data`: ドメイン型・Repository protocol・集計・fixture用in-memory実装・SQLite永続化・`.kmb` / `.kmib` の読み書き。使い方と実装の境界は下記と [DATA_LAYER.md](docs/DATA_LAYER.md) を参照してください。APIクライアントは別の境界として実装済みです（[API_LAYER.md](docs/API_LAYER.md)）。
- `Assets.xcassets`: `ui-icons.ts` のSVG pathをそのままtemplate imageに移植。ナビをSF Symbolsに置き換えません。AppIcon は [元の SVG](artwork/app-icon.svg) の角のマスクを外して1024pxで生成します。再生成するには、リポジトリのルートで `npm ci --prefix workers/ai-gateway`、`npm exec --prefix workers/ai-gateway -- playwright-core install chromium`、`node apps/ios/scripts/render-app-icon.mjs` の順に実行します。既存の Chromium を使う場合は `PWA_BROWSER_PATH` で実行ファイルを指定できます。

### 共通部品のAPI

| View / 型 | 呼出し側の責任 |
| --- | --- |
| `KMBottomNavigation(selection:reviewCount:add:)` | 選択タブ、確認が必要な件数、追加操作を渡す。0件はバッジなし |
| `KMRecordRow(record:identifier:open:)` | UI専用 `KMRecordSummary` と安定ID、詳細を開く処理を渡す。DB型ではない |
| `KMAmount(yen:kind:size:)` | 整数円。kind省略は符号なし、指定時はPWA `signedAmount` と同じ規則 |
| `KMButtonStyle(role:)` | primary / secondary / text / destructive。本文の主要ボタンにはGlassを使わない |
| `KMStatusLabel` / `KMCompletedStamp` | 記号と文言で状態を伝える。成功は朱の済、要確認は藍、記録なしは紫、失敗は深紅 |
| `KMInputRow(label:value:identifier:hint:isAmount:error:)` | 入力Binding・検証結果。フォーカスの下線を部品が描く |
| `KMSegmentedControl(options:selection:identifier:)` | 安定したoption IDと選択Binding |
| `KMBottomSheet(title:isPresented:content:)` | 透明な `.fullScreenCover` 内に置く。OSがモーダルのフォーカスを隔離し、部品がPWA形状・scrim・内容に合った高さを描く。外側タップ、ヘッダ/つまみの80pt超の下スワイプで閉じる |
| `KMToast(message:actionTitle:trailingMessage:isBusy:action:)` | Undoの期限（PWAでは10秒）・処理はshellの `KMDeletionNoticeModel` が持つ。部品は表示のみ |
| `KMBanner(status:title:detail:actionTitle:action:)` | 失敗理由と再試行操作を渡す |

### Token対応

CSS px → SwiftUI ptは1:1です。元ファイルは `apps/pwa/src/style.css` と `category-tone.ts`。

| PWA | iOS |
| --- | --- |
| `--bg`, `--surface`, `--text`, `--primary`, `--income` 等 | `KMColor.bg`, `.surface`, `.text`, `.primary`, `.income` |
| `--border-strong`, `--on-primary`, `--primary-press` | `.borderStrong`, `.onPrimary`, `.primaryPress` |
| `--success[-soft]`, `--warning[-soft]`, `--missing[-soft]`, `--danger[-soft]` | `.success[Soft]`, `.warning[Soft]`, `.missing[Soft]`, `.danger[Soft]` |
| `--c-food[-soft]` 等7色 | `.cFood[Soft]`, `.cDaily[Soft]`, `.cTransport[Soft]`, `.cFun[Soft]`, `.cUtil[Soft]`, `.cComm[Soft]`, `.cOther[Soft]` |
| `--scrim` | `KMColor.scrim`（light .45 / dark .6） |
| `--space-1/2/3/4/5/6/8` | `KMSpacing.space1/2/3/4/5/6/8` |
| `--radius-sm/md/lg/xl/sheet/full` | `KMRadius.sm/md/lg/xl/sheet/full` |
| `--font-body` | `KMTypography.body`: system font。PWAのiOS上の `-apple-system` と同等 |
| `--font-num` | `KMTypography.number`: system monospaced（SF Mono）、tabular数字 |
| `.page-header h2` 1.375rem / `.record-note` .8125rem / ナビ .75rem | `headingSize=22` / `noteSize=13` / `navSize=12` |
| `.entry-row .amount-input` 1.875rem / `.record-title` 500 / `.record-amount` 600 | `inputAmountSize=30` / `.medium` / `.semibold` |
| `--nav-height`, `.record-row`, `.record-icon`, `.entry-row` | `KMLayout`（64 / 60 / 36 / 52pt、safe area別） |

色は動的UIColorでlight/darkを切り替えます。全色ペアをSwift Testingで固定値と照合します。カテゴリの既知名・UInt32 wrapping hashもPWAに合わせます（未知カテゴリは現行コードに従い6色から選びます）。DESIGNにある「順番」ではなくbaseline実装が正解です。

`--shadow` / `--shadow-raised` は今回の適用先である下部ナビ・FAB・シートではLiquid GlassのOS描画に置換します。行・金額には適用しません。将来 `design-tokens.json` を正本にしてCSS/Swift両方を生成する案はありますが、現時点では生成器や共有JSONを追加しません。

### アプリ情報

設定の「アプリ情報」から、アプリのバージョン・ビルド番号、端末内の診断、同梱するActual Budget / ZIPFoundation / Zodのライセンスを確認できます。診断は既存のメモリ上の記録だけを使い、家計データや認証情報を読み込まず、自動送信もしません。確認・更新・コピー・共有・診断記録の消去に対応します。共有にはiOS標準の共有シートを使います。PWAのJSONファイル書き出しとは異なり、表示中のJSONをテキストとして共有します。表示・共有する履歴は問い合わせ添付と同じ直近20件までです。

## Data層と画面からの使い方

### 構成と型の約束

- `Data/Domain/`: 取引・口座・カテゴリ/グループ・支払先・レシート/品目/警告・明細・照合run/結果/判断・定期・予算・給与・分類学習・設定。各型のコメントに対応するTS型/スキーマの場所があります。
- `Data/Repositories/Repositories.swift`: 画面が依存するprotocol。下の一覧を参照してください。
- `Data/Aggregation/`: PWAの月次集計・日別グループと、Homeの表示用集計（`HomeAggregation.swift`）。予算集計は `Data/Budget/MonthlyBudgetService.swift` に委譲します。カテゴリ色の名前/ハッシュ対応は `KMCategoryToneMapping.swift`、色は `DesignSystem` に置きます。
- `Data/Ledger/`: 手入力・支払先master・振替対・レシート登録/分割編集・削除/10秒Undo・口座/カテゴリ/グループの管理・照合更新。すべて既存のsnapshot/SQLite世代検査を共有します。画面上の意味論とActual内部の対象外は [DATA_LAYER.md「書き込みの意味論」](docs/DATA_LAYER.md) を参照してください。
- `Data/{Reconciliation,CategoryLearning,Recurring,Budget}/`: TSの決定的サービス。照合採点・判断適用/取消、分類履歴の導出・適用根拠、定期日付/補完計画、予算要約を計算します。両Repository実装で同じ処理を使い、SQLiteでは取引とサービス状態を同じtransactionで保存します。採点のbinary64演算だけは `KMJSNumber` でTSの丸めを再現し、金額は整数円のままです。
- `Data/InMemory/`: 全protocolを共有する `KMInMemoryStore` と `KMFixtureLoader`。プロセス終了で全変更が消えます。通常起動では使わず、明示的なfixture/Previewだけに使います。
- `Data/Store/`: SQLite直接利用の永続化adapter。`Data/Backup/`: manifest/record strict検証、SHA-256、Actual ZIPのreadonly取り込み、staging/切替。設計・対応記録・書き出しを保留する理由は [DATA_LAYER.md](docs/DATA_LAYER.md) を参照してください。
- `App/KMRepositories.swift`: **依存注入点はここだけ**です。同じ家計簿の各Repositoryをまとめ、`EnvironmentValues.repositories` で渡します。未注入時はnilで、暗黙のサンプルデータはありません。

金額は `Int` の円です。`KMTransaction.amountYen` はActualと同じ符号付き（流出は負、流入は正）です。手入力/振替の入力型とレシート/明細の合計は正額です。JSの安全整数の範囲を超える集計はthrowします。数量・比率は `Decimal` です。

`KMDate` はAsia/Tokyoのグレゴリオ暦日（`YYYY-MM-DD`）、`KMYearMonth` は年月です。未知の入力には `try KMDate(string)` / `try KMYearMonth(string)`、JSONにはCodableを使います。`init(rawValue:)` は検証済み定数用です。不正値はprecondition違反になります。`Date` は作成時刻等の瞬間だけに使います。保存JSONの日時には `KMJSON.decoder()` / `.encoder()` を使ってください（ISO8601、offset・小数秒に対応）。通常のJSONDecoderのDate既定値は互換ではありません。

状態enumのrawValueはPWAに合わせています。`Codable` は保存JSONのデコード土台であり、`.kmb` 全体の検証/移行器ではありません。`.kmb` は取り込み時に同梱のPWA validatorで検証します。AI応答は `API/` の `KMAPIValidation` / `KMAPIShapes` がAPI境界で、未知キー・nullable必須キーの欠落・型/範囲・整数円・ID参照・件数上限を検証し、不正なら `KMAPIError.invalidResponse` として拒否します。これらの型へdecodeできただけでAI応答を保存・表示してはいけません。

`KMAccount` の明細サービスと `KMCategory` の色トーン・使用件数/順序は、ActualとKakeiMatch記録を合わせた画面用projectionです。`KMTransaction.splits` もActual子行をまとめたprojectionで、保存JSONへそのまま追加するフィールドではありません。色未指定時の見た目は既存 `KMCategoryTone.visual(name:id:)` を使います。Data層はSwiftUIへ依存しません。テーマは端末設定で、家計簿バックアップ・同期に含めません。Cloud credentialsはこの型に持たせません。

### protocolと実装境界

全protocolとin-memory実装は **`@MainActor`、全操作は `async throws`** です。ViewもMainActor上で呼び、エラーを表示してください。永続化adapterは別actorでI/Oを実行してからsnapshotを返せます。集計関数と値型はactor非依存・Sendableです。画面へ返す値はsnapshotなので、保存後は再取得します。ライブBindingや自動通知を仮定しません。

| protocol | 主な用途 |
| --- | --- |
| `TransactionRepository` | 検索、記録取得、日別グループ、ホーム集計、手入力/振替の保存、対象外フラグ、削除 |
| `AccountRepository` | 残高込みの一覧、追加/変更/利用終了、未使用口座の削除 |
| `CategoryRepository` | 使用順/件数込みの一覧、グループ、追加/変更/非表示、未使用カテゴリの削除 |
| `PayeeRepository` | 支払先候補の一覧 |
| `ReceiptRepository` | レシートsnapshot/原本の参照、画像と未完成入力の新規保存/復元、未登録レシートの削除、確認値からの台帳登録/既存取引編集 |
| `StatementRepository` | 明細CSVの原本/履歴/行の一括保存、MoneyForwardの確認・取り込み・対応ルール・履歴と取消 |
| `ReconciliationRepository` | run計算・自動一致、手動一致・取消、候補却下、登録しない、支出/振替登録、失敗の再試行、判断参照、不正利用疑い |
| `BudgetRepository` | 月次予算集計、設定snapshotの取得/保存。plan変更は `KMMonthlyBudgetSettings` のhelperを利用 |
| `RecurringRepository` | 定期設定CRUD、過去分のプレビューと選択生成、自動到来分の処理、生成snapshotの履歴・選択削除・未編集分の一括取消（編集行は保持） |
| `PayrollRepository` | 給与内訳snapshotの参照と、手取り収入・snapshotの一括保存 |
| `CategoryLearningRepository` | `saveCategoryObservation` / `categoryObservations` で確認履歴を保存/参照。レシートID単位で置換し古い確認を無視。ルールは履歴から導出し、上書き・resetも保存 |
| `SettingsRepository` | テーマ/最終バックアップ時刻のsnapshot |

手入力・振替の登録は `id: nil`、編集は既存IDを渡します。同じimportedIdの同値再送は同じ取引を返し、異値は既存を上書きせずthrowします。手入力編集はinputのimportedIdで既存識別子を置き換えません。cleared/reconciledを保ち、振替編集は入金側IDを渡しても両側を更新します。支払先は操作ごとのPWA/Actual規則で照合しmasterへ保存します。口座残高は読み取り用で、日本時間の今日までを合計します。`accounts(asOf:includeClosed:)` では固定日を渡せます。`createAccount(_:startingBalanceYen:startingDate:)` は日付付き開始残高を残高だけへ計上します。`saveAccount` は名称・種類・利用終了等だけを変更し、残高を直接上書きしません。残高のある利用終了と、有効な取引行のある完全削除を拒否し、空口座も利用終了→再開できます。振替は両口座の残高に反映し、一覧は出金側を1行だけ返します。検索は `KMTransactionQuery`、全履歴検索では `limit: nil`、記録一覧は `recordDays(matching:)` を使います（PWA同様、最近100件を取ってから種類で絞ります）。

ホームは `transactions.homeDashboard(month:today:)` の1回の取得で、収支・予算・選択月内の記録最大10件と全件数、「確認すること」の箱を出すかの判断と最大3行（件数は画面に出さない）、カテゴリ内訳（帯グラフ用の上位3件＋その他、全カテゴリ一覧の割合）、予算の日の目盛りをまとめて返します。表示用の計算は `Data/Aggregation/HomeAggregation.swift` にあり、Viewは返された値を描画するだけです。記録一覧は日付降順・同日ID降順、検索は日付降順・同日ID昇順というPWAの違いも保持します。PWAと同様、月次集計は金額の符号で収支を分類し、振替/予算対象外口座/削除済み/開始残高/不正行と支出対象外を除きます。返金の単独正額は収入、分割子行の正額はカテゴリ支出と相殺します。日別見出しは種類で絞った後に集計し、振替と対象外の行も一覧には残します。カテゴリ使用回数は分割の同一カテゴリを1記録につき1回、振替は0回として数えます。

`saveReceipt` / `saveResolution` / `savePayrollRecord` はサービスが作ったsnapshotの保存契約です。レシート画像は `saveReceiptImage(data:contentType:replacingReceiptId:at:)` が10 MiB・JPEG/PNG/WebP・宣言形式と先頭bytesの一致を検証し、新しいpendingレシートと原本metadataを同じtransactionで保存します。未完成入力は `saveReceiptDraft(_:receiptId:at:)` / `receiptDraft(receiptId:)` が確認値と別に保存/復元し、登録・登録済み編集・未登録削除で同じtransactionから消えます。写真のAI抽出、家計簿への登録、照合判断の適用/取消を実行するAPIではありません。照合の計算・適用/取消は別の `ReconciliationRepository` 操作を使います。手動判断・組の拒否・不正利用？の設定後はPWAと同じく以前のrunが古くなるため、再照合してから次の操作を行います。通常取引APIによる分割/レシート編集はthrowします。レシートの登録は `receipts.registerReceipt(id:at:)`、編集は `editReceipt(id:value:expectedUpdatedAt:at:)` を呼びます。品目・値引き・税の配分と親子の組み替えはサービス内で行います。`saveReceipt`で登録済みsnapshotを直接置換せず、編集前に読み込んだupdatedAtを渡してください。画像ありの0円支出も扱います。登録・登録済み編集の保存後は `KMCategoryLearningService.observation` を `categoryLearning.saveCategoryObservation` へ渡します。Viewで代替エンジンを作らないでください。

削除は `transactions.deleteTransaction(id:expected:at:)` が `KMTransactionDeletion` を返します。expectedは任意の古さ検査用root＋振替peer（分割子はroot.splits内）です。`transactionDeletions()` は再起動後も履歴を返し、`undoTransactionDeletion(id:at:)` は削除履歴IDで10秒未満の取り消しを行います。従来の `deleteTransaction(id:)` も削除印を使いますが、Undo用のIDと期限が必要な画面は戻り値のあるAPIを使ってください。取引・対・親子・関連レシートを一括で消し、Undoは同じIDを復元します。画像/品目/確認値は残します。toastの表示と期限管理はshellの `KMDeletionNoticeModel` が持ちます。

### 明細・移行・マスタ・定期の保存

- 明細は `statements.importStatement(data:provider:at:)`。#281パーサで検証して原本/履歴/行を一括保存します。再取り込みは同じimport IDを使い、既存明細や判断を増やしません。支払元0件でも利用でき、取引は照合判断後に作ります。
- MoneyForwardは `previewMoneyForward(rows:mappings:choices:at:)` → `importMoneyForward(id:rows:mappings:choices:rememberMappings:at:)`。同じ金額/カテゴリで±3日の候補には `.keep(transactionId:)` / `.separate` の判断が必要です。`rememberMappings` はPWAと同じく利用者が選び、batch履歴には常に対応を保存し、チェック時だけ次回用ルールにも保存します。`moneyForwardHistory` / `moneyForwardRules` で保存結果を取得し、`undoMoneyForward` は今回登録した取引だけを削除します。原CSVは保存しません。SQLiteでは途中成功がないため、失敗時は同じbatch IDで全体を再送します。
- カテゴリは `saveCategory` / `deleteCategory`、グループは `saveCategoryGroup` / `deleteCategoryGroup` / `reorderCategoryGroups` / `reorderCategories`。使用中は削除拒否して非表示を案内します。グループの非表示も選択肢へ反映します。グループ編集の画面はPWAにないため追加しません。
- 定期画面は `previewRecurringCatchUp(_:through:)` で過去分を確認し、複数件なら全件/今月分/キャンセルを選びます。`saveRecurringForCatchUp(_:at:)` は設定と次回日を保存し、到来分を自動生成しません。選択日は `catchUpRecurring` で生成します。従来の `saveRecurring(_:at:)` は保存時に自動到来分を処理し、家計簿を開いた時/復元後の `runRecurring(through:at:)` も維持しています。`recurringGenerations` で履歴を表示し、`undoRecurringGeneration(id:dates:at:)` のdates:nilは未編集分だけの一括取消、日付配列は選択削除です。独立した同内容の手入力と編集済み生成行を保持します。削除済み日は再生成しません。
- v4の `master-writes` に日付付き開始残高・定期監査/生成snapshot・移行履歴を保存します。v1/v2/v3は一括移行します。`.kmb` 取り込み時、PWAが作成・編集できる基本形の有効scheduleはnativeの定期設定と処理済み日へ投影し、Actualの次回日と既存の生成取引から二重生成を防ぎます。複雑なrule、名前のないschedule、閉口座・非表示カテゴリを参照するscheduleは、黙って落とさず取り込み全体を拒否します。旧PWAの `settings:moneyforward-import` は、完了・部分完了・取消済みのbatchと対応ルールをnative履歴へ投影し、PWAが作成したと確認できる取引だけを取消対象にします。境界と理由は [DATA_LAYER.md](docs/DATA_LAYER.md) を参照してください。

### UI test / Previewのfixture

```swift
// Screen (MainActor). The host injects the container.
@Environment(\.repositories) private var repositories
// Inside an async load action:
// guard let repositories else { ... show configuration error ...; return }
// let today = KMDate(instant: repositories.referenceDate)
// let dashboard = try await repositories.transactions.homeDashboard(month: today.yearMonth, today: today)

#Preview {
    KMFixturePreview("migration") { HomeView() }
}

// XCUITest (Debug only)
// app.launchArguments += ["-UITestFixture", "reconciliation"]
```

`KMFixtureLoader.load(named:)` はPreview/Swift Testingからも共通で使えます。独自の空/エラー/長い名前等は `KMInMemoryStore(...)` に値を渡し、`KMRepositories(inMemory:)` を注入してください。

| 名前 | 状態 |
| --- | --- |
| `migration` / `populated` | 共通fixtureの取引11件、基本カテゴリ15件＋給与、口座3件、全体予算80,000円。今月支出24,730円 |
| `empty` | 空の家計簿（固定時計のみ共通） |
| `budget-warning` | 同じ取引、全体予算20,000円で4,730円超過 |
| `receipt` | 同じ家計簿＋未登録の抽出済みレシート/7品目。原本画像は含まない |
| `reconciliation` | 明細7件からSwiftで計算。要確認1・記録なし2・一致4をTSの固定run/適用済み判断と全値比較 |
| `payroll` | 同じ家計簿＋確認待ち給与内訳snapshotと、収入記録に結び付いた登録済み内訳。登録時に手取り収入を一括反映する。写真なし |

fixture中の時刻は `KMFixtureClock` が `referenceDate` に実時間を足して進めます。削除のUndoなど10秒の期限を、記録画面とshellの通知で同じ起点から計算するためです。

`-UITestFixture` はDebugだけ有効です。指定がない場合はApplication SupportのSQLiteを開きます。不明な名前/欠落/不正JSONはエラーを表示して起動を止め、空データへ黙って置き換えません。`referenceDate` はfixtureの `2026-10-14T03:30:00Z` なので、画面の「今日」「今月」に実時計を使わないでください。記録一覧はfixtureの取引・日別収支・要確認表示を描画します。給与明細の確認待ちsnapshotは同fixtureから読み込みます。

同梱 `Data/InMemory/Fixtures/migration.json` はPR #279の `test/fixtures/ios-migration/fixture.json`（取得SHA `7daf6a839914131f3615d1ba339ee60e75f1fd55`）とJSON値が一致します。XcodeGenのアプリsources配下のJSONはresourceに含まれます。名前参照を安定したfixture IDに変換し、PWAが初期生成する基本カテゴリも補います。Actualが生成したUUIDそのものは再現しません。#279更新時は再fetchして形と内容を合わせてください。

`reconciliation.json` は既存TSエンジンの出力から固定した期待値です。再生成はNode 24で `node apps/ios/scripts/generate-reconciliation-fixture.mjs`。起動時はSwiftの照合サービスで入力から計算し、`LocalReconciliationTests.fixtureIsComputedAndEqualsPWAGolden` で期待値と比較します。入力・出力を変えたらRepositoryTestsの件数とPWAスクショ状態を同時に確認します。

### Data 層の実装境界

- 永続化: 通常起動は `KMSQLiteStore`。アプリのcomposition rootがプロセス起動時に1つだけ開き、全sceneは同じ `KMRepositories` とstoreを `EnvironmentValues.repositories` で共有します。storeの全操作は `KMSerialQueue` で到着順に直列化し、別sceneの同時操作は「処理中」エラーにせず先行commitの後に続けます。`.kmb` / `.kmib` の取り込み・書き出し・`returnToPreviousProfile()` も同じ排他に入ります。書き込みは読み込み時のprofile UUIDをCOMMIT直前に `active.json` と再検査し、切り替わっていればtransactionをrollbackして `KMDataError.staleProfile` を返します。世代番号でも古いsnapshotによる上書きを拒否します。画面ごとのデータ再取得は各機能の責務です。詳細は [DATA_LAYER.md「複数sceneのprofile排他」](docs/DATA_LAYER.md) を参照してください。取引の削除Undo・レシート登録状態の実遷移は専用APIに接続済みです。
- `.kmb` / `.kmib`: `repositories.localStore` の `importBackup(from:)` は先頭バイトでPWA `.kmb` とiOS専用 `.kmib`（v1の `KMIOB001`、v2の標準ZIP）を振り分けます。`exportNativeBackup()` は一時`.kmib`のURLを返します。どちらも復元後に `returnToPreviousProfile()` で切り戻せます。画面側は利用者確認、共有/Files保存、security-scoped URL、エラー表示、成功後のsnapshot再取得を担当します。`originalArtifact(id:)` はCSV/画像、`importedRecords()` は投影用の元記録（現在の編集済み家計簿ではない）です。`.kmib`はiOS同士でのみ復元でき、iOS→PWAの書き出しは提供しません（利用者決定 2026-10-26）。
- 決定的サービス: 照合の全操作・run入力snapshot・却下・別名・取消履歴、分類観測/上書き、定期設定/処理済み日、予算設定はSQLiteに保存し、再open後も利用できます。`catchUpRecurring(id:dates:through:at:)` は選択日を検証して生成し、処理済み日/登録IDで二重生成を防ぎます。削除した生成取引も自動で作り直しません。定期生成取消・編集行保持付き監査、明細/MoneyForwardの取り込み、口座/カテゴリ管理、照合の共通台帳経路は接続済みです。PWAの基本形scheduleとMoneyForward履歴の取り込みは `.kmb` reader に接続済みです。Actual Schedule/Ruleの高度な条件の実行は後続です。レシート確認からの学習呼出しは、登録・登録済み編集の保存後に `KMCategoryLearningService.observation` を `saveCategoryObservation` へ渡すところまで接続済みです。v1/v2/v3 DBはv4へ移行します。削除印/編集履歴は同じSQLite transaction内のledger-writes singletonに保存します。旧DB/`.kmb` のrun表示は保持しますが、Swiftの入力snapshotがないため判断前に再照合が必要です。
- API: AI抽出/分類・給与明細・問い合わせ・アカウントのtyped clientとnative認証は実装済み。AI応答はWorker側schemaと `KMAPIShapes` の両方で検証し、不正な応答を保存・表示しない。問い合わせは同意時だけ診断情報を添付し、秘密鍵を端末へ持たせない。
- 同期の進行状態/操作protocolは、端末間同期を iOS 版で作らない決定（利用者決定 2026-10-26）のため定義しない。テーマは端末内の設定（`@AppStorage`）で、家計簿バックアップ・同期に含めません。MoneyForwardは上記 `StatementRepository`、バックアップは `localStore` を使います。空の将来用抽象化を追加していない。

## ログイン・利用状況（S6 で撤去）

`Features/Settings/NativeAuth{Model,Presentation,View}.swift` は S6 で撤去しました。`API/KMNativeAuthService.swift` などの service 層は残りますが、UI からは呼びません。画面は `KMRepositories` を読まず、端末内の家計データの利用可否には影響しませんでした。

- App Attest非対応（Simulatorなど）とWorker未設定では、ログインとAIの操作を出さず、端末内の家計簿を続けられる説明だけを表示します。要求を送ってから失敗させません。
- 未ログインでAIを使う最初のレシート読み取りでは、PWAのTurnstileダイアログに相当する確認を出し、App Attestでゲストセッションを作って同じ写真の読み取りを続けます。失敗・キャンセルでも写真と手入力は残ります。
- ログアウトとCloud account削除は端末の家計データを消しません。削除の確認文言と入力する語はPWAと同じです。
- 画面の検証は `KMNativeAuthModel` のstubとXCUITestのDebug専用状態で行います。実Worker・実Passkey・実App Attest・署名済みentitlement・実機での `KMNativeAPIHost` 注入は未検証で、署名済み実機での確認は利用者が行います。契約は [API_LAYER.md](docs/API_LAYER.md) と [NATIVE_APP_AUTH.md](../../docs/NATIVE_APP_AUTH.md) を参照してください。

## 記録一覧の接続範囲

`RecordsFlowTests` は種類の切り替え、スーパーみどりの検索（2件・合計−¥5,700）、詳細、給与内訳の表示、メモ編集、保存、削除と取り消し、検索条件を保った復帰、口座・残高への導線、別タブでも残る取り消し表示を検査します。`RecordsPresentationTests` は日付表示・表示文言・検索条件の検証・合計を、`RecordsModelTests` はRepositoryへの保存と再取得、失敗時の入力保持、振替対の削除/取り消しを検査します。`DeletionNoticeTests` は削除から10秒の期限、起動時の復元、二重タップ、失敗時の再試行です。

記録一覧の「口座・残高を見る」は、PWAと同じく種類の絞り込み直下に置き、設定タブの「支払元・口座」へ遷移します。削除の取り消し表示は `KMDeletionNoticeModel` がshellで保持し、タブを移っても期限まで表示します。起動時は再起動前に削除した記録のうち、まだ取り消せる最新のものを表示します。

接続済みの範囲と未検証項目は次のとおりです。

- 確認待ちは一覧・撮影画像と未完成入力の復元・未登録下書きの削除・「確認する」からレシート登録画面を開く導線を接続しています。
- 登録済みレシートは記録詳細の行からレシート編集画面（「支出の記録を編集」）を開き、基本項目・品目別カテゴリ・値引き・税額を編集できます。レシート画像は同画面のプレビューから全画面表示し、タップ位置を中心に2.5倍へ拡大できます。分類理由の閲覧も接続済みです。登録済み給与の収入記録では、登録時に確認した内訳（総支給額・控除・対象期間・支給項目）を「給与明細 / 内訳（登録時）」から開けます。
- 日付と時刻はOSのピッカーです。カテゴリ・口座はOSの選択メニュー、削除確認はOSのダイアログです。支出集計の対象外はOSのスイッチを使います。
- 実機、VoiceOverによる手動操作、横向き、永続DBの画面経由の再起動復元は未検証です。Dynamic TypeはSimulatorのアクセシビリティXLをUIテストで確認していますが、実機の最大サイズとAX5までの全画面は未検証です。Repositoryの単体検証とは区別します。

## PWAとの差分・検証範囲

- 記録一覧以外のタブも実装済みです。ホームの集計、照合、設定、定期、予算、マスタ、バックアップ、給与明細、MoneyForward 取り込みまで接続し、記録一覧は空状態と種類別の空状態も表示します。各画面の PR では参照スクリーンショットと同じ状態を撮って比較しています。PWA との全画面の比較は `scripts/visual-regression.mjs` が artifact にまとめ、差分率は目安で合否判定にはしません。
- 認証: PWAのTurnstileウィジェットの代わりにApp Attestで端末を確認します。確認ダイアログの説明は「ロボットでないこと」ではなく「この端末が正規のアプリか」に置き換え、それ以外の文言・順序・操作はPWAに合わせます。SimulatorとApp Attest非対応端末では、PWAの汎用エラーではなく理由と端末内機能の継続を表示します。ログアウト後はゲストの当日利用回数を再取得します（PWAは直前の値を残します）。実機のPasskey・App Attest・Associated Domains・`KMNativeAPIHost` の注入は未検証です。
- 「口座・残高を見る」はPWAと同じく種類の絞り込み直下に置き、設定タブの「支払元・口座」を開きます。戻ると設定の一覧です。
- 削除の取り消し表示はshellの上端に置き、PWAの `.deletion-toast` と同じ文言・10秒の期限で、タブを移っても残します。取り消し失敗の理由はPWAの `#message` に当たる行へ出し、タブ切替で消します。取り消し成功後の「削除を取り消しました。」はPWAと同じくタブを移しても残ります。処理中はボタンを無効にするため、連打しても復元は1回です（PWAは2回目がエラー表示）。
- お問い合わせは文章のみです。利用者の決定（2026/10）で、iOS版は音声の録音・文字起こしを作らず、設定行の「声でも送れます」と問い合わせ画面の音声の文言・ボタンも表示しません。診断情報は「直前のアプリ動作情報を添付する」を選んだ時だけ、PWAと同じ固定語彙（メモリに最大40件・15分、送信時は直近20件）を添付します。問い合わせ画面内の操作・エラーは添付から除外します。
- 下部ナビ・FAB・シート・toast/bannerの枠だけは指定されたLiquid Glassを使用。透明度、反射、影はPWAの不透明な面と異なりOS依存です。`.glassEffect(_:in:)` / `.tint(_:)` / `.interactive(_:)` はApple公式資料でiOS 26導入を確認しています。[Apple SwiftUI (2026/10), glassEffect / Glass]
- シートの出入りは透明なネイティブモーダルhostのアニメーションです。PWAの0.2秒のCSSアニメーションとは異なります。視差効果を減らす設定では停止します。背後のページは見たまま保持し、操作とアクセシビリティのフォーカスをOS側で遮断します。
- 時計・ホームインジケータ・safe areaはネイティブOSのもの。端末サイズが異なるため390pxのPWAスクリーンショットとの画素一致は主張しません。
- セグメントは36ptの見た目を44ptのヒット領域に中央配置します。下地の高さ44ptもPWAと一致させ、アクセシビリティのために外側の余白を増やしません。
- フォントの字形・改行はネイティブの組版に依存します。文字サイズはPWAの固定サイズを基準にし、標準（Large）では今の見た目を変えず、利用者が大きくした時だけ `@ScaledMetric` で `relativeTo` の比率に比例して拡大します。縮小設定では基準より小さくしません。アクセシビリティサイズでは、記録行・入力行・照合行を折り返しや縦積みへ切り替え、金額だけ `minimumScaleFactor` で収めます。下部ナビは高さ64ptを保ち、ラベルを1行に収めます。
- Dynamic TypeのアクセシビリティXLは `KakeiMatchUITests/DynamicTypeLayoutTests` が、Home・記録一覧・手入力・レシート・照合・設定の主要要素が画面内にあり、タップできることを確認します。標準サイズの見た目は既存のUIテストとスクリーンショットで確認します。
- 参考画像: `docs/screenshots/apricot-foundation-light-390-{home,chooser,records}.png`。実際に取得したCI画像との残差分・検証SHAはPR本文へ記録します。

## 参照資料

[runner-images, 2026/10] GitHub. "macOS 15 Readme"（確認時のcommitを固定）. https://github.com/actions/runner-images/blob/71a003a8ee93ec4165885a365ab607c6732c5078/images/macos/macos-15-Readme.md

[Apple SwiftUI, 2026/10] Apple. "glassEffect(_:in:)". https://developer.apple.com/documentation/swiftui/view/glasseffect(_:in:) / "Glass". https://developer.apple.com/documentation/swiftui/glass
