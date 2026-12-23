// Lists the windows of apps whose name starts with the given text (title, layer, on screen, bounds), even off screen.
import CoreGraphics
let prefix = CommandLine.arguments[1]
let all = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
for w in all {
    let owner = w[kCGWindowOwnerName as String] as? String ?? ""
    guard owner.hasPrefix(prefix) else { continue }
    print(owner, "|", w[kCGWindowName as String] as? String ?? "(no title)", "| layer", w[kCGWindowLayer as String] ?? "?",
          "| onscreen", w[kCGWindowIsOnscreen as String] ?? false, "|", w[kCGWindowBounds as String] ?? "")
}
