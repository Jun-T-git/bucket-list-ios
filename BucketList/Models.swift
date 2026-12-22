import Foundation
import SwiftUI
import Combine
import UserNotifications
import WidgetKit

// MARK: - Feature flags

enum FeatureFlags {
    // Pro / in-app purchase. Disabled for the initial free release (the Paid
    // Apps agreement / IAP product aren't set up in App Store Connect yet).
    // While false: no Paywall or purchase/restore UI is shown, StoreKit is never
    // touched, and URL auto-import is UNLIMITED for everyone (no free-quota wall
    // with no way past it). Flip to `true` once the IAP `teratech.BucketList.pro`
    // and the Paid Apps agreement are live, and the paid gating returns as-is.
    static let proEnabled = false
}

// MARK: - Screenshot mode (DEBUG only)
// Drives App Store screenshot capture: launched with SCREENSHOTS=1 the app skips
// the splash/onboarding, loads a curated demo dataset with a pinned date, and
// opens the tab named by SCREEN (home/records/settings/add). Compiled out of
// Release entirely, so it can never affect the shipped app.
enum Screenshots {
    static var isOn: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["SCREENSHOTS"] == "1"
        #else
        return false
        #endif
    }
    static var screen: String? {
        #if DEBUG
        return ProcessInfo.processInfo.environment["SCREEN"]
        #else
        return nil
        #endif
    }
}

// MARK: - Priority
// Three levels, weighted top → maybe → someday. Visualized as green depth.

enum Priority: String, Codable, CaseIterable, Identifiable {
    case top
    case maybe
    case someday

    var id: String { rawValue }

    var ja: String {
        switch self {
        case .top: return "高"
        case .maybe: return "中"
        case .someday: return "低"
        }
    }
    var color: Color {
        switch self {
        case .top: return Theme.Color.green700
        case .maybe: return Theme.Color.green500
        case .someday: return Theme.Color.green300
        }
    }
    var weight: Int {
        switch self {
        case .top: return 3
        case .maybe: return 2
        case .someday: return 1
        }
    }

    static let order: [Priority] = [.top, .maybe, .someday]
}

// MARK: - Season
// 4 seasons + special "any". Months stored separately as "m1"…"m12" strings.
// An item carries an array of SeasonTag values (multi-select).

enum Season: String, Codable, CaseIterable, Identifiable {
    case spring, summer, fall, winter

    var id: String { rawValue }

    var ja: String {
        switch self {
        case .spring: return "春"
        case .summer: return "夏"
        case .fall: return "秋"
        case .winter: return "冬"
        }
    }
    var months: [Int] {
        switch self {
        case .spring: return [3, 4, 5]
        case .summer: return [6, 7, 8]
        case .fall:   return [9, 10, 11]
        case .winter: return [12, 1, 2]
        }
    }
    var monthsDisplay: String {
        months.map(String.init).joined(separator: "·")
    }
    static let order: [Season] = [.spring, .summer, .fall, .winter]

    static func of(month: Int) -> Season {
        switch month {
        case 3...5:  return .spring
        case 6...8:  return .summer
        case 9...11: return .fall
        default:     return .winter
        }
    }

    // The 4 seasons in temporal order starting from `season` — used by the
    // report's "これからの季節" so "now" always leads.
    static func upcoming(from season: Season) -> [Season] {
        guard let idx = order.firstIndex(of: season) else { return order }
        return (0..<4).map { order[(idx + $0) % 4] }
    }
}

// A SeasonTag is the multi-select element used on items: one of the four
// seasons, or the "any" wildcard. (Month-level granularity was removed — four
// seasons are enough.)
enum SeasonTag: Codable, Hashable, Identifiable {
    case season(Season)
    case any

    var id: String { storageKey }

    var storageKey: String {
        switch self {
        case .season(let s): return s.rawValue
        case .any:           return "any"
        }
    }
    var ja: String {
        switch self {
        case .season(let s): return s.ja
        case .any:           return "いつでも"
        }
    }

    static func from(key: String) -> SeasonTag? {
        if key == "any" { return .any }
        if let s = Season(rawValue: key) { return .season(s) }
        // Backward compat: legacy month keys ("m4" 等) fold into their season so
        // existing data isn't lost when months were removed.
        if key.hasPrefix("m"), let n = Int(key.dropFirst()), (1...12).contains(n) {
            return .season(Season.of(month: n))
        }
        return nil
    }
}

// MARK: - Tag
// 4 built-in + up to MAX_CUSTOM_TAGS user-defined.

struct TagDef: Identifiable, Codable, Equatable, Hashable {
    let key: String
    var ja: String
    let builtin: Bool
    // Optional natural-language description with examples. Fed to the on-device
    // model so it classifies by meaning, not just the label. Built-ins ship with
    // a default; custom tags can set their own (see the tag editor).
    var desc: String? = nil
    var id: String { key }
}

enum Tags {
    static let defaults: [TagDef] = [
        TagDef(key: "food",     ja: "飲食",     builtin: true,
               desc: "飲食店・カフェ・喫茶・レストラン・バー・居酒屋・料理・グルメ・レシピなど。「カニを食べたい」「ABC Cafeに行きたい」「スターバックス東京駅前店に行きたい」など。店名に「店」が付いても飲食店なら飲食。"),
        TagDef(key: "travel",   ja: "旅行",     builtin: true,
               desc: "旅行・宿・ホテル・旅館・観光地・温泉・名所など。「沖縄に行きたい」「星のや京都に泊まりたい」「四万温泉に行きたい」など。"),
        TagDef(key: "leisure",  ja: "レジャー", builtin: true,
               desc: "映画・動画・イベント・ライブ・アクティビティ・公園・美術館・自然・体験など。「あの映画を見たい」「チームラボに行きたい」「フジロックに行きたい」など。"),
        TagDef(key: "shopping", ja: "お買い物", builtin: true,
               desc: "ネット通販や店で買う「モノ・商品」。「あのスニーカーを買いたい」「新しいカメラが欲しい」「Amazonのあれを試したい」など。飲食店・カフェなど“行く場所”は含めない。"),
    ]
    static let maxCustom = 10
}

// How a tag applies across a set of selected items (bulk tag editing).
enum TagCoverage { case all, some, none }

// MARK: - Item

// A nil edit preserves a previously attached memory when checking off again.
// An explicit edit with a nil identifier removes only the Photos reference.
struct AchievementMemory: Equatable {
    let identifier: String?
}

struct BucketItem: Identifiable, Codable, Equatable, Hashable {
    var id: Int
    var title: String
    var priority: Priority
    var seasons: [SeasonTag]
    var tags: [String]      // tag keys
    var meta: String
    var done: Bool
    var memoryID: String? // PHAsset.localIdentifier only
    var doneAt: Date?       // when it was checked off — drives the report
    // Only an explicit day selection is a calendar annotation. A check-off timestamp
    // or the first of a month from the legacy picker does not establish the day.
    private var confirmedDay: DateComponents?
    var calendarDay: Int? { confirmedDay?.day }

    mutating func recordAchievement(_ date: Date, day: Int?, memory: AchievementMemory? = nil) {
        if let memory { memoryID = memory.identifier }
        doneAt = date
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        confirmedDay = day != nil && day == parts.day ? parts : nil
    }

    var via: String?
    var url: String?
    var savedAt: String
    // Only a token survives a quick save. Never persist the screenshot or OCR transcript.
    var pendingCapture: UUID?

    // Seasons with the "empty means いつでも" rule applied — an item with no
    // season tags behaves as `.any`. Filtering, sorting, counting, the report and
    // the row all read this instead of re-deriving `seasons.isEmpty ? [.any] : …`.
    var normalizedSeasons: [SeasonTag] { seasons.isEmpty ? [.any] : seasons }

    // Decode tolerantly — older payloads may lack `tags` / `doneAt`.
    enum CodingKeys: String, CodingKey {
        case id, title, priority, seasons, tags, meta, done, doneAt, via, url, savedAt, pendingCapture, memoryID, confirmedDay
    }
    init(id: Int, title: String, priority: Priority, seasons: [SeasonTag],
         tags: [String], meta: String, done: Bool, doneAt: Date? = nil,
         via: String?, url: String?, savedAt: String) {
        self.id = id; self.title = title; self.priority = priority
        self.seasons = seasons; self.tags = tags; self.meta = meta
        self.done = done; self.doneAt = doneAt
        self.via = via; self.url = url; self.savedAt = savedAt
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        priority = try c.decode(Priority.self, forKey: .priority)
        let seasonKeys = try c.decode([String].self, forKey: .seasons)
        // Fold + de-dup: legacy month keys map to their season, which can collide
        // with an existing season tag on the same item.
        var seenSeasons = Set<SeasonTag>()
        seasons = seasonKeys.compactMap(SeasonTag.from(key:)).filter { seenSeasons.insert($0).inserted }
        tags = (try? c.decode([String].self, forKey: .tags)) ?? []
        meta = (try? c.decode(String.self, forKey: .meta)) ?? ""
        done = (try? c.decode(Bool.self, forKey: .done)) ?? false
        memoryID = try? c.decode(String.self, forKey: .memoryID)
        doneAt = try? c.decode(Date.self, forKey: .doneAt)
        // An explicitly picked civil day stays the same when a backup is opened abroad.
        if let stamp = doneAt, let parts = try? c.decode(DateComponents.self, forKey: .confirmedDay),
           let y = parts.year, let m = parts.month, let d = parts.day,
           (1...9999).contains(y), (1...12).contains(m), (1...31).contains(d) {
            let cal = Calendar(identifier: .gregorian)
            let local = DateComponents(year: y, month: m, day: d, hour: 12)
            if local.isValidDate(in: cal), let noon = cal.date(from: local),
               abs(noon.timeIntervalSince(stamp)) < 48 * 3600 {
                confirmedDay = DateComponents(year: y, month: m, day: d)
                doneAt = noon
            }
        }
        via  = try? c.decode(String.self, forKey: .via)
        url  = try? c.decode(String.self, forKey: .url)
        pendingCapture = try? c.decode(UUID.self, forKey: .pendingCapture)
        savedAt = (try? c.decode(String.self, forKey: .savedAt)) ?? ""
        // Items checked off before doneAt existed: approximate with savedAt
        // so the report doesn't silently drop them.
        if done && doneAt == nil {
            // A coordinated write re-decodes the file and compares values.
            // Missing legacy dates must not change by milliseconds on every read.
            doneAt = BucketItem.parseSavedAt(savedAt) ?? Clock.calendar.startOfDay(for: Clock.today)
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(priority, forKey: .priority)
        try c.encode(seasons.map(\.storageKey), forKey: .seasons)
        try c.encode(tags, forKey: .tags)
        try c.encode(meta, forKey: .meta)
        try c.encode(done, forKey: .done)
        try c.encodeIfPresent(memoryID, forKey: .memoryID)
        try c.encodeIfPresent(doneAt, forKey: .doneAt)
        try c.encodeIfPresent(confirmedDay, forKey: .confirmedDay)
        try c.encodeIfPresent(via, forKey: .via)
        try c.encodeIfPresent(url, forKey: .url)
        try c.encode(savedAt, forKey: .savedAt)
        try c.encodeIfPresent(pendingCapture, forKey: .pendingCapture)
    }

    // Shared formatter for the "yyyy·MM·dd" savedAt string (mid-dot separated).
    // Built once — DateFormatter creation is expensive — and only ever read,
    // so it's safe to share across the app and the Share Extension.
    static let savedAtFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy·MM·dd"
        return df
    }()

    static func parseSavedAt(_ s: String) -> Date? {
        savedAtFormatter.date(from: s)
    }
}

// MARK: - Clock
// Live "today". The whole product is timing-based nudges, so this must be
// real time. `override` lets previews / design screenshots pin a date
// (e.g. 2026-05-22) without faking time for actual users.

enum Clock {
    static var override: Date? = nil

    static var today: Date { override ?? Date() }
    static var calendar: Calendar { Calendar.current }

    static var month: Int { calendar.component(.month, from: today) }
    static var day: Int { calendar.component(.day, from: today) }
    static var year: Int { calendar.component(.year, from: today) }
    // 1 = Sunday … 7 = Saturday (Gregorian default)
    static var weekday: Int { calendar.component(.weekday, from: today) }
    static var season: Season { Season.of(month: month) }
    static var nextMonth: Int { month == 12 ? 1 : month + 1 }

    // A whole-number day index that advances by 1 each calendar day. Used as a
    // deterministic seed so tied suggestions can take turns day by day without
    // ever being truly random (stable within a day, reproducible in tests).
    static var dayOrdinal: Int { calendar.ordinality(of: .day, in: .era, for: today) ?? 0 }

    // Timing-frame cues (concept §5-③: 金曜→今週末, 月初→今月, 年末→今年).
    static var isWeekendish: Bool { weekday == 6 || weekday == 7 || weekday == 1 } // Fri/Sat/Sun
    static var isMonthStart: Bool { day <= 7 }
    static var isYearEnd: Bool { month == 12 && day >= 15 }
    // Last month of the current season — "夏が終わる前に" territory.
    static var isSeasonClosing: Bool { Season.of(month: nextMonth) != season }
}

// MARK: - WishLink
// The single definition of the widget→app deep link. The home-screen widget
// tags each pick with `WishLink.url(id:)`; tapping activates the app, which
// resolves it back via `WishLink.itemID(from:)` and opens that very wish.
// Shared by both targets so the format can never drift. A missing/registered
// URL scheme isn't required — WidgetKit routes a widget's own URL to its
// containing app; if it ever fails to resolve, the app simply opens as before.

enum WishLink {
    static let scheme = "wishes"
    static let itemHost = "item"

    static func url(id: Int) -> URL { URL(string: "\(scheme)://\(itemHost)/\(id)")! }

    static func itemID(from url: URL) -> Int? {
        guard url.scheme == scheme, url.host == itemHost else { return nil }
        return Int(url.lastPathComponent)
    }
}

// MARK: - Seed
// Demo tags and curated data used by screenshot mode.

enum Seed {
    static let customTags: [TagDef] = [
        TagDef(key: "c-learn", ja: "学び", builtin: false),
        TagDef(key: "c-relax", ja: "のんびり", builtin: false),
    ]

    // Pinned "today" for screenshots: a summer Friday so the home hero shows a
    // 今週末 frame and the report's 今年 = 2026 has a full history.
    static let screenshotDate: Date =
        BucketItem.parseSavedAt("2026·07·17") ?? Date()

    // Curated demo data for App Store screenshots (DEBUG screenshot mode only).
    // A lively open list plus a spread of 2026 achievements so the レポート chart
    // and pace card look real.
    static let screenshotItems: [BucketItem] = [
        // open — summer-forward for a July capture
        .init(id: 1, title: "代々木公園のあの蕎麦屋に行く", priority: .top, seasons: [.any],
              tags: ["food"], meta: "東京・渋谷", done: false,
              via: "X", url: "x.com/foodie_tk/…", savedAt: "2026·07·02"),
        .init(id: 2, title: "海でBBQ", priority: .top,
              seasons: [.season(.summer)],
              tags: ["food", "leisure"], meta: "夏のうちに", done: false,
              via: nil, url: nil, savedAt: "2026·06·30"),
        .init(id: 3, title: "富士山を見にドライブ", priority: .maybe, seasons: [.season(.summer)],
              tags: ["travel", "leisure"], meta: "晴れた日に", done: false,
              via: "YouTube", url: "youtu.be/fuji-drive", savedAt: "2026·06·18"),
        .init(id: 4, title: "一人で映画館", priority: .top, seasons: [.any],
              tags: ["leisure", "c-relax"], meta: "名画座", done: false,
              via: nil, url: nil, savedAt: "2026·06·10"),
        .init(id: 5, title: "京都の紅葉", priority: .maybe, seasons: [.season(.fall)],
              tags: ["travel", "leisure"], meta: "11月中旬", done: false,
              via: "YouTube", url: "youtu.be/kyoto-momiji", savedAt: "2026·05·28"),
        .init(id: 6, title: "カニを食べる", priority: .maybe,
              seasons: [.season(.winter)],
              tags: ["food", "travel"], meta: "北陸", done: false,
              via: nil, url: nil, savedAt: "2026·05·14"),
        .init(id: 7, title: "友達と銭湯", priority: .top,
              seasons: [.season(.winter), .season(.fall)],
              tags: ["leisure", "c-relax"], meta: "寒くなったら", done: false,
              via: nil, url: nil, savedAt: "2026·05·09"),
        .init(id: 8, title: "オーロラを見に行く", priority: .someday,
              seasons: [.season(.winter)],
              tags: ["travel"], meta: "アイスランド", done: false,
              via: "Safari", url: "iceland-aurora.example.com/tours", savedAt: "2026·04·22"),
        .init(id: 9, title: "アメリカ西海岸を旅する", priority: .someday, seasons: [.season(.summer)],
              tags: ["travel"], meta: "長期休暇", done: false,
              via: nil, url: nil, savedAt: "2026·03·30"),
        .init(id: 10, title: "小説を一冊書く", priority: .someday, seasons: [.any],
              tags: ["c-learn"], meta: "締切なし", done: false,
              via: nil, url: nil, savedAt: "2026·02·08"),
        // done — a 2026 achievement trail for the report
        .init(id: 11, title: "江ノ島で夕日を見る", priority: .maybe,
              seasons: [.season(.summer)], tags: ["leisure", "travel"], meta: "",
              done: true, doneAt: BucketItem.parseSavedAt("2026·06·28"),
              via: nil, url: nil, savedAt: "2026·06·01"),
        .init(id: 12, title: "友達と海鮮丼", priority: .top, seasons: [.any],
              tags: ["food"], meta: "", done: true,
              doneAt: BucketItem.parseSavedAt("2026·05·10"),
              via: nil, url: nil, savedAt: "2026·04·20"),
        .init(id: 13, title: "春のうちに花見", priority: .top,
              seasons: [.season(.spring)], tags: ["leisure"], meta: "",
              done: true, doneAt: BucketItem.parseSavedAt("2026·04·05"),
              via: nil, url: nil, savedAt: "2026·03·12"),
        .init(id: 14, title: "新しいカメラを買う", priority: .maybe, seasons: [.any],
              tags: ["shopping"], meta: "", done: true,
              doneAt: BucketItem.parseSavedAt("2026·03·22"),
              via: nil, url: nil, savedAt: "2026·02·28"),
        .init(id: 15, title: "河津桜を見にいく", priority: .maybe,
              seasons: [.season(.spring)], tags: ["travel", "leisure"], meta: "",
              done: true, doneAt: BucketItem.parseSavedAt("2026·03·01"),
              via: nil, url: nil, savedAt: "2026·02·10"),
        .init(id: 16, title: "苺狩り", priority: .maybe, seasons: [.season(.winter)],
              tags: ["food", "leisure"], meta: "", done: true,
              doneAt: BucketItem.parseSavedAt("2026·02·15"),
              via: nil, url: nil, savedAt: "2026·01·25"),
        .init(id: 17, title: "初詣に行く", priority: .top, seasons: [.season(.winter)],
              tags: ["leisure"], meta: "", done: true,
              doneAt: BucketItem.parseSavedAt("2026·01·03"),
              via: nil, url: nil, savedAt: "2025·12·20"),
    ]
}

// MARK: - Tweaks
// Mirror the Tweaks panel — these settings live in AppStore.

struct Tweaks: Codable, Equatable {
    var seasonNudge: Bool = true
    var weekendNudge: Bool = true
    var monthEndNudge: Bool = true
    var autoClassify: Bool = true
    // Usage analytics opt-out (設定 → プライバシー). On by default; the events
    // themselves carry no user text — see Analytics.swift.
    var analyticsEnabled: Bool = true
    var yearGoal: Int = 100         // default annual goal — fallback for years without an override
    var yearGoals: [Int: Int] = [:] // per-year goal overrides (year → goal)
    var userName: String = "あなた"

    init() {}

    // Tolerant decode — fields added in later versions fall back to their
    // defaults instead of discarding the user's whole settings blob.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seasonNudge = (try? c.decode(Bool.self, forKey: .seasonNudge)) ?? true
        weekendNudge = (try? c.decode(Bool.self, forKey: .weekendNudge)) ?? true
        monthEndNudge = (try? c.decode(Bool.self, forKey: .monthEndNudge)) ?? true
        autoClassify = (try? c.decode(Bool.self, forKey: .autoClassify)) ?? true
        analyticsEnabled = (try? c.decode(Bool.self, forKey: .analyticsEnabled)) ?? true
        yearGoal = (try? c.decode(Int.self, forKey: .yearGoal)) ?? 100
        yearGoals = (try? c.decode([Int: Int].self, forKey: .yearGoals)) ?? [:]
        userName = (try? c.decode(String.self, forKey: .userName)) ?? "あなた"
    }
}

// MARK: - Filters

// Done / not-done is a filter axis like the others — empty selection shows both.
enum ItemStatus: String, Codable, CaseIterable, Identifiable, Hashable {
    case open, done
    var id: String { rawValue }
    var ja: String { self == .open ? "未達成" : "達成" }
}

// Which achievement year the report and list are scoped to. `.all` is the
// lifetime view; `.year` pins a single calendar year. Defaults to the current
// year so "達成実績" reads as this year unless the user reaches back.
enum YearScope: Equatable, Hashable {
    case all          // すべて（累計）
    case year(Int)    // 特定の年
}

struct Filters: Equatable, Codable {
    var priority: Set<Priority> = []
    var seasons: Set<SeasonTag> = []
    var tags: Set<String> = []
    var statuses: Set<ItemStatus> = []

    var activeCount: Int { priority.count + seasons.count + tags.count + statuses.count }
    var isEmpty: Bool { activeCount == 0 }

    mutating func clear() {
        priority.removeAll(); seasons.removeAll(); tags.removeAll(); statuses.removeAll()
    }
}

// Pure filter evaluation shared by list filtering and badge counts.
extension Filters {
    func passes(filterPriority it: BucketItem) -> Bool {
        self.priority.isEmpty || self.priority.contains(it.priority)
    }
    func passes(filterStatus it: BucketItem) -> Bool {
        self.statuses.isEmpty || self.statuses.contains(it.done ? .done : .open)
    }
    func passes(filterSeasons it: BucketItem) -> Bool {
        if self.seasons.isEmpty { return true }
        let itemTags = it.normalizedSeasons
        return self.seasons.contains { itemTags.contains($0) }
    }
    func passes(filterTags it: BucketItem) -> Bool {
        self.tags.isEmpty || it.tags.contains(where: self.tags.contains)
    }

    // Each axis ignores its own selection. Year scope remains independent,
    // matching the existing badges (which include all achievement years).
    func counts(in items: [BucketItem], allTags: [TagDef]) -> (
        priority: [Priority: Int], seasons: [SeasonTag: Int],
        tags: [String: Int], statuses: [ItemStatus: Int]
    ) {
        var prio: [Priority: Int] = [:]
        var seas: [SeasonTag: Int] = [:]
        var tags: [String: Int] = [:]
        for tag in allTags { tags[tag.key] = 0 }
        var stat: [ItemStatus: Int] = [.open: 0, .done: 0]

        for item in items {
            let priorityOK = passes(filterPriority: item)
            let seasonsOK = passes(filterSeasons: item)
            let tagsOK = passes(filterTags: item)
            let statusOK = passes(filterStatus: item)
            if seasonsOK && tagsOK && statusOK {
                prio[item.priority, default: 0] += 1
            }
            if priorityOK && tagsOK && statusOK {
                // Count each season once even in legacy data with duplicate tags.
                let itemSeasons = item.normalizedSeasons
                for season in Season.order {
                    let tag = SeasonTag.season(season)
                    if itemSeasons.contains(tag) { seas[tag, default: 0] += 1 }
                }
                if itemSeasons.contains(.any) { seas[.any, default: 0] += 1 }
            }
            if priorityOK && seasonsOK && statusOK {
                for key in item.tags { tags[key, default: 0] += 1 }
            }
            if priorityOK && seasonsOK && tagsOK {
                stat[item.done ? .done : .open, default: 0] += 1
            }
        }
        return (prio, seas, tags, stat)
    }
}

// The user's persisted view configuration — sort field, sort direction, and
// the active filter selection. Saved as a single blob so it survives launches.
struct ViewPrefs: Codable, Equatable {
    var sortMode: SortMode = .recommended
    var sortAscending: Bool = false
    var filters: Filters = Filters()
}

enum SortMode: String, Codable, CaseIterable, Identifiable {
    case recommended, priority, added, season, name, completed
    var id: String { rawValue }
    var ja: String {
        switch self {
        case .recommended: return "おすすめ順"
        case .priority:    return "優先度順"
        case .added:       return "追加順"
        case .season:      return "季節順"
        case .name:        return "名前順"
        case .completed:   return "達成順"
        }
    }
    // Human labels for the two directions, per mode. `.down` is the natural
    // order sort() produces; `.up` is its reverse. Concrete words ("新しい順"
    // / "古い順") read far more clearly than abstract 昇順/降順.
    var directionLabels: (down: String, up: String) {
        switch self {
        case .recommended: return ("標準", "逆順")
        case .priority:    return ("高い順", "低い順")
        case .added:       return ("新しい順", "古い順")
        case .season:      return ("近い順", "遠い順")
        case .name:        return ("あ→ん", "ん→あ")
        case .completed:   return ("達成が先", "未達成が先")
        }
    }
}

// MARK: - AppStore
// Single source of truth for items, custom tags, filters, sort, tweaks,
// transient sheet/toast state. Mirrors the React App() component.

final class AppStore: ObservableObject {

    // Persistent
    @Published private(set) var items: [BucketItem]
    @Published private(set) var customTags: [TagDef] {
        didSet { rebuildTagCache() }
    }

    // Set when the store on disk was present but unreadable at launch. The UI
    // surfaces a gentle notice instead of pretending the (now empty) working
    // set is the user's real data — and we avoid auto-persisting over the file.
    @Published var storageUnreadable: Bool = false
    @Published var tweaks: Tweaks {
        didSet {
            persistTweaks()
            // Persist first: Analytics reads the toggle back from the suite, so
            // an opt-out is honored before any event below could be sent.
            if oldValue.analyticsEnabled != tweaks.analyticsEnabled {
                Analytics.setEnabled(tweaks.analyticsEnabled)
            }
            Analytics.settingsChanged(from: oldValue, to: tweaks)
        }
    }

    // View configuration — persisted across launches as a single ViewPrefs blob.
    @Published var filters = Filters() {
        didSet { persistPrefs(); Analytics.filterChanged(from: oldValue, to: filters) }
    }
    @Published var sortMode: SortMode = .recommended {
        didSet {
            persistPrefs()
            if oldValue != sortMode { Analytics.sortChanged(mode: sortMode, ascending: sortAscending) }
        }
    }
    @Published var sortAscending: Bool = false {
        didSet {
            persistPrefs()
            if oldValue != sortAscending { Analytics.sortChanged(mode: sortMode, ascending: sortAscending) }
        }
    }

    // Transient
    // Which achievement year the list is scoped to. Kept out of ViewPrefs on
    // purpose: it resets to the current year every launch, so it never goes
    // stale (a persisted "2025" would silently hide this year's items next
    // January). Only filters done items — open plans always show.
    @Published var achievementYear: YearScope = .year(Clock.year)
    @Published var nudgeDismissed = false
    @Published var toast: String = ""
    // Undo action attached to the most recent toast (e.g. "削除した。元に戻す").
    // Cleared when the toast times out or the action runs.
    @Published var toastUndo: (() -> Void)? = nil
    @Published var toastUndoLabel: String? = nil
    @Published var selectedTab: Tab = .home {
        didSet {
            if oldValue != selectedTab {
                Haptics.select()
                Analytics.screen(selectedTab.analyticsName)
            }
        }
    }

    // Drives the first-launch onboarding cover. Seeded from the persisted flag
    // in init; flipped off (and persisted) when the walkthrough finishes.
    @Published var showOnboarding: Bool = false

    enum Tab: Hashable { case home, records, settings }

    // Soft-delete buffers used to power Undo on remove(id:) / removeMany(ids:).
    private var pendingUndo: (item: BucketItem, index: Int)?
    private var pendingUndoMany: [(item: BucketItem, index: Int)]?
    private var toastToken: UUID = UUID()

    private(set) var lastDocumentSaveSucceeded = false

    init() {
        Analytics.prepareFirstValueScope()
        // Move any pre-App-Group data into the shared suite, then into the
        // file-coordinated store, before the first read — so existing users
        // keep their list across both migrations.
        Storage.migrateFromStandardIfNeeded()
        SharedStore.migrateLegacyIfNeeded()
        var loadedItems: [BucketItem]
        var loadedTags: [TagDef]
        switch SharedStore.load() {
        case .loaded(let doc):
            loadedItems = doc.items
            loadedTags = doc.customTags
        case .absent:
            // Fresh install (or an emptied store that was never persisted): start
            // with a genuinely empty list. Screenshot items are demo content and
            // must never ship to real users — a new user sees the empty state
            // ("＋ ボタンから追加できます") and the onboarding walkthrough instead.
            // (Screenshot mode below still overrides with curated demo data.)
            // Built-in tags come from Tags.defaults; no demo custom tags are seeded.
            loadedItems = []
            loadedTags = []
        case .unreadable:
            // Data exists but can't be parsed. Do NOT seed/overwrite — keep an
            // empty working set (no didSet in init, so the file stays intact for
            // recovery) and flag it so the UI can warn rather than wipe.
            loadedItems = []
            loadedTags = Seed.customTags
            self.storageUnreadable = true
        }
        // Screenshot mode (DEBUG): override with curated demo data + a pinned
        // date so App Store captures are consistent. No effect in Release.
        if Screenshots.isOn {
            Clock.override = Seed.screenshotDate
            loadedItems = Seed.screenshotItems
            loadedTags = Seed.customTags
        }
        self.items = loadedItems
        self.customTags = loadedTags
        self.tweaks = Storage.loadTweaks() ?? Tweaks()
        // Restore the saved sort + filter configuration. Assigning in init does
        // not trigger the didSet observers, so no redundant write-back here.
        let prefs = Storage.loadPrefs() ?? ViewPrefs()
        self.filters = prefs.filters
        self.sortMode = prefs.sortMode
        self.sortAscending = prefs.sortAscending
        // Seed the tag lookup cache — customTags.didSet doesn't fire in init.
        rebuildTagCache()
        // Show the walkthrough on the very first launch (and any explicit replay
        // from 設定). Assigning here doesn't fire the didSet, which is fine.
        self.showOnboarding = !Storage.onboardingDone
        // Screenshot mode: skip onboarding and open the requested tab.
        if Screenshots.isOn {
            self.showOnboarding = false
            self.tweaks.yearGoal = 12   // a friendly, on-pace goal for the report

            switch Screenshots.screen {
            case "records":  self.selectedTab = .records
            case "settings": self.selectedTab = .settings
            default:         self.selectedTab = .home
            }
        }
    }

    // MARK: onboarding

    // Called when the user reaches the end of the walkthrough (or skips it).
    // Persists the flag so it never reappears on its own.
    func completeOnboarding() {
        Storage.onboardingDone = true
        showOnboarding = false
        Analytics.track(.onboardingComplete)
    }

    // Re-show the walkthrough on demand (設定 →「使い方をもう一度見る」).
    func replayOnboarding() {
        showOnboarding = true
    }

    // Re-read the shared store. Called on
    // foreground (scenePhase .active) so items captured via the Share
    // Extension show up without an app relaunch. Unchanged documents skip
    // the didSet observers and their widget refresh work.
    func reload() {
        switch SharedStore.load() {
        case .loaded(let doc):
            // A successful read clears any earlier "unreadable" state.
            storageUnreadable = false
            // Keep the current state when nothing changed.
            guard doc.items != items || doc.customTags != customTags else {
                if let t = Storage.loadTweaks() { tweaks = t }
                return
            }
            // The snapshot has already been persisted. Applying its fields
            // must not write it back over a newer extension update.
            applyDocument(doc)
            reloadWidgets()
        case .absent, .unreadable:
            // Nothing good to load — keep the current working set rather than
            // replacing it with empty/seed data.
            break
        }
        if let t = Storage.loadTweaks() { tweaks = t }
    }

    // MARK: derived

    // Per-year goal, falling back to the default annual goal for years the
    // user hasn't set explicitly.
    func goal(forYear y: Int) -> Int { tweaks.yearGoals[y] ?? tweaks.yearGoal }

    // Persisted via the tweaks didSet observer.
    func setGoal(_ v: Int, forYear y: Int) {
        guard tweaks.yearGoals[y] != v else { return }
        tweaks.yearGoals[y] = v
        Analytics.track(.goalChange, ["goal": .int(v)])
    }

    // Built-ins + custom, plus a key→TagDef map, cached and rebuilt only when
    // customTags changes. tagMeta(for:) is read per TagChip render (several per
    // list publish), so an O(1) lookup with no per-call array allocation keeps
    // that work off the render path. Rebuilt via customTags.didSet and once in
    // init() (didSet does not fire during initialization).
    private(set) var allTags: [TagDef] = Tags.defaults
    private var tagMetaByKey: [String: TagDef] =
        Dictionary(Tags.defaults.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })

    private func rebuildTagCache() {
        allTags = Tags.defaults + customTags
        tagMetaByKey = Dictionary(allTags.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func tagMeta(for key: String) -> TagDef {
        tagMetaByKey[key] ?? TagDef(key: key, ja: key, builtin: false)
    }

    // MARK: mutation — items

    func toggle(id: Int) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        // Compute the requested edit from the item shown on screen.
        var next = items
        next[idx].pendingCapture = nil
        next[idx].done.toggle()
        let nowDone = next[idx].done
        if nowDone {
            // Respect an existing date — don't clobber it with today when a
            // mis-tapped item is toggled off and back on.
            if next[idx].doneAt == nil { next[idx].doneAt = Clock.today }
        }
        // Keep doneAt when un-checking so an accidental off/on round-trip
        // preserves the original date. The report only counts done items.
        let operation = nowDone ? Analytics.Operation(.completeItem) : nil
        let saved = storeItemChanges(next)
        operation?.finish(saved ? .success : .error, error: .storage)
        guard saved else { return }
        if nowDone {
            Haptics.success()
            celebrate(next[idx])
            if lastDocumentSaveSucceeded { Analytics.itemDone(next[idx], source: "list") }
        } else {
            Haptics.light()
            flash("未達成に戻しました。")
            Analytics.track(.itemUndone, ["source": .string("list")])
        }
    }

    // MARK: mutation — selection (ephemeral, not persisted)

    @Published var selection: Set<Int> = []

    func toggleSelection(_ id: Int) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        Haptics.light()
    }

    // Mail-style selection mode. Leaving it clears the current selection.
    @Published var selectionMode: Bool = false

    func setSelectionMode(_ on: Bool) {
        // Animate the toggle so the selection circles slide in / out and the
        // rows shift like Mail's edit mode.
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            selectionMode = on
            if !on { selection.removeAll() }
        }
    }

    // Select-all operates on the currently shown (filtered) items.
    var visibleIDs: [Int] { filtered().map(\.id) }

    var allVisibleSelected: Bool {
        let v = visibleIDs
        return !v.isEmpty && Set(v).isSubset(of: selection)
    }

    func toggleSelectAllVisible() {
        if allVisibleSelected { selection.subtract(visibleIDs) }
        else { selection.formUnion(visibleIDs) }
        Haptics.light()
    }

    // Bulk tag add/remove — per-tag, so tags not touched here stay untouched on
    // each item (e.g. removing A and adding C leaves an item's B in place).
    func addTag(_ key: String, to ids: Set<Int>) {
        guard !ids.isEmpty else { return }
        var next = items
        for i in next.indices where ids.contains(next[i].id) {
            next[i].pendingCapture = nil
            if !next[i].tags.contains(key) { next[i].tags.append(key) }
        }
        guard storeItemChanges(next) else { return }
        Haptics.light()
        Analytics.bulk("tag_add", count: ids.count)
    }

    func removeTag(_ key: String, from ids: Set<Int>) {
        guard !ids.isEmpty else { return }
        var next = items
        for i in next.indices where ids.contains(next[i].id) {
            next[i].pendingCapture = nil
            next[i].tags.removeAll { $0 == key }
        }
        guard storeItemChanges(next) else { return }
        Haptics.light()
        Analytics.bulk("tag_remove", count: ids.count)
    }

    // How a tag covers the current selection: every / some / none of them.
    func tagCoverage(_ key: String, in ids: Set<Int>) -> TagCoverage {
        let sel = items.filter { ids.contains($0.id) }
        guard !sel.isEmpty else { return .none }
        let n = sel.filter { $0.tags.contains(key) }.count
        return n == 0 ? .none : (n == sel.count ? .all : .some)
    }

    // Bulk set priority (overwrites all selected).
    func setPriority(_ p: Priority, for ids: Set<Int>) {
        guard !ids.isEmpty else { return }
        var next = items
        for i in next.indices where ids.contains(next[i].id) { next[i].priority = p }
        guard storeItemChanges(next) else { return }
        Haptics.light()
        flash("優先度を変更しました。")
        Analytics.bulk("priority", count: ids.count)
    }

    // The shared priority of the selection, or nil if they differ.
    func priorityCoverage(in ids: Set<Int>) -> Priority? {
        let sel = items.filter { ids.contains($0.id) }
        guard let first = sel.first else { return nil }
        return sel.allSatisfy { $0.priority == first.priority } ? first.priority : nil
    }

    // Bulk mark done / not-done. When `date` is given, all become that date;
    // otherwise an existing date is kept and a missing one defaults to today.
    func setDone(ids: Set<Int>, done: Bool, date: Date? = nil) {
        guard !ids.isEmpty else { return }
        var next = items
        var newlyDone: [BucketItem] = []
        for i in next.indices where ids.contains(next[i].id) {
            next[i].pendingCapture = nil
            let wasDone = next[i].done
            if done {
                next[i].done = true
                if let date {
                    let preserveDay = next[i].calendarDay != nil && next[i].doneAt.map {
                        Clock.calendar.isDate($0, equalTo: date, toGranularity: .month)
                    } == true
                    if !preserveDay { next[i].recordAchievement(date, day: nil) }
                }
                else if next[i].doneAt == nil { next[i].doneAt = Clock.today }
            } else {
                next[i].done = false   // keep doneAt
            }
            if done && !wasDone { newlyDone.append(next[i]) }
        }
        let operations = newlyDone.map { _ in Analytics.Operation(.completeItem) }
        let saved = storeItemChanges(next)
        for operation in operations {
            operation.finish(saved ? .success : .error, error: .storage)
        }
        guard saved else { return }
        Haptics.success()
        flash(done ? "\(ids.count)件を達成にしました。" : "\(ids.count)件を未達成に戻しました。")
        Analytics.bulk(done ? "done" : "undone", count: ids.count)
        // Each achievement counts toward the KPI individually, like single taps.
        if done && lastDocumentSaveSucceeded {
            for it in newlyDone { Analytics.itemDone(it, source: "bulk") }
        }
    }

    func removeMany(ids: Set<Int>) {
        guard !ids.isEmpty else { return }
        let n = ids.count
        // Capture each removed item with its original index so Undo can restore
        // them in place — bulk delete is otherwise irreversible (unlike single).
        let removed = items.enumerated()
            .filter { ids.contains($0.element.id) }
            .map { (item: $0.element, index: $0.offset) }
        guard storeItemChanges(items.filter { !ids.contains($0.id) }) else { return }
        pendingUndoMany = removed
        Haptics.warning()
        Analytics.track(.itemDelete, ["source": .string("bulk"), "count": .int(n)])
        flash("\(n)件を削除しました。", duration: 3.5,
              undoLabel: "元に戻す",
              undo: { [weak self] in
                  guard let self, let pending = self.pendingUndoMany else { return }
                  guard self.restoreItems(pending) else { return }
                  self.pendingUndoMany = nil
                  Haptics.light()
                  Analytics.track(.undo, ["kind": .string("delete_many"), "count": .int(n)])
              })
    }

    // Single-item achievement-date edit (used by the detail sheet).
    func setDoneAt(id: Int, date: Date, day: Int? = nil) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        var next = items
        next[idx].recordAchievement(date, day: day)
        storeItemChanges(next)
    }

    // Mark a single item done with an explicit achievement date — used by the
    // detail sheet where the user picks the 年月 before tapping 達成. Shares the
    // celebration copy/haptics with `toggle`.
    @discardableResult
    func markDone(id: Int, date: Date, day: Int? = nil, memory: AchievementMemory? = nil) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        var next = items
        next[idx].pendingCapture = nil
        next[idx].done = true
        next[idx].recordAchievement(date, day: day, memory: memory)
        let operation = items[idx].done ? nil : Analytics.Operation(.completeItem)
        let saved = storeItemChanges(next, requiring: id)
        operation?.finish(saved ? .success : .error, error: .storage)
        guard saved else { return false }
        Haptics.success()
        celebrate(next[idx])
        if operation != nil && lastDocumentSaveSucceeded { Analytics.itemDone(next[idx], source: "detail") }
        return true
    }

    // Checking something off is the product's reward moment — the copy
    // celebrates the milestone instead of confirming a CRUD op.
    @Published var memoryDetail: BucketItem?

    private func celebrate(_ item: BucketItem) {
        guard lastDocumentSaveSucceeded else { return }
        let year = item.doneAt.map { Clock.calendar.component(.year, from: $0) } ?? Clock.year
        let message = year == Clock.year ? doneLine() : "\(year)年の達成を記録しました。"
        guard item.memoryID == nil else { flash(message); return }
        flash(message, duration: 4.5, undoLabel: "写真・動画を追加") { [weak self] in
            self?.memoryDetail = self?.items.first { $0.id == item.id && $0.done }
        }
    }

    func setMemory(id: Int, identifier: String?) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id && $0.done }) else { return false }
        var next = items
        next[index].memoryID = identifier
        return storeItemChanges(next, requiring: id)
    }

    private func doneLine() -> String {
        let doneThisYear = items.filter {
            $0.done && ($0.doneAt.map { Clock.calendar.component(.year, from: $0) } == Clock.year)
        }.count
        return "達成しました。今年 \(doneThisYear) 件目です。"
    }

    @discardableResult
    func remove(id: Int, expected: BucketItem? = nil) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }),
              expected == nil || items[idx] == expected else { return false }
        let removed = items[idx]
        var next = items
        next.remove(at: idx)
        guard storeItemChanges(next) else { return false }
        pendingUndo = (removed, idx)
        Haptics.warning()
        Analytics.track(.itemDelete, ["source": .string("single"), "count": .int(1),
                                      "was_done": .init(removed.done)])
        flash("削除しました。", duration: 3.5,
              undoLabel: "元に戻す",
              undo: { [weak self] in
                  guard let self else { return }
                  guard let pending = self.pendingUndo, pending.item.id == id else { return }
                  guard self.restoreItems([pending]) else { return }
                  self.pendingUndo = nil
                  Haptics.light()
                  Analytics.track(.undo, ["kind": .string("delete"), "count": .int(1)])
              })
        return true
    }

    @discardableResult
    func update(id: Int, title: String, priority: Priority,
                seasons: [SeasonTag], tags: [String], meta: String,
                url: String? = nil, expected: BucketItem? = nil) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }),
              expected == nil || items[idx] == expected else { return false }
        var next = items
        next[idx].pendingCapture = nil
        next[idx].title = title
        next[idx].priority = priority
        next[idx].seasons = seasons
        next[idx].tags = tags
        next[idx].meta = meta
        // URL is editable like any other field. Keep the existing provenance
        // label (e.g. "共有") when the link stays; only label a freshly-added
        // link "URL"; clear both when the link is removed.
        let trimmed = url?.trimmingCharacters(in: .whitespaces)
        if let trimmed, !trimmed.isEmpty {
            next[idx].url = trimmed
            if next[idx].via == nil { next[idx].via = "URL" }
        } else {
            next[idx].url = nil
            next[idx].via = nil
        }
        guard storeItemChanges(next, requiring: id) else { return false }
        Haptics.light()
        flash("保存しました。")
        Analytics.track(.itemUpdate, ["has_url": .init(next[idx].url != nil)])
        return true
    }

    @discardableResult
    func add(title: String, priority: Priority,
             seasons: [SeasonTag], tags: [String],
             meta: String, via: String? = nil, url: String? = nil,
             fromCapture: Bool = false,
             importOperation: Analytics.Operation? = nil) -> BucketItem? {
        let operation = importOperation ?? Analytics.Operation(.saveItem)
        var inserted: BucketItem?
        let saved = commitDocument { document in
            guard let id = document.nextItemID else { return false }
            let item = BucketItem(
                id: id, title: title, priority: priority,
                seasons: seasons.isEmpty ? [.any] : seasons,
                tags: document.availableTags(tags), meta: meta, done: false,
                via: via, url: url,
                savedAt: BucketItem.savedAtFormatter.string(from: Clock.today)
            )
            document.items.insert(item, at: 0)
            inserted = item
            return true
        }
        operation.finish(saved ? .success : .error, error: .storage)
        guard saved, let item = inserted else { return nil }
        Analytics.itemAdded(priority: item.priority, seasons: item.seasons,
                            tagCount: item.tags.count, hasURL: item.url != nil,
                            source: "app", fromCapture: fromCapture)
        Analytics.firstItemSaved()
        Haptics.success()
        flash("保存しました。")
        return item
    }

    // MARK: mutation — custom tags

    @discardableResult
    func addCustomTag(_ label: String) -> String? {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if let builtin = Tags.defaults.first(where: { $0.ja == trimmed }) {
            return builtin.key
        }
        var key: String?
        var added = false
        var atLimit = false
        guard commitDocument(showFailure: false, { document in
            if let existing = document.customTags.first(where: { $0.ja == trimmed }) {
                key = existing.key
                return true
            }
            guard document.customTags.count < Tags.maxCustom else {
                atLimit = true
                return false
            }
            let tag = TagDef(key: "c-" + UUID().uuidString, ja: trimmed, builtin: false)
            document.customTags.append(tag)
            key = tag.key
            added = true
            return true
        }) else {
            flash(atLimit ? "カスタムタグは\(Tags.maxCustom)個までです。" : "保存できませんでした。")
            return nil
        }
        if added {
            flash("「\(trimmed)」を追加しました。")
            Analytics.track(.customTagAdd, ["custom_count": .int(customTags.count)])
        }
        return key
    }

    // Persist a custom tag's label and description in the same write.
    func updateCustomTag(key: String, label: String, desc: String?) {
        let trimmedLabel = label.trimmingCharacters(in: .whitespaces)
        let description = desc?.trimmingCharacters(in: .whitespacesAndNewlines)
        commitDocument { document in
            guard let index = document.customTags.firstIndex(where: { $0.key == key }) else { return false }
            if !trimmedLabel.isEmpty { document.customTags[index].ja = trimmedLabel }
            document.customTags[index].desc = description?.isEmpty == false ? description : nil
            return true
        }
    }

    func removeCustomTag(key: String) {
        guard commitDocument({ document in
            guard document.customTags.contains(where: { $0.key == key }) else { return false }
            document.customTags.removeAll { $0.key == key }
            for index in document.items.indices {
                document.items[index].tags.removeAll { $0 == key }
            }
            return true
        }) else { return }
        filters.tags.remove(key)
        flash("タグを削除しました。")
    }

    // MARK: toast

    func flash(_ msg: String,
               duration: TimeInterval = 1.8,
               undoLabel: String? = nil,
               undo: (() -> Void)? = nil) {
        let token = UUID()
        toastToken = token
        toast = msg
        toastUndo = undo
        toastUndoLabel = undoLabel
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self else { return }
            // Only clear if no newer toast has been posted in the meantime.
            if self.toastToken == token {
                self.toast = ""
                self.toastUndo = nil
                self.toastUndoLabel = nil
                self.pendingUndo = nil
                self.pendingUndoMany = nil
            }
        }
    }

    // Invoked by the toast's action button. Runs the undo block, then clears
    // toast state immediately so the row doesn't linger after restoring.
    func runToastUndo() {
        let action = toastUndo
        toast = ""
        toastUndo = nil
        toastUndoLabel = nil
        action?()
    }

    // MARK: persistence

    // Apply only the edits based on the visible rows. A shared addition is
    // unrelated and survives; a changed or reused target ID rejects the edit.
    @discardableResult
    private func storeItemChanges(_ edited: [BucketItem], requiring id: Int? = nil) -> Bool {
        let editedByID = Dictionary(edited.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changed = items.filter { editedByID[$0.id] != $0 }
        let targets = items.filter { $0.id == id || editedByID[$0.id] != $0 }
        return commitDocument { document in
            let onDisk = Dictionary(grouping: document.items, by: \.id)
            guard targets.allSatisfy({ onDisk[$0.id] == [$0] }) else { return false }
            let changedIDs = Set(changed.map(\.id))
            document.items = document.items.compactMap { current in
                guard changedIDs.contains(current.id) else { return current }
                guard var replacement = editedByID[current.id] else { return nil }
                if replacement.tags != current.tags {
                    replacement.tags = document.availableTags(replacement.tags)
                }
                return replacement
            }
            return true
        }
    }

    private func restoreItems(_ removed: [(item: BucketItem, index: Int)]) -> Bool {
        commitDocument { document in
            let liveIDs = Set(document.items.map(\.id))
            guard removed.allSatisfy({ !liveIDs.contains($0.item.id) }) else { return false }
            for entry in removed {
                var item = entry.item
                item.tags = document.availableTags(item.tags)
                document.items.insert(item, at: min(entry.index, document.items.count))
            }
            return true
        }
    }

    private func applyDocument(_ document: StoreDocument) {
        if items != document.items { items = document.items }
        if customTags != document.customTags { customTags = document.customTags }
    }

    @discardableResult
    private func commitDocument(showFailure: Bool = true,
                                _ change: (inout StoreDocument) -> Bool) -> Bool {
        let updated: StoreDocument?
        if Screenshots.isOn {
            var demo = StoreDocument(items: items, customTags: customTags)
            updated = change(&demo) ? demo : nil
        } else {
            updated = SharedStore.updateDocument(change)
        }
        lastDocumentSaveSucceeded = updated != nil
        guard let updated else {
            reload()
            if showFailure { flash("保存できませんでした。") }
            return false
        }
        applyDocument(updated)
        storageUnreadable = false
        reloadWidgets()
        return true
    }

    // Any change to the document may change the timing suggestion the home-screen
    // widget shows — refresh its timeline after each successful persist so the
    // widget never lags the list. Cheap and idempotent; no-op if no widget added.
    private func reloadWidgets() {
        WidgetCenter.shared.reloadAllTimelines()
    }
    private func persistTweaks() { Storage.saveTweaks(tweaks) }
    private func persistPrefs() {
        Storage.savePrefs(ViewPrefs(sortMode: sortMode,
                                    sortAscending: sortAscending,
                                    filters: filters))
    }
}

// MARK: - Persisted document (items + custom tags)

// The user's list and their custom tags travel together as one document, so a
// single write keeps the two consistent — an item can never reference a tag
// that a separate, half-finished write hasn't saved yet.
struct StoreDocument: Codable, Equatable {
    var items: [BucketItem] = []
    var customTags: [TagDef] = []
    // Optional so stores from older releases decode without a migration.
    var highestItemID: Int?

    var itemIDHighWater: Int { max(highestItemID ?? 0, items.lazy.map(\.id).max() ?? 0) }

    var nextItemID: Int? {
        let highest = itemIDHighWater
        return highest < Int.max ? highest + 1 : nil
    }

    func availableTags(_ keys: [String]) -> [String] {
        let available = Set((Tags.defaults + customTags).map(\.key))
        return keys.filter { available.contains($0) }
    }
}

// Outcome of a load. Deliberately separates "nothing saved yet" from "data is
// present but unreadable", so a transient or partly-corrupt read never causes
// the store to be replaced with seed/empty data. The previous design decoded
// the whole array with `try?` and treated the resulting nil as "no data",
// which meant a single bad record could silently wipe the entire list.
enum StoreLoad: Equatable {
    case absent
    case loaded(StoreDocument)
    case unreadable
}

// Decodes an array element-by-element, skipping records that fail instead of
// throwing the whole array away. A future schema change that invalidates one
// old item then costs that one item — not the user's entire list.
private struct LossyArray<Element: Decodable>: Decodable {
    let elements: [Element]
    // How many raw slots failed to decode and were skipped. Lets callers tell a
    // legitimately empty array (0 elements, 0 skipped) apart from one where every
    // record failed (0 elements, N skipped) — the latter is the signature of a
    // schema change that broke a required field across the whole list.
    let skipped: Int
    private struct Skip: Decodable { init(from decoder: Decoder) throws {} }
    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var out: [Element] = []
        out.reserveCapacity(container.count ?? 0)
        var skips = 0
        while !container.isAtEnd {
            if let value = try? container.decode(Element.self) {
                out.append(value)
            } else {
                // A failed decode does not advance the unkeyed container, so
                // step past the unparseable slot to keep the loop moving.
                skips += 1
                _ = try? container.decode(Skip.self)
            }
        }
        elements = out
        skipped = skips
    }
}

private struct LossyDocument: Decodable {
    let items: [BucketItem]
    let customTags: [TagDef]
    // Whether the JSON actually carried our keys. A valid JSON object that has
    // neither key is not one of our documents (some other file / garbage that
    // happened to parse) — the caller treats that as unreadable rather than as
    // a legitimately empty store, so backup recovery can kick in.
    let hasAnyKey: Bool
    // True when the stored items array held records but *every* one failed to
    // decode. That's the fingerprint of a schema change to a required BucketItem
    // field (e.g. id / priority) invalidating the whole list at once — as opposed
    // to a genuinely empty list. interpret() promotes this to .unreadable so
    // backup recovery runs instead of the empty result silently wiping the list.
    let itemsAllFailed: Bool
    let highestItemID: Int?
    enum CodingKeys: String, CodingKey { case items, customTags, highestItemID }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        highestItemID = try? c.decode(Int.self, forKey: .highestItemID)
        hasAnyKey = c.contains(.items) || c.contains(.customTags)
        // Legacy documents may omit either field. A field present with
        // the wrong type (including null) must trigger backup recovery.
        let itemsArray = c.contains(.items) ? try c.decode(LossyArray<BucketItem>.self, forKey: .items) : nil
        items = itemsArray?.elements ?? []
        itemsAllFailed = (itemsArray?.elements.isEmpty == true) && (itemsArray?.skipped ?? 0) > 0
        customTags = c.contains(.customTags) ? try c.decode(LossyArray<TagDef>.self, forKey: .customTags).elements : []
    }
}

// MARK: - SharedStore (App Group file, NSFileCoordinator)
//
// The canonical store for items + custom tags. Lives as a single JSON file in
// the App Group container and is read/written through NSFileCoordinator, so the
// host app and the Share Extension serialize their access and never overwrite
// each other's updates the way two independent UserDefaults read-modify-write
// cycles could. Falls back to the legacy UserDefaults blobs only when the App
// Group container can't be resolved (a misconfigured build), so the app still
// works rather than losing data.

enum SharedStore {
    static let appGroupID = "group.teratech.BucketList"

    // Shared, stateless coders. Building a JSONEncoder/JSONDecoder is non-trivial
    // and the save path runs on every item mutation; each call uses them
    // single-threaded, so one shared instance each is safe.
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    private static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }
    private static var fileURL: URL? { containerURL?.appendingPathComponent("store.json") }
    private static var backupURL: URL? { containerURL?.appendingPathComponent("store.bak.json") }

    static var isAvailable: Bool { fileURL != nil }

    // MARK: read

    static func load() -> StoreLoad {
        guard let url = fileURL else { return Storage.legacyLoad() }
        let primary = read(url)
        guard case .unreadable = primary, let bak = backupURL else { return primary }

        // Recheck under the same primary-file coordination used by writers.
        // Another process may already have restored or updated the primary.
        let coordinator = NSFileCoordinator()
        var coordErr: NSError?
        var result: StoreLoad = .unreadable
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordErr) { u in
            result = interpretFile(u)
            guard case .unreadable = result,
                  let bytes = try? Data(contentsOf: bak),
                  case .loaded(let doc) = interpret(bytes) else { return }
            // Restore the exact backup bytes and keep the backup intact even
            // if repairing the primary fails. The recovery remains readable.
            try? bytes.write(to: u, options: .atomic)
            result = .loaded(doc)
        }
        return coordErr == nil ? result : .unreadable
    }

    // Current document, or an empty one if nothing/garbage is stored.
    static func snapshot() -> StoreDocument {
        if case .loaded(let d) = load() { return d }
        return StoreDocument()
    }

    private static func read(_ url: URL) -> StoreLoad {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        let coordinator = NSFileCoordinator()
        var coordErr: NSError?
        var result: StoreLoad = .unreadable
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordErr) { u in
            result = interpretFile(u)
        }
        if coordErr != nil { return .unreadable }
        return result
    }

    static func interpret(_ data: Data) -> StoreLoad {
        // A 0-byte file is never one of our documents (every write emits a JSON
        // object), and a parsed object lacking both keys isn't ours either —
        // treat both as damaged so backup recovery can run instead of showing an
        // empty list and then overwriting a good backup.
        guard !data.isEmpty,
              let doc = try? decoder.decode(LossyDocument.self, from: data),
              doc.hasAnyKey else {
            return .unreadable
        }
        // Every stored item failed to decode (a schema break across the whole
        // list, not a genuinely empty one) — treat as damaged so load() recovers
        // from the backup instead of returning an empty list that would then be
        // written back over the last good data.
        if doc.itemsAllFailed { return .unreadable }
        return .loaded(StoreDocument(items: doc.items, customTags: doc.customTags,
                                     highestItemID: doc.highestItemID))
    }

    // MARK: write

    // Whole-document write for initial migration and fixtures.
    @discardableResult
    static func save(_ doc: StoreDocument, onlyIfAbsent: Bool = false) -> Bool {
        guard let url = fileURL else { return Storage.legacySave(doc) }
        guard let data = try? encoder.encode(doc) else { return false }
        let coordinator = NSFileCoordinator()
        var coordErr: NSError?
        var ok = false
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordErr) { u in
            switch interpretFile(u) {
            case .absent: break
            case .loaded where !onlyIfAbsent: break
            case .loaded, .unreadable: return
            }
            ok = write(data, to: u)
        }
        return ok && coordErr == nil
    }

    // Both app and share extension apply changes to the same coordinated read.
    @discardableResult
    static func mutate(_ body: (inout StoreDocument) -> Void) -> Bool {
        updateDocument { document in
            body(&document)
            return true
        } != nil
    }

    static func updateDocument(_ change: (inout StoreDocument) -> Bool) -> StoreDocument? {
        guard let url = fileURL else {
            let original = Storage.legacyDocument()
            guard let document = applying(change, to: original) else { return nil }
            return document == original || Storage.legacySave(document) ? document : nil
        }
        let coordinator = NSFileCoordinator()
        var coordErr: NSError?
        var updated: StoreDocument?
        coordinator.coordinate(writingItemAt: url, options: .forMerging, error: &coordErr) { u in
            let original: StoreDocument
            switch interpretFile(u) {
            case .loaded(let document): original = document
            case .absent: original = StoreDocument()
            case .unreadable: return
            }
            guard let document = applying(change, to: original) else { return }
            if document != original {
                guard let data = try? encoder.encode(document), write(data, to: u) else { return }
            }
            updated = document
        }
        return coordErr == nil ? updated : nil
    }

    private static func applying(_ change: (inout StoreDocument) -> Bool,
                                 to original: StoreDocument) -> StoreDocument? {
        var document = original
        guard change(&document) else { return nil }
        if document != original {
            // Preserve the ID of a deleted row so stale links, edits and undo
            // never identify a newer item as that row.
            document.highestItemID = max(original.itemIDHighWater, document.itemIDHighWater)
        }
        return document
    }

    // Reads from inside an existing coordination block.
    private static func interpretFile(_ url: URL) -> StoreLoad {
        // Mirror read(): a missing file is .absent, but a file that exists and
        // can't be read is .unreadable — NOT .absent. Otherwise mutate() would
        // treat an OS read failure as an empty store and overwrite the existing
        // data with just the new item.
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        return interpret(data)
    }

    // Commit the primary before refreshing the backup from the same bytes.
    // A failed atomic replacement leaves the previous file intact.
    private static func write(_ data: Data, to url: URL) -> Bool {
        do { try data.write(to: url, options: .atomic) }
        catch { return false }
        if let bak = backupURL {
            try? data.write(to: bak, options: .atomic)
        }
        return true
    }

    // One-time import of the pre-file UserDefaults blobs into the file store.
    // Non-destructive: the legacy blobs are left untouched as a safety copy, so
    // a botched migration can always be re-run from the original data.
    static func migrateLegacyIfNeeded() {
        guard isAvailable, case .absent = load() else { return }
        let doc = Storage.legacyDocument()
        if !doc.items.isEmpty || !doc.customTags.isEmpty {
            _ = save(doc, onlyIfAbsent: true)
        }
    }
}

// MARK: - Storage (UserDefaults: tweaks, prefs, onboarding + legacy item blobs)

enum Storage {
    private static let kItems = "bucket-list-v2.items"
    private static let kTags  = "bucket-list-v2.customTags"
    private static let kTweaks = "bucket-list-v2.tweaks"
    private static let kPrefs = "bucket-list-v2.viewPrefs"
    // Flag marking that the one-time .standard → App Group migration ran.
    private static let kMigrated = "bucket-list-v2.migratedToAppGroup"
    // Marks that the first-launch onboarding walkthrough has been completed.
    private static let kOnboarded = "bucket-list-v2.onboardingDone"

    // App Group id shared by the host app and the Share Extension. Both
    // targets declare this group in their entitlements. Falls back to .standard
    // if the group isn't provisioned (e.g. a stray build), so the app still
    // works rather than silently losing data.
    static let appGroupID = "group.teratech.BucketList"
    static let defaults: UserDefaults =
        UserDefaults(suiteName: appGroupID) ?? .standard

    // Shared, stateless coders (see SharedStore). Reused across the tweaks /
    // prefs / legacy read-write paths instead of allocating per call.
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    // Presence proves prior use only at measurement-state initialization.
    // kMigrated is intentionally excluded: the current first launch creates it.
    static var hasPreMeasurementHistory: Bool {
        let keys = [kItems, kTags, kTweaks, kPrefs, kOnboarded,
                    "bucket-list-v2.engagement", "bucket-list-v2.proEntitled", "bucket-list-v2.freeCapturesUsed"]
        if [defaults, UserDefaults.standard].contains(where: { suite in
            keys.contains { suite.object(forKey: $0) != nil }
        }) { return true }
        switch SharedStore.load() {
        case .loaded, .unreadable: return true
        case .absent: return false // Absence is unknown, never new evidence.
        }
    }

    // MARK: legacy item/tag blobs
    // Pre-SharedStore storage. Now read only as the migration source (and as
    // the fallback when the App Group container can't be resolved). Decoded
    // leniently so a single bad record can't take the rest down with it.

    private static let kHighestItemID = "bucket-list-v2.highestItemID"

    static func legacyDocument() -> StoreDocument {
        StoreDocument(items: legacyItems(), customTags: legacyCustomTags(),
                      highestItemID: defaults.object(forKey: kHighestItemID) as? Int)
    }
    static func legacyLoad() -> StoreLoad {
        let doc = legacyDocument()
        return (doc.items.isEmpty && doc.customTags.isEmpty) ? .absent : .loaded(doc)
    }
    @discardableResult
    static func legacySave(_ doc: StoreDocument) -> Bool {
        // Report failure if either blob can't be encoded, so callers (the Share
        // Extension's saveError guard) aren't told a dropped write succeeded.
        guard let itemsData = try? encoder.encode(doc.items),
              let tagsData = try? encoder.encode(doc.customTags) else { return false }
        defaults.set(itemsData, forKey: kItems)
        defaults.set(tagsData, forKey: kTags)
        defaults.set(doc.highestItemID, forKey: kHighestItemID)
        return true
    }
    private static func legacyItems() -> [BucketItem] {
        guard let data = defaults.data(forKey: kItems) else { return [] }
        return (try? decoder.decode(LossyArray<BucketItem>.self, from: data))?.elements ?? []
    }
    private static func legacyCustomTags() -> [TagDef] {
        guard let data = defaults.data(forKey: kTags) else { return [] }
        return (try? decoder.decode(LossyArray<TagDef>.self, from: data))?.elements ?? []
    }

    // MARK: tweaks / prefs (host-written; the extension reads tweaks)

    static func loadTweaks() -> Tweaks? {
        guard let data = defaults.data(forKey: kTweaks) else { return nil }
        return try? decoder.decode(Tweaks.self, from: data)
    }
    static func saveTweaks(_ t: Tweaks) {
        guard let data = try? encoder.encode(t) else { return }
        defaults.set(data, forKey: kTweaks)
    }
    static func loadPrefs() -> ViewPrefs? {
        guard let data = defaults.data(forKey: kPrefs) else { return nil }
        return try? decoder.decode(ViewPrefs.self, from: data)
    }
    static func savePrefs(_ p: ViewPrefs) {
        guard let data = try? encoder.encode(p) else { return }
        defaults.set(data, forKey: kPrefs)
    }

    // Whether the first-launch onboarding has run. Lives in the shared suite
    // alongside the rest of the store; defaults to false (not yet shown).
    static var onboardingDone: Bool {
        get { defaults.bool(forKey: kOnboarded) }
        set { defaults.set(newValue, forKey: kOnboarded) }
    }

    // One-time copy of existing data from UserDefaults.standard into the
    // App Group container. Runs once (guarded by kMigrated) so users who had
    // data before the Share Extension shipped don't lose it when the store
    // moves to the shared suite. No-op if the group isn't available (the
    // fallback makes `defaults` and `.standard` the same object).
    static func migrateFromStandardIfNeeded() {
        guard defaults !== UserDefaults.standard else { return }
        guard !defaults.bool(forKey: kMigrated) else { return }
        let std = UserDefaults.standard
        // Carry the onboarding flag too, so upgrading users who already finished
        // the walkthrough don't see it again after the suite move.
        if std.bool(forKey: kOnboarded) { defaults.set(true, forKey: kOnboarded) }
        for key in [kItems, kTags, kTweaks, kPrefs] where defaults.data(forKey: key) == nil {
            if let data = std.data(forKey: key) {
                defaults.set(data, forKey: key)
            }
        }
        defaults.set(true, forKey: kMigrated)
    }

    // MARK: - Pro entitlement & free auto-capture quota
    // The Pro unlock is a one-time, non-consumable purchase. StoreKit itself
    // lives only in the host app (see ProStore); the Share Extension can't run
    // StoreKit, so the host mirrors the resolved entitlement into this shared
    // App Group suite. Both targets then read `proEntitled` / the quota from the
    // same place — no StoreKit needed in the extension.
    private static let kProEntitled = "bucket-list-v2.proEntitled"
    private static let kFreeCaptures = "bucket-list-v2.freeCapturesUsed"

    // Free automatic URL imports allowed before Pro is required. A modest taste
    // of the URL→list "magic" so the value is felt before the wall. Lifetime
    // count (not monthly): simplest to reason about and clearest to the user.
    // Tune freely.
    static let freeCaptureLimit = 10

    // Mirror of the StoreKit entitlement. Written by the host app whenever the
    // entitlement changes; read everywhere (including the Share Extension).
    static var proEntitled: Bool {
        get { defaults.bool(forKey: kProEntitled) }
        set { defaults.set(newValue, forKey: kProEntitled) }
    }

    // How many free auto-imports have been consumed so far.
    static var freeCapturesUsed: Int {
        get { defaults.integer(forKey: kFreeCaptures) }
        set { defaults.set(newValue, forKey: kFreeCaptures) }
    }

    // True when an automatic URL reading may run. With Pro disabled it's always
    // allowed (unlimited free release); otherwise Pro unlocks it outright, or the
    // free allowance must not be exhausted yet.
    static var canAutoCapture: Bool {
        guard FeatureFlags.proEnabled else { return true }
        return proEntitled || freeCapturesUsed < freeCaptureLimit
    }

    // Count one consumed free auto-import. No-op when Pro is disabled (unlimited)
    // or once Pro is owned, so an accidental call can't waste anything.
    static func consumeFreeCapture() {
        guard FeatureFlags.proEnabled, !proEntitled else { return }
        freeCapturesUsed += 1
    }
}

// MARK: - Filtering & sorting

extension AppStore {
    func filtered() -> [BucketItem] {
        items.filter { it in
            filters.passes(filterPriority: it) && filters.passes(filterSeasons: it)
                && filters.passes(filterTags: it) && filters.passes(filterStatus: it)
                && passes(filterYear: it)
        }
    }

    // Calendar years that hold at least one achievement, plus the current year
    // (so "今年" is always selectable even before the first done item),
    // ascending. Drives the year selectors on the report and the list.
    var achievementYears: [Int] {
        var years = Set(items.compactMap { it -> Int? in
            guard it.done, let at = it.doneAt else { return nil }
            return Clock.calendar.component(.year, from: at)
        })
        years.insert(Clock.year)
        return years.sorted()
    }

    // Year scope applies only to achievements — open items are future plans and
    // always show regardless of the selected year.
    func passes(filterYear it: BucketItem) -> Bool {
        guard it.done else { return true }
        switch achievementYear {
        case .all:
            return true
        case .year(let y):
            guard let at = it.doneAt else { return false }
            return Clock.calendar.component(.year, from: at) == y
        }
    }

    // Seasons from now until a season tag is next active (0 = this season).
    // "いつでも" carries no specific season, so it sinks below dated items.
    // `order` is the upcoming-season sequence ([now, +1, +2, +3]); passed in so
    // the sort comparator builds it once rather than allocating a 4-element array
    // (and doing the Calendar call) on every comparison. Same result.
    private func seasonRank(_ it: BucketItem, order: [Season]) -> Int {
        let tags = it.normalizedSeasons
        var best = Int.max
        for t in tags {
            switch t {
            case .any:
                best = min(best, 90)
            case .season(let s):
                if let i = order.firstIndex(of: s) { best = min(best, i) }
            }
        }
        return best == Int.max ? 99 : best
    }

    func sort(_ list: [BucketItem]) -> [BucketItem] {
        let ordered = naturalSorted(list)
        // Direction is applied by reversing the natural order — keeps each
        // mode's comparator in one place and reads as a simple "逆順".
        return sortAscending ? ordered.reversed() : ordered
    }

    private func naturalSorted(_ list: [BucketItem]) -> [BucketItem] {
        // Season-dependent frame constants: read once per sort instead of in
        // every O(n·log n) comparison (each nowScore/seasonRank call otherwise
        // did a Calendar.component lookup and, for season, allocated an array).
        let currentSeason = Clock.season
        let upcoming = Season.upcoming(from: currentSeason)   // [now, +1, +2, +3]
        return list.sorted { a, b in
            // Done-ness deliberately does NOT reorder items — checking something
            // off should leave it in place. Only the "達成順" mode keys on it.
            switch sortMode {
            case .recommended:
                // Priority leads; season relevance breaks ties.
                if a.priority.weight != b.priority.weight {
                    return a.priority.weight > b.priority.weight
                }
                let sa = TimingEngine.nowScore(a, season: currentSeason)
                let sb = TimingEngine.nowScore(b, season: currentSeason)
                if sa != sb { return sa > sb }
            case .priority:
                if a.priority.weight != b.priority.weight {
                    return a.priority.weight > b.priority.weight
                }
            case .added:
                if a.id != b.id { return a.id > b.id }
            case .season:
                let ra = seasonRank(a, order: upcoming), rb = seasonRank(b, order: upcoming)
                if ra != rb { return ra < rb }
            case .name:
                let c = a.title.localizedCompare(b.title)
                if c != .orderedSame { return c == .orderedAscending }
            case .completed:
                // Achieved items first, most recently achieved on top.
                if a.done != b.done { return a.done && !b.done }
                if a.done && b.done {
                    let da = a.doneAt ?? .distantPast, db = b.doneAt ?? .distantPast
                    if da != db { return da > db }
                }
            }
            return a.id < b.id
        }
    }

    // Per-axis cross-counts used by the filter sheet's chip badges:
    // each axis counts items that pass the OTHER axes' filters.
    func filterCounts() -> (priority: [Priority: Int],
                            seasons: [SeasonTag: Int],
                            tags: [String: Int],
                            statuses: [ItemStatus: Int]) {
        filters.counts(in: items, allTags: allTags)
    }
}

// MARK: - AI classifier (heuristics ported from shared.jsx)

enum Classifier {
    static func priority(_ title: String) -> Priority {
        if matches(title, "オーロラ|アメリカ|海外|世界|留学|移住|本を書|小説") { return .someday }
        if matches(title, "今週|今月|金曜|土曜|日曜|週末|代々木|渋谷|新宿|友達|銭湯|蕎麦") { return .top }
        // 季節ワード群も現状は既定と同値 (.maybe)。別優先度が要るならここで割り当てる。
        return .maybe
    }

    static func seasons(_ title: String) -> [SeasonTag] {
        var out = Set<SeasonTag>()
        if matches(title, "桜|花見|春") { out.insert(.season(.spring)) }
        if matches(title, "紫陽花|梅雨|夏|海|海水浴|花火|BBQ|ビーチ|プール|富士") { out.insert(.season(.summer)) }
        if matches(title, "紅葉|秋") { out.insert(.season(.fall)) }
        if matches(title, "雪|スキー|スノボ|イルミ|カニ|オーロラ|冬") { out.insert(.season(.winter)) }
        if out.isEmpty { out.insert(.any) }
        return Array(out)
    }

    static func tags(_ title: String) -> [String] {
        var out: [String] = []
        if matches(title, "蕎麦|食|カニ|レストラン|カフェ|喫茶|居酒屋|バル|ビストロ|食堂|BBQ|ランチ|ディナー|ご飯|寿司|鮨|ラーメン|焼肉|すき焼き|しゃぶしゃぶ|割烹|料亭|懐石|会席|天ぷら|天麩羅|うなぎ|鰻|とんかつ|焼き鳥|焼鳥|串カツ|お好み焼き|たこ焼き|もんじゃ|鉄板焼|ステーキ|丼|海鮮|イタリアン|フレンチ|ピザ|パスタ|グルメ|パン|スイーツ|cafe|café|coffee|restaurant|bar|bistro|bakery|lunch|dinner|ramen|sushi") { out.append("food") }
        if matches(title, "旅|海外|ツアー|ドライブ|国|アメリカ|アイスランド|京都|沖縄|オーロラ|温泉|富士|宿|ホテル|旅館|観光|絶景|hotel|travel|trip") { out.append("travel") }
        if matches(title, "映画|花見|花火|紅葉|海水浴|銭湯|ピクニック|キャンプ|釣り|ライブ|フェス|散歩|公園|美術館|博物館|水族館|動物園|イベント") { out.append("leisure") }
        if matches(title, "買|購入|通販|ショッピング|服|腕時計|スニーカー|家具|カメラ|コスメ|ガジェット|家電|amazon|楽天") { out.append("shopping") }
        return out
    }

    // Compiled-regex cache. The keyword patterns are matched many times per
    // keystroke while the user types a title; compiling each pattern on every
    // call (the old `range(of:options:.regularExpression)` / per-call
    // NSRegularExpression) showed up as avoidable work. Keep lookups and
    // inserts safe when independent capture requests classify concurrently.
    private static let regexCache = NSCache<NSString, NSRegularExpression>()
    private static func regex(_ pattern: String) -> NSRegularExpression? {
        if let cached = regexCache.object(forKey: pattern as NSString) { return cached }
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        regexCache.setObject(re, forKey: pattern as NSString)
        return re
    }

    private static func matches(_ s: String, _ pattern: String) -> Bool {
        guard let re = regex(pattern) else { return false }
        return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
}

// MARK: - NotificationPlanner
// Local notifications backing the 通知 toggles — the timing nudges (concept
// §5-③) delivered when the app is closed. Authorization is requested only
// when the user actively flips a toggle on (requestIfNeeded), never as an
// ambush on first launch.

enum NotificationPlanner {
    // One scheduled nudge, resolved to its concrete fire date and copy. Plain
    // data so the plan is unit-testable without UNUserNotificationCenter.
    struct Nudge: Equatable {
        let id: String
        let title: String
        let body: String
        let fireDate: Date
    }

    // How far ahead the recurring nudges are laid out. Each occurrence is its
    // own dated one-shot (not a repeating trigger) so every delivery can name a
    // different item. 24 + 12 + 4 seasons = 40 pending, under iOS's cap of 64;
    // sync() re-lays the window on every launch / foreground.
    static let weekendSlots = 24
    static let monthEndSlots = 12

    private static var ids: [String] {
        // Pre-rotation builds scheduled a single repeating request per kind.
        let legacy = ["nudge.weekend", "nudge.monthEnd"]
        return legacy
            + Season.order.map { "nudge.season.\($0.rawValue)" }
            + (0..<weekendSlots).map { "nudge.weekend.\($0)" }
            + (0..<monthEndSlots).map { "nudge.monthEnd.\($0)" }
    }

    static func sync(tweaks: Tweaks,
                     items: [BucketItem] = [],
                     requestIfNeeded: Bool = false,
                     onDenied: (() -> Void)? = nil) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)

        let requests = plan(tweaks: tweaks, items: items).map(request)
        guard !requests.isEmpty else { return }

        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                guard requestIfNeeded else { return }
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    if granted {
                        requests.forEach { center.add($0) }
                    } else {
                        DispatchQueue.main.async { onDenied?() }
                    }
                }
            case .denied:
                if requestIfNeeded { DispatchQueue.main.async { onDenied?() } }
            default:
                requests.forEach { center.add($0) }
            }
        }
    }

    // MARK: plan (pure)
    // Every upcoming occurrence, each naming the item whose turn it is. The turn
    // is derived from the fire date itself (week / month / year index), never
    // from "n-th from now" — so re-planning on a later day keeps each date's
    // pick, and consecutive deliveries walk through the list instead of
    // repeating the same top item. Season fit is judged at the fire date, not
    // at schedule time (a December Friday suggests winter items).

    static func plan(tweaks: Tweaks, items: [BucketItem], now: Date = Clock.today) -> [Nudge] {
        let cal = Clock.calendar
        // One rotation per frame season (nil = all open items), built on first use.
        var decks: [Season?: Rotation] = [:]
        func pick(season: Season?, turn: Int) -> BucketItem? {
            let d = decks[season] ?? Rotation(items, season: season)
            decks[season] = d
            return d.item(turn: turn)
        }
        // Weekend / month-end frames: what fits the season then, else anything
        // open. With a single candidate there is nothing to rotate through, so
        // it alternates with the generic copy rather than nagging about the one
        // item on every delivery.
        func pick(on date: Date, turn: Int) -> BucketItem? {
            let season = Season.of(month: cal.component(.month, from: date))
            let frame: Season? = pick(season: season, turn: turn) != nil ? season : nil
            if decks[frame]?.ranked.count == 1, turn % 2 != 0 { return nil }
            return pick(season: frame, turn: turn)
        }

        var out: [Nudge] = []
        if tweaks.seasonNudge {
            for season in Season.order {
                var at = DateComponents()
                at.month = season.months[0]; at.day = 1; at.hour = 9
                guard let date = occurrences(of: at, after: now, count: 1).first else { continue }
                let it = pick(season: season, turn: cal.component(.year, from: date))
                let (title, body) = seasonCopy(season, item: it)
                out.append(Nudge(id: "nudge.season.\(season.rawValue)",
                                 title: title, body: body, fireDate: date))
            }
        }
        if tweaks.weekendNudge {
            var at = DateComponents()
            at.weekday = 6; at.hour = 17   // Friday evening
            for (i, date) in occurrences(of: at, after: now, count: weekendSlots).enumerated() {
                // Fridays are exactly 7 days apart → consecutive week indices.
                let week = (cal.ordinality(of: .day, in: .era, for: date) ?? 0) / 7
                let (title, body) = weekendCopy(item: pick(on: date, turn: week))
                out.append(Nudge(id: "nudge.weekend.\(i)",
                                 title: title, body: body, fireDate: date))
            }
        }
        if tweaks.monthEndNudge {
            var at = DateComponents()
            at.day = 25; at.hour = 19
            for (i, date) in occurrences(of: at, after: now, count: monthEndSlots).enumerated() {
                let month = cal.component(.year, from: date) * 12 + cal.component(.month, from: date)
                let (title, body) = monthEndCopy(item: pick(on: date, turn: month))
                out.append(Nudge(id: "nudge.monthEnd.\(i)",
                                 title: title, body: body, fireDate: date))
            }
        }
        return out
    }

    private static func occurrences(of comps: DateComponents, after now: Date, count: Int) -> [Date] {
        var out: [Date] = []
        var cursor = now
        while out.count < count,
              let next = Clock.calendar.nextDate(after: cursor, matching: comps,
                                                 matchingPolicy: .nextTime) {
            out.append(next)
            cursor = next
        }
        return out
    }

    // MARK: concrete, item-referencing copy
    // A nudge names a specific saved item so it reads as an action
    // ("この夏は「海でBBQ」、いかがですか？"), not a generic "確認しましょう".
    // The item is chosen at schedule time from the current list; sync() runs on
    // every launch / foreground / background, so the picks stay in step with it.

    private static func seasonCopy(_ season: Season, item: BucketItem?) -> (String, String) {
        let title = "\(season.ja)がやってきました"
        if let it = item {
            return (title, "この\(season.ja)は「\(it.title)」、いかがですか？")
        }
        return (title, "この\(season.ja)にやりたいこと、確認しませんか？")
    }

    private static func weekendCopy(item: BucketItem?) -> (String, String) {
        let title = "今週末はどう過ごす？"
        if let it = item {
            return (title, "今週末は「\(it.title)」、いかがですか？")
        }
        return (title, "今週末にできること、確認しませんか？")
    }

    private static func monthEndCopy(item: BucketItem?) -> (String, String) {
        let title = "今月もあと少し"
        if let it = item {
            return (title, "今月のうちに「\(it.title)」、いかがですか？")
        }
        return (title, "今月のうちにやりたいこと、確認しませんか？")
    }

    // The rotation for a frame: which of its still-open items is named on a
    // given turn. Candidates are ranked season-fit first (season tag, then
    // いつでも), then priority; `season: nil` takes all open items. Their slots
    // are dealt by smooth weighted round-robin — weight = priority (高 3 : 中 2 :
    // 低 1), +2 for a season match (the same bonus as TimingEngine.nowScore, so a
    // wish that can only happen this season isn't crowded out by "いつでも" ones).
    // Every fitting wish gets named; important / in-season ones come around
    // more often, evenly spaced.
    //
    // Items of equal weight are interchangeable, so WHICH of them fills a slot
    // is random — reshuffled every lap of the deck, so there is no fixed order
    // to learn. The shuffle is seeded by the lap (itself derived from the fire
    // date), never by a live RNG: re-planning on a later day keeps every date's
    // pick, and the no-repeat guarantee holds across re-plans.
    struct Rotation {
        let ranked: [BucketItem]
        private let weights: [Int]
        private let slots: [Int]        // one lap, as indices into `ranked`

        init(_ items: [BucketItem], season: Season?) {
            func fit(_ it: BucketItem) -> Int {
                guard let season else { return 0 }
                let tags = it.normalizedSeasons
                if tags.contains(.season(season)) { return 2 }
                return tags.contains(.any) ? 1 : 0
            }
            let open = items.filter { !$0.done }
            let pool = season == nil ? open : open.filter { fit($0) > 0 }
            let weight = { (it: BucketItem) in it.priority.weight + (fit(it) == 2 ? 2 : 0) }
            ranked = pool.sorted { a, b in
                let wa = weight(a), wb = weight(b)
                if wa != wb { return wa > wb }
                return a.id > b.id      // canonical base order; shuffled per lap
            }
            weights = ranked.map(weight)
            guard ranked.count > 1 else {
                slots = ranked.isEmpty ? [] : [0]
                return
            }
            let total = weights.reduce(0, +)
            var credit = [Int](repeating: 0, count: ranked.count)
            var last: Int? = nil
            var lap: [Int] = []
            // Two laps: the first only settles the credits into their steady
            // state, the second is recorded. Never the same item twice in a row
            // — that is the very thing the rotation exists to avoid — so the
            // previous pick sits each step out (which caps any one item at
            // every other delivery).
            for step in 0..<(total * 2) {
                for i in credit.indices { credit[i] += weights[i] }
                guard let i = credit.indices.filter({ $0 != last })
                    .max(by: { credit[$0] < credit[$1] }) else { break }
                credit[i] -= total
                last = i
                if step >= total { lap.append(i) }
            }
            // The lap is cyclic — its end must not meet its start with the same item.
            if lap.count > 1, lap.last == lap.first { lap.removeLast() }
            slots = lap
        }

        func item(turn: Int) -> BucketItem? {
            guard !slots.isEmpty else { return nil }
            let n = slots.count
            let pos = ((turn % n) + n) % n
            let lap = (turn - pos) / n
            return ranked[casting(lap: lap)[slots[pos]]]
        }

        // Which item plays each rank index during `lap`: a seeded shuffle within
        // every equal-weight group. Consecutive laps must not meet on the same
        // item (last slot of one, first slot of the next), so a clash is fixed
        // by re-casting the FIRST slot only — the last slot's cast stays exactly
        // what the seed gave, which keeps each lap dependent on just the one
        // before it (no unbounded chain back through history).
        private func casting(lap: Int) -> [Int] {
            var cast = seededCast(lap: lap)
            guard let first = slots.first, let last = slots.last, slots.count > 1 else { return cast }
            if seededCast(lap: lap - 1)[last] == cast[first],
               let other = weights.indices.first(where: {
                   weights[$0] == weights[first] && $0 != first && $0 != last
               }) {
                cast.swapAt(first, other)
            }
            return cast
        }

        private func seededCast(lap: Int) -> [Int] {
            var cast = Array(ranked.indices)
            guard let first = slots.first, let last = slots.last else { return cast }
            var rng = SplitMix64(seed: UInt64(bitPattern: Int64(lap)))
            var i = 0
            while i < cast.count {
                var j = i
                while j < cast.count && weights[j] == weights[i] { j += 1 }
                // A 2-item group that is both the lap's first and last slot has
                // no third member to re-cast a clash with — it keeps its order.
                let pinned = j - i == 2 && (i..<j).contains(first) && (i..<j).contains(last)
                if j - i > 1 && !pinned {
                    for k in stride(from: j - 1, to: i, by: -1) {   // Fisher–Yates
                        cast.swapAt(k, i + Int(rng.next() % UInt64(k - i + 1)))
                    }
                }
                i = j
            }
            return cast
        }
    }

    // Tiny deterministic generator for the per-lap shuffle (same seed → same
    // order on every device and every re-plan).
    private struct SplitMix64 {
        private var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static func request(_ nudge: Nudge) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = nudge.title
        content.body = nudge.body
        content.sound = .default
        let date = Clock.calendar.dateComponents([.year, .month, .day, .hour, .minute],
                                                 from: nudge.fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: date, repeats: false)
        return UNNotificationRequest(identifier: nudge.id, content: content, trigger: trigger)
    }
}

// MARK: - Timing suggestion (concept §5-③)
// "適切なタイミングで差し出す" — pick a frame from where today sits in the
// week / month / season / year, and offer up to 3 open items that fit now.
// Frames in scarcity order: year-end > weekend > month-start > season-close.

struct TimingSuggestion {
    let line: String          // the nudge, e.g. "今週末におすすめ"
    // The full ranked list of items that fit now, best match first. Each surface
    // decides how many to show (home banner: 3, widget: 1–4). Items sharing the
    // same score are rotated by the day so the set gently changes daily.
    let picks: [BucketItem]
}

extension AppStore {
    // Thin delegate — the selection itself lives in TimingEngine so the widget
    // extension can produce the identical nudge from the shared store without
    // building an AppStore. The home banner and the widget must never diverge.
    func timingSuggestion() -> TimingSuggestion? {
        TimingEngine.suggestion(items: items)
    }
}

// MARK: - TimingEngine
// "適切なタイミングで差し出す" as a pure function over [BucketItem]. Shared by
// the app (AppStore.timingSuggestion) and the home-screen widget, which reads
// SharedStore.snapshot().items directly. No AppStore state is consulted — the
// selection depends only on the items, Clock, and season fit.

enum TimingEngine {
    // Season-fit score: current-season match +2, "いつでも" (.any) +0.4. The single
    // definition shared by list sorting and timing suggestions.
    static func nowScore(_ it: BucketItem, season: Season) -> Double {
        let tags = it.normalizedSeasons
        var s = 0.0
        if tags.contains(.season(season)) { s += 2 }
        if tags.contains(.any) { s += 0.4 }
        return s
    }

    static func suggestion(items: [BucketItem]) -> TimingSuggestion? {
        // Season-fit and intent combined — a "someday / long-vacation" item
        // shouldn't outrank a top-priority one just because its season is
        // now; the suggestion must feel doable inside the frame.
        let currentSeason = Clock.season
        func score(_ it: BucketItem) -> Double {
            nowScore(it, season: currentSeason) + Double(it.priority.weight)
        }
        // Group items by score (×10 rounded to an Int key so float sums like 0.4
        // group cleanly). A clear best stays put; only genuine ties take turns.
        func scoreKey(_ it: BucketItem) -> Int { Int((score(it) * 10).rounded()) }

        let ranked = items
            .filter { !$0.done && nowScore($0, season: currentSeason) > 0 }
            .sorted { a, b in
                let ka = scoreKey(a), kb = scoreKey(b)
                if ka != kb { return ka > kb }
                return a.id > b.id      // canonical, stable within a score tier
            }
        guard !ranked.isEmpty else { return nil }

        // Rotate each equal-score run by the day so tied items rotate through the
        // visible slots — deterministic (same day → same order), never random.
        let seed = Clock.dayOrdinal
        var picks: [BucketItem] = []
        var i = 0
        while i < ranked.count {
            var j = i
            let key = scoreKey(ranked[i])
            while j < ranked.count && scoreKey(ranked[j]) == key { j += 1 }
            picks.append(contentsOf: rotate(Array(ranked[i..<j]), by: seed))
            i = j
        }
        return TimingSuggestion(line: frameLine(), picks: picks)
    }

    // Left-rotate by `seed` positions (wrapping). A 1-element run is unchanged.
    private static func rotate(_ run: [BucketItem], by seed: Int) -> [BucketItem] {
        guard run.count > 1 else { return run }
        let k = ((seed % run.count) + run.count) % run.count
        return Array(run[k...] + run[..<k])
    }

    // Frames in scarcity order: year-end > weekend > month-start > season-close.
    static func frameLine() -> String {
        if Clock.isYearEnd { return "今年のうちにおすすめ" }
        if Clock.isWeekendish { return "今週末におすすめ" }
        if Clock.isMonthStart { return "今月におすすめ" }
        if Clock.isSeasonClosing { return "\(Clock.season.ja)が終わる前に" }
        return SeasonalCopy.suggestionLine(for: Clock.season)
    }
}

// MARK: - Seasonal copy
// Season-based suggestion line used by the home timing banner's default frame.

enum SeasonalCopy {
    static func suggestionLine(for season: Season) -> String {
        switch season {
        case .spring: return "春におすすめ"
        case .summer: return "夏におすすめ"
        case .fall:   return "秋におすすめ"
        case .winter: return "冬におすすめ"
        }
    }
}
