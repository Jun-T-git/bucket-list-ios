import Photos
import CryptoKit
import AVFoundation
import CoreImage
import UIKit

// Keep the opening and musical cadence intact. Distribute whole frames, not rounded seconds.
enum RecapTiming {
    static let fps = 24
    static let card = 60
    static func frameCount(_ count: Int) -> Int { 2 * card + min(count * card, 25 * fps) }

    enum Kind: Int { case photo = 0, video = 5, words = 10 }

    static func plan(_ kinds: [Kind]) -> [Int] {
        guard !kinds.isEmpty else { return [] }
        var lengths = Array(repeating: 27, count: kinds.count)
        let remaining = frameCount(kinds.count) - 2 * card - lengths.reduce(0, +)
        // Give text up to ten extra frames and video up to five, preserving a minimum photo hold.
        for _ in 0..<remaining {
            guard let index = lengths.indices.filter({ lengths[$0] < card }).min(by: {
                lengths[$0] - kinds[$0].rawValue < lengths[$1] - kinds[$1].rawValue
            }) else { break }
            lengths[index] += 1
        }
        return [card] + lengths + [card]
    }
}

enum RecapMovie {
    final class Result {
        init(url: URL, silentURL: URL, missing: Int, stillVideos: Int, degraded: Bool = false) {
            self.cacheable = !degraded && missing == 0 && stillVideos == 0
            self.url = url
            self.silentURL = silentURL
            self.missing = missing
            self.stillVideos = stillVideos
        }
        deinit { remove() }
        let url: URL
        // Keep the original video-only render for sharing without the soundtrack.
        let silentURL: URL
        var hasSoundtrack: Bool { url != silentURL }
        let cacheable: Bool
        let missing: Int
        let stillVideos: Int
        func remove() {
            try? FileManager.default.removeItem(at: url)
            if silentURL != url { try? FileManager.default.removeItem(at: silentURL) }
        }
    }

    struct Unavailable: Error {}
    private static let pixels = CGRect(x: 0, y: 0, width: 1080, height: 1920)
    private static let canvas = CGRect(x: 0, y: 0, width: 720, height: 1280)
    private static let fps = Int32(RecapTiming.fps)
    enum Failure: Error { case encoding, soundtrack, tooMany }
    private static let outputFolder = FileManager.default.temporaryDirectory.appendingPathComponent("WishesRecaps", isDirectory: true)

    // Clean files that survived an abrupt termination, without touching the rest of tmp.
    private static let prepareFolder: Void = {
        let files = FileManager.default
        for url in (try? files.contentsOfDirectory(at: outputFolder, includingPropertiesForKeys: nil)) ?? [] {
            try? files.removeItem(at: url)
        }
    }()

    static func previewLinks(raw: URL, scored: URL?) throws -> Result {
        _ = prepareFolder
        let files = FileManager.default
        try files.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        let base = outputFolder.appendingPathComponent("Wishes-\(UUID())")
        let silent = base.appendingPathExtension("mp4")
        let final = scored == nil ? silent : base.appendingPathExtension("music.mp4")
        let result = Result(url: final, silentURL: silent, missing: 0, stillVideos: 0)
        try files.linkItem(at: raw, to: silent)
        if let scored { try files.linkItem(at: scored, to: final) }
        return result
    }

    // A hard link lets each preview own its lifetime without duplicating the
    // source video, even if a share sheet still has the previous preview open.
    static func rescore(_ source: Result, song: Recap.Song) async throws -> Result {
        try Task.checkCancellation()
        let raw = outputFolder.appendingPathComponent("Wishes-\(UUID()).mp4")
        let final = song == .silent ? raw : raw.deletingPathExtension().appendingPathExtension("music.mp4")
        try FileManager.default.linkItem(at: source.silentURL, to: raw)
        let output = Result(url: final, silentURL: raw, missing: source.missing, stillVideos: source.stillVideos)
        if song != .silent { try await addMusic(to: raw, output: final, songName: song.rawValue) }
        try Task.checkCancellation()
        return output
    }

    // Nonisolated async functions run away from the main actor. Keep only one
    // scene's pixels and let the encoder apply backpressure between frames.
    static func render(_ film: Recap,
                       progress: @MainActor (Double) -> Void) async throws -> Result {
        guard film.items.count <= Recap.limit else { throw Failure.tooMany }
        let music = film.song != .silent
        var thumbnails = [Int: UIImage]()
        var items = [BucketItem]()
        var degraded = false
        var videos = Set<Int>()
        for (offset, item) in film.items.enumerated() {
            await progress(0.1 * Double(offset) / Double(film.items.count))
            try Task.checkCancellation()
            if let asset = MemoryLibrary.asset(item.memoryID),
               let image = await MemoryLibrary.image(asset, size: 480) {
                thumbnails[item.id] = image
                if asset.mediaType == .video { videos.insert(item.id) }
            }
            if item.memoryID != nil && thumbnails[item.id] == nil { degraded = true }
            let needsImage = film.mediaOnly || !film.titles
            if !needsImage || thumbnails[item.id] != nil { items.append(item) }
        }
        guard !items.isEmpty else { throw Unavailable() }
        let dates = film.dates(for: film.style)
        let caption = film.caption
        let gallery: [UIImage] = film.style == .album || film.style == .path
            ? highlights(items, thumbnails: thumbnails, limit: 3).map { index in
                if let image = thumbnails[items[index].id] { return image }
                return UIGraphicsImageRenderer(size: CGSize(width: 320, height: 320)).image { ctx in
                    UIColor(red: 0.12, green: 0.24, blue: 0.21, alpha: 1).setFill()
                    ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 320))
                    let paragraph = NSMutableParagraphStyle()
                    paragraph.alignment = .center
                    (items[index].title as NSString).draw(with: CGRect(x: 24, y: 122, width: 272, height: 80),
                        options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                        attributes: [.font: UIFont.systemFont(ofSize: 23), .foregroundColor: UIColor.white,
                                     .paragraphStyle: paragraph], context: nil)
                }
            } : []
        _ = prepareFolder
        try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        let base = outputFolder.appendingPathComponent("Wishes-\(UUID())")
        let raw = base.appendingPathExtension("mp4")
        let final = music ? base.appendingPathExtension("music.mp4") : raw
        var success = false
        defer {
            if !success && raw != final { try? FileManager.default.removeItem(at: raw) }
            if !success { try? FileManager.default.removeItem(at: final) }
        }
        let writer = try AVAssetWriter(outputURL: raw, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1080, AVVideoHeightKey: 1920,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 7_500_000]
        ])
        let sink = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 1080, kCVPixelBufferHeightKey as String: 1920,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        writer.add(input)
        guard writer.startWriting() else { throw Failure.encoding }
        writer.startSession(atSourceTime: .zero)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        guard let pool = sink.pixelBufferPool else { throw Failure.encoding }
        let context = CIContext(options: [.cacheIntermediates: false])
        var pages: RecapPages?
        switch film.style {
        case .album, .path: pages = nil
        case .scrapbook, .calendar, .gallery:
            pages = RecapPages(style: film.style, items: items, thumbnails: thumbnails, titles: film.titles, dates: dates, caption: caption, coverTitle: film.coverTitle)
        }
        let plan = RecapTiming.plan(items.map { item in
            if thumbnails[item.id] == nil { return .words }
            return videos.contains(item.id) ? .video : .photo
        })
        let total = plan.count
        let length = plan.reduce(0, +)
        var offset = 0
        var missing = film.items.count - items.count
        var stillVideos = 0
        var calendarFrame: CGImage?
        var previous: CIImage?
        for index in 0..<total {
            let frames = plan[index]
            let slide = max(7, frames * 17 / RecapTiming.card)
            let dissolve = max(4, frames * 10 / RecapTiming.card)
            defer { offset += frames }
            try Task.checkCancellation()
            let item = index > 0 && index < total - 1 ? items[index - 1] : nil
            var still: CIImage?
            var video: AVAssetImageGenerator?
            var clipDuration: Double?
            if let asset = MemoryLibrary.asset(item?.memoryID) {
                if asset.mediaType == .video, let source = await MemoryLibrary.video(asset) {
                    let generator = AVAssetImageGenerator(asset: source)
                    generator.maximumSize = pixels.size
                    generator.appliesPreferredTrackTransform = true
                    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: fps)
                    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: fps)
                    if let first = try? await generator.image(at: .zero) {
                        still = CIImage(cgImage: first.image)
                        video = generator
                        clipDuration = try? await source.load(.duration).seconds
                    }
                }
                if asset.mediaType == .video && video == nil { stillVideos += 1 }
                if still == nil, let photo = await MemoryLibrary.image(asset, size: 2048) {
                    still = CIImage(image: photo, options: [.applyOrientationProperty: true])
                }
            }
            if let item, still == nil, let small = thumbnails[item.id] {
                degraded = true
                still = CIImage(image: small, options: [.applyOrientationProperty: true])
            }
            if item?.memoryID != nil && still == nil { missing += 1 }
            let motion = video != nil
            let area = viewport(film.style, index: index, image: still)
            var pageImage: UIImage?
            let overlay = pages == nil ? artwork(style: film.style, dates: dates, caption: caption, coverTitle: film.coverTitle, item: item, index: index, count: items.count,
                                  hasMedia: still != nil, full: still != nil && area == canvas, titles: film.titles, gallery: gallery) : nil
            let background = backdrop(film.style)
            for frame in 0..<frames {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else { throw Failure.encoding }
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                if frame > 0, let generator = video, Double(frame) / Double(fps) < (clipDuration ?? .infinity) {
                    if let next = try? await generator.image(at: CMTime(value: Int64(frame), timescale: fps)) {
                        still = CIImage(cgImage: next.image)
                        pageImage = nil
                    } else { video = nil } // hold the last frame of a short clip
                }
                var signature: CGImage?
                // Let the last prints settle or the calendar circle close before signing.
                let delay: Double = film.style == .scrapbook ? 1.36 : film.style == .calendar ? 1.24 : 0.73
                let seconds = Double(frame) / Double(fps) - delay
                if index == total - 1, seconds >= 0.1 {
                    signature = await WishesMark.movieFrame(seconds: seconds)
                    guard signature != nil else { throw Failure.encoding }
                }
                let number = offset + frame
                try autoreleasepool {
                    var pixel: CVPixelBuffer?
                    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel else { throw Failure.encoding }
                    let t = CGFloat(frame) / CGFloat(frames - 1)
                    if let pages {
                        // Rasterize a still only once per scene. Video frames invalidate this cache.
                        if pageImage == nil, let still, let cg = context.createCGImage(still, from: still.extent) {
                            pageImage = UIImage(cgImage: cg)
                        }
                        guard pages.draw(into: pixel, scene: index, t: t, media: pageImage, signature: signature, calendarFrame: &calendarFrame) else { throw Failure.encoding }
                    } else if let overlay {
                        var scene = background
                        if let still {
                            let rect = still.extent
                            let scale = max(area.width / rect.width, area.height / rect.height) *
                                (!motion ? 1 + (index.isMultiple(of: 2) ? t : 1 - t) * 0.065 : 1)
                            let media = still.transformed(by: CGAffineTransform(translationX: area.midX - rect.midX * scale,
                                y: area.midY - rect.midY * scale).scaledBy(x: scale, y: scale))
                            scene = media.cropped(to: area).composited(over: scene)
                        }
                        let dy = -12 * pow(max(0, 1 - t * 3), 3)
                        let art = overlay.transformed(by: CGAffineTransform(translationX: 0, y: dy))
                        scene = art.composited(over: scene).cropped(to: canvas)
                        if film.style == .path, (1...items.count).contains(index) {
                            let line = CGRect(x: 49, y: 1280 - 1280 * t, width: 3, height: 1280 * t)
                            scene = CIImage(color: CIColor(red: 0.19, green: 0.43, blue: 0.33)).cropped(to: line).composited(over: scene)
                        }
                        if let signature {
                            let mark = CIImage(cgImage: signature)
                                .transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
                                .transformed(by: CGAffineTransform(translationX: 312, y: 188))
                            scene = mark.composited(over: scene)
                        }
                        var output = scene.transformed(by: CGAffineTransform(scaleX: 1.5, y: 1.5))
                        if film.style == .path && frame < slide, let previous {
                            let x = CGFloat(frame) / CGFloat(slide)
                            let delta = pixels.height * x*x*(3-2*x)
                            let departing = previous.transformed(by: CGAffineTransform(translationX: 0, y: delta))
                            let arriving = output.transformed(by: CGAffineTransform(translationX: 0, y: delta - pixels.height))
                            output = departing.composited(over: arriving).cropped(to: pixels)
                        } else if frame < dissolve, let previous {
                            let x = CGFloat(frame) / CGFloat(dissolve)
                            output = previous.applyingFilter("CIDissolveTransition", parameters: [
                                kCIInputTargetImageKey: output, kCIInputTimeKey: x*x*(3-2*x)])
                        }
                        if frame == frames - 1, index < total - 1, let cg = context.createCGImage(output, from: pixels) {
                            previous = CIImage(cgImage: cg)
                        }
                        context.render(output, to: pixel, bounds: pixels, colorSpace: CGColorSpaceCreateDeviceRGB())
                    }
                    guard sink.append(pixel, withPresentationTime: CMTime(value: Int64(number), timescale: fps)) else { throw Failure.encoding }
                }
                if frame % 6 == 0 { await progress(0.1 + 0.85 * Double(number + 1) / Double(length)) }
            }
            // Keep the last visible video frame on the sheet as the camera moves away.
            if motion, film.style == .scrapbook, let item, let still {
                let scale = min(1, 640 / max(still.extent.width, still.extent.height))
                let small = still.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                if let cg = context.createCGImage(small, from: small.extent) {
                    pages?.thumbnails[item.id] = UIImage(cgImage: cg)
                }
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.encoding }
        try Task.checkCancellation()
        if music { try await addMusic(to: raw, output: final, songName: film.song.rawValue) }
        try Task.checkCancellation()
        await progress(1)
        success = true
        return Result(url: final, silentURL: raw, missing: missing, stillVideos: stillVideos, degraded: degraded)
    }

    // Geometry is in 720-point portrait space, rendered at 1.5x.
    private static func viewport(_ style: Recap.Style, index: Int, image: CIImage?) -> CGRect {
        guard index > 0, let image else { return canvas }
        let ratio = image.extent.width / image.extent.height
        if style == .album && ratio < 0.78 { return canvas }
        let width: CGFloat = style == .path ? 598 : 674
        let height = min(814, max(style == .album ? 630 : 554, width / ratio))
        return CGRect(x: style == .path ? 88 : 23, y: 680 - height / 2, width: width, height: height)
    }

    private static func backdrop(_ style: Recap.Style) -> CIImage {
        let color = style == .album ? CIColor(red: 0.984, green: 0.968, blue: 0.93) : CIColor(red: 0.91, green: 0.94, blue: 0.92)
        return CIImage(color: color).cropped(to: canvas)
    }

    private static func artwork(style: Recap.Style, dates: String, caption: String = "", coverTitle: String = "", item: BucketItem?, index: Int,
                                count: Int, hasMedia: Bool, full: Bool, titles: Bool, gallery: [UIImage]) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.5
        let image = UIGraphicsImageRenderer(size: canvas.size, format: format).image { renderer in
            let ctx = renderer.cgContext
            let cover = index == 0
            let end = index > count
            let ink = UIColor(red: 0.11, green: 0.21, blue: 0.18, alpha: 1)
            let light = UIColor(red: 1, green: 0.978, blue: 0.92, alpha: 1)
            let color = full ? light : ink
            func text(_ str: String, y: CGFloat, size: CGFloat, face: String = "AvenirNext-Medium",
                      spacing: CGFloat = 1, left: Bool = false, height: CGFloat = 140) {
                let p = NSMutableParagraphStyle()
                p.alignment = left ? .left : .center
                p.lineBreakMode = .byCharWrapping
                let font = UIFont(name: face, size: size) ?? UIFont.systemFont(ofSize: size, weight: .regular)
                (str as NSString).draw(with: CGRect(x: left ? 92 : 60, y: y, width: left ? 552 : 600, height: height),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: [.font: font, .foregroundColor: color, .kern: spacing, .paragraphStyle: p], context: nil)
            }
            func dot(_ pt: CGPoint, _ radius: CGFloat, _ tint: UIColor) {
                ctx.setFillColor(tint.cgColor)
                ctx.fillEllipse(in: CGRect(x: pt.x-radius, y: pt.y-radius, width: 2*radius, height: 2*radius))
            }
            func photo(_ img: UIImage, center: CGPoint, side: CGFloat, angle: CGFloat) {
                ctx.saveGState()
                ctx.translateBy(x: center.x, y: center.y)
                ctx.rotate(by: angle)
                let box = CGRect(x: -side/2, y: -side/2, width: side, height: side)
                ctx.setShadow(offset: CGSize(width: 1, height: 8), blur: 20, color: UIColor.black.withAlphaComponent(0.18).cgColor)
                ctx.setFillColor(UIColor.white.cgColor)
                ctx.fill(box.insetBy(dx: -9, dy: -9))
                ctx.setShadow(offset: .zero, blur: 0, color: nil)
                ctx.clip(to: box)
                let scale = max(side/img.size.width, side/img.size.height)
                img.draw(in: CGRect(x: -img.size.width*scale/2, y: -img.size.height*scale/2,
                                    width: img.size.width*scale, height: img.size.height*scale))
                ctx.restoreGState()
            }
            if full {
                ctx.setFillColor(UIColor.black.withAlphaComponent(cover ? 0.32 : 0.14).cgColor)
                ctx.fill(canvas)
                if !cover, let shade = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                    colors: [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.6).cgColor] as CFArray, locations: nil) {
                    ctx.drawLinearGradient(shade, start: CGPoint(x: 0, y: 704), end: CGPoint(x: 0, y: 1150), options: .drawsAfterEndLocation)
                }
                ctx.setShadow(offset: .zero, blur: 9, color: UIColor.black.withAlphaComponent(0.65).cgColor)
            }
            if cover || end {
                if cover && !gallery.isEmpty {
                    let side: CGFloat = gallery.count == 3 ? 206 : 300
                    for (k, image) in gallery.enumerated() {
                        let dx = CGFloat(k) - CGFloat(gallery.count - 1) / 2
                        photo(image, center: CGPoint(x: 360 + dx * (side + 24), y: 517),
                              side: side, angle: 0)
                    }
                } else if end && !gallery.isEmpty {
                    let n = min(3, gallery.count)
                    for i in 0..<n {
                        let d = CGFloat(i) - CGFloat(n-1)/2
                        photo(gallery[i*(gallery.count-1)/max(1,n-1)], center: CGPoint(x: 360+d*174, y: 516+abs(d)*32),
                              side: n == 1 ? 390 : 264, angle: d*0.135)
                    }
                }
                let y: CGFloat = !gallery.isEmpty ? 770 : 521
                if cover && !coverTitle.isEmpty {
                    drawCoverTitle(coverTitle, center: CGPoint(x: 360, y: y + 44), width: 590,
                                   height: 96, maximum: 74, color: color)
                } else {
                    text(end ? "Wishes" : style.defaultTitle, y: y, size: 78, face: "Baskerville-Italic", spacing: 0)
                }
                text(end ? caption : dates, y: y+107, size: 23, spacing: 3)
                if cover { text("W I S H E S", y: 197, size: 18, spacing: 5) }
                if end { text(dates, y: y+159, size: 18, spacing: 3) }
            } else if let item, let date = item.doneAt {
                let path = style == .path
                if path {
                    ctx.setFillColor(ink.withAlphaComponent(0.24).cgColor)
                    ctx.fill(CGRect(x: 49, y: 0, width: 3, height: 1280))
                    dot(CGPoint(x: 50.5, y: 1044), 10, ink)
                }
                if !full {
                    text(String(format: "Nº  %02d", index), y: 140, size: 20, spacing: 3, left: path)
                }
                let y: CGFloat = hasMedia ? (full ? 915 : 1020) : 500
                if !dates.isEmpty {
                    text(Recap.month(date), y: y, size: 27, face: "Baskerville-Italic", spacing: 2, left: path)
                }
                if titles {
                    let title = item.title.replacingOccurrences(of: "\n", with: " ")
                    text(title, y: y + (dates.isEmpty ? 18 : 46), size: hasMedia ? 28 : 40, face: "HiraMinProN-W3", spacing: 1.2, left: path, height: hasMedia ? 81 : 225)
                }
            }
        }
        return CIImage(cgImage: image.cgImage!).transformed(by: CGAffineTransform(scaleX: 2.0/3, y: 2.0/3))
    }

    static func highlights(_ items: [BucketItem], thumbnails: [Int: UIImage], limit: Int) -> [Int] {
        let photos = items.indices.filter { thumbnails[items[$0].id] != nil }
        if photos.count >= limit {
            return (0..<limit).map { $0 * (photos.count - 1) / max(1, limit - 1) }.map { photos[$0] }
        }
        let others = items.indices.filter { thumbnails[items[$0].id] == nil }
        return (photos + others.prefix(limit - photos.count)).sorted()
    }

    // One wall for the whole film. Distribute spare cells across rows to avoid a lone tile.
    static func galleryTile(_ index: Int, count: Int) -> CGRect {
        let columns = count <= 8 ? 2 : count <= 15 ? 3 : 4
        let rows = (count + columns - 1) / columns
        let base = count / rows
        let extra = count % rows
        let split = (base + 1) * extra
        let row = index < split ? index / (base + 1) : extra + (index - split) / base
        let onRow = base + (row < extra ? 1 : 0)
        let column = index - row * base - min(row, extra)
        let width = 708 / CGFloat(onRow)
        let height = 1068 / CGFloat(rows)
        return CGRect(x: 10 + CGFloat(column) * width, y: 10 + CGFloat(rows - row - 1) * height,
                      width: width - 8, height: height - 8)
    }

    // Small, local-only samples of the actual layouts. Never fetch a movie or
    // start a network download just because the user scrolled through styles.
    static func posters(_ film: Recap) async -> [Recap.Style: UIImage] {
        guard !film.items.isEmpty else { return [:] }
        var shots = [Int: UIImage]()
        for item in film.items.prefix(Recap.limit) {
            if Task.isCancelled { return [:] }
            if let asset = MemoryLibrary.asset(item.memoryID) {
                shots[item.id] = await MemoryLibrary.image(asset, size: 360, network: false)
            }
        }
        let sample = Array(film.items.prefix(Recap.limit))
        let primary = sample.first { shots[$0.id] != nil } ?? sample[0]
        let ctx = CIContext(options: [.cacheIntermediates: false])
        var posters = [Recap.Style: UIImage]()
        for style in Recap.Style.allCases {
            if Task.isCancelled { return [:] }
            posters[style] = autoreleasepool {
                if style == .album || style == .path {
                    let image = shots[primary.id].flatMap { CIImage(image: $0, options: [.applyOrientationProperty: true]) }
                    let area = viewport(style, index: 1, image: image)
                    var scene = backdrop(style)
                    if let image {
                        let z = max(area.width / image.extent.width, area.height / image.extent.height)
                        let transform = CGAffineTransform(translationX: area.midX - image.extent.midX * z,
                                                          y: area.midY - image.extent.midY * z).scaledBy(x: z, y: z)
                        scene = image.transformed(by: transform).cropped(to: area).composited(over: scene)
                    }
                    let art = artwork(style: style, dates: film.dates(for: style), item: primary, index: 1, count: film.items.count,
                                      hasMedia: image != nil, full: image != nil && area == canvas,
                                      titles: film.titles, gallery: [])
                    let small = art.composited(over: scene).transformed(by: CGAffineTransform(scaleX: 0.35, y: 0.35))
                    return ctx.createCGImage(small, from: small.extent).map { UIImage(cgImage: $0) }
                }
                let pages = RecapPages(style: style, items: style == .scrapbook ? Array(sample.prefix(5)) : sample, thumbnails: shots, titles: film.titles, dates: film.dates(for: style))
                guard let c = CGContext(data: nil, width: 252, height: 448, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return nil }
                c.scaleBy(x: 0.35, y: 0.35)
                let scene = style == .calendar ? 1 : 0
                pages.paint(c, scene: scene, t: 0.72, media: nil)
                return c.makeImage().map { UIImage(cgImage: $0) }
            }
        }
        return posters
    }

    private static func addMusic(to url: URL, output: URL, songName: String) async throws {
        let film = AVURLAsset(url: url)
        let mix = AVMutableComposition()
        let score = AVMutableComposition()
        guard let songURL = Bundle.main.url(forResource: songName, withExtension: "m4a"),
              let source = try await film.loadTracks(withMediaType: .video).first,
              let video = mix.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = score.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure.soundtrack }
        let song = AVURLAsset(url: songURL)
        guard let track = try await song.loadTracks(withMediaType: .audio).first else { throw Failure.soundtrack }
        let duration = try await film.load(.duration)
        // Each original score reserves its final scene for a tonic cadence.
        // Keep that ending even for a single-wish film, without looping the intro.
        let sourceRange = try await track.load(.timeRange)
        let ending = CMTime(value: Int64(RecapTiming.card), timescale: fps)
        let cut = duration - ending
        let body = CMTimeMinimum(cut, sourceRange.duration - ending)
        guard body > .zero, (cut - body).seconds < 0.05 else { throw Failure.soundtrack }
        try video.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: .zero)
        try audio.insertTimeRange(CMTimeRange(start: sourceRange.start, duration: body), of: track, at: .zero)
        try audio.insertTimeRange(CMTimeRange(start: sourceRange.end - ending, duration: ending), of: track, at: body)
        try Task.checkCancellation()
        let temp = output.deletingPathExtension().appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: temp) }
        let fade = CMTime(seconds: 0.045, preferredTimescale: 600)
        let volume = AVMutableAudioMixInputParameters(track: audio)
        volume.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0,
                             timeRange: CMTimeRange(start: body - fade, duration: fade))
        volume.setVolume(1, at: body)
        let levels = AVMutableAudioMix()
        levels.inputParameters = [volume]
        guard let bounce = AVAssetExportSession(asset: score, presetName: AVAssetExportPresetAppleM4A) else { throw Failure.soundtrack }
        bounce.audioMix = levels
        bounce.outputURL = temp
        bounce.outputFileType = .m4a
        await bounce.export()
        try Task.checkCancellation()
        let faded = AVURLAsset(url: temp)
        defer { withExtendedLifetime(faded) {} }
        guard bounce.status == .completed,
              let bed = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              let master = try await faded.loadTracks(withMediaType: .audio).first else { throw Failure.soundtrack }
        let range = try await master.load(.timeRange)
        try bed.insertTimeRange(CMTimeRange(start: range.start, duration: CMTimeMinimum(duration, range.duration)), of: master, at: .zero)
        guard let export = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetPassthrough) else { throw Failure.soundtrack }
        export.outputURL = output
        export.outputFileType = .mp4
        await export.export()
        guard export.status == .completed else { throw export.error ?? Failure.soundtrack }
    }
}

// Fit the actual glyphs, including Japanese and emoji, inside each cover's safe area.
private func drawCoverTitle(_ title: String, center: CGPoint, width: CGFloat, height: CGFloat,
                            maximum: CGFloat, color: UIColor) {
    let p = NSMutableParagraphStyle()
    p.alignment = .center
    p.lineBreakMode = .byCharWrapping
    let face = title.unicodeScalars.allSatisfy { $0.isASCII } ? "Baskerville-Italic" : "HiraMinProN-W3"
    let text = title as NSString
    for size in stride(from: maximum, through: 10, by: -2) {
        let font = UIFont(name: face, size: size) ?? .systemFont(ofSize: size)
        let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: p]
        // Short headings read better on one line than with a single orphaned glyph.
        if title.count <= 12 && size > 12 && text.size(withAttributes: attr).width > width { continue }
        let bounds = text.boundingRect(with: CGSize(width: width, height: 1000),
                                       options: .usesLineFragmentOrigin, attributes: attr, context: nil)
        let h = ceil(bounds.height) + 1
        if h <= height && h <= ceil(font.lineHeight) * 2 + 2 || size <= 11 {
            text.draw(with: CGRect(x: center.x - width / 2, y: center.y - h / 2, width: width, height: h),
                      options: .usesLineFragmentOrigin, attributes: attr, context: nil)
            return
        }
    }
}

// Artwork uses a 720 × 1280 canvas, with a bottom-left origin. Flip only UIKit
// drawing operations so photos (including their EXIF orientation) and type stay upright.
private struct RecapPages {
    let style: Recap.Style
    let items: [BucketItem]
    var thumbnails: [Int: UIImage]
    let titles: Bool
    let dates: String
    var caption = ""
    var coverTitle = ""
    let calendar = Calendar(identifier: .gregorian)
    private typealias D = CGFloat
    private let ink = UIColor(red: 0.065, green: 0.13, blue: 0.105, alpha: 1)
    private let cream = UIColor(red: 1, green: 0.98, blue: 0.925, alpha: 1)
    private let box = CGRect(x: 0, y: 0, width: 720, height: 1280)
    private func ease(_ f: D) -> D {
        let t = min(1, max(0, f))
        return t * t * t * (10 + t * (-15 + t * 6))
    }
    func draw(into pixel: CVPixelBuffer, scene j: Int, t: CGFloat, media: UIImage?,
              signature: CGImage?, calendarFrame: inout CGImage?) -> Bool {
        guard CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        guard
            let c = CGContext(
                data: CVPixelBufferGetBaseAddress(pixel), width: 1080, height: 1920, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return false }
        c.scaleBy(x: 1.5, y: 1.5)
        paint(c, scene: j, t: t, media: media, previous: calendarFrame)
        if let signature {
            let rect: CGRect
            switch style {
            case .scrapbook:
                rect = CGRect(x: 455, y: 1114, width: 88, height: 88)
            case .gallery where items.count <= 5:
                let center = compactGalleryHeading
                rect = CGRect(x: center.x - 40, y: center.y + 86, width: 80, height: 80)
            case .gallery:
                rect = CGRect(x: 432, y: galleryEndY - 40, width: 80, height: 80)
            default:
                rect = CGRect(x: 312, y: 40, width: 96, height: 96)
            }
            c.draw(signature, in: rect)
        }
        if style == .calendar {
            // Preserve the outgoing crop and the actual last video frame across the page turn.
            if t == 1 {
                calendarFrame = c.makeImage()
                guard calendarFrame != nil else { return false }
            } else if t >= 0.24 {
                calendarFrame = nil
            }
        }
        return true
    }

    private var compactGalleryHeading: CGPoint {
        CGPoint(x: items.count <= 2 ? 360 : 183,
                y: (items.count == 3 ? 957 : 1061) - (dates.isEmpty ? 30 : 0))
    }
    private var galleryEndY: D { dates.isEmpty ? 1197 : 1217 }

    func paint(_ c: CGContext, scene j: Int, t: CGFloat, media: UIImage?, previous: CGImage? = nil) {
        UIGraphicsPushContext(c)
        defer { UIGraphicsPopContext() }
        let italic = "Baskerville-Italic"
        let sans = "AvenirNext-Medium"
        let jp = "HiraMinProN-W3"
        let mono = "Menlo"
        let end = items.count + 1
        let current = min(items.count - 1, max(0, j - 1))
        let orange = UIColor(red: 0.88, green: 0.29, blue: 0.145, alpha: 1)
        let blue = UIColor(red: 0.14, green: 0.31, blue: 0.7, alpha: 1)
        let paper = UIColor(red: 0.982, green: 0.962, blue: 0.904, alpha: 1)
        let hand = "BradleyHandITCTT-Bold"
        let months = [
            "January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
            "November", "December",
        ]
        func title(_ x: D, _ y: D, _ width: D, _ height: D, _ size: D) {
            c.saveGState()
            c.translateBy(x: x, y: y)
            c.scaleBy(x: 1, y: -1)
            drawCoverTitle(coverTitle, center: .zero, width: width, height: height, maximum: size, color: ink)
            c.restoreGState()
        }
        func fill(_ r: CGRect, _ col: UIColor) {
            c.setFillColor(col.cgColor)
            c.fill(r)
        }
        func label(
            _ s: String, _ x: D, _ y: D, _ size: D, _ face: String, _ col: UIColor, _ kern: D = 0, width: D = 650,
            lines: Int = 1
        ) {
            let font = UIFont(name: face, size: size) ?? UIFont.systemFont(ofSize: size)
            let p = NSMutableParagraphStyle()
            p.alignment = .center
            p.lineBreakMode = .byCharWrapping
            let attr: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: col, .kern: kern, .paragraphStyle: p,
            ]
            let text = s.replacingOccurrences(of: "\n", with: " ") as NSString
            let h = min(
                ceil(font.lineHeight) * D(lines) + 1,
                ceil(
                    text.boundingRect(
                        with: CGSize(width: width, height: 1000), options: .usesLineFragmentOrigin, attributes: attr,
                        context: nil
                    ).height) + 1)
            c.saveGState()
            c.translateBy(x: x, y: y)
            c.scaleBy(x: 1, y: -1)
            text.draw(
                with: CGRect(x: -width / 2, y: -h / 2, width: width, height: h),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attr, context: nil)
            c.restoreGState()
        }
        func image(_ n: Int) -> UIImage? {
            if n == j - 1, let media { return media }
            return thumbnails[items[n].id]
        }
        func photo(_ n: Int, _ r: CGRect, _ zoom: D = 1) {
            guard let p = image(n) else {
                let tones = [ink, UIColor(red: 0.22, green: 0.30, blue: 0.42, alpha: 1),
                             UIColor(red: 0.42, green: 0.23, blue: 0.17, alpha: 1)]
                fill(r, tones[n % tones.count])
                let side = min(r.width, r.height)
                let fontSize = min(40, side * 0.067)
                c.saveGState()
                c.clip(to: r)
                let frame = r.insetBy(dx: side * 0.055, dy: side * 0.055)
                c.setStrokeColor(cream.withAlphaComponent(0.32).cgColor)
                c.stroke(frame, width: max(0.7, side * 0.002))
                let y = r.midY + side * 0.267
                star(r.midX, y, side * 0.027, cream.withAlphaComponent(0.86))
                label(titles ? items[n].title : "Wishes", r.midX, r.midY, fontSize, jp, cream, 1,
                      width: r.width * 0.80, lines: 4)
                label(String(format: "Nº  %02d", n + 1), r.midX, r.midY - side * 0.27, fontSize * 0.68, italic, cream)
                c.restoreGState()
                return
            }
            let z = max(r.width / p.size.width, r.height / p.size.height) * zoom
            c.saveGState()
            c.clip(to: r)
            c.translateBy(x: r.midX, y: r.midY)
            c.scaleBy(x: 1, y: -1)
            p.draw(
                in: CGRect(
                    x: -p.size.width * z / 2, y: -p.size.height * z / 2, width: p.size.width * z,
                    height: p.size.height * z))
            c.restoreGState()
        }
        func shade(_ r: CGRect) {
            let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [UIColor.black.withAlphaComponent(0.66).cgColor, UIColor.black.withAlphaComponent(0).cgColor]
                    as CFArray, locations: nil)!
            c.drawLinearGradient(gradient, start: CGPoint(x: 0, y: r.minY), end: CGPoint(x: 0, y: r.maxY), options: [])
        }
        func line(_ from: CGPoint, _ to: CGPoint, _ col: UIColor, _ width: D) {
            c.move(to: from)
            c.addLine(to: to)
            c.setStrokeColor(col.cgColor)
            c.setLineWidth(width)
            c.strokePath()
        }
        func orbit(_ x: D, _ y: D, _ rx: D, _ ry: D, _ col: UIColor, _ amount: D = 1) {
            c.saveGState()
            c.translateBy(x: x, y: y)
            c.rotate(by: 0.103)
            c.setLineCap(.round)
            c.setLineWidth(3.7)
            c.setStrokeColor(col.cgColor)
            for k in 0...Int(108 * amount) {
                let a = D(k) * 0.063 + 1.16
                let p = CGPoint(
                    x: cos(a) * (rx + 1.8 * cos(3 * a)) + 0.39 * a, y: sin(a) * (ry + 1.1 * sin(4 * a)) - 0.49 * a)
                if k == 0 { c.move(to: p) } else { c.addLine(to: p) }
            }
            c.strokePath()
            c.restoreGState()
        }
        func star(_ x: D, _ y: D, _ r: D, _ col: UIColor) {
            c.saveGState()
            c.translateBy(x: x, y: y)
            c.rotate(by: 0.22)
            for k in 0..<8 {
                let a = D(k) * D.pi / 4
                let v = k % 2 == 0 ? r : 0.27 * r
                let p = CGPoint(x: v * cos(a), y: v * sin(a) * 1.3)
                if k == 0 { c.move(to: p) } else { c.addLine(to: p) }
            }
            c.setFillColor(col.cgColor)
            c.fillPath()
            c.restoreGState()
        }
        func shadow() {
            c.setShadow(
                offset: CGSize(width: 2, height: -7), blur: 17, color: UIColor.black.withAlphaComponent(0.23).cgColor)
        }
        // The closing shot brings together every page, including the first
        // entries of long films. Only thumbnails are needed at this scale.
        if j == end, items.count > 5, style == .scrapbook {
            fill(box, paper)
            let columns = items.count <= 9 ? 3 : 4
            let rows = (items.count + columns - 1) / columns
            let step = 656 / D(columns)
            let height = min(step * 1.28, 870 / D(rows))
            let side = step - 22
            label("Wishes", 315, 1156, 78, hand, ink)
            for n in items.indices {
                let row = n / columns
                let onRow = min(columns, items.count - row * columns)
                let x = 360 + (D(n % columns) - D(onRow - 1) / 2) * step
                let y = 640 + (D(rows - 1) / 2 - D(row)) * height
                let reveal = ease((t - D(n) / D(items.count) * 0.38) * 3.8)
                c.saveGState()
                c.setAlpha(reveal)
                c.translateBy(x: x, y: y - (1 - reveal) * 48)
                let h = height - 24
                let cell = CGRect(x: -side / 2, y: -h / 2, width: side, height: h)
                c.rotate(by: sin(D(n) * 5.2 + 1) * 0.07)
                c.saveGState()
                shadow()
                fill(cell.insetBy(dx: -5, dy: -5), .white)
                c.restoreGState()
                photo(n, cell)
                let tape = [blue, orange, ink][n % 3].withAlphaComponent(0.66)
                fill(CGRect(x: -24, y: h / 2 - 5, width: 48, height: 15), tape)
                c.restoreGState()
            }
            label(caption, 360, 149, 27, jp, ink, 2)
            label(dates, 360, 103, 19, mono, ink, 1)
            return
        }
        let spread = style == .gallery ? items.indices : Recap.spread(for: current, count: items.count)
        let start = spread.lowerBound
        let count = spread.count
        let i = current - start
        let firstOnPage = j == start + 1
        let pageRange = dates.isEmpty || spread == items.indices ? dates : Recap([items[start], items[spread.upperBound - 1]]).range
        if style == .scrapbook {
            fill(box, paper)
            let layouts: [(D, D, D)]
            switch count {
            case 1: layouts = [(360, 630, 0.09)]
            case 2: layouts = [(245, 808, 0.1), (461, 476, -0.09)]
            case 3: layouts = [(214, 842, 0.11), (506, 637, -0.12), (213, 366, 0.064)]
            case 4: layouts = [(199, 829, 0.115), (511, 762, -0.12), (222, 416, -0.087), (507, 368, 0.108)]
            default:
                layouts = [
                    (199, 895, 0.115), (511, 824, -0.12), (226, 581, -0.087), (507, 430, 0.108), (213, 261, 0.081),
                ]
            }
            let colors = [orange, blue, ink, orange, blue]
            let u = ease((t + 0.01) / 0.32)
            let last = layouts[max(0, i - 1)]
            let here = layouts[i]
            var cx = last.0 + (here.0 - last.0) * u
            var cy = last.1 + (here.1 - last.1) * u
            var zoom = 2.03 - 0.49 * sin(u * D.pi)
            if j == 0 {
                cx = 360
                cy = 640
                zoom = 1.04 + 0.03 * t
            }
            if firstOnPage {
                cx = 360 + (here.0 - 360) * u
                cy = 640 + (here.1 - 640) * u
                zoom = 1.07 + 0.96 * u
            }
            if j == end {
                cx = here.0 + (360 - here.0) * u
                cy = here.1 + (640 - here.1) * u
                zoom = 2.03 - 1.03 * u
            }
            c.translateBy(x: 360, y: 640)
            c.scaleBy(x: zoom, y: zoom)
            c.translateBy(x: -cx, y: -cy)
            c.setFillColor(ink.withAlphaComponent(0.123).cgColor)
            for y in stride(from: -140, through: 1460, by: 18) {
                for x in stride(from: -140, through: 860, by: 18) {
                    c.fillEllipse(in: CGRect(x: x, y: y, width: 2, height: 2))
                }
            }
            let wide = 1 - ease((zoom - 1.07) / 0.45)
            c.saveGState()
            c.setAlpha(wide)
            label(j == end ? caption : pageRange, 358, 1184, 24, j == end ? jp : hand, orange, 1)
            if j == end { label(dates, 355, 1119, 27, hand, ink) }
            star(102, 1147, 20, blue)
            star(601, 1162, 13, orange)
            if !dates.isEmpty { line(CGPoint(x: 231, y: j == end ? 1078 : 1148), CGPoint(x: 498, y: j == end ? 1086 : 1156), orange, 3) }
            c.restoreGState()
            func card(_ k: Int, _ preview: Bool) {
                let (x, y, angle) = layouts[k]
                let p = preview ? ease((t - 0.04 * D(k)) * 3.6) : (k == i && j < end ? ease((t - 0.09) * 4.8) : 1)
                if p <= 0 { return }
                let col = colors[k]
                c.saveGState()
                c.translateBy(x: x + (1 - p) * (k % 2 == 0 ? -175 : 175), y: y + 245 * (1 - p))
                c.rotate(by: angle + (1 - p) * 0.31)
                c.setAlpha(p)
                let r = CGRect(x: -143, y: -159, width: 286, height: 318)
                c.saveGState()
                shadow()
                fill(r, .white)
                c.restoreGState()
                photo(start + k, CGRect(x: -134, y: -103, width: 268, height: 253))
                c.saveGState()
                c.setAlpha((k == i || preview) ? p : wide)
                let n = start + k
                let caption = titles && image(n) != nil
                if !dates.isEmpty, let date = items[n].doneAt {
                    label(Recap.month(date), caption ? -98 : 0, -131, 15, hand, col)
                }
                if caption { label(items[n].title, dates.isEmpty ? 0 : 36, -131, 13.3, "HiraginoSans-W4", ink, 0.6, width: dates.isEmpty ? 251 : 185, lines: 2) }
                c.restoreGState()
                if preview || j > start + k + 1 || t > 0.33 {
                    c.saveGState()
                    c.translateBy(x: 0, y: 157)
                    c.rotate(by: -angle * 1.55)
                    fill(CGRect(x: -50, y: -12, width: 100, height: 24), col.withAlphaComponent(0.73))
                    for n in 0..<9 {
                        line(
                            CGPoint(x: -49 + 11 * n, y: -12), CGPoint(x: -40 + 11 * n, y: 12),
                            cream.withAlphaComponent(0.39), 2)
                    }
                    c.restoreGState()
                }
                if preview || j > start + k + 1 || t > 0.49 {
                    let sign: D = k % 2 == 0 ? -1 : 1
                    star(133 * sign, -89, 23, col)
                    star(153 * sign, -64, 9, col)
                }
                c.restoreGState()
            }
            if j == 0 {
                for k in 0..<count { card(k, true) }
                c.saveGState()
                c.translateBy(x: 360, y: 624)
                c.rotate(by: 0.069)
                shadow()
                fill(CGRect(x: -209, y: -47, width: 418, height: 94), cream)
                if coverTitle.isEmpty { label(style.defaultTitle, 0, 0, 30, jp, ink, 3) }
                else { title(0, 0, 386, 80, 32) }
                c.restoreGState()
                fill(
                    CGRect(x: -200, y: -100, width: 1200, height: 1600),
                    paper.withAlphaComponent(ease((t - 0.86) * 7.5)))
            } else {
                for k in 0...i { card(k, false) }
                c.setAlpha(wide)
                label("Wishes", 523, 157, 53, hand, blue)
                orbit(522, 155, 119, 46, blue, j == end ? ease((t - 0.35) * 3) : 0)
                if firstOnPage {
                    fill(CGRect(x: -200, y: -100, width: 1200, height: 1600), paper.withAlphaComponent(1 - ease(t * 7)))
                }
            }
        } else if style == .calendar {
            let sameMonth = (2..<end).contains(j) && items[j-2].doneAt.flatMap { previous in
                items[j-1].doneAt.map { calendar.isDate(previous, equalTo: $0, toGranularity: .month) }
            } == true
            func page(_ n: Int) {
                fill(box, paper)
                if n == 0 || n == end {
                    let picks = RecapMovie.highlights(items, thumbnails: thumbnails, limit: 4)
                    for (k, index) in picks.enumerated() {
                        let rows = picks.count > 2 ? 2 : 1
                        let row = k / 2
                        let columns = min(2, picks.count - row * 2)
                        let w = 726 / D(columns), h = 746 / D(rows)
                        let rect = CGRect(x: D(k % 2) * w, y: 1286 - D(row + 1) * h,
                                          width: w - 6, height: h - 6)
                        photo(index, rect, 1.02 + 0.04 * (k.isMultiple(of: 2) ? t : 1 - t))
                    }
                    let years = dates.split(separator: "–").map { $0.trimmingCharacters(in: .whitespaces).prefix(4) }
                    let year = Set(years).count == 1 ? String(years[0]) : "Calendar"
                    label(n == 0 ? year : "Wishes", 360, 385, n == 0 && year.count == 4 ? 156 : 115, italic, ink)
                    if n == 0 && !coverTitle.isEmpty { title(360, 260, 610, 76, 32) }
                    else { label(n == 0 ? style.defaultTitle : caption, 360, 260, 28, jp, ink, 3) }
                    let dateY: D = n == end ? 184 : 166
                    label(dates, 360, dateY, 21, mono, ink, 2)
                    if n == end { orbit(360, dateY, dates.count > 8 ? 190 : 86, 32, orange, ease((t - 0.22) * 3.6)) }
                } else if let date = items[n - 1].doneAt {
                    let month = calendar.component(.month, from: date)
                    photo(n - 1, CGRect(x: 0, y: 673, width: 720, height: 607), 1.017 + 0.06 * t)
                    label(months[month - 1], 360, 603, 69, italic, ink)
                    label(String(calendar.component(.year, from: date)), 94, 601, 19, mono, ink, 2)
                    label(String(format: "%02d", month), 622, 601, 21, mono, orange, 2)
                    line(CGPoint(x: 59, y: 551), CGPoint(x: 661, y: 551), ink, 1.4)
                    let day = items[n - 1].calendarDay
                    let sameDay = sameMonth && day != nil && items[n - 2].calendarDay == day
                    let days = calendar.range(of: .day, in: .month, for: date)?.count ?? 31
                    let first = Recap.monthStart(date)
                    let offset = calendar.component(.weekday, from: first) - 1
                    for k in 0..<7 {
                        label(["SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"][k],
                              102 + D(k) * 86, 519, 15, sans, k == 0 ? orange : ink, 2)
                    }
                    let progress = sameMonth ? ease((t - 0.08) / 0.22) : ease((t - 0.23) / 0.21)
                    let earlier = Set(items.prefix(n - 1).compactMap { item -> Int? in
                        guard let other = item.doneAt, calendar.isDate(other, equalTo: date, toGranularity: .month)
                        else { return nil }
                        return item.calendarDay
                    })
                    for k in 0..<days {
                        let q = k + offset
                        let x = 102 + D(q % 7) * 86
                        let y = 473 - D(q / 7) * 45
                        label(String(k + 1), x, y, 23, sans, q % 7 == 0 ? orange : ink)
                        if day == k + 1 {
                            orbit(x, y, 28, 18, orange, sameDay ? 1 : progress)
                        } else if earlier.contains(k + 1) {
                            c.setFillColor(orange.withAlphaComponent(0.76).cgColor)
                            c.fillEllipse(in: CGRect(x: x - 3, y: y - 20, width: 6, height: 6))
                        }
                    }
                    c.saveGState()
                    c.setAlpha(sameMonth ? ease((t - 0.09) / 0.13) : progress)
                    star(95, 155, 10, orange)
                    star(625, 155, 10, orange)
                    let caption =
                        titles && image(n - 1) != nil
                        ? items[n - 1].title : String(format: "Nº  %02d", n)
                    label(caption, 360, 155, 26, jp, ink, 1.3, width: 480, lines: 2)
                    c.restoreGState()
                }
            }
            page(j)
            if let previous, sameMonth && t < 0.24 {
                // Reveal the new print beneath the fixed binding. No overlapping faces or zoom reset.
                let edge = 720 * (1 - ease(t / 0.24))
                c.saveGState()
                c.clip(to: CGRect(x: 0, y: 673, width: edge, height: 607))
                c.draw(previous, in: box)
                c.restoreGState()
                if edge > 1 && edge < 719 {
                    fill(CGRect(x: edge - 1.5, y: 673, width: 3, height: 607), paper)
                }
                // Hold the previous annotation until the photo starts changing.
                c.saveGState()
                c.clip(to: CGRect(x: 0, y: 0, width: 720, height: 540))
                c.setAlpha(1 - ease(t / 0.12))
                c.draw(previous, in: box)
                c.restoreGState()
            } else if let previous, !sameMonth && j > 0 && t < 0.24 {
                let p = ease(t / 0.24)
                let y = 1280 * p
                c.saveGState()
                c.clip(to: CGRect(x: 0, y: y, width: 720, height: 1280 - y))
                c.draw(previous, in: box)
                c.restoreGState()
                c.saveGState()
                shadow()
                c.move(to: CGPoint(x: 0, y: y))
                c.addLine(to: CGPoint(x: 720, y: y))
                c.addLine(to: CGPoint(x: 720, y: y + 145 * sin(p * D.pi)))
                c.addQuadCurve(to: CGPoint(x: 0, y: y), control: CGPoint(x: 240, y: y + 51 * sin(p * D.pi)))
                c.setFillColor(cream.cgColor)
                c.fillPath()
                c.restoreGState()
            }
            for k in 0..<12 {
                let x = 52 + k * 56
                fill(CGRect(x: x - 7, y: 1218, width: 14, height: 19), ink)
                line(CGPoint(x: x, y: 1226), CGPoint(x: x, y: 1280), cream, 7)
            }
        } else {
            fill(box, cream)
            // Follow a continuous path through adjacent tiles, leaving the top left for type.
            let cells = [(1, 2), (1, 1), (0, 1), (0, 0), (1, 0)]
            func tile(_ k: Int) -> CGRect {
                if count > 5 { return RecapMovie.galleryTile(k, count: count) }
                if count == 1 { return CGRect(x: 10, y: 10, width: 700, height: 838) }
                if count == 2 { return CGRect(x: 10 + k * 354, y: 10, width: 346, height: 838) }
                if count == 3 {
                    return CGRect(x: 10 + 354 * cells[k].0, y: 10 + 634 * (cells[k].1 - 1), width: 346, height: 626)
                }
                if count == 4 && k == 3 { return CGRect(x: 10, y: 13, width: 700, height: 412) }
                return CGRect(x: 10 + 354 * cells[k].0, y: 13 + 421 * cells[k].1, width: 346, height: 412)
            }
            if count > 5 {
                let y: D = j == end ? galleryEndY : (dates.isEmpty ? 1167 : 1187)
                if j != end && !coverTitle.isEmpty { title(360, y, 640, 90, 62) }
                else { label(j == end ? "Wishes" : style.defaultTitle, j == end ? 315 : 360, y, 66, italic, ink) }
                if j == end { label(dates, 360, 1103, 16, mono, ink, 1) }
                label(j == end ? caption : dates, 360, j == end ? (dates.isEmpty ? 1122 : 1147) : 1120, 19, j == end ? jp : mono, ink, 1)
            } else {
                let x = compactGalleryHeading.x, y = compactGalleryHeading.y
                if j != end { label("W I S H E S", x, y + 98, 13, sans, ink, 2) }
                if j != end && !coverTitle.isEmpty {
                    title(x, y, count <= 2 ? 610 : 318, 146, 60)
                } else {
                    label(j == end ? "Wishes" : "A little", x, y + 30, 65, italic, ink)
                    label(j == end ? caption : "gallery", x, y - 38, j == end ? 17 : 68, j == end ? jp : italic, ink, width: 324, lines: 2)
                }
                label(dates, x, y - 121, 15, mono, ink, 1, width: 324)
            }
            let time = D(j) + t
            func drift(_ k: Int) -> D { 1.03 + 0.025 * sin(time * 2 + D(k)) }
            let p = j == 0 || j == end ? 0 : ease(t / 0.21) * ease((1 - t) / 0.21)
            if p < 1 {
                for k in 0..<count where k != i { photo(k, tile(k), drift(k)) }
            }
            let r = tile(i)
            let b = CGRect(
                x: r.minX * (1 - p), y: r.minY * (1 - p), width: r.width + (720 - r.width) * p,
                height: r.height + (1280 - r.height) * p)
            photo(current, b, drift(i) + 0.028 * p * (i % 2 == 0 ? t : 1 - t))
            if p > 0.85, let date = items[current].doneAt {
                c.saveGState()
                c.clip(to: b)
                c.setAlpha(ease((p - 0.85) / 0.15))
                if !dates.isEmpty || (titles && image(current) != nil) { shade(CGRect(x: 0, y: 0, width: 720, height: 538)) }
                if !dates.isEmpty { label(Recap.month(date), 360, 286, 20, sans, cream, 4) }
                if titles && image(current) != nil {
                    label(items[current].title, 360, dates.isEmpty ? 253 : 212, 32, jp, cream, 2.1, width: 584, lines: 2)
                }
                c.restoreGState()
            }
        }
    }
}

// Keep only completed local renders. A preview gets private links so evictions
// never remove a URL being played, saved, or handed to a share extension.
actor RecapCache {
    static let shared = RecapCache(root: FileManager.default.temporaryDirectory
        .appendingPathComponent("WishesRecapCache", isDirectory: true))
    private let root: URL
    private let files = FileManager.default
    static let lifetime: TimeInterval = 24 * 60 * 60
    private let capacity: Int
    private let byteLimit: Int
    init(root: URL, capacity: Int = 3, byteLimit: Int = 160 * 1024 * 1024) {
        self.root = root
        self.capacity = capacity
        self.byteLimit = byteLimit
    }

    // Never use an identifier alone as proof that Photos still allows access.
    func key(for film: Recap, scope: Scope = .report) -> String? {
        let ids = Set(film.items.compactMap(\.memoryID))
        var revisions = [String: String]()
        if !ids.isEmpty {
            guard [.authorized, .limited].contains(PHPhotoLibrary.authorizationStatus(for: .readWrite)) else { return nil }
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
            guard assets.count == ids.count else { return nil }
            assets.enumerateObjects { asset, _, _ in
                let stamp = asset.modificationDate?.timeIntervalSinceReferenceDate.bitPattern ?? 0
                revisions[asset.localIdentifier] = "\(stamp)/\(asset.pixelWidth)/\(asset.pixelHeight)/\(asset.duration)"
            }
        }
        guard let visual = Self.fingerprint(film, revisions: revisions) else { return nil }
        return SHA256.hash(data: Data((scope.rawValue + visual).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(_ film: Recap, revisions: [String: String]) -> String? {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        var parts = [build, TimeZone.current.identifier, Locale.current.identifier, film.style.rawValue,
                     film.dates(for: film.style), film.caption, film.coverTitle, String(film.titles), String(film.mediaOnly)]
        for item in film.items {
            guard let date = item.doneAt else { return nil }
            let id = item.memoryID ?? ""
            if item.memoryID != nil && revisions[id] == nil { return nil }
            parts += [String(item.id), item.title, String(date.timeIntervalSinceReferenceDate.bitPattern),
                      String(item.calendarDay ?? 0), id, revisions[id] ?? ""]
        }
        guard let data = try? JSONEncoder().encode(parts) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    enum Scope: String, CaseIterable {
        case report, annual
    }

    // Only the active edit belongs to the movie. Do not keep a copy of any
    // BucketItem, Photos identifier, unused cover title, or unselected Wish.
    private struct LastMovie: Codable {
        let key: String
        let created: Date
        let draft: RecapDraft
        let ids: [Int]
    }

    private func index(_ scope: Scope) -> URL {
        root.appendingPathComponent("last-" + scope.rawValue)
    }

    private func read(_ scope: Scope) -> LastMovie? {
        guard let data = try? Data(contentsOf: index(scope)),
              let last = try? JSONDecoder().decode(LastMovie.self, from: data),
              last.key.utf8.count == 64, last.key.allSatisfy({ $0.isHexDigit }),
              (1...Recap.limit).contains(last.ids.count) else { return nil }
        return last
    }

    @discardableResult
    func remember(_ film: Recap, draft: RecapDraft, key: String?, scope: Scope) -> Date? {
        guard !Task.isCancelled else { return nil }
        let url = index(scope)
        guard let key, let receipt = receipt(root.appendingPathComponent(key)),
              film.song == .silent || receipt.sizes[film.song.rawValue + ".mp4"] != nil else {
            try? files.removeItem(at: url)
            return nil
        }
        let ids = film.items.map(\.id)
        var edit = RecapDraft()
        edit.period = draft.period
        edit.style = film.style
        edit.coverTitle = film.coverTitle
        edit.song = film.song
        edit.titles = film.titles
        edit.showsDates = film.showsDates
        edit.showsTotal = film.showsTotal
        edit.mode = draft.mode
        if edit.mode == .manual {
            edit.manual = Set(ids)
            edit.hasManual = true
        }
        let last = LastMovie(key: key, created: receipt.created, draft: edit, ids: ids)
        do {
            try JSONEncoder().encode(last).write(to: url, options: [.atomic, .completeFileProtection])
        } catch { try? files.removeItem(at: url) }
        return receipt.created
    }

    func resume(in library: Recap, scope: Scope, period: ClosedRange<Date>?,
                now: Date = Date()) -> (RecapDraft, Recap)? {
        prune(now: now)
        guard let last = read(scope),
              scope != .annual || (period != nil && last.draft.period == period) else { return nil }
        let ids = Set(last.ids)
        let picked = library.items.filter { ids.contains($0.id) }
        let film = last.draft.film(from: library, automatic: picked)
        guard film.items.map(\.id) == last.ids, key(for: film, scope: scope) == last.key else {
            // The selection, visible total, source assets or permissions changed.
            // Do not silently substitute another previously exported movie.
            try? files.removeItem(at: index(scope))
            // Rebuild a curated film with the surviving choices, never widen
            // it to the entire library because a single source disappeared.
            if last.draft.mode == .manual || last.draft.mode == .media {
                var edit = last.draft
                edit.manual.formIntersection(film.items.map(\.id))
                return (edit, film)
            }
            return nil
        }
        return (last.draft, film)
    }

    private func entries() -> [URL] {
        ((try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix("last-") }
    }

    // Write the receipt last. A crash midway through linking a pair is a miss.
    private struct Receipt: Codable {
        let created: Date
        var touched = Date()
        let sizes: [String: Int]

        func write(to folder: URL) throws {
            try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("receipt"), options: .atomic)
        }
    }

    private func size(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    private func receipt(_ folder: URL) -> Receipt? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("receipt")),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.sizes["silent.mp4"] != nil,
              receipt.sizes.allSatisfy({ $1 > 0 && size(folder.appendingPathComponent($0)) == $1 })
        else { return nil }
        return receipt
    }

    func prune(now: Date = Date()) {
        let ordered = entries().compactMap { url -> (URL, Receipt)? in
            guard let info = receipt(url), (0..<Self.lifetime).contains(now.timeIntervalSince(info.created)) else {
                try? files.removeItem(at: url)
                return nil
            }
            return (url, info)
        }.sorted { $0.1.touched > $1.1.touched }
        var used = 0, count = 0
        for (url, info) in ordered {
            let bytes = info.sizes.values.reduce(0, +)
            if count >= capacity || bytes > byteLimit - used {
                try? files.removeItem(at: url)
            } else {
                used += bytes
                count += 1
            }
        }
        for scope in Scope.allCases where files.fileExists(atPath: index(scope).path) {
            guard let last = read(scope),
                  let info = receipt(root.appendingPathComponent(last.key)),
                  info.created == last.created else {
                try? files.removeItem(at: index(scope))
                continue
            }
        }
    }

    func save(_ movie: RecapMovie.Result, key: String, song: Recap.Song) {
        guard !Task.isCancelled, movie.cacheable,
              movie.hasSoundtrack == (song != .silent) else { return }
        let folder = root.appendingPathComponent(key)
        do {
            if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try files.linkItem(at: movie.silentURL, to: folder.appendingPathComponent("silent.mp4"))
            var sizes = ["silent.mp4": size(movie.silentURL)]
            if movie.hasSoundtrack {
                sizes[song.rawValue + ".mp4"] = size(movie.url)
                try files.linkItem(at: movie.url, to: folder.appendingPathComponent(song.rawValue + ".mp4"))
            }
            try Receipt(created: Date(), sizes: sizes).write(to: folder)
        } catch { try? files.removeItem(at: folder) }
        prune()
    }

    func lookup(_ key: String, song: Recap.Song) -> RecapMovie.Result? {
        prune()
        let folder = root.appendingPathComponent(key)
        let raw = folder.appendingPathComponent("silent.mp4")
        let scored = folder.appendingPathComponent(song.rawValue + ".mp4")
        guard var info = receipt(folder) else { return nil }
        let audio = song != .silent && files.fileExists(atPath: scored.path) ? scored : nil
        guard let result = try? RecapMovie.previewLinks(raw: raw, scored: audio) else { return nil }
        info.touched = Date()
        try? info.write(to: folder)
        return result
    }
}
