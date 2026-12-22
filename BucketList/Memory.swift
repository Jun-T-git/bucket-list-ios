import SwiftUI
import PhotosUI
import AVFoundation

enum MemoryLibrary {
    static func asset(_ id: String?) -> PHAsset? {
        guard let id, [.authorized, .limited].contains(PHPhotoLibrary.authorizationStatus(for: .readWrite)) else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    // Cancellation can race the first callback or even the return of the PhotoKit
    // request ID. Only the first terminal event owns the continuation.
    private final class Request<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var id: PHImageRequestID?
        private var continuation: CheckedContinuation<Value?, Never>?
        private var finished = false
        private var timeout: DispatchWorkItem?

        func resolve(_ value: Value?, cancel: Bool = false) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let callback = continuation
            continuation = nil
            timeout?.cancel()
            timeout = nil
            let request = id
            lock.unlock()
            if cancel, let request { PHImageManager.default().cancelImageRequest(request) }
            callback?.resume(returning: value)
        }

        func run(_ start: () -> PHImageRequestID) async -> Value? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { result in
                    lock.lock()
                    if finished { lock.unlock(); result.resume(returning: nil); return }
                    continuation = result
                    let timer = DispatchWorkItem { [weak self] in self?.resolve(nil, cancel: true) }
                    timeout = timer
                    lock.unlock()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: timer)
                    let newID = start()
                    lock.lock()
                    id = newID
                    let stop = finished
                    lock.unlock()
                    if stop { PHImageManager.default().cancelImageRequest(newID) }
                }
            } onCancel: { self.resolve(nil, cancel: true) }
        }
    }

    static func image(_ asset: PHAsset, size: CGFloat, network: Bool = true) async -> UIImage? {
        let request = Request<UIImage>()
        return await request.run {
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = network
            return PHImageManager.default().requestImage(for: asset,
                targetSize: CGSize(width: size, height: size), contentMode: .aspectFit, options: options) { image, info in
                if info?[PHImageCancelledKey] as? Bool == true || info?[PHImageErrorKey] != nil {
                    request.resolve(nil)
                } else if !network || info?[PHImageResultIsDegradedKey] as? Bool != true {
                    request.resolve(image)
                }
            }
        }
    }

    static func video(_ asset: PHAsset) async -> AVAsset? {
        let request = Request<AVAsset>()
        return await request.run {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            return PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { video, _, _ in
                request.resolve(video)
            }
        }
    }

}

struct MemoryThumbnail: View {
    let id: String
    var showStatus = true
    var size: CGFloat = 960
    var network = true
    var fit = false
    @State private var image: UIImage?
    @State private var missing = false
    @State private var video = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
                } else {
                    Color(red: 0.05, green: 0.21, blue: 0.16)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height).clipped()
            .overlay {
                if missing && showStatus {
                    Image(systemName: network ? "exclamationmark.triangle" : "photo").foregroundStyle(.white)
                        .accessibilityLabel("読み込めません")
                }
                else if video && showStatus { Image(systemName: "video.fill").foregroundStyle(.white).shadow(radius: 3) }
            }
        }
        .task(id: "\(id)-\(phase == .active)") {
            guard phase == .active else { return }
            image = nil
            missing = false
            video = false
            let asset = MemoryLibrary.asset(id)
            video = asset?.mediaType == .video
            if let asset {
                let photo = await MemoryLibrary.image(asset, size: size, network: network)
                guard !Task.isCancelled else { return }
                image = photo
            }
            missing = image == nil
        }
    }
}

struct MemorySheet: View {
    let item: BucketItem
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                if let live = store.items.first(where: { $0.id == item.id && $0.done }) {
                    MemoryEditor(item: live, pickOnOpen: item.memoryID == nil).padding()
                }
            }
            .navigationTitle(item.title).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完了") { dismiss() } }
        }.presentationDetents([.height(440), .large])
    }
}

struct AchievementThumbnail: View {
    let id: String

    var body: some View {
        MemoryThumbnail(id: id, size: 180, network: false)
            .frame(width: 50, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityLabel("達成時の写真・動画")
    }
}

struct MemoryEditor: View {
    let item: BucketItem
    var pickOnOpen = false
    var draft: Binding<AchievementMemory?>?
    private var identifier: String? {
        if let edit = draft?.wrappedValue { return edit.identifier }
        return item.memoryID
    }
    private var pickerLabel: String {
        if identifier != nil { return "選び直す" }
        return draft == nil ? "写真・動画を追加" : "写真・動画付きで達成を記録する"
    }

    @State private var requested = false
    @EnvironmentObject private var store: AppStore
    @Environment(\.openURL) private var openURL
    @State private var choice: PhotosPickerItem?
    @State private var picking = false
    @State private var remove = false
    @State private var problem: String?
    @State private var limited = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if draft == nil, let id = identifier {
                MemoryThumbnail(id: id, fit: true).frame(height: 154)
                    .background(Theme.Color.paper2, in: RoundedRectangle(cornerRadius: 16))
            }
            HStack(spacing: 10) {
                if draft != nil, let id = identifier {
                    MemoryThumbnail(id: id, size: 240, fit: true)
                        .frame(width: 62, height: 62)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                Button {
                    Task { await pick() }
                } label: {
                    Label(pickerLabel, systemImage: "photo.badge.plus")
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .font(.subheadline.bold()).frame(minHeight: 44)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(Theme.Color.green700)
                if identifier != nil {
                    Button("外す", role: .destructive) { remove = true }
                        .frame(minWidth: 44, minHeight: 44)
                        .confirmationDialog("写真アプリの原本は残ります", isPresented: $remove, titleVisibility: .visible) {
                            Button("記録から外す", role: .destructive) { save(nil) }
                        }
                }
            }
            if draft == nil {
                Text("写真1枚か動画1本を「写真」から参照します。振り返りには動画の冒頭2.5秒までを使います。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if limited {
                Button("アクセスできる写真を変更") { settings() }.font(.caption)
            }
        }
        .tint(Theme.Color.green700)
        .task {
            limited = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited
            if pickOnOpen && !requested {
                requested = true
                await pick()
            }
        }
        .photosPicker(isPresented: $picking, selection: $choice, matching: .any(of: [.images, .videos]), photoLibrary: .shared())
        .onChange(of: choice) { _, value in
            guard let value else { return }
            choice = nil
            guard let asset = MemoryLibrary.asset(value.itemIdentifier) else {
                problem = "この項目は参照できません。設定でこの写真や動画へのアクセスを許可して、もう一度選んでください。"
                return
            }
            save(asset.localIdentifier)
        }
        .alert("記録を更新できません", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("設定を開く") { settings() }
            Button("閉じる", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    @MainActor private func pick() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard !Task.isCancelled else { return }
        limited = status == .limited
        if limited || status == .authorized { picking = true }
        else { problem = "写真へのアクセスが必要です。設定で、使いたい写真や動画だけを許可できます。" }
    }

    private func settings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    private func save(_ id: String?) {
        if let draft {
            draft.wrappedValue = AchievementMemory(identifier: id)
            return
        }
        if store.setMemory(id: item.id, identifier: id) { Haptics.success() }
        else { problem = "達成記録と端末の空き容量を確認してください。" }
    }
}
