// Screenshots every normal window of one app (by its name), one PNG per window. Nothing else on screen is captured.
// Usage: swift shoot-windows.swift "<app name>" <output folder> [prefix]
import CoreGraphics
import Foundation

let owner = CommandLine.arguments[1], out = CommandLine.arguments[2]
let prefix = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] + "-" : ""
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
for w in windows where (w[kCGWindowOwnerName as String] as? String) == owner && (w[kCGWindowLayer as String] as? Int) == 0 {
    guard let id = w[kCGWindowNumber as String] as? Int else { continue }
    let title = ((w[kCGWindowName as String] as? String) ?? "window").replacingOccurrences(of: "/", with: "_")
    let file = "\(out)/\(prefix)\(title.prefix(40)).png"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-o", "-l\(id)", file]
    try? p.run()
    p.waitUntilExit()
    print(file)
}
