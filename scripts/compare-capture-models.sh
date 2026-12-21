#!/bin/bash
# Apple Intelligence 有効の macOS 26 + Xcode 26 で実行。合成入力のみ、リンク取得なし。
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sourceFile=BucketList/Capture/OnDeviceModel.swift
# 本体と同じ既定タグ、生成スキーマ、指示、URLプロンプトを利用。
{
echo 'import Foundation
import FoundationModels'
sed -n '/^struct TagDef:/,/^}/p; /^enum Tags {/,/^}/p' BucketList/Models.swift
sed -n '/^enum SourceType:/,/^}/p; /^struct LinkMetadata:/,/^}/p' BucketList/Capture/URLMetadata.swift
sed -n '/^@Generable/,/^}/p' "$sourceFile"
sed -n '/^struct WishDecision {/,/^    let subject: String/{ /^    let subject: String/!p; }' BucketList/Capture/ImageWish.swift
echo '}'
echo 'enum Benchmark {'
sed -n '/^    static func refinedTag(/,/^}/p' "$sourceFile" | sed 's/private static/static/g'
cat <<'SWIFT'
struct Sample {
    let input: String
    let title, tag, season: String
    init(_ input: String, _ title: String, _ tag: String, _ season: String = "いつでも") {
        self.input = input
        self.title = title
        self.tag = tag
        self.season = season
    }
}
func link(_ title: String, _ caption: String = "") -> String {
    let url = URL(string: caption.isEmpty ? "https://example.org/" : "https://instagram.com/p/example/")!
    let metadata = LinkMetadata(resolvedURL: url, sourceType: .detect(from: url), title: title)
    return Benchmark.prompt(metadata: metadata, memo: "", sharedText: caption)
}
let development = [
    Sample(link("アクセス｜森の喫茶室"), "森の喫茶室", "飲食"),
    Sample(link("旅の記録", "秋だけの絶景！月見峡の紅葉 #旅"), "月見峡の紅葉", "旅行", "秋"),
    Sample(link("【公式】星浜花火大会｜日程・会場"), "星浜花火大会", "レジャー", "夏"),
    Sample(link("今日のおやつ", "中目黒で見つけた喫茶ひばり。固めプリンが絶品でした！"), "喫茶ひばり", "飲食"),
    Sample(link("【送料無料】Kumo X2 ワイヤレスイヤホン | 通販"), "Kumo X2 ワイヤレスイヤホン", "お買い物"),
    Sample(link("【公式】白鳥湖スキー場 | リフト料金"), "白鳥湖スキー場", "レジャー", "冬"),
    Sample("9:41\nフォロー中\n東京カフェ巡り\n珈琲スタンド青空\n自家焙煎のカフェ\nいいね！", "珈琲スタンド青空", "飲食"),
    Sample("投稿\n旅ノート\n渓谷の宿 水月荘\n温泉旅館\n予約する", "渓谷の宿 水月荘", "旅行"),
    Sample("19:03\nおすすめ\n港町イルミネーション\n12月限定\n保存", "港町イルミネーション", "レジャー", "冬"),
    Sample("カート\n星空カメラ Z5\nミラーレス一眼\n送料無料\n購入する", "星空カメラ Z5", "お買い物"),
    Sample("イベント情報\n桜川さくら祭り\n満開の桜を楽しもう\n4/1〜4/7", "桜川さくら祭り", "レジャー", "春"),
    Sample("リール\n大阪グルメ\n大阪駅の近くにある麺屋こだまの醤油ラーメンが最高！\nシェア", "麺屋こだま", "飲食"),
]
let validation = [
    Sample(link("夕凪水族館｜開館時間・料金"), "夕凪水族館", "レジャー"),
    Sample(link("写真日記", "春の桜なら月岡公園の桜まつりがおすすめ。"), "月岡公園の桜まつり", "レジャー", "春"),
    Sample(link("【公式】ホテル朝霧｜宿泊プラン"), "ホテル朝霧", "旅行"),
    Sample(link("おすすめ家電", "愛用の小型カメラ Lumo 3 を紹介！"), "Lumo 3", "お買い物"),
    Sample("福岡ランチまとめ\\n洋食堂かもめ\\n特製ハンバーグ", "洋食堂かもめ", "飲食"),
    Sample("予約受付中\\n雪山スノーパーク\\n初心者向けスキー教室", "雪山スノーパーク", "レジャー", "冬"),
    Sample("旅のしおり\\n海辺の宿 波音\\n露天風呂付き客室", "海辺の宿 波音", "旅行"),
    Sample("イベント\\n夕涼み花火祭\\n最寄り駅から徒歩10分", "夕涼み花火祭", "レジャー", "夏"),
]
let samples = ProcessInfo.processInfo.environment["WISH_VALIDATION"] == "1" ? validation : development
let models: [(String, SystemLanguageModel)] = [("general", .default), ("tagging", .init(useCase: .contentTagging))]
for (name, model) in models {
    guard model.availability == .available else { fatalError("\(name): \(model.availability)") }
}
if CommandLine.arguments.count == 1 {
    print(samples.count)
    exit(0)
}
for (i, sample) in samples.enumerated() {
    let isLink = sample.input.hasPrefix("URL種別:")
    let prompt = isLink ? sample.input : Benchmark.screenshotPrompt(sample.input)
    for (name, model) in models {
        guard CommandLine.arguments[1] == String(i), CommandLine.arguments[2] == name else { continue }
        let start = Date()
        do {
            let g = try await Benchmark.response(model: model, prompt: prompt, tags: Tags.defaults)
            let title = g.title.trimmingCharacters(in: .whitespacesAndNewlines)
            print(i, name, Int(Date().timeIntervalSince(start)*1000), title == sample.title ? 1 : 0, g.tag == sample.tag ? 1 : 0, g.season == sample.season ? 1 : 0, Benchmark.refinedTag(g.tag, title: title) == sample.tag ? 1 : 0, title, g.tag, g.season)
        } catch { print(i, name, Int(Date().timeIntervalSince(start)*1000), 0, 0, 0, 0, "ERROR", error) }
        fflush(stdout)
    }
}
SWIFT
} > "$tmp/benchmark.swift"
xcrun swiftc "$tmp/benchmark.swift" -o "$tmp/benchmark"
python3 - "$tmp/benchmark" "$@" <<'PYTHON'
import subprocess
import sys

# アプリの8秒を目安に、起動時間を含めて毎回別プロセスで打ち切る。
# 生の出力を期待値と完全一致で採点。候補の検証・補完・OCR自体の評価は含まない。
binary = sys.argv[1]
count = int(subprocess.check_output([binary]))
scores = {"general": []} if sys.argv[2:] == ["--general-only"] else {"general": [], "tagging": []}
print("case model ms title tag season refinedTag output", flush=True)
for i in range(count):
    for name in list(scores) if i % 2 == 0 else reversed(scores):
        try:
            row = subprocess.check_output([binary, str(i), name], timeout=8, text=True).strip()
        except subprocess.TimeoutExpired:
            row = f"{i} {name} 8000 0 0 0 0 TIMEOUT"
        print(row, flush=True)
        scores[name].append([int(score) for score in row.split()[3:7]])
for name, rows in scores.items():
    print(name, "title/tag/season/refinedTag", [sum(axis) for axis in zip(*rows)], "out of", count)
PYTHON
