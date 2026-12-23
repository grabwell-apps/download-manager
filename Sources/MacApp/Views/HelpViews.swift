import DownloadEngine
import SwiftUI

/// The app's own help: Help › <name> Help (⌘?), and the Help buttons in the queue, grabber and Download Complete windows.
enum HelpTopic: String, CaseIterable, Identifiable {
    case start, list, windows, queues, browser, video, grabber, connections, more, keys

    var id: String { rawValue }

    var title: String {
        switch self {
        case .start: return String(localized: "Getting Started")
        case .list: return String(localized: "The Download List")
        case .windows: return String(localized: "Start, Progress and Complete Windows")
        case .queues: return String(localized: "Queues and the Scheduler")
        case .browser: return String(localized: "Browsers")
        case .video: return String(localized: "Video and Streams")
        case .grabber: return String(localized: "Site Grabber")
        case .connections: return String(localized: "Connections, Logins and Proxies")
        case .more: return String(localized: "Command Line, Shortcuts and Services")
        case .keys: return String(localized: "Keyboard Shortcuts")
        }
    }

    var symbol: String {
        switch self {
        case .start: return "star"
        case .list: return "list.bullet"
        case .windows: return "macwindow.on.rectangle"
        case .queues: return "calendar.badge.clock"
        case .browser: return "globe"
        case .video: return "film"
        case .grabber: return "square.stack.3d.down.right"
        case .connections: return "network"
        case .more: return "terminal"
        case .keys: return "keyboard"
        }
    }

    /// Sections: a heading and its paragraphs (Markdown).
    var sections: [(String, [String])] {
        let name = AppInfo.name
        switch self {
        case .start:
            return [
                (String(localized: "Adding a download"), [
                    String(localized: "Choose **File › Add Download…** (⌘N), paste a link with ⇧⌘V, or drop a link, a .webloc or a .url file on the window, the Dock icon or the drop target."),
                    String(localized: "A link from the browser, the clipboard or a drop opens the **start window**: check the name, folder, category and description, then choose **Start Download**, **Download Later** (it waits in a queue) or **Cancel**."),
                    String(localized: "In the Add sheet a pattern with one `*` adds a numbered series, for example `https://example.com/part*.zip` from 1 to 20."),
                ]),
                (String(localized: "Where files go"), [
                    String(localized: "Each category (Archives, Documents, Music, Programs, Video, Images, Other) has a folder. A file goes to its category's folder unless you choose another. Change categories and folders in **Settings › Categories**."),
                    String(localized: "Recent folders are a click away next to every folder field."),
                ]),
                (String(localized: "Keep downloading with the window closed"), [
                    String(localized: "\(name) keeps working from the menu bar when its window is closed. The menu-bar item shows the total speed and opens the windows."),
                ]),
            ]
        case .list:
            return [
                (String(localized: "The sidebar"), [
                    String(localized: "**Downloads** shows all, running, unfinished or finished downloads; **Categories** shows each category; **Queues** shows each queue (start, stop or edit it with a right-click); **Site Grabber** lists saved projects."),
                    String(localized: "Right-click a category to add, edit or delete categories."),
                ]),
                (String(localized: "Working with downloads"), [
                    String(localized: "Resume (⌘R) and Pause (⌘.) act on the selection; ⇧⌘R and ⇧⌘. act on everything. Resuming opens each download's window, as set in **Settings › Downloads › Each download's own window**."),
                    String(localized: "Right-click a download for Open, Open With, Show in Finder, Copy Address, Move to Queue, Properties (⌘I), Download Again from the Start, Refresh Download Address (for a link that expired) and Remove."),
                    String(localized: "Removing asks first (finished files can go to the Trash), unless you turned the question off. **Remove Finished from List** takes finished downloads off the list; the files stay."),
                    String(localized: "Double-clicking a download opens it when finished and resumes it otherwise (changeable in Settings › Downloads)."),
                ]),
                (String(localized: "Finding a download"), [
                    String(localized: "Type in the **Find** field in the toolbar. **Edit › Find Options** chooses the fields it looks in (name, description, site, address, referring page), whether case matters and whether the whole text must match."),
                ]),
                (String(localized: "Columns, import and export"), [
                    String(localized: "Right-click the column headers to show more columns; **View › Reset List Columns** puts them back."),
                    String(localized: "**File › Export** saves the list (or just its addresses) for a queue, the selection or everything; **File › Import** reads such a list, or a text file of addresses."),
                ]),
            ]
        case .windows:
            return [
                (String(localized: "The start window"), [
                    String(localized: "It can start downloading while you decide, into a temporary folder; nothing is announced until you say Start, and Cancel deletes what arrived."),
                    String(localized: "If the link was downloaded before, you're asked whether to download it again as a numbered copy, replace the earlier file, or show the earlier download."),
                    String(localized: "**Show Contents…** lists a .zip's files before you download it."),
                ]),
                (String(localized: "A download's window"), [
                    String(localized: "Status, size, speed, time left, where it is being saved, whether it can resume, and each connection. It has its own speed limit and **When Done** (open the file, show it in Finder, or sleep, shut down or quit after a 30-second countdown)."),
                    String(localized: "Windows open normally, minimized or not at all (Settings › Downloads). **Show Download Window** in a download's right-click menu brings one back."),
                ]),
                (String(localized: "Download Complete"), [
                    String(localized: "Shows the size, the address and where the file was saved. **Open**, **Open With**, **Show in Finder**, or drag the file's icon somewhere else. Turn it off with \"Don't show this again\" or in Settings › Downloads."),
                ]),
            ]
        case .queues:
            return [
                (String(localized: "What a queue is"), [
                    String(localized: "Every download belongs to a queue; the **Main** queue is the default. A queue runs a number of downloads at a time and starts the next when one finishes."),
                    String(localized: "**Download Later** puts a download in a queue without starting it. Choose **New Queue…** in any queue menu to make one on the spot. Move downloads between queues with right-click › Move to Queue; **No Queue** keeps a download out of every queue, so it starts only when you resume it."),
                ]),
                (String(localized: "Scheduling"), [
                    String(localized: "Right-click a queue › **Edit Queue…**, or **Downloads › Queue Settings** (also in the toolbar): start at a time on chosen days, start again every so often, stop at a time, retry failed downloads, and what to do when the queue is done."),
                    String(localized: "\(name) has to be open for a schedule to run (it can be just in the menu bar). **Wake the Mac for it** wakes a sleeping Mac at the start time."),
                ]),
                (String(localized: "Limits and synchronization"), [
                    String(localized: "A queue can have its own speed limit, and an allowance (so many MB every so many hours)."),
                    String(localized: "A synchronization queue checks its finished files on the server and downloads those that changed."),
                ]),
            ]
        case .browser:
            return [
                (String(localized: "Connecting a browser"), [
                    String(localized: "**Settings › Browsers** lists the browsers on this Mac. **Connect** lets the browser's extension talk to \(name). For a browser that isn't listed (another Chromium browser), use **Add Browser…** and choose its folder in Application Support."),
                    String(localized: "Chromium browsers: open the Extensions page, turn on Developer mode, choose Load Unpacked and pick the extension folder shown in Settings. Firefox: about:debugging › Load Temporary Add-on."),
                ]),
                (String(localized: "What the extension does"), [
                    String(localized: "It takes over downloads of the file types in its list, adds **Download Link**, **Download Media**, **Download Selected Links…** and **Download All Links…** to the right-click menu, and puts a download button over video and audio players."),
                    String(localized: "⌥-click a link to send it to \(name); ⌥⇧-click leaves it to the browser. Selecting text with links shows a \"Download N links\" button."),
                    String(localized: "Download All Links lists the page's links; **Include the page's images** adds its pictures too."),
                ]),
                (String(localized: "Sites left to the browser"), [
                    String(localized: "Add sites or address patterns (with `*`) to leave their downloads in the browser. After you cancel a site's downloads twice, \(name) offers to add it."),
                    String(localized: "When a site sends a web page instead of the file, \(name) offers to let the browser download it."),
                ]),
            ]
        case .video:
            return [
                (String(localized: "Downloading a video"), [
                    String(localized: "Click the button over a player, or right-click › **Download Video on This Page…**. Choose a quality, or audio only. HLS and DASH streams are downloaded in pieces and joined; many sites go through yt-dlp, which ships with \(name) and is kept up to date in **Settings › Video**."),
                    String(localized: "A playlist becomes one entry in the list; double-click it to see every video."),
                    String(localized: "The player button's menu also offers the video's cover image, when it has one."),
                    String(localized: "A download that needs your sign-in on the site keeps its cookies in the Keychain until it finishes, so it can resume after \(name) restarts (**Settings › Browsers**)."),
                    String(localized: "Protected (DRM) videos and live streams aren't downloaded."),
                ]),
            ]
        case .grabber:
            return [
                (String(localized: "Exploring a site"), [
                    String(localized: "**File › New Site Grabber Project…** (⇧⌘G). Four steps: the start page (and a login if the site needs one), where to save, where to look (how many levels of links, here and on other sites), and which files (by type, size or address)."),
                    String(localized: "Pages are read, not run. robots.txt is respected, and pages that would sign you out are never opened."),
                    String(localized: "From the browser: right-click a page › **Explore This Site with \(name)'s Site Grabber…**, or the extension's **Explore this site…** button. With \"Send the site's cookies with each link\" on in the extension, the grabber uses your sign-in from the browser, for that site only and only until \(name) quits."),
                ]),
                (String(localized: "Results"), [
                    String(localized: "Files, Folders, Thumbnails, Pages and a Site Map show what was found; matching files are checked. **Download Checked** adds them as one entry in the list; **Add to List** adds them to a queue. **Stop Downloads** in the grabber window stops the files it is downloading."),
                    String(localized: "A file's **Properties** change the name it's saved under."),
                ]),
                (String(localized: "Projects and schedules"), [
                    String(localized: "Save a project to find it in the sidebar. **Schedule…** runs it once, daily on chosen days, or repeatedly, with an optional stop time; **Update** fetches only new and changed files. \(name) has to be open for a schedule to run."),
                ]),
            ]
        case .connections:
            return [
                (String(localized: "Connections"), [
                    String(localized: "**Settings › Connections** sets how many connections each download uses, and limits for particular sites."),
                ]),
                (String(localized: "Logins"), [
                    String(localized: "Site logins are kept in the Keychain and answered when a server asks (Basic, Digest or NTLM). Add a login in the Add sheet or in Settings."),
                ]),
                (String(localized: "Proxies"), [
                    String(localized: "Use the Mac's proxy settings, none, or your own: an HTTP proxy (with its own HTTPS server), SOCKS 4a or 5 (with a user name and password if it needs one), a PAC file, and an FTP proxy. Addresses in the exceptions list connect directly."),
                    String(localized: "A download taken over from a browser that can't connect tries once more through that browser's proxy."),
                ]),
            ]
        case .more:
            return [
                (String(localized: "Command line"), [
                    String(localized: "**Settings › General › Command Line** adds the `\(Branding.commandName)` command to your PATH. `\(Branding.commandName) <address>` opens the start window; `--now`, `--later`, `--folder`, `--name`, `--queue`, `--start-queue`, `--list` and more: run `\(Branding.commandName) --help`."),
                ]),
                (String(localized: "Shortcuts, Services and links"), [
                    String(localized: "Shortcuts has actions to download a file, start a queue, and pause or resume everything. **Services › Download with \(name)** works on selected text or links. Links that start with `\(Branding.urlScheme)://download?url=` open the start window."),
                ]),
                (String(localized: "Removing \(name)"), [
                    String(localized: "Quit \(name) and drag it to the Trash. That leaves the download list, settings and saved logins on the Mac. To delete those too, choose **Settings › General › Remove All App Data…** first: it also deletes unfinished downloads' parts, the browser helper registrations, the command-line link and the wake times, then quits. Finished files stay. Remove the extension from each browser yourself."),
                ]),
            ]
        case .keys:
            return [
                (String(localized: "Keyboard shortcuts"), [
                    String(localized: "⌘N Add Download · ⇧⌘V Add from the Clipboard · ⇧⌘G New Site Grabber Project"),
                    String(localized: "⌘R Resume · ⌘. Pause · ⇧⌘R Resume All · ⇧⌘. Pause All"),
                    String(localized: "⌘I Properties · ⌥⌘F Show in Finder · ⌫ Remove · ⌘F Find"),
                    String(localized: "⌘? This help"),
                ]),
            ]
        }
    }

    var text: String { ([title] + sections.flatMap { [$0.0] + $0.1 }).joined(separator: "\n") }
}

struct HelpWindow: View {
    @Environment(AppState.self) private var app
    @Local private var search = ""

    var body: some View {
        @Bindable var app = app
        let topics = HelpTopic.allCases.filter { search.isEmpty || $0.text.localizedCaseInsensitiveContains(search) }
        NavigationSplitView {
            List(topics, selection: Binding(get: { app.helpTopic }, set: { if let t = $0 { app.helpTopic = t } })) { topic in
                Label(topic.title, systemImage: topic.symbol).tag(topic)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(app.helpTopic.title).font(.largeTitle.bold())
                    ForEach(app.helpTopic.sections, id: \.0) { heading, paragraphs in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(heading).font(.title3.bold())
                            ForEach(paragraphs, id: \.self) { Text(.init($0)).fixedSize(horizontal: false, vertical: true) }
                        }
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: 640, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .searchable(text: $search, placement: .sidebar, prompt: "Search Help")
        .navigationTitle("\(AppInfo.name) Help")
        .frame(minWidth: 620, minHeight: 360)
    }
}

extension AppState {
    func showHelp(_ topic: HelpTopic = .start) {
        helpTopic = topic
        open(.help)
    }
}
