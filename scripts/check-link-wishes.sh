#!/bin/bash
# 合成メタデータからフォームに渡す候補までを確認。ネットワーク取得なし。
cd "$(dirname "$0")/.." || exit 1
set -eu
src="$PWD/BucketList"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
    echo 'import Foundation
import ImageIO
import FoundationModels
enum Priority { case top, maybe, someday }
enum Season: Hashable { case spring, summer, fall, winter }
enum SeasonTag: Hashable { case season(Season), any }'
    sed -n '/^struct TagDef:/,/^}/p; /^enum Tags {/,/^}/p; /^enum Classifier {/,/^}/p' "$src/Models.swift"
cat <<'SWIFT'
@main struct LinkCheck {
    @MainActor static func main() async {
        let samples: [(SourceType, String, String, String, String)] = [
            (.youtube, "ピザの作り方", "", "手作りピザ", "food"),
            (.instagram, "", "店名：石窯工房\nピザ", "石窯工房のピザ", "food"),
            (.web, "夕凪水族館｜開館時間・料金", "", "夕凪水族館", "leisure"),
            (.web, "【公式】ホテル朝霧｜宿泊プラン", "", "ホテル朝霧", "travel"),
            (.tiktok, "", "店名：喫茶ひばり\n自家製プリン", "喫茶ひばりの自家製プリン", "food"),
            (.x, "", "ピザのレシピ\n材料一覧", "手作りピザ", "food"),
            (.youtube, "星浜花火大会｜日程・会場", "", "星浜花火大会", "leisure"),
            (.web, "【送料無料】Kumo X2 ワイヤレスイヤホン | 通販", "", "Kumo X2 ワイヤレスイヤホン", "shopping")
        ]
        print("model", SystemLanguageModel.default.availability == .available)
        var matches = 0
        for (source, heading, caption, expected, tag) in samples {
            let md = LinkMetadata(resolvedURL: URL(string:"https://example.org/")!, sourceType: source,
                                  title: heading, placeName: PostContext.markedSubject(caption))
            let start = ContinuousClock.now
            let result = await CandidateGenerator.resolve(metadata: md, memo: "", caption: caption, existingTags: Tags.defaults)
            let ok = result.title == expected && result.tags.contains(tag) && !result.shouldConfirm
                && result.readable && result.bestURL == md.resolvedURL
            if ok { matches += 1 }
            print(source.rawValue, start.duration(to: .now), ok ? "match" : "miss", result.title, result.tags)
        }
        print("matches", matches, "of", samples.count)
        if matches != samples.count { exit(1) }
    }
}
SWIFT
} > "$tmp/LinkCheck.swift"
xcrun swiftc -O -parse-as-library "$tmp/LinkCheck.swift" \
    "$src"/Capture/{ItemCandidate,OnDeviceModel,URLMetadata,CandidateGenerator,RuleBasedCandidate,ImageWish,ScreenshotCapture}.swift \
    -o "$tmp/link-check"
"$tmp/link-check"
