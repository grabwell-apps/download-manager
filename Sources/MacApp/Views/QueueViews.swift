import AppKit
import DownloadEngine
import SwiftUI
import UserNotifications

/// Which queue the editor sheet shows (a new one is created first).
struct CategoryEditRequest: Identifiable {
    let id = UUID()
    var categoryID: String
}

struct QueueEditRequest: Identifiable {
    let id = UUID()
    var queueID: String
    /// 0 settings, 1 schedule, 2 downloads.
    var tab = 0
}

extension AppState {
    func newQueue() {
        let number = center.queues.count
        let id = center.addQueue(name: number == 1 ? String(localized: "Later") : String(localized: "Queue \(number)"))
        filter = .queue(id)
        queueEditor = QueueEditRequest(queueID: id)
        open(.main)
    }

    /// Opens a queue's settings (from a menu or the toolbar), in the main window.
    func editQueue(_ id: String, tab: Int = 0) {
        open(.main)
        queueEditor = QueueEditRequest(queueID: id, tab: tab)
    }

    func addCategory() {
        let id = center.addCategory(named: String(localized: "New Category"))
        open(.main)
        categoryEditor = CategoryEditRequest(categoryID: id)
    }

    func deleteCategory(_ id: String) {
        guard let category = center.categories.first(where: { $0.id == id }),
              confirm(String(localized: "Delete the category “\(category.name)”?"),
                      String(localized: "Its downloads are sorted into the other categories. No files are moved or deleted."), button: String(localized: "Delete")) else { return }
        center.removeCategory(id)
        if filter == .category(id) { filter = .all }
    }

    func toggleQueue(_ id: String) {
        if center.queue(id)?.isRunning == true { center.stopQueue(id) } else { center.startQueue(id) }
    }

    /// Starts and stops queues on their schedules. Called every few seconds; catches up after sleep.
    /// Once a day: when queues want the Mac woken but the wake times need setting or renewing, say so.
    func remindAboutWakeTimes() {
        guard center.queues.contains(where: { $0.schedule?.wakeMac == true }),
              lastWakeReminder.map({ Date().timeIntervalSince($0) > 86_400 }) ?? true else { return }
        lastWakeReminder = Date()
        if WakeScheduler.status(center) == .needsUpdate {
            notify(title: String(localized: "Wake times need renewing"),
                   body: String(localized: "So the Mac wakes for scheduled downloads, open the queue's Schedule and choose Set Wake Times."))
        }
    }

    func checkSchedules(now: Date = Date()) {
        defer { lastScheduleCheck = now }
        if now.timeIntervalSince(lastWakeReminder ?? .distantPast) > 86_400 { remindAboutWakeTimes() }
        checkGrabberSchedules(now: now)
        checkForUpdatesIfDue(now: now)
        for queue in center.queues {
            guard let schedule = queue.schedule else { continue }
            switch schedule.change(from: lastScheduleCheck, to: now) {
            case .start? where queue.isRunning != true:
                // A repeat with nothing to do would only announce "finished" (and run its when-done action) again.
                if schedule.repeatMinutes != nil, queue.synchronizes != true,
                   !center.items.contains(where: { $0.queueID == queue.id && $0.groupID == nil && $0.status != .completed }) { continue }
                center.startQueue(queue.id)
            case .stop? where queue.isRunning == true: center.stopQueue(queue.id)
            default: break
            }
        }
    }

    func startScheduler() {
        lastScheduleCheck = Date()
        sleepGuard.start { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.keepAwake else { return false }
                if self.center.items.contains(where: { $0.status.isActive }) { return true }
                if self.grabberRuns.values.contains(where: \.exploring) { return true }
                // Woken for a queue: stay up until it starts.
                let soon = Date().addingTimeInterval(WakePlan.lead + 3 * 60)
                return self.center.queues.contains { q in
                    q.schedule?.wakeMac == true && (q.schedule?.nextStart(after: Date()).map { $0 <= soon } ?? false)
                }
            }
        }
        remindAboutWakeTimes()
        for queue in center.queues where queue.schedule?.startOnLaunch == true { center.startQueue(queue.id) }
        schedulerTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSchedules() }
        }
    }

    /// A synchronization queue checked its finished files.
    func queueSynced(_ queue: DownloadQueue, _ summary: SyncSummary) {
        guard notifyWhenDone, !summary.updated.isEmpty || !summary.unknown.isEmpty else { return }
        var parts: [String] = []
        if !summary.updated.isEmpty { parts.append(String(localized: "\(summary.updated.count) newer versions found, downloading")) }
        if !summary.unchanged.isEmpty { parts.append(String(localized: "\(summary.unchanged.count) unchanged")) }
        if !summary.unknown.isEmpty { parts.append(String(localized: "\(summary.unknown.count) couldn't be checked")) }
        let title = String(localized: "“\(queue.name)” checked its files")
        let body = String(localized: "\(parts.joined(separator: ", ")).")
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "sync-" + queue.id, content: content, trigger: nil))
        }
    }

    /// Download › Check for a Newer Version: asks the server about the selected finished files.
    func checkForNewerVersions(_ items: [DownloadItem]) {
        let ids = items.filter { $0.status == .completed }.map(\.id)
        guard !ids.isEmpty else { return }
        Task { @MainActor in
            let summary = await center.checkForNewerVersions(ids)
            let alert = NSAlert()
            if !summary.updated.isEmpty {
                alert.messageText = summary.updated.count == 1 && ids.count == 1 ? String(localized: "A newer version is on the server")
                    : String(localized: "\(summary.updated.count) of \(ids.count) files have newer versions")
                alert.informativeText = String(localized: "Downloading again. The old version goes to the Trash when the new one is in place.")
            } else if summary.unknown.isEmpty {
                alert.messageText = ids.count == 1 ? String(localized: "The file is up to date") : String(localized: "All \(ids.count) files are up to date")
            } else {
                alert.messageText = summary.unknown.count == ids.count ? String(localized: "Couldn't tell whether anything changed") : String(localized: "Some files couldn't be checked")
                alert.informativeText = Array(Set(summary.unknown.values)).sorted().joined(separator: "\n")
            }
            alert.runModal()
        }
    }

    func queueFinished(_ queue: DownloadQueue) {
        play(.queueFinished)
        let items = center.items(inQueue: queue.id)
        let failed = items.filter { $0.status == .failed }.count
        if notifyWhenDone {
            let title = String(localized: "Queue “\(queue.name)” finished")
            let body = failed == 0 ? String(localized: "All its downloads are done.") : String(localized: "\(failed) downloads failed.")
            let id = "queue-" + queue.id
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                guard granted else { return }
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            }
        }
        switch queue.whenDone ?? .nothing {
        case .sleep, .shutDown, .quitApp:
            powerAction = PowerAction(action: queue.whenDone!, fileName: String(localized: "\(queue.name) queue"), deadline: Date().addingTimeInterval(PowerAction.delay))
            open(.power)
        default:
            break
        }
    }
}

/// Sidebar rows for the queues.
struct QueueSidebarSection: View {
    @Environment(AppState.self) private var app

    var body: some View {
        Section("Queues") {
            ForEach(app.center.queues) { queue in
                let unfinished = app.center.items.filter { $0.queueID == queue.id && $0.status != .completed }.count
                Label {
                    HStack(spacing: 4) {
                        Text(queue.name)
                        if queue.schedule?.startAt != nil {
                            Image(systemName: "clock").font(.caption).foregroundStyle(.secondary).help(scheduleText(queue))
                        }
                    }
                } icon: {
                    Image(systemName: queue.isRunning == true ? "play.circle.fill" : "list.bullet.circle")
                        .foregroundStyle(queue.isRunning == true ? Color.green : Color.secondary)
                }
                .badge(unfinished)
                .tag(ListFilter.queue(queue.id))
                .contextMenu {
                    Button(queue.isRunning == true ? String(localized: "Stop Queue") : String(localized: "Start Queue")) { app.toggleQueue(queue.id) }
                    Button("Edit Queue…") { app.queueEditor = QueueEditRequest(queueID: queue.id) }
                    if queue.id != DownloadQueue.mainID {
                        Divider()
                        Button("Delete Queue…") { app.deleteQueue(queue.id) }
                    }
                }
            }
            Button { app.newQueue() } label: { Label("New Queue…", systemImage: "plus") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
        }
    }

    private func scheduleText(_ queue: DownloadQueue) -> String {
        guard let next = queue.schedule?.nextStart(after: Date()) else { return String(localized: "Scheduled") }
        return String(localized: "Starts \(next.formatted(date: .abbreviated, time: .shortened))")
    }
}

/// Picks a queue; says what happens to downloads there. "New Queue…" makes one on the spot.
/// With `startQueue`, a switch offers to start the chosen queue at once (for Download Later).
struct QueuePicker: View {
    @Environment(AppState.self) private var app
    @Binding var queueID: String
    var startQueue: Binding<Bool>? = nil
    static let newTag = "\u{1}new-queue"

    var body: some View {
        Picker("Queue", selection: Binding(get: { queueID }, set: { picked in
            if picked == Self.newTag {
                // After the menu closes, so the question isn't asked from inside it.
                DispatchQueue.main.async { if let id = app.askForNewQueue() { queueID = id } }
            } else {
                queueID = picked
            }
        })) {
            ForEach(app.center.queues) { queue in
                Text(queue.isRunning == true ? String(localized: "\(queue.name) (running)") : queue.name).tag(queue.id)
            }
            Divider()
            Text("New Queue…").tag(Self.newTag)
        }
        .help("Download Later leaves it in this queue until the queue starts (by hand or on its schedule).")
        if let startQueue, queueID != DownloadQueue.mainID, let queue = app.center.queue(queueID), queue.isRunning != true {
            Toggle("Start “\(queue.name)” now when choosing Download Later", isOn: startQueue)
        }
    }
}

extension AppState {
    /// Asks for a name and makes a queue (one at a time, no schedule). Nil when cancelled.
    func askForNewQueue() -> String? {
        let alert = NSAlert()
        alert.messageText = String(localized: "New Queue")
        alert.informativeText = String(localized: "Downloads in it wait until it starts. Its schedule and other settings are in the sidebar's Edit Queue….")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = String(localized: "Queue \(center.queues.count)")
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Create"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return center.addQueue(name: name.isEmpty ? String(localized: "Queue \(center.queues.count)") : name)
    }

    /// Puts a folder first in the recent list (up to 10, ones that still exist).
    func noteFolder(_ url: URL?) {
        guard let url else { return }
        let path = url.standardizedFileURL.path
        recentFolders = [url.standardizedFileURL] + recentFolders.filter { $0.standardizedFileURL.path != path }.prefix(9)
    }

    func noteAddress(_ text: String) {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        recentAddresses = [s] + recentAddresses.filter { $0 != s }.prefix(19)
    }
}

/// A small menu next to a folder's Choose… button: the folders used lately.
struct RecentFoldersMenu: View {
    @Environment(AppState.self) private var app
    let pick: (URL) -> Void

    var body: some View {
        let folders = app.recentFolders.filter { FileManager.default.fileExists(atPath: $0.path) }
        Menu {
            ForEach(folders, id: \.self) { folder in
                Button((folder.path as NSString).abbreviatingWithTildeInPath) { pick(folder) }
            }
            if folders.isEmpty { Text("No recent folders") }
            if !app.recentFolders.isEmpty {
                Divider()
                Button("Clear Menu") { app.recentFolders = [] }
            }
        } label: {
            Image(systemName: "clock.arrow.circlepath")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Folders used lately")
    }
}

/// A queue's settings: name, how many at once, retries, schedule, when done, and the order of its downloads.
struct QueueSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let request: QueueEditRequest

    @Local private var tab = 0
    @Local private var selection: Set<UUID> = []
    @Local private var wakeStatus: WakeScheduler.Status?
    @Local private var wakeProblem: String?

    private var queue: DownloadQueue? { app.center.queue(request.queueID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let queue {
                HStack {
                    Text(queue.name).font(.title3.bold())
                    Spacer()
                    Button(queue.isRunning == true ? String(localized: "Stop Queue") : String(localized: "Start Queue")) { app.toggleQueue(queue.id) }
                }
                Picker("", selection: $tab) {
                    Text("Settings").tag(0)
                    Text("Schedule").tag(1)
                    Text("Downloads (\(app.center.items(inQueue: queue.id).count))").tag(2)
                }
                .pickerStyle(.segmented).labelsHidden()
                Group {
                    switch tab {
                    case 0: settings(queue)
                    case 1: schedule(queue)
                    default: files(queue)
                    }
                }
                .frame(minHeight: 340, alignment: .top)
            }
            HStack {
                HelpLink { app.showHelp(.queues) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear { tab = request.tab }
    }

    private func binding<T>(_ get: @escaping (DownloadQueue) -> T, _ set: @escaping (inout DownloadQueue, T) -> Void) -> Binding<T> {
        Binding(get: { get(queue ?? .main) }, set: { value in app.center.updateQueue(request.queueID) { set(&$0, value) } })
    }

    private func settings(_ queue: DownloadQueue) -> some View {
        Form {
            TextField("Name", text: binding({ $0.name }, { $0.name = $1.isEmpty ? $0.name : $1 }))
                .disabled(queue.id == DownloadQueue.mainID)
            Stepper("Downloads at the same time: \(queue.maxSimultaneous)",
                    value: binding({ $0.maxSimultaneous }, { $0.maxSimultaneous = $1 }), in: 1...10)
            // Like the original's "Number of retries for each file if downloading failed": off means without end.
            Toggle("Limit the retries for each failed download", isOn: binding({ $0.retries != nil }, { $0.retries = $1 ? 3 : nil }))
            if let retries = queue.retries {
                Stepper("Try a failed download again: \(retries) times",
                        value: binding({ $0.retries ?? 0 }, { $0.retries = $1 }), in: 0...99)
            }
            Text("Without a limit, a failed download goes to the end of the queue and is tried again every \(Int(app.center.queueRetryDelay)) seconds until it downloads. With a limit, the queue can finish and do what's set for when it's done.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("When the queue is done", selection: binding({ $0.whenDone ?? .nothing }, { $0.whenDone = $1 == .nothing ? nil : $1 })) {
                Text("Do nothing").tag(CompletionAction.nothing)
                Text("Put the Mac to sleep").tag(CompletionAction.sleep)
                Text("Shut down the Mac").tag(CompletionAction.shutDown)
                Text("Quit \(AppInfo.name)").tag(CompletionAction.quitApp)
            }
            Text("Starting the queue runs every unfinished download in it, in the order on the Downloads tab. Downloads you start yourself run at once and count toward the limit.")
                .font(.caption).foregroundStyle(.secondary)
            Section("Synchronization") {
                Toggle("Keep finished files up to date", isOn: binding({ $0.synchronizes == true }, { $0.synchronizes = $1 ? true : nil }))
                Text("When the queue starts, it also asks the server whether each finished file in it has changed, and downloads newer versions again. The old version goes to the Trash. Give it a daily schedule to check every day.")
                    .font(.caption).foregroundStyle(.secondary)
                if queue.synchronizes == true {
                    Text(app.center.syncing.contains(queue.id) ? String(localized: "Checking now…")
                         : queue.lastSync.map { String(localized: "Last checked \($0.formatted(date: .abbreviated, time: .shortened)).") } ?? String(localized: "Not checked yet."))
                        .font(.caption)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func schedule(_ queue: DownloadQueue) -> some View {
        let s = queue.schedule ?? QueueSchedule()
        func setSchedule(_ change: @escaping (inout QueueSchedule) -> Void) {
            app.center.updateQueue(queue.id) { q in
                var schedule = q.schedule ?? QueueSchedule()
                change(&schedule)
                q.schedule = (schedule.startAt == nil && schedule.stopAt == nil && !schedule.startOnLaunch) ? nil : schedule
            }
        }
        let symbols = Calendar.current.veryShortWeekdaySymbols
        let firstDay = Calendar.current.firstWeekday
        let ordered = (0..<7).map { (firstDay - 1 + $0) % 7 + 1 }
        return Form {
            Toggle("Start when \(AppInfo.name) opens", isOn: Binding(get: { s.startOnLaunch }, set: { v in setSchedule { $0.startOnLaunch = v } }))
            Toggle("Start at a set time", isOn: Binding(get: { s.startAt != nil },
                                                       set: { v in setSchedule { $0.startAt = v ? TimeOfDay(hour: 2, minute: 0) : nil
                                                           if v, $0.days.isEmpty, $0.onceOn == nil { $0.days = Set(1...7) } } }))
            if let start = s.startAt {
                DatePicker("Time", selection: timeBinding(start) { t in setSchedule { $0.startAt = t } }, displayedComponents: .hourAndMinute)
                Picker("", selection: Binding(get: { s.days.isEmpty ? 1 : 0 }, set: { v in setSchedule {
                    if v == 1 { $0.days = []; $0.onceOn = $0.onceOn ?? Date() } else { $0.days = Set(1...7) } } })) {
                    Text("On these days").tag(0)
                    Text("Once").tag(1)
                }
                .pickerStyle(.radioGroup).labelsHidden()
                if s.days.isEmpty {
                    DatePicker("Date", selection: Binding(get: { s.onceOn ?? Date() }, set: { d in setSchedule { $0.onceOn = d } }),
                               displayedComponents: .date)
                } else {
                    HStack(spacing: 6) {
                        ForEach(ordered, id: \.self) { day in
                            Toggle(symbols[day - 1], isOn: Binding(get: { s.days.contains(day) }, set: { on in setSchedule {
                                if on { $0.days.insert(day) } else if $0.days.count > 1 { $0.days.remove(day) } } }))
                                .toggleStyle(.button)
                        }
                    }
                }
                Toggle("Start again every", isOn: Binding(get: { s.repeatMinutes != nil },
                                                          set: { v in setSchedule { $0.repeatMinutes = v ? 60 : nil } }))
                    .help("Until the stop time (or for a day). Useful for a queue that keeps finished files up to date.")
                if let every = s.repeatMinutes {
                    HStack {
                        Stepper("\(every / 60) h", value: Binding(get: { every / 60 }, set: { h in setSchedule {
                            $0.repeatMinutes = min(QueueSchedule.repeatRange.upperBound, max(QueueSchedule.repeatRange.lowerBound, h * 60 + every % 60)) } }),
                                in: 0...24)
                        Stepper("\(every % 60) min", value: Binding(get: { every % 60 }, set: { m in setSchedule {
                            $0.repeatMinutes = min(QueueSchedule.repeatRange.upperBound, max(QueueSchedule.repeatRange.lowerBound, (every / 60) * 60 + m)) } }),
                                in: 0...55, step: 5)
                    }
                    Text(s.stopAt == nil ? String(localized: "Until the same time the next day. Set a stop time to end sooner.")
                         : String(localized: "Until the stop time. A queue still running when a repeat comes round carries on."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let next = s.nextStart(after: Date()) {
                    Text("Next start: \(next.formatted(date: .complete, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                }
            }
            if s.startAt != nil {
                Toggle("Wake the Mac for it", isOn: Binding(get: { s.wakeMac == true },
                                                          set: { v in setSchedule { $0.wakeMac = v ? true : nil }; refreshWake() }))
                    .help("The Mac wakes from sleep \(Int(WakePlan.lead / 60)) minutes before each start. It can't start a Mac that is shut down.")
            }
            wakeRow()
            Toggle("Stop at a set time", isOn: Binding(get: { s.stopAt != nil },
                                                      set: { v in setSchedule { $0.stopAt = v ? TimeOfDay(hour: 7, minute: 0) : nil } }))
            if let stop = s.stopAt {
                DatePicker("Stop time", selection: timeBinding(stop) { t in setSchedule { $0.stopAt = t } }, displayedComponents: .hourAndMinute)
            }
            Text("\(AppInfo.name) has to be open (it can be just in the menu bar). If the Mac was asleep at the start time and wasn't woken for it, the queue starts when it wakes, unless the stop time has passed too.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { refreshWake() }
    }

    /// Whether the Mac's wake times match the queues that want it woken (for every queue: macOS keeps one list).
    @ViewBuilder private func wakeRow() -> some View {
        switch wakeStatus {
        case .covered(let until)?:
            Text("Set: the Mac wakes for scheduled starts until \(until.formatted(date: .abbreviated, time: .omitted)). You'll be reminded to renew them.")
                .font(.caption).foregroundStyle(.secondary)
        case .needsUpdate?:
            HStack {
                Label("The Mac's wake times need setting. macOS asks for an administrator's password.",
                      systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                Spacer()
                Button("Set Wake Times…", action: applyWake)
            }
        case .leftover?:
            HStack {
                Text("Wake times from an earlier schedule are still set.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Remove Them…", action: applyWake)
            }
        case .off?, nil:
            EmptyView()
        }
        if let wakeProblem {
            Text(wakeProblem).font(.caption).foregroundStyle(.red)
        }
    }

    private func refreshWake() { wakeStatus = WakeScheduler.status(app.center) }

    private func applyWake() {
        do {
            try WakeScheduler.update(app.center)
            wakeProblem = nil
        } catch CocoaError.userCancelled {
            wakeProblem = nil
        } catch {
            wakeProblem = error.localizedDescription
        }
        refreshWake()
    }

    private func timeBinding(_ time: TimeOfDay, _ set: @escaping (TimeOfDay) -> Void) -> Binding<Date> {
        Binding(get: {
            Calendar.current.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: Date()) ?? Date()
        }, set: { date in
            let c = Calendar.current.dateComponents([.hour, .minute], from: date)
            set(TimeOfDay(hour: c.hour ?? 0, minute: c.minute ?? 0))
        })
    }

    private func files(_ queue: DownloadQueue) -> some View {
        let items = app.center.items(inQueue: queue.id)
        return VStack(alignment: .leading, spacing: 8) {
            List(selection: $selection) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    HStack {
                        Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary).frame(width: 28, alignment: .trailing)
                        Text(item.displayName).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        StatusText(item: item).font(.caption)
                    }
                    .tag(item.id)
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            HStack {
                Button { app.center.moveInQueue(selection, by: -1) } label: { Label("Move Up", systemImage: "arrow.up") }
                Button { app.center.moveInQueue(selection, by: 1) } label: { Label("Move Down", systemImage: "arrow.down") }
                Spacer()
                Menu("Move to Queue") {
                    ForEach(app.center.queues.filter { $0.id != queue.id }) { other in
                        Button(other.name) { app.center.moveToQueue(selection, queueID: other.id); selection = [] }
                    }
                    Divider()
                    Button("No Queue") { app.center.moveToQueue(selection, queueID: DownloadQueue.noneID); selection = [] }
                        .help("Out of every queue: it starts only when you resume it")
                }
                .fixedSize()
            }
            .disabled(selection.isEmpty)
        }
        .frame(height: 340)
    }
}

