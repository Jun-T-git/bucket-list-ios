import Foundation

// One entry point for turning a URL (typed or shared) into an editable
// candidate. Orchestrates: safety/normalize → on-device metadata → on-device
// model (if available) → rule-based fallback. Always resolves to a usable
// ItemCandidate; it never throws and never blocks on the network forever.
@MainActor
enum CandidateGenerator {

    // From a raw string (paste field). Invalid/unsafe URLs resolve to a safe
    // "confirm this" candidate rather than failing.
    //
    // `sharedText` is any text the share sheet handed us alongside the URL (a
    // post caption / tweet body / video title). For login-walled apps
    // (Instagram/X/TikTok) a server-side read of the URL returns only the poster,
    // so this text is often the ONLY place the real subject ("ABC Cafe") appears.
    static func make(rawURL: String, memo: String = "", sharedText: String = "",
                     existingTags: [TagDef]) async -> ItemCandidate {
        guard let url = URLSafety.normalized(rawURL) else {
            return ItemCandidate.fallback(url: nil)
        }
        return await make(url: url, memo: memo, sharedText: sharedText, existingTags: existingTags)
    }

    static func make(url: URL, memo: String = "", sharedText: String = "",
                     existingTags: [TagDef]) async -> ItemCandidate {
        let source = SourceType.detect(from: url)
        if PostContext.supports(source), memo.isEmpty,
           let subject = PostContext.soleSubject(PostContext.clean(sharedText)) {
            let metadata = LinkMetadata(resolvedURL: url, sourceType: source, placeName: subject)
            return RuleBasedCandidate.make(metadata: metadata, memo: memo,
                                           sharedText: sharedText, allTags: existingTags)
        }
        // Warm the model while the network fetch runs, so the two costs overlap
        // instead of adding up.
        OnDeviceModel.prewarm()
        var metadata = await MetadataFetcher.fetch(url)
        guard !Task.isCancelled else { return .fallback(url: url) }
        var caption = sharedText
        let social = PostContext.supports(metadata.sourceType)
        if social {
            // Keep the original deep link (including Shorts, time offsets and X).
            metadata.resolvedURL = url
            metadata.canonical = nil
            caption = PostContext.clean(sharedText)
            var description = PostContext.clean(metadata.description)
            if description.isEmpty, let heading = metadata.title,
               heading.range(of: #"(?i)on (instagram|tiktok|x)\s*[:：]"#, options: .regularExpression) != nil {
                description = PostContext.clean(heading)
            }
            if description.isEmpty, let heading = metadata.title,
               (heading.contains("「") || heading.contains("“") || PostContext.markedSubject(heading) != nil) {
                description = PostContext.clean(heading)
            }
            let title = PostContext.clean(metadata.title)
            metadata.title = metadata.sourceType == .youtube && !title.isEmpty ? title : nil
            metadata.siteName = nil
            metadata.description = description.isEmpty ? nil : description
            let evidence = [caption, description, metadata.title ?? ""].joined(separator: "\n")
            if memo.isEmpty, let subject = PostContext.markedSubject(evidence) {
                metadata.placeName = subject
                if let name = PostContext.soleSubject(evidence) {
                    metadata.placeName = name
                    return RuleBasedCandidate.make(metadata: metadata, memo: memo, sharedText: caption, allTags: existingTags)
                }
            }
            if evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, memo.isEmpty {
                return .fallback(url: url)
            }
        }
        return await resolve(metadata: metadata, memo: memo, caption: caption, existingTags: existingTags)
    }

    // Shared by normal imports and offline tests using synthetic metadata.
    static func resolve(metadata: LinkMetadata, memo: String, caption: String,
                        existingTags: [TagDef]) async -> ItemCandidate {
        let social = [.instagram, .tiktok, .x].contains(metadata.sourceType)
        if social, memo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let venue = PostContext.featuredVenue([caption, metadata.description ?? ""].joined(separator: "\n")) {
            let keys = [venue.intent.tag].compactMap { $0 } + Classifier.tags(venue.title)
            return ItemCandidate(title: venue.title, tags: TagValidator.validate(keys, against: existingTags),
                                 seasons: Classifier.seasons(venue.title), priority: .maybe, confidence: 0.7,
                                 needsUserConfirmation: false, sourceURL: metadata.resolvedURL, canonical: metadata.canonical)
        }
        let model = await OnDeviceModel.generate(metadata: metadata, memo: memo,
                                                  sharedText: caption, existingTags: existingTags)
        var candidate: ItemCandidate
        if let model, !model.shouldConfirm, !social || ScreenshotCapture.compactTitle(model.title) {
            candidate = model
        } else {
            candidate = RuleBasedCandidate.make(metadata: metadata, memo: memo,
                                                sharedText: caption, allTags: existingTags)
        }
        if social && (candidate.shouldConfirm || !ScreenshotCapture.compactTitle(candidate.title)) {
            let evidence = [memo, caption, metadata.description ?? ""].joined(separator: "\n")
            if let draft = PostContext.draft(evidence, tags: existingTags) {
                candidate = draft
                candidate.sourceURL = metadata.resolvedURL
            } else if let model, ScreenshotCapture.compactTitle(model.title) {
                candidate = model
            } else {
                // Keep the distinction between no post data and no usable title.
                var unresolved = ItemCandidate.fallback(url: metadata.resolvedURL)
                unresolved.title = ""
                unresolved.readable = !PostContext.clean(evidence).isEmpty
                return unresolved
            }
        }
        // Never hand back an over-long title (e.g. a page title that slipped through).
        candidate.title = String(candidate.title.prefix(ItemCandidate.titleMaxLength))
        return candidate
    }
}

// Isolate public captions from account names, engagement counts and login pages.
// Only a single explicitly labelled subject can bypass model extraction.
enum PostContext {
    static func supports(_ source: SourceType) -> Bool {
        [.instagram, .tiktok, .x, .youtube].contains(source)
    }

    static func clean(_ raw: String?) -> String {
        var text = String((raw ?? "").prefix(2500))
        for pattern in [
            #"(?im)^[^\n]{0,80}[(（]@[a-z0-9._]+[)）]\h*$"#,
            #"(?i)https?://\S+"#,
            #"(?i)\b(?:pic\.)?twitter\.com/\S+"#,
            #"(?i)^.{1,100}?(?:在 Instagram 上|on Instagram|on TikTok|on X)\s*[:：]\s*"#,
            #"(?i)^Instagramの.+?さん\s*[:：]\s*"#,
            #"(?i)^[\d,.KM]+ likes?, [\d,.KM]+ comments? - [^\n:]{1,120}:\s*"#,
            #"(?i)(?:^|\s)#[a-z0-9_]+(?=\s|$)"#
        ] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”")))
        guard !GenericTitle.isGeneric(text),
              text.lowercased() != "tiktok - make your day",
              text.range(of: #"(?i)^(?:watch (?:the )?latest videos|discover videos|make your day|explore videos|TikTok -|see more (?:photos|on)|create an account|JavaScript is not available|この投稿を見るには|ログインして|TikTokで動画を見よう)"#, options: .regularExpression) == nil,
              text.range(of: #"(?i)^(?:(?:www\.|m\.|vt\.|vm\.)?(?:instagram|twitter|x|youtube|tiktok)(?:\.com)?|youtu\.be|t\.co|@\S+|(?:log ?in|sign (?:in|up)|ログイン|アカウント登録|join instagram|watch more on tiktok|see photos and videos|something went wrong|enjoy the videos and music|instagram •).*|.* on (?:instagram|x|tiktok))$"#, options: .regularExpression) == nil else { return "" }
        return text
    }

    static func grounded(_ title: String, in sources: [String]) -> Bool {
        func compact(_ input: String) -> String {
            input.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "ja_JP"))
                .filter { $0.isLetter || $0.isNumber }
        }
        let name = compact(title)
        guard name.count >= 2, !clean(title).isEmpty,
              title.range(of: #"[@＠]|(に行く|を見る|を作る|したい|してください)$"#, options: .regularExpression) == nil
        else { return false }
        return sources.contains { compact($0).contains(name) }
    }

    // A location pin can sit inside a single long line. Quoted station names
    // further down the directions are not the destination of the post.
    static func featuredVenue(_ raw: String) -> (title: String, intent: WishDecision.Intent)? {
        let text = String(raw.prefix(3200))
        let lines = text.components(separatedBy: .newlines)
        var venues = Set<String>()
        var dishes = Set<String>()
        var hotel = false
        func venue(_ rawName: String) {
            var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let isHotel = name.lowercased().hasPrefix("hotel ") || name.contains("ホテル") || name.contains("旅館")
            if name.count > 20 && name.lowercased().hasPrefix("hotel ") {
                name = String(name.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            }
            guard ScreenshotCapture.compactTitle(name), !name.hasSuffix("駅"),
                  name.range(of: #"(住所|アクセス|最寄り|丁目|番地|徒歩|^[0-9]|\d-\d)"#, options: .regularExpression) == nil else { return }
            hotel = hotel || isHotel
            venues.insert(name)
        }
        func shop(_ name: String) -> Bool {
            name.count >= 4 && name.hasSuffix("店") && !["飲食店", "おすすめ店", "人気店", "専門店", "取扱店", "販売店"].contains(name)
        }
        for match in text.matches(of: #/📍[\t ]*([^\n📍,，■◆｜|#＃。!！?？]{2,80})/#) {
            venue(String(match.1))
        }
        let pins = text.filter { $0 == "📍" }.count
        if pins > 1 { return nil }
        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if shop(line), index + 1 < lines.count,
               lines[index + 1].trimmingCharacters(in: .whitespaces).hasPrefix("@") {
                venue(line)
            }
            for match in line.matches(of: #/[「『“]([^「」『』“”\n]{2,20})[」』”]/#) {
                let name = String(match.1)
                if shop(name) { venue(name) }
                if ScreenshotCapture.compactTitle(name),
                   name.range(of: #"(パフェ|フォンデュ|ケーキ|ラーメン|アイス|プリン|ピザ|寿司|定食|カレー|バーガー|パスタ|ランチ|かき氷|大福)$"#, options: .regularExpression) != nil {
                    dishes.insert(name)
                }
            }
        }
        guard venues.count == 1, let name = venues.first else { return nil }
        if let marked = markedSubject(text), !marked.contains(name) { return nil }
        if hotel { return (name, .stay) }
        if dishes.count == 1, let dish = dishes.first, !name.contains(dish),
           ScreenshotCapture.compactTitle(name + "の" + dish) { return (name + "の" + dish, .taste) }
        // Keep labelled single-line posts on the existing menu-aware path.
        if pins == 1 && markedSubject(text) == name { return nil }
        let hint = WishDecision.inferred(name, text: text)
        if hint == .unknown && text.range(of: "グルメ|お出汁|だし専門|だしの|ランチ|お菓子|和菓子|スイーツ|お弁当", options: .regularExpression) != nil {
            return (name, .taste)
        }
        return (name, hint == .unknown ? .other : hint)
    }

    static func draft(_ raw: String, tags: [TagDef]) -> ItemCandidate? {
        let lines = clean(raw).components(separatedBy: .newlines)
        return ImageWish(lines: lines, labels: [:]).candidates(tags: tags).first
    }

    static func soleSubject(_ text: String) -> String? {
        guard text.split(whereSeparator: \.isNewline).count == 1, !text.contains("「"), !text.contains("『") else { return nil }
        guard let name = markedSubject(text) else { return nil }
        return ScreenshotCapture.titles([name]).first
    }

    static func markedSubject(_ text: String) -> String? {
        var names = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            let raw = line.trimmingCharacters(in: .whitespaces)
            guard let match = raw.range(of: #"^(?:📍|(?:店名|店舗名|施設名|スポット名|会場名|イベント名|商品名)\s*[:：])\s*"#,
                                        options: .regularExpression) else { continue }
            let name = raw[match.upperBound...].prefix { !"#＃｜|".contains($0) }
                .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "「」『』")))
            guard !GenericTitle.isGeneric(name), name.count <= ItemCandidate.titleMaxLength,
                  !clean(name).isEmpty,
                  name.range(of: #"[@。！？!?、]|(した|です|ます|行く|する|たい|ください)$"#, options: .regularExpression) == nil
            else { continue }
            names.insert(name)
        }
        return names.count == 1 ? names.first : nil
    }
}
