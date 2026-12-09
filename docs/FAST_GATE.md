# Fast Gate 設計と運用（fast / full 分類）

実装ループの中で数十秒以内に「壊れている変更を早く・確実に落とす」ための単一入口コマンドです。フルビルド・UI テスト・E2E・全件回帰・外部通信を伴う監査は既存の CI（Full Gate）に残し、Fast Gate は変更スコープに直結する高速チェックと境界契約テストに絞っています。

## 5原則

1. **時間上限**: 目標 15 秒以内（家計簿モノレポの目安 15〜45 秒）、絶対上限 **60 秒**（ランナー側で総実行時間バジェットを強制し、超過時は非 0 で失敗）。
2. **単一コマンド**: 入口は `scripts/fast-gate.sh` のみ。引数にファイルパスを指定でき、省略時は `git diff --name-only HEAD` と未追跡ファイルから未コミット変更を自動抽出する。
3. **決定論・オフライン**: 外部 API・実ネットワーク・実時刻・破壊的操作に依存しない。
4. **短出力・厳格終了コード**: 成功時は 1〜3 行、失敗時は失敗したチェック ID と該当エラー抜粋のみを出力し、必ず非 0 で終了する。
5. **偽の緑（False Green）防止**:
   - スキーマ・シリアライズ・照合ルール・プライバシーマニフェスト等の境界契約テストを Fast Gate に必須組み込みする。
   - 実行環境（Swift 不在の Linux、Node 22 未満、`node_modules` 未導入など）により実行できない検証は黙って落とさず、`PASS_WITH_SKIPS` と `UNVERIFIED: <check-id> (<reason>)` を明示する。

## 使い方

```bash
# 未コミット変更（staged / unstaged / untracked）を自動抽出して実行
./scripts/fast-gate.sh

# 対象ファイルを明示して実行
./scripts/fast-gate.sh src/lib/reconciliation-engine.ts
./scripts/fast-gate.sh workers/ai-gateway/src/route-allowlist.ts apps/ios/Package.swift

# 実行予定のチェック一覧だけ確認（実行しない）
./scripts/fast-gate.sh --dry-run src/lib/reconciliation-engine.ts

# JSON 出力・詳細ログ・タイムアウト調整（秒）
./scripts/fast-gate.sh --dry-run --json scripts/select-ci-tests.mjs
./scripts/fast-gate.sh --verbose --timeout 45 src/lib/local-backup-format.ts
```

- **クリーンなツリー（変更ファイル 0 件）** で引数なし実行した場合は、全件スイートを回さず軽量な共通コア契約チェック（`common:privacy-manifest`、`common:personal-guards`、`common:reconciliation-rules-doc`、`common:select-ci-tests`）のみを実行します。

## スコープ判定の共有設計

`scripts/fast-gate/plan.mjs` は既存の `scripts/select-ci-tests.mjs` から `selectCiChecks(files)` を直接 `import` して再利用しています。CI の `runRoot` / `runWorker` 判定と二重実装を持たないため、`workers/ai-gateway/` 変更時にルート ESLint や共有スキーマテストが連動するルールや、`apps/ios/KakeiMatchTests/Fixtures/native-contract/` 変更時に Worker 検証が連動するルールが自動的に一致します。

## Fast Gate / Full Gate 分類表

### 1. 共通・静的チェック（`scripts/fast-gate/checks-common.mjs`、原則 `node_modules` 不要）

| 検証 | 区分 | 実行内容 / トリガー条件 | 契約テスト |
| --- | --- | --- | --- |
| Privacy Manifest 整合性 | **Fast** | `node scripts/check-privacy-manifest.mjs`（クリーン時・iOS/プライバシー関連変更時） | Yes |
| `KM_PERSONAL` ガード検査 | **Fast** | `node scripts/check-personal-guards.mjs`（クリーン時・iOS/ガード関連変更時） | Yes |
| 照合ルール文書整合性 | **Fast** | `node scripts/generate-reconciliation-rules.mjs --check`（クリーン時・照合関連変更時） | Yes |
| `Info.plist` キー契約 | **Fast** | `node --test scripts/info-plist-keys.test.mjs`（`apps/ios/Config/`・`Info.plist` 変更時） | Yes |
| `scripts/` 系単体テスト | **Fast** | `node --test`（`select-ci-tests`, `check-privacy-manifest`, `check-personal-guards`, `check-security-audit`, `prune-actions-caches`, `testflight`, `fast-gate/*`） | — |
| `tools/kakeimatch-read` テスト | **Fast** | `node --test tools/kakeimatch-read/*.test.mjs` | — |
| `apps/ios/scripts/` テスト & 構文検査 | **Fast** | `bash -n apps/ios/scripts/*.sh`、`node --test apps/ios/scripts/*.test.mjs` | — |
| Python 評価変換ツールテスト | **Fast** | `python3 -m unittest apps/ios/eval/redaction/tools/test_ingcrowd_to_gt.py`（`python3` 不在時は `UNVERIFIED`） | — |
| `check-security-audit.mjs` 本番実行 | **Full** | 外部通信（脆弱性 DB / 監査 API）必須のため `.github/workflows/security-audit.yml` に残す | — |
| `prune-actions-caches.mjs` 本番実行 | **Full** | GitHub Actions キャッシュ削除の破壊的操作のため `.github/workflows/cache-maintenance.yml` に残す | — |

### 2. Web（`scripts/fast-gate/checks-web.mjs`、`src/`・`drizzle/`・`test/`）

| 検証 | 区分 | 実行内容 / トリガー条件 | 契約テスト |
| --- | --- | --- | --- |
| 増分型チェック | **Fast** | `tsc --noEmit --incremental --tsBuildInfoFile <tmpdir>`（作業ツリーを汚さない） | — |
| 変更ファイル限定 ESLint | **Fast** | `eslint --max-warnings=0 <changed files>`（`workers/ai-gateway/**` も含む） | — |
| 関連純粋ロジック Vitest | **Fast** | `vitest related --run --passWithNoTests`（`*.live.test.ts` と `*.integration.test.ts` を除外） | — |
| DB マイグレーション契約 | **Fast** | `drizzle/**`・`src/db/**`・`drizzle.config.ts` 変更時に `src/db/migrations.integration.test.ts` を必須実行 | Yes |
| 照合エンジン・ルール文書契約 | **Fast** | `reconciliation-engine` / `LOCAL_RECONCILIATION.md` / `ios-parity` 変更時に `reconciliation-engine.test.ts` + `reconciliation-rules-doc.test.ts` を必須実行 | Yes |
| バックアップ・移行フォーマット契約 | **Fast** | `local-backup-format` / `encrypted-household-format` / `ios-migration` 変更時に 4 件のフォーマット契約テストを必須実行 | Yes |
| 給与スキーマ契約 | **Fast** | `workers/ai-gateway/src/payroll-schema.ts` 等変更時に `src/lib/payroll.test.ts` を必須実行 | Yes |
| 明細パーサー契約 | **Fast** | `statement-parser*` / `statement-import.ts` 変更時に `src/lib/statement-parser.test.ts` を必須実行 | Yes |
| SQLite 統合テスト全件（10件） | **Full** | `src/**/*.integration.test.ts` の全件実行は `pnpm test`（CI）に残す | — |
| `pnpm test` 全件・`eval:reconciliation*` | **Full** | 全件回帰および大規模評価バッチは `.github/workflows/ci.yml` に残す | — |
| `actual-gateway.live.test.ts` | **Full** | 外部接続が必要なため対象外 | — |

### 3. Workers（`scripts/fast-gate/checks-worker.mjs`、`workers/ai-gateway/`）

| 検証 | 区分 | 実行内容 / トリガー条件 | 契約テスト |
| --- | --- | --- | --- |
| Worker 増分型チェック | **Fast** | `tsc --noEmit --incremental --tsBuildInfoFile <tmpdir>`（`workers/ai-gateway` 内） | — |
| 純粋ロジック・HTTP/認可 Vitest（10件） | **Fast** | Miniflare・`node:sqlite` 不要の 10 テスト（`account-auth.schema`, `admin-pages`, `admin`, `ai-provider-costs`, `app-attest`, `browser-bundle-secrets`, `contact`, `feedback-sanitizer`, `route-allowlist`, `storekit-jws`） | — |
| `node:sqlite` 契約 Vitest（12件） | **Fast** | Miniflare 不要・`node:sqlite` 使用の 12 テスト（Node 22+ 必須。Node 22 未満では `UNVERIFIED` 明示） | Yes |
| Miniflare D1 統合テスト（3件） | **Full** | `contact.d1.integration.test.ts`, `native-auth.d1.integration.test.ts`, `worker.test.ts` は起動コストが大きいため CI に残す | — |
| 管理画面 Playwright E2E（1件） | **Full** | `test/admin-e2e.mjs` はブラウザ起動・preview サーバ必須のため CI に残す | — |
| `cf build` / デプロイビルド | **Full** | 本ビルドは CI に残す | — |

### 4. iOS（`scripts/fast-gate/checks-ios.mjs`、`apps/ios/`）

| 検証 | 区分 | 実行内容 / トリガー条件 | 契約テスト |
| --- | --- | --- | --- |
| SwiftPM コア単体テスト | **Fast** | macOS + Swift 環境で `swift test --package-path . --skip KMRedactionEvalBaselineTests`（`apps/ios` 内）。Swift 不在環境（Linux 等）では実行せず `PASS_WITH_SKIPS` + `UNVERIFIED: ios:swift-core-tests (...)` を出力 | Domain/Reconciliation/Backup/Redaction 変更時は Yes |
| 実画像評価ベースライン | **Full** | `KMRedactionEvalBaselineTests` および `km-receipt-redaction-eval` 実画像評価は重いため除外 | — |
| Xcode シミュレータ単体/UI テスト・リリースビルド | **Full** | `xcodebuild` / UI テストシャード / TestFlight ビルドは `.github/workflows/ios.yml` に残す | — |

## 運用上の制約

- Fast Gate を通すために既存テストの削除・`skip` 化・アサーション弱体化を行わない。
- `.github/workflows/` の既存 CI（Full Gate）は変更しない。Fast Gate はローカル開発ループの高速フィードバック専用とする。
