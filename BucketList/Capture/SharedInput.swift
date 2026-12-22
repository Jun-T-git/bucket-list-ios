import Foundation
import UniformTypeIdentifiers

// Some hosts attach a URL and caption separately, others share a single string.
// Keep the caption for inference even when the editable title is much shorter.
struct SharedInput {
    var link: URL?
    var text: String
    var image: NSItemProvider?
    var preview: NSItemProvider?

    static func split(_ raw: String) -> (link: URL?, caption: String) {
        let text = String(raw.prefix(8192))
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        else { return (nil, text) }
        var link: URL?
        let caption = NSMutableString(string: text)
        let matches = detector.matches(in: text, range: NSRange(location: 0, length: caption.length))
        for match in matches.reversed() {
            guard let url = match.url, URLSafety.isSafe(url),
                  caption.substring(with: match.range).lowercased().hasPrefix("http") else { continue }
            link = url
            caption.deleteCharacters(in: match.range)
        }
        return (link, (caption as String).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @MainActor static func read(_ items: [NSExtensionItem]) async -> SharedInput {
        let providers = items.flatMap { $0.attachments ?? [] }
        let image = ScreenshotCapture.imageProvider(in: providers)
        var explicit: URL?
        var embedded: URL?
        var sharedTextLink: URL?
        var fragments: [String] = []
        func collect(_ raw: String?) {
            guard let raw else { return }
            let (link, caption) = split(raw)
            embedded = embedded ?? link
            if !caption.isEmpty, !fragments.contains(caption) { fragments.append(caption) }
        }
        for item in items {
            collect(item.attributedContentText?.string)
            // A separate title may be just the account display name.
            if let title = item.attributedTitle?.string, embedded == nil {
                embedded = split(title).link
            }
        }
        // Serialize the handful of loads so completion order never changes the winner.
        for provider in providers {
            if explicit == nil, provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               let raw = await string(provider, type: .url), let url = URL(string: raw),
               URLSafety.isSafe(url) { explicit = url }
            let textType: UTType? = provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
                ? .plainText : (provider.registeredTypeIdentifiers.contains(UTType.text.identifier) ? .text : nil)
            if let textType, let body = await string(provider, type: textType) {
                sharedTextLink = sharedTextLink ?? split(body).link
                collect(body)
            }
        }
        // A title in photo metadata must never trigger a network request.
        if explicit == nil, let image {
            guard let sharedTextLink, PostContext.supports(SourceType.detect(from: sharedTextLink)) else {
                return SharedInput(text: "", image: image)
            }
            embedded = sharedTextLink
        }
        let link = explicit ?? embedded
        let source = SourceType.detect(from: link)
        if [.instagram, .tiktok, .x].contains(source) {
            // A bare display name isn't a caption. Keep descriptive titles even
            // when a host vends the post URL in a different representation.
            for value in items.compactMap({ $0.attributedTitle?.string }) + providers.compactMap({ $0.suggestedName }) {
                let body = PostContext.clean(split(value).caption)
                guard !body.isEmpty, body != link?.host,
                      PostContext.markedSubject(body) != nil || ImageWish.hasSubjectCue(body)
                      || body.contains("「") || body.contains("\n") else { continue }
                collect(body)
            }
        } else {
            for item in items { collect(item.attributedTitle?.string) }
        }
        let raw = String(fragments.joined(separator: "\n").prefix(1600))
        let caption = PostContext.supports(source) ? PostContext.clean(raw) : raw
        return SharedInput(link: link, text: caption.isEmpty ? (link?.host ?? "") : caption,
                           preview: PostContext.supports(source) ? image : nil)
    }

    private static func string(_ provider: NSItemProvider, type: UTType) async -> String? {
        if type == .url, provider.canLoadObject(ofClass: NSURL.self) {
            let url: URL? = await withCheckedContinuation { continuation in
                provider.loadObject(ofClass: NSURL.self) { object, _ in
                    continuation.resume(returning: object as? URL)
                }
            }
            if let url { return url.absoluteString }
        }
        return await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, _ in
                if let url = value as? URL { continuation.resume(returning: url.absoluteString) }
                else if let text = value as? NSAttributedString { continuation.resume(returning: text.string) }
                else if let data = value as? Data {
                    continuation.resume(returning: String(data: data.prefix(16384), encoding: .utf8))
                } else { continuation.resume(returning: value as? String) }
            }
        }
    }
}
