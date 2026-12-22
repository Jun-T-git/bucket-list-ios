import Testing
import UIKit
import AVFoundation
@testable import Wishes

struct RecapTests {
    private func wish(_ id: Int, month: Int = 6, year: Int = 2026, done: Bool = true, media: String? = nil) -> BucketItem {
        var item = BucketItem(id: id, title: "海辺で朝ごはん", priority: .top, seasons: [], tags: [], meta: "",
            done: done, doneAt: Clock.calendar.date(from: DateComponents(year: year, month: month, day: 1)),
            via: nil, url: nil, savedAt: "")
        item.memoryID = media
        return item
    }

    @MainActor @Test func movieLogoFinishesWithBothSparkles() throws {
        let image = try #require(WishesMark.movieFrame(seconds: 1.5))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        var gold = 0, peach = 0
        for y in 0..<(image.height / 3) {
            for x in (image.width / 2)..<image.width {
                let i = (y * image.width + x) * 4
                guard bytes[i] > 225, bytes[i + 3] > 240 else { continue }
                if bytes[i + 1] > 175 && bytes[i + 2] < 100 { gold += 1 }
                if bytes[i + 1] < 175 && bytes[i + 2] > 100 { peach += 1 }
            }
        }
        #expect(gold > 10)
        #expect(peach > 10)
    }

    @Test func galleryFitsEverySelectionOnOneWall() {
        let wall = CGRect(x: 10, y: 10, width: 700, height: 1060)
        for count in 6...Recap.limit {
            let cells = (0..<count).map { RecapMovie.galleryTile($0, count: count) }
            for (i, cell) in cells.enumerated() {
                #expect(wall.contains(cell))
                #expect(cell.width >= 169 && cell.height >= 205)
                #expect(!cells.prefix(i).contains { $0.intersects(cell) })
            }
        }
    }

    @Test func periodIsIndependentOfPickedDetails() throws {
        let all = Recap((1...50).map { wish($0, media: $0 <= 5 ? "photo-\($0)" : nil) } + [
            wish(51, month: 5, media: "outside"), wish(52, done: false), wish(53, month: 7)])
        var draft = RecapDraft()
        let day = Clock.calendar.startOfDay(for: try #require(wish(1).doneAt))
        let last = try #require(Clock.calendar.date(byAdding: .day, value: 29, to: day))
        draft.period = day...last
        draft.mode = .manual
        draft.manual = [1, 2, 3, 4, 5, 51, 52, 53]
        for style in Recap.Style.allCases {
            draft.style = style
            #expect(draft.film(from: all).caption == "叶えたWish  50件")
        }
        draft.showsTotal = false
        let privateFilm = draft.film(from: all)
        #expect(privateFilm.items.map(\.id) == [1, 2, 3, 4, 5])
        #expect(privateFilm.periodTotal == 50)
        #expect(privateFilm.range == "2026.06")
        #expect(privateFilm.caption.isEmpty)
        draft.showsTotal = true
        draft.titles = false
        for mode in Recap.Mode.allCases {
            draft.mode = mode
            let film = draft.film(from: all)
            #expect(film.items == privateFilm.items)
            #expect(film.periodTotal == 50)
            #expect(film.visualTrack != privateFilm.visualTrack)
            #expect(film.caption == "叶えたWish  50件")
        }
    }

    @Test func singleMonthIncludesLastEveningAndExcludesNextMonth() throws {
        let calendar = Clock.calendar
        let day = calendar.startOfDay(for: try #require(wish(1).doneAt))
        let tomorrow = try #require(calendar.date(byAdding: .month, value: 1, to: day))
        var late = wish(2), next = wish(3)
        late.doneAt = tomorrow.addingTimeInterval(-1)
        next.doneAt = tomorrow
        let all = Recap([wish(1), late, next])
        var draft = RecapDraft()
        draft.period = day...day
        #expect(draft.film(from: all).items.map(\.id) == [1, 2])
        #expect(draft.film(from: all).range == "2026.06")
        draft.period = day.addingTimeInterval(-86400)...day.addingTimeInterval(-86400)
        #expect(draft.film(from: all).items.isEmpty)
        draft.period = nil
        #expect(draft.film(from: all).periodTotal == 3)
    }

    @Test func orderRangeAndManual() {
        let all = Recap([wish(2, month: 7), wish(1), wish(4, year: 2025), wish(5, done: false), wish(0)])
        #expect(all.items.map(\.id) == [4, 0, 1, 2])
        #expect(all.picks(.manual).isEmpty)
        #expect(all.picks(.manual, manual: [2, 5, 4]).map(\.id) == [4, 2])
        #expect(all.range == "2025.06  –  2026.07")
        #expect(all.picks(.media).isEmpty)
        #expect(all.picks(.auto).count == 4)
        #expect(Recap([wish(0)]).range == "2026.06")
    }

    @Test func automaticBalancesMonthsAndHonorsManualChoices() {
        let burst = (1...30).map { wish($0, month: 1, media: "day-\($0)") }
        let other = (2...12).map { wish(30+$0, month: $0, media: "month-\($0)") }
        let all = Recap(burst + other)
        let picks = all.picks(.auto)
        #expect(picks.count == 20)
        #expect(picks.filter { $0.id <= 30 }.count == 9)
        #expect(Set(picks.compactMap { $0.doneAt.map(Recap.month) }).count == 12)
        #expect(picks.last?.id == 42)
        #expect(picks == Recap(Array(all.items.reversed())).picks(.auto))
        #expect(picks == picks.sorted { $0.id < $1.id })
        #expect(all.picks(.manual, manual: [1, 2, 3]).map(\.id) == [1, 2, 3])
        #expect(Recap.Mode.allCases.map(\.rawValue) == ["おまかせ", "写真・動画のみ", "自分で選ぶ"])
    }

    @Test func longAwaitedWishCanBeatAnExtraPhoto() {
        var list = (1...14).map { wish($0, media: "p-\($0)") }
        for i in list.indices { list[i].priority = .someday }
        var goal = wish(99, month: 9)
        goal.savedAt = "2022·06·01"
        let all = Recap(list + [goal])
        #expect(all.picks(.auto).contains(goal))
        #expect(!all.picks(.media).contains(goal))
        var draft = RecapDraft()
        draft.titles = false
        #expect(!draft.candidates(in: all).contains(goal))
        #expect(!draft.film(from: all, automatic: [goal]).items.contains(goal))
    }

    @Test func importantAndOlderWishesWinWithoutPhotos() {
        var items = (0..<30).map { wish($0) }
        for i in items.indices { items[i].priority = .maybe }
        items[28].priority = .top
        items[29].savedAt = "2025·01·01"
        let chosen = Recap(items).picks(.auto).map(\.id)
        #expect(chosen.contains(28))
        #expect(chosen.contains(29))
        #expect(chosen.count == 10)
    }

    @Test func imageEvidenceAndRhythmAffectSelection() throws {
        func sample(_ gray: CGFloat, detail: Bool) throws -> RecapSelection.Picture {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { ctx in
                UIColor(white: gray, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
                if detail {
                    UIColor.darkGray.setFill()
                    for x in stride(from: 0, to: 32, by: 4) { ctx.fill(CGRect(x: x, y: 0, width: 2, height: 32)) }
                }
            }
            return try #require(RecapSelection.Picture(image))
        }
        let photo = try sample(0.8, detail: true)
        let similar = try sample(0.81, detail: true)
        let black = try sample(0, detail: false)
        #expect(photo.quality > black.quality)
        #expect(photo.resembles(similar))
        #expect(!photo.resembles(black))
        let all = Recap((0...24).map { wish($0, media: "m\($0)") })
        let media: [String: RecapSelection.Media] = [
            "m0": .init(picture: black), "m1": .init(missing: true), "m11": .init(picture: photo),
            "m12": .init(favorite: true, picture: similar), "m13": .init(video: true), "m14": .init(video: true)
        ]
        let ids = RecapSelection.rank(all.items.map(RecapSelection.Candidate.init), media: media).map(\.id)
        #expect(!ids.contains(0) && !ids.contains(1))
        #expect(ids.contains(12) && !ids.contains(11))
        #expect(ids.contains(13))
        #expect(!ids.contains(14))
    }

    @Test func repeatedAssetsStayAvailableOutsideAutomaticMode() {
        let all = Recap((1...12).map { wish($0, media: "same") })
        #expect(all.picks(.auto).count == 1)
        #expect(all.picks(.media).count == 12)
        #expect(all.picks(.manual, manual: [1, 7]).count == 2)
    }

    @Test func largeSelectionHasBoundedLocalWork() {
        var list = (0..<500).map { wish($0, media: "photo-\($0)") }
        list[487].savedAt = "2021·03·02"
        let ids = RecapSelection.shortlist(list.map(RecapSelection.Candidate.init))
        #expect(ids.count == 64 && Set(ids).count == 64)
        #expect(ids.contains("photo-0") && ids.contains("photo-499") && ids.contains("photo-487"))
    }

    @Test func selection() {
        let all = Recap((0...60).map { wish($0, media: $0 % 2 == 0 ? "photo-\($0)" : nil) })
        #expect(all.picks(.auto).count == 20)
        let mixed = Recap([wish(1), wish(2, media: "photo"), wish(3)])
        #expect(mixed.picks(.auto).count == 3)
        #expect(mixed.picks(.media).map(\.id) == [2])
        #expect(all.picks(.media).count == 20)
        #expect(all.picks(.media).allSatisfy { $0.memoryID != nil })
        #expect(all.picks(.media).first?.id == 0)
        #expect(all.picks(.media).last?.id == 60)
        #expect(all.picks(.manual, manual: [1, 31]).map(\.id) == [1, 31])
    }

    @Test func missingMediaIsNeverATitleCardInMediaMode() async throws {
        var film = Recap([wish(1, media: "unavailable")])
        film.mediaOnly = true
        do {
            _ = try await RecapMovie.render(film) { _ in }
            Issue.record("Missing media must not produce an empty film")
        } catch is RecapMovie.Unavailable {}
    }

    @Test func optionalReference() throws {
        for media in [nil, "asset"] {
            let item = wish(1, media: media)
            let data = try JSONEncoder().encode(item)
            #expect(try JSONDecoder().decode(BucketItem.self, from: data).memoryID == media)
            var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            object["memoryID"] = 42
            let damaged = try JSONSerialization.data(withJSONObject: object)
            #expect(try JSONDecoder().decode(BucketItem.self, from: damaged).memoryID == nil)
        }
    }

    @Test func originalScoresCoverLongestFilm() async throws {
        let songs = Recap.Song.allCases.filter { $0 != .silent }
        #expect(songs == [.stroll, .sunlit, .together])
        #expect(songs.map(\.label) == ["アコースティック", "ミドルバラード", "ギターバンド"])
        #expect(Recap([wish(1)]).song == .stroll)
        for song in songs {
            let url = try #require(Bundle.main.url(forResource: song.rawValue, withExtension: "m4a"))
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            #expect(duration.seconds >= 30 - 0.05)
        }
    }

    @Test func exportsPlayableMovieWithMissingMedia() async throws {
        let movie = try await RecapMovie.render(Recap([wish(1, media: "unavailable")])) { _ in }
        defer { movie.remove() }
        #expect(movie.missing == 1)
        let asset = AVURLAsset(url: movie.url)
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 7.5) < 0.1)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 1080, height: 1920))
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(audio.count == 1)
        #expect(movie.hasSoundtrack)
        let silentAsset = AVURLAsset(url: movie.silentURL)
        let silentAudio = try await silentAsset.loadTracks(withMediaType: .audio)
        let silentVideo = try await silentAsset.loadTracks(withMediaType: .video)
        let silentDuration = try await silentAsset.load(.duration)
        #expect(silentAudio.isEmpty)
        #expect(silentVideo.count == 1)
        #expect(abs(silentDuration.seconds - duration.seconds) < 0.05)
        movie.remove()
        #expect(!FileManager.default.fileExists(atPath: movie.url.path))
        #expect(!FileManager.default.fileExists(atPath: movie.silentURL.path))
    }

    @Test func silentExportReusesSilentFile() async throws {
        var film = Recap([wish(1)])
        film.song = .silent
        let movie = try await RecapMovie.render(film) { _ in }
        defer { movie.remove() }
        #expect(!movie.hasSoundtrack)
        #expect(movie.url == movie.silentURL)
        let tracks = try await AVURLAsset(url: movie.url).loadTracks(withMediaType: .audio)
        #expect(tracks.isEmpty)
    }

    @Test func recapStyleOrder() {
        #expect(Recap.Style.allCases.map(\.rawValue) == ["アルバム", "スクラップブック", "カレンダー", "タイムライン", "ギャラリー"])
        #expect(Recap([wish(1)]).style == .album)
    }

    @Test func pageStylesSupportTitleOnlyMovies() async throws {
        for style in [Recap.Style.scrapbook, .calendar, .gallery] {
            var film = Recap([wish(1)])
            film.style = style
            film.song = .silent
            film.titles = true
            let movie = try await RecapMovie.render(film) { _ in }
            defer { movie.remove() }
            let asset = AVURLAsset(url: movie.silentURL)
            let duration = try await asset.load(.duration)
            #expect(abs(duration.seconds - 7.5) < 0.05)
            let shot = try await AVAssetImageGenerator(asset: asset).image(at: CMTime(seconds: 4, preferredTimescale: 24))
            #expect(shot.image.width == 1080 && shot.image.height == 1920)
            // Check the composited video, not just the standalone logo renderer.
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let markRect: CGRect
            switch style {
            case .gallery: markRect = CGRect(x: 480, y: 125, width: 120, height: 120)
            case .scrapbook: markRect = CGRect(x: 683, y: 117, width: 132, height: 132)
            default: markRect = CGRect(x: 468, y: 1716, width: 144, height: 144)
            }
            for frame in [133, 178] {
                let sample = try await generator.image(at: CMTime(value: Int64(frame), timescale: 24))
                let crop = try #require(sample.image.cropping(to: markRect))
                let context = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                    bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(crop, in: CGRect(x: 0, y: 0, width: 64, height: 64))
                let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
                let yellow = stride(from: 0, to: 64 * 64 * 4, by: 4).filter { i in
                    bytes[i] > 220 && bytes[i + 1] > 170 && bytes[i + 2] < 165
                }.count
                #expect(frame == 133 ? yellow < 20 : yellow > 100)
            }
        }
    }

    @Test func bulkCheckoffDoesNotInventDaysOrDropDistinctWishes() throws {
        let batch = Recap((1...15).map { wish($0, month: 8, media: "august-\($0)") })
        var draft = RecapDraft()
        let middle = try #require(Clock.calendar.date(from: DateComponents(year: 2026, month: 8, day: 15)))
        draft.period = middle...middle
        let film = draft.film(from: batch)
        #expect(film.items.count == 15)
        #expect(film.periodTotal == 15)
        #expect(film.dates(for: .scrapbook).isEmpty)
        #expect(film.dates(for: .album).isEmpty)
        #expect(film.dates(for: .gallery).isEmpty)
        #expect(film.dates(for: .calendar) == "2026.08")
        #expect(film.dates(for: .path) == "2026.08")
    }

    @Test func calendarOnlyMarksDaysChosenByTheUser() throws {
        let cal = Calendar(identifier: .gregorian)
        let leap = try #require(cal.date(from: DateComponents(year: 2024, month: 2, day: 29, hour: 12)))
        var item = wish(44)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let old = try encoder.encode(item)
        #expect(!String(decoding: old, as: UTF8.self).contains("confirmedDay"))
        #expect(try decoder.decode(BucketItem.self, from: old).calendarDay == nil)
        item.recordAchievement(leap, day: 29)
        let chosen = try decoder.decode(BucketItem.self, from: encoder.encode(item))
        #expect(chosen.calendarDay == 29)
        #expect(chosen.doneAt == leap)
        var json = try #require(JSONSerialization.jsonObject(with: encoder.encode(item)) as? [String: Any])
        json["doneAt"] = leap.addingTimeInterval(-16 * 3600).timeIntervalSinceReferenceDate
        let abroad = try decoder.decode(BucketItem.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(abroad.calendarDay == 29)
        #expect(abroad.doneAt == leap)
        json["confirmedDay"] = ["year": 2024, "month": 2, "day": 31]
        let invalid = try decoder.decode(BucketItem.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(invalid.calendarDay == nil)
        item.recordAchievement(leap, day: nil)
        #expect(item.calendarDay == nil)
        let first = try #require(cal.date(from: DateComponents(year: 2024, month: 3, day: 1, hour: 12)))
        item.recordAchievement(first, day: 1)
        #expect(try decoder.decode(BucketItem.self, from: encoder.encode(item)).calendarDay == 1)
    }

    @Test func balancedSpreads() {
        for count in 1...Recap.limit {
            let pages = (0..<count).map { Recap.spread(for: $0, count: count) }
            for (index, page) in pages.enumerated() {
                #expect(page.contains(index))
                #expect(page.count <= 5 && (count == 1 || page.count >= 2))
                #expect(page.lowerBound >= 0 && page.upperBound <= count)
                if page.lowerBound != index { #expect(pages[index - 1] == page) }
            }
        }
    }

    @Test func optionalDatesNeverChangeTheSelectionOrPeriod() {
        let all = Recap([wish(1), wish(2, month: 8)])
        var draft = RecapDraft()
        for style in Recap.Style.allCases {
            draft.style = style
            draft.showsDates = true
            let visible = draft.film(from: all)
            draft.showsDates = false
            let hidden = draft.film(from: all)
            #expect(hidden.items == visible.items)
            #expect(hidden.range == visible.range)
            #expect(visible.dates(for: style) == all.range)
            if style == .calendar || style == .path {
                #expect(hidden.dates(for: style) == all.range)
            } else {
                #expect(hidden.dates(for: style).isEmpty)
                #expect(hidden.visualTrack != visible.visualTrack)
                #expect(hidden.posterKey != visible.posterKey)
            }
        }
    }

    @Test func hidingTitlesRemovesTextOnlyEntriesBeforeSampling() {
        let all = Recap([wish(1), wish(2, media: "a"), wish(3, media: "b")])
        var draft = RecapDraft()
        draft.mode = .manual
        draft.manual = [1, 3]
        draft.titles = false
        let hidden = draft.film(from: all)
        #expect(hidden.items.map(\.id) == [3])
        #expect(hidden.mediaOnly)
        #expect(hidden.durationText == "7.5秒")
        draft.titles = true
        #expect(draft.film(from: all).items.map(\.id) == [1, 3])
        #expect(draft.film(from: all).durationText == "10秒")
        draft.mode = .media
        #expect(draft.film(from: all).items.map(\.id) == [2, 3])
    }

    @Test func hiddenNamesNeverFallBackToText() async throws {
        var film = Recap([wish(0), wish(1, media: "unavailable")])
        film.titles = false
        do {
            _ = try await RecapMovie.render(film) { _ in }
            Issue.record("No title-only movie should be generated when names are hidden")
        } catch is RecapMovie.Unavailable {}
    }

    @Test func allModesCanReachTwentyInThirtySeconds() {
        let calendar = Clock.calendar
        let start = Clock.today
        let all = Recap((1...20).map { i in
            var item = wish(i, media: "photo-\(i)")
            item.doneAt = calendar.date(byAdding: .day, value: i, to: start)
            return item
        })
        for mode in Recap.Mode.allCases {
            let film = Recap(all.picks(mode, manual: Set(1...20)))
            #expect(film.items.count == 20)
            #expect(film.durationText == "30秒")
        }
    }

    @Test func timelineNeverDriftsAndProtectsTheEnding() {
        for count in 1...Recap.limit {
            for text in 0...count {
                let kinds: [RecapTiming.Kind] = (0..<count).map {
                    $0 < text ? .words : ($0.isMultiple(of: 3) ? .video : .photo)
                }
                let plan = RecapTiming.plan(kinds)
                #expect(plan.count == count + 2)
                #expect(plan.first == 60 && plan.last == 60)
                #expect(plan.allSatisfy { (27...60).contains($0) })
                #expect(plan.reduce(0, +) == min(720, (count + 2) * 60))
            }
        }
        let mixed = RecapTiming.plan([.words, .video] + Array(repeating: .photo, count: 18))
        #expect(mixed[1] > mixed[2] && mixed[2] > mixed[3])
        #expect(RecapTiming.plan(Array(repeating: .photo, count: 20))[1] == 30)
    }

    @Test func limitBeforeRendering() async throws {
        let film = Recap((0...Recap.limit).map { wish($0) })
        do {
            _ = try await RecapMovie.render(film) { _ in }
            Issue.record("An oversized request must not reach the encoder")
        } catch RecapMovie.Failure.tooMany {}
        #expect(Recap(film.picks(.manual, manual: Set(0...Recap.limit))).durationText == "30秒")
    }

    @Test func stylePostersIncludeEveryDesign() async {
        let images = await RecapMovie.posters(Recap([wish(1), wish(2)]))
        #expect(Set(images.keys) == Set(Recap.Style.allCases))
        for image in images.values {
            #expect(image.size.width == 252 && image.size.height == 448)
        }
        let empty = await RecapMovie.posters(Recap([]))
        #expect(empty.isEmpty)
    }

    @Test func cancelledRenderStops() async {
        let film = Recap([wish(1)])
        let task = Task { try await RecapMovie.render(film) { _ in } }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancelled render completed")
        } catch {
            #expect(error is CancellationError)
        }
    }

    @Test func soundtrackChangeOwnsItsSilentSource() async throws {
        var film = Recap([wish(1)])
        film.song = .silent
        let original = try await RecapMovie.render(film) { _ in }
        let changed = try await RecapMovie.rescore(original, song: .together)
        original.remove()
        defer { changed.remove() }
        let shared = AVURLAsset(url: changed.silentURL)
        let regular = AVURLAsset(url: changed.url)
        let video = try await shared.loadTracks(withMediaType: .video)
        let silent = try await shared.loadTracks(withMediaType: .audio)
        let audio = try await regular.loadTracks(withMediaType: .audio)
        #expect(video.count == 1 && silent.isEmpty && audio.count == 1)
        let muted = try await RecapMovie.rescore(changed, song: .silent)
        defer { muted.remove() }
        #expect(!muted.hasSoundtrack)
        #expect(changed.hasSoundtrack)
        #expect(muted.url == muted.silentURL)
        #expect(try Data(contentsOf: muted.url) == Data(contentsOf: changed.silentURL))
    }

    @Test func customCoversAreIndependentAndResettable() {
        let library = Recap([wish(1)])
        var draft = RecapDraft()
        let base = draft.film(from: library)
        for style in Recap.Style.allCases {
            draft.style = style
            #expect(draft.coverTitle.isEmpty)
            draft.coverTitle = "  夏の\n思い出 " + style.rawValue
            let film = draft.film(from: library)
            #expect(film.coverTitle == "夏の 思い出 " + style.rawValue)
            #expect(film.posterKey == base.posterKey)
        }
        draft.style = .album
        #expect(draft.film(from: library).coverTitle == "夏の 思い出 アルバム")
        draft.coverTitle = String(repeating: "🌻", count: 23)
        #expect(draft.coverTitle.count == RecapDraft.titleLimit)
        draft.coverTitle = " "
        #expect(draft.film(from: library) == base)
        draft.coverTitle = draft.style.defaultTitle
        #expect(draft.film(from: library) == base)
    }

    @Test func movieIdentityIncludesPhotoRevisionAndVisibleContent() throws {
        var film = Recap([wish(1, media: "private")])
        film.periodTotal = 50
        func key(_ film: Recap) -> String? { RecapCache.fingerprint(film, revisions: ["private":"one"]) }
        let initial = try #require(key(film))
        #expect(!initial.contains("private"))
        #expect(RecapCache.fingerprint(film, revisions: [:]) == nil)
        #expect(RecapCache.fingerprint(film, revisions: ["private":"two"]) != initial)
        film.song = .silent
        #expect(key(film) == initial)
        film.coverTitle = "ふたりの夏"
        #expect(key(film) != initial)
        film.coverTitle = ""
        film.periodTotal = 51
        #expect(key(film) != initial)
        film.periodTotal = 50
        film.titles = false
        #expect(key(film) != initial)
        film.titles = true
        film.style = .calendar
        #expect(key(film) != initial)
    }

    @Test func cachedMovieSurvivesPreviewAndExpiresWithoutBreakingShares() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RecapCache(root: root, capacity: 1)
        let film = Recap([wish(1)])
        let source = try await RecapMovie.render(film) { _ in }
        await cache.save(source, key: "one", song: film.song)
        source.remove()
        let reopened = RecapCache(root: root, capacity: 1)
        let hit = try #require(await reopened.lookup("one", song: film.song))
        #expect(hit.hasSoundtrack)
        let other = try #require(await reopened.lookup("one", song: .together))
        #expect(!other.hasSoundtrack)
        await reopened.save(hit, key: "two", song: film.song)
        #expect(await reopened.lookup("one", song: film.song) == nil)
        #expect(await reopened.lookup("two", song: .silent)?.hasSoundtrack == false)
        await reopened.prune(now: Date().addingTimeInterval(86401))
        #expect(await reopened.lookup("two", song: film.song) == nil)
        let audio = try await AVURLAsset(url: hit.url).loadTracks(withMediaType: .audio)
        #expect(audio.count == 1)
        #expect(try Data(contentsOf: other.url) == Data(contentsOf: hit.silentURL))
        await RecapCache(root: root, byteLimit: 1).save(hit, key: "big", song: film.song)
        #expect(await reopened.lookup("big", song: film.song) == nil)
    }

    @Test func cacheRejectsFallbacksAndTruncatedFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RecapCache(root: root)
        for (missing, still, degraded) in [(1,0,false), (0,1,false), (0,0,true), (0,0,false)] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let movie = RecapMovie.Result(url: url, silentURL: url, missing: missing, stillVideos: still, degraded: degraded)
            try Data([1,2,3]).write(to: url)
            await cache.save(movie, key: "key", song: .silent)
            if movie.cacheable {
                #expect(await cache.lookup("key", song: .silent) != nil)
                try Data([1]).write(to: url)
            }
            #expect(await cache.lookup("key", song: .silent) == nil)
        }
    }

    @Test func annualMovieMatchesOnlyThisYearsCompletedWishes() throws {
        let calendar = Calendar(identifier: .gregorian)
        func date(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: year, month: month, day: day)))
        }
        let items = [wish(1, month: 1), wish(2, month: 12), wish(3, year: 2025),
                     wish(4, done: false), wish(5, year: 2027)]
        #expect(Recap.yearEndItems(items, today: try date(2026, 12, 14)).isEmpty)
        #expect(Recap.yearEndItems(items, today: try date(2027, 1, 1)).isEmpty)
        var draft = RecapDraft()
        draft.period = try #require(Recap.yearPeriod(2026))
        let film = draft.film(from: Recap(items))
        #expect(film.periodTotal == 2)
        #expect(film.range == "2026.01 – 2026.12")
        for day in [15, 31] {
            let results = Recap.yearEndItems(items, today: try date(2026, 12, day))
            #expect(results.map(\.id) == [1, 2])
            #expect(results == film.items)
        }
    }

    @Test func achievementMemoryIsCommittedOnlyWithTheDate() throws {
        var item = wish(1, done: false)
        let date = try #require(item.doneAt)
        let draft = AchievementMemory(identifier: "asset-1")
        #expect(item.memoryID == nil)
        item.done = true
        item.recordAchievement(date, day: 1, memory: draft)
        let restored = try JSONDecoder().decode(BucketItem.self, from: JSONEncoder().encode(item))
        #expect(restored.memoryID == "asset-1" && restored.calendarDay == 1)
        item.recordAchievement(date, day: nil)
        #expect(item.memoryID == "asset-1")
        item.recordAchievement(date, day: nil, memory: AchievementMemory(identifier: nil))
        #expect(item.memoryID == nil)
    }

    @Test func movieCoverUsesDistinctSelectedPhotosOrTitleCards() {
        let items = [wish(1), wish(2, media: "a"), wish(3, media: "a"), wish(4, media: "b"),
                     wish(5, media: "c"), wish(6, media: "d")]
        #expect(Recap.prints(items).map(\.id) == [2, 5, 6])
        #expect(Recap.prints([items[0]]).map(\.id) == [1])
        #expect(Recap.prints([]).isEmpty)
    }

    @MainActor @Test func reportAndAnnualResumeIndependentEditsUntilCreationDeadline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RecapCache(root: root)
        let library = Recap([wish(1), wish(2), wish(3)])
        let start = Date()
        let year = try #require(Recap.yearPeriod(2026))
        var draft = RecapDraft()
        draft.mode = .manual
        draft.manual = [1, 3]
        draft.hasManual = true
        draft.style = .scrapbook
        draft.coverTitle = "あの日の散歩"
        draft.showsTotal = false
        draft.period = year
        let film = draft.film(from: library)
        let movie = try await RecapMovie.render(film) { _ in }
        let key = try #require(await cache.key(for: film))
        await cache.save(movie, key: key, song: film.song)
        await cache.remember(film, draft: draft, key: key, scope: .report)
        var other = draft
        other.song = .together
        let annual = other.film(from: library)
        let alternate = try await RecapMovie.rescore(movie, song: other.song)
        let annualKey = try #require(await cache.key(for: annual, scope: .annual))
        #expect(key != annualKey)
        await cache.save(alternate, key: annualKey, song: annual.song)
        await cache.remember(annual, draft: other, key: annualKey, scope: .annual)
        let reopened = RecapCache(root: root)
        let engine = RecapPlayer(cache: reopened)
        await engine.restore(from: library)
        #expect(engine.ready && engine.draft == draft)
        let replay = try #require(await reopened.lookup(key, song: engine.draft.song))
        #expect(try Data(contentsOf: movie.url) == Data(contentsOf: replay.url))
        let home = RecapPlayer(cache: reopened, scope: .annual)
        home.startYear(2026)
        await home.restore(from: library)
        #expect(home.draft == other)
        let missing = Recap([wish(2)])
        let empty = try #require(await reopened.resume(in: missing, scope: .annual, period: year))
        #expect(empty.0.mode == .manual && empty.1.items.isEmpty)
        #expect(!home.pending(empty.0.candidates(in: missing)))
        home.startYear(2027)
        await home.restore(from: library)
        #expect(home.draft.period == Recap.yearPeriod(2027) && home.draft.style == .album)
        #expect(await reopened.resume(in: library, scope: .report, period: nil, now: start.addingTimeInterval(86399)) != nil)
        let changed = Recap([wish(1), wish(2), wish(4)])
        let surviving = try #require(await reopened.resume(in: changed, scope: .report, period: nil))
        #expect(surviving.0.mode == .manual && surviving.0.manual == [1])
        #expect(surviving.1.items.map(\.id) == [1])
        await reopened.prune(now: Date().addingTimeInterval(86401))
        #expect(await reopened.lookup(key, song: film.song) == nil)
        #expect(await reopened.resume(in: library, scope: .report, period: nil) == nil)
    }

    @MainActor @Test func automaticReplayKeepsExactSelectionAndRejectsObsoleteMovie() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RecapCache(root: root)
        let library = Recap([wish(1), wish(2), wish(3)])
        var draft = RecapDraft()
        draft.song = .silent
        let film = draft.film(from: library, automatic: [wish(2)])
        let movie = try await RecapMovie.render(film) { _ in }
        let key = try #require(await cache.key(for: film))
        await cache.save(movie, key: key, song: .silent)
        await cache.remember(film, draft: draft, key: key, scope: .report)
        let player = RecapPlayer(cache: cache)
        await player.restore(from: library)
        #expect(!player.pending(library.items))
        #expect(player.selected(library.items).map(\.id) == [2])
        let changed = Recap([wish(1), wish(3)])
        #expect(await cache.resume(in: changed, scope: .report, period: nil) == nil)
        #expect(await cache.resume(in: library, scope: .report, period: nil) == nil)
    }
}
