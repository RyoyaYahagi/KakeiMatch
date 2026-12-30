# iOSアプリの開発手順

## 現在の構成と基準

本番の利用者向けアプリは `apps/ios` です。旧 `apps/pwa` はリポジトリから撤去済みです（最終状態は git tag `pwa-final`、移植開始時の基準は `pwa-swift-migration-baseline` / `ae8c9b6`）。

現在の画面構成・導線・文言・デザインは `docs/UX.md`、`docs/DESIGN.md`、`docs/ARCHITECTURE.md` および現行 `apps/ios` の既存コードを基準に進めてください。旧PWAの画面仕様へ戻す変更は行いません。

iOS 26 の Liquid Glass の適用先は下部ナビ、シートの枠、浮いたボタン、toast/banner、ナビゲーションバーに限定します。行、金額、状態色、カテゴリ色、文言、内容の余白の統一を保ちます。API名・導入バージョンはApple公式資料とビルドで確認してください。deployment targetは26.0です。

## 変更の順序

1. 直下の `AGENTS.md` / `CONTRIBUTING.md` と、変更対象の `docs/DESIGN.md` / `docs/UX.md` を読む。目的・境界を扱う場合は `PRODUCT.md` / `ARCHITECTURE.md` も読む。
2. 実装前に `apps/ios/KakeiMatch` の対象画面・Presentation・既存テストを確認する。旧PWAの実装履歴を調べる必要がある場合だけ、git tag `pwa-final` または `pwa-swift-migration-baseline` を参照する。
3. 変更は `Features/<Name>/`・`Data/`・`Components/`・`DesignSystem/` の既存構造に合わせ、小さいPR単位で進める。
4. ロジックにSwift Testing、導線にXCUITestを追加する。合成データだけで状態を固定する。
5. `project.yml` から生成し、アプリをbuildしてunit・UI testを実行する。LinuxではmacOS CIで実行結果を確認する。
   - Foundation/CryptoKitだけで動き、SwiftUI/UIKit、SQLite、JavaScriptCore、API adapterに依存しない計算テストは、リポジトリrootで `swift test --package-path apps/ios` を実行します。これはmacOS 15以上で動き、iOS Simulatorを起動しません。`KakeiMatchCoreTests` に移したsuiteは `KakeiMatchTests` に重ねて置きません。
   - UIテストのCI割り当ては自動です。テストを追加・改名したら `node --test scripts/shard-ui-tests.test.mjs` で全テストが1回ずつ割り当てられることを確認します。スクリーンショットを撮るだけのテストは `scripts/shard-ui-tests.mjs` の `screenshotOnly` に入れます。PRのCIでは飛ばされます。PRのCIは変更したファイルに関係するUIテストだけを実行します（対応は `README.md` の「生成・ビルド・テスト」）。新しい画面フォルダには、UIテストが参照する `accessibilityIdentifier` を付けてください。付いていないと、そのフォルダの変更で全件が走ります。
   - ローカル検証では `scripts/test-local.sh --only <テスト識別子>` で対象を絞ります。全体の成否はCIで判断します。
6. UIを変更した場合は、変更画面に絞ったローカルUIテストのスクリーンショットで見た目を確認する。ライト・ダーク、safe area、44pt以上のタップ領域、長い文字、横はみ出し、色以外の状態表示も点検する。追加CIの判断はrootの `AGENTS.md`「CIの実行範囲」に従う。ローカルで必要な画像を取得できず、全体のスクリーンショット生成が必要な場合に限り `gh workflow run ios.yml --ref <branch>` を実行し、`README.md` の手順で全shardの画像を取得する。
7. PR本文に検証結果と未検証範囲を明記する。build成功の推測で完了としない。

## UI識別子

- 操作要素には `accessibilityIdentifier`、読上げには日本語のlabelを別々に設定する。
- 対応するPWAに `data-testid` があれば同じ値にする。なければ安定したDOM idを優先する。例: `home-tab`, `receipt-tab`（記録タブ）, `add-record`, `reconciliation-tab`, `settings-tab`, `record-sheet`。
- どちらもなければ `<feature>.<element>` のlowerCamelCaseにする。例: `receipt.aiButton`, `receipt.totalField`, `receipt.itemsTab`, `receipt.saveButton`, `reconciliation.importCsvButton`。画面rootは `home.screen` 等。
- 繰り返し行は `<feature>.row.<stableID>`。表示順のindex、金額、店名、利用者情報をIDに使わない。
- 選択状態・件数・エラー理由はlabel/traitsにも反映し、色や識別子だけに頼らない。

## 生成物と境界

`project.yml` がXcode構成の正本です。`*.xcodeproj` / DerivedData / xcresultはコミットしません。金額は整数円（Int）かDecimal、日付のタイムゾーンはAsia/Tokyoを明示します。API秘密鍵を置かず、AIは既存Worker `/api/ai/*` 経由にします。`Data` はSQLiteのRepository・明細/MoneyForward取り込み・取引/口座/カテゴリ/照合/定期の書き込み・バックアップを実装済みです。変更時は `docs/DATA_LAYER.md` の「書き込みの意味論」を確認してください。`API` はWorker向けtyped clientとnative認証を実装済みです。通信境界を変更するときは `docs/API_LAYER.md` を確認してください。画面への接続済み範囲と未実装範囲は `README.md` のData節と `HANDOFF.md` の4節を確認し、Repositoryの実装と画面フローの完成を区別してください。
