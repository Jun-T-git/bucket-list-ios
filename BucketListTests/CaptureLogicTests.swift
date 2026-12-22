import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Wishes

// Pure-logic tests for the URL→candidate pipeline's honesty guarantees.
// See docs/architecture/capture-pipeline.md and 設計原則 §7/§8.

struct TagValidatorTests {
    // Only keys that exist in the app survive, matched by key or Japanese label.
    @Test func matchesByKeyAndByJapaneseLabel() {
        let tags = Tags.defaults
        #expect(TagValidator.validate(["food"], against: tags) == ["food"])
        #expect(TagValidator.validate(["飲食"], against: tags) == ["food"])
    }

    @Test func dropsUnknownTags() {
        #expect(TagValidator.validate(["不明", "food"], against: Tags.defaults) == ["food"])
        #expect(TagValidator.validate(["nonsense"], against: Tags.defaults) == [])
    }

    @Test func deduplicates() {
        let out = TagValidator.validate(["food", "飲食", "food"], against: Tags.defaults)
        #expect(out == ["food"])
    }

    // Never returns more than the limit (default 3) — keeps tagging light.
    @Test func capsAtLimit() {
        let raw = ["food", "travel", "leisure", "shopping"]
        #expect(TagValidator.validate(raw, against: Tags.defaults).count == 3)
        #expect(TagValidator.validate(raw, against: Tags.defaults, limit: 2).count == 2)
    }

    @Test func ignoresEmptyAndWhitespace() {
        #expect(TagValidator.validate(["", "  ", "food"], against: Tags.defaults) == ["food"])
    }
}

struct ItemCandidateTests {
    private func candidate(confidence: Double, needsConfirm: Bool) -> ItemCandidate {
        ItemCandidate(title: "t", tags: [], seasons: [.any], priority: .maybe,
                      confidence: confidence, needsUserConfirmation: needsConfirm,
                      sourceURL: nil, canonical: nil)
    }

    @Test func shouldConfirmWhenLowConfidence() {
        #expect(candidate(confidence: 0.2, needsConfirm: false).shouldConfirm)
        #expect(!candidate(confidence: 0.9, needsConfirm: false).shouldConfirm)
    }

    @Test func shouldConfirmWhenFlagged() {
        #expect(candidate(confidence: 0.9, needsConfirm: true).shouldConfirm)
    }

    // The fallback placeholder marks the link as unreadable so callers can tell
    // "couldn't read at all" from "read something but unsure".
    @Test func fallbackIsUnreadableAndNeedsConfirm() {
        let f = ItemCandidate.fallback(url: nil)
        #expect(f.readable == false)
        #expect(f.shouldConfirm)
    }

    @Test func titleCapIsThirty() {
        #expect(ItemCandidate.titleMaxLength == 30)
    }
}

struct ScreenshotCaptureTests {
    private func fallback(_ lines: [String], tags: [TagDef]) -> ItemCandidate? {
        ImageWish(lines: lines, labels: [:]).candidates(tags: tags).first
    }

    @Test func groundingAndFallback() {
        #expect(ScreenshotCapture.grounded("喫茶 青空", in: "駅前の喫茶青空"))
        #expect(!ScreenshotCapture.grounded("喫茶白鳥", in: "喫茶青空"))
        #expect(fallback(["9:41", "フォロー中", "@cafe", "https://example.org", "保存"], tags: []) == nil)
        for noise in ["今すぐ予約する", "星浜に行きたい", "taro_trip", "taro.trip", "フォローしてね"] {
            #expect(!ScreenshotCapture.grounded(noise, in: noise))
            #expect(fallback([noise], tags: []) == nil)
        }
        let draft = fallback(["投稿", "星浜花火大会", "予約する"], tags: Tags.defaults)
        #expect(draft?.title == "星浜花火大会")
        #expect(draft?.shouldConfirm == true)
        #expect(draft?.bestURL == nil)
        #expect(draft?.tags == ["leisure"])
        #expect(fallback([String(repeating: "花", count: 31)], tags: []) == nil)
    }

    @MainActor @Test func readsSharedPNG() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 1600), format: format)
            .pngData { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 900, height: 1600))
                ("星浜花火大会" as NSString).draw(at: CGPoint(x: 90, y: 450),
                    withAttributes: [.font: UIFont.boldSystemFont(ofSize: 92), .foregroundColor: UIColor.black])
            }
        let provider = NSItemProvider(item: data as NSData, typeIdentifier: UTType.png.identifier)
        let image = try #require(ScreenshotCapture.imageProvider(in: [provider]))
        var draft: ItemCandidate?
        let candidate = await ScreenshotCapture.make(provider: image, tags: Tags.defaults, onDraft: { draft = $0 })
        #expect(draft?.title.replacingOccurrences(of: " ", with: "") == "星浜花火大会")
        #expect(draft?.shouldConfirm == true)
        #expect(candidate?.title.replacingOccurrences(of: " ", with: "") == "星浜花火大会")
        #expect(candidate?.sourceURL == nil)

    }
}

struct DeferredCaptureTests {
    private func sample() -> BucketItem {
        var item = BucketItem(id: 5, title: "example.org", priority: .maybe, seasons: [.any],
                              tags: [], meta: "メモ", done: false, via: "共有",
                              url: "https://example.org", savedAt: "2026·12·21")
        item.pendingCapture = UUID()
        return item
    }

    private let candidate = ItemCandidate(title: "花火大会", tags: ["レジャー", "unknown"],
        seasons: [.season(.summer)], priority: .top, confidence: 0.9,
        needsUserConfirmation: false, sourceURL: nil, canonical: nil)

    @Test func restoresAndCompletesExactlyOnce() throws {
        let original = sample()
        var item = try JSONDecoder().decode(BucketItem.self, from: JSONEncoder().encode(original))
        #expect(item == original)
        DeferredCapture.merge(candidate, into: &item, matching: original, tags: Tags.defaults)
        #expect(item.pendingCapture == nil)
        #expect(item.title == "花火大会")
        #expect(item.tags == ["leisure"])
        #expect(item.seasons == [.season(.summer)])
        #expect(item.meta == original.meta && item.priority == original.priority && item.url == original.url)
        var different = candidate
        different.title = "別の結果"
        DeferredCapture.merge(different, into: &item, matching: original, tags: Tags.defaults)
        #expect(item.title == "花火大会")
    }

    @Test func rejectsStaleResults() {
        let original = sample()
        var item = original
        item.title = "自分で入力"
        DeferredCapture.merge(candidate, into: &item, matching: original, tags: Tags.defaults)
        #expect(item.title == "自分で入力" && item.tags.isEmpty)
        var replacement = sample()
        DeferredCapture.merge(candidate, into: &replacement, matching: original, tags: Tags.defaults)
        #expect(replacement.title == original.title)
    }

    @Test func keepsImageTitleAndExistingClassification() {
        var original = sample()
        original.url = nil
        original.tags = ["travel"]
        original.seasons = [.season(.spring)]
        original.title = "桜の名所"
        var item = original
        DeferredCapture.merge(candidate, into: &item, matching: original, tags: Tags.defaults)
        original.pendingCapture = nil
        #expect(item == original)
    }

    @Test func keepsSavedDraftWhenUncertain() {
        var original = sample()
        var item = original
        var uncertain = candidate
        uncertain.needsUserConfirmation = true
        DeferredCapture.merge(uncertain, into: &item, matching: original, tags: Tags.defaults)
        original.pendingCapture = nil
        #expect(item == original)
        let encoded = try? JSONEncoder().encode(item)
        #expect(encoded.map { !String(decoding: $0, as: UTF8.self).contains("pendingCapture") } == true)
    }
}

struct SharedInputTests {
    @MainActor @Test func photoMetadataDoesNotTriggerLookup() async {
        let item = NSExtensionItem()
        item.attributedTitle = NSAttributedString(string: "https://x.com/demo/status/123")
        item.attachments = [NSItemProvider(item: Data() as NSData, typeIdentifier: UTType.png.identifier),
                            NSItemProvider(object: "Picture" as NSString)]
        let input = await SharedInput.read([item])
        #expect(input.link == nil && input.image != nil)
        #expect(PostContext.soleSubject("📍喫茶青空がおすすめ") == "喫茶青空")
    }

    @MainActor @Test func socialCaptionFromTitleOrProvider() async throws {
        for raw in ["https://vt.tiktok.com/Abcd/", "https://www.instagram.com/reel/abcd/", "https://x.com/i/status/123"] {
            let item = NSExtensionItem()
            let provider = NSItemProvider(object: try #require(NSURL(string: raw)))
            let image = NSItemProvider(item: Data() as NSData, typeIdentifier: UTType.png.identifier)
            provider.suggestedName = "星浜花火大会"
            item.attachments = [provider, image]
            item.attributedTitle = NSAttributedString(string: "投稿者 (@example)")
            let input = await SharedInput.read([item])
            #expect(input.link?.absoluteString == raw)
            #expect(input.text == "星浜花火大会")
            #expect(input.preview != nil && input.image == nil)
            item.attributedTitle = NSAttributedString(string: "店名：喫茶青空")
            #expect(await SharedInput.read([item]).text.contains("喫茶青空"))
        }
    }

    @MainActor @Test func findsLinkInTextAndMergesExtensionItems() async throws {
        let first = NSExtensionItem()
        first.attributedContentText = NSAttributedString(string: "秋のカフェ特集")
        let second = NSExtensionItem()
        second.attachments = [NSItemProvider(object: "📍喫茶ひばり\nhttps://vt.tiktok.com/Abcd/" as NSString)]
        let input = await SharedInput.read([first, second])
        #expect(input.link?.host == "vt.tiktok.com")
        #expect(input.text == "秋のカフェ特集\n📍喫茶ひばり")
        #expect(input.image == nil)
        #expect(PostContext.markedSubject(input.text) == "喫茶ひばり")
    }

    @MainActor @Test func webLinkBeatsPreviewAndFileURLDoesNot() async throws {
        let item = NSExtensionItem()
        let image = NSItemProvider(item: Data() as NSData, typeIdentifier: UTType.png.identifier)
        item.attachments = [image, NSItemProvider(object: NSURL(fileURLWithPath: "/tmp/fixture.png"))]
        let photo = await SharedInput.read([item])
        #expect(photo.image != nil && photo.link == nil)
        item.attachments = [image, NSItemProvider(object: try #require(NSURL(string: "https://x.com/example/status/123")))]
        let link = await SharedInput.read([item])
        #expect(link.image == nil && link.link?.host == "x.com")
    }

    @Test func captionAndScreenshotNoise() {
        #expect(SharedInput.split("写真 https://localhost/a").link == nil)
        #expect(PostContext.grounded("Cafe 星浜", in: ["ＣＡＦＥ・星浜がおすすめ"]))
        #expect(!PostContext.grounded("架空のカフェ", in: ["東京カフェ巡り"]))
        #expect(!PostContext.grounded("新宿に行く", in: ["新宿に行く"]))
        #expect(PostContext.clean("Instagram").isEmpty)
        #expect(PostContext.clean("投稿者 (@demo)").isEmpty)
        #expect(PostContext.clean("投稿者 (@demo)\n喫茶青空") == "喫茶青空")
        #expect(PostContext.clean("Log in to Instagram").isEmpty)
        #expect(PostContext.clean("旅ノート on Instagram: “店名：東京喫茶”") == "店名：東京喫茶")
        #expect(PostContext.markedSubject("店名：東京喫茶 #カフェ") == "東京喫茶")
        #expect(PostContext.markedSubject("📍新宿店\n📍渋谷店") == nil)
        #expect(ScreenshotCapture.titles(["フォロー", "海辺のカフェ", "海辺のカフェ", "秋の夜市"]) == ["海辺のカフェ", "秋の夜市"])
    }
}

struct LinkIntentTests {
    @Test func bothEntryPointsShowOnlyReviewableDrafts() throws {
        let link = try #require(URL(string: "https://vt.tiktok.com/demo/"))
        var candidate = ItemCandidate.fallback(url: link)
        #expect(!candidate.isSocialSuggestion)
        candidate.readable = true
        for name in ["", "この商品", "この作品", "投稿を保存してね"] {
            candidate.title = name
            #expect(!candidate.isSocialSuggestion)
        }
        candidate.title = "星浜の温泉旅館"
        #expect(candidate.isSocialSuggestion && candidate.shouldConfirm)
        candidate.sourceURL = nil
        #expect(!candidate.isSocialSuggestion)
    }

    @Test func salvageOnlyGroundedSubjectFromSentence() {
        let decision = WishDecision(subject: "青空プリン", title: "絶対に青空プリンを買いたい", printedName: "架空店", intent: .buy)
        #expect(!decision.validForLink(["青空プリン"]))
        #expect(decision.reviewSubject(in: ["青空プリンが人気"]) == "青空プリン")
        #expect(decision.reviewSubject(in: ["別の投稿"]) == nil)
    }

    @Test func wishCanBeASkillOrOtherConcreteGoal() {
        for (subject, intent) in [("英会話", WishDecision.Intent.learn), ("部屋の模様替え", .other)] {
            let decision = WishDecision(subject: subject, title: subject, printedName: "", intent: intent)
            #expect(decision.validForLink([subject]))
            #expect(!decision.validForLink(["別の話題"]))
        }
        let unknown = WishDecision(subject: "英会話", title: "英会話", printedName: "", intent: .unknown)
        #expect(!unknown.validForLink(["英会話"]))
    }

    @Test func linksRequireEvidenceForBothParts() {
        let decision = WishDecision(subject: "ピザ", title: "石窯工房のピザ", printedName: "石窯工房", intent: .taste)
        #expect(decision.validForLink(["店名：石窯工房", "名物はピザ"]))
        #expect(!decision.validForLink(["ピザ"]))
        #expect(!decision.validForLink(["石窯工房"]))
        let invented = WishDecision(subject: "ピザ", title: "架空店のピザ", printedName: "", intent: .taste)
        #expect(!invented.validForLink(["ピザ"]))
        #expect(PostContext.soleSubject("店名：石窯工房\nピザ") == nil)
    }

    @Test func sameEvidenceProducesSameTitleAcrossInputs() throws {
        let lines = ["店名：石窯工房", "ピザ"]
        let image = ImageWish(lines: lines, labels: [:]).candidates(tags: Tags.defaults)
        for source in [SourceType.instagram, .tiktok, .youtube, .x] {
            let url = try #require(URL(string: "https://example.org/post"))
            let link = LinkMetadata(resolvedURL: url, sourceType: source, placeName: "石窯工房")
            let candidate = RuleBasedCandidate.make(metadata: link, memo: "", sharedText: lines.joined(separator: "\n"), allTags: Tags.defaults)
            #expect(candidate.title == "石窯工房のピザ")
            #expect(!candidate.shouldConfirm)
            #expect(candidate.title == image.first?.title)
            #expect(candidate.bestURL == url)
        }
    }

    @Test func recipeBeatsVideoFormat() throws {
        let url = try #require(URL(string: "https://youtube.com/shorts/AbC1D2E3f_4"))
        let link = LinkMetadata(resolvedURL: url, sourceType: .youtube, title: "ピザの作り方")
        let candidate = RuleBasedCandidate.make(metadata: link, memo: "", allTags: Tags.defaults)
        #expect(candidate.title == "手作りピザ")
        #expect(!candidate.shouldConfirm)
        #expect(candidate.tags == ["food"])
        #expect(candidate.bestURL == url)
        for source in [SourceType.youtube, .web] {
            let craft = LinkMetadata(resolvedURL: url, sourceType: source, title: "本棚の作り方")
            #expect(RuleBasedCandidate.make(metadata: craft, memo: "", allTags: Tags.defaults).tags != ["food"])
        }
    }
}

struct SocialMetadataTests {
    @MainActor @Test func restaurantCardWinsOverReview() async throws {
        let lines = ["【🏠店　　名】cafeao星浜店", "【📍住　　所】星浜町", "営業時間：朝から夕方", "ワッフルを注文", "クリームとの相性が抜群！"]
        let link = try #require(URL(string: "https://www.instagram.com/reel/DEMO123/"))
        let post = LinkMetadata(resolvedURL: link, sourceType: .instagram, description: lines.joined(separator: "\n"))
        let result = await CandidateGenerator.resolve(metadata: post, memo: "", caption: "", existingTags: Tags.defaults)
        #expect(result.title == "cafeao星浜店に行く")
        #expect(result.tags.contains("food"))
        #expect(!result.shouldConfirm)
        let image = ImageWish(lines: lines, labels: [:])
        var preview = try #require(image.candidates(tags: []).first)
        #expect(preview.title == result.title)
        preview.sourceURL = link
        #expect(preview.isSocialSuggestion)
        preview.title = "別の店に行く"
        #expect(!preview.isSocialSuggestion)
        #expect(!ScreenshotCapture.compactTitle("クリームとの相性が抜群"))
        #expect(!ScreenshotCapture.compactTitle("もちもちの生地がたまらない"))
    }

    @Test func visitRequiresOneShopAndLocationContext() {
        #expect(PostContext.shopTitle("店舗名：喫茶 星浜\n営業時間：10時") == "喫茶 星浜")
        #expect(PostContext.shopTitle("【店 名】青空\n【店 名】若葉\n住所：港町") == nil)
        #expect(PostContext.shopTitle("店名：@user\n住所：港町") == nil)
        #expect(PostContext.shopTitle("店名：珈琲屋\nパンケーキ") == nil)
        #expect(PostContext.shopTitle("【店名】星浜カフェのパンケーキ専門店中央駅前店\n住所：港町") == "星浜カフェのパンケーキ専門店中央駅前店")
    }

    @Test func visitEvidenceIsIndependentOfLayout() {
        for text in [
            "🔖 店　舗 名｜喫茶 星浜\n所 在 地：海辺町",
            "[Shop Name] 喫茶 星浜\nHours: 8:00–18:00",
            "【店名】\n喫茶 星浜\n【所在地】\n海辺町",
            "店名：喫茶 星浜\n海辺駅から徒歩5分",
            "📍喫茶 星浜\n10:00〜17:30",
            "店舗名：喫茶 星浜\n住所：海辺区\n店名：喫茶星浜"
        ] {
            #expect(PostContext.shopTitle(text)?.replacingOccurrences(of: " ", with: "") == "喫茶星浜")
            #expect(PostContext.shopTitle(text + "\n住所：港町\n営業時間：昼のみ\n陶芸を体験できる")?.replacingOccurrences(of: " ", with: "") == "喫茶星浜に行く")
        }
        for notice in ["スタッフ募集", "臨時休業\n名物はピザ", "店舗からのお知らせ", "見学できません", ""] {
            #expect(PostContext.shopTitle(notice + "\n店名：喫茶 星浜\n住所：海辺区\n営業時間：昼のみ") == "喫茶 星浜")
        }
        for purpose in ["パスタのレシピ", "オンラインストア限定", "📍別のお店", "週末のカフェ3選"] {
            #expect(PostContext.shopTitle(purpose + "\n店名：喫茶 星浜\n住所：海辺区") == nil)
        }
    }

    @Test func venueOutranksTransitAndPromotionalQuotes() {
        let hotel = "温泉旅行ならここ！📍 HOTEL THE HIGHLAND RESORT, a collection ■アクセス 「青空」駅から「星浜」駅へ"
        #expect(PostContext.featuredVenue(hotel)?.title == "THE HIGHLAND RESORT")
        #expect(PostContext.featuredVenue(hotel)?.intent == .stay)
        #expect(PostContext.featuredVenue("「秘密のテーマパーク」のような「星浜茶屋（ほしはま）港店」！")?.title == "星浜茶屋（ほしはま）港店")
        let menu = "人気の「抹茶パフェ」を紹介\n喫茶青空 海岸店\n@demo"
        #expect(PostContext.featuredVenue(menu)?.title == "喫茶青空 海岸店の抹茶パフェ")
        #expect(ImageWish(lines: menu.components(separatedBy: .newlines), labels: [:]).candidates(tags: []).first?.title == "喫茶青空 海岸店の抹茶パフェ")
        #expect(PostContext.featuredVenue("📍東口店 📍西口店") == nil)
        #expect(PostContext.featuredVenue("アクセスは「渋谷」駅から") == nil)
    }

    @Test func publicEmbedCaptionsAreReadable() throws {
        let post = try #require(URL(string: "https://www.tiktok.com/@demo/video/123"))
        let raw = #"{"title":" ","html":"<section><a>@demo</a>星浜花火大会<a>#花火</a></section>"}"#
        #expect(MetadataFetcher.parseOEmbed(Data(raw.utf8), for: post)?.description == "星浜花火大会")
        let link = try #require(URL(string: "https://x.com/i/status/123"))
        let tweet = #"{"html":"<p>今度の週末<br/>店名：喫茶青空</p>"}"#
        let body = try #require(MetadataFetcher.parseOEmbed(Data(tweet.utf8), for: link)?.description)
        #expect(PostContext.markedSubject(body) == "喫茶青空")
    }

    @MainActor @Test func usesExplicitVenueWithoutFetchingPage() async throws {
        let link = try #require(URL(string: "https://www.instagram.com/reel/DEMO123/"))
        let item = NSExtensionItem()
        item.attributedTitle = NSAttributedString(string: "投稿者 (@demo)")
        item.attributedContentText = NSAttributedString(string: "店名：喫茶ひばり\n" + link.absoluteString)
        let input = await SharedInput.read([item])
        #expect(input.text == "店名：喫茶ひばり")
        let result = await CandidateGenerator.make(url: link, sharedText: input.text, existingTags: Tags.defaults)
        #expect(result.title == "喫茶ひばり")
        #expect(result.tags == ["food"])
        #expect(result.bestURL == link)
        #expect(!result.shouldConfirm)
    }

    @Test func normalizedPostRoutes() throws {
        for raw in ["youtu.be/AbC1D2E3f_4?si=private", "www.youtube.com/shorts/AbC1D2E3f_4?feature=share",
                    "m.youtube.com/watch?list=private&v=AbC1D2E3f_4&t=35"] {
            let url = try #require(URL(string: "https://" + raw))
            #expect(MetadataFetcher.publicPostURL(url)?.absoluteString == "https://www.youtube.com/watch?v=AbC1D2E3f_4")
            #expect(MetadataFetcher.oEmbedURL(for: url)?.absoluteString.contains("private") == false)
        }
        for path in ["p/AbC123", "reel/AbC123", "reels/AbC123"] {
            let url = try #require(URL(string: "https://www.instagram.com/\(path)/?igsh=private"))
            #expect(MetadataFetcher.publicPostURL(url)?.query == nil)
            #expect(MetadataFetcher.publicPostURL(url)?.lastPathComponent == "AbC123")
            #expect(MetadataFetcher.oEmbedURL(for: url) == nil)
        }
        for raw in ["https://youtube.com.example.org/watch?v=AbC1D2E3f_4", "https://x.com/example",
                    "https://www.instagram.com/accounts/login/", "https://www.tiktok.com/@user"] {
            let url = try #require(URL(string: raw))
            #expect(MetadataFetcher.publicPostURL(url) == nil)
        }
    }

    @Test func postDataDoesNotIncludeAuthorOrFooter() throws {
        let url = try #require(URL(string: "https://x.com/example/status/123/photo/1?s=20"))
        #expect(MetadataFetcher.oEmbedURL(for: url)?.host == "publish.x.com")
        let json = #"{"author_name":"投稿者","html":"<blockquote><p lang='ja'>星浜花火大会 &amp; 夜市</p>投稿者</blockquote><script>ignored</script>"}"#
        let info = try #require(MetadataFetcher.parseOEmbed(Data(json.utf8), for: url))
        #expect(info.description == "星浜花火大会 & 夜市")
        #expect(info.title == nil)
        let tt = try #require(URL(string: "https://www.tiktok.com/@demo/video/12345?is_from_webapp=1"))
        #expect(MetadataFetcher.parseOEmbed(Data(#"{"title":"喫茶室の朝"}"#.utf8), for: tt)?.description == "喫茶室の朝")
        let page = #"</head><script>{"itemStruct":{"id":"789","desc":"別の動画"},"itemStruct":{"id":"12345","desc":"店名：喫茶青空\n東京"}}</script>"#
        #expect(MetadataFetcher.parseHead(page, baseURL: tt).description == "店名：喫茶青空\n東京")
    }

    @Test func instagramCardAndVideo() throws {
        let url = try #require(URL(string: "https://www.instagram.com/reel/abc/"))
        let html = #"<meta content="&#x661F;浜の夏 &amp; 夏祭り" name="twitter:description"><link rel="canonical" href="/accounts/login/"></head>"#
        let head = MetadataFetcher.parseHead(html, baseURL: url)
        #expect(head.description == "星浜の夏 & 夏祭り")
        #expect(head.canonical == nil)
        let video = try #require(URL(string: "https://youtu.be/AbC1D2E3f_4"))
        #expect(MetadataFetcher.parseOEmbed(Data(#"{"title":"秋の京都"}"#.utf8), for: video)?.title == "秋の京都")
    }
}

struct ImageWishTests {
    @Test func suppressRawProseAndPickShortSubjects() {
        let prose = ["これは週末にみんなで行ってみたいところ", "投稿を保存して後でチェック", "いいね 9876件"]
        #expect(suggestions(prose, labels: [:]).isEmpty)
        #expect(suggestions(prose).first?.title == "ピザ")
        let names = suggestions(["毎年行っている「星浜花火大会」が今年も開催されるので忘れずに保存", "会場：駅から徒歩10分"], labels: [:])
        #expect(names.first?.title == "星浜花火大会")
        #expect(names.allSatisfy { $0.title.count <= 20 })
        let body = "絶対に食べたい美味しいプリン"
        let model = ImageWish.Reading(subject: body, detail: "", intent: .taste)
        #expect(!suggestions([body], labels: [:], model: model).contains { $0.title == body })
        #expect(!ScreenshotCapture.compactTitle("喫茶青空\n自家製プリン"))
        #expect(PostContext.draft("喫茶つばきの自家製プリンがおすすめ！", tags: Tags.defaults)?.title == "喫茶つばきの自家製プリン")
        #expect(PostContext.draft("Log in to Instagram", tags: Tags.defaults) == nil)
    }

    @Test func directPhotoTitleUsesVisibleEvidence() {
        let photo = ImageWish(lines: [], labels: [:])
        let meal = WishDecision(subject: "ピザ", title: "ピザ", printedName: "", intent: .taste)
        let choices = photo.photoCandidates(meal, tags: Tags.defaults)
        #expect(choices.first?.title == "ピザ")
        #expect(choices.first?.shouldConfirm == true)
        let named = WishDecision(subject: "ピザ", title: "石窯工房のピザ", printedName: "石窯工房", intent: .taste)
        #expect(photo.photoCandidates(named, tags: Tags.defaults).isEmpty)
        let post = ImageWish(lines: ["石窯工房", "焼きたてピザ"], labels: [:])
        #expect(post.photoCandidates(named, tags: Tags.defaults).first?.title == named.title)
    }

    @Test func directPhotoKeepsSubjectAndIntentSeparate() {
        let photo = ImageWish(lines: [], labels: [:])
        let recipe = WishDecision(subject: "ピザ", title: "手作りピザ", printedName: "", intent: .cook)
        #expect(photo.photoCandidates(recipe, tags: Tags.defaults).first?.title == "手作りピザ")
        let meal = WishDecision(subject: "ピザ", title: "焼きたてピザ", printedName: "", intent: .taste)
        #expect(photo.photoCandidates(meal, tags: Tags.defaults).map(\.title) == ["焼きたてピザ", "手作りピザ"])
        for subject in ["", "  ", "パスタ"] {
            let mismatch = WishDecision(subject: subject, title: "手作りピザ", printedName: "", intent: .cook)
            #expect(photo.photoCandidates(mismatch, tags: Tags.defaults).isEmpty)
        }
    }

    @Test func directPhotoRejectsUnsupportedNamesAndSentences() {
        let photo = ImageWish(lines: [], labels: [:])
        for title in ["京都の清水寺", "美味しいピザを食べたい", "フォロー", ""] {
            let answer = WishDecision(subject: title, title: title, printedName: "", intent: .visit)
            #expect(photo.photoCandidates(answer, tags: Tags.defaults).isEmpty)
        }
    }

    @MainActor @Test(.enabled(if: ImageWish.directAvailable))
    func compareOnDeviceImageRoutes() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 1400), format: format)
        let cases = [("星浜花火大会", "星浜花火大会"), ("石窯工房\n名物のピザ", "石窯工房のピザ"),
                     ("ピザのレシピ\n材料 小麦粉、チーズ\n作り方 生地を焼く", "手作りピザ")]
        var directResults = 0
        for round in 0..<3 {
            for (index, pair) in cases.enumerated() {
                let image = try #require(renderer.image { context in
                    UIColor.white.setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 900, height: 1400))
                    (pair.0 as NSString).draw(at: CGPoint(x: 60, y: 350),
                        withAttributes: [.font: UIFont.boldSystemFont(ofSize: 60), .foregroundColor: UIColor.black])
                }.cgImage)
                let modes: [ScreenshotCapture.Mode] = (index + round).isMultiple(of: 2)
                    ? [.direct, .legacy] : [.legacy, .direct]
                for mode in modes {
                    let start = ContinuousClock.now
                    let answer = await ScreenshotCapture.analyze(image, tags: Tags.defaults, mode: mode)
                    let elapsed = start.duration(to: .now)
                    if mode == .direct && !answer.isEmpty { directResults += 1 }
                    print("image benchmark", round, index, mode, elapsed, "exact", answer.first?.title == pair.1,
                          "empty", answer.isEmpty)
                }
            }
        }
        #expect(directResults > 0)
    }

    private func suggestions(_ lines: [String], labels: [String: Float] = ["pizza": 0.83],
                             model: ImageWish.Reading? = nil) -> [ItemCandidate] {
        ImageWish(lines: lines, labels: labels).candidates(tags: Tags.defaults, model: model)
    }

    @Test func sameDishDifferentReasonsToSave() {
        let plain = suggestions([])
        #expect(plain.first?.title == "ピザ")
        #expect(plain.first?.tags == ["food"])
        #expect(plain.contains { $0.title == "手作りピザ" })
        let recipe = suggestions(["フォロー中", "おうちピザの作り方", "材料 2人分"])
        #expect(recipe.first?.title == "手作りピザ")
        let restaurant = suggestions(["店名：窯焼き工房", "ランチ"])
        #expect(restaurant.first?.title == "窯焼き工房のピザ")
        #expect(restaurant.first?.tags == ["food"])
        #expect(suggestions(["店名：石窯工房", "ランチのピザ"]).first?.title == "石窯工房のピザ")
    }

    @Test func appearanceCannotInventPlaceOrPerson() {
        let coast = suggestions([], labels: ["ocean": 0.66, "sky": 0.99])
        #expect(coast.first?.title == "海辺の散歩")
        #expect(coast.first?.tags.contains("travel") == true)
        #expect(suggestions([], labels: ["adult": 0.99, "beach": 0.12]).isEmpty)
        let falseName = ImageWish.Reading(subject: "架空レストラン", detail: "マルゲリータ", intent: .taste)
        #expect(suggestions(["フォロー"], model: falseName).first?.title == "ピザ")
    }

    @Test func groundedLocationAndSeason() {
        let reading = ImageWish.Reading(subject: "嵐山", detail: "", intent: .visit)
        let options = suggestions(["京都・嵐山", "秋の紅葉"], labels: ["forest": 0.7], model: reading)
        #expect(options.first?.title == "嵐山の紅葉")
        #expect(options.first?.seasons == [.season(.fall)])
        #expect(options.allSatisfy { $0.title.count <= 30 && $0.tags.count <= 3 && !$0.title.hasSuffix("たい") })
    }

    @Test func menuAndVenueCanBothMatter() {
        let reading = ImageWish.Reading(subject: "喫茶つばき", detail: "自家製プリン", intent: .taste)
        let options = suggestions(["喫茶つばき", "自家製プリンがおすすめ"], labels: [:], model: reading)
        #expect(options.first?.title == "喫茶つばきの自家製プリン")
        #expect(options.contains { $0.title == "喫茶つばき" })
    }
}

struct URLSafetyTests {
    @Test func rejectsLocalAndAmbiguousAddresses() {
        let hosts = ["localhost", "localhost.", "a.localhost", "a.localhost.", "a.local", "a.internal",
                     "127.0.0.1", "127.0.0.1.", "10.2.3.4", "172.16.0.1", "172.31.255.255",
                     "192.168.1.1", "169.254.169.254", "0.0.0.0", "100.64.0.1", "224.0.0.1",
                     "127.1", "2130706433", "0x7f000001", "0177.0.0.1", "127.000.0.1",
                     "999.1.1.1", "[::1]", "[::]", "[fc00::1]", "[fd12::1]", "[fe80::1]",
                     "[fe90::1]", "[fec0::1]", "[ff02::1]", "[::ffff:127.0.0.1]",
                     "[::ffff:192.168.1.1]", "[::ffff:7f00:1]", "[fe80::1%25en0]"]
        for host in hosts {
            #expect(URLSafety.normalized("https://\(host)/") == nil, "Must reject \(host)")
        }
        #expect(URLSafety.normalized("file:///etc/passwd") == nil)
    }

    @Test func permitsPublicAddressesAndOrdinaryFCFDHosts() {
        for host in ["example.com", "fc.example.com", "fd.example.com", "fda.gov", "example.com.",
                     "8.8.8.8", "172.15.1.1", "172.32.1.1", "[2606:4700:4700::1111]",
                     "[::ffff:8.8.8.8]"] {
            #expect(URLSafety.normalized("https://\(host)/") != nil, "Must allow \(host)")
        }
    }
}

// All requests are intercepted; these integration tests never resolve DNS or
// contact a website. Serial execution keeps cancellation observations isolated.
@Suite(.serialized)
struct MetadataFetcherTests {
    private func fetch(_ path: String, timeout: TimeInterval = 1) async -> LinkMetadata {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MetadataURLProtocol.self]
        return await MetadataFetcher.fetch(URL(string: "https://metadata.example\(path)")!,
                                           configuration: config, timeout: timeout)
    }

    private func expectStopped() async {
        let deadline = Date().addingTimeInterval(1)
        while MetadataURLProtocol.stoppedCount == 0, Date() < deadline { await Task.yield() }
        #expect(MetadataURLProtocol.stoppedCount > 0)
    }

    @Test func expandsSocialShortLinksAndKeepsPostIdentity() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MetadataURLProtocol.self]
        for (raw, host) in [("https://vt.tiktok.com/short-demo/?tracker=1", "www.tiktok.com"),
                            ("https://www.instagram.com/share/demo/?tracker=1", "www.instagram.com"),
                            ("https://t.co/demo?tracker=1", "twitter.com")] {
            MetadataURLProtocol.reset()
            let url = try #require(URL(string: raw))
            let metadata = await MetadataFetcher.fetch(url, configuration: config)
            #expect(metadata.resolvedURL.host == host)
            #expect(metadata.description == "海の見えるお店")
            #expect(!MetadataURLProtocol.requestedURLs.contains { $0.absoluteString.contains("tracker") })
        }
    }

    @Test func parsesOGPAndResolvesCanonicalAgainstFinalURL() async {
        let meta = await fetch("/redirect/0")
        #expect(meta.resolvedURL.path == "/page/final")
        #expect(meta.title == "海辺のカフェ")
        #expect(meta.description == "海の見えるお店")
        #expect(meta.siteName == "Cafe")
        #expect(meta.canonical?.absoluteString == "https://metadata.example/page/canonical")
    }

    @Test func rejectsUnsafeCanonicalWithoutLosingTitle() async {
        let meta = await fetch("/unsafe-canonical")
        #expect(meta.title == "Public page")
        #expect(meta.canonical == nil)
    }

    @Test func preservesResolvedMapsPlaceWhenFinalPageIsNotHTML() async {
        let meta = await fetch("/maps-binary-redirect")
        #expect(meta.sourceType == .googleMaps)
        #expect(meta.placeName == "ResolvedCafe")
        #expect(meta.resolvedURL.host == "www.google.com")
        #expect(meta.title == nil)
    }

    @Test func retainsMapsAndYouTubeMetadata() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MetadataURLProtocol.self]
        let maps = await MetadataFetcher.fetch(URL(string: "https://www.google.com/maps/place/Cafe")!, configuration: config)
        #expect(maps.sourceType == .googleMaps)
        #expect(maps.placeName == "Cafe")
        let youtube = await MetadataFetcher.fetch(URL(string: "https://www.youtube.com/watch?v=test")!, configuration: config)
        #expect(youtube.sourceType == .youtube)
        #expect(youtube.title == "海辺のカフェ")
    }

    @Test func blocksUnsafeRedirectsForOrdinaryURLs() async {
        MetadataURLProtocol.reset()
        for path in ["/private-redirect", "/ipv6-redirect", "/scheme-redirect"] {
            let meta = await fetch(path)
            #expect(meta.title == nil)
            #expect(meta.resolvedURL.path == path)
        }
        #expect(MetadataURLProtocol.requestedURLs.allSatisfy(URLSafety.isSafe))
        #expect(MetadataURLProtocol.requestedURLs.count == 3)
    }

    @Test func permitsFiveRedirectsAndRejectsTheSixth() async {
        MetadataURLProtocol.reset()
        let five = await fetch("/hops/5")
        #expect(five.title == "海辺のカフェ")
        #expect(MetadataURLProtocol.requestedURLs.count == 6)
        MetadataURLProtocol.reset()
        let six = await fetch("/hops/6")
        #expect(six.title == nil)
        #expect(MetadataURLProtocol.requestedURLs.count == 6)
    }

    @Test func capsRetainedHTMLWhenRangeIsIgnored() async {
        let meta = await fetch("/oversized")
        #expect(meta.title == "Bounded page")
        #expect(meta.canonical == nil) // The canonical tag lies beyond the cap.
        #expect(MetadataFetcher.maxHTMLBytes == 256 * 1024)
    }

    @Test func stopsAtHeadAndDoesNotWaitForBody() async {
        MetadataURLProtocol.reset()
        let meta = await fetch("/endless-body", timeout: 0.2)
        #expect(meta.title == "Head complete")
        await expectStopped()
    }

    @Test func deadlineStopsAnActiveStreamAndReturnsFallback() async {
        MetadataURLProtocol.reset()
        let start = Date()
        let meta = await fetch("/slow-stream", timeout: 0.12)
        #expect(meta.title == nil)
        #expect(Date().timeIntervalSince(start) < 1)
        await expectStopped()
        #expect(MetadataFetcher.requestTimeout == 6)
    }

    @Test func cancellationStopsTheUnderlyingRequest() async {
        MetadataURLProtocol.reset()
        let task = Task { await fetch("/slow-stream", timeout: 3) }
        let deadline = Date().addingTimeInterval(1)
        while MetadataURLProtocol.requestedURLs.isEmpty, Date() < deadline { await Task.yield() }
        #expect(!MetadataURLProtocol.requestedURLs.isEmpty)
        task.cancel()
        let meta = await task.value
        #expect(meta.title == nil)
        await expectStopped()
    }

    @Test func unsafeInputMakesNoRequestAndFailuresKeepOriginalURL() async {
        MetadataURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MetadataURLProtocol.self]
        let unsafe = URL(string: "http://[::1]/")!
        let meta = await MetadataFetcher.fetch(unsafe, configuration: config)
        #expect(meta.resolvedURL == unsafe)
        #expect(meta.title == nil)
        #expect(MetadataURLProtocol.requestedURLs.isEmpty)
        for path in ["/binary", "/error", "/network-error"] {
            let failed = await fetch(path)
            #expect(failed.title == nil)
            #expect(failed.resolvedURL.path == path)
        }
    }
}

private final class MetadataURLProtocol: URLProtocol, @unchecked Sendable {
    private static let stateLock = NSLock()
    private static var urls: [URL] = []
    private static var stops = 0
    static var requestedURLs: [URL] { stateLock.withLock { urls } }
    static var stoppedCount: Int { stateLock.withLock { stops } }
    static func reset() { stateLock.withLock { urls = []; stops = 0 } }
    private let cancellationLock = NSLock()
    private var cancelled = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.stateLock.withLock { Self.urls.append(url) }
        let path = url.path
        var location: String?
        if url.host == "vt.tiktok.com" { location = "https://www.tiktok.com/@demo/video/123?tracker=1" }
        if path == "/share/demo" { location = "https://www.instagram.com/reel/abc/?tracker=1" }
        if url.host == "t.co" { location = "https://x.com/demo/status/123" }
        if path == "/redirect/0" { location = "https://metadata.example/page/final" }
        if path == "/maps-binary-redirect" { location = "https://www.google.com/maps/place/ResolvedCafe" }
        if path == "/private-redirect" { location = "http://127.0.0.1/secret" }
        if path == "/ipv6-redirect" { location = "http://[fe80::1]/secret" }
        if path == "/scheme-redirect" { location = "file:///etc/passwd" }
        if path.hasPrefix("/hops/"), let hops = Int(path.split(separator: "/").last!), hops > 0 {
            location = "https://metadata.example/hops/\(hops - 1)"
        }
        if let location {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": location])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: location)!), redirectResponse: response)
            return
        }
        if path == "/network-error" {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: path == "/error" ? 503 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: [
                                        "Content-Type": (path == "/binary" || path.hasSuffix("/ResolvedCafe")) ? "application/octet-stream" : "text/html"
                                       ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if path == "/slow-stream" {
            sendStream()
            return
        }
        let html: String
        switch path {
        case "/unsafe-canonical": html = "<head><title>Public page</title><link rel='canonical' href='http://[::1]/'></head>"
        case "/oversized": html = "<head><title>Bounded page</title>" + String(repeating: " ", count: MetadataFetcher.maxHTMLBytes) + "<link rel='canonical' href='/too-late'></head>"
        case "/endless-body": html = "<head><title>Head complete</title></head>"
        default: html = "<head><title>Title</title><meta property='og:title' content='海辺のカフェ'><meta property='og:description' content='海の見えるお店'><meta property='og:site_name' content='Cafe'><link rel='canonical' href='canonical'></head>"
        }
        client?.urlProtocol(self, didLoad: Data(html.utf8))
        if path != "/endless-body" { client?.urlProtocolDidFinishLoading(self) }
    }

    private func sendStream() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { [weak self] in
            guard let self, !self.cancellationLock.withLock({ self.cancelled }) else { return }
            self.client?.urlProtocol(self, didLoad: Data("<title>Unfinished".utf8))
            self.sendStream()
        }
    }

    override func stopLoading() {
        cancellationLock.withLock { cancelled = true }
        Self.stateLock.withLock { Self.stops += 1 }
    }
}

struct QuotedSubjectTests {
    @MainActor @Test func quotedNamesStayTraceable() {
        let text = "商店街の喫茶あおばで桃のプリン。"
        func title(_ name: String, _ detail: String = "") -> String? {
            CandidateGenerator.quotedTitle(.init(subject: name, detail: detail, intent: .taste), text: text)
        }
        #expect(title("喫茶あおば", "桃のプリン") == "喫茶あおばの桃のプリン")
        #expect(title("喫茶あおば", "新作パフェ") == "喫茶あおば")
        #expect(title("喫茶あおば西口店") == nil)
        #expect(title("商店街", "あおば") == "商店街")
        #expect(title("喫茶あおばで桃のプリン。") == nil)
    }

    @Test func dishIsNotAVenue() {
        #expect(!ImageWish.canPair("ピザ", with: "プリン"))
        #expect(!ImageWish.canPair("焼き菓子", with: "投稿アカウント"))
    }
}

struct WebSubjectTests {
    @Test func japaneseLegacyPageWithIncompleteTail() throws {
        let page = "<meta charset=Shift_JIS><title>温泉宿</title>あ"
        let bytes = try #require(page.data(using: .shiftJIS))
        #expect(MetadataFetcher.webPage(bytes.dropLast(), charset: nil).contains("温泉宿"))
        let euc = try #require("季節の果物".data(using: .japaneseEUC))
        #expect(MetadataFetcher.webPage(euc, charset: "EUC-JP") == "季節の果物")
    }

    @Test func subjectFromGraphRequiresHeadingAndRejectsLists() {
        let first = #"{"@type":"Product","name":"白いスピーカー"}"#
        let second = #"{"@type":"Product","name":"黒いスピーカー"}"#
        func extract(_ body: String) -> String? {
            let html = "<script type='application/ld+json'>" + body + "</script>"
            return MetadataFetcher.pageSubject(html, title:"白いスピーカー・黒いスピーカー")?.name
        }
        #expect(extract("{\"@graph\":[\(first)]}") == "白いスピーカー")
        #expect(extract("{\"mainEntity\":\(first)}") == "白いスピーカー")
        #expect(extract("[\(first),\(second)]") == nil)
        #expect(extract("{\"itemListElement\":[\(first)]}") == nil)
        #expect(extract(#"{"@type":"Product","name":"別の商品"}"#) == nil)
        #expect(extract("not JSON") == nil)
    }

    @MainActor @Test func unambiguousSubjectAvoidsPublisher() {
        let url = URL(string:"https://example.org/p")!
        var md = LinkMetadata(resolvedURL:url, sourceType:.web, title:"空色の花瓶｜器の通販", siteName:"器の通販")
        md.subject = PageSubject(name:"空色の花瓶",tag:"shopping")
        #expect(CandidateGenerator.pageTitle(md)?.name == "空色の花瓶")
        md.sourceType = .instagram
        #expect(CandidateGenerator.pageTitle(md) == nil)
    }

    @MainActor @Test func repeatedPublisherIsNotEvidenceOfTheSubject() {
        let md = LinkMetadata(resolvedURL: URL(string: "https://example.org/detail")!, sourceType: .web,
                              title: "星空の旅｜青空文庫シリーズ", description: "青空文庫シリーズ最新刊です")
        #expect(CandidateGenerator.pageTitle(md) == nil)
    }

    @MainActor @Test func openingHoursAreNotTheVenue() {
        let md = LinkMetadata(resolvedURL: URL(string: "https://example.org/hours")!, sourceType: .web,
                              title: "営業時間｜森のホテル", description: "営業時間の案内", siteName: "森のホテル")
        #expect(CandidateGenerator.pageTitle(md) == nil)
    }

    @Test func specificVisualBreaksCategoryTies() {
        func title(_ labels: [String:Float]) -> String? { ImageWish(lines:[],labels:labels).visual?.subject }
        #expect(title(["ice_cream":0.85,"dessert":0.85]) == "アイスクリーム")
        #expect(title(["bread":0.8,"croissant":0.8]) == "クロワッサン")
        #expect(title(["adult":0.99,"guitar":0.41]) == nil)
        #expect(title(["guitar":0.81]) == "ギター")
        #expect(!ImageWish.canPair("チョコレート", with:"スイーツ"))
    }
}

struct RecipeIntentTests {
    @MainActor @Test func recipeAndRestaurantAreDistinct() async throws {
        let url = try #require(URL(string: "https://example.org/details"))
        for (kind, expected) in [("Recipe", "手作りかぼちゃスープ"), ("Restaurant", "かぼちゃスープ")] {
            let page = """
            <title>かぼちゃスープ</title><script type="application/ld+json">
            {"@type":"\(kind)","name":"かぼちゃスープ"}
            </script>
            """
            let md = MetadataFetcher.withHead(LinkMetadata(resolvedURL:url,sourceType:.web),
                                              data:Data(page.utf8),charset:nil)
            let item = await CandidateGenerator.resolve(metadata:md,memo:"",caption:"",existingTags:Tags.defaults)
            #expect(item.title == expected)
            #expect(item.tags.contains("food"))
            #expect(item.bestURL == url)
        }
        #expect(CandidateGenerator.recipeTitle("手作りアップルパイのレシピ") == "手作りアップルパイ")
    }
}
