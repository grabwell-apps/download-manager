// swift-tools-version:5.10
import Foundation
import PackageDescription

/// The app's Shortcuts actions are described by metadata that scripts/build-app.sh extracts (with Xcode's
/// appintentsmetadataprocessor) from values the compiler records for these protocols.
let appIntentsProtocols = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Packaging/appintents-protocols.json").path

// Target names are neutral on purpose: the product name lives only in branding.env.
let package = Package(
    name: "DownloadManager",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MacApp", targets: ["MacApp"]),
        .executable(name: "NativeHost", targets: ["NativeHost"]),
        .executable(name: "SafariExtension", targets: ["SafariExtension"]),
        .executable(name: "CommandTool", targets: ["CommandTool"]),
    ],
    targets: [
        // Download engine, queue, categories, persistence, branding. No UI.
        .target(name: "DownloadEngine"),
        // Browser messages: native-messaging framing, request format, the spool folder, host manifests.
        .target(name: "BrowserBridge", dependencies: ["DownloadEngine"]),
        // SwiftUI app.
        .executableTarget(name: "MacApp", dependencies: ["DownloadEngine", "BrowserBridge"],
                          swiftSettings: [.unsafeFlags(["-emit-const-values",
                                                        "-Xfrontend", "-const-gather-protocols-file", "-Xfrontend", appIntentsProtocols])]),
        // Helper the browsers start through native messaging. Lives inside the app bundle.
        .executableTarget(name: "NativeHost", dependencies: ["BrowserBridge"]),
        // Safari's native-messaging handler: an app extension (.appex) inside the app, started by NSExtensionMain.
        .executableTarget(name: "SafariExtension", dependencies: ["BrowserBridge"],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"]),
                                           .linkedFramework("SafariServices")]),
        // The command-line tool (named in branding.env), inside the app; it passes requests to the app like the helper.
        .executableTarget(name: "CommandTool", dependencies: ["BrowserBridge"]),
        .testTarget(name: "DownloadEngineTests", dependencies: ["DownloadEngine", "BrowserBridge"]),
    ]
)
