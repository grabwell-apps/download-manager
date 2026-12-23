import DownloadEngine
import Foundation

/// What the tool prints, in the user's language. The texts come from the app's translations (`Branding.textBundle`):
/// the tool runs from `Contents/Helpers`, outside the app's own resources. (Kept out of main.swift: every target's
/// main.swift would write its texts to the same place when they are collected for translation.)
enum Message {
    static func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: Branding.textBundle) }

    static func cantPass(_ error: Error) -> String {
        text("couldn't pass the request to \(Branding.appName): \(error.localizedDescription)")
    }
    static var cantStart: String { text("couldn't start \(Branding.appName). The request is waiting and runs when it next opens.") }
    static var pausing: String { text("Pausing every download.") }
    static var resuming: String { text("Resuming every download.") }
    static var startingMain: String { text("Starting the main queue.") }
    static func starting(_ queue: String) -> String { text("Starting the queue “\(queue)”.") }
    static func sentStarting(_ count: Int) -> String { text("Sent \(count) addresses to \(Branding.appName); downloading.") }
    static func added(_ count: Int) -> String { text("Added \(count) addresses to \(Branding.appName) without starting.") }
    static func sent(_ count: Int) -> String { text("Sent \(count) addresses to \(Branding.appName).") }
}
