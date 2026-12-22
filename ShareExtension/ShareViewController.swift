import UIKit
import SwiftUI
import UniformTypeIdentifiers
import WidgetKit

// Principal class for the share extension. The system shows this view
// controller in a sheet when the user picks Wishes from the share
// sheet. We pull the shared URL / text / page title out of the
// extensionContext, then host the SwiftUI confirm sheet (ShareComposeView).
final class ShareViewController: UIViewController {

    override func viewDidLoad() {
        super.viewDidLoad()
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        Task { [weak self] in
            let input = await SharedInput.read(items)
            self?.showCompose(input)
        }
    }

    private func showCompose(_ input: SharedInput) {
        let compose = ShareComposeView(
            initialTitle: input.text,
            image: input.image,
            preview: input.preview,
            url: input.link?.absoluteString,
            onSave: { [weak self] in self?.complete() },
            onCancel: { [weak self] in self?.cancel() }
        )
        let host = UIHostingController(rootView: compose)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    private func complete() {
        // The compose sheet has already merged the new item into the shared
        // store — refresh the home-screen widget so it reflects the capture
        // without waiting for the app to next foreground.
        WidgetCenter.shared.reloadAllTimelines()
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func cancel() {
        extensionContext?.cancelRequest(
            withError: NSError(domain: "teratech.BucketList.ShareExtension", code: 0))
    }
}
