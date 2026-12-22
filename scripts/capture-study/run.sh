#!/bin/bash
# macOS 26、Apple Intelligence有効。合成投稿専用。外部URLにはアクセスしない。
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
    cat scripts/capture-study/Study.swift
} >"$tmp/Study.swift"
# 同じ認識結果を3回使えるよう検証ビルドだけで可視性を変更する。
sed 's/private static func recognize(/static func recognize(/' "$src/Capture/ScreenshotCapture.swift" >"$tmp/Screen.swift"
grep -q '^    static func recognize(' "$tmp/Screen.swift"
xcrun swiftc -parse-as-library "$tmp"/{Study,Screen}.swift "$src"/Capture/{ItemCandidate,OnDeviceModel,URLMetadata,CandidateGenerator,RuleBasedCandidate,ImageWish}.swift -o "$tmp/study"
"$tmp/study" "$@"
