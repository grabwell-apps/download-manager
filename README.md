# Download manager for macOS (working name: Grabwell)

The product name is not in the code. It lives in [branding.env](branding.env) along with the bundle id, the
browser helper's name and the Firefox add-on id. To rename: edit that file and run `./scripts/build-app.sh`. Folders,
targets and types use neutral names (`DownloadEngine`, `BrowserBridge`, `MacApp`, `NativeHost`), unfinished files end
in `.partial`, and the Chrome extension ID comes from a key, not the name, so a rename keeps it. A renamed build
starts with an empty download list and settings (they are stored under the name/bundle id); afterwards press
Settings › Browsers › Connect again so the browsers use the new helper name.

A native macOS download manager: parallel connections per file, pause and resume, queues, categories, a speed
limit and a menu-bar item. It offers the kind of experience a Windows download manager gives, with its own design
and code. Requires macOS 14 or later.

## Install

Download the `.dmg` (and the extension for your browser) from this repository's Releases, drag the app to
Applications, and follow `INSTALL.txt`. The app is free and isn't signed with an Apple Developer ID, so the first
time macOS refuses to open it: System Settings › Privacy & Security › "Open Anyway" (or
`xattr -dr com.apple.quarantine /Applications/Grabwell.app` in Terminal). Then Settings › Browsers › Connect.

## Build and run

```sh
./scripts/build-app.sh          # builds build/<APP_NAME>.app: app, browser helper, both extensions, icon
open build/Grabwell.app
./scripts/test.sh               # Swift tests (engine tests use a local HTTP server on 127.0.0.1) + extension tests
```

Only the Command Line Tools are needed (`@Local` in `Sources/MacApp/App/Local.swift` stands in for `@State`).

## How downloading works (our design)

- The first request asks for `bytes=0-`. A `206` with a total size means the server can do ranges; a `200` means
  one sequential stream.
- With ranges, more connections are added (default 8, Settings → Connections). Each new connection takes the
  back half of the range with the most bytes left (`SegmentPlanner`), so fast connections keep relieving slow ones.
  Ranges under 512 KB aren't split.
- Bytes go straight to their offsets in one preallocated `name.partial` file next to the destination. When every
  range is complete it is renamed: no join step.
- Settings › Downloads › "Keep unfinished downloads in a separate folder" (off by default) puts that file, and a
  video's hidden parts folder, in a folder of their own instead (default: `Unfinished Downloads` in the app's
  Application Support folder; any folder can be chosen). There the name carries the download's short id
  (`name.1a2b3c4d.partial`), since downloads bound for different folders meet in it. When it finishes, the file
  moves into place (across disks too). A download picks the folder when it starts from nothing
  (`DownloadItem.unfinishedFolder`, saved with it), so turning the setting on or off never strands data already
  on disk. Clean Up Leftover Parts and Remove All App Data look there too.
- Resuming sends `If-Range` with the ETag (or Last-Modified). If the server answers `200`, the file changed, and
  the download starts again instead of mixing two versions.
- A server that turns extra connections away (e.g. `503`) makes that download use fewer connections; it doesn't fail.
- Connection errors retry with back-off (1, 2, 4, 8, 16 s); after 5 failures in a row without data the download fails.
- Finished files get the quarantine flag and "where from" metadata, like Safari downloads.
- Two downloads with the same name never share a file (`NameRegistry`): the second becomes `name (2).ext`.
  The name it wanted is kept (`requestedName`), so the start window can offer to replace the older file instead.
- Speed limits (overall, and per download) are token buckets. Under a limit each request asks for about one
  second's worth of bytes, and a new request waits until the budget is back in credit, so the rate holds steady
  instead of bursting (the system reads ahead while a connection is paused).
- Each connection reports what it is doing (`ConnectionInfo`: number, start byte, received, state) for the
  download's own window.
- A running download can be renamed or moved (`DownloadCenter.relocate`): it pauses, the partial file moves
  (or, in the folder of unfinished downloads, is only renamed), and it resumes from the same bytes.
- If a file with the download's name appears in the folder while it downloads, the finished file gets a numbered
  name instead of failing to move into place.

## Languages

The app speaks English plus 37 languages (Belgian Dutch uses Dutch): ar, bg, bs, cs, da, de, el, es,
et, fa, fi, fr, he, hi, hu, id, it, ja, ka, ko, mn, ms, nb, nl, pl, pt-BR, pt-PT, ro, ru, sk, sr, sv, th, tr, vi,
zh-Hans, zh-Hant. macOS picks the language; System Settings › General › Language & Region › Applications sets one for
the app alone. Keys are the English text (`Text("…")`, `String(localized: "…")`); counts use plural rules.

- `Localization/<lang>.lproj/`: `Localizable.strings`, `Localizable.stringsdict` (plurals), `InfoPlist.strings`,
  `ServicesMenu.strings` (`{APP_NAME}` is filled in by build-app.sh, which copies them and lists the languages in
  Info.plist). `Localization/plurals.tsv` holds the English plural forms.
- After changing text: build with `-Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc
  <dir>`, then `scripts/localization.py extract <dir>` (English keys), `missing <lang>` (what to translate),
  `import <lang> <json>` and `check` (missing keys, placeholders that don't match, plurals).
- The command-line tool speaks the same languages: it runs from `Contents/Helpers`, outside the app's resources, so
  it reads the app's translations (`Branding.textBundle`). Its option names and syntax stay English.
- Browser extensions: `Extensions/_locales/<lang>/messages.json` (WebExtension codes: pt_BR, zh_CN, zh_TW; Norwegian
  `nb` is also copied as `no` for Chrome), shown in the browser's language. `{APP_NAME}` is filled in by
  build-extensions.py, which also puts branding.env's EXTENSION_DESCRIPTION into English. Text goes through `t(id)` in
  `shared/i18n.js` and `data-i18n` attributes. `scripts/localization.py extension-missing <lang>` and
  `extension-check` work like `missing` and `check`.

## Layout

| Path | What it holds |
|---|---|
| `branding.env` | Product name and identifiers: the only place they are written |
| `Sources/DownloadEngine/Branding.swift` | Reads them back from Info.plist at run time (neutral fallbacks outside the bundle) |
| `Sources/DownloadEngine/Model.swift` | Download, segment, server info, queue |
| `Sources/DownloadEngine/Planning.swift` | Segment planner, response-header parsing, file naming, categories, batch patterns |
| `Sources/DownloadEngine/DownloadTask.swift` | One download's connections (URLSession), speed limiter, name registry, file marks |
| `Sources/DownloadEngine/DownloadCenter.swift` | The list, queues, persistence (`~/Library/Application Support/<name>/downloads.json`) |
| `Sources/DownloadEngine/Media/` | Video: HLS and DASH readers, yt-dlp output, quality choices, segment fetcher (AES-128), merging, `MediaTask`, the tools manager |
| `Sources/BrowserBridge` | Native-messaging framing, browser request format and validation, spool folder, host manifests |
| `Sources/NativeHost` | The helper browsers start (`Contents/MacOS/browser-host`) |
| `Sources/CommandTool` | The command-line tool (`Contents/Helpers/<COMMAND_NAME>`); its options are parsed in `BrowserBridge/CommandLineOptions.swift` |
| `Sources/MacApp/App/Intents.swift`, `ExternalLinks.swift` | Shortcuts actions; the link scheme, Dock drops and the Services menu item |
| `Sources/DownloadEngine/WakePlan.swift`, `Sources/MacApp/App/WakeScheduler.swift` | Wake times before scheduled starts (`pmset`), keeping the Mac awake |
| `Sources/DownloadEngine/Grabber/` | Site grabber: reading pages for links (`HTMLLinks`), rules and masks, robots.txt, the explorer, saving (mirrored folders, link conversion), projects, templates and schedules |
| `Sources/MacApp/App/GrabberSupport.swift`, `Views/GrabberViews.swift` | The grabber's window (four steps, then the results), the sidebar's projects, the schedule sheet |
| `Sources/MacApp/App/CommandInstaller.swift` | Links the tool into /opt/homebrew/bin or /usr/local/bin (admin password only if needed) |
| `Sources/DownloadEngine/LinkProbe.swift` | Asks a link for its name, size and resumability (one byte) for the start window |
| `Sources/MacApp` | SwiftUI app: main window, add sheet, link picker, details, settings (incl. Browsers), menu bar |
| `Sources/MacApp/App/DownloadFlow.swift` | What happens when a link arrives or a download finishes: start window, duplicates, When Done |
| `Sources/MacApp/Views/DownloadWindows.swift` | Start window, each download's window, Download Complete, the When Done countdown, Settings › Downloads |
| `Extensions/shared` | Extension code shared by Chromium browsers and Firefox |
| `Extensions/manifest.*.json` | Manifest templates; `{{APP_NAME}}` etc. are filled from branding.env |
| `scripts/build-extensions.py` | Builds `build/extensions/{chromium,firefox}` (called by build-app.sh) |
| `Packaging/extension-key.pub` | Fixes the Chromium extension ID (a public key, kept in git). The private `extension-key.pem` is only for packing a .crx and stays out of git |
| `Tests/DownloadEngineTests` | Engine tests against `TestServer`, plus framing, validation, spool, manifests, cookies-not-saved |
| `Extensions/tests` | Extension logic against a stubbed browser API (`node --test Extensions/tests/*.test.js`) |

## Features so far

- Sidebar: All, Downloading, Unfinished, Finished, and categories (Archives, Documents, Music, Programs, Video,
  Images, Other) with counts. Categories are matched by file type or by site (a site match wins) and can be
  added, renamed, removed and reordered in Settings › Categories, each with its own folder (or the last one chosen).
- Check for Updates… in the app menu, and every 14 days if allowed: reads `UPDATE_FEED_URL` from branding.env
  (our small JSON, or a GitHub releases address) and offers to download the new version. Empty means no checks.
- **Help** (⌘?): a Help window with topics and search; the Help menu lists the topics, and the queue editor, grabber
  and Download Complete windows have Help buttons.
- Sortable list: name, size, progress, status, speed, time left, date added. Double-click opens a finished file or
  resumes an unfinished one. Context menu: Open, Show in Finder, Copy Address, Resume, Pause, Download Again,
  Remove, Remove and Move File to Trash.
- Add sheet (⌘N, or ⇧⌘V from the clipboard): one link, or a series from a pattern with one `*` (numbers with
  padding, or letters; up to 1,000). Optional file name, category, folder, note, login, start now or later.
  Earlier addresses and recent folders are a click away; every queue picker can make a new queue on the spot, and
  Download Later can start the chosen queue at once.
- Drop links on the window to download them.
- **Link list** for "Download All Links" from the browser (optionally with the page's images): filter, tick, see each link's size and type as they're
  looked up; save each by category, all into one category or one folder; rename by a `*` pattern; edit one link's
  name, description and folder; use link text as descriptions; pick the queue.
- **Start window** for each link from a browser, the clipboard or a drop: name, folder, category, description,
  size and whether it can resume; Start Download, Download Later, Cancel. It starts downloading while you
  decide, into a temporary folder and out of the list: nothing is announced until you say Start (then the file
  moves into place and you see Download Complete, or the progress window), and Cancel deletes what arrived.
  "Download while I decide" in the window switches that off or on for this link (off pauses it and keeps what
  arrived). On a connection macOS marks as costly (a phone's hotspot, or a network in Low Data Mode, via
  `NWPathMonitor`'s isExpensive/isConstrained) links don't start early, unless Settings › Downloads says otherwise.
  If the link is already in the list, a separate question comes first, with one big button per answer:
  download again as a numbered copy, download again and replace it, or show / resume the earlier one
  ("Remember my choice" sets Settings › Downloads).
- **A window for each download**: status, size, downloaded, speed, time left, resumable; a bar with where each
  connection started; a connections table; its own speed limit; and When Done (open, show in Finder, sleep,
  shut down or quit, after a 30-second countdown). Shown normally, minimized or not at all (Settings ›
  Downloads); "Show Download Windows" in the menu bar brings them back.
- **Quitting with downloads running** stops them cleanly first: what each has written is kept and the list is
  saved at once, so they carry on from exactly there at the next launch (per-download speed limits stay).
- **Download Complete window**: size in bytes, address, where it was saved, Open, Open With, Show in Finder,
  and the file icon to drag elsewhere.
- Removing asks first (with Move to Trash for finished files), unless turned off; so do Remove Finished, deleting a
  queue, a category or a saved login. Resuming from the list opens the download's window (as set in Settings).
- Details panel: a map of the file's ranges, connections, speed, time left, resumability, address, folder.
- Main queue with a limit of simultaneous downloads (default 3).
- Speed limit (toolbar, menu bar or Settings).
- Menu-bar item showing the total speed; downloads keep running when the window is closed.
- Notifications when a download finishes or fails. Optional clipboard watching for file links (off by default).
- **Properties** (⌘I), Move or Rename…, Open With, Refresh Download Address for expired links, extra columns, a
  Find field (Edit › Find Options: fields, match case, whole text), import and export (all, the selection or one
  queue), and File › Clean Up Leftover Parts…. Right-click a sidebar category to edit, add or delete categories.
- **Queues**: several, each with a scheduler (days, start and stop times, when done) and endless retries of a failed file every 30 s at the end of the queue unless a limit is set, a speed limit at launch,
  a download allowance (N MB every N hours) and synchronization (re-downloading finished files that changed on the
  server). A download can also be in no queue (Move to Queue › No Queue): it starts only when resumed.
- **Connections**: presets and per-site connection limits, site logins in the Keychain (Basic, Digest, NTLM), proxy
  settings (HTTP with its own HTTPS server, SOCKS 4a/5 with an optional login kept in the Keychain, PAC, an FTP proxy), and ftp:// downloads, which go through
  the FTP or SOCKS proxy. A download taken over from a browser that can't connect tries once more through that
  browser's proxy (Firefox's own settings, or the Mac's for the others).
- **General**: launch at login, sounds, a virus-check command run on each finished file, a floating drop target
  (links, text with links, .webloc and .url files), a customizable toolbar and list text size.
- **Command line**: Settings › General › Command Line links the tool (named in branding.env, e.g. `grabwell`) into
  your PATH. `grabwell <address>…` opens the start window; `--now` downloads without asking, `--later` adds to a
  queue, `--folder`, `--name`, `--queue`, `--referrer`, `--quit-when-done`, `--start-queue [<queue>]`, `--list`, and
  `-` reads addresses from standard input. It passes requests to the app through the same private folder as the
  browser helper (starting the app if needed) and never downloads anything itself.
- **Shortcuts, Services, links, the Dock**: Shortcuts actions (Download File, Start Download Queue, Pause All, Resume
  All); Services › "Download with <app>" for selected text or links (and text dropped on the Dock icon);
  `grabwell://download?url=…` links (always asked about in the start window); .webloc/.url files dropped on the Dock icon.
- **Waking the Mac** for a queue's scheduled start ("Wake the Mac for it" in the queue's Schedule; macOS asks for an
  administrator's password, which covers 30 days), and keeping it awake while downloading (Settings › General).
- **Site grabber** (File › New Site Grabber Project…, ⇧⌘G): four steps (start page with a template and an optional
  login, where to save, where to look, which files), then a list of what exploring found, checked where it matches.
  It reads pages without running them, follows links to a number of levels on the site (or the whole site) and on
  other sites, respects robots.txt, waits between requests to a site, and never opens sign-out pages. Download
  Checked adds the files as one entry in the list, saved in folders like the site's (or one folder, or by category);
  saved pages get their links pointed at the saved copies. Projects are saved in the sidebar's Site Grabber
  section, with templates of their own, "Update" (only new and changed files) and a schedule: once, daily on chosen
  weekdays, or repeatedly until a time, with something to do afterwards. A web-page sign-in's cookies (or the browser's,
  from the extension's "Explore this site…") are kept in memory only and sent to that site only. Results show as Files, Folders, Thumbnails, Pages or a Site Map; a file's Properties change its save
  name. Your own named file filters, "all in one category's folder", and adding the checked files to the list when
  the window closes are options.
- "Show Contents…" in the start window lists a .zip's files before downloading it (read from the archive's end).
- **Playlists** (YouTube and other sites yt-dlp lists): one entry in the list for the whole playlist; double-click it
  for every video and its status. Pick the videos, one quality, the folder and numbered names; 4 videos at a time by
  default (Settings › Video, or per playlist in its window), separate from the queues.

## Video and streams

- **HLS and DASH, built in** (no tools needed): master/media playlists, byte ranges, fMP4 and TS, plain AES-128
  encryption; static DASH with SegmentTemplate (numbers or timeline), SegmentList and SegmentBase. A quality list
  (resolution, codec, size estimate), then the pieces are fetched several at a time into a hidden
  `.<id>.parts` folder next to the file (so pause/resume keeps them) and joined.
- **YouTube and ~1,800 other sites** through [yt-dlp](https://github.com/yt-dlp/yt-dlp), used only to find the
  formats (`yt-dlp -J`). The download itself is ours: separate video and audio files with several connections,
  in 10 MB requests for YouTube's servers (which slow down bigger ones). yt-dlp needs a JavaScript runtime for
  YouTube; we use [Deno](https://deno.com), as yt-dlp recommends.
- **Merging** video and audio: macOS itself (AVFoundation passthrough, no re-encoding) for MP4/M4A. WebM/VP9/Opus
  pairs become MKV with the app's own ffmpeg (below). TS streams become MP4: ffmpeg repackages the video, the AAC audio
  is copied out of the stream unchanged (`TSAudio.swift`) and macOS joins the two; if that fails the file stays .ts.
  Every ffmpeg result is read back, and an MP4 that wouldn't open is redone as MKV.
- **ffmpeg in the app**: `scripts/build-ffmpeg.sh` (run by build-app.sh; `BUNDLE_FFMPEG=0` leaves it out) builds
  FFmpeg 9.1 from its release tarball, checked against a pinned SHA-256 and FFmpeg's release signature, into a 2.9 MB
  repackaging-only tool: no encoders or decoders (apart from text subtitles), no network, LGPL only, linked to macOS's
  own libraries. It goes in `Contents/Helpers/ffmpeg`, with its licence and source notice in `Resources/Licenses`.
  An ffmpeg the user puts in the app's Tools folder wins, then the app's own, then one installed with Homebrew or
  MacPorts. Built once per version and cached in `build/tools-cache`.
- **Shipped with the app**: `scripts/fetch-tools.sh` (run by build-app.sh) puts the newest stable yt-dlp
  (`yt-dlp_macos`) and Deno into `Contents/Helpers`, each checked against the SHA-256 its project publishes, and
  records their versions in `Resources/bundled-tools.json`. Downloads are cached in `build/tools-cache`;
  `BUNDLE_TOOLS=0` leaves them out (the e2e test does). They keep their makers' signatures (Deno: Developer ID;
  yt-dlp: ad hoc, so a Developer ID release must re-sign it).
- **Tools manager** (Settings › Video): installs newer releases into `Application Support/<name>/Tools`, checked
  the same way, and the app runs whichever copy is newer, its own or the updated one. It keeps them current: a check once a day, and at once when a video can't be found (then one retry).
  Stable or nightly channel. Errors that are about the video or visitor (private, removed, "confirm you're not a
  bot") don't trigger an update.
- **Cookies**: for pages, the extension's "Send the site's cookies with each link" lets yt-dlp see the page as the signed-in user does. The
  cookies go into a private temporary file for that one run, then it is deleted; never saved.
- Refused: DRM (FairPlay/SAMPLE-AES, Widevine/PlayReady, DASH ContentProtection, YouTube's `has_drm` formats) and
  live streams.
- Settings › Video: "When a browser sends a video": ask for the quality (default) or take the best at once.

Why yt-dlp rather than our own YouTube code: YouTube changes how its player works every few weeks, and yt-dlp's
team ships the fixes within days (releases on 9 Jun, 4 Jul, 19 Aug, 21 and 26 Oct, 23 Nov, 6 and 12 Dec 2026). The
tools manager keeps yt-dlp up to date by itself, without asking.

## Browser extensions

One code base for Chrome, Edge, Brave, Vivaldi, Chromium (Manifest V3 service worker), Firefox (MV3 event page) and
Safari (MV3 event page, inside the app as `Contents/PlugIns/<name> Safari Extension.appex`, a sandboxed app extension
built from the `SafariExtension` target; it may only write to the app's spool folder). Safari has no downloads API, so
there the extension doesn't take over downloads; everything else works the same.

- Right-click menus: Download Link, Download Media (images, video, audio), Download Selected Links…, Download All
  Links… The last two open a list in the app, with file links ticked and a "Files only" filter.
- Takes over downloads the browser starts when the file type is in the extension's list (archives, disk images,
  installers, video, audio, PDF, EPUB by default). The browser download is paused, handed over, then cancelled and
  removed from the browser's list. If the app can't be reached it simply resumes in the browser.
- Leaves alone: excluded sites and address patterns (a line with *), files under a minimum size, private windows
  (unless allowed), downloads other extensions start, and the next download after "Let the browser handle the next
  download" in the popup. A download the app hands back ("Let the Browser Download It", when a site sent a page
  instead of the file) is left alone once.
- A "Download video" / "Download audio" button over players (drawn inside the page in a closed shadow root).
  It offers, best first: HLS/DASH streams the tab loaded (the app asks for the quality), the player's own file
  when that is an ordinary web address, or media files the tab loaded (seen through `webRequest`, kept per tab in
  session memory, cleared on navigation; interface sounds and other tiny files are left out). A player fed from
  `blob:` with no stream seen (YouTube and similar) offers the page itself: the app finds the video there with
  yt-dlp. In an embedded player, the player's own frame address is sent. DRM-protected players get an
  explanation. Off switch and the excluded-sites list in the options.
- Right-click › "Download Video on This Page…" sends the page for the same treatment.
- The player button can be small (icon only), limited to video or audio players, and hidden for media shorter than
  a minimum. For HLS/DASH its menu lists the stream's qualities and "Audio only".
- ⌥-click sends any link to the app; ⌥⇧-click leaves it to the browser (keys changeable). Holding ⌥ also sends the
  next download that starts (for "your download starts in a few seconds" pages); an option leaves pages, pictures
  and scripts to the browser on ⌥-click. Selecting text that contains links shows a "Download N links" button (it
  can be small, and limited to chosen sites). Each right-click command can be switched off. DRM-protected players
  can get no button at all instead of an explanation.
- Sites whose downloads you cancelled twice can be left to the browser (the app offers it; the list is in
  Settings › Browsers).
- Popup: connection status, on/off, per-site on/off, "Download links on this page…", "Download media on this page…",
  "Explore this site…" (opens the Site Grabber on the page). Options page with the settings and a plain statement of
  what is sent where. The player button also offers the video's cover image.
- Sends the site's cookies, the page address and the user agent with each link, so signed-in downloads work.
  Cookies (and any Authorization header) are never written to the download list, and cookies a server sets are kept
  in memory for that one download or grabber run (never in the system's cookie jar on disk). An unfinished download's cookies
  wait in the macOS Keychain until it finishes or is removed, so it can resume after a restart (Settings › Browsers;
  off: memory only).

How it connects: the extension calls `runtime.sendNativeMessage` → the browser starts `browser-host` inside the app
(registered by Settings › Browsers › Connect, or Add Browser… for one that isn't listed, which writes one JSON file per browser into its
`NativeMessagingHosts` folder, naming the only extension allowed to use it) → the helper checks the request,
writes it as a file into `~/Library/Application Support/<name>/Incoming` (private folder, written atomically) and
starts the app in the background if needed → the app picks it up. There is no local network port.

Installing during development: Settings › Browsers shows each browser's state and the extension folders.
Chromium browsers: Extensions page › Developer mode › Load Unpacked. Firefox: about:debugging › Load Temporary
Add-on (until Firefox quits; a permanent install needs Mozilla signing). Store publishing is not done.

Tests: `scripts/test.sh` runs the Swift tests and the extension logic tests (stubbed browser API).
`scripts/e2e-chrome.sh` runs the extension in Chrome for Testing against a real, separately branded build of the
app (so a copy you have open is never touched): extension ID, popup ↔ app, a browser download handed over (and
removed from the browser), Download Link, the video button, a blob player sending its page (and the app explaining
that the tools are missing), a JavaScript HLS player's stream downloaded and joined, options. 14/14 passing.

Video tests: unit tests for the HLS/DASH readers, a YouTube-shaped yt-dlp result, quality choices, checksum and
cookie files; local end-to-end downloads of an AES-128 HLS stream, a DASH stream, and a yt-dlp-found video and
audio pair (with the failed-then-updated retry) merged by macOS. `LiveMediaTests` (opt-in: `LIVE_MEDIA_TOOLS=<folder>
LIVE_MEDIA_URL=<page> [LIVE_MEDIA_SOURCE=hls|dash] [LIVE_MEDIA_HEIGHT=360]`) installs the real tools and downloads
a real video. Run on 13 Dec 2026: tools installed and verified (yt-dlp 2026.12.12, Deno v2.9.9); Apple's public
HLS example (fMP4, separate audio) at 540p: 179 MB, merged, 1 video + 1 audio track; archive.org through yt-dlp:
61 MB MP4. YouTube from this machine answered "Sign in to confirm you're not a bot" (it did the same to headless
Chrome); in a signed-in browser the extension's cookies cover that. Not bypassed.

`FFmpegJoinTests`: AAC copied out of a hand-made transport stream byte for byte (always); with `LIVE_SOAK=1` and
`build/tools/ffmpeg`, Wikimedia Commons' 240p VP9 + Opus Big Buck Bunny split into separate parts and joined into
MKV (10:34, both tracks; asked for MP4 it falls back to MKV), and three segments of Apple's TS HLS example turned
into an MP4 macOS opens (1 video + 1 audio track, 30 s). Passed on 15 Dec 2026.

Soak test on real sites: `LiveSoakTests` (opt-in: `LIVE_SOAK=1`, optional `LIVE_SOAK_FOLDER`, `LIVE_SOAK_KEEP`)
checks every file against the checksum its project publishes (Go, kernel.org, Node.js, yt-dlp, GNU over FTP).
Run on 15 Dec 2026, 4/4 passing, 591 MB: several sites at once (382 MB in 90 s, 8 connections each), downloads
paused at 13 and 30 MB, the list saved and reloaded and the downloads resumed, a 1.5 MB/s speed limit held
(1,435 KB/s measured) and lifted, and the same file over FTP and HTTPS byte-identical. Peak memory 343 MB.

Earlier manual checks: the helper end to end (framed message in → spool → app launched in the background → 12 MB file
byte-identical, cookie absent from the saved list, quarantine names the app), the link list sheet, a renamed build
(no trace of the old name; same Chromium ID). The command-line tool is tested with
`scripts/e2e-command-line.sh` (a separately named debug copy with its own command name and folder, a local server:
--now, --folder/--name, --later, --list, --resume-all, --start-queue, an unknown queue, the start window path,
--quit-when-done, the Mac kept awake while downloading, the link scheme, a .webloc, the Services item, the Shortcuts metadata).
`BRANDING_FILE=<file> scripts/build-app.sh` builds such a copy from the shared build cache. Firefox is tested with `scripts/e2e-firefox.sh` (headless Firefox: install, capture, ⌥-click, player button; its automation can't open extension pages, so the popup isn't). Right-click menus are
exercised by calling their handler, since headless Chrome can't open menus.

## Changes and licences

What each version changed: [CHANGELOG.md](CHANGELOG.md). Grabwell is MIT-licensed ([LICENSE](LICENSE)). The app
bundles three tools under their own licences: ffmpeg (LGPL 2.1, built for repackaging only; see
`Packaging/ffmpeg-NOTICE.txt`), yt-dlp (Unlicense) and Deno (MIT).
