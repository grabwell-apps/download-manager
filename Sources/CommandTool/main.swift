import BrowserBridge
import DownloadEngine
import Foundation

// The app's command-line tool. It lives inside the app (Contents/Helpers) and is linked into the user's PATH from
// Settings › General. It never downloads anything itself: requests go to the app through the same private folder the
// browser helper uses, and the app is started (in the background) if it isn't running.

let command = (CommandLine.arguments.first.map { ($0 as NSString).lastPathComponent }) ?? "download"

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data("\(command): \(message)\n".utf8))
    exit(code)
}

switch CommandLineOptions.parse(Array(CommandLine.arguments.dropFirst())) {
case .failure(let error):
    fail(error.description, code: 64) // EX_USAGE
case .success(.help):
    print(CommandLineOptions.usage(command: command))
case .success(.version):
    print("\(Branding.appName) \(Branding.version)")
case .success(.list):
    print(CommandLineOptions.listText(DownloadCenter.readSaved()))
case .success(.send(let request)):
    do {
        try Spool().write(request)
    } catch {
        fail(Message.cantPass(error), code: 73) // EX_CANTCREAT
    }
    let wasRunning = HelperService.appIsRunning()
    HelperService.launchApp()
    if !wasRunning, !HelperService.appIsRunning() {
        fail(Message.cantStart, code: 69) // EX_UNAVAILABLE
    }
    if request.type == "command", let action = request.command?.action {
        print(action == "pauseAll" ? Message.pausing : Message.resuming)
    } else if request.type == "command" {
        let queue = request.command?.startQueue ?? ""
        print(queue.isEmpty ? Message.startingMain : Message.starting(queue))
    } else {
        let count = request.items?.count ?? 0
        switch request.command?.start {
        case "now": print(Message.sentStarting(count))
        case "later": print(Message.added(count))
        default: print(Message.sent(count))
        }
    }
}
