# Grabwell Download Manager

**Faster, resumable downloads on your Mac, straight from your browser.**

Grabwell Download Manager splits each file into several connections so it arrives faster, and picks up exactly
where it stopped after a pause, a dropped connection, a restart or a crash. It catches downloads from Chrome,
Edge, Brave, Vivaldi, Firefox and Safari, saves videos from streaming sites in the quality you choose, sorts every
file into the right folder, and runs your queues on a schedule, even while you sleep.

Free and open source (MIT). Part of Grabwell Utilities. Requires macOS 14 or later.

## Features

### Fast downloads that don't start over

- Several connections per file (8 by default); fast connections take over from slow ones as the download goes.
- Pause and resume at any time, also after quitting, a restart or a crash. If the file changed on the server, it
  starts again instead of mixing two versions.
- Lost connections retry on their own. Expired links can be refreshed without losing what already arrived.
- Speed limits for everything or for a single download, from the toolbar or the menu bar.
- Quitting with downloads running stops them cleanly, so they carry on from the same byte next time.

### Your browser, handed over

- Extensions for **Chrome, Edge, Brave, Vivaldi, Firefox and Safari**.
- Takes over downloads of archives, disk images, installers, video, audio, PDFs and e-books (the list is yours to
  change), and leaves the rest to the browser. Sites you choose, small files and private windows are left alone.
- Right-click: **Download Link**, **Download Media**, **Download Selected Links…** and **Download All Links…**, which
  shows every link on the page with its size and type, ready to tick and save.
- ⌥-click any link to send it to Grabwell Download Manager; ⌥⇧-click to keep it in the browser.
- Signed-in downloads work: the site's cookies travel with the link, and are never saved to disk.

### Videos and streams

- A **Download video** button over players on web pages, with a choice of quality, or audio only.
- HLS and DASH streams built in, and YouTube plus about 1,800 other sites through the bundled
  [yt-dlp](https://github.com/yt-dlp/yt-dlp), which updates itself so sites keep working.
- Whole playlists as one entry: pick the videos, the quality and the folder.
- Video and audio are joined without re-encoding, so nothing loses quality.
- DRM-protected videos and live streams are not downloaded.

### Organised without trying

- Categories for archives, documents, music, programs, video and images, each with its own folder. Match by file
  type or by site, and add your own.
- A start window for every link: name, folder, category and size at a glance. It starts downloading while you
  decide, and Cancel throws away what arrived. On a phone hotspot or in Low Data Mode, it waits for you.
- Already have that file? Download a numbered copy, replace it, or resume the earlier one.
- Look inside a .zip before you download it.
- Find, sort, extra columns, notes, and import and export of your list.

### Queues and schedules

- As many queues as you like, each with a limit on downloads at once, its own days and start and stop times, and
  retries for files that fail.
- A download allowance (so many MB every so many hours) for metered connections, and synchronisation that fetches
  finished files again when they change on the server.
- When a download or a queue finishes: open the file, show it in Finder, sleep, shut down or quit, after a
  countdown you can cancel.
- Wake the Mac for a scheduled start, and keep it awake while downloading.

### Site Grabber

Download a whole site, or just its pictures, documents or videos. Four short steps set the start page, where to
save, how deep to look and which files to keep; then tick what you want from the list it found. Pages saved for
offline reading point to each other. It follows robots.txt and waits between requests. Save projects, update them
later with only new and changed files, or put them on a schedule.

### Fits the way you work

- A menu-bar item with the total speed; downloads keep going with the window closed.
- Paste a link (⇧⌘V), drop links on the window, the Dock icon or a small floating drop target, or let it watch the
  clipboard for file links (off until you turn it on).
- Add a series of links from a pattern, such as `photo-*.jpg` for 1 to 100.
- A command-line tool (`grabwell <address>`), Shortcuts actions, a Services menu item and `grabwell://` links.
- Site logins and proxies (HTTP, SOCKS, PAC, FTP), and ftp:// downloads.
- A command of your choice run on each finished file, such as a virus check.
- Notifications and sounds when downloads finish or fail.
- A Help window with every topic and a search field (⌘?).

### In your language

English and 37 more languages, including right-to-left Arabic, Hebrew and Persian. The browser extensions follow
your browser's language.

## Install

1. Download the latest `Grabwell-<version>.dmg` from [Releases](https://github.com/grabwell-apps/download-manager/releases/latest)
   and drag Grabwell to Applications.
2. Grabwell Download Manager is free and isn't signed with a paid Apple Developer ID, so the first time macOS won't
   open it. Open it once, then go to **System Settings › Privacy & Security** and click **Open Anyway**. (Or in
   Terminal: `xattr -dr com.apple.quarantine /Applications/Grabwell.app`.)
3. In the app, open **Settings › Browsers** and click **Connect**. Then add the extension to your browsers:
   - **Chrome, Edge, Brave, Vivaldi:** unzip `Grabwell-<version>-chrome.zip` into a folder you keep. Open the
     browser's Extensions page, turn on **Developer mode**, click **Load Unpacked** and choose that folder.
   - **Firefox:** about:debugging › This Firefox › **Load Temporary Add-on** › `Grabwell-<version>-firefox.xpi`. It
     stays until Firefox quits; a permanent install needs Mozilla's signature, which isn't done yet.
   - **Safari:** the extension is already inside the app. In Safari › Settings › Advanced, turn on **Show features
     for web developers**, allow unsigned extensions (Settings › Developer, or the Develop menu), then turn on
     Grabwell in Safari › Settings › Extensions.

`INSTALL.txt` in each release says the same, and `SHA256SUMS.txt` lets you check the files.

## How to use it

- **Download a link:** click **+** (⌘N) and paste it, or just ⌥-click it in your browser. The start window shows the
  name, folder and size; click **Start Download**, or **Download Later** to put it in a queue.
- **Let the browser hand downloads over:** once the extension is added, downloads of the file types it knows go to
  Grabwell Download Manager by themselves. The extension's button turns this off for a site, or just for the next
  download.
- **Save a video:** play it, then click **Download video** over the player and choose the quality.
- **Run downloads at night:** choose **Download Later**, then open the queue's **Schedule** and set the days and
  times. Tick "Wake the Mac for it" if it will be asleep.
- **Download a whole site:** File › **New Site Grabber Project…** (⇧⌘G), or **Explore this site…** in the
  extension's button.
- **From Terminal:** Settings › General › Command Line installs the `grabwell` command. `grabwell --now <address>`
  downloads without asking, `--later` adds to a queue, `grabwell --list` shows what's there.

## Privacy

- No account, no ads, no analytics. Grabwell Download Manager talks only to the sites you download from, and, for
  videos, to GitHub when it checks for new versions of its video tools (you can turn that off in Settings › Video).
- Site cookies are kept in memory for the download that needs them, never written to disk. An unfinished download's
  cookies wait in the macOS Keychain so it can resume after a restart, and you can turn that off.
- Passwords for sites and proxies are kept only in the Keychain.
- The browser extensions talk to the app through a private folder on your Mac: there is no network port to open.
  Their options page says plainly what is sent where.

## Build from source

You need macOS 14 or later and Apple's Command Line Tools (`xcode-select --install`).

```sh
./scripts/build-app.sh      # builds build/Grabwell.app with its browser extensions
open build/Grabwell.app
./scripts/test.sh           # runs the tests
```

## Changes and licences

What each version changed: [CHANGELOG.md](CHANGELOG.md).

Grabwell Download Manager is released under the MIT licence ([LICENSE](LICENSE)). It bundles three tools under
their own licences: ffmpeg (LGPL 2.1, built only for joining video and audio; see `Packaging/ffmpeg-NOTICE.txt`),
yt-dlp (Unlicense) and Deno (MIT).
