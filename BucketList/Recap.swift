import SwiftUI
import AVKit
import Photos

struct Recap: Equatable {
    enum Style: String, CaseIterable, Codable {
        case album = "アルバム", scrapbook = "スクラップブック", calendar = "カレンダー"
        case path = "タイムライン", gallery = "ギャラリー"
        var defaultTitle: String {
            switch self {
            case .album: return "Little moments"
            case .scrapbook: return "わたしの叶えたこと"
            case .calendar: return "思い出のカレンダー"
            case .path: return "Along the way"
            case .gallery: return "A little gallery"
            }
        }
        var datesOptional: Bool { self != .calendar && self != .path }
        var icon: String {
            switch self {
            case .album: return "photo.stack"
            case .path: return "point.topleft.down.to.point.bottomright.curvepath"
            case .scrapbook: return "book.closed"
            case .calendar: return "calendar"
            case .gallery: return "square.grid.2x2"
            }
        }
    }
    enum Song: String, CaseIterable, Codable {
        case stroll = "Stroll", sunlit = "Sunlit", together = "Together", silent = ""
        var label: String {
            switch self {
            case .stroll: return "アコースティック"
            case .sunlit: return "ミドルバラード"
            case .together: return "ギターバンド"
            case .silent: return "音楽なし"
            }
        }
    }
    enum Mode: String, CaseIterable, Codable { case auto = "おまかせ", media = "写真・動画のみ", manual = "自分で選ぶ" }
    static let limit = 20
    let items: [BucketItem]
    var style: Style = .album
    var song: Song = .stroll
    var titles = true
    var showsDates = false
    var mediaOnly = false
    var coverTitle = ""
    var periodLabel: String?
    var periodTotal: Int?
    var showsTotal = true

    var caption: String {
        guard showsTotal, let periodTotal else { return "" }
        return "叶えたWish  \(periodTotal)件"
    }

    static func yearPeriod(_ year: Int) -> ClosedRange<Date>? {
        let cal = Calendar(identifier: .gregorian)
        guard let start = cal.date(from: DateComponents(year: year, month: 1, day: 1)),
              let end = cal.date(from: DateComponents(year: year, month: 12, day: 1)) else { return nil }
        return start...end
    }

    static func yearEndItems(_ source: [BucketItem], today: Date) -> [BucketItem] {
        let cal = Calendar(identifier: .gregorian)
        guard cal.component(.month, from: today) == 12, cal.component(.day, from: today) >= 15 else { return [] }
        return source.filter { item in
            item.done && item.doneAt.map { cal.isDate($0, equalTo: today, toGranularity: .year) } == true
        }
    }

    static func prints(_ items: [BucketItem]) -> [BucketItem] {
        var seen = Set<String>()
        let photos = items.filter { item in
            guard let id = item.memoryID else { return false }
            return seen.insert(id).inserted
        }
        if photos.count > 3 { return [photos[0], photos[photos.count / 2], photos[photos.count - 1]] }
        if !photos.isEmpty { return photos }
        return Array(items.prefix(3))
    }

    static func monthStart(_ date: Date) -> Date {
        Calendar(identifier: .gregorian).dateInterval(of: .month, for: date)?.start ?? date
    }

    var durationText: String {
        let tenths = RecapTiming.frameCount(items.count) * 10 / RecapTiming.fps
        return "\(tenths / 10)" + (tenths % 10 == 0 ? "秒" : ".5秒")
    }

    var visualTrack: Recap {
        var key = self
        key.song = .silent
        return key
    }

    var posterKey: Recap {
        var key = self
        key.song = .silent
        key.style = .album
        key.coverTitle = ""
        return key
    }

    init(_ source: [BucketItem]) {
        items = source.filter { $0.done && $0.doneAt != nil }.sorted {
            let a = $0.doneAt ?? .distantPast, b = $1.doneAt ?? .distantPast
            return a == b ? $0.id < $1.id : a < b
        }
    }

    func dates(for style: Style) -> String {
        showsDates || !style.datesOptional ? range : ""
    }

    // Each spread holds up to five entries. Balance the last two rather than leaving a single tile.
    static func spread(for index: Int, count: Int) -> Range<Int> {
        let pages = (count + 4) / 5
        let page = ((index + 1) * pages - 1) / count
        return (page * count / pages)..<((page + 1) * count / pages)
    }

    static func month(_ date: Date) -> String {
        let c = Calendar(identifier: .gregorian)
        return String(format: "%04d.%02d", c.component(.year, from: date), c.component(.month, from: date))
    }

    var range: String {
        if let periodLabel { return periodLabel }
        guard let start = items.first?.doneAt, let end = items.last?.doneAt else { return "" }
        let a = Self.month(start), b = Self.month(end)
        return a == b ? a : "\(a)  –  \(b)"
    }

    func picks(_ mode: Mode, manual: Set<Int> = []) -> [BucketItem] {
        if mode == .manual { return Array(items.filter { manual.contains($0.id) }.prefix(Self.limit)) }
        let withMedia = items.filter { $0.memoryID != nil }
        func sample(_ pool: [BucketItem], upTo limit: Int) -> [BucketItem] {
            let count = min(pool.count, limit)
            return (0..<count).map { pool[$0 * (pool.count - 1) / max(1, count - 1)] }
        }
        if mode == .media { return sample(withMedia, upTo: Self.limit) }
        return RecapSelection.rank(items.map(RecapSelection.Candidate.init), media: [:])
    }
}

// Only a completed movie’s active settings are eligible for short-lived restoration.
struct RecapDraft: Equatable, Codable {
    static let titleLimit = 20
    private var coverTitles: [Recap.Style: String] = [:]
    var coverTitle: String {
        get { coverTitles[style] ?? "" }
        set {
            let title = String(newValue.map { $0.isNewline ? " " : $0 }.prefix(Self.titleLimit))
            coverTitles[style] = title.isEmpty ? nil : title
        }
    }
    var mode = Recap.Mode.auto
    var manual = Set<Int>()
    var hasManual = false
    var style = Recap.Style.album
    var song = Recap.Song.stroll
    var titles = true
    var showsDates = false

    var period: ClosedRange<Date>?
    var showsTotal = true

    func eligible(_ all: Recap) -> Recap {
        guard let period else { return all }
        let months = Recap.monthStart(period.lowerBound)...Recap.monthStart(period.upperBound)
        return Recap(all.items.filter { item in
            guard let date = item.doneAt else { return false }
            return months.contains(Recap.monthStart(date))
        })
    }

    func candidates(in library: Recap) -> [BucketItem] {
        guard mode == .auto else { return [] }
        let items = eligible(library).items
        return titles ? items : items.filter { $0.memoryID != nil }
    }

    func film(from library: Recap, automatic: [BucketItem]? = nil) -> Recap {
        let all = eligible(library)
        let source = titles ? all : Recap(all.items.filter { $0.memoryID != nil })
        let selected: [BucketItem]
        if mode == .auto, let automatic {
            let ids = Set(automatic.map(\.id))
            selected = source.items.filter { ids.contains($0.id) }
        } else {
            selected = source.picks(mode, manual: manual)
        }
        var film = Recap(selected)
        film.periodTotal = all.items.count
        film.showsTotal = showsTotal
        if let period {
            let start = Recap.month(period.lowerBound), end = Recap.month(period.upperBound)
            film.periodLabel = start == end ? start : "\(start) – \(end)"
        } else {
            film.periodLabel = all.range
        }
        film.style = style
        let title = coverTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        film.coverTitle = title == style.defaultTitle ? "" : title
        film.song = song
        film.titles = titles
        film.showsDates = showsDates
        film.mediaOnly = mode == .media || !titles
        return film
    }
}

@MainActor final class RecapPlayer: ObservableObject {
    @Published var draft = RecapDraft()
    @Published private(set) var result: RecapMovie.Result?
    @Published private(set) var progress = 0.0
    @Published private(set) var error: String?
    // Keep a single finished selection so edits to the score or style never reshuffle it.
    @Published private var selection: (input: [BucketItem], output: [BucketItem])?

    func pending(_ input: [BucketItem]) -> Bool {
        !input.isEmpty && selection?.input != input
    }

    func selected(_ input: [BucketItem]) -> [BucketItem] {
        guard !input.isEmpty, selection?.input == input else { return [] }
        return selection?.output ?? []
    }

    func select(_ input: [BucketItem]) async {
        guard pending(input) else { return }
        do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        let output = await RecapSelection.choose(input)
        guard !Task.isCancelled else { return }
        selection = (input, output)
    }

    private var current: Recap?
    private var job: Task<Void, Never>?
    private var token = UUID()

    private let cache: RecapCache
    private var currentKey: String?
    private var created: Date?

    private let scope: RecapCache.Scope
    @Published private(set) var ready = false

    init(cache: RecapCache = .shared, scope: RecapCache.Scope = .report) {
        self.scope = scope
        self.cache = cache
        Task { await cache.prune() }
    }

    func startYear(_ year: Int) {
        reset()
        ready = false
        selection = nil
        draft = RecapDraft()
        draft.period = Recap.yearPeriod(year)
    }

    func restore(from library: Recap) async {
        guard !ready else { return }
        let id = token
        let last = await cache.resume(in: library, scope: scope, period: draft.period)
        guard !Task.isCancelled, token == id, !ready else { return }
        if let (edit, film) = last {
            draft = edit
            if edit.mode == .auto {
                selection = (edit.candidates(in: library), film.items)
            }
        }
        ready = true
    }

    func prepare(_ film: Recap, force: Bool = false) {
        let fresh = created.map { (0..<RecapCache.lifetime).contains(Date().timeIntervalSince($0)) } ?? true
        if !force && fresh && current == film {
            if job != nil { return }
            if let result, FileManager.default.fileExists(atPath: result.url.path),
               FileManager.default.fileExists(atPath: result.silentURL.path) { return }
        }
        let previous = !force && fresh && current?.visualTrack == film.visualTrack ? result : nil
        let previousKey = currentKey
        reset()
        guard !film.items.isEmpty else { return }
        current = film
        let key = token
        let cache = self.cache
        let edit = draft
        let scope = self.scope
        job = Task { [weak self] in
            defer { if self?.token == key { self?.job = nil } }
            do {
                let stamp = await cache.key(for: film, scope: scope)
                try Task.checkCancellation()
                var source: RecapMovie.Result?
                if let stamp, !force {
                    if stamp == previousKey, let previous,
                       FileManager.default.fileExists(atPath: previous.silentURL.path) {
                        source = previous
                    } else {
                        source = await cache.lookup(stamp, song: film.song)
                    }
                }
                try Task.checkCancellation()
                let output: RecapMovie.Result
                if let source, source !== previous, source.hasSoundtrack || film.song == .silent {
                    output = source
                } else {
                    if let source {
                        self?.progress = 0.95
                        output = try await RecapMovie.rescore(source, song: film.song)
                    } else {
                        try await Task.sleep(for: .milliseconds(240))
                        output = try await RecapMovie.render(film) { [weak self] value in
                            if self?.token == key { self?.progress = value }
                        }
                    }
                    if let stamp, output.cacheable {
                        guard await cache.key(for: film, scope: scope) == stamp else { throw RecapMovie.Unavailable() }
                        await cache.save(output, key: stamp, song: film.song)
                    }
                }
                try Task.checkCancellation()
                let created = await cache.remember(film, draft: edit, key: output.cacheable ? stamp : nil, scope: scope)
                guard let self, self.token == key, !Task.isCancelled else { output.remove(); return }
                self.created = created ?? Date()
                self.currentKey = output.cacheable ? stamp : nil
                self.progress = 1
                self.result = output
            } catch {
                guard self?.token == key, !Task.isCancelled else { return }
                switch error {
                case is RecapMovie.Unavailable:
                    self?.error = "写真・動画を読み込めません。写真へのアクセス権と通信を確認するか、別の記録を選んでください。"
                case RecapMovie.Failure.soundtrack:
                    self?.error = "音楽を追加できませんでした。音楽なしでも再生できます。"
                case RecapMovie.Failure.tooMany:
                    self?.error = "思い出を20件以内に絞ってください。"
                default:
                    self?.error = "動画を準備できませんでした。空き容量を確認して再度お試しください。"
                }
            }
        }
    }

    func reset() {
        token = UUID()
        job?.cancel()
        job = nil
        result = nil
        progress = 0
        error = nil
        current = nil
        currentKey = nil
        created = nil
    }
    deinit { job?.cancel() }
}

// Home is a shortcut, not a second automatic render. A separate player keeps
// the annual film independent of a manually curated report.
struct YearRecapBanner: View {
    let year: Int
    let items: [BucketItem]
    @EnvironmentObject private var store: AppStore
    @StateObject private var engine = RecapPlayer(scope: .annual)
    @State private var play = false
    @State private var edit = false
    @State private var editNext = false

    var body: some View {
        HStack(spacing: 0) {
            Button {
                engine.startYear(year)
                play = true
            } label: {
                HStack(spacing: 14) {
                    RecapPrints(items: items)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("\(String(year))年の振り返りムービー")
                            .font(.subheadline.bold()).foregroundStyle(Theme.Color.green700)
                        Label("叶えた\(items.count)件を振り返る", systemImage: "play.fill")
                            .font(.caption.weight(.medium)).foregroundStyle(Theme.Color.ink1)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            Button { store.nudgeDismissed = true } label: {
                Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(Theme.Color.ink2)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("振り返りムービーのお知らせを閉じる")
        }
        .buttonStyle(.plain).padding(.leading, 14).padding(.vertical, 10)
        .background(Theme.Color.green50, in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 20).padding(.vertical, 6)
        .fullScreenCover(isPresented: $play, onDismiss: {
            engine.reset()
            if editNext { editNext = false; edit = true }
        }) {
            AnnualPlayback(engine: engine) { editNext = true }
        }
        .sheet(isPresented: $edit, onDismiss: { engine.reset() }) {
            RecapStudio(engine: engine, draft: $engine.draft)
        }
    }

    private struct AnnualPlayback: View {
        @ObservedObject var engine: RecapPlayer
        @EnvironmentObject private var store: AppStore
        let edit: () -> Void

        var body: some View {
            let library = Recap(store.items)
            if engine.ready {
                let candidates = engine.draft.candidates(in: library)
                let film = engine.draft.film(from: library, automatic: engine.selected(candidates))
                MoviePreview(film: film, engine: engine, selecting: engine.pending(candidates), edit: edit)
                    .task(id: candidates) { await engine.select(candidates) }
            } else {
                ProgressView().task(id: library.items) { await engine.restore(from: library) }
            }
        }
    }
}

private struct RecapPrints: View {
    let items: [BucketItem]

    var body: some View {
        let picks = Recap.prints(items)
        let width: CGFloat = 38
        let spread: CGFloat = 14
        ZStack {
            ForEach(Array(picks.enumerated()), id: \.element.id) { index, item in
                let position = CGFloat(index) - CGFloat(picks.count - 1) / 2
                Group {
                    if let id = item.memoryID {
                        MemoryThumbnail(id: id, size: 144, network: false)
                    } else {
                        ZStack {
                            [Theme.Color.sun100, Theme.Color.peach100, Theme.Color.green100][index % 3]
                            Image(systemName: "checkmark").font(.headline.bold()).foregroundStyle(Theme.Color.green700)
                        }
                    }
                }
                .frame(width: width, height: width)
                .padding(2).padding(.bottom, 4)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 3))
                .shadow(color: .black.opacity(0.2), radius: 4, y: 3)
                .rotationEffect(.degrees(Double(position * 13 + 5)))
                .offset(x: position * spread, y: position == 0 ? 0 : 3)
                .zIndex(index == picks.count / 2 ? 1 : 0)
            }
        }
        .frame(width: 68, height: 58)
        .accessibilityHidden(true)
    }
}

private struct RecapCover: View {
    let film: Recap
    let pending: Bool
    let empty: Bool
    let retry: Bool
    let progress: Double?
    let play: () -> Void
    let edit: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var summary: String {
        if empty { return "最初の達成から振り返れます" }
        if pending { return "思い出を選んでいます…" }
        if film.items.isEmpty { return "思い出を選ぶ" }
        if retry { return "もう一度準備する" }
        let total = film.periodTotal ?? film.items.count
        let count = total == film.items.count ? "達成 \(total)件" : "達成 \(total)件 · 選択 \(film.items.count)件"
        return "\(count)  ·  \(film.durationText)"
    }

    var body: some View {
        let available = !film.items.isEmpty
        HStack(spacing: 6) {
            Button(action: available ? play : edit) {
                HStack(spacing: 12) {
                    if !typeSize.isAccessibilitySize {
                        ZStack {
                            if available { RecapPrints(items: film.items) }
                            if pending {
                                ProgressView().tint(Theme.Color.green700)
                            } else {
                                Image(systemName: available ? "play.fill" : "film")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .background(.black.opacity(0.64), in: Circle())
                                    .overlay {
                                        if let progress, available && !retry {
                                            Circle().trim(from: 0, to: progress)
                                                .stroke(.white, lineWidth: 2).rotationEffect(.degrees(-90))
                                        }
                                    }
                            }
                        }
                        .frame(width: 68, height: 58)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("振り返りムービー").font(.subheadline.bold()).foregroundStyle(Theme.Color.green700)
                        Text(summary).font(.caption.monospacedDigit()).foregroundStyle(Theme.Color.ink1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .disabled(empty || pending)
            .accessibilityLabel(available ? "振り返りムービーを再生" : "振り返りムービー")
            .accessibilityValue([film.range, summary].filter { !$0.isEmpty }.joined(separator: "、"))
            if !empty {
                Button(action: edit) {
                    Image(systemName: "slider.horizontal.3").font(.body.weight(.semibold))
                        .foregroundStyle(Theme.Color.green700)
                        .frame(width: 36, height: 36)
                        .background(Theme.Color.green50, in: Circle())
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("振り返りムービーを編集")
            }
        }
        .buttonStyle(.plain)
        .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 10)
        .background(Theme.Color.paper0, in: RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.Color.cardBorder, lineWidth: 1) }
    }
}


struct RecapCard: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var engine: RecapPlayer

    var body: some View {
        if engine.ready {
            ReportMovieCard()
        } else {
            let library = Recap(store.items)
            ProgressView().frame(maxWidth: .infinity, minHeight: 78)
                .task(id: library.items) { await engine.restore(from: library) }
        }
    }
}

private struct ReportMovieCard: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var engine: RecapPlayer
    @State private var show = false
    @State private var edit = false
    @State private var editAfterPlayback = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let all = Recap(store.items)
        let input = engine.draft.candidates(in: all)
        let pending = engine.pending(input)
        let film = engine.draft.film(from: all, automatic: engine.selected(input))
        RecapCover(film: film, pending: pending, empty: all.items.isEmpty,
                   retry: engine.error != nil, progress: engine.result == nil ? engine.progress : nil,
                   play: { show = true }, edit: { edit = true })
        .task(id: edit ? [] : input) { if !edit { await engine.select(input) } }
        .onChange(of: film) { _, new in if !edit { engine.prepare(new) } }
        .onDisappear { if !show && !edit { engine.reset() } }
        .onAppear { if !show && !edit { engine.prepare(film) } }
        .onChange(of: phase) { _, p in
            if p == .background && !show && !edit { engine.reset() }
            if p == .active && !edit && !show { engine.prepare(film) }
        }
        .fullScreenCover(isPresented: $show, onDismiss: {
            if editAfterPlayback { editAfterPlayback = false; edit = true }
        }) {
            MoviePreview(film: film, engine: engine) { editAfterPlayback = true }
        }
        .sheet(isPresented: $edit, onDismiss: { engine.prepare(film) }) {
            RecapStudio(engine: engine, draft: $engine.draft)
        }
    }
}

private struct RecapStudio: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var engine: RecapPlayer
    @Binding var draft: RecapDraft
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var posters = [Recap.Style: UIImage]()
    @State private var confirmReset = false
    @State private var playing = false
    @State private var editing: BucketItem?
    @State private var audition: AVAudioPlayer?

    private func stopMusic() {
        audition?.stop()
        audition = nil
        auditioning = nil
    }

    private func listen(_ choice: Recap.Song) {
        stopMusic()
        guard choice != .silent,
              let url = Bundle.main.url(forResource: choice.rawValue, withExtension: "m4a") else { return }
        audition = try? AVAudioPlayer(contentsOf: url)
        guard let player = audition, player.play() else { stopMusic(); return }
        auditioning = choice
        DispatchQueue.main.asyncAfter(deadline: .now() + player.duration) { [weak player] in
            if let player, player === audition { stopMusic() }
        }
    }

    private var stylePicker: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Recap.Style.allCases, id: \.self) { type in
                        let active = draft.style == type
                        Button {
                            naming = false
                            draft.style = type
                        } label: {
                            VStack(spacing: 9) {
                                ZStack {
                                    Theme.Color.paper2
                                    if let poster = posters[type] {
                                        Image(uiImage: poster).resizable().scaledToFill()
                                    } else {
                                        Image(systemName: type.icon).font(.largeTitle)
                                    }
                                }
                                .frame(width: 94, height: 167)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .padding(3)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 15)
                                        .strokeBorder(active ? Theme.Color.green700 : Theme.Color.paper3, lineWidth: active ? 2.5 : 1)
                                }
                                .overlay(alignment: .topTrailing) {
                                    if active {
                                        Image(systemName: "checkmark.circle.fill").font(.title3)
                                            .symbolRenderingMode(.palette).foregroundStyle(.white, Color(red: 0.09, green: 0.35, blue: 0.21))
                                            .padding(9)
                                    }
                                }
                                Text(type.rawValue).font(.caption.bold()).foregroundStyle(active ? Theme.Color.green700 : Theme.Color.ink1)
                                    .multilineTextAlignment(.center).frame(width: 100)
                            }
                        }
                        .id(type).buttonStyle(.plain)
                        .accessibilityLabel(type.rawValue)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 16).padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
            .onAppear { proxy.scrollTo(draft.style, anchor: .center) }
            .onChange(of: draft.style) { _, style in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { proxy.scrollTo(style, anchor: .center) }
            }
        }
    }

    private enum Panel: String, CaseIterable {
        case memories = "思い出", design = "デザイン", music = "音楽"
        var icon: String {
            switch self {
            case .memories: return "photo.on.rectangle"
            case .design: return "paintpalette"
            case .music: return "music.note"
            }
        }
    }
    @State private var panel = Panel.memories
    @State private var auditioning: Recap.Song?
    @FocusState private var naming: Bool

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(Panel.allCases, id: \.self) { tab in
                let active = panel == tab
                Button {
                    naming = false
                    if panel != tab { stopMusic(); panel = tab }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: tab.icon).font(.body.weight(.medium))
                        Text(tab.rawValue).font(.subheadline.weight(active ? .bold : .medium))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .padding(.vertical, 4)
                    .foregroundStyle(active ? Theme.Color.green700 : Theme.Color.ink2)
                    .background(active ? Theme.Color.green100 : .clear, in: RoundedRectangle(cornerRadius: 16))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.rawValue)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 6)
        .background(Theme.Color.paper1)
    }

    private var musicChoices: some View {
        Section {
            ForEach(Recap.Song.allCases, id: \.self) { song in
                let active = draft.song == song
                let listening = auditioning == song
                HStack(spacing: 12) {
                    Button {
                        draft.song = song
                        stopMusic()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: active ? "checkmark.circle.fill" : "circle")
                                .font(.title2).foregroundStyle(active ? Theme.Color.green700 : Theme.Color.paper4)
                            Text(song.label).font(.body.weight(active ? .semibold : .regular))
                                .foregroundStyle(Theme.Color.ink0)
                            Spacer(minLength: 0)
                        }.frame(minHeight: 48).contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(active ? .isSelected : [])
                    if song != .silent {
                        Button {
                            if listening { stopMusic() } else { listen(song) }
                        } label: {
                            Image(systemName: listening ? "stop.fill" : "play.fill")
                                .font(.callout).frame(width: 44, height: 44)
                                .background(Theme.Color.green50, in: Circle())
                        }.accessibilityLabel(listening ? "試聴を停止" : "\(song.label)を試聴")
                    }
                }.buttonStyle(.borderless)
            }
        } header: { Text("BGMを選ぶ") }
    }

    @State private var choosingWishes = false

    private func periodControls(_ all: Recap, film: Recap) -> some View {
        let first = Recap.monthStart(all.items.first?.doneAt ?? Clock.today)
        let last = Recap.monthStart(all.items.last?.doneAt ?? Clock.today)
        return Section {
            Picker("対象期間", selection: Binding(get: { draft.period != nil }, set: { custom in
                draft.period = custom ? first...last : nil
            })) {
                Text("全期間").tag(false)
                Text("期間を指定").tag(true)
            }.pickerStyle(.segmented)
            if let period = draft.period {
                LabeledContent("開始月") {
                    YearMonthPicker(date: Binding(get: { period.lowerBound }, set: { date in
                        let start = Recap.monthStart(date)
                        draft.period = start...max(start, draft.period?.upperBound ?? start)
                    }))
                }
                LabeledContent("終了月") {
                    YearMonthPicker(date: Binding(get: { period.upperBound }, set: { date in
                        let end = Recap.monthStart(date)
                        draft.period = min(end, draft.period?.lowerBound ?? end)...end
                    }))
                }
            }
            LabeledContent("叶えたWish") {
                Text("\(film.periodTotal ?? 0)件").font(.headline).foregroundStyle(Theme.Color.green700)
            }
        } header: {
            Text("振り返る期間")
        } footer: {
            if film.periodTotal == 0 {
                Text("この期間に達成したWishはありません。期間を変更してください。")
            }
        }
    }

    @ViewBuilder private func memoryControls(_ all: Recap, eligible: Recap, film: Recap,
                                             pending: Bool, selected: Set<Int>) -> some View {
        periodControls(all, film: film)
        Section {
            Picker("入れる思い出", selection: $draft.mode) {
                ForEach(Recap.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            .onChange(of: draft.mode) { old, new in
                if new == .manual { choosingWishes = true }
                if new == .manual && old != .manual && !draft.hasManual {
                    var prior = draft
                    prior.mode = old
                    let previous = prior.candidates(in: all)
                    let automatic = engine.pending(previous) ? nil : engine.selected(previous)
                    draft.manual = Set(prior.film(from: all, automatic: automatic).items.map(\.id))
                    draft.hasManual = true
                }
            }
            if !film.items.isEmpty && !choosingWishes {
                Button { choosingWishes = true } label: {
                    HStack(spacing: 6) {
                        ForEach(film.items.prefix(5)) { wish in
                            Group {
                                if let id = wish.memoryID { MemoryThumbnail(id: id, size: 144) }
                                else {
                                    Text(wish.title).font(.caption2).lineLimit(2)
                                        .multilineTextAlignment(.center).padding(3)
                                }
                            }.frame(maxWidth: .infinity).frame(height: 58)
                                .background(Theme.Color.paper2).clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        if film.items.count > 5 {
                            Text("+\(film.items.count - 5)").font(.caption.bold())
                        }
                    }
                }.accessibilityLabel("ピックアップしたWishを確認")
            }
            if draft.mode == .manual && choosingWishes {
                Button("選択を解除") { draft.manual.removeAll() }
                    .font(.subheadline).disabled(draft.manual.isEmpty)
            }
            DisclosureGroup(draft.mode == .manual ? "Wishを選ぶ" : "選ばれたWishを確認・変更", isExpanded: $choosingWishes) {
                ForEach(eligible.items) { item in
                    row(item, selected: selected)
                }
            }
            .disabled(pending)
        } header: {
            HStack {
                Text("ピックアップ")
                Spacer()
                if pending { ProgressView().controlSize(.small) }
                else {
                    Text("\(selected.count) / \(Recap.limit)件").monospacedDigit()
                }
            }.textCase(nil)
        }
    }

    @ViewBuilder private var designControls: some View {
        Section {
            stylePicker.listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
        } header: {
            HStack {
                Text("スタイル")
                Spacer()
                Text("\(Recap.Style.allCases.firstIndex(of: draft.style).map { $0 + 1 } ?? 1) / \(Recap.Style.allCases.count)")
                    .monospacedDigit()
                Image(systemName: "arrow.left.and.right").accessibilityHidden(true)
            }.textCase(nil)
        }
        Section {
            HStack {
                Image(systemName: "pencil").foregroundStyle(Theme.Color.green700).accessibilityHidden(true)
                TextField(draft.style.defaultTitle, text: $draft.coverTitle,
                          prompt: Text(draft.style.defaultTitle).foregroundColor(Theme.Color.ink2))
                    .accessibilityLabel("表紙のタイトル")
                    .focused($naming)
                    .submitLabel(.done)
                if !draft.coverTitle.isEmpty {
                    Text("\(draft.coverTitle.count)/\(RecapDraft.titleLimit)")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    Button { draft.coverTitle = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.borderless).accessibilityLabel("元のタイトルに戻す")
                }
            }
        } header: { Text("表紙のタイトル") }
        Section {
            Toggle(isOn: $draft.titles) { Label("Wish名", systemImage: "textformat") }
            Toggle(isOn: $draft.showsTotal) { Label("叶えたWishの総数", systemImage: "checkmark.circle") }
            if draft.style.datesOptional {
                Toggle(isOn: $draft.showsDates) { Label("年月", systemImage: "calendar") }
            }
        } header: { Text("動画に表示する情報") }
    }

    var body: some View {
        let all = Recap(store.items)
        let eligible = draft.eligible(all)
        let input = draft.candidates(in: all)
        let pending = engine.pending(input)
        let film = draft.film(from: all, automatic: engine.selected(input))
        let selected = Set(film.items.map(\.id))
        NavigationStack {
            List {
                switch panel {
                case .memories:
                    memoryControls(all, eligible: eligible, film: film, pending: pending, selected: selected)
                case .design:
                    designControls
                case .music:
                    musicChoices
                }
            }
            .id(panel)
            .safeAreaInset(edge: .top, spacing: 0) { tabs }
            .scrollDismissesKeyboard(.interactively)
            .listSectionSpacing(12)
            .scrollContentBackground(.hidden).background(Theme.Color.paper1)
            .navigationTitle("ムービーを編集").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("リセット") { confirmReset = true }.disabled(draft == RecapDraft())
                        .confirmationDialog("編集内容をリセットしますか？", isPresented: $confirmReset, titleVisibility: .visible) {
                            Button("おまかせに戻す", role: .destructive) {
                                stopMusic(); naming = false; choosingWishes = false
                                draft = RecapDraft(); panel = .memories
                            }
                            Button("キャンセル", role: .cancel) {}
                        } message: { Text("Wishと写真・動画はそのまま残ります。") }
                }
                ToolbarItem(placement: .confirmationAction) { Button("完了") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button {
                    naming = false
                    stopMusic()
                    playing = true
                } label: {
                    Label(pending ? "思い出を選んでいます…" : eligible.items.isEmpty ? "期間を変更してください" : film.items.isEmpty ? (draft.mode == .media || !draft.titles ? "写真・動画を追加してください" : "思い出を選んでください") :
                            "\(film.items.count)件を再生  ·  \(film.durationText)", systemImage: "play.fill")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).disabled(film.items.isEmpty)
                    .padding(.horizontal, 20).padding(.vertical, 10).background(.regularMaterial)
            }
            .sheet(item: $editing) { item in MemorySheet(item: item) }
            .fullScreenCover(isPresented: $playing) { MoviePreview(film: film, engine: engine) }
        }
        .tint(Theme.Color.green700)
        .task(id: input) { await engine.select(input) }
        .task(id: film.posterKey) {
            posters = [:]
            let images = await RecapMovie.posters(film)
            if !Task.isCancelled { posters = images }
        }
        .onDisappear { stopMusic() }
        .onChange(of: phase) { _, phase in
            if phase != .active { stopMusic() }
            if phase == .background && !playing { engine.reset() }
        }
        .onChange(of: film.visualTrack) { _, _ in if !playing { engine.reset() } }
    }
    private func row(_ item: BucketItem, selected: Set<Int>) -> some View {
        let included = selected.contains(item.id)
        return HStack {
            Button {
                var next = selected
                if included { next.remove(item.id) } else { next.insert(item.id) }
                draft.manual = next
                draft.hasManual = true
                draft.mode = .manual
            } label: {
                HStack {
                    Image(systemName: included ? "checkmark.circle.fill" : "circle").font(.title2)
                    VStack(alignment: .leading) {
                        if let date = item.doneAt { Text(Recap.month(date)).font(.caption).foregroundStyle(.secondary) }
                        Text(item.title).foregroundStyle(Theme.Color.ink0)
                    }
                    Spacer()
                }.contentShape(Rectangle())
            }
            .disabled((!included && selected.count >= Recap.limit) || (!draft.titles && item.memoryID == nil))
            .accessibilityValue(included ? "選択中" : "未選択")
            Button { stopMusic(); editing = item } label: {
                Group {
                    if let id = item.memoryID { MemoryThumbnail(id: id, size: 192) }
                    else { Image(systemName: "photo.badge.plus") }
                }.frame(width: 54, height: 54).background(Theme.Color.paper2).clipShape(RoundedRectangle(cornerRadius: 10))
            }.accessibilityLabel("「\(item.title)」の写真・動画")
        }.buttonStyle(.borderless)
    }
}

private struct MoviePreview: View {
    let film: Recap
    @ObservedObject var engine: RecapPlayer
    var selecting = false
    var edit: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    // Keep share URLs alive while another app is foregrounded, but revalidate
    // Photos before allowing this preview to play or export again.
    @State private var backgroundMovie: RecapMovie.Result?
    @State private var player: AVPlayer?
    @State private var saved = false
    @State private var saving = false
    @State private var ended = false
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var issue: SaveIssue?

    private enum SaveIssue: Int, Identifiable {
        case access, write
        var id: Int { rawValue }
    }

    @MainActor private func save(_ movie: RecapMovie.Result) {
        guard !saving, !saved else { return }
        saving = true
        player?.pause()
        Task {
            defer { saving = false }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else { issue = .access; return }
            do {
                let url = movie.url
                try await PHPhotoLibrary.shared().performChanges {
                    _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                }
                if engine.result === movie { saved = true }
            } catch { issue = .write }
        }
    }

    private func actions(_ movie: RecapMovie.Result) -> some View {
        VStack(spacing: 10) {
            if movie.missing > 0 {
                Text(film.mediaOnly || !film.titles ? "読み込めなかった\(movie.missing)件を除きました。" :
                        "読み込めなかった\(movie.missing)件はWish名で表示しています。")
                    .font(.caption)
            }
            if movie.stillVideos > 0 {
                Text("動画\(movie.stillVideos)件は静止画で表示しています。").font(.caption)
            }
            MovieActions(movie: movie, saving: saving, saved: saved,
                         save: { save(movie) }, pause: { player?.pause() })
        }
        .multilineTextAlignment(.center).padding(.horizontal, 20)
        .alert(item: $issue) { issue in
            if issue == .access {
                return Alert(title: Text("写真への追加を許可してください"),
                    message: Text("設定でWishesに写真への追加を許可すると、動画を保存できます。"),
                    primaryButton: .default(Text("設定を開く")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }, secondaryButton: .cancel(Text("閉じる")))
            }
            return Alert(title: Text("動画を保存できませんでした"), message: Text("端末の空き容量を確認して、もう一度お試しください。"))
        }
    }

    private var preparation: some View {
        VStack(spacing: 18) {
            if film.items.isEmpty && !selecting {
                Image(systemName: "photo.on.rectangle").font(.largeTitle)
                Text("再生できる思い出がありません。").multilineTextAlignment(.center)
                Button("思い出を選び直す") { dismiss(); edit?() }.buttonStyle(.bordered)
            } else if let error = engine.error {
                Image(systemName: "exclamationmark.circle").font(.largeTitle)
                Text(error).multilineTextAlignment(.center)
                Button("もう一度試す") { engine.prepare(film, force: true) }.buttonStyle(.bordered)
            } else {
                Image(systemName: film.style.icon).font(.largeTitle)
                Text(film.range).font(.headline).lineLimit(1).minimumScaleFactor(0.65)
                ProgressView(value: engine.progress).tint(.white)
                Text(engine.progress < 0.1 ? "思い出を読み込んでいます…" :
                        engine.progress >= 0.95 ? "仕上げています…" : "思い出をつないでいます…")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 36).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func playback(_ player: AVPlayer, _ movie: RecapMovie.Result) -> some View {
        let layout = heightClass == .compact ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 10))
        return layout {
            VideoPlayer(player: player)
                .overlay {
                    if ended {
                        Button {
                            ended = false
                            player.seek(to: .zero)
                            player.play()
                        } label: {
                            Label("もう一度見る", systemImage: "arrow.counterclockwise")
                                .font(.headline).padding().background(.ultraThinMaterial, in: Capsule())
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { event in
                    if let item = event.object as? AVPlayerItem, item === player.currentItem { ended = true }
                }
                .onReceive(player.publisher(for: \.timeControlStatus)) { if $0 == .playing { ended = false } }
            if heightClass == .compact {
                ScrollView { actions(movie) }.frame(maxWidth: 330)
            } else {
                actions(movie)
            }
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button("閉じる") { dismiss() }.frame(minHeight: 44)
                Spacer()
                Text(film.style.rawValue).font(.subheadline.bold())
                Spacer()
                Button("編集") { dismiss(); edit?() }.frame(minHeight: 44)
            }.padding(.horizontal).disabled(saving)
            if let player, let movie = engine.result {
                playback(player, movie)
            } else { preparation }
        }
        .frame(maxWidth: .infinity).background(.black).preferredColorScheme(.dark).tint(.white)
        .onChange(of: film, initial: true) { _, film in engine.prepare(film) }
        .onChange(of: engine.result?.url, initial: true) { _, url in
            player?.pause()
            if url != nil { backgroundMovie = nil }
            player = url.map { AVPlayer(url: $0) }
            saved = false
            ended = false
            if phase == .active { player?.play() }
        }
        .onChange(of: phase) { _, next in
            if next != .active { player?.pause() }
            if next == .background {
                backgroundMovie = engine.result
                engine.reset()
            }
            if next == .active && engine.error == nil { engine.prepare(film) }
        }
        .onDisappear {
            player?.pause()
            player = nil
            if engine.result == nil { engine.reset() }
        }
    }
}

private struct MovieActions: View {
    let movie: RecapMovie.Result
    let saving: Bool
    let saved: Bool
    let save: () -> Void
    let pause: () -> Void
    @State private var choosingAudio = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var shareLabel: some View {
        Label("共有", systemImage: "square.and.arrow.up")
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(.black).background(.white, in: Capsule())
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Button(action: save) {
                Label(saving ? "保存中…" : saved ? "保存済み" : "写真に保存",
                      systemImage: saved ? "checkmark.circle.fill" : "square.and.arrow.down")
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.white.opacity(0.16), in: Capsule())
            }.disabled(saved || saving)
            if movie.hasSoundtrack {
                Button {
                    pause()
                    choosingAudio = true
                } label: { shareLabel }
                .accessibilityHint("音楽を付けるか選んでから共有先を選びます")
            } else {
                ShareLink(item: movie.silentURL) { shareLabel }
                    .simultaneousGesture(TapGesture().onEnded { pause() })
            }
        }
        .font(.subheadline.bold())
        .sheet(isPresented: $choosingAudio) {
            NavigationStack {
                List {
                    Section {
                        ShareLink(item: movie.url) {
                            option("音楽付き", "再生した音楽をそのまま使う", "music.note")
                        }
                        ShareLink(item: movie.silentURL) {
                            option("音楽なし", "投稿先で好きな曲を付けたいときに", "speaker.slash")
                        }
                    }
                }
                .navigationTitle("動画を共有").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("閉じる") { choosingAudio = false }
                    }
                }
            }
            .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(285), .large])
            .presentationDragIndicator(.visible)
        }
    }

    private func option(_ title: String, _ detail: String, _ icon: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title3).frame(width: 26).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }.multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            Image(systemName: "square.and.arrow.up").foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .foregroundStyle(.primary).padding(.vertical, 8).contentShape(Rectangle())
    }
}
