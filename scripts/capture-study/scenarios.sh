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
xcrun swiftc -parse-as-library "$tmp"/{Study,Screen,Generator}.swift "$src"/Capture/{ItemCandidate,OnDeviceModel,URLMetadata,RuleBasedCandidate,ImageWish}.swift -o "$tmp/study"
"$tmp/study" "$@"
