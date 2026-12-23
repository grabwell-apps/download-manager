import AppKit
import DownloadEngine
import SwiftUI

@main
struct MainApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Local private var app = AppState()

    var body: some Scene {
        Window(AppInfo.name, id: "main") {
            MainView()
                .environment(app)
                .frame(minWidth: 860, minHeight: 460)
        }
        .defaultSize(width: 1180, height: 680)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { app.checkForUpdates(userInitiated: true) }.disabled(app.checkingForUpdates)
            }
            CommandGroup(replacing: .newItem) {
                Button("Add Download…") { app.beginAdd() }.keyboardShortcut("n")
                Button("Add Links from Clipboard…") { app.addLinksFromClipboard() }.keyboardShortcut("v", modifiers: [.command, .option, .shift])
                Button("New Site Grabber Project…") { app.newGrabberProject() }.keyboardShortcut("g", modifiers: [.command, .shift])
                Divider()
                Button("Import…") { app.importList() }
                Menu("Export") {
                    Button("Download List…") { app.exportList(asText: false) }
                    Button("Addresses as Text…") { app.exportList(asText: true) }
                }
                Divider()
                Button("Clean Up Leftover Parts…") { app.cleanUpLeftoverParts() }
            }
            CommandGroup(replacing: .help) {
                Button("\(AppInfo.name) Help") { app.showHelp() }.keyboardShortcut("?", modifiers: .command)
                Divider()
                ForEach(HelpTopic.allCases.filter { $0 != .start }) { topic in Button(topic.title) { app.showHelp(topic) } }
            }
            CommandGroup(after: .sidebar) {
                Button("Reset List Columns") { app.columnsReset += 1 }
            }
            CommandGroup(after: .textEditing) {
                Menu("Find Options") {
                    ForEach(FindField.allCases) { field in
                        Toggle("Look in \(field.title)", isOn: Binding(
                            get: { app.findFields.contains(field) },
                            set: { on in
                                if on { app.findFields.insert(field) } else if app.findFields.count > 1 { app.findFields.remove(field) }
                            }))
                    }
                    Divider()
                    Toggle("Match Case", isOn: Binding(get: { app.findMatchCase }, set: { app.findMatchCase = $0 }))
                    Toggle("Match the Whole Text", isOn: Binding(get: { app.findWholeText }, set: { app.findWholeText = $0 }))
                }
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Add Download from Clipboard") { app.beginAdd() }.keyboardShortcut("v", modifiers: [.command, .shift])
            }
            CommandMenu("Downloads") {
                Button("Resume") { app.resume(app.selectedIDs) }.keyboardShortcut("r")
                Button("Pause") { app.center.pause(app.selectedIDs) }.keyboardShortcut(".")
                Button("Download Again from the Start") { if let item = app.selectedItems.first { app.restart(item.id) } }
                    .disabled(app.selectedItems.count != 1 || app.selectedItems.first?.status == .downloading)
                Divider()
                Button("Resume All") { app.resumeAll() }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Pause All") { app.center.pauseAll() }.keyboardShortcut(".", modifiers: [.command, .shift])
                Divider()
                Menu("Start Queue") {
                    ForEach(app.center.queues) { q in Button(q.name) { app.center.startQueue(q.id) }.disabled(q.isRunning == true) }
                }
                Menu("Stop Queue") {
                    ForEach(app.center.queues) { q in Button(q.name) { app.center.stopQueue(q.id) }.disabled(q.isRunning != true) }
                }
                Button("New Queue…") { app.newQueue() }
                Menu("Queue Settings") {
                    ForEach(app.center.queues) { q in Button(q.name) { app.editQueue(q.id) } }
                }
                Menu("Queue Schedule") {
                    ForEach(app.center.queues) { q in Button(q.name) { app.editQueue(q.id, tab: 1) } }
                }
                Divider()
                Button("Remove Finished from List…") { app.confirmRemoveFinished() }
                Toggle("Show Drop Target", isOn: Binding(get: { app.showDropTarget }, set: { app.showDropTarget = $0 }))
                Button("Show in Finder") { app.reveal(app.selectedItems) }.keyboardShortcut("f", modifiers: [.command, .option])
                Button("Properties") { app.showProperties(app.selection) }
                    .keyboardShortcut("i")
                    .disabled(app.selection.isEmpty)
                Button("Move or Rename…") { if let item = app.selectedItems.first { app.moveOrRename(item) } }
                    .disabled(app.selection.count != 1)
            }
        }

        WindowGroup("Download File", id: "start", for: UUID.self) { $id in
            StartWindow(requestID: id).environment(app)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        WindowGroup("Download", id: "progress", for: UUID.self) { $id in
            ProgressWindow(downloadID: id).environment(app)
        }
        .windowResizability(.contentMinSize)

        WindowGroup("Download Complete", id: "complete", for: UUID.self) { $id in
            CompleteWindow(downloadID: id).environment(app)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        WindowGroup("Properties", id: "properties", for: UUID.self) { $id in
            PropertiesWindow(downloadID: id).environment(app)
        }
        .windowResizability(.contentSize)

        WindowGroup("Playlist", id: "playlist", for: UUID.self) { $id in
            PlaylistWindow(groupID: id).environment(app)
        }
        .defaultSize(width: 880, height: 580)

        WindowGroup("Site Grabber", id: "grabber", for: UUID.self) { $id in
            GrabberWindow(projectID: id).environment(app)
        }
        .defaultSize(width: 980, height: 640)

        Window("Drop Target", id: "dropTarget") {
            DropTargetView().environment(app)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultPosition(.topTrailing)

        Window("\(AppInfo.name) Help", id: "help") {
            HelpWindow().environment(app)
        }
        .defaultSize(width: 880, height: 620)

        Window("When Done", id: "power") {
            PowerWindow().environment(app)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Settings {
            SettingsView().environment(app)
        }

        MenuBarExtra {
            MenuBarMenu().environment(app)
        } label: {
            MenuBarLabel().environment(app)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let services = ServiceProvider()

    /// Downloads keep running from the menu bar after the window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
    }

    /// The app's link scheme, and link files dropped on the Dock icon or opened with the app.
    func application(_ application: NSApplication, open urls: [URL]) {
        ExternalLinks.open(urls)
    }
}
