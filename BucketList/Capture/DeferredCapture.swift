import BackgroundTasks
import Foundation
import WidgetKit

enum DeferredCapture {
    static let identifier = "teratech.BucketList.capture"

    @MainActor static var editingIDs = Set<Int>()

    static func schedule() {
        // Scheduling is opportunistic. The durable token is also read on foreground.
        try? BGTaskScheduler.shared.submit(BGAppRefreshTaskRequest(identifier: identifier))
    }

    static func merge(_ candidate: ItemCandidate?, into item: inout BucketItem,
                      matching original: BucketItem, tags: [TagDef]) {
        guard original.pendingCapture != nil, item == original else { return }
        item.pendingCapture = nil
        guard !item.done, let candidate, candidate.readable, !candidate.shouldConfirm else { return }
        // A screenshot title has already been reviewed. Only replace a link draft.
        if item.url != nil, !candidate.title.isEmpty {
            item.title = String(candidate.title.prefix(ItemCandidate.titleMaxLength))
        }
        if item.tags.isEmpty { item.tags = TagValidator.validate(candidate.tags, against: tags) }
        if item.normalizedSeasons == [.any], !candidate.seasons.isEmpty {
            item.seasons = candidate.seasons
        }
    }

    @MainActor
    static func resolve(_ item: BucketItem, tags: [TagDef]) async -> ItemCandidate? {
        guard !item.done, (Storage.loadTweaks() ?? Tweaks()).autoClassify else { return nil }
        if let link = item.url {
            return await CandidateGenerator.make(rawURL: link, memo: item.meta,
                                                  sharedText: item.title, existingTags: tags, allowSuggestions: false)
        }
        return await OnDeviceModel.screenshot(item.title, tags: tags)
    }

    // Never hold a file coordination lock across a network or inference await.
    // Recheck the entire item and token under the lock before writing.
    @MainActor
    static func drain(background: Bool = false, whileAllowed: () -> Bool, didWrite: () -> Void) async -> Bool {
        guard whileAllowed(), !Task.isCancelled else { return false }
        guard case .loaded(let snapshot) = SharedStore.load() else { return false }
        var completed = true
        for original in snapshot.items.reversed() where original.pendingCapture != nil {
            guard whileAllowed(), !Task.isCancelled else { return false }
            if editingIDs.contains(original.id) { continue }
            let candidate = await resolve(original, tags: Tags.defaults + snapshot.customTags)
            guard whileAllowed(), !Task.isCancelled else { return false }
            let enabled = (Storage.loadTweaks() ?? Tweaks()).autoClassify
            // A background wake can be throttled. Leave doubtful work for the next foreground.
            if background && enabled && !original.done &&
                (candidate == nil || candidate?.shouldConfirm == true || candidate?.readable == false) {
                completed = false
                continue
            }
            if editingIDs.contains(original.id) { continue }
            var changed = false
            guard SharedStore.mutate({ doc in
                guard let index = doc.items.firstIndex(of: original) else { return }
                changed = true
                merge(enabled ? candidate : nil, into: &doc.items[index], matching: original,
                      tags: Tags.defaults + doc.customTags)
            }) else { return false }
            guard changed else { continue }
            WidgetCenter.shared.reloadAllTimelines()
            didWrite()
        }
        return completed
    }
}
