import Photos
import UIKit

// Selection sees only the eligible Wishes. Pixels and comparison vectors never leave this task.
enum RecapSelection {
    struct Picture {
        let quality: Double
        let colors: [Int]

        init?(_ image: UIImage) {
            guard let cg = image.cgImage else { return nil }
            let n = 32
            guard let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let bytes = c.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            defer { withExtendedLifetime(c) {} }
            c.interpolationQuality = .high
            c.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
            var luma = [Int](repeating: 0, count: n*n)
            var grid = [Int](repeating: 0, count: 8*8*3)
            var clipped = 0, detail = 0, interior = 0
            for y in 0..<n {
                for x in 0..<n {
                    let i = y*n+x
                    let j = (y/4*8+x/4)*3
                    for channel in 0..<3 { grid[j+channel] += Int(bytes[i*4+channel]) }
                    let light = (3*Int(bytes[i*4]) + 6*Int(bytes[i*4+1]) + Int(bytes[i*4+2])) / 10
                    luma[i] = light
                    if light < 14 || light > 243 { clipped += 1 }
                    if x > 0 && y > 0 {
                        let edge = min(100, abs(light-luma[i-1]) + abs(light-luma[i-n]))
                        detail += edge
                        if (5..<27).contains(x) && (5..<27).contains(y) { interior += edge }
                    }
                }
            }
            // Modest weights: visible detail inside the safe crop, contrast and exposure, not a subject classifier.
            quality = min(1, Double(detail)/22000) * 0.55 + min(1, Double(interior)/10000) * 0.45
                - Double(clipped)/1024
            colors = grid.map { $0/16 }
        }

        func resembles(_ other: Picture) -> Bool {
            var difference = 0
            for i in colors.indices {
                difference += abs(colors[i] - other.colors[i])
                if difference > colors.count * 12 { return false }
            }
            return true
        }
    }

    struct Media {
        var video = false
        var favorite = false
        var missing = false
        var picture: Picture?
    }

    struct Candidate {
        let item: BucketItem
        let day: Date
        let importance: Double
        let tags: Set<String>
        init(_ item: BucketItem) {
            self.item = item
            let done = item.doneAt ?? .distantPast
            day = Calendar.current.startOfDay(for: done)
            let age = BucketItem.parseSavedAt(item.savedAt).map { max(0, done.timeIntervalSince($0)/86400) } ?? 0
            let priority: Double = item.priority == .top ? 2.4 : item.priority == .maybe ? 1 : 0
            importance = priority + 2 * min(1, log1p(age/30) / log(13))
            tags = Set(item.tags)
        }
    }

    // Cap thumbnail work for large libraries. Reserve half the budget for the full time span.
    static func shortlist(_ pool: [Candidate]) -> [String] {
        var seen = Set<String>()
        let unique = pool.filter { candidate in
            guard let id = candidate.item.memoryID else { return false }
            return seen.insert(id).inserted
        }
        if unique.count <= 64 { return unique.compactMap { $0.item.memoryID } }
        let spaced = (0..<32).map { unique[$0 * (unique.count-1) / 31] }
        let important = unique.sorted { $0.importance > $1.importance }
        seen.removeAll()
        return Array((spaced + important).compactMap { $0.item.memoryID }.filter { seen.insert($0).inserted }.prefix(64))
    }

    static func choose(_ items: [BucketItem]) async -> [BucketItem] {
        let pool = items.map(Candidate.init)
        let ids = Set(items.compactMap(\.memoryID))
        var media = [String: Media]()
        if !ids.isEmpty, [.authorized, .limited].contains(PHPhotoLibrary.authorizationStatus(for: .readWrite)) {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
            guard !Task.isCancelled else { return [] }
            var available = [String: PHAsset]()
            assets.enumerateObjects { asset, _, _ in available[asset.localIdentifier] = asset }
            for id in ids {
                guard let asset = available[id] else { media[id] = Media(missing: true); continue }
                media[id] = Media(video: asset.mediaType == .video, favorite: asset.isFavorite)
            }
            // At most four outstanding local requests; on a cache miss keep the metadata score.
            let local = pool.filter { candidate in
                guard let id = candidate.item.memoryID else { return false }
                return available[id] != nil
            }
            let targets = shortlist(local)
            let deadline = ContinuousClock.now + .seconds(2)
            await withTaskGroup(of: (String, Picture?).self) { group in
                var queue = targets.makeIterator()
                func enqueue() {
                    while let id = queue.next() {
                        guard let asset = available[id] else { continue }
                        group.addTask {
                            let image = await MemoryLibrary.image(asset, size: 96, network: false)
                            return (id, image.flatMap(Picture.init))
                        }
                        break
                    }
                }
                group.addTask {
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    return ("", nil)
                }
                var remaining = targets.count
                for _ in 0..<4 { enqueue() }
                while remaining > 0, let (id, picture) = await group.next() {
                    guard !id.isEmpty, !Task.isCancelled else { break }
                    media[id]?.picture = picture
                    remaining -= 1
                    enqueue()
                }
                group.cancelAll()
            }
        }
        guard !Task.isCancelled else { return [] }
        return rank(pool, media: media)
    }

    static func rank(_ pool: [Candidate], media: [String: Media]) -> [BucketItem] {
        guard let first = pool.first, let last = pool.last else { return [] }
        let span = max(86400, last.day.timeIntervalSince(first.day))
        func info(_ c: Candidate) -> Media? { c.item.memoryID.flatMap { media[$0] } }
        func visual(_ c: Candidate) -> Bool { c.item.memoryID != nil && info(c)?.missing != true }
        let hasPictures = pool.contains(where: visual)
        var picks = [Candidate]()
        var used = Set<Int>(), usedMedia = Set<String>()
        var words = 0
        for _ in 0..<Recap.limit {
            var best: Candidate?
            var high = -Double.infinity
            for c in pool {
                if used.contains(c.item.id) { continue }
                if let id = c.item.memoryID, usedMedia.contains(id) { continue }
                let shot = visual(c)
                if !shot && hasPictures && words >= 2 { continue }
                let asset = info(c)
                var score = c.importance + (shot ? 3.6 : 0)
                if asset?.favorite == true { score += 1.3 }
                if asset?.missing == true { score -= 1.0 }
                let quality = asset?.picture?.quality ?? 0.35
                score += shot ? quality * 1.75 : 0
                let edge = min(c.day.timeIntervalSince(first.day), last.day.timeIntervalSince(c.day)) / span
                if shot && edge < 0.16 { score += 0.5 + quality }
                var distance = span, sameDay = 0, sameTopic = 0
                var similar = false
                for other in picks {
                    distance = min(distance, abs(c.day.timeIntervalSince(other.day)))
                    if c.day == other.day { sameDay += 1 }
                    if !c.tags.isDisjoint(with: other.tags) { sameTopic += 1 }
                    if let photo = asset?.picture, let prior = info(other)?.picture,
                       asset?.video == info(other)?.video, photo.resembles(prior) { similar = true }
                }
                if similar { continue }
                // Avoid turning a multi-day recap into a long burst from one outing.
                if sameDay >= 3 && first.day != last.day { continue }
                score += 4 * min(1, distance * 6 / span)
                score -= Double(sameDay) * 5 + Double(min(3, sameTopic)) * 0.65
                if asset?.video == true {
                    score += picks.contains { info($0)?.video == true } ? 0 : 1.7
                    if let neighbor = picks.min(by: { abs($0.day.timeIntervalSince(c.day)) < abs($1.day.timeIntervalSince(c.day)) }),
                       info(neighbor)?.video == true { score -= 1.8 }
                }
                if score > high { high = score; best = c }
            }
            guard let best else { break }
            // Extend beyond ten for strong, distinct moments, never just to fill the time.
            if picks.count >= 10 && high < 3 { break }
            picks.append(best)
            used.insert(best.item.id)
            if let id = best.item.memoryID { usedMedia.insert(id) }
            if !visual(best) { words += 1 }
        }
        // Rank determines membership only. Every style plays the same chronological sequence.
        return pool.filter { used.contains($0.item.id) }.map(\.item)
    }
}
