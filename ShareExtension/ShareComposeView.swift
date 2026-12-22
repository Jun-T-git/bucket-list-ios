import SwiftUI

// The confirm sheet shown by the share extension. A shared URL is turned into
// an editable "やりたいこと" candidate on-device (Foundation Models when
// available, rule-based otherwise). Saving writes straight to the shared App
// Group store.
//
// The form body is the shared `ItemForm` — identical to the in-app add/edit
// sheet. Two things differ by context: the chrome (system share sheet → nav bar)
// and the AI flow. Sharing a link signals intent, so a successful background
// reading is AUTO-ADOPTED here (no preview/反映) — but only the fields the user
// hasn't edited, and only when the link could actually be read. A non-URL or an
// unreadable link leaves the keyword draft in place and shows a small notice.
struct ShareComposeView: View {
    let initialTitle: String
    let image: NSItemProvider?
    let preview: NSItemProvider?
    let url: String?
    let onSave: () -> Void
    let onCancel: () -> Void

    @State private var title = ""
    @State private var priority: Priority = .maybe
    @State private var seasons: [SeasonTag] = [.any]
    @State private var tags: [String] = []        // tag keys
    @State private var memo = ""
    @State private var urlInput = ""

    @State private var allTags: [TagDef] = Tags.defaults

    @State private var started = false
    @State private var imageNotice: String?
    @State private var imageChoices: [ItemCandidate] = []
    @State private var readingImage = false
    @State private var useAuto = true
    @State private var isGenerating = false
    @State private var prewarmed = false
    @State private var urlState: URLState = .idle
    @State private var autoTask: Task<Void, Never>? = nil
    @State private var genTask: Task<Void, Never>? = nil
    @State private var lastQueriedURL = ""
    @State private var importOperation: Analytics.Operation?
    @State private var importAdopted = false

    // Which fields the user has edited by hand. The auto-adopted reading only
    // fills fields NOT in here, so a background read never clobbers a manual edit.
    @State private var touched: Set<TouchedField> = []
    @State private var applying = false
    @State private var saveError = false

    enum TouchedField: Hashable { case title, priority, seasons, tags }
    enum URLState { case idle, invalidFormat, generating, ok, suggested, failed, lowConfidence, blockedFree }

    private var canSave: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var canDefer: Bool {
        canSave && useAuto && touched.isEmpty && (readingImage ||
            (isGenerating && urlInput.trimmingCharacters(in: .whitespaces) == lastQueriedURL))
    }

    private func markTouched(_ f: TouchedField) {
        if !applying { touched.insert(f) }
    }

    private var urlNotice: String? {
        if (urlState == .lowConfidence || urlState == .failed),
           PostContext.supports(SourceType.detect(from: URLSafety.normalized(urlInput))) {
            return urlState == .lowConfidence
                ? "投稿からタイトルを絞れませんでした。タイトルを入力して保存できます。"
                : "投稿の本文を取得できませんでした。スクリーンショットを共有するか、タイトルを入力してください。"
        }
        switch urlState {
        case .invalidFormat: return "URLの形式で入力してください"
        case .failed:        return "このリンクを読み取れませんでした。内容を手入力してください。"
        case .ok:            return nil
        case .suggested:     return "投稿から推定した候補です。タイトルを確認してください。"
        case .lowConfidence: return "内容を自動で読み取れませんでした。タイトルを入力して保存してください。"
        case .blockedFree:   return "無料の自動取り込みは上限に達しました。アプリで Pro にすると無制限になります。内容は手入力でそのまま保存できます。"
        default:             return nil
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if canDefer {
                    Text(readingImage ? "先に保存して、季節やタグはあとで自動補完できます。" :
                         "先に保存して、タイトルやタグはあとで自動補完できます。")
                        .font(Theme.Font.sans(14, weight: .medium))
                        .foregroundColor(Theme.Color.ink1)
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                } else if let imageNotice {
                    HStack(spacing: 8) {
                        if readingImage { ProgressView().controlSize(.small) }
                        Text(imageNotice)
                            .font(Theme.Font.sans(14, weight: .medium))
                            .foregroundColor(Theme.Color.ink1)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                }
                if !readingImage, imageChoices.contains(where: { $0.title != title }) {
                    Menu {
                        ForEach(imageChoices, id: \.title) { option in
                            Button(option.title) {
                                title = option.title
                                markTouched(.title)
                                imageNotice = nil
                                applySeasonsTags(option.seasons, option.tags,
                                                 applySeasons: !touched.contains(.seasons),
                                                 applyTags: !touched.contains(.tags))
                            }
                        }
                    } label: {
                        Label("別のタイトル候補を選ぶ", systemImage: "text.viewfinder")
                            .font(Theme.Font.sans(14, weight: .medium))
                            .foregroundColor(Theme.Color.green700)
                            .frame(minHeight: 44)
                    }
                }
                ItemForm(
                    title: $title,
                    memo: $memo,
                    priority: Binding(get: { priority },
                                      set: { priority = $0; markTouched(.priority) }),
                    seasons: Binding(get: { seasons },
                                     set: { seasons = $0; markTouched(.seasons) }),
                    tags: Binding(get: { tags },
                                  set: { tags = $0; markTouched(.tags) }),
                    allTags: allTags,
                    onAddCustomTag: addCustomTagLocally,
                    urlText: $urlInput,
                    onUrlChanged: handleUrlChanged,
                    onUrlSubmit: { autoTask?.cancel(); onUrlSettled() },
                    isGenerating: isGenerating,
                    urlNotice: urlNotice,
                    onTitleBeganEditing: { markTouched(.title) }
                )
                .padding(.horizontal, 20)
                .padding(.top, 12)
            }
            .background(Theme.Color.pageBackground)
            .navigationTitle("Wishesに追加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { cancelImport(); onCancel() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(canDefer ? "先に保存" : "保存") { save() }
                        .disabled(!canSave)
                        .fontWeight(.semibold)
                }
            }
            .onAppear(perform: start)
            .onDisappear { autoTask?.cancel(); genTask?.cancel() }
            .alert("保存できませんでした", isPresented: $saveError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("保存中に問題が発生しました。アプリを開いてからもう一度お試しください。")
            }
        }
    }

    // MARK: - Logic

    private func start() {
        guard !started else { return }
        started = true
        Analytics.prepareFirstValueScope()
        // Make sure the file-coordinated store is seeded from any legacy blobs
        // before we read it, then load the user's current custom tags.
        SharedStore.migrateLegacyIfNeeded()
        allTags = Tags.defaults + SharedStore.snapshot().customTags
        let tweaks = Storage.loadTweaks() ?? Tweaks()
        useAuto = tweaks.autoClassify
        urlInput = url ?? ""   // seed the editable URL field with the shared link
        // Seed an instant, savable draft (shared page title + offline keyword
        // classifier) so the sheet is editable and saveable right away.
        applyManualDefaults()
        if let image {
            readImage(image)
            return
        }
        // With a URL, read it in the background and auto-adopt a successful result.
        // 自動分類オフ時は AI 補完（URL自動読み取り）を行わない — 手で編集・保存できる
        // 下書きだけを残す。ウォームアップも読み取りもスキップする。
        let raw = urlInput.trimmingCharacters(in: .whitespaces)
        if useAuto, !raw.isEmpty {
            prewarmed = true
            OnDeviceModel.prewarm()
            onUrlSettled()
        }
    }

    private func readImage(_ image: NSItemProvider) {
        guard useAuto else {
            imageNotice = "自動分類がオフです。タイトルを入力してください。"
            return
        }
        guard Storage.canAutoCapture else { urlState = .blockedFree; return }
        readingImage = true
        imageNotice = "画像からやりたいことを探しています…"
        let operation = Analytics.Operation(.importItem)
        importOperation = operation
        genTask = Task {
            let candidate = await ScreenshotCapture.make(provider: image, tags: allTags, onChoices: { options in
                guard !Task.isCancelled, operation === importOperation else { return }
                imageChoices = options
            }) { draft in
                guard !Task.isCancelled, operation === importOperation, urlInput.isEmpty else { return }
                applyAI(draft)
                imageNotice = "季節とタグを確認中…"
            }
            guard !Task.isCancelled, operation === importOperation, urlInput.isEmpty else { return }
            readingImage = false
            guard let candidate else {
                imageNotice = "画像から候補を絞れませんでした。タイトルを入力してください。"
                operation.finish(.error, error: .validation)
                return
            }
            applyAI(candidate)
            imageNotice = nil
            urlState = .ok
            importAdopted = true
            Storage.consumeFreeCapture()
        }
    }

    private func cancelImport() {
        importOperation?.finish(.cancelled)
        importOperation = nil
        importAdopted = false
    }

    private func handleUrlChanged(_ v: String) {
        if readingImage {
            genTask?.cancel()
            readingImage = false
            cancelImport()
        }
        imageNotice = nil
        imageChoices = []
        if v.trimmingCharacters(in: .whitespaces) != lastQueriedURL {
            genTask?.cancel()
            cancelImport()
            // A provisional title belongs to its link. Keep manual edits.
            if !lastQueriedURL.isEmpty, !touched.contains(.title) {
                applying = true
                title = ""
                applying = false
            }
            lastQueriedURL = ""
            isGenerating = false
            urlState = .idle
        }
        if useAuto, !prewarmed, !v.trimmingCharacters(in: .whitespaces).isEmpty {
            prewarmed = true
            OnDeviceModel.prewarm()
        }
        autoTask?.cancel()
        autoTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            if Task.isCancelled { return }
            await MainActor.run { onUrlSettled() }
        }
    }

    private func onUrlSettled() {
        let raw = urlInput.trimmingCharacters(in: .whitespaces)
        if raw.isEmpty {
            genTask?.cancel()
            urlState = .idle; isGenerating = false; lastQueriedURL = ""
            return
        }
        guard URLSafety.looksLikeWebURL(raw) else {
            genTask?.cancel()
            urlState = .invalidFormat; isGenerating = false
            Analytics.captureResult("invalid", source: "share")
            return
        }
        // 自動分類オフ時は AI 補完を行わない。手入力の下書きのまま保存できる状態にする。
        guard useAuto else {
            genTask?.cancel()
            isGenerating = false; urlState = .idle
            return
        }
        guard raw != lastQueriedURL else { return }
        // Pro soft-gate: the extension can't run StoreKit, so it reads the
        // entitlement + free allowance mirrored into the shared App Group. Out
        // of free reads (and not Pro) → skip the automatic reading and keep the
        // hand-seeded draft saveable; nudge toward Pro in the app.
        if !Storage.canAutoCapture {
            genTask?.cancel()
            isGenerating = false
            urlState = .blockedFree
            lastQueriedURL = raw
            return
        }
        lastQueriedURL = raw
        urlState = .generating
        withAnimation(.easeInOut(duration: 0.2)) { isGenerating = true }
        genTask?.cancel()
        cancelImport()
        let operation = Analytics.Operation(.importItem)
        importOperation = operation
        genTask = Task {
            // Pass the share sheet's own text (caption/tweet/title) as a signal —
            // for login-walled apps it often holds the real subject the server
            // fetch can't see. `initialTitle` is the untouched shared text.
            var c = await CandidateGenerator.make(rawURL: raw, memo: memo,
                                                  sharedText: raw == url ? initialTitle : "", existingTags: allTags)
            guard !Task.isCancelled else { return }
            if !Task.isCancelled, (!c.readable || c.title.isEmpty), raw == url, let preview, !touched.contains(.title),
               let link = URLSafety.normalized(raw),
               var draft = await ScreenshotCapture.make(provider: preview, tags: allTags) {
                draft.sourceURL = link
                c = draft
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                // Only the result for the URL still in the field wins.
                guard raw == urlInput.trimmingCharacters(in: .whitespaces),
                      operation === importOperation else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    isGenerating = false
                    if c.readable && !c.shouldConfirm {
                        // A successful read consumes one free import (no-op for Pro).
                        Storage.consumeFreeCapture()
                        applyAI(c)       // auto-adopt: fills only untouched fields
                        importAdopted = true
                        urlState = .ok
                        Analytics.captureResult("ok", source: "share")
                    } else if c.isSocialSuggestion {
                        applyAI(c)
                        urlState = .suggested
                        importAdopted = true
                        Analytics.captureResult("low_confidence", source: "share")
                    } else if c.readable {
                        // Read the link but couldn't confidently name it. Don't drop
                        // a placeholder ("この商品" 等) into the title — clear the
                        // provisional title (unless hand-edited) and ask the user to
                        // enter it. No free import is spent for a non-result.
                        if !touched.contains(.title), raw != url || !PostContext.supports(SourceType.detect(from: c.bestURL)) { title = "" }
                        urlState = .lowConfidence
                        operation.finish(.error, error: .validation)
                        Analytics.captureResult("low_confidence", source: "share")
                    } else {
                        if !touched.contains(.title), initialTitle == URL(string: raw)?.host,
                           PostContext.supports(SourceType.detect(from: URL(string: raw))) { title = "" }
                        urlState = .failed
                        operation.finish(.error, error: .unknown)
                        Analytics.captureResult("failed", source: "share")
                    }
                }
            }
        }
    }

    // Auto-adopt the reading, but never overwrite a field the user edited.
    private func applyAI(_ c: ItemCandidate) {
        applying = true
        if !touched.contains(.title) { title = c.title }
        if !touched.contains(.priority) { priority = c.priority }
        applySeasonsTags(c.seasons, c.tags,
                         applySeasons: !touched.contains(.seasons),
                         applyTags: !touched.contains(.tags))
        urlInput = c.bestURL?.absoluteString ?? urlInput
        lastQueriedURL = urlInput.trimmingCharacters(in: .whitespaces)
        applying = false
    }

    // Non-LLM defaults: the shared page title plus the keyword classifier
    // (offline, not the model). Seeds the form before the reading lands.
    private func applyManualDefaults() {
        applying = true
        if useAuto, let url, PostContext.supports(SourceType.detect(from: URLSafety.normalized(url))) {
            title = PostContext.draft(initialTitle, tags: allTags)?.title ?? ""
        } else {
            title = String(initialTitle.prefix(ItemCandidate.titleMaxLength))
        }
        if useAuto {
            priority = Classifier.priority(initialTitle)
            applySeasonsTags(Classifier.seasons(initialTitle), Classifier.tags(initialTitle))
        } else {
            priority = .maybe
            seasons = [.any]; tags = []
        }
        applying = false
    }

    private func applySeasonsTags(_ newSeasons: [SeasonTag], _ newTags: [String],
                                  applySeasons: Bool = true, applyTags: Bool = true) {
        if applySeasons {
            seasons = newSeasons.isEmpty ? [.any] : newSeasons   // keep month precision
        }
        if applyTags {
            tags = TagValidator.validate(newTags, against: allTags)
        }
    }

    // Custom-tag add without an AppStore — mirrors AppStore.addCustomTag but
    // persists through the shared, file-coordinated store. The host app picks it
    // up on foreground via AppStore.reload() → SharedStore.load().
    private func addCustomTagLocally(_ label: String) -> String? {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if let builtin = Tags.defaults.first(where: { $0.ja == trimmed }) { return builtin.key }
        var key: String?
        guard let updated = SharedStore.updateDocument({ document in
            if let existing = document.customTags.first(where: { $0.ja == trimmed }) {
                key = existing.key
                return true
            }
            guard document.customTags.count < Tags.maxCustom else { return false }
            let tag = TagDef(key: "c-" + UUID().uuidString, ja: trimmed, builtin: false)
            document.customTags.append(tag)
            key = tag.key
            return true
        }) else { return nil }
        allTags = Tags.defaults + updated.customTags
        return key
    }

    private func save() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Only persist the link if it actually looks like a URL.
        let link = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedURL = URLSafety.looksLikeWebURL(link) ? link : nil

        // Append through a coordinated read-modify-write: the id is computed
        // from the freshly-read document and the new item is merged in, so a
        // simultaneous host write can't drop either side's changes.
        let deferred = canDefer
        let adoptedOperation = importAdopted && importOperation?.finished == false ? importOperation : nil
        let operation = adoptedOperation ?? Analytics.Operation(.saveItem)
        var tagCount = 0
        let updated = SharedStore.updateDocument { doc in
            guard let id = doc.nextItemID else { return false }
            let selectedTags = doc.availableTags(tags)
            tagCount = selectedTags.count
            var item = BucketItem(
                id: id, title: trimmed, priority: priority,
                seasons: seasons.isEmpty ? [.any] : seasons,
                tags: selectedTags, meta: memo.trimmingCharacters(in: .whitespacesAndNewlines),
                done: false, doneAt: nil, via: "共有", url: savedURL,
                savedAt: BucketItem.savedAtFormatter.string(from: Clock.today)
            )
            if deferred { item.pendingCapture = UUID() }
            doc.items.insert(item, at: 0)
            return true
        }
        let ok = updated != nil
        // Only dismiss the share sheet as "saved" when the write actually
        // succeeded; otherwise warn instead of losing the item silently.
        operation.finish(ok ? .success : .error, error: .storage)
        if ok {
            if adoptedOperation == nil { cancelImport() }
            if deferred {
                genTask?.cancel()
                Storage.consumeFreeCapture()
                DeferredCapture.schedule()
            }
            Analytics.firstItemSaved()
            // Queued in the App Group; the host app sends it on next foreground.
            Analytics.itemAdded(priority: priority, seasons: seasons, tagCount: tagCount,
                                hasURL: savedURL != nil, source: "share",
                                fromCapture: urlState == .ok || urlState == .suggested)
            onSave()
        } else {
            saveError = true
        }
    }
}
