import BrowserBridge
import DownloadEngine
import Foundation

// The browser extension's helper. A browser starts it (through the manifest the app installs),
// writes length-prefixed JSON to stdin and reads replies from stdout. Nothing else may go to stdout.
// The work itself is HelperService's (shared with the Safari extension).

func reply(_ object: [String: Any]) {
    guard let json = try? JSONSerialization.data(withJSONObject: object), json.count <= NativeMessaging.maxOutgoing else { return }
    FileHandle.standardOutput.write(NativeMessaging.frame(json))
}

// Browsers send one message per launch for sendNativeMessage, or many over a long-lived port.
let stdin = FileHandle.standardInput
while true {
    do {
        guard let message = try NativeMessaging.readMessage({ stdin.readData(ofLength: $0) }) else { break }
        reply(HelperService.handle(message))
    } catch {
        reply(["ok": false, "error": "Bad message framing"])
        break
    }
}
