#!/bin/bash
# macOS 26、Apple Intelligence有効。公開URLは実際に取得する。評価用の入力だけを指定する。
set -eu
cd "$(dirname "$0")/../.."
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
    sed 's/^@main @MainActor struct Study/@MainActor struct Study/' scripts/capture-study/Study.swift
    cat scripts/capture-study/Scenario.swift
} >"$tmp/Study.swift"
# 同じ認識結果を3回使えるよう検証ビルドだけで可視性を変更する。
sed 's/private static func recognize(/static func recognize(/' "$src/Capture/ScreenshotCapture.swift" >"$tmp/Screen.swift"
grep -q '^    static func recognize(' "$tmp/Screen.swift"
# Fetch once per case, then replay in memory through the production URL path.
sed -e 's/var metadata = await MetadataFetcher.fetch(url)/var metadata = ScenarioRun.fetched!/' -e '/^        OnDeviceModel.prewarm()$/d' "$src/Capture/CandidateGenerator.swift" > "$tmp/Generator.swift"
grep -q 'var metadata = ScenarioRun.fetched!' "$tmp/Generator.swift"
flags=()
urlSource="$src/Capture/URLMetadata.swift"
if [[ "${1:-}" == --paired ]]; then
    shift
    # Replay the same bounded response bytes through each version's decoder.
    base=bec5614
    # The fallback crop must be identical or sharing Vision output would be invalid.
    sed -i '' '/let evidence = ImageWish(lines: lines, labels: labels ?? \[:\])/a\
            if image.height > image.width * 3 / 2 {\
                let old = OriginalImageWish(lines: lines, labels: labels ?? [:])\
                precondition((old.visual == nil) == (evidence.visual == nil), "Cannot share different Vision crop paths")\
            }
' "$tmp/Screen.swift"
    grep -q 'Cannot share different Vision crop paths' "$tmp/Screen.swift"
    urlSource="$tmp/Metadata.swift"
    sed -e 's/var subject: PageSubject?/var subject: PageSubject?; var replay: Data?; var encoding: String?/' \
        -e 's/return withHead(meta, data: data, charset: result.charset)/meta.replay = data; meta.encoding = result.charset; return meta/' \
        "$src/Capture/URLMetadata.swift" > "$urlSource"
    grep -q 'meta.replay = data' "$urlSource"
    git show "$base:BucketList/Capture/URLMetadata.swift" > "$tmp/baseline.txt"
    echo 'extension MetadataFetcher {
        static func originalHead(_ initial: LinkMetadata, data: Data) -> LinkMetadata {
            var meta = initial' >> "$urlSource"
    sed -n '/let head = parseHead.*baseURL: result.url)/,/^    }/p' "$tmp/baseline.txt" | \
        sed 's/baseURL: result.url/baseURL: meta.resolvedURL/' >> "$urlSource"
    echo '}' >> "$urlSource"
    git show "$base:BucketList/Capture/CandidateGenerator.swift" > "$tmp/base.txt"
    sed -e 's/PostContext/OriginalPostContext/g' -e 's/ImageWish/OriginalImageWish/g' -e 's/CandidateGenerator/OriginalGenerator/g' \
        -e 's/var metadata = await MetadataFetcher.fetch(url)/var metadata = ScenarioRun.fetched!/' \
        -e '/^        OnDeviceModel.prewarm()$/d' "$tmp/base.txt" > "$tmp/Original.swift"
    git show "$base:BucketList/Capture/ImageWish.swift" > "$tmp/base.txt"
    sed -e '/^import /p; /^struct ImageWish {$/,$!d' \
        -e 's/ImageWish/OriginalImageWish/g' "$tmp/base.txt" >> "$tmp/Original.swift"
    flags=(-D PAIRED "$tmp/Original.swift")
fi
xcrun swiftc ${flags[@]+"${flags[@]}"} -parse-as-library "$tmp"/{Study,Screen,Generator}.swift "$src"/Capture/{ItemCandidate,OnDeviceModel,RuleBasedCandidate,ImageWish}.swift "$urlSource" -o "$tmp/study"
"$tmp/study" "$@"
