// Shared by the background script, the popup and the options page.
// BRAND comes from brand.js, which scripts/build-extensions.py generates from branding.env; t() from i18n.js.
"use strict";

const api = globalThis.browser ?? globalThis.chrome;

const DEFAULT_SETTINGS = Object.freeze({
  // Hand downloads the browser starts to the app.
  capture: true,
  // File types (extensions) to hand over. Others stay in the browser.
  captureTypes:
    "zip rar 7z tar gz tgz bz2 xz dmg pkg iso img exe msi apk deb rpm " +
    "mp4 mkv mov avi wmv webm m4v flv mpg mpeg mp3 m4a aac flac wav ogg opus " +
    "pdf epub",
  // Smaller downloads stay in the browser. 0 = no minimum. Sizes the browser doesn't know yet always qualify.
  minSizeKB: 0,
  // Sites whose downloads stay in the browser, one per line (example.com also covers sub.example.com).
  // A line with * is an address pattern instead (https://example.com/files/*, *.example.com/*.zip).
  excludedSites: "",
  // Private windows' downloads stay in the browser unless this is on.
  capturePrivate: false,
  // Send the site's cookies with each link, so downloads that need you to be signed in work.
  sendCookies: true,
  // Set by the popup's "Let the browser handle the next download": the next qualifying download
  // before this time stays in the browser.
  skipUntil: 0,
  // Show a "Download video/audio" button over players.
  mediaButton: true,
  // A small round button (icon only) instead of the labelled one.
  mediaButtonMini: false,
  // Which players get it, and the shortest media that does (seconds; 0 = any length).
  mediaButtonVideo: true,
  mediaButtonAudio: true,
  mediaMinSeconds: 0,
  // Keys held while clicking a link: send it to the app whatever its type, or let the browser download it.
  // "alt" (⌥), "alt+shift" (⌥⇧), "ctrl+alt" (⌃⌥) or "none".
  forceKey: "alt",
  skipKey: "alt+shift",
  // Holding the force key also takes over the next download that starts (a "your download starts in N seconds" page).
  forceKeyHold: true,
  // The force key leaves links to pages, images and scripts to the browser.
  forceKeySkipsPages: false,
  // Offer "Download N links" next to a selection that contains links.
  selectionPanel: true,
  // Only on these sites (one per line; empty means everywhere), and as a small icon-only button.
  selectionPanelSites: "",
  selectionPanelMini: false,
  // No button over DRM-protected players (instead of one that explains why it can't download).
  mediaButtonHideDRM: false,
  // Which right-click menu commands appear.
  menuLink: true,
  menuMedia: true,
  menuSelection: true,
  menuPage: true,
  menuPageVideo: true,
  menuGrab: true,
});

/** Safari has no downloads API: it can't take over downloads it starts, or download a link itself. */
const CAN_CAPTURE = !!(api && api.downloads);

function browserName() {
  if (location.protocol === "moz-extension:") return "firefox";
  if (location.protocol === "safari-web-extension:") return "safari";
  const ua = navigator.userAgent;
  if (/\bEdg\//.test(ua)) return "edge";
  if (navigator.brave) return "brave";
  if (/\bVivaldi\//.test(ua)) return "vivaldi";
  return "chrome";
}

async function loadSettings() {
  const stored = await api.storage.local.get(Object.keys(DEFAULT_SETTINGS));
  return { ...DEFAULT_SETTINGS, ...stored };
}

function saveSettings(changes) {
  return api.storage.local.set(changes);
}

/** "zip, .RAR  7z" → ["zip", "rar", "7z"] */
function parseTypes(text) {
  return String(text || "")
    .split(/[\s,;]+/)
    .map((s) => s.trim().toLowerCase().replace(/^\*?\./, ""))
    .filter(Boolean);
}

/** One site per line; accepts full addresses and "*.example.com". Address patterns (see `parsePatterns`) are left out. */
function parseSites(text) {
  return String(text || "")
    .split(/[\s,;]+/)
    .filter((s) => !isAddressPattern(s))
    .map((s) => {
      s = s.trim().toLowerCase();
      if (!s) return "";
      try {
        if (/^[a-z][a-z0-9+.-]*:\/\//.test(s)) s = new URL(s).hostname;
      } catch {
        return "";
      }
      return s.replace(/^\*\./, "").replace(/\/.*$/, "").replace(/^www\./, "");
    })
    .filter(Boolean);
}

/** A line with a * other than a leading "*." is an address pattern, not a site. */
function isAddressPattern(s) {
  s = String(s || "").trim();
  return s.includes("*") && !/^\*\.[^*]+$/.test(s);
}

/** The address patterns in a list of sites and patterns. */
function parsePatterns(text) {
  return String(text || "").split(/[\s,;]+/).map((s) => s.trim()).filter(isAddressPattern);
}

/** Whether an address matches a pattern: * is any run of characters, case is ignored, and a pattern without a
 *  scheme also matches the address without its scheme. */
function patternMatches(url, pattern) {
  const re = new RegExp("^" + String(pattern).split("*").map((p) => p.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*") + "$", "i");
  const address = String(url || "");
  return re.test(address) || (!/^[a-z][a-z0-9+.-]*:\/\//i.test(pattern) && re.test(address.replace(/^[a-z][a-z0-9+.-]*:\/\//i, "")));
}

/** Sites and patterns cleaned up for saving: sites as host names, patterns as typed. */
function cleanExclusions(text) {
  const lines = String(text || "").split(/[\s,;]+/).map((s) => s.trim()).filter(Boolean);
  const out = [];
  for (const line of lines) {
    const kept = isAddressPattern(line) ? line : parseSites(line)[0];
    if (kept && !out.includes(kept)) out.push(kept);
  }
  return out.join("\n");
}

/** Whether a page or link address is in the list to leave alone (by site or by pattern). */
function excludedAddress(url, text) {
  return hostMatches(hostOf(url), parseSites(text)) || parsePatterns(text).some((p) => patternMatches(url, p));
}

/** Links the force key can leave to the browser: pages, pictures and scripts, by the address's extension. */
function isPageImageOrScript(url) {
  let path = "";
  try {
    path = new URL(url).pathname.toLowerCase();
  } catch {
    return false;
  }
  if (path === "" || path.endsWith("/")) return true;
  const m = /\.([a-z0-9]{1,6})$/.exec(path);
  return !!m && ["html", "htm", "shtml", "xhtml", "php", "asp", "aspx", "jsp", "cfm", "jpg", "jpeg", "png", "gif", "webp",
    "svg", "bmp", "ico", "avif", "js", "mjs", "css"].includes(m[1]);
}

function hostMatches(host, sites) {
  host = String(host || "").toLowerCase();
  return sites.some((site) => host === site || host.endsWith("." + site));
}

function isWebURL(url) {
  try {
    const u = new URL(url);
    return (u.protocol === "http:" || u.protocol === "https:") && !!u.hostname;
  } catch {
    return false;
  }
}

/** Addresses the app can download: web links and ftp://. */
function isLinkURL(url) {
  try {
    const u = new URL(url);
    return ["http:", "https:", "ftp:"].includes(u.protocol) && !!u.hostname;
  } catch {
    return false;
  }
}

function hostOf(url) {
  try {
    return new URL(url).hostname;
  } catch {
    return "";
  }
}

/** Asks the app (through the native host). Never throws; failures come back as { ok: false }. */
async function sendToApp(message) {
  try {
    const reply = await api.runtime.sendNativeMessage(BRAND.hostName, {
      ...message,
      browser: browserName(),
      extensionVersion: api.runtime.getManifest().version,
    });
    return reply && typeof reply === "object" ? reply : { ok: false, error: t("errorNoReply") };
  } catch (error) {
    // Typical causes: the app isn't installed, or Settings > Browsers > Connect hasn't been pressed yet.
    return { ok: false, unreachable: true, error: String((error && error.message) || error) };
  }
}
