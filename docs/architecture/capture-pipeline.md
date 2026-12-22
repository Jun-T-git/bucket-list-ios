# 取り込みパイプライン：URL・画像 → やりたいこと候補 — Wishes

`BucketList/Capture/` の9ファイル。共有画像や共有・貼り付けされた URL を、編集可能な「やりたいこと候補」
（`ItemCandidate`）に変える。**推論は端末内で完結**。リンク情報の取得には通信が発生する。メモ、共有文、画像は分類用のサーバーに送信しない
（[設計原則§8](../philosophy/02-設計原則.md)）。URL は `CandidateGenerator.make(...)`、画像は `ScreenshotCapture.make(provider:tags:)` が入口。

## スクリーンショットの共有

写真やスクリーンショットの共有メニューで画像1枚を Wishes に渡す。Web URL が同時に届いた場合はリンクを優先する。
自動分類がオフの場合は画像を解析せず手入力できる。読み取り中でも既存の `ItemForm` で編集でき、編集済みの項目は上書きしない。

1. `ScreenshotCapture` は共有画像を長辺1800pxを目安に縮小する。一時ファイル、UIImage、画像データに対応する。
2. iOS 27以降でXcode 27以降のSDKを使い、Apple Intelligenceの端末内モデルが利用可能なら、[画像入力API](https://developer.apple.com/documentation/foundationmodels/analyzing-images-with-multimodal-prompting)で画像全体を渡す。1回の構造化生成で保存意図（10択）、対象、固有名詞、タイトルを受け取る。対象が空の場合やタイトルに含まれない場合はその回答を使わない。分類ラベルは渡さない。並行してVisionで文字を読み、先に編集できる下書きを作る。モデルが申告した固有名詞とタイトルから検出できた地名・組織名を認識行と照合する。検出漏れの可能性があるので候補として確認を求める。
3. 直接入力を試して失敗・時間切れ・不適切な回答となった場合は、Visionとルールだけで候補を作り、LLMを再実行しない。直接入力が最初から利用できない場合は従来方式を使う。Visionで画像を分類し、必要なら中央も調べる。すでに得た認識行は再利用する。従来方式では文字があれば先頭1200文字と画像分類の手がかりから端末内の汎用モデルで意図を推定する。文字やモデルが使えないときも画像分類や認識行を使って候補を作り、候補がなければ手入力に戻る。
4. 自動生成する画像タイトルは6〜16字を目安に最長20字。最初の認識行は無条件に採用せず、明示された名前、引用、料理名や施設の手がかり、被写体を使う。投稿者名・感想・宣伝・複数行を避け、候補を絞れない場合は空欄にする。手入力は30字まで。
5. [ADR 0007](../decisions/0007-image-wish-intent.md) に沿って、推定した体験が伝わる短い名詞句にする。「別のタイトル候補を選ぶ」から最大6件の候補を切り替えられる。手で選んだ季節・タグは維持する。保存するのは通常のWishで、元画像、認識全文、推測した意図は永続化しない。画像内のリンクも開かない。

## 解析中の「先に保存」

自動分類がオンで、タイトル・優先度・季節・タグが未編集の場合だけ表示する。URL は共有された見出しまたはホスト名、画像は Vision の分類や認識行から作った仮タイトルが出た時点で保存できる。待てば従来どおり解析結果を確認して保存できる。

- 共有拡張は通常の Wish と `pendingCapture` を一緒に書き込んでから、`BGAppRefreshTaskRequest` を送る。拡張が終了しても保存した Wish は残る。iOS が実行時刻を決めるため、予約失敗・中断・バックグラウンドでの低信頼時には次のアクティブ化で再開する。
- 本体の `DeferredCapture` は URL の場合にリンク情報を取得し直す。画像の場合は保存したタイトルだけで分類し、タイトルは変えない。元画像・認識全文をあとから使うことはできない。優先度・メモは維持し、タグなし・季節指定なしの欄だけ補う。
- 解析後はファイル調整の中で元の項目と識別子を再照合し、削除・編集済みの項目には書き込まない。自動分類をオフにした場合と、前景でも確信できない場合は下書きのまま補完を終了する。
- 検証は `DeferredCaptureTests` と、実機で共有からすぐ別アプリに戻る操作、バックグラウンド更新オフでの再開、補完中の編集・削除、機内モードでの保存を確認する。

### モデルの比較

Apple Intelligence が使える macOS 26 と Xcode 26 で `scripts/compare-capture-models.sh` を実行する。
URL のメタデータ6件と画像の認識を模した文字列6件は全て合成データ。ネットワーク取得と画像認識を省き、
同一の指示・生成形式で汎用とタグ専用を各1回比較する。プロセス起動を含む8秒で打ち切り、時間切れを不一致に数える。
タイトル・タグ・季節は補完前の完全一致で集計し、refinedTag は語尾の分類補正だけを適用する。
`WISH_VALIDATION=1 scripts/compare-capture-models.sh --general-only` で追加の合成8例を汎用モデルだけで測れる。両セットとも調整に使用済み。端末や OS により結果は変わる。
`scripts/check-link-wishes.sh` は合成したURL情報8件を使い、ルールによる補完後のタイトル・タグ・リンク・フォームでの採用可否を確認する。調整に使った例の回帰確認であり、公開SNSの情報取得や未知の投稿に対する精度は測れない。

上の比較は画像の意図推定の精度を測るものではない。画像は `ScreenshotCaptureTests` と `ImageWishTests` に加え、以下を実機で確認する。

- 文字のない料理写真と海岸写真を共有し、料理または場所に沿ったタイトルが出ることを確認する。
- 同じ料理に店名を添えた投稿とレシピの投稿を比較し、店と料理の組み合わせ・手作りの違いを確認する。候補変更・手入力・保存を通して本体に反映されることを確認する。
- 画像分類が失敗するシミュレータがあるため、文字認識の成功だけで被写体判定を検証済みにしない。
- macOS 26以降では `scripts/check-image-wishes.sh pizza.jpg ピザ recipe.png 手作りピザ` のように検証用画像と期待タイトルを指定し、画像縮小・分類・文字認識から第一候補までを確認する。機種・モデルで結果が異なるため、実機の共有拡張の確認とは区別する。

## SNS投稿と動画

本体と共有画面の判定は同じ `CandidateGenerator` を使う。店名等の明示情報で決まらず、メモ・抽出済みの場所名がなく、投稿本文または共有文がある場合は、画像の文字認識後と共通の `ImageWish.readSubject` に最大1200文字を渡す。端末内モデルが意図・対象・名物を抽出し、対象と名物は元の文字列にあることを確認する。店と料理の結合は認識可能な料理名で終わる場合に限る。投稿のユーザー名は推論前に取り除く。タイトルを検証できなければモデルを再実行せずルールに戻る。

ルールの確定候補と一致しない抽出結果は確認用の候補として表示する。この場合は従来の低確信度候補と同様に無料取り込み回数を消費しない。先に保存した後の自動更新にはこの確認用の経路を使わない。一般ページ・地図・メモを伴う入力では従来の生成処理を維持する。画像の直接入力と文字のない写真の分類方法は変更しない。

`SharedInput` は複数の共有項目に分かれた URL と本文を集める。明示された Web URL を優先し、なければ共有文内のリンクを使う。画像とファイル URL の組み合わせは画像として扱う。SNSでは共有タイトルや添付の提案名に具体的な手がかりがあれば本文に加える。写真のタイトルに含まれるリンクだけでは通信しない。本体の URL 欄に投稿文ごと貼った場合も、リンクと本文を分ける。

| 共有元 | 取得する情報 |
| --- | --- |
| YouTube・Shorts・youtu.be | 動画IDから公開動画の oEmbed とページ情報を並行取得し、タイトルと説明を使う |
| TikTok | 動画の oEmbed、OGP、公開ページ内で同一投稿IDに一致する説明文。vt・vm・v・/t/ の短縮も展開を試みる |
| Instagram・リール | /p/・/reel/・/reels/ などの公開カードの説明文、本文を含む見出し、共有文。/share/ の直接転送も扱う |
| X・旧Twitter | status URL を使って publish.x.com の oEmbed から投稿部分のテキストのみ抽出。t.co の同一サービス内の直接転送にも対応 |

- 情報取得用の URL はサービス別に投稿IDなどから組み直し、共有時の追跡パラメータを oEmbed に転送しない。Wish のリンクは元の URL を維持する。公開投稿のメタデータ取得は Cookie・認証情報・キャッシュなし。動画・音声・字幕の解析は行わない。
- [ADR 0009](../decisions/0009-shop-visit.md)に従い、Instagram、TikTok、Xの投稿と画像の認識文から、絵文字や空白を含む店名欄と住所・営業時間・アクセス欄を検出する。店名欄や位置ピンで一店に絞れ、所在地や交通案内・営業情報・来店客の体験の手がかりがそろうときは「店名に行く」を優先する。来店の根拠が足りない場合や20字を超える場合は店名だけにする。「相性が抜群」などの感想を候補から除く。
- 投稿文の途中の位置ピン、引用された支店名、アカウント行の直前にある支店名を確認する。施設が一つなら交通案内の駅名や宣伝文句より優先し、引用された名物が一つで全体が20字以内なら店名と合わせる。複数の場所を検出したら一つに決め打ちしない。
- SNSでは確信度が低くても、原文から確認できた短い候補を共有画面に示して編集を促す。候補がなければ同時に添付されたプレビュー画像を端末内で読み取る。本文を取得できない状態と、タイトルを選べない状態を区別する。
- 共有文が「店名：」「📍」などの1行だけの場合は端末内で候補を作る。複数あれば先頭を無条件で選ばない。投稿者名だけの表示やサービス名を除き、モデルの候補は大文字小文字・文字幅・記号の差を吸収して原文と照合する。情報不足時は手入力やスクリーンショット共有を案内する。
- 仕様変更や公開制限で取れない場合がある。取得先の確認には [TikTokの埋め込み仕様](https://developers.tiktok.com/docs/en/embed-videos) と [oEmbedプロバイダー一覧](https://oembed.com/providers.json) を参照（2026-12-21確認）。
- 回帰検証は `SharedInputTests`、`SocialMetadataTests`、`ScreenshotCaptureTests`。公開URLの疎通確認では上記6形式を各1件以上使い、取得の成否とタイトルの正しさを分けて判定する。投稿の生データをログに残さない。共有拡張は PNG ファイルと UIImage をそれぞれ iOS の共有シートに渡し、保存後に本体一覧へ反映されることも確かめる。

## URL のパイプライン

```
URL
 └─ 1. 正規化 + 安全性  URLSafety.normalized / isSafe   （URLMetadata.swift）
 └─ 2. モデル暖機        OnDeviceModel.prewarm()          （fetch と並行させ待ち時間を隠す）
 └─ 3. メタデータ取得    MetadataFetcher.fetch → LinkMetadata（URLMetadata.swift）
 └─ 4. 一次：オンデバイスLLM  OnDeviceModel.generate       （OnDeviceModel.swift）
        └─ 失敗/非対応なら
 └─ 5. フォールバック：ルールベース  RuleBasedCandidate.make（RuleBasedCandidate.swift）
 └─ 6. 組み立て          ItemCandidate（＋ TagValidator）  （ItemCandidate.swift）
```

### 1. 正規化 + 安全性（`URLMetadata.swift`）
`URLSafety.normalized` / `isSafe`：ベストエフォートの SSRF ガード（http(s) のみ、localhost/`.local`/
プライベートIP帯・IPv6ローカル/mapped IPv4・曖昧なIPv4表記を弾く）。ホスト名の末尾ドットも検査する。
DNS解決先の検証とDNS rebinding対策は対象外であり、公開ホスト名が私設アドレスへ解決される場合は防げない。
不正なら `ItemCandidate.fallback`。

### 2. モデル暖機
`OnDeviceModel.prewarm()` を fetch と並行で走らせ、推論コストを取得待ちに重ねる。

### 3. メタデータ取得（`URLMetadata.swift`）
`MetadataFetcher.fetch`：
- `SourceType.detect` … googleMaps / instagram / tiktok / x / youtube / web を判別。
- 通常のページは `URLSessionDataDelegate` によるHTML/OGP取得で処理。各redirect先を安全性検査し、最大5回。
- 通常のHTMLは最大256 KiB。Rangeが無視されてもdelegateで上限に達した時点、または `</head>` で通信を取消す。
- 通常のリクエスト全体の期限は6秒（redirect・継続受信も含む）。呼出元のTask取消も通信を直ちに停止する。
- SNSの公開投稿は同じ受信処理でHTMLとoEmbedを並行取得する。oEmbedの期限は4秒で転送禁止。HTMLは5秒で、同じ投稿を指すHTTPSの転送だけ2回まで許可。oEmbedは64 KiB、TikTokのHTMLは1 MiB、それ以外のHTMLは256 KiBを上限とする。
- HTTP失敗・非HTML・取得失敗・期限超過は、元URLや安全に確定した最終URL・Maps場所名を残し、候補生成を継続。
- `LinkPresentation` の独立取得は使わない（redirect/受信上限を同じポリシーで制御できないため）。
- OGP/HTML titleからYouTube等のタイトルも取得し、canonicalは最終URL基準で解決・安全性検査する。
- HTMLでタイトルを返さないページ等ではLinkPresentationより取得情報が減る可能性がある。2026-11-10の公開URL単回比較でもYouTube/Mapsのタイトル減を確認（MapsのURL由来地名は保持）。サイト全体の取得率は未測定であり、共有テキスト・メモと既存候補生成・手入力で補う。
- Google Maps は `GoogleMapsURL.placeName` で URL から地名を抽出。
- 返すのは `LinkMetadata`。**ページ本文は決してモデルに渡さない**（この事実だけを渡す）。

### 4. 一次：オンデバイス LLM（`OnDeviceModel.swift`）
- ゲート：`#if canImport(FoundationModels)` ＋ `iOS 26.0` ＋
  `SystemLanguageModel.default.availability == .available`。
- 8秒タイムアウト（`withTaskGroup` レース）。
- `GenerationSchema` でタイトル（名詞句）、保存意図、対象、固有名詞、既存タグ1件または分類なし、季節1件またはいつでも、確信度と要確認フラグに制限する。貪欲サンプリング、応答上限160トークン。
- `WishDecision` で画像と同じ10択と指示、対象とタイトルの整合性チェックを共有する。URLでは対象と固有名詞を原文と照合し、原文にない組み合わせは「手作り＋料理名」「店名の名物」などの根拠が揃うものに限定する。
- タグの説明は先頭の文を最大80文字まで使用。旅行・分類なしの場合はタイトル末尾の施設名や商品種別で補正し、分類なしなら既存のキーワード分類を使う。利用者はフォームで複数選択できる。
- 失敗時は `nil` を返して 5. へ。すべて端末内。

### 5. フォールバック：ルールベース（`RuleBasedCandidate.swift`）
`RuleBasedCandidate.make`：決定論的なキーワード/ドメイン分類器。
- 明示された店名と料理名、レシピなどの手がかりを媒体より優先する。YouTube Shortsの「ピザの作り方」も「手作りピザ」を提案する。
- 固有名を `bestName`→`primaryName` で抽出（「店舗概要/アクセス」等の見出しラベルを剥がし、
  組織名/ヘッドラインを避け、「X on Instagram」の投稿者名採用を回避 = [設計原則§7](../philosophy/02-設計原則.md)）。
- 厳選ドメインリスト（`outingDomains`・買い物系）。confidence とタグを算出。
- **常に使える結果を返す**（LLM が無くても取り込みが成立する）。

### 6. 組み立て（`ItemCandidate.swift`）
両経路とも `ItemCandidate` を生成：`title, tags, seasons, priority, confidence,
needsUserConfirmation, readable, sourceURL, canonical`。
- `shouldConfirm` = needsConfirm または confidence < 0.5。
- `TagValidator.validate` … 実在タグキーのみ・重複除去・**最大3件**に丸める。
- タイトルは `CandidateGenerator` で **30字ハードキャップ**。

## どこで消費されるか

共有フォーム `ItemForm`（[設計原則§5](../philosophy/02-設計原則.md)）の URL フィールドを起点に、
ほぼ同一の2つの状態機械が駆動：

- **アプリ内**（`AddEditSheet.onUrlSettled`）：結果を**プレビューカード**で見せ、ユーザーが「反映」で採用
  （`applyPreview`）。
- **共有拡張**（`ShareComposeView`）：確信度が高い読み取りを**未編集フィールドにだけ自動採用**（`applyAI`）。

いずれも 600ms デバウンス、URL がまだ現在のものである時のみ結果を受理、成功時に無料取り込みを1回消費
（`Storage.consumeFreeCapture()`。v1.0 は無効 = [ADR 0005](../decisions/0005-v1無料とPro無効フラグ.md)）。

両経路とも結果の分岐点で `Analytics.captureResult(outcome, source:)`（`outcome` = ok / low_confidence / failed / invalid、
`source` = app / share）を1回記録し、アプリ内の「反映」で `capture_apply` を記録する。URL・タイトル等の内容は送らない
（[analytics.md](analytics.md)）。先に保存した場合は保存後の解析内容を計測しない。

## 変更時の必須チェック（[設計原則](../philosophy/02-設計原則.md)）
- [ADR 0008](../decisions/0008-shared-wish-intent.md) に沿ってURLと画像でWishやWantを推定する。店舗訪問の例外を除き短い名詞句で、推測を本人の言葉として断定しない。
- 画像・認識結果・ユーザーテキストを外部の分類サービスに送信しない。
- LLM が使えない端末（多くのシミュレータ含む）でも、ルールベースで必ず候補が出ること。


## 画像入力方式の比較

- Macでは `scripts/check-image-wishes.sh --compare pizza.jpg ピザ recipe.png 手作りピザ` のように指定する。両方式に縮小済みの同じ画像を各3回渡し、順番を入れ替える。直接入力から従来方式への再試行を止め、候補なしも不一致に含める。直接入力を利用できない場合は従来方式だけを測定して終了コード3を返す。
- 第一候補の完全一致数、候補なしの数、解析完了の中央値と90パーセンタイル、最初の候補が出るまでの中央値（OCRの下書きも含む）をミリ秒単位の時間とともに報告する。画像受信、縮小、UI描画は含まない。完全一致では同義の表現も不一致になる。
- iOS 27の対応端末では `ImageWishTests.compareOnDeviceImageRoutes` がイベント・店舗・レシピの合成文字画像を各3回比較する。各回の時間・完全一致・候補なしをログで確認する。モデルが利用できない場合はスキップする。写真の評価と共有拡張の実機確認は別途必要。
