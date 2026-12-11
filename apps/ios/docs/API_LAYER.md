# iOS API 層（Issue #240 Phase 6）

## 結論と実装範囲

`API/KMWorkerAPI.swift` はネイティブ専用 Worker 境界の通信アダプターです。Passkey 操作（退役）の `AuthenticationServices` adapter は残るが呼びません。App Attest は `DeviceCheck` adapter に分離し、どちらもprotocol stubで置き換えられます。画面と `Data/` は変更しません。通常の家計操作はCloud accountへ依存させません。[構成: docs/ARCHITECTURE.md、実装: API/KMWorkerAPI.swift / KMNativeSecurity.swift]

**既定の `.native` は全要求で Origin / Cookie を送らず、`/api/native/*` のみを呼びます。** App Attestが非対応の端末ではネイティブのクラウド機能を停止し、TurnstileやPWA経由へfallbackしません。`.existingWorkerCompatibility` は従来Worker APIを使う明示的な互換モードで、アプリ真正性の証明ではありません。Worker 側の合成証明書・D1 のテストは残る（Passkey のテストは S6・S7 で撤去）。署名済み実機から実サーバーへの通信は未確認です。[Workerの設計と公開前手順](../../../docs/NATIVE_APP_AUTH.md)を参照してください。

```swift
// Preview は合成データ専用。資格情報の Keychain service も host ごとに分かれる。
let config = try KMAPIConfiguration(
    baseURL: URL(string: "https://preview.example.test")!,
    originPolicy: .native
)
let api = KMWorkerAPI(configuration: config)
```

本番の既定 URL は `https://kakeimatch.yhgry.workers.dev`。HTTPS origin のみ許可し、userinfo・path・query・fragment・非標準 port は拒否します。Keychain service はhost別で、`WhenUnlockedThisDeviceOnly`・同期なしです。ネイティブセッション（ゲスト）、App Attest key IDは分離して保存し、短期AI tokenは再起動後に復元しません。provider API key、bootstrap secret、JWT署名鍵は端末へ持ちません。自動再試行、redirect追従、HTTP cache、共有Cookie jarを使いません。[実装: API/KMCloudCredentials.swift、API/KMWorkerAPI.swift]

## Native API と端末認証

`.native` のURLは `/api` を `/api/native` に置き換えます。`GET /api/native/config` は端末認証前に確認できる公開情報です。鍵登録は専用のchallenge経路を使い、検証完了までネイティブセッションを発行しません。設定値がない場合はWorkerの `available:false` を表示し、その他のnative要求は `503 not_configured` などの理由で失敗として扱います。成功要求にもOrigin/Cookieを付けません。

| 操作 | native要求と検証 |
| --- | --- |
| 設定 | `GET /api/native/config`。`available`、`rpId`、`appAttestEnvironment` の相互整合を検証。RP IDは接続hostと一致必須 |
| 鍵登録 | 一度だけ `DCAppAttestService.generateKey()` し、Appleが返すcanonical標準base64・32-byte key IDをhost別Keychainへ保存。challengeはcanonical base64urlで、復号後が必ず32 byte・120秒以内。`attestKey` のclientDataHashはその32 byteへのSHA-256。成功登録フラグを保存し、以後attestしない。失敗時に別鍵を自動生成しない |
| ゲスト | `purpose:guest` challenge後にApp Attest assertionを送り、`POST /api/native/guest` の43文字sessionToken・最大14日期限を保存。Turnstileのゲスト作成（退役）はネイティブでは使わない |
| AI token | `purpose:token` challengeとNative sessionによるApp Attest assertionで43文字・最大600秒のopaque tokenを取得。残り30秒を超える間だけメモリcacheを再利用し、Keychainへ保存しない。AI要求はBearer opaque token、usageはNative sessionを使う |
| Passkey | 退役。`/api/native/passkey/*` は410を返す。アプリはPasskeyを使わない |
| その他 | 既存APIのmethod/body/response schemaを維持してnative pathへ移行。ログアウト（signOut）と本人削除（deleteAccount）の経路はWorkerで退役（410）。AI tokenの消去（clearAccessToken）ではゲストの合言葉・ネイティブセッション・家計データを保持 |

画面との接続（退役分）: 設定のログイン・Passkey画面は S6 で撤去済み。`KMNativeAuthService` の要件のうち、Passkey・ログアウト・本人削除の経路は画面から呼ばれず、Worker 側は410を返す。iOS 側の死に経路（`accountSession`・`listPasskeys`・`deletePasskey`・`signOut` と、それぞれの `KMWorkerAPI` の実装）は PR #463 で削除する（#463 が未マージの間は残る）。`deleteAccount` は残り、テストだけが呼ぶ。ゲストの利用状況は `usage` で読む。画面は `KMRepositories` を参照しないため、認証できない状態でも端末内の家計簿は動き続ける。

未ログインでAIを使う最初のレシート読み取りは、token取得が `nativeAuthenticationRequired` で止まった時に確認ダイアログを出し、`createNativeGuest()` の後に同じ写真の読み取りを再開します。これはPWAのTurnstile確認に相当するゲートで、キャンセル・失敗でも画像と手入力は保持します。ゲスト作成の日次上限はWorkerが決め、端末は結果だけを表示します。

SimulatorまたはApp Attest非対応端末はnativeクラウド認証・AI利用を行いません。ローカル家計機能は別境界なので継続します。Fake adapterでのテスト成功はAppleサービス・実端末・実Workerの成功を意味しません。`project.yml`はTeam IDを含まず、`KM_DEVELOPMENT_TEAM` は署名環境から指定します。`KM_APP_ATTEST_ENVIRONMENT` はbuild configurationごとの既定値を持ち、Debugは `development`、Releaseは `production` です。`KM_NATIVE_HOST` は `kakeimatch.yhgry.workers.dev` が既定値で、アプリの `KMNativeAPIHost` と `webcredentials:` entitlementの両方へ同じbuild settingを渡します。preview buildではこの値をpreview hostへ上書きし、previewのAPI URLとAssociated Domainsを一緒に切り替えます。本番entitlementのままpreview URLだけを指定してはいけません。`KMAPIConfiguration` はアプリbundleの `KMNativeAPIHost` を既定接続URLに使い、値が欠損・不正なら初期化を失敗させます。Xcodeの `INFOPLIST_KEY_` は既知のキーしか生成plistへ反映しないため、`project.yml` の `INFOPLIST_FILE`（`Config/Info-*.plist`）が `$(KM_NATIVE_HOST)` を `KMNativeAPIHost` として生成plistへ展開します（ビルドの後段で注入するとplist生成の順序次第で消えるため、plist生成そのものに含めます）。テスト等の明示URL注入以外にhost discoveryやproduction hostへのfallbackを行いません。Workerのconfig応答で `rpId == 接続host` を検査し、不一致は拒否します。previewは本番と異なるRP ID / Keychain serviceを使います。

Apple公式資料では、Passkey用platform providerの役割とRP ID指定、App Attestの端末側鍵生成・attestation/assertion、Associated Domainsのwebcredentials entitlementが定義されています。実装は公式APIの責務に留め、server-side検証を端末で代替しません。[Apple Passkeys: `ASAuthorizationPlatformPublicKeyCredentialProvider` / “Supporting passkeys”; Apple DeviceCheck: `DCAppAttestService` / “Establishing your app’s integrity”; Apple Xcode: “Supporting associated domains”]

## endpoint 一覧（現行 Worker）

この節の正本は `workers/ai-gateway/src/hosting.ts`（公開入口と410）、`workers/ai-gateway/src/native-auth.ts`（ネイティブ境界）、`workers/ai-gateway/src/worker.ts`（AIの処理と利用量）。下表の JSON は省略記法であり、`?` はキー省略可、`T|null` は null を許す値です。

認証記号: **N** = `Authorization: Native <43文字のネイティブセッション>`（発行から14日固定）、**B** = `Authorization: Bearer <43文字のAI token>`（最大600秒、専用audience）、**A** = App Attest assertion を `purpose` 付きの challenge 経由で送る要求。ネイティブ要求は Origin と Cookie を受け付けず、403 を返します。Cookie は認証に使いません。

| method / path | request | response | 認証 |
| --- | --- | --- | --- |
| GET `/api/native/config` | なし | `{available:Bool,rpId:String|null,appAttestEnvironment:String|null}` | 公開 |
| POST `/api/native/challenge` | `{purpose:attest|guest|token,keyId}` | `{challengeId,challenge,expiresAt}`（120秒・一回限り） | `token` は N |
| POST `/api/native/attest` | `{challengeId,keyId,attestation}` | `{registered:true}` | App Attest の鍵登録 |
| POST `/api/native/guest` | `{challengeId,keyId,assertion}` | 201 `{sessionToken,expiresAt}` | A。ゲスト作成は日次上限あり |
| POST `/api/native/ai/token` | `{challengeId,keyId,assertion}` | 200 `{token,expiresAt}` | N + A。opaque、最大600秒 |
| POST `/api/native/ai/gemini`・`/payroll`・`/jev`・`/category-suggestion` | 各AI要求（下記） | 各AI応答 | B |
| GET `/api/native/ai/usage` | なし | 付与あり `{plan,period:"month",month,used,limit,remaining,supportId}`、付与なし `{plan:guest|free,period:"day",day,used,limit,remaining,supportId}` | N |

`supportId` は利用者の内部IDで、問い合わせのときの照合に使います。画面には表示しません。

退役した経路は410 `{error:"gone"}` を返します。ネイティブでは `/api/native/passkey/*`、`/api/native/auth/*`、`/api/native/account/*`、`/api/native/contact*`、`/api/native/ai/costs` です。Web の `/api/auth/*`、`/api/account/*`、`/api/ai/*`、`/api/contact*`、`/api/ai/guest` は公開入口（`hosting.ts`）で410を返します。

管理画面（`/admin`、`/api/admin/*`）は Cloudflare Access の JWT で認可し、ネイティブアプリは呼びません。

退役: 招待・回復の `POST /api/account/{invites,recovery}` は単位1で削除し、410を返す。アプリに管理者 secret を入れない。admin Inbox API も対象外。

### JSON の詳細と検証

- **Receipt**: `documentKind:receipt|not_receipt|unknown`、`merchant:String|null`、`purchasedDate:YYYY-MM-DD|null`、`purchasedTime:HH:MM|null`、`totalAmountYen:Int|null`、`taxAmountYen:Int|null`、`items:[{name,amountYen:Int|null,quantity?:Decimal>0,unitPriceYen?:Int|null}]`、`adjustments?:[{label,amountYen:符号付きInt,targetItemIndex?:Int|null}]`、`warnings:[{field:既知field|null,code:String(1…100),message:String(1…500),index?:Int|null}]`。各配列最大100、一般テキスト最大500。index は実際の対象配列内だけ。warning code はWorker仕様上自由な識別文字列であり、未知codeを既知状態へ読み替えない。[Worker (2026/10), receiptResultProblem]
- **Payroll**: `documentKind:pay_slip|not_pay_slip|unknown`、`employerName,paymentDate,payPeriod` はnullable、`payType:salary|bonus|other`、`grossPayYen,netPayYen` はnullable整数円、`deductions:{incomeTaxYen,residentTaxYen,healthInsuranceYen,pensionYen,employmentInsuranceYen,otherYen,totalYen}` は全キー必須nullable整数円、`allowances:[{name,amountYen}]`、`warnings:[{field:既知field|null,code:unreadable|uncertain|amount_mismatch}]` 各最大30。ラベルはNFKC後の7桁以上の番号、氏名・住所等の識別情報ラベル、URL、@を拒否。支給日補完・手取り再計算はしない。[Payroll (2026/10), payrollSchema]
- **Choice**: `{type:choice,choice:候補内ID,confidence:Decimal(0…1),probabilities:{全候補ID:Decimal(0…1)}}`。回答キー集合・候補集合が要求と一致し、確率和の誤差が0.02以内、choice が最大確率であることを検証する。画面の提案値はPWAと同じく最大確率0.75以上・2位との差0.15以上の時だけ返す。[PWA (2026/10), safeCategoryResponse]
- **分類要求**（route名 `/api/ai/jev` と費用応答の `jev` キーは旧provider名の名残で、現在の送信先はGemini Decisions API）: Geminiの同じ抽出値を元に店名・品目名を200 UTF-16単位以内、先頭30品目に絞る。学習済みの分類を先に適用し、未分類indexだけを渡す責任は呼び出し元サービスにある。候補は1…100件、ID一意・1…128文字、名前1…100文字。ローカル学習履歴・画像・家計簿全体を送らない。[PWA (2026/10), local-receipts.ts / local-category-learning.ts]
- **Cost（保存形式。`/api/ai/costs` は退役）**: `{requests,inputTokens,outputTokens,costUsdMicros,unknownRequests}` は非負の安全整数。合計料金・不明件数はprovider和と一致、`unknownRequests<=requests`。通貨はUSD。金額にDoubleを使わない。[Costs (2026/10), monthlyCosts]
- **Diagnostic**: `{version:1,currentScreen:固定語彙,network:online|offline,events:[固定語彙event]最大20}`。eventはscreen_open/action/error/network、相対秒は0…900。PWA recorderはメモリで40件・15分だけ保持し、contact内の操作を除外し、利用者の明示同意時だけ添付する。iOSも同じrecorderを `Core/Diagnostics/ContactDiagnosticRecorder.swift` に持ち、40件・15分・contact除外・明示同意の条件と、画面名・操作種別・安全なエラーコード・オンライン状態・相対秒だけの固定語彙を揃えた。iOSは送信前に同じschemaで自己検証し、未知キー・未知値・欠けた項目を含む診断情報は送らない。問い合わせ送信の経路（`/api/native/contact*`）は単位1で410を返す。この schema は退役前の契約の記録として残す。任意文字列JSONを受ける代用品は作らない。[Contact (2026/10), parseDiagnosticContext; PWA, contact-diagnostics.ts; 実装: Core/Diagnostics/ContactPresentation.swift / KMWorkerAPI.swift]

すべての応答はJSON Content-Type・1 MiB上限・形の検証を経てCodableへdecodeする。未知キー、未知enum、欠けたnullable必須キー、整数円の小数・負値・JS安全整数超過、実在しない日付、範囲外indexを正常値として返さない。Receiptの日付はWorkerの簡易正規表現より厳しく暦日を検証する。欠損を空値に置換しない。[実装: KMAPIValidation.swift / KMAPIShapes.swift]

### AI応答のschema照合（2026/10 監査）

Geminiのレシート、Gemini Decisionsのカテゴリ分類、Geminiの給与明細について、PWA/Worker側のschema（`src/lib/receipt-extraction.ts`、`workers/ai-gateway/src/worker.ts`、`workers/ai-gateway/src/payroll-schema.ts`）とiOSの `KMAPIShapes` を項目ごとに突き合わせた。**追加が必要な検証は見つからなかった。** 下表の項目はすべてAPI境界で拒否し、`KMAPIError.invalidResponse` として呼び出し側の保存・表示処理へ渡さない。合成した不正fixtureは `KakeiMatchTests/APIClientTests.swift` の `aiResponsesRejectNestedUnknownKeysMissingRequiredNullsAndReferenceViolations`、`jevChoiceMustBeTheHighestProbabilityForEveryRequestedCategory`、`rejectsRangesMissingNullsAndUnknownEnums` で固定する。

| 観点 | レシート (`/api/ai/gemini`) | カテゴリ分類 (`/api/ai/jev`・`category-suggestion`) | 給与明細 (`/api/ai/payroll`) |
| --- | --- | --- | --- |
| 未知キー | 全objectで拒否（`KMAPIShapes.receipt`） | answerは`type`/`choice`/`confidence`/`probabilities`の4キー完全一致。responseは`model`/`answers`のみ | 全objectで拒否（`KMAPIShapes.payroll`） |
| nullと欠落 | nullableでもキー必須。省略可は`adjustments`と要素の`quantity`/`unitPriceYen`/`targetItemIndex`/`index`のみ | `type`/`choice`/`confidence`/`probabilities`の欠落と、要求外・欠けた回答キーを拒否 | nullableでもキー必須。`deductions`の7キー、`allowances[].amountYen`、`warnings[].field`の欠落を拒否 |
| 型 | object/array/string/number/boolとenum。日付・時刻は文字列 | `type=choice`、`model`は非空string、確率・confidenceはnumber | enumは`documentKind`/`payType`/warningのfield・code。日付は文字列 |
| 範囲 | 金額は0…JS安全整数、`quantity>0`、`HH:MM`、実在する暦日 | confidence・確率は0…1、確率和は1±0.02、`choice`は最大確率 | 金額は0…JS安全整数、`payrollText`は1…120、実在する暦日、NFKC後の個人識別情報を拒否 |
| 整数円 | `Decimal`で整数判定し、±9,007,199,254,740,991に制限 | 該当なし | 同左 |
| ID参照 | `targetItemIndex`はitems内、warningの`index`は対象のitems/adjustments内 | 回答キーは要求キーと一致、`choice`と確率キーは候補IDのみ。`category-suggestion`の`categoryId`はnullか候補内 | 該当なし |
| 件数上限 | items・adjustments・warningsは各100 | answers・probabilitiesは100、候補は1…100 | allowances・warningsは各30 |
| PWA/Workerとの差 | Workerが行う日付・時刻・quantity 0の正規化は行わず、不正として拒否する（厳しい側） | 同等。`/api/ai/jev` の提案値はPWAと同じく最大確率0.75以上・2位との差0.15以上の時だけ使う。`category-suggestion` はWorkerがconfidence 0.4以上の時だけ `categoryId` を返し、アプリ側では閾値を判定しない | 同等 |

`classify` は上表に加えて、`answers` のキー集合が要求した`category`/`item_N`と一致すること、各確率キーが要求候補のID集合と一致することを検証する。`ReceiptModel` の `invalidAndNonReceiptResponsesDoNotReplaceManualInput` は、不正応答で手入力や保存済み抽出が置き換わらないことを合成fixtureで確認する。

## 認証・有効期限・エラー

以下のJWT / Cookieの説明は従来Worker互換モードのものです。native modeは前節の固定期限session・opaque AI tokenを使い、Set-Cookieを保存しません。

アカウント優先で `/token` を呼び、401時だけ保存済みゲストへ切り替える。問い合わせ（退役）は `allowGuest:false`。保存済みゲストが無効なら合言葉を削除し、勝手に新規作成しない。JWTの残り時間が**30秒超**の時だけメモリキャッシュを再利用し、account限定要求にguest JWTを使わない。JWT発行の最大期限は600秒として検証する。401後に有料要求を自動再送しない。この互換モードの `/api/ai/token`・`/api/ai/usage`・`/api/ai/guest` は公開入口で410を返すため、既定の `.native` では使わない。[PWA (2026/10), ai-auth.ts / guest-ai.ts; 実装: KMWorkerAPI.swift]

端末合言葉、ネイティブセッション、短期AI tokenはhost別Keychain serviceへ保存する。`WhenUnlockedThisDeviceOnly`、同期なし。AI tokenは再起動後に**Keychainから復元しない**。期限更新・logoutで削除する。再起動直後は古いKeychain JWTが残っていても読まず、次のtoken要求前に削除する。sessionは14日、ネイティブセッションは発行から14日固定で、利用に応じて延長しない。共有Cookie jarやSafari Cookieを暗黙に流用しない。`installAccountSession` は将来の承認済み認証adapter用の境界であり、利用者にCookieの貼付けを求める導線ではない。[Cloud account, Passkeyとsession; 実装: KMCloudCredentials.swift / KMWorkerAPI.swift]

AI tokenの消去（`clearAccessToken()`）はAI tokenだけを消し、ゲストの合言葉・ネイティブセッション・家計データを消さない。ログアウト（`signOut`）の経路は退役（410）で、`signOut` は PR #463 で削除する。本人削除（`deleteAccount`）もWorkerで退役（410）しており、iOS 側は残るがテストだけが呼ぶ。実行中の古い資格情報による応答は世代番号で拒否する。APIは家計Repositoryを参照しない。[実装: KMWorkerAPI.swift]

| Worker error | iOS enum | PWA対応・画面への引き継ぎ |
| --- | --- | --- |
| 401 unauthorized | authenticationRequired | auth_required。画像を残しサインインを案内 |
| 429 ai_quota_exceeded | quotaExceeded | quota。account月次/guest日次を区別 |
| 503 ai_temporarily_paused | aiTemporarilyPaused | offline_or_unavailable。利用枠超過とは別。手入力を続ける |
| rate_limited | rateLimited | 要求集中、しばらく待つ |
| invalid_provider_response / schema不正 | invalidResponse | invalid_ai_response。確認値を上書きしない |
| invalid_flow | invalidFlow | 同じフローを勝手に作り直さず、手動選択/明示再解析 |
| provider_timeout / provider_unavailable | providerTimeout / providerUnavailable | 通信/サービス一時障害 |
| forbidden_origin / untrusted_origin | forbiddenOrigin | ネイティブ互換境界。認証切れと混同しない |
| not_configured | notConfigured | AIを現在利用できない |
| bot_check_failed / guest_limit_reached | botCheckFailed / guestLimitReached | 確認失敗/ゲスト作成上限 |
| URLSession通信失敗 | network | offline_or_unavailable。cancelはCancellationErrorのまま |

PWAのレシート文言は `receiptMessage(isGuest:)` に対応する。contact画面は `contact-ui.ts:errorMessage`、給与明細画面は `payroll-ui.ts` の文脈別文言に合わせる。APIは生のserver message・未知errorを画面へ出さない。[PWA (2026/10), gatewayError / contact-ui.ts / payroll-ui.ts]

問い合わせのnative経路（`/api/native/contact*`）は単位1で410を返すため、以下の応答は退役前の契約として残す。旧経路は `/api/native/contact` がbodyをそのまま `/api/contact` へ転送していた。Worker設定不足は `503 not_configured`、未ログインは `401 unauthorized`、不正な本文・診断情報は `400 invalid_request`、同じflowIdで内容を変えた再送は `409 invalid_flow`、レート制限は `429 rate_limited`、保存鍵の設定不良も `503 not_configured` で返る。iOSはこれらを既存の `KMAPIError` へ分類し、ログイン・設定不足・入力・混雑を別の文言にする。SimulatorやApp Attest非対応端末は要求前に `nativeUnsupported` で止まり、通信失敗として扱わない。[Worker (2026/10), handleRequest / contact.ts / native-auth.ts; 実装: KMWorkerAPI.swift / ContactPresentation.swift]

## 画像・音声の前処理

**通常レシート**はPWAの送信前縮小・変換・自動マスキングが存在しない。保存時はJPEG/PNG/WebP・署名・10 MiB上限、送信時はBase64化し6 MiB超を拒否する。iOS は送信前に画像を JPEG に描き直し、長辺を3200pxまでに縮小し（拡大はしない）、元画像のメタデータを除去する。6 MiBの判定は縮小後の画像に対して行う。端末内の文字・バーコード検出で機密情報を隠し、再検証に通った `KMRedactedReceiptImage` だけを送信する。マスクを検証できない場合は送信を停止する。設定の「レシートのマスキング」（`KMAppSettings.receiptMaskingEnabled`、既定オン）をオフにした場合に限り、この検出と再検証を行わず、`prepareReceipt` で JPEG に描き直しメタデータを除去しただけの画像を送る（`KMRedactedReceiptImage.prepare(maskingEnabled:)`）。HEIC は拒否する。[PWA (2026/10), local-receipts.ts:analyze; Security, Cloud account and AI]

**給与明細**は `financial-image.ts` と同じく、JPEG/PNG/WebP・20 MiB以下を入力とし、向きを反映、長辺最大1800px、利用者指定の正規化座標の矩形を黒塗り、最小幅/高さ0.005、JPEG品質0.9で新しいラスタを作り6 MiB以下にする。`KMMaskedPayrollImage.prepare` は確認Boolなしに作れない。EXIF/GPSを引き継がない。自動個人情報検出はしない。`Features/Payroll/PayrollView` がマスキング画像・同意を表示し、送信後/失敗/画面移動時に画像を破棄する。SwiftのData/URLSessionのコピーを含む全メモリのゼロ消去は保証しない。CanvasとImageIOのJPEGは同一bytesではない。[PWA (2026/10), financial-image.ts / payroll-ui.ts; 実装: API/KMUploadMedia.swift / Features/Payroll/PayrollView.swift]

音声（PWAのみ）は2 MiB上限と形式署名を検証する。MP4は要求では`audio/mp4`、WorkerがGoogle向けに`audio/m4a`へ変換する。最大60秒の録音停止・同じ録音flowIdでの明示再試行・画面移動時停止はUI側で実装する。APIは録音しない。iOSは利用者の決定により音声入力（録音・文字起こし）を作らず、`/api/contact/transcribe` を呼ばない。設定の「お問い合わせ」行にも「声でも送れます」を出さず、問い合わせ画面にも音声の文言・ボタンを置かない。[Contact (2026/10), parseContactInput / transcriptionPayload; docs/CONTACT.md; 利用者決定 2026/10]

レシート/給与の新しい明示読み取りはUUIDv4を使う。カテゴリ分類はGeminiと同じflowIdと抽出値に結び付く。サーバーのフローは開始から10分・各段階最大3試行、カテゴリ候補更新でflowを勝手に再発行しない。問い合わせ最終送信は同じ内容とflowIdで冪等、結果不明時は自動再送しない。MoneyForward提案も利用枠と費用制限を通る。[Cloud account, AI entitlementと利用量; Worker, categorySuggestion; Contact, サーバーの記録と二重投稿]

## Worker側のnative契約

| 境界 | native契約 |
| --- | --- |
| GET config | `{available,rpId,appAttestEnvironment}` を返す。未設定時は利用不可にし、native credential endpointは失敗閉鎖 |
| challenge/attest | purpose別に32-byte challengeを発行し120秒で失効。登録済み鍵、nonce、counter/replay、App ID、環境をWorkerで検証 |
| guest/session | guestは同じApp Attest鍵から同じuserを再利用し、session tokenは14日固定。AI token発行はネイティブセッションとApp Attest assertionで認可する |
| Passkey | 退役（410）。Passkeyの検証とchallenge状態は現行Workerにない |
| preview | host・RP ID・App Attest環境・Keychain serviceを本番から分離。previewは合成データ専用 |

この表のendpoint・schema・期限は現行Worker（`native-auth.ts`）と対応します。ネイティブのゲスト作成、AI token、Origin拒否、利用枠・費用停止はWorker側のテストで検証します。Passkeyの検証は退役により対象外です。Apple資料ではPasskey platform providerがRP IDとchallengeを使うこと、App Attestで鍵・attestation/assertionを生成してサーバーが検証すること、Associated Domainsにwebcredentials entitlementが必要なことを確認しました。[Apple Passkeys / Apple DeviceCheck / Apple Associated Domains、参照資料]


## 検証と未実装

`KakeiMatchTests/APIClientTests.swift` はSwift Testing + URLProtocolおよびApp Attest stubでnative config、App Attest/guest/token/AI要求、Origin/Cookie不送信、base64url challenge hash、token期限と互換APIの既存検証を確認する。AI応答はレシート・カテゴリ分類・給与明細それぞれの未知キー、nullable必須キーの欠落、型・範囲、整数円、ID参照、件数上限を合成fixtureで拒否することを確認する。実Worker、Apple App Attest、実Passkey、Geminiへ接続しない。LinuxにXcodeがないためmacOSの`ios.yml`成功が必要です。[実装: APIClientTests.swift; .github/workflows/ios.yml]

CI は `CODE_SIGNING_ALLOWED=NO` のため、Keychain の保存・更新・削除・host分離・`WhenUnlockedThisDeviceOnly`・エラー時の拒否は Security API 呼び出しだけを stub にして検証する。署名済みアプリでの実 Keychain の読み書きは別途実機確認が必要。互換モードのCookie更新テスト（`guestDailyUsageAndCookieRefreshFollowServerValues`）は固定時計と同じ基準の Expires を使い、実時計に依存する Max-Age で判定しない。給与画像は縮小寸法・黒塗り・逆方向の矩形指定・GPS非継承を合成画像で確認する。[実装: APIClientTests.swift / KMCloudCredentials.swift; .github/workflows/ios.yml]

未確認・未実装: Swiftクライアントから実Workerへのend-to-end通信、実機でのApp Attest検証、署名済みbuildのentitlement、実際のApple App ID prefixとAssociated Domainsの一致、実機Keychain、診断recorder/添付、録音UI。レシートのゲスト確認はstubとXCUITestで検証し、実端末のAASA・App Attestは未検証です。Simulator / App Attest非対応時はクラウド機能を停止します。Team IDはソースへ置かず、利用者がCookieを貼り付ける導線は提供しません（`installAccountSession` は境界のAPIで、テストだけが呼ぶ）。[実装: API/]

## 参照資料

注: `apps/pwa` と PWA 由来の参照（`[PWA (2026/10)]`）は、PWA の撤去（#435）より前の 2026/10 時点の記録です。現在のリポジトリには存在しません。

[Worker, 2026/10] KakeiMatch. `workers/ai-gateway/src/hosting.ts`, `workers/ai-gateway/src/{worker,guest-ai}.ts`.

[Account, 2026/10] KakeiMatch. `workers/ai-gateway/src/account-db.ts`（旧 `account-auth.ts` は S7 で削除）、`docs/CLOUD_ACCOUNT.md`。

[PWA, 2026/10] KakeiMatch. `apps/pwa/src/{ai-auth,guest-ai,local-receipts,local-category-learning,receipt-reading-progress,payroll-ui,local-payroll,financial-image,contact-ui,contact-diagnostics,moneyforward-category-suggestion,main}.ts`.

[Payroll / Contact / Costs, 2026/10] KakeiMatch. `workers/ai-gateway/src/{payroll-schema,contact,feedback,ai-provider-costs}.ts`, `docs/{LOCAL_PAYROLL,CONTACT,AI_COST_GUARDRAILS}.md`, `SECURITY.md`.

[Better Auth, 2026/10] Better Auth. Version 1.7.6 distribution source (npm). https://registry.npmjs.org/better-auth/-/better-auth-1.7.6.tgz / https://registry.npmjs.org/@better-auth/passkey/-/passkey-1.7.6.tgz

[Apple Passkeys, 2026/10] Apple. “Supporting passkeys.” https://developer.apple.com/documentation/authenticationservices/supporting-passkeys / “Connecting to a service with passkeys.” https://developer.apple.com/documentation/authenticationservices/connecting-to-a-service-with-passkeys / “ASAuthorizationPlatformPublicKeyCredentialProvider.” https://developer.apple.com/documentation/authenticationservices/asauthorizationplatformpublickeycredentialprovider

[Apple Domains, 2026/10] Apple. “Supporting associated domains.” https://developer.apple.com/documentation/xcode/supporting-associated-domains

[Apple App Attest, 2026/10] Apple. “DCAppAttestService.” https://developer.apple.com/documentation/devicecheck/dcappattestservice / “Establishing your app’s integrity.” https://developer.apple.com/documentation/devicecheck/establishing-your-app-s-integrity / “Validating apps that connect to your server.” https://developer.apple.com/documentation/devicecheck/validating-apps-that-connect-to-your-server

[Apple Web Auth, 2026/10] Apple. “ASWebAuthenticationSession.” https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession

## レシートのマスキング評価

macOS で `swift run --package-path apps/ios km-receipt-redaction-eval IMAGE_DIRECTORY GT.json [--diagnostics] [--per-sample] [--baseline REPORT.json] [--ink-delta DELTA]` を実行する（`--ink-delta` は 16〜64 の整数で Δ を一時的に上書きし、未指定時は既定の 36 を使う）。Δ の校正は `--calibrate-ink KNOWN.json` を付けて別に実行する（後述、`--ink-delta` を併用するとその Δ のみを測る）。評価の部品は `Tools/KMReceiptRedactionEvalKit`（GT の読み込み、インクの計算、採点は Foundation と CoreGraphics の矩形だけで動く。画像の復号と Vision を使う実行部は macOS だけ）で、CLI と CI のテストが同じものを使う。コーパスの分け方・合成セット・実画像の扱いは `eval/redaction/README.md` に書く。

GT は `file`（画像の相対パス）、`fields`、`sensitive` を持つ配列。矩形の JSON 形式は `[[x, y], [width, height]]`（左下原点、0〜1 の座標）で、`fields`・`sensitive` の各要素に任意の `rotation`（度）を付けられる。`rotation` は画像画素空間（左上原点、X 右・Y 下）で回転前の左上角 `(x * W, (1 - (y + height)) * H)` を中心とした時計回りの回転角（度。Label Studio の定義に一致）であり、省略時または `0`（360 の倍数を含む）のときは軸平行矩形として現行どおりに扱う。

- `fields`: `kind` は `total`・`date`・`merchant`・`item` に加えて `price`・`item_code`・`quantity`・`registration_no`。`text` は期待する文字列で、任意の `box`（範囲）を持てる。`box` がある項目は範囲で測る（後述）。`box` が無い項目は従来どおり、再検証後の文字列に `text` が含まれるかで判定する。
- `sensitive`: 従来の矩形だけの配列もそのまま読める（種類は `unclassified`）。種類を付けるときは `{"box": ..., "class": ...}` とし、`class` は `pan`・`masked_pan`・`brand_last4`・`expiry`・`member`・`txn_id`・`account`・`name`・`email`・`phone`・`postal`・`url`・`barcode`。未知の `kind` / `class` や範囲外の矩形は読み込みで失敗する。

### 指標の定義（v2）

測り方は、マスクで覆われた部分の「見た目」ではなく、入力画像に残っている文字や罫線のインク（周りの紙より暗い画素）で決める。`leaksStrict`・`retentionArea` は、旧定義（v1）の値を比べるために併記する。

- **インク**: 入力画像の輝度を、本体と同じ正立化で読む。範囲（`sensitive` の箱と、保持率の範囲）は、画素の中心が箱の中にある画素で測る（回転なしでは左端・下端を含み右端・上端を含まない。`rotation` があるときは画素中心を箱の局所座標 `(u, v)` に逆回転し `0 ≤ u < w` かつ `0 ≤ v < h` で判定する。外側へは丸めない）。紙の明るさ P は範囲そのものの輝度の 90 パーセンタイル、範囲の濃さ C は P と、範囲の輝度の 5 パーセンタイル K との差（いずれも最近傍順位）。インクは輝度が P − D 以下の画素。D = min(Δ, ⌊C/2⌋)、Δ = 36（A の実測により既定値を 48 から更新）。深さを C/2 で頭打ちにするのは、薄い印字の断片を品目と同じ濃さのインクとして数えるため。マスクは本体の描画と同じく、左下原点のまま `.integral` で外側へ丸めてから、上原点の行に直して数える（上原点へ先に直すと、縁がちょうど画素の境界にあるとき浮動小数点の誤差で 1 行ずれる）。K は範囲の暗い側 5% なので、範囲のインクが 5% 未満だと K は紙の明るさになり C = 0 となって、後述の「検出できない範囲」に入る（安全側。v1 で判定する）。
- **検出できない範囲**: D < 16（つまり C < 32）か、範囲のインクが 3 画素未満の範囲。この範囲だけは、インクではなく v1（幾何、面積）で判定する。紙のむらと JPEG のノイズからインクを分けられないため。
- **漏れ（`sensitive`）**: 領域の全体が覆われていれば `covered`。覆い残しがあっても、そこにインクが 3 画素未満しかなければ `margin_only`（漏れでない）。インクが 3 画素以上残れば、マスクが一切重ならない `leak_unmasked`、重なる `leak_partial`。検出できない範囲は `leak_unverifiable`（v1 で漏れ）。紙の明るさ P を範囲そのものから取るので、窓の中の紙が範囲より明るくても、読めるかどうかは範囲の中の地との差で決まる。`leaks` は `leak_*` の件数で、ゲートはこれが 0 件。`leaksByClass` は種類ごとの漏れ件数、`leakKindsByClass` は種類と分類ごとの件数（`stopped` は停止した画像の領域）。`leaksStrict` は v1 の件数。
- **マスクしない種類**: `phone` の領域は、漏れ（`leaks`・`leaksStrict`・`leaksByClass`・`leakKindsByClass`）にも新しい漏れにも数えず、画像ごとの `regions`・`leakedClasses` にも出さない。店舗の電話番号は公開情報で、隠す意味がほぼないため、2026-12-10 に本人がマスク対象から外した。GT には引き続き `phone` と書いてよく、ほかの領域の番号は GT の並びのまま変わらない。インク検出の自己点検には数える（測り方の点検であり、マスクの点検ではないため）。
- **保持（`box` のある項目）**: 項目のインクのうち、マスクに覆われた割合が 10% を超えたら保持できていない。加えて、範囲を「範囲の高さ × 0.5」の幅の列（回転ありでは箱の局所座標 `u` 方向の列）に分け、インクのある列のどれかで、インクの半分を超えて覆われていたら保持できていない（1 文字ぶんを覆うと失敗する）。検出できない範囲（上の「検出できない範囲」）は v1（面積 10%）で判定し、`retentionFallback` に数える。`retention` が v2、`retentionArea` が v1 の値。
- **item**: 先頭・末尾にある、数字（とハイフン）が 8 桁以上続く部分（品目コード）を除いた品目名で測る。範囲の切り方は箱の局所座標上で文字数で等分する（全角も 1 文字として数える。`tools/ingcrowd_to_gt.py` が GT の箱を文字数で切るのに合わせた）。除いたコードは参考として `itemCodes` に出す（13 桁以上と 8〜12 桁に分け、覆われた件数を併記する）。合格判定には使わない。
- **新しい漏れ（`--baseline`）**: 旧レポート（`--per-sample` 付きで出したもの）を渡すと、旧レポートで漏れていなかった GT の領域が今漏れていた件数を `newLeaks` に出し、その領域をファイル名・領域番号・種類だけで `newLeakRegions` に並べる。旧レポートに無い領域は、漏れていなかったとみなす（安全側）。ゲート `newLeaks` は、`--baseline` を渡したときだけ判定に加わる。
- **インク検出の自己点検**: `inkSelfCheck`。`sensitive` の領域のうち、インクを検出できた（C ≥ 32 かつ 3 画素以上）数（`sensitive`）と、`box` のある項目の種類ごとの数（`fields`）を出す。`sensitive` は CI（`KMRedactionEvalBaselineTests`）で、合成セット C は 72/72、D は 12/12 であることを断言する。項目は報告のみ。
- **基準値（`--baseline`）の条件**: 読み込む報告は `inkParameters`（インクの定数：`delta`・`minDepth`・`depthShare`・`paperPercentile`・`inkPercentile`・`minPixels`）が今回の実行と一致するものに限る。一致しない場合や `inkParameters` が無い場合はエラーで終える。定数を変えた後は、基準値を取り直す。

### 出力

従来の項目（`samples`・`stopped`・`leaks`・`p95Seconds`・`retention`・`meetsThresholds`）に加えて、停止率と理由別の内訳（`stopRate`・`stopReasons`）、種類別の漏れ件数（`leaksByClass`）、マスク面積比の分布（`maskAreaRatio`）、合格判定ごとの結果（`gates`・`failedGates`）を含む。上記の v2 と v1 の併記（`leaksStrict`・`leakKindsByClass`・`retentionArea`・`retentionFallback`・`itemCodes`・`inkSelfCheck`・`newLeaks`・`newLeakRegions`）と、使ったインクの定数（`inkParameters`）も含む。`--diagnostics` を付けると各画像に評価独自の OCR を走らせて OCR 信頼度の分布（`ocrConfidence`）を足し、受け入れたパスの分布（`acceptedPassDistribution`）を記録する（処理時間の計測には含めない）。停止理由は `--diagnostics` の有無によらず、レダクターが返したものをそのまま写す。`--per-sample` は画像ごとの結果（ファイル名・停止理由・漏れた種類・保持できなかった項目・マスク面積比・領域ごとの番号、種類、分類）を足す。`detection_error` で止まった画像には、投げられたエラーを `detectionFailure`（`errorType`・`domain`・`code`・`description`・`ocrPasses`）として足す。文字列は出力検査の識別子の形に直すので、空白や日本語は `_` になり、長さは 64 字までに切る。停止理由の集計（`stopReasons`）は変わらない。停止した画像は保持率の分母に含まれる。評価画像と GT は端末内で処理し、出力には認識した文字列も GT の文字列も、領域の座標も含めない。

合格判定は、漏れ 0 件（v2）、停止率 2% 以下、処理時間 p95 が 3 秒以下、保持率（`total` 99・`date` 98・`merchant` 97・`item` 95 %）。`price` 98・`item_code` 95・`quantity` 95・`registration_no` 98 % は、GT にその項目がある場合だけ判定に加わる。`--baseline` を渡したときは、新しい漏れ 0 件も加わる。

### 規則の発火記録（`--diagnostics`）

マスクごとに、そのマスクを作った規則を記録する。規則の識別子は `KMRedactionRule`（`KMRedactionRules.swift`）の raw 値（`label_inline`・`digits_ge12` など）。記録に入るのは識別子と件数だけで、認識した文字列・部分文字列・座標は入らない。

- **記録の場所**: `KMVisionRedactor.Diagnostics.maskRules`。最後に描画した画像のマスクと同じ順に、マスクごとの規則の集合（`Set<KMRedactionRule>`）を持つ。採用された画像と、停止した画像（残留・画素ゲート・ぼけなど）の両方が対象。描画の前に止まった画像は空。
- **付け方**: 検出で作った領域は、その領域を作った規則を持つ。検証パスで残った領域を既存のマスクに統合したときは、その規則を統合先のマスクに加える。新しいマスクになったときは、その規則だけを持つ。パス3で足す観測行は、元になった残留領域の規則を持つ。バーコードは `barcode`、伏せ字の前にある数字は `masked_pan_ink_prefix`。合計行より後ろをまとめて塗る帯は `footer_band`。帯は最初の検出だけで作り、検証の読み直しでは作らない。帯で隠した後の読み直しは、文字を1つでも読めれば読める画像として扱う（元の画像で判定済みのため）。
- **数え方**: 単位は「最後に描画したマスク」。規則別件数は、その規則を集合に含むマスクの数。1マスクが複数の規則を持つときは、それぞれの規則に1ずつ数えるので、規則別件数の合計はマスク数を超えうる。
- **出力**: `--diagnostics` を付けたときだけ、レポートの `maskRuleCounts`（全体）が出る。`--per-sample` を付けたときは、画像ごとの `perSample[].maskRuleCounts` も出る。項目別の内訳は `maskRuleFieldCounts`（次の節）。
- **挙動**: 記録はマスクの幾何・処理順・停止理由・出力に影響しない。規則の識別子を変えると報告の識別子も変わるので、`KMRedactionRule` の raw 値を正とする。

### 規則×GT 項目の重なり（`--diagnostics`）

どの規則のマスクが、どの GT 項目のインクを覆ったかを数える。A の測定で「`digits_ge12` が日付・品目を覆った件数が減った」ことを確かめるための集計。

- **形**: `maskRuleFieldCounts` は `{"<規則の識別子>": {"<GT 項目名>": 件数}}`。GT 項目名は `fields[].kind` と同じ（`total`・`date`・`merchant`・`item`・`price`・`item_code`・`quantity`・`registration_no`）。`--diagnostics` を付けた実行だけに出し、付けない実行では項目ごと出ない。該当が無いときは `{}`。
- **単位**: 規則の発火記録と同じく「最後に描画したマスク」（採用・停止を問わない）。停止した画像の描画に使ったマスクも数える。
- **数え方**: マスク m を、規則 r と項目 k の組で数えるのは、次の3つが成り立つとき。
  1. r が m の規則の集合に入る。
  2. m の矩形が、種類 k の `box` を持つ GT 項目の箱と重なる。
  3. その箱の範囲のインク画素のうち、m が覆うものが 3 画素以上ある（`minPixels`。インクは v2 の定義どおり、紙の明るさ P、濃さ C、D = min(Δ, ⌊C/2⌋)、輝度が P − D 以下の画素。範囲と被覆は画素の中心と本体どおりの外側への丸めで決める）。
  - 同じマスクが同じ種類の箱を複数覆っても、その種類には 1 回だけ数える。別の種類の箱にも重なれば、それぞれの種類に 1 ずつ数える（日付と品目の両方に重なるマスクは `date` と `item` に 1 ずつ）。
  - 規則が複数入ったマスクは、入っている規則すべてに数える。
  - 数えないもの: `box` の無い項目（文字列で判定する項目）。インクを測れない箱（D < 16、または範囲のインクが 3 画素未満。「検出できない範囲」と同じ）。
- **不変条件**: 各 (規則 r, 項目 k) の件数は、その規則の `maskRuleCounts[r]` 以下。1マスクは (r, k) に高々 1 回しか数えないため。`maskRuleCounts` は規則を含むマスクの数で、`maskRuleFieldCounts` はそのうち項目を覆ったものの内訳。
- **記録の場所**: `KMVisionRedactor.Diagnostics.renderedMasks`（`maskRules` と同じ順の矩形。幾何だけで、文字は入らない）。集計の純粋な部分は `Tools/KMReceiptRedactionEvalKit/EvalRuleFieldOverlap.swift` で、Vision に依存しない。
- **挙動**: 集計は報告を読むだけで、マスクの幾何・処理順・停止理由・出力に影響しない。

### Δ の校正（`--calibrate-ink`）

`km-receipt-redaction-eval IMAGE_DIRECTORY GT.json --calibrate-ink KNOWN.json` は、Δ を 16 から 64 まで 4 刻みで測り、Δ* を機械的に選ぶ（設計 §1.5）。出力は採点レポートとは別の JSON で、ゲートは判定しない。画像は保持せず、範囲ごとの輝度の度数だけを集める。

- `KNOWN.json`: `{"none": [{"file": "...", "index": 0}, ...], "unresolved": [...]}`。`none` は診断で「インクなし」と確定した領域（画像のファイル名と GT の領域番号）、`unresolved` は絞れていない候補で、判定には使わない。`ink` は、A の v1 の漏れのうち `none` と `unresolved` のどちらにも入らないものとして導く。`none` か `unresolved` に、v1 の漏れでない領域を書いたり、存在しない領域を書いたりするとエラーになる。ファイルはリポジトリに入れず、Mac の中だけに置く。
- 出力: `knownSHA256`（読んだ `KNOWN.json` の SHA-256。実行の前に記録する）、`knownCounts`、Δ ごとの `rows`（満たさない `none` の件数と最大の覆い残し、頭打ちで漏れに残る `none`、漏れでない `ink`、`unresolved` のうち漏れの件数）、`selectedDelta`（Δ*。無ければ null）、`stopReason`（`none_unsatisfied_up_to_64` か `ink_not_leaking_at_candidate`）、`blockingRegions`。出すのは件数とファイル名・領域番号だけで、座標や文字列は出さない。
- Δ* は、`none` の全件を満たす最初の Δ。満たす、とは「漏れでない」か「C/2 で頭打ちになっている（Δ を上げても変わらない）」ことを指す。頭打ちで漏れに残る `none` は一覧に出るが、Δ の選択には使わない。
- Δ* の反映は別の PR で `EvalInk.delta` を変える。コメントに、実行したコミット、日付、`knownSHA256` を書く。
- 記録（Δ* = 48）: 実行したコミットは `4efb32a`（main。PR #557 のマージコミット）、実行日は 2026-12-04、`knownSHA256` は `8b3e673589cb4907a71273535d00097d425271d4ba2c9c3f3f8ad4018205e5ef`。決め手は restaurant_0110 の領域 1（Δ=44 では覆い残し 14 画素、Δ=48 で 0）。
- 記録（Δ* = 36）: 実行したコミットは `e5b63073a7bbd94d23b057e1db5e4e5f8c54cf68`、実行日は 2026-12-07、`knownSHA256` は `e7b567148002a9f08dd04c615a4b5b8ffb91341c8d4f7d64e6c35ae6a6c1f529`（KNOWN-v4）、較正 run は `20261207T224644-b18f1e`（`selectedDelta` は 36）。A セットの実測で Δ=36 のときだけ、数字が残っている実インク領域（`restaurant_0125` r0）を漏れとして検出できた。字形のない暗い帯（`restaurant_0125` r1）は指標の盲点として KNOWN-v4 で `none` から `unresolved` へ移した。保持率とマスク面積は Δ によらず同一。
