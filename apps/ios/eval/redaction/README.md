# レシートのマスキング評価（Issue #548 の S1）

マスキングの検出を変える前に、変えたものが良くなったかを測る「ものさし」。検出規則（`KMRedactionRules`）と再検証（`KMVisionRedactor`）はここでは変えない。評価の実装は `apps/ios/Tools/KMReceiptRedactionEvalKit`、CLI は `apps/ios/Tools/KMReceiptRedactionEval`。GT の形式と出力の指標は [API_LAYER.md の「レシートのマスキング評価」](../../docs/API_LAYER.md)。

## コーパスの分け方

| 記号 | 中身 | 置き場所 | 実行 |
|---|---|---|---|
| A | 調整用。IngCrowd 約60枚。1枚ずつ見てよい | 実画像と GT は手元だけ（コミットしない） | macOS の CLI |
| B | ホールドアウト。IngCrowd の残り約40枚。集計だけ見る。一度見て直したら使用済み | 同上 | macOS の CLI |
| C | 安全性の攻撃セット（合成）43枚 | `c-attack/` | CI（`KMRedactionEvalBaselineTests`）、macOS の CLI |
| C' | 実画像の余白に偽の機密を描き込む | 手元だけ | 未作成（S1 の対象外） |
| D | 回帰セット。合成 38枚はここ、Costco の実写真は手元だけ | `d-synthetic/` | C と同じ |
| E | 規則単体（Vision なし）297件 | `rule-cases.json` | CI（`KMRedactionRuleCasesTests`）、Linux でも実行できる |

実画像とその GT はコミットしない。合成の画像に写っている店名・氏名・番号・URL はすべて架空。

## 合成セット

`uv run apps/ios/eval/redaction/tools/generate_synthetic.py` で `c-attack/` と `d-synthetic/` を作り直す（Noto Sans Mono CJK JP と Pillow 13.0.0 を使う。JPEG のバイト列まで同じになるのは同じ版のときだけ）。GT の座標は文字を描いた位置から取る。

- C（43枚、機密領域 72）: ぼけたカード番号（3段階、Luhn 無効を含む）、分割（2行・4列・ハイフンで離す・ラベルと別列）、伏せ字（`*`・`X`・`●`・低画質）、ブランド＋下4桁と金額が同じ数字・年に見える数字・別の行になる並び、別列のラベルと値・値の真上のラベル、登録番号（残す）と会員番号の形をした T＋13桁（隠す）、有効期限、承認・端末・取引・伝票の番号、口座番号、氏名、メール・郵便番号・電話・パス付き URL、Code 128 と QR、全部入りの低画質、傾き、ラベルと値がくっついて後ろに別の語が続く形（`伝票番号:001234 承認番号:096532`・`会員番号:1234 5678`・`有効期限:08/29 VISA`・`カード番号:4111 1111 1111 1111`。c38〜c43、Issue #548 の S2 退行の回帰）。全 13 種類の `class` を含む。
- D（38枚）: 多列の明細行（コード・名前・数量・価格の並びを4通り、通常・低画質・小さい文字）、装飾付きの合計（★・字間・罫線・括弧・税込）と税内訳、7桁の金額、`TELEVISION`・`TELEPHONE` の品目、店の電話番号と登録番号を含むヘッダー、ラベルだけで値が別列にある行、日付の書式3通り、列の多い配置（d01〜d26）。PR-3（#548）で、日付・時刻にくっつく数字（d27〜d28）、電話の区切りと日付の後ろの電話（d29〜d31）、数字と文字が混ざる品目（d32）、登録番号の形と接頭辞（d33〜d38）を足した（d27 以降は `generate_synthetic.py` の末尾。既存の画像はバイト列が変わらない）。`price`・`item_code`・`quantity`・`registration_no` を含む。店舗固有の書式には依存しない。

## 規則単体の集合 E

`rule-cases.json` の1件は OCR の1行（文字列・信頼度・行の種類）と、隠すべき部分（`mask`、種類つき）・残すべき部分（`keep`）。正解は GT の基準から書いたもので、現行規則の挙動ではない。現行規則（基準コミット `459cb9f`）の結果は `baseline`（`pass`・`leak`・`over_mask`・`both`）に記録してあり、テストは規則の挙動がこの値と一致することを確かめる。規則を変えると `baseline` の更新が差分に出るので、レビューで良くなったか悪くなったかが見える。`status: undecided` は `pan-16` の1件だけで、GT の基準が決めていないため結果を断言しない（カード番号が行をまたぐ片側。単独の行では桁数が足りない）。group が `undecided` の `undecided-01`〜`05` は status が `decided` で、baseline どおり断言している（品目行の 13 桁 JAN は隠す、利用者の決定 2026-12-04）。

電話番号（class `phone`）は、店舗の番号が公開情報で隠す意味がほぼないため、2026-12-10 に本人がマスク対象から外した。E の `phone` の `mask` は GT の記録として残し、規則が隠さなくなった行は baseline が `leak` になる（電話専用の経路を外した結果）。桁数の汎用規則（10〜11 桁の 0 始まり、8〜11 桁など）と郵便番号の規則は他の種類を守るために残してあり、それらが届く形の電話番号（区切りなし・ハイフンや点でつないだ 1 語の 10〜11 桁、`3桁-4桁` を含むもの）は従来どおり隠れる。A〜D の評価では `phone` の領域を漏れに数えない（[API_LAYER.md の「指標の定義」](../../docs/API_LAYER.md)）。

`lineKind` のうち現行規則が使うのは `after_label`（`afterLabel`）だけ。他は記録で、行の種類を入力にする規則が入ったときに使う。

## 実行

- macOS: `swift run --package-path apps/ios -c release km-receipt-redaction-eval apps/ios/eval/redaction/c-attack/images apps/ios/eval/redaction/c-attack/gt.json --diagnostics --per-sample`（D は `d-synthetic` に替える）。終了コードは合格判定どおり（不合格で 1）。
- 新しい漏れの数え方: `--baseline 旧レポート.json` を足すと、旧レポートで漏れていなかった GT の領域が今漏れた件数（`newLeaks`）と、その領域（ファイル名・領域番号・種類）を出す。旧レポートは `--per-sample` 付きで出したものが要る。指標の定義は [API_LAYER.md の「レシートのマスキング評価」](../../docs/API_LAYER.md)。
- Δ の校正（A で一度だけ、Mac で）: `swift run --package-path apps/ios -c release km-receipt-redaction-eval <A の画像> <A の gt.json> --calibrate-ink KNOWN.json`。`KNOWN.json` は `{"none": [{"file": "...", "index": 0}], "unresolved": [...]}` の形で、Mac の中だけに置く（リポジトリに入れない）。`none`・`unresolved` に書ける領域は、KNOWN を作った時点の A の v1 の漏れに限られ、`ink` は「v1 の漏れのうち `none`・`unresolved` に無いもの」として導かれる。v1 の漏れは GT とマスクの両方で決まるので、GT を変える（回転対応など）と、書いた領域が v1 の漏れでなくなって KNOWN が無効になりうる。無効な領域があると実行はエラーになる（Mac のレーン経由では原因が出ず `run-failed` だけが返る）。GT を変えたら、`none`・`unresolved` の各領域が今も v1 の漏れかを確かめて KNOWN を直し、導かれる `ink` も見直してから実行する。出力は採点レポートとは別の JSON で、ゲートは判定しない。Δ* の決め方と出力の項目は [API_LAYER.md の「Δ の校正」](../../docs/API_LAYER.md)。Δ* が決まったら `EvalInk.delta` を変える別の PR を出し、そのコミット・日付・`knownSHA256` をコメントに書く。過去の Δ* = 48 の記録は、実行コミット `4efb32a`、2026-12-04、`knownSHA256` `8b3e673589cb4907a71273535d00097d425271d4ba2c9c3f3f8ad4018205e5ef`（[API_LAYER.md の「Δ の校正」](../../docs/API_LAYER.md) に同じ記録がある）。現在の Δ* = 36 の記録は、実行コミット `e5b63073a7bbd94d23b057e1db5e4e5f8c54cf68`、2026-12-07、`knownSHA256` `e7b567148002a9f08dd04c615a4b5b8ffb91341c8d4f7d64e6c35ae6a6c1f529`（KNOWN-v4）、較正 run `20261207T224644-b18f1e`（`selectedDelta` = 36）。A セットの実測で Δ=36 のときだけ数字が残っている実インク領域（`restaurant_0125` r0）を漏れとして検出でき、字形のない暗い帯（`restaurant_0125` r1）は指標の盲点として KNOWN-v4 で `none` から `unresolved` へ移した（保持率とマスク面積は Δ によらず同一）。
- 1 ファイルだけ評価: `--only <ファイル名>` は GT の `file` と同じ名前の 1 件だけを評価する。GT に無い名前は終了コード 2。報告の形式は変わらない。止まったサンプルの検出エラー詳細（`detection_error` のとき）は、`--per-sample` を付けたときだけ `perSample[].detectionFailure`（`errorType`・`domain`・`code`・`description`・`ocrPasses`）に出る。最上位には出さない。
- 切り出し: `--crops-dir <フォルダ>` を足すと、GT の機密領域ごとに、マスク後の画像からの切り出しを `<ファイル名>__<番号>.jpg` で書く。全面の画像は書かない。停止したサンプルには作らない。書けなかった切り出しの名前は標準エラーに出るが、評価は続き、報告は変わらない。`--calibrate-ink` と一緒には使えない。
- 基準値の取り直し: 基準値（`--per-sample` 付きの報告）は `inkParameters` が一致するものだけ `--baseline` に渡せる。定数を変えたら、A・B を測り直す。
- CI: `swift test --package-path .` の中で E が走り、C と D は `KMRedactionEvalBaselineTests` が実際の検出に通して報告を標準出力に `REDACTION-EVAL-BASELINE` つきで出す。基準値が不合格なのは設計どおりなので、この報告はまだ合否を断言しない。ただしインクの自己点検は断言する（C の `sensitive` が 72/72、D が 12/12 でインクを検出すること）。規則が合格基準を満たしたら、報告の断言も足す。
- Linux: GT の読み込み・採点・インクの計算・校正の計算（`EvalKit` の Foundation と CoreGraphics の矩形だけの部分）は Swift 6.2.1 の Linux ツールチェーンでビルドでき、採点・校正のテストが通ることを 2026-12-04 に確認した。E と合成セットの整合は `KakeiMatchCore` を読むため、この確認の対象外。画像の復号（ImageIO）と Vision を使う部分は macOS だけ。

## 規則の発火記録

`--diagnostics` のとき、マスクごとに「そのマスクを作った規則」を記録する（形式は [API_LAYER.md の「規則の発火記録」](../../docs/API_LAYER.md)）。

- 数える単位は、最後に描画したマスク（採用・停止を問わない）。
- 規則別件数は、その規則を集合に含むマスクの数。1マスクが複数の規則を持つと、それぞれに1ずつ数えるので、規則別件数の合計はマスク数を超えうる。
- 報告の `maskRuleCounts`（全体）と、`--per-sample` 付きのときは画像ごとの `maskRuleCounts`。記録は規則の識別子と件数だけで、認識した文字列は入らない。
- 報告の `maskRuleFieldCounts`（規則 × GT 項目）は、同じマスクが覆った GT 項目の種類（`date`・`item` など）ごとに数える。形と数え方は [API_LAYER.md の「規則×GT 項目の重なり」](../../docs/API_LAYER.md)。どの (規則, 項目) の件数も、その規則の `maskRuleCounts` を超えない。

## IngCrowd（A・B）

- 実物: IngCrowd「Japanese Receipt Image Dataset (Detailed Annotations)」100枚。Inspiron の `~/dev/receipt-ocr-bench-vl/data/raw/`（`images/`・`annotations.json`・`README.md`）。`data/bench100/` は同じ画像（SHA-256 が一致）。ライセンスは CC BY-NC 4.0（非商用の研究、クレジット必須）で、リポジトリに入れない。
- 分割: `ingcrowd-split.json` に A 61枚・B 39枚を記録した。カテゴリごとに、ファイル名の SHA-256 の順に並べて先頭の round(0.6 × n) 枚を A、残りを B とする。`uv run tools/ingcrowd_split.py verify IMAGE_DIR ingcrowd-split.json` で画像との一致を確かめられる。
- GT の下書き: `uv run tools/ingcrowd_to_gt.py annotations.json ingcrowd-split.json OUT_DIR` が IngCrowd の注釈から `gt-A.json`・`gt-B.json` と、文字位置で切り出したため人が見るべき箱の一覧 `review-*.json` を作る（出力はリポジトリの外に置く）。
- 注意: IngCrowd は一部の画像で個人情報が黒塗り済み（63枚に `pii` 領域がある）で、取引番号・バーコード・QR は黒塗りされていない。注釈は全文の書き起こしではなく、注釈の無い端末ID・お客様No・問い合わせ番号・有効期限などが写っている画像がある。したがって IngCrowd の漏れの測定は、下書きの `phone`・`barcode` に人が足した範囲に限られ、カード番号や会員番号の本物の漏れは C と C' で測る。

## 既知の限界

- 停止理由は `KMVisionRedactor.StopReason` の6つ（`input_rejected`・`unreadable`・`residual_sensitive`・`pixel_gate_failed`・`oversize`・`detection_error`）を `EvalRunner` がそのまま写す。`verification_failed` は旧いレポートとの互換のために残っているが、いまは出ない。`--diagnostics` は、OCR の信頼度（`ocrConfidence`）と、受け入れたパスの分布（`acceptedPassDistribution`）を足すだけで、停止理由には影響しない。`ocrConfidence` は redactor の Pass 0 の OCR 結果で、評価が別に OCR を走らせて測るものではない（下の「`ocrConfidence` の測り方が変わった」）。
- 登録番号（`T`＋13桁）と明細行の中の 13 桁の JAN は、GT の基準の「13〜19桁は隠す」と「明細行の品目コード・登録番号は残す」の両方に当たる。登録番号は残す側に決めてあり（C・D・E）、明細行の JAN は E の `undecided-01`・`02`・`05`（status は decided）で「隠す」と断言している。PR-3（#548）の裁定: きれいな T＋13 桁は、ラベルの有無にかかわらず残す（会員番号などに支配された行を除く）。接頭辞が崩れた形（7・I・1・l・D）と接頭辞のない 13 桁は、同じ行に `登録番号`／`適格請求書` のラベルがあるときだけ残す。品目行の 13 桁 JAN は隠す（利用者の決定、2026-12-04）。登録番号の支配ラベルは、数字の直前で一番近いラベルで決める（登録番号系なら残し、それ以外の機密ラベルなら隠す）。
- `p95Seconds` に並列負荷が混ざる: `KMRedactionEvalBaselineTests` と `EvalRunner.calibrate` は最大 4 並列で画像を処理するため、そこで出る `p95Seconds` は CPU 競合を含み、直列で測った値より大きくなる。この変更の前後で c-attack の p95 が 2.78 秒から 3.02 秒になり、`gates.p95Seconds` が true から false になった。いまはこの項目をアサーションしていないので CI は落ちない。レイテンシ自体を比べるときは、既定が直列（`maxConcurrency: 1`）の CLI の値を使い、並列で測った値と混ぜない。
- `ocrConfidence` の測り方が変わった: 以前は評価独自の OCR で測っていたが、いまは redactor が再エンコードした JPEG に対する Pass 0 の OCR で測る。そのため、この変更の前後で値は連続しない。d-synthetic は lines が 536 から 537、below06 が 240 から 245、c-attack は below06 が 190 から 192 になった。以前の報告と `ocrConfidence` を直接比べて劣化・改善と読まない。
