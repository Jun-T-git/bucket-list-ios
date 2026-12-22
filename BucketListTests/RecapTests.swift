import Testing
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
        let all = Recap((1...50).map { wish($0, media: $0 <= 5 ? "photo" : nil) } + [
            wish(51, month: 5, media: "outside"), wish(52, done: false), wish(53, month: 7)])
        var draft = RecapDraft()
        let day = Clock.calendar.startOfDay(for: try #require(wish(1).doneAt))
        let last = try #require(Clock.calendar.date(byAdding: .day, value: 29, to: day))
        draft.period = day...last
        draft.mode = .manual
        draft.manual = [1, 2, 3, 4, 5, 51, 52, 53]
        let privateFilm = draft.film(from: all)
        #expect(privateFilm.items.map(\.id) == [1, 2, 3, 4, 5])
        #expect(privateFilm.periodTotal == 50)
        #expect(privateFilm.range == "2026.06.01 – 2026.06.30")
        #expect(privateFilm.caption(included: 5) == "選んだ思い出  5件")
        draft.showsTotal = true
        draft.titles = false
        for mode in Recap.Mode.allCases {
            draft.mode = mode
            let film = draft.film(from: all)
            #expect(film.items == privateFilm.items)
            #expect(film.periodTotal == 50)
            #expect(film.visualTrack != privateFilm.visualTrack)
            #expect(film.caption(included: 4) == "達成 50件  /  ピックアップ 4件")
        }
    }

    @Test func singleDayIncludesEveningAndExcludesNextMidnight() throws {
        let calendar = Clock.calendar
        let day = calendar.startOfDay(for: try #require(wish(1).doneAt))
        let tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: day))
        var late = wish(2), next = wish(3)
        late.doneAt = tomorrow.addingTimeInterval(-1)
        next.doneAt = tomorrow
        let all = Recap([wish(1), late, next])
        var draft = RecapDraft()
        draft.period = day...day
        #expect(draft.film(from: all).items.map(\.id) == [1, 2])
        #expect(draft.film(from: all).range == "2026.06.01")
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

    @Test func selection() {
        let all = Recap((0...60).map { wish($0, media: $0 % 2 == 0 ? "photo" : nil) })
        #expect(all.picks(.auto).count == 10)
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
            #expect(abs(duration.seconds - Double(Recap.limit + 2) * 2.5) < 0.05)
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
        }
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

    @Test func limitBeforeRendering() async throws {
        let film = Recap((0...Recap.limit).map { wish($0) })
        do {
            _ = try await RecapMovie.render(film) { _ in }
            Issue.record("An oversized request must not reach the encoder")
        } catch RecapMovie.Failure.tooMany {}
        #expect(Recap(film.picks(.manual, manual: Set(0...Recap.limit))).durationText == "55秒")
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
}
