import BrowserBridge
import Foundation
import SafariServices

/// Safari's side of native messaging: the extension's `runtime.sendNativeMessage` arrives here (Safari starts this
/// app extension, which lives inside the app). It does what the helper does for the other browsers (HelperService).
/// Sandboxed: it may only write into the app's spool folder and read the app's settings (see build-app.sh).
@objc(SafariWebExtensionHandler)
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey]
        let reply: [String: Any]
        if let message, JSONSerialization.isValidJSONObject(message),
           let data = try? JSONSerialization.data(withJSONObject: message), data.count <= NativeMessaging.maxIncoming {
            reply = HelperService.handle(data)
        } else {
            reply = ["ok": false, "error": "Unreadable message"]
        }
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: reply]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }
}
