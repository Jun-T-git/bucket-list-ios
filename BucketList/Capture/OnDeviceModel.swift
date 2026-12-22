import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// Thin wrapper around Apple's on-device Foundation Models. Everything is gated
// on iOS 26 + model availability; callers treat a nil return as "use the
// rule-based fallback". No data ever leaves the device.
enum OnDeviceModel {

    // Returns a validated candidate, or nil if the model is unavailable / errors
    // out (timeout, guardrails, decode failure) — never throws to the caller.
    // Bound on how long we wait for the model before falling back to the
    // rule-based candidate. Real devices answer in ~1s; this caps pathological
    // cases (e.g. the iOS Simulator, which runs the model far slower than
    // hardware) so the user never waits a minute.
    static let timeout: TimeInterval = 8

    static func generate(metadata: LinkMetadata, memo: String, sharedText: String = "",
                         existingTags: [TagDef]) async -> ItemCandidate? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return await withTimeout(seconds: timeout) {
                await Self.run(metadata: metadata, memo: memo, sharedText: sharedText, existingTags: existingTags)
            }
        }
        #endif
        return nil
    }

    // Race an async operation against a deadline; returns nil if it doesn't beat
    // the clock (caller then uses the rule-based fallback).
    static func withTimeout<T>(seconds: TimeInterval,
                                       _ operation: @escaping () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    static func screenshot(_ text: String, tags: [TagDef]) async -> ItemCandidate? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return await withTimeout(seconds: timeout) {
                let prompt = screenshotPrompt(text)
                return await extract(model: .default, prompt: prompt, existingTags: tags,
                                     sources: [text], memo: "", sourceURL: nil, canonical: nil)
            }
        }
        #endif
        return nil
    }

    // Warm the model so the first real request skips the ~0.8s cold start. Safe
    // to call eagerly (when a URL field appears) and to call more than once.
    static func prewarm() {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return }
            LanguageModelSession(model: SystemLanguageModel.default).prewarm()
        }
        #endif
    }
}

// Maps the model's season words (春/夏/秋/冬 or いつでも/その他) to SeasonTags,
// de-duped. Anything not a recognised season is ignored; an empty result means
// "いつでも".
enum SeasonParse {
    static func from(_ raw: [String]) -> [SeasonTag] {
        var seen = Set<Season>()
        var out: [SeasonTag] = []
        for token in raw {
            guard let s = season(from: token.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
            if seen.insert(s).inserted { out.append(.season(s)) }
        }
        return out.isEmpty ? [.any] : out
    }
    private static func season(from ja: String) -> Season? {
        switch ja.lowercased() {
        case "春", "spring":            return .spring
        case "夏", "summer":            return .summer
        case "秋", "fall", "autumn":    return .fall
        case "冬", "winter":            return .winter
        default:                        return nil   // 「いつでも」等 → 特定季節なし
        }
    }
}

#if canImport(FoundationModels)

// Structured output the model is constrained to produce.
@available(iOS 26.0, *)
@Generable
struct GeneratedCandidate {
    var title: String
    var intent: String
    var subject: String
    var printedName: String
    var tag: String
    var season: String
    var confidence: Double
    var needsUserConfirmation: Bool
}

@available(iOS 26.0, *)
extension OnDeviceModel {

    static func run(metadata: LinkMetadata, memo: String, sharedText: String, existingTags: [TagDef]) async -> ItemCandidate? {
        return await extract(model: .default, prompt: prompt(metadata: metadata, memo: memo, sharedText: sharedText),
                             existingTags: existingTags,
                             sources: [memo, sharedText, metadata.placeName, metadata.title, metadata.description, metadata.siteName].compactMap { $0 },
                             memo: memo, sourceURL: metadata.resolvedURL,
                             canonical: metadata.canonical)
    }

    private static func extract(model: SystemLanguageModel, prompt: String, existingTags: [TagDef],
                                sources: [String], memo: String, sourceURL: URL?, canonical: URL?) async -> ItemCandidate? {
        guard model.availability == .available else { return nil }
        do {
            let g = try await response(model: model, prompt: prompt, tags: existingTags)
            let decision = WishDecision(subject: g.subject, title: g.title, printedName: g.printedName,
                                        intent: .init(rawValue: g.intent) ?? .unknown)
            guard decision.validForLink(sources) else {
                // A rejected sentence can still contain a valid extracted noun.
                // Only an editable suggestion may survive this weaker check.
                guard let sourceURL, [.instagram, .tiktok, .x].contains(SourceType.detect(from: sourceURL)),
                      let subject = decision.reviewSubject(in: sources) else { return nil }
                return ItemCandidate(title: subject,
                    tags: TagValidator.validate(Classifier.tags(subject), against: existingTags),
                    seasons: Classifier.seasons(subject), priority: .maybe,
                    confidence: 0.45, needsUserConfirmation: true, sourceURL: sourceURL, canonical: canonical)
            }
            let title = decision.title

            let classification = await MainActor.run {
                let label = refinedTag(g.tag, title: title)
                let hints = label == "分類なし" ? [decision.intent.tag].compactMap { $0 } + Classifier.tags(title) : [label]
                return (TagValidator.validate(hints, against: existingTags),
                        Classifier.priority([title, memo].joined(separator: " ")))
            }
            let seasons = SeasonParse.from([g.season])
            return ItemCandidate(
                title: title, tags: classification.0, seasons: seasons, priority: classification.1,
                confidence: min(max(g.confidence, 0), 1), needsUserConfirmation: g.needsUserConfirmation,
                sourceURL: sourceURL, canonical: canonical
            )
        } catch {
            return nil
        }
    }

    // Narrow an overly broad travel label only for explicit venue or product names.
    // A user-defined label always takes precedence.
    static func refinedTag(_ tag: String, title: String) -> String {
        guard tag == "旅行" || tag == "分類なし" else { return tag }
        if ["水族館", "美術館", "博物館", "動物園", "まつり", "花火大会", "スキー場",
            "スノーパーク", "フェス", "イルミネーション"].contains(where: title.hasSuffix) { return "レジャー" }
        if ["カメラ", "イヤホン", "充電器", "腕時計", "スニーカー"].contains(where: title.hasSuffix) { return "お買い物" }
        if ["カフェ", "喫茶店", "食堂", "レストラン"].contains(where: title.hasSuffix) { return "飲食" }
        return tag
    }

    private static func response(model: SystemLanguageModel, prompt: String, tags: [TagDef]) async throws -> GeneratedCandidate {
        let session = LanguageModelSession(model: model, instructions: instructions(tags: tags))
        var labels = [String]()
        for tag in tags where !tag.ja.isEmpty && tag.ja.count <= 60 && tag.ja != "分類なし" && !labels.contains(tag.ja) {
            labels.append(tag.ja)
        }
        // Constrain generation to the user's current labels. Validate again before persistence.
        let schema = GenerationSchema(type: GeneratedCandidate.self, properties: [
            .init(name: "title", description: "原文の具体的な対象を含む名詞句。固有名詞は省略しない。目安は6〜16字、最大20字。不明なら空文字", type: String.self),
            .init(name: "intent", description: "保存する人のWishやWantに最も近い分類", type: String.self,
                  guides: [.anyOf(WishDecision.Intent.allCases.map { $0.rawValue })]),
            .init(name: "subject", description: "タイトルに含める対象を原文から抜粋。店と料理なら料理名", type: String.self),
            .init(name: "printedName", description: "タイトルに使う店名・地名などを原文から抜粋。なければ空文字", type: String.self),
            .init(name: "tag", description: "既存の分類から最適なものを1つ。該当しなければ分類なし", type: String.self,
                  guides: [.anyOf(labels + ["分類なし"])]),
            .init(name: "season", description: "桜は春、花火は夏、紅葉は秋、雪やイルミネーションは冬。指定がなければいつでも", type: String.self,
                  guides: [.anyOf(["春", "夏", "秋", "冬", "いつでも"])]),
            .init(name: "confidence", description: "主題が明確なら0.8以上、不明なら0.3未満", type: Double.self),
            .init(name: "needsUserConfirmation", description: "主題が曖昧ならtrue", type: Bool.self)
        ])
        let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 160)
        let result = try await session.respond(to: prompt, schema: schema, options: options)
        return try GeneratedCandidate(result.content)
    }

    private static func screenshotPrompt(_ text: String) -> String {
        """
        画像の文字から紹介されている店名・施設名・商品名・イベント名をそのまま抜粋する。地域＋ジャンルの見出しや投稿者名は除外。
        \(text.prefix(1000))
        """
    }

    private static func instructions(tags: [TagDef]) -> String {
        let tagSection = tags.filter { $0.ja.count <= 60 }.map { tag in
            let description = (tag.desc ?? "").prefix(80).prefix { $0 != "。" }
            return "- \(tag.ja): \(description)"
        }.joined(separator: "\n")
        return """
        やりたいことリストのタイトルを1つ抽出。メモを最優先。
        施設・店舗・商品・イベントの固有名詞は冠称も含め全て残す。サイト名・投稿者名・見出し・宣伝は削除。
        例：「【公式】青空動物園｜営業時間」→「青空動物園」、「愛用のカメラ K3 Pro を紹介！」→「K3 Pro」。
        \(WishDecision.guidance)
        季節語はタイトルに残す。桜=春、花火=夏、紅葉=秋、スキー・イルミネーション=冬。他はいつでも。
        タグは最適な分類を1つ。宿泊や観光地は旅行、スポーツや催事はレジャー、商品はお買い物。店舗は商品に分類しない。
        \(tagSection)
        """
    }

    private static func prompt(metadata: LinkMetadata, memo: String, sharedText: String) -> String {
        let isSocial = [.instagram, .x, .tiktok].contains(metadata.sourceType)
        var lines = ["URL種別: \(metadata.sourceType.rawValue)", "URL: \(metadata.bestURL.host ?? "")"]
        if let p = metadata.placeName, !p.isEmpty { lines.append("地図から抽出した場所/店名: \(p.prefix(100))") }
        if let s = metadata.siteName, !s.isEmpty { lines.append("サイト名: \(s.prefix(100))") }
        if let t = metadata.title, !t.isEmpty {
            // On Instagram/X/TikTok the fetched title is the poster (login wall
            // hides the caption), so label it as such — otherwise the model turns
            // "山田太郎" into the title instead of the venue in the body.
            lines.append(isSocial ? "投稿者名（主題にしない）: \(t.prefix(160))" : "ページタイトル: \(t.prefix(160))")
        }
        if let d = metadata.description, !d.isEmpty { lines.append("説明/投稿本文: \(d.prefix(300))") }
        // Text the share sheet handed us — for login-walled apps this is often the
        // only place the real subject appears. Skip it if it just repeats the title.
        let trimmedShared = sharedText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedShared.isEmpty, trimmedShared != metadata.title {
            lines.append("共有アプリからの本文/キャプション: \(trimmedShared.prefix(350))")
        }
        let trimmedMemo = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append("ユーザーメモ: \(trimmedMemo.isEmpty ? "（なし）" : String(trimmedMemo.prefix(180)))")
        return lines.joined(separator: "\n")
    }
}

#endif
