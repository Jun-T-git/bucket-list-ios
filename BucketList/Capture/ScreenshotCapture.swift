import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
import CoreGraphics
#if canImport(UIKit)
import UIKit
#endif

enum ScreenshotCapture {
    enum Mode { case automatic, legacy, direct }

    #if canImport(UIKit)
    static func imageProvider(in providers: [NSItemProvider]) -> NSItemProvider? {
        providers.first { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
    }

    @MainActor static func make(provider: NSItemProvider, tags: [TagDef],
                                onChoices: ([ItemCandidate]) -> Void = { _ in },
                                onDraft: (ItemCandidate) -> Void = { _ in }) async -> ItemCandidate? {
        let type = provider.registeredTypeIdentifiers.first {
            UTType($0)?.conforms(to: .image) == true
        } ?? UTType.image.identifier
        let fileImage: CGImage? = await withCheckedContinuation { continuation in
            // The temporary URL is valid only during this callback. Downsample
            // before decoding so a full-resolution photo never becomes a UIImage.
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                continuation.resume(returning: url.flatMap { thumbnail(source: CGImageSourceCreateWithURL($0 as CFURL, nil)) })
            }
        }
        guard !Task.isCancelled else { return nil }
        var recognized = fileImage
        if recognized == nil && !Task.isCancelled {
            // UIActivityViewController may supply a UIImage as a secure-coding
            // object. Its file representation is not necessarily an image file.
            recognized = await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { value, _ in
                    if let image = value as? UIImage {
                        DispatchQueue.global(qos: .userInitiated).async {
                            let size = CGSize(width: 1800, height: 1800)
                            let cg = image.preparingThumbnail(of: size)?.cgImage ?? image.cgImage
                            continuation.resume(returning: cg)
                        }
                    } else if let url = value as? URL, url.isFileURL {
                        continuation.resume(returning: thumbnail(source: CGImageSourceCreateWithURL(url as CFURL, nil)))
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
        if recognized == nil && !Task.isCancelled {
            // Some share hosts vend only an in-memory image representation.
            recognized = await withCheckedContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                    guard let data, data.count <= 24 * 1024 * 1024 else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: thumbnail(source: CGImageSourceCreateWithData(data as CFData, nil)))
                }
            }
        }
        guard !Task.isCancelled, let image = recognized else { return nil }
        let choices = await analyze(image, tags: tags, mode: .automatic, onDraft: onDraft)
        guard !Task.isCancelled else { return nil }
        onChoices(choices)
        return choices.first
    }
    #endif

    // Tests can force either route. Only the app's automatic mode retries with
    // the old pipeline, so a failed direct response never inflates its score.
    @MainActor static func analyze(_ image: CGImage, tags: [TagDef], mode: Mode,
                                   onDraft: (ItemCandidate) -> Void = { _ in }) async -> [ItemCandidate] {
        guard !Task.isCancelled else { return [] }
        var reusedLines: [String]?
        if mode != .legacy, ImageWish.directAvailable {
            async let answer = ImageWish.readPhoto(image)
            let lines = await extractText(image)
            guard !Task.isCancelled else { return [] }
            let textOnly = ImageWish(lines: lines, labels: [:])
            if let draft = textOnly.candidates(tags: tags).first { onDraft(draft) }
            let result = await answer
            guard !Task.isCancelled else { return [] }
            if let result {
                let choices = textOnly.photoCandidates(result, tags: tags)
                if !choices.isEmpty { return choices }
            }
            reusedLines = lines
        }
        guard mode != .direct, !Task.isCancelled else { return [] }
        let evidence = await recognize(image: image, lines: reusedLines)
        guard !Task.isCancelled else { return [] }
        let draft = evidence.candidates(tags: tags)
        // A direct attempt already used our one model call. Keep the Vision
        // fallback, without waiting for another language model response.
        if reusedLines != nil { return draft }
        if let first = draft.first { onDraft(first) }
        let reading = await evidence.interpret()
        guard !Task.isCancelled else { return [] }
        return evidence.candidates(tags: tags, model: reading)
    }

    static func thumbnail(source: CGImageSource?) -> CGImage? {
        autoreleasepool {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1800
            ]
            guard let source,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else { return nil }
            return image
        }
    }

    private static func extractText(_ image: CGImage) async -> [String] {
        autoreleasepool {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["ja-JP", "en-US"]
            try? VNImageRequestHandler(cgImage: image).perform([request])
            // Prominent lines first. Keep captions for extraction, omit chrome.
            let lines: [String] = (request.results ?? []).sorted { $0.boundingBox.height > $1.boundingBox.height }
                .compactMap { observation in
                    guard let match = observation.topCandidates(1).first, match.confidence >= 0.4 else { return nil }
                    let line = match.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    return useful(line) ? line : nil
                }
            return lines
        }
    }

    private static func recognize(image: CGImage, lines existing: [String]?) async -> ImageWish {
        let lines: [String]
        if let existing { lines = existing } else { lines = await extractText(image) }
        return autoreleasepool {
            let labels = classify(image)
            let evidence = ImageWish(lines: lines, labels: labels ?? [:])
            // A tall social screenshot often wraps a square photo in buttons,
            // captions and account chrome. Try the photo region only if needed.
            if let labels, evidence.visual == nil, image.height > image.width * 3 / 2,
               let center = image.cropping(to: CGRect(x: 0, y: (image.height - image.width) / 2,
                                                       width: image.width, height: image.width)) {
                return ImageWish(lines: lines, labels: classify(center) ?? labels)
            }
            return evidence
        }
    }

    private static func classify(_ image: CGImage) -> [String: Float]? {
        let request = VNClassifyImageRequest()
        do { try VNImageRequestHandler(cgImage: image).perform([request]) }
        catch { return nil }
        var labels: [String: Float] = [:]
        for result in request.results ?? [] where result.confidence >= 0.3 {
            labels[result.identifier] = result.confidence
        }
        return labels
    }

    private static func useful(_ line: String) -> Bool {
        guard line.count >= 2, line.rangeOfCharacter(from: .letters) != nil,
              !["Instagram", "TikTok", "おすすめ", "フォロー", "フォロー中", "投稿", "保存",
                "コメント", "シェア", "いいね！", "ホーム", "検索", "もっと見る"].contains(line),
              !line.hasPrefix("#"), !line.contains("@"), !line.contains("://") else { return false }
        return true
    }

    // Keep raw sentences and UI controls out of the list of possible subjects.
    static func plausibleTitle(_ line: String) -> Bool {
        guard useful(line), line.count <= ItemCandidate.titleMaxLength,
              !["詳細はこちら", "今すぐ予約", "予約", "購入", "プロフィール", "リール", "ログイン",
                "広告", "スポンサー", "送料無料", "コメントを見る", "もっと読む"].contains(line)
        else { return false }
        // Reject review clauses even if punctuation vanished during OCR.
        // Keep a noun such as 「石窯のピザ」 or 「クリームとの食べ比べ」.
        let opinion = #"(?:が|は|も)(?:抜群|最高|絶品|格別|人気|魅力|大満足|たまらない|たまらん|良い|いい|すごい|嬉しい|ぴったり|ピッタリ|バッチリ|ばっちり)$"#
        guard line.range(of: opinion, options: .regularExpression) == nil else { return false }
        let noise = #"[。！？!?＃#]|^[a-zA-Z0-9.]+[_.][a-zA-Z0-9._]+$|^.*[0-9]+件.*$|(です|ます|した|する|たい|行く|見る|作る|ください|しよう|しようね|はこちら|を予約|を購入|してね|てみて|を保存)$"#
        return line.range(of: noise, options: .regularExpression) == nil
    }

    static func grounded(_ title: String, in text: String) -> Bool {
        func compact(_ s: String) -> String { s.filter { !$0.isWhitespace }.lowercased() }
        return plausibleTitle(title) && text.split(separator: "\n").contains {
            let line = String($0)
            return useful(line) && !line.contains("_") && compact(line).contains(compact(title))
        }
    }

    // Never truncate prose to fit the field. Only nominate short, complete subjects.
    static func compactTitle(_ value: String) -> Bool {
        guard value.count <= 20, !value.contains(where: \.isNewline), plausibleTitle(value),
              !PostContext.clean(value).isEmpty else { return false }
        let noise = #"[,、:：|｜…〜→▶︎♡★]|[0-9]+\s*(?:円|万回|分前|時間前|日前|人|g\b|ml\b)|(?:投稿者|いいね|フォロワー|保存必須|チェック|リポスト|再生回数|詳しく|おすすめ|絶対|行って|行きた|食べた|食べて|見つけた|してみ|してね|知らない|すぎる|こちら|だった|なんです|があります|が好き|美味しい|おいしい)|(?:です|ます|ました|だよ|だね|ください|しよう|ように|だった|ところ|のこと|って|だって|らしい|でした|する|した|そう|しない|たい|を|から|ので|で|に|が|は|と|も|の)$"#
        return value.range(of: noise, options: .regularExpression) == nil
            && value.range(of: #"(?:なんと|しました|だった|している|できる|すごい|行った|話題の|必見|食べる|訪れた|最高の|してきた|してほしい|しておく|見逃せない|一度は|行くべき|気になる方|保存版|みんな|ぜひ|すぎた|あります|ください)"#, options: .regularExpression) == nil
    }

    static func titles(_ lines: [String]) -> [String] {
        var seen = Set<String>()
        var titles: [String] = []
        func add(_ raw: String) {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(
                CharacterSet(charactersIn: "「」『』【】“”・■◆☑︎⭐︎📍")))
            guard compactTitle(value), seen.insert(value).inserted else { return }
            titles.append(value)
        }
        for raw in lines.prefix(60) {
            if titles.count >= 12 { break }
            let text = String(raw.prefix(400))
            for match in text.matches(of: #/[「『“]([^「」『』“”\n]{2,20})[」』”]/#) { add(String(match.1)) }
            let head = text.replacingOccurrences(of: #"^(?:店名|施設名|商品名|会場名|スポット名|イベント名)\s*[:：]\s*"#,
                                                 with: "", options: .regularExpression)
                .components(separatedBy: CharacterSet(charactersIn: "｜|＃#。！!?？")).first ?? ""
            let short = head.replacingOccurrences(of: #"(がおすすめ|が絶品|が最高|に行ってきた|に行きたい|を食べたい|を食べてみたい|を作りたい|を買いたい|を見たい|が欲しい|をチェック|が美味しい|がおいしい).*$"#,
                                                  with: "", options: .regularExpression)
            add(short)
        }
        return titles
    }

}
