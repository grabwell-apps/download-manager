# Grabwell Download Manager: what's new

## 0.2.2 (23 December 2026)

The first public release.

- Signed with the Grabwell Utilities certificate, so the app keeps its identity across updates: macOS stops asking
  again for its saved passwords and kept cookies after each update (it asks once, the first time).
- Smaller executables: debug symbols are no longer shipped.

## 0.2.1 (16 December 2026)

- Settings › Categories: a long list of file types (or sites) ran up to its label and was cut off. Both lists now keep
  a gap from their label, wrap onto more lines, and go under the label when the row is too narrow.

## 0.2.0 (16 December 2026)

The first release, for macOS 14 or later (Apple silicon).

- **Fast, resumable downloads:** several connections per file, pause and resume (also after a restart or a crash),
  speed limits for everything or one download, and a separate folder for unfinished downloads if you want one.
- **Queues and schedules:** several queues, each with its own schedule, retries, a download allowance and
  synchronisation; sleep, shut down or quit when they finish.
- **Categories** by file type and site, each with its own folder.
- **Browser extensions** for Chrome, Edge, Brave, Vivaldi, Firefox and Safari: right-click menus, taking over
  downloads (not in Safari), a video button on players, and a list of every link on a page.
- **Video:** streams (HLS, DASH) and sites supported by yt-dlp, with a choice of quality; DRM and live streams are
  refused.
- **Site grabber:** download a site, or the files of one type from it, with rules and schedules.
- A menu-bar item, a drop target, a command-line tool, Shortcuts actions, a link scheme and a Services menu item.
- 38 languages, including right-to-left Arabic, Hebrew and Persian.
- Quitting with downloads running stops them cleanly; they carry on at the next launch.
