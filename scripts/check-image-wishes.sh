#!/bin/bash
# macOS 26以降。検証用画像と期待タイトルをペアで指定。画像・認識結果は出力しない。
set -eu
compare=0
if [[ "${1:-}" == --compare ]]; then compare=1; shift; fi
if (( $# < 2 || $# % 2 != 0 )); then
    echo '使い方: scripts/check-image-wishes.sh [--compare] 画像 期待タイトル [画像 期待タイトル ...]' >&2
    exit 2
fi
src="$(cd "$(dirname "$0")/../BucketList" && pwd)"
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
struct Measurement {
    var titleMatch = 0
    var noResult = 0
    var times: [Double] = []
    var firstDrafts: [Double] = []

    func report(_ name: String) {
        func median(_ samples: [Double]) -> Int {
            let sorted = samples.sorted()
            let middle = sorted.count / 2
            return Int(((sorted[middle] + sorted[(sorted.count - 1) / 2]) / 2).rounded())
        }
        let p90 = times.sorted()[Int(ceil(0.9 * Double(times.count))) - 1]
        print(name, "n", times.count, "exact", titleMatch, "empty", noResult,
              "median_ms", median(times), "p90_ms", Int(p90.rounded()),
              "first_draft_ms", firstDrafts.isEmpty ? "-" : String(median(firstDrafts)))
    }
}

@main struct ImageCheck {
    @MainActor static func main() async {
        let compare = CommandLine.arguments[1] == "1"
        let args = Array(CommandLine.arguments.dropFirst(2))
        let direct = ImageWish.directAvailable
        let rounds = compare ? 3 : 1
        var scores: [String: Measurement] = [:]
        let model = SystemLanguageModel.default.availability == .available
        print("OS", ProcessInfo.processInfo.operatingSystemVersionString,
              "model", model, "direct", direct, "rounds", rounds)
        for round in 0..<rounds {
            for i in stride(from: 0, to: args.count, by: 2) {
                let number = 1 + i / 2
                let url = URL(fileURLWithPath: args[i])
                // Both routes get the same oriented pixels. Timing excludes
                // disk, decoding, host UI and image-provider transport.
                guard let image = ScreenshotCapture.thumbnail(source: CGImageSourceCreateWithURL(url as CFURL, nil)) else {
                    print(number, "画像の読み込み失敗")
                    exit(2)
                }
                var modes: [ScreenshotCapture.Mode] = compare ? [.legacy] : [.automatic]
                if compare && direct { modes.append(.direct) }
                if (round + number).isMultiple(of: 2) { modes.reverse() }
                for mode in modes {
                    let key = String(describing: mode)
                    let start = ProcessInfo.processInfo.systemUptime
                    func elapsed() -> Double { (ProcessInfo.processInfo.systemUptime - start) * 1000 }
                    var draft: Double?
                    let result = await ScreenshotCapture.analyze(image, tags: Tags.defaults, mode: mode) { _ in
                        if draft == nil { draft = elapsed() }
                    }
                    let duration = elapsed()
                    let ok = result.first?.title == args[i+1]
                    scores[key, default: Measurement()].times.append(duration)
                    if ok { scores[key]!.titleMatch += 1 }
                    if result.isEmpty { scores[key]!.noResult += 1 }
                    if let first = draft ?? (result.isEmpty ? nil : duration) { scores[key]!.firstDrafts.append(first) }
                    print("round", round + 1, "case", number, key, "ms", Int(duration.rounded()),
                          result.isEmpty ? "empty" : (ok ? "match" : "miss"))
                }
            }
        }
        for name in scores.keys.sorted() { scores[name]?.report(name) }
        if compare && !direct {
            print("画像直接入力は利用不可。旧方式のみ測定。比較にはmacOS 27、Xcode 27、Apple Intelligenceが必要です。")
            exit(3)
        }
        if scores.values.contains(where: { $0.titleMatch != $0.times.count }) { exit(1) }
    }
}
SWIFT
} > "$tmp/ImageCheck.swift"
xcrun swiftc -O -parse-as-library "$tmp/ImageCheck.swift" \
    "$src"/Capture/{ItemCandidate,OnDeviceModel,URLMetadata,CandidateGenerator,RuleBasedCandidate,ImageWish,ScreenshotCapture}.swift \
    -o "$tmp/image-check"
"$tmp/image-check" "$compare" "$@"
