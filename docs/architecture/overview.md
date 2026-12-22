# アーキテクチャ概観 — Wishes

対象：iOS 17.0+ / SwiftUI / Swift 5.0 / Xcode 26。外部依存は SPM の `firebase-ios-sdk`（`FirebaseAnalytics`、本体ターゲットのみ）だけ。
3ターゲット構成：本体アプリ（`BucketList`）＋共有拡張（`ShareExtension`）＋ホームウィジェット（`WidgetExtension`）。
拡張2種はどちらも本体に Embed される app-extension。全 UI 日本語。約10k行。

> 前提知識：[コアコンセプト](../philosophy/01-コアコンセプト.md)（何のためか）、
> [設計原則](../philosophy/02-設計原則.md)（守るべき核）。データモデルの詳細は
> [data-model.md](data-model.md)、URL・画像取り込みは [capture-pipeline.md](capture-pipeline.md)。

## 全体像：単一の観測可能ストア（per-screen MVVM ではない）

真実の源はただ一つ、`AppStore: ObservableObject`（`BucketList/Models.swift`）。
items / customTags / filters / sort / tweaks と、シート・トースト・選択などの一時状態まで、
すべてここに集約する。ルートで一度だけ生成し、各画面は `@EnvironmentObject` で読む。

- エントリ：`BucketListApp.swift` が `AppStore()` と `ProStore()` を `@StateObject` で生成し `ContentView` に注入。
- 起動/復帰：`scenePhase == .active` で `store.reload()` ＋通知再同期。
  → **共有拡張がバックグラウンドで書いた項目が、再起動なしで前面復帰時に反映される**核心。
- 画面：各 View は素の SwiftUI struct。一時 UI 状態はローカル `@State`、共有データはストア経由。
  `ContentView` がタブ切替（`store.selectedTab`）・FAB・下部バー・追加/詳細/編集シートを保持。
  レポートの振り返り一覧は `ReportView` の標準 List シート。選択時は一覧を閉じてからルートの既存詳細へ渡し、編集・取消・削除・undo を共有する。
  グラフは全履歴の累積を保ち、期間選択で該当年へスクロールする。期間統計・振り返り一覧は選択期間へ絞り、先頭の今年サマリー・今年の目標・これからの季節は固定。
  一覧は `AchievementHistory.items` が既存の `done` / `doneAt` を読み取り専用で投影する。古い補完年月の由来は識別できないため、その制約を一覧で案内し、保存値を移行/再計算しない。
  季節カードの候補も同じ詳細へ進む。追加導線は共通 `AddEditSheet` を使い、自動登録・達成を行わない。
  `TabView` は使わず `switch store.selectedTab` ＋ `CustomTabBar`。
- 由来：もとは React プロトタイプの移植（`Models.swift` のコメントに `App()` / `shared.jsx` 対応の記述）。

## 永続化：3層、すべて JSON（SwiftData / Core Data は不使用）

1. **正典＝ App Group コンテナ内の単一 JSON ファイル**（`NSFileCoordinator` 経由）。
   `SharedStore`（`Models.swift`）が `store.json`（＋ `store.bak.json` 1世代バックアップ）を読み書き。
   `StoreDocument` が items＋customTags をひとまとまりで原子的に保存。
   - 本体と共有拡張は、協調書込の内側で最新の文書を読み、編集・追加・削除の差分を適用する（`SharedStore.updateDocument`、`.forMerging`）。本体の編集対象が変更済み、または削除済みの場合は保存を拒否する。
   - 追加時の ID は最新文書と過去の最大 ID を基に採番し、削除した ID は再利用せず、タグ削除は最新の項目から参照を同じ書込で除く。過去の最大 ID は省略可能な項目で、旧形式とバックアップ復元に対応する。
2. **UserDefaults（App Group suite）** … 小さめの副次データ：tweaks / view prefs / オンボーディング済フラグ /
   Pro エンタイトルメントのミラー / 旧 item blob（`Storage`。`suiteName: appGroupID`）。
3. **旧データ（App Group 導入前）** … 初回起動で前方移行：`Storage.migrateFromStandardIfNeeded()` →
   `SharedStore.migrateLegacyIfNeeded()`。いずれも `AppStore.init()` の最初の読み込み前に実行。

### データを壊さない設計（[設計原則§9](../philosophy/02-設計原則.md) の実体）
- `StoreLoad` は `.absent` / `.loaded` / `.unreadable` の3値 → 読めない時に**空で上書きしない**
  （UI は `storageUnreadable` でアラート表示）。
- `LossyArray` / `LossyDocument` は要素ごとにデコード → 1件破損はその1件だけ失う。
  既知のキーが省略された旧形式を許容し、配列以外（null を含む）や items の全件デコード失敗は `.unreadable` とする。
  主ファイルが読めない間は保存を拒否し、正常なバックアップがあれば主ファイルの書込調整内で再確認して復元する。
- `BucketItem` は手書きの寛容な `Codable` → 新フィールドは既定値フォールバック。

## アプリ ↔ 拡張の共有

3ターゲットとも `com.apple.security.application-groups = group.teratech.BucketList` を
`.entitlements` に宣言（`BucketList/BucketList.entitlements`・`ShareExtension/ShareExtension.entitlements`・
`WidgetExtension/WidgetExtension.entitlements`）。
拡張は **`AppStore` を持たず StoreKit も動かせない** → `SharedStore` / `Storage` を直接読み書きする。
`ShareComposeView.save()` は `SharedStore.updateDocument` 内で最新ドキュメントから次の未使用IDを採番し `via: "共有"` で挿入。
ウィジェット（`WidgetExtension`）は `SharedStore.snapshot()` から **読み取り専用** で items を取り、`TimingEngine.suggestion(items:)`
で本体ホームバナーと同一のタイミング提案を出す（ホーム画面 Small/Medium ＋ ロック画面 accessoryRectangular/accessoryInline）。
各面は表示中の wish へ `wishes://item/<id>`（`WishLink`）でディープリンクし、タップで本体 `ContentView.onOpenURL` が該当 wish の
詳細を開く（Small/accessory は `widgetURL`、Medium は行ごとに `Link`）。
アイテム変更後は `WidgetCenter.reloadAllTimelines()` でタイムラインを更新（本体 `AppStore.persistDocument` の保存成功時と、
共有 `ShareViewController.complete()` の完了時）→ ウィジェットがリストに遅れない。
App Group ID はコード内 `static let appGroupID = "group.teratech.BucketList"`（`Models.swift`）。

## 状態変更の作法

- 一時 UI 状態 = ローカル `@State`。共有データ = `@EnvironmentObject var store` / `pro`。
- ストアの変更メソッドは協調書込の内側で変更を一度保存し、保存できた状態を本体に反映する。
- undo は変更メソッドに内蔵（`pendingUndo` バッファ＋アクション付きトースト。`remove` / `removeMany`）。

## 計測（利用状況アナリティクス）

入口は `BucketList/Analytics.swift` の `Analytics.track(.itemDone, …)` だけ（詳細・イベント語彙 → [analytics.md](analytics.md)）。
発火点は主に `AppStore` の変更メソッド（達成/削除/一括/undo/設定）と `didSet`（タブ＝`screen_view`、filters/sort）、
画面側は追加保存・取込結果・提案タップ・リンク開封・ウィジェット/通知タップ。
Firebase をリンクするのは本体だけ（`ANALYTICS_FIREBASE`）。拡張は App Group の UserDefaults キューに積み、
本体が `scenePhase == .active` の `Analytics.appDidBecomeActive` で送る。ユーザーの内容（タイトル/URL 等）は送らない。
設定「利用状況の送信」（`Tweaks.analyticsEnabled`）で OFF にできる。DEBUG は送らない。

## 画面と主なファイル

| ファイル | 役割 |
|---------|------|
| `BucketListApp.swift` | @main。起動時に `pro.start()`／通知同期、復帰時に `reload()`＋計測。`AppDelegate`（Firebase 起動・通知タップ受信） |
| `Analytics.swift` | 利用状況計測の唯一の入口＋`Engagement`（連続日数）＋拡張→本体のイベントキュー（[analytics.md](analytics.md)） |
| `ContentView.swift` | ルート。タブ切替・FAB・`CustomTabBar`・全シート・一括編集シート |
| `HomeView.swift` | リストタブ（`InlineSuggestionBanner`＝タイミング提案、`CountStrip`、スワイプ行、空状態） |
| `AddEditSheet.swift` | 追加/編集（共有 `ItemForm`。URL入力でプレビュー→「反映」で採用） |
| `DetailSheet.swift` | 詳細（過去の自分メモ） |
| `FilterSheet.swift` | `ViewOptionsSheet`＝並び替え＋3軸フィルタ統合（軸横断のチップ別カウント） |
| `Memory.swift` | 達成記録の写真・動画をPhotoKitで参照。原本の複製・削除は行わない。限定アクセスでは選んだ項目への許可が必要。 |
| `Recap.swift` / `RecapMovie.swift` | レポート表示時に「おまかせ」を端末で自動生成。全期間または指定した開始月から終了月まで（両端を含む）の達成件数を集計してから、動画に載せるWishを選ぶ。動画の最後には期間中に叶えたWishの総数だけを表示。設定で非表示にできる。収録件数はアプリ内で確認する。「写真・動画のみ」と「自分で選ぶ」は最大20件。1080×1920の完成動画を端末内で一時再利用。 |
| `ReportView.swift` | レポート（実績チャート・ペース・季節プラン） |
| `SettingsView.swift` | 設定（通知/AI/タグ管理/データ、法務画面） |
| `Models.swift` | モデル＋`AppStore`＋業務ロジック（分類/通知/提案/永続化）。約1800行の中心。タイミング提案は純関数 `TimingEngine`（`[BucketItem]` 入力）に抽出し本体とウィジェットで共有 |
| `Theme.swift` | デザイントークン（色/フォント/影/`glass`/`Haptics`） |
| `Components.swift` | アプリ内再利用ビュー（チップ/ピル/トースト/選択○ 等） |
| `ItemForm.swift` | **アプリと拡張が共有する**追加フォーム（＋`FlowLayout`/`SectionLabel`） |
| `Capture/` | URL・画像→候補パイプライン（[詳細](capture-pipeline.md)） |
| `ProStore.swift` / `PaywallView.swift` | StoreKit2 の Pro（v1.0 は無効。[ADR 0005](../decisions/0005-v1無料とPro無効フラグ.md)） |
| `WidgetExtension/` | ホーム/ロック画面ウィジェット（`WishesWidget`/`WishesProvider`/`WishesWidgetView`）。`SharedStore.snapshot()`＋`TimingEngine` で提案表示。表示中の wish へ `WishLink` でディープリンク |

## 新しい画面/機能を足すときの定石

1. `NewView.swift` を作り `struct NewView: View`（`@EnvironmentObject var store`）。
2. タブなら：`AppStore.Tab` にケース追加 → `ContentView` の `switch` → `CustomTabBar` の `tabButton`。
3. モーダルなら：`ContentView` にローカル `@State` ＋ `.sheet`、ヘッダは `ScreenHeader`/`SheetHeader`。
4. UI は **Theme トークン ＋ Components プリミティブ ＋ `FlowLayout`/チップ語彙** で組む（[設計原則](../philosophy/02-設計原則.md)）。
5. 追加フォームが要るなら **`ItemForm` を再利用**（新規フォームを作らない。[設計原則§5](../philosophy/02-設計原則.md)）。
6. 使われ方を知りたい操作には `Analytics.track(...)` を1行（語彙は `Analytics.Event`。内容文字列は送らない。[analytics.md](analytics.md)）。


### 達成記録とムービーの入口

- 詳細で達成前に写真1枚または動画1本を任意選択。選択中の参照は画面内だけに置き、達成確定時に年月・任意の日と同じ更新で保存する。閉じると未確定の変更を破棄。参照の解除は原本を消さない。未達成時の選択・変更・解除は達成ボタンの上に固定し、選択素材は縦横比を保って全体を表示する。スワイプ時は従来どおり達成後の通知から追加できる。
- 達成済みのリストとレポートの履歴は端末内のサムネイルを表示。元の写真の取得が必要な場合は詳細で確認する。レポートのムービーは再生と編集を横一列に配置。選択内容から重複を除いた最大3枚を表示し、写真がなければチェック入りのカードを使う。
- 12月15〜31日に今年の達成がある場合、リスト上部の季節提案を年内のムービーに差し替える。提案の無効化・閉じる操作・絞り込みを尊重。タップ時にその年の1〜12月を対象として自動選出と再生を開始する。レポート側の編集とは独立した一時プレビュー。

### 振り返りのスタイル

アルバム（初期選択）、スクラップブック、カレンダー、タイムライン、ギャラリーの順で表示する。アルバムとタイムラインは Core Image で合成し、最後の日付の下に起動画面と共通のロゴ（黄色のマーカー・緑のチェック・黄とオレンジのきらめき）を描く。ほかの3種類は `RecapPages` が動画のフレームに直接描画する。スクラップブックは集合写真の上のWishesの横、カレンダーは対象期間を丸で囲んだ下に同じロゴを描く。アルバムとタイムラインの表紙・末尾には最大3件、カレンダーには最大4件を並べる。ギャラリーは最大20件まで同じ一画面に配置し、各コマを拡大して元の位置へ戻す。最後に5件以下は見出しの上、6件以上は横に同じロゴを描く。スクラップブックは最大5枚ずつ台紙に貼り付け、最後に全件を並べる。カレンダーは曜日と日付を月ごとに並べ、詳細で明示した日のみ丸を付ける。既出の指定日には点を残す。月替わりと同月内の遷移は前の最終フレームを保持する。同月は写真を横に切り替え、同日なら丸を維持する。アルバム・スクラップブック・ギャラリーは共通の年月表示設定（初期オフ）を持ち、オフでは表紙・本編・末尾と見本から年月を省く。カレンダーとタイムラインは常に年月を表示。詳細の「日を指定」で選んだ年月日だけを任意フィールド `confirmedDay` に保持し、復元時は現地の正午で扱う。従来の記録、通常のチェック、一括記録から日は推定しない。同じ月の一括更新では指定済みの日を維持し、月変更または「年月だけにする」で解除する。

### 振り返りの編集と共有

- 「おまかせ」は期間とWish名の表示条件に合う候補を対象に、優先度・保存から達成までの長さ・時期・タグ・写真のお気に入り・動画の偏りを考慮して最大20件を選び、時系列で再生する。11件目以降は残りの候補の評価が低ければ追加しない。一括チェックを考慮して月ごとの件数上限は設けず、時期の分散は月単位で評価する。素材があるときは文字だけのカードは最大2件。選択を変えれば「自分で選ぶ」に移る。
- `RecapSelection` は紐づいた素材のメタデータを読み、最大64件の端末内サムネイルを同時4件まで、取得待ち合計2秒を目安に比較する。明暗・輪郭・中央の細部を評価し、同じ素材や配色の近い構図を避ける。比較値は保存せず、候補が同じ間は編集で曲・スタイルを変えても選出を維持する。選出のための追加権限やクラウド取得はない。書き出しは別途必要な素材を取得する。
- `RecapDraft` は起動中の編集状態を保持する。再起動後は自動選出の前に直近の完成動画を探す。レポートと年末の入口は別々に扱い、年末は今年の対象期間が一致する場合だけ復元する。「自分で選ぶ」への初回切替は直前の選択を引き継ぐ。Wish名を隠す場合は素材なしの記録を抽出前に除外し、参照先が消えた場合もタイトルに戻さない。
- 見本は端末内で描く。ギャラリーは全件（最大20件）、スクラップブックは先頭の最大5件、カレンダーは最初の達成日、アルバムとタイムラインは写真のある1件を優先する。編集画面の見本用にはiCloudのダウンロードを始めない。書き出し中の写真・動画の取得はリクエストごとに最大60秒。キャンセル時は未完了のPhotoKitリクエストを止める。
- 選曲だけの変更では無音映像をハードリンクで引き継ぎ、再エンコードせず音楽を付け直す。写真への保存は追加権限を確認し、プレビューと同じファイルを使う。共有先はiOSの共有シートで選ぶ。再生・共有用のリンクは一時フォルダ `WishesRecaps` に置き、結果の破棄時に消す。異常終了で残ったものは次回の初回生成・再利用時に掃除する。
- 編集は「思い出」（期間・ピックアップ）、「デザイン」（スタイル・表紙・表示情報）、「音楽」（選択・試聴）の3つに分ける。試聴ボタンは選曲を変更せず、タブ変更時には試聴を止める。再生は各タブの下に固定。
- 表紙のタイトルはスタイル別に起動中の編集状態で保持。20文字以内で、空欄は既定に戻す。変更時もスタイル一覧用の写真は再取得しない。
- `RecapCache` は完成した映像と直近の音楽付き版に限り、一時フォルダ `WishesRecapCache` にハードリンクを保持。最大3本・計160 MiB。起動時と利用時に作成から24時間経過したものを削除する。再生しても期限は延ばさない。OSによる削除・不足・ファイルサイズ不一致は再生成。素材の取得失敗や低解像度代替はキャッシュしない。元の写真・動画やWish名を索引に保存しない。直近の選択ID・期間・選曲・表示設定・適用した表紙タイトルは同じ一時領域にファイル保護付きで保持する。入力が変わったときは古い動画を使わず、手動選択は残った項目に限定して再生成する。
- キーはビルド、スタイル、表紙、年月・件数の表示、選択内容・順序、素材の参照先と更新情報等から作る。再利用時はPhotoKitで対象を再取得し、アクセス不可なら使わない。音楽のみ変えた場合は無音映像に新しい曲を付ける。

### 振り返りの音楽

`Recap.Song` に「アコースティック」(`Stroll.m4a`、初期選択)、「ミドルバラード」(`Sunlit.m4a`)、「ギターバンド」(`Together.m4a`) と無音を定義。音楽が付いている場合は「共有」で「音楽付き」「音楽なし」を選択し、再生成せずに該当するMP4を渡す。無音設定時は選択を省略し、直接共有シートを開く。共有時の選択はプレビューや写真への保存には反映しない。選択時に試聴でき、再生ボタン・画面遷移・バックグラウンド移行で停止する。音源はすべてオリジナルのインストゥルメンタルで、完成ミックスのみを同梱する。

全モードで最大20件・最長30秒。表紙とエンドカードは各2.5秒。10件までは1件2.5秒、11件からは本編25秒を24fpsで配分し、文字と動画を少し長く見せる。各曲の末尾2.5秒はエンドカード専用の終止フレーズで、短い動画では本編を必要な長さだけ使い、このフレーズに接続する。曲や尺を変える場合は `RecapMovie.addMusic` と `RecapTests.originalScoresCoverLongestFilm` を合わせて確認する。
