import Foundation
import SafariServices

// ExtensionKit creates and invokes the principal class on a background queue.
nonisolated final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let request = Request(context: context)
        Task { @MainActor in await request.complete() }
    }

    // NSExtensionContext predates Sendable. Transfer it once, without reading it
    // on the caller's queue. All message access and completion run on MainActor.
    private nonisolated struct Request: @unchecked Sendable {
        let context: NSExtensionContext

        @MainActor func complete() async {
            let input = (context.inputItems.first as? NSExtensionItem)?.userInfo?[SFExtensionMessageKey] as? [String: Any]
            let response: [String: Any]
            if let input { response = await SafariWebVaultSession.shared.respond(input) }
            else { response = SafariWebResponse.failure("invalid", status: "invalid") }
            let item = NSExtensionItem()
            item.userInfo = [SFExtensionMessageKey: SafariWebResponse.jsonSafe(response)]
            context.completeRequest(returningItems: [item])
        }
    }
}
