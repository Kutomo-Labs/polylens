import Foundation
import SafariServices
import PolylensExtensionCore

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling, @unchecked Sendable {
    // iOS 26 instantiates the principal class on a background dispatch queue;
    // this class must NOT be @MainActor or init() traps. See CLAUDE.md.
    private let dispatcher = MessageDispatcher()

    func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem
        let message = UnsafeBox(nativeMessage(from: request))
        let contextBox = UnsafeBox(context)

        Task {
            let response = await dispatcher.handle(message.value)
            complete(context: contextBox.value, response: response)
        }
    }

    private func nativeMessage(from request: NSExtensionItem?) -> Any? {
        if #available(iOS 15.0, macOS 11.0, *) {
            request?.userInfo?[SFExtensionMessageKey]
        } else {
            request?.userInfo?["message"]
        }
    }

    private func complete(context: NSExtensionContext, response: [String: Any]) {
        let responseItem = NSExtensionItem()
        if #available(iOS 15.0, macOS 11.0, *) {
            responseItem.userInfo = [SFExtensionMessageKey: response]
        } else {
            responseItem.userInfo = ["message": response]
        }
        context.completeRequest(returningItems: [responseItem], completionHandler: nil)
    }
}

private struct UnsafeBox<T>: @unchecked Sendable {
    let value: T

    init(_ value: T) {
        self.value = value
    }
}
