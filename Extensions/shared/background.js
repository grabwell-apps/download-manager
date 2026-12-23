// Context-menu commands and download capture. Runs as a service worker in Chromium browsers
// (which load the shared scripts with importScripts) and as an event page in Firefox and Safari (which list them).
// Safari has no downloads API, so there it does everything except taking over downloads.
"use strict";

if (typeof importScripts === "function" && typeof BRAND === "undefined") {
  importScripts("brand.js", "i18n.js", "common.js", "media-match.js");
}

const MENU = Object.freeze({
  link: "send-link",
  media: "send-media",
  selection: "send-selection",
  page: "send-page",
  pageVideo: "send-page-video",
  grab: "explore-site",
});

// ---------- Context menus ----------

async function createMenus() {
  const settings = await loadSettings();
  await api.contextMenus.removeAll();
  const add = (on, props) => on && api.contextMenus.create(props, () => void api.runtime.lastError);
  add(settings.menuLink, { id: MENU.link, contexts: ["link"], title: t("menuDownloadLink") });
  add(settings.menuMedia, { id: MENU.media, contexts: ["image", "video", "audio"], title: t("menuDownloadMedia") });
  add(settings.menuSelection, { id: MENU.selection, contexts: ["selection"], title: t("menuDownloadSelectedLinks") });
  add(settings.menuPage, { id: MENU.page, contexts: ["page"], title: t("menuDownloadAllLinks") });
  add(settings.menuPageVideo, { id: MENU.pageVideo, contexts: ["page", "video"], title: t("menuDownloadPageVideo") });
  add(settings.menuGrab, { id: MENU.grab, contexts: ["page"], title: t("menuExploreSite") });
}

const MENU_SETTINGS = ["menuLink", "menuMedia", "menuSelection", "menuPage", "menuPageVideo", "menuGrab"];
api.runtime.onInstalled.addListener(() => void createMenus());
api.runtime.onStartup.addListener(() => void createMenus());
if (api.storage.onChanged) {
  api.storage.onChanged.addListener((changes, area) => {
    if (area === "local" && MENU_SETTINGS.some((k) => k in changes)) void createMenus();
  });
}

api.contextMenus.onClicked.addListener((info, tab) => {
  handleMenu(info, tab).catch((error) => report({ ok: false, error: String(error && error.message || error) }));
});

async function handleMenu(info, tab) {
  const page = { url: info.frameUrl || info.pageUrl || (tab && tab.url), title: tab && tab.title, incognito: !!(tab && tab.incognito) };
  switch (info.menuItemId) {
    case MENU.link:
      return sendLinks("link", [{ url: info.linkUrl, text: info.linkText || "" }], page);
    case MENU.media:
      return sendLinks("media", [{ url: info.srcUrl }], page);
    case MENU.selection:
      return sendLinks("links", await linksInTab(tab, info.frameId, true), page);
    case MENU.page:
      return sendLinks("links", await linksInTab(tab, undefined, false), page);
    case MENU.pageVideo:
      return sendLinks("page-video", [{ url: page.url }], page);
    case MENU.grab:
      // The whole tab's site, even when the click was inside a frame.
      return sendGrab({ ...page, url: (tab && tab.url) || info.pageUrl });
  }
}

/** Runs in the page (via scripting.executeScript): the page's links, or only those in the selection. Pictures shown
 *  on the page come last, marked `image` (the app's link list shows them only when asked to). */
function collectLinks(onlySelection) {
  const out = [];
  const seen = new Set();
  const add = (href, text, image) => {
    if (!href || seen.has(href) || !/^(https?|ftp):/i.test(href)) return;
    seen.add(href);
    const link = { url: href, text: String(text || "").replace(/\s+/g, " ").trim().slice(0, 200) };
    if (image) link.image = true;
    out.push(link);
  };
  const addImage = (img) => add(img.currentSrc || img.src, img.alt || img.title, true);
  if (onlySelection) {
    const selection = getSelection();
    for (let i = 0; i < selection.rangeCount; i++) {
      const range = selection.getRangeAt(i);
      let root = range.commonAncestorContainer;
      if (root.nodeType !== 1) root = root.parentElement;
      if (!root) continue;
      const around = root.closest("a[href]");
      if (around) add(around.href, around.textContent);
      for (const a of root.querySelectorAll("a[href]")) if (range.intersectsNode(a)) add(a.href, a.textContent);
      for (const img of root.querySelectorAll("img[src]")) if (range.intersectsNode(img)) addImage(img);
    }
  } else {
    for (const a of document.querySelectorAll("a[href], area[href]")) add(a.href, a.textContent || a.title);
    for (const m of document.querySelectorAll("video[src], audio[src], video source[src], audio source[src]")) add(m.src, "");
    for (const img of document.querySelectorAll("img[src]")) addImage(img);
  }
  return out;
}

async function linksInTab(tab, frameId, onlySelection) {
  if (!tab || tab.id === undefined) return [];
  const target = onlySelection ? { tabId: tab.id, frameIds: [frameId || 0] } : { tabId: tab.id, allFrames: true };
  const results = await api.scripting.executeScript({ target, func: collectLinks, args: [onlySelection] });
  const seen = new Set();
  const links = [];
  for (const r of results || []) {
    for (const link of r.result || []) {
      if (!seen.has(link.url)) {
        seen.add(link.url);
        links.push(link);
      }
    }
  }
  return links;
}

// ---------- Talking to the app ----------

/** Cookie header for a URL, or undefined. */
async function cookieHeader(url) {
  try {
    const cookies = await api.cookies.getAll({ url });
    return cookies.length ? cookies.map((c) => `${c.name}=${c.value}`).join("; ") : undefined;
  } catch {
    return undefined; // no permission for that site, or the browser keeps cookies partitioned
  }
}

async function withCookies(items, page, settings) {
  if (!settings.sendCookies || page.incognito) return items;
  const cache = new Map();
  return Promise.all(
    items.map(async (item) => {
      const u = new URL(item.url);
      const key = u.origin + u.pathname.replace(/[^/]*$/, "");
      if (!cache.has(key)) cache.set(key, cookieHeader(item.url));
      const cookies = await cache.get(key);
      return cookies ? { ...item, cookies } : item;
    })
  );
}

async function sendLinks(kind, links, page, extra = {}) {
  const settings = await loadSettings();
  links = links.filter((l) => isLinkURL(l.url));
  if (!links.length) {
    const reply = { ok: false, error: kind === "links" ? t("errorNoWebLinks") : t("errorNotWebLink") };
    await report(reply);
    return reply;
  }
  const referrer = isWebURL(page.url) ? page.url : undefined;
  const items = await withCookies(links.map((l) => ({ ...l, referrer })), page, settings);
  const reply = await sendToApp({
    type: "download",
    kind,
    items,
    pageURL: referrer,
    pageTitle: page.title,
    userAgent: navigator.userAgent,
    ...extra,
  });
  await report(reply);
  return reply;
}

/** "Explore this site with Site Grabber": the app opens its Site Grabber on the tab's page. */
async function sendGrab(page) {
  if (!isWebURL(page.url)) {
    const reply = { ok: false, error: t("errorNotWebPage") };
    await report(reply);
    return reply;
  }
  const settings = await loadSettings();
  const item = { url: page.url };
  if (settings.sendCookies && !page.incognito) {
    const cookies = await cookieHeader(page.url);
    if (cookies) item.cookies = cookies;
  }
  const reply = await sendToApp({ type: "grab", pageURL: page.url, pageTitle: page.title, userAgent: navigator.userAgent, items: [item] });
  await report(reply);
  return reply;
}

/** Shows the outcome on the toolbar button; the popup shows the last error in words. */
async function report(reply) {
  if (reply.ok) {
    await api.storage.local.remove(["lastError", "lastErrorAt"]);
    flashBadge(t("badgeSent"), "#2f9e44");
  } else {
    await api.storage.local.set({ lastError: reply.error || t("errorUnknown"), lastErrorAt: Date.now(), lastErrorUnreachable: !!reply.unreachable });
    api.action.setBadgeBackgroundColor({ color: "#d9480f" });
    api.action.setBadgeText({ text: t("badgeError") });
  }
}

function flashBadge(text, color) {
  api.action.setBadgeBackgroundColor({ color });
  api.action.setBadgeText({ text });
  setTimeout(() => api.action.setBadgeText({ text: "" }), 2500);
}

// ---------- Download capture ----------

const MIME_TYPES = {
  "application/zip": "zip", "application/x-zip-compressed": "zip", "application/x-rar-compressed": "rar",
  "application/vnd.rar": "rar", "application/x-7z-compressed": "7z", "application/gzip": "gz",
  "application/x-gzip": "gz", "application/x-tar": "tar", "application/x-apple-diskimage": "dmg",
  "application/x-iso9660-image": "iso", "application/vnd.android.package-archive": "apk",
  "application/x-msdownload": "exe", "application/x-msi": "msi", "application/pdf": "pdf",
  "application/epub+zip": "epub", "video/mp4": "mp4", "video/x-matroska": "mkv", "video/quicktime": "mov",
  "video/webm": "webm", "video/x-msvideo": "avi", "audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/flac": "flac",
  "audio/wav": "wav", "audio/x-wav": "wav", "audio/ogg": "ogg",
};

function baseName(path) {
  return String(path || "").split(/[\\/]/).pop();
}

function nameFromURL(url) {
  try {
    return decodeURIComponent(baseName(new URL(url).pathname));
  } catch {
    return "";
  }
}

function extensionOf(name) {
  const m = /\.([a-z0-9]{1,8})$/i.exec(name || "");
  return m ? m[1].toLowerCase() : "";
}

/** Why a download stays in the browser, or "" when it should go to the app. `forced`: the force key was held
 *  as it started, so its type, size and site don't matter (or whether taking over is on). */
function keepInBrowser(item, settings, now, forced = false) {
  if (!forced && !settings.capture) return "capture off";
  if (!forced && settings.skipUntil && now < settings.skipUntil) return "skip requested";
  if (item.state && item.state !== "in_progress") return "not running";
  if (item.byExtensionId) return "started by an extension";
  if (item.incognito && !settings.capturePrivate) return "private window";
  const url = item.finalUrl || item.url;
  if (!isWebURL(url)) return "not a web address";
  if (forced) return "";
  const sites = parseSites(settings.excludedSites);
  if (hostMatches(hostOf(url), sites) || (item.referrer && hostMatches(hostOf(item.referrer), sites))) return "excluded site";
  const patterns = parsePatterns(settings.excludedSites);
  if (patterns.some((p) => patternMatches(url, p) || (item.referrer && patternMatches(item.referrer, p)))) return "excluded address";
  const size = item.totalBytes > 0 ? item.totalBytes : item.fileSize > 0 ? item.fileSize : 0;
  if (size && settings.minSizeKB > 0 && size < settings.minSizeKB * 1024) return "too small";
  const types = parseTypes(settings.captureTypes);
  const ext = extensionOf(baseName(item.filename)) || extensionOf(nameFromURL(url)) || MIME_TYPES[(item.mime || "").split(";")[0]] || "";
  if (!ext || !types.includes(ext)) return "file type not in the list";
  return "";
}

// Downloads already handed over (or being handed over), so the two download events never send one twice.
const handled = new Set();

// The force key held down in a page: the next download that starts meanwhile (or just after it is let go)
// goes to the app whatever it is. A page that navigates away may never report the key going up, so holding
// counts for a minute at most.
let forceUntil = 0;
const FORCE_HOLD_LIMIT = 60_000;
const FORCE_AFTER_RELEASE = 1_500;

function forceHeld(held, now = Date.now()) {
  forceUntil = held ? now + FORCE_HOLD_LIMIT : forceUntil > now ? Math.min(forceUntil, now + FORCE_AFTER_RELEASE) : 0;
}

/** True once for the first download after the key went down (it is used up). */
function takeForce(now = Date.now()) {
  if (now >= forceUntil) return false;
  forceUntil = 0;
  return true;
}

// Addresses this extension asked the browser to download itself (⌥⇧-click), for the next half minute.
// Matched by address because the browser may report the new download before `byExtensionId` is filled in.
const startedHere = new Map();

function downloadInBrowser(url) {
  startedHere.set(url, Date.now() + 30_000);
  return api.downloads.download({ url });
}

function isStartedHere(item) {
  const now = Date.now();
  for (const [url, until] of startedHere) if (until < now) startedHere.delete(url);
  return startedHere.has(item.url) || (item.byExtensionId && item.byExtensionId === api.runtime.id);
}

async function captureDownload(item) {
  if (handled.has(item.id)) return;
  if (isStartedHere(item)) {
    handled.add(item.id);
    startedHere.delete(item.url);
    return;
  }
  const settings = await loadSettings();
  const now = Date.now();
  const forced = settings.forceKeyHold !== false && !keepInBrowser(item, settings, now, true) && takeForce(now);
  if (keepInBrowser(item, { ...settings, skipUntil: 0 }, now, forced)) return;
  if (handled.has(item.id)) return; // the other event got here while settings loaded
  handled.add(item.id);
  if (!forced && settings.skipUntil && now < settings.skipUntil) {
    await saveSettings({ skipUntil: 0 }); // used up by this download
    return;
  }
  try {
    await api.downloads.pause(item.id);
  } catch {
    // Some downloads can't be paused this early; they keep going until the app answers.
  }
  const [current] = await api.downloads.search({ id: item.id }).catch(() => []);
  if (current && current.state === "complete") return; // finished before we could step in: keep the browser's copy
  const url = item.finalUrl || item.url;
  const page = { url: item.referrer, incognito: !!item.incognito };
  const name = baseName(item.filename || (current && current.filename));
  const [link] = await withCookies(
    [{ url, fileName: name || undefined, referrer: isWebURL(item.referrer) ? item.referrer : undefined, size: item.totalBytes > 0 ? item.totalBytes : undefined, mime: item.mime || undefined }],
    page,
    settings
  );
  const reply = await sendToApp({ type: "download", kind: "capture", items: [link], pageURL: link.referrer, userAgent: navigator.userAgent });
  if (reply.ok) {
    await api.downloads.cancel(item.id).catch(() => {});
    await api.downloads.erase({ id: item.id }).catch(() => {});
  } else {
    // The app isn't reachable, or leaves this site to the browser: the browser finishes the download as if we weren't here.
    handled.delete(item.id);
    await api.downloads.resume(item.id).catch(() => {});
    if (reply.keepInBrowser) return;
  }
  await report(reply);
}

// Both events, because each misses cases: onCreated often has no file name yet (Chromium), and
// onDeterminingFilename (Chromium only) doesn't fire when something else decides the path.
if (api.downloads) api.downloads.onCreated.addListener((item) => void captureDownload(item).catch(() => {}));
if (api.downloads && api.downloads.onDeterminingFilename && browserName() !== "firefox") {
  api.downloads.onDeterminingFilename.addListener((item, suggest) => {
    suggest(); // keep the browser's own choice; we decide separately
    captureDownload(item).catch(() => {});
  });
}

// ---------- Media the page plays (for the button over players) ----------

// Per tab, the last few audio/video files its players loaded. Kept in session storage (memory only,
// survives the service worker sleeping, gone when the browser quits) and cleared when the tab navigates.
const MEDIA_LIMIT = 12;
const MEDIA_NAME = /\.(mp4|m4v|webm|mov|mkv|ogv|mp3|m4a|aac|oga|ogg|opus|flac|wav)(?:$|[?#])/i;
const memoryStore = new Map();
const sessionStore = api.storage.session;

async function mediaFor(tabId) {
  const key = "media:" + tabId;
  if (!sessionStore) return memoryStore.get(key) || [];
  return (await sessionStore.get(key))[key] || [];
}

async function setMediaFor(tabId, list) {
  const key = "media:" + tabId;
  if (!sessionStore) return list ? memoryStore.set(key, list) : memoryStore.delete(key);
  return list ? sessionStore.set({ [key]: list }) : sessionStore.remove(key);
}

function headerOf(details, name) {
  const h = (details.responseHeaders || []).find((x) => x.name.toLowerCase() === name);
  return h ? h.value || "" : "";
}

/** A media response worth offering, or null. Pieces of adaptive streams are left out. */
function mediaFromResponse(details) {
  if (details.tabId < 0 || (details.statusCode !== 200 && details.statusCode !== 206) || !isWebURL(details.url)) return null;
  const mime = headerOf(details, "content-type").split(";")[0].trim().toLowerCase();
  if (!/^(video|audio)\//.test(mime) && !MEDIA_NAME.test(new URL(details.url).pathname)) return null;
  if (/mpegurl|dash\+xml|mp2t/.test(mime)) return null; // stream playlists and segments: not one file
  const range = /\/(\d+)\s*$/.exec(headerOf(details, "content-range"));
  const size = range ? Number(range[1]) : details.statusCode === 200 ? Number(headerOf(details, "content-length")) || 0 : 0;
  return { url: details.url, mime, size: size || undefined };
}

// Updates to one tab's list run one after another, so responses arriving together don't overwrite each other.
const mediaQueues = new Map();

function updateMedia(tabId, change) {
  const next = (mediaQueues.get(tabId) || Promise.resolve())
    .then(async () => setMediaFor(tabId, change(await mediaFor(tabId))))
    .catch(() => {});
  mediaQueues.set(tabId, next);
  next.then(() => mediaQueues.get(tabId) === next && mediaQueues.delete(tabId));
  return next;
}

function rememberMedia(details) {
  const item = mediaFromResponse(details);
  if (!item) return Promise.resolve();
  return updateMedia(details.tabId, (list) => {
    const streams = list.filter((m) => m.stream);
    const files = list.filter((m) => !m.stream && m.url !== item.url);
    return [...files, item].slice(-MEDIA_LIMIT).concat(streams);
  });
}

// HLS playlists and DASH manifests, which players fetch with XHR/fetch. The first one a tab loads is
// usually the master playlist listing every quality, so the earliest are kept.
const STREAM_LIMIT = 6;

function streamFromResponse(details) {
  if (details.tabId < 0 || details.statusCode !== 200 || !isWebURL(details.url)) return null;
  const mime = headerOf(details, "content-type").split(";")[0].trim().toLowerCase();
  const format = MediaMatch.streamFormat({ url: details.url, mime });
  return format ? { url: details.url, mime, stream: format } : null;
}

function rememberStream(details) {
  const item = streamFromResponse(details);
  if (!item) return Promise.resolve();
  return updateMedia(details.tabId, (list) => {
    const streams = list.filter((m) => m.stream);
    if (streams.length >= STREAM_LIMIT || streams.some((m) => m.url === item.url)) return list;
    return [...list, item];
  });
}

// Where the browser can't report responses (Safari), the button still offers the player's own file and the page.
if (api.webRequest && api.webRequest.onHeadersReceived) {
  api.webRequest.onHeadersReceived.addListener(
    (details) => void rememberStream(details).catch(() => {}),
    { urls: ["<all_urls>"], types: ["xmlhttprequest", "media", "other"] },
    ["responseHeaders"]
  );
  api.webRequest.onHeadersReceived.addListener(
    (details) => void rememberMedia(details).catch(() => {}),
    { urls: ["<all_urls>"], types: ["media"] },
    ["responseHeaders"]
  );
}
api.tabs.onUpdated.addListener((tabId, change) => {
  if (change.url) void updateMedia(tabId, () => null);
});
api.tabs.onRemoved.addListener((tabId) => void updateMedia(tabId, () => null));

// ---------- Messages from the popup and the player button ----------

api.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (sender.id !== api.runtime.id || !message) return false;
  if (message.type === "force-held") {
    forceHeld(!!message.held);
    return false;
  }
  if (message.type === "media-candidates" && sender.tab) {
    (mediaQueues.get(sender.tab.id) || Promise.resolve()).then(() => mediaFor(sender.tab.id)).then(sendResponse, () => sendResponse([]));
    return true;
  }
  if (message.type === "send-media" && sender.tab && Array.isArray(message.items)) {
    const tab = sender.tab;
    // "stream": HLS/DASH, the app asks for a quality. "page-video": the app finds the video on the page.
    const kind = ["stream", "page-video"].includes(message.kind) ? message.kind : "media";
    const items = message.items.slice(0, 20).map((i) => ({ url: String(i.url || ""), mime: i.mime, size: i.size, fileName: i.fileName }));
    // The player's own frame is the page for a video embedded from another site.
    const pageURL = isWebURL(message.frameURL) ? message.frameURL : tab.url;
    const extra = kind === "media" ? {} : { quality: cleanQuality(message.quality) };
    sendLinks(kind, items, { url: pageURL, title: tab.title, incognito: !!tab.incognito }, extra).then(sendResponse, (error) =>
      sendResponse({ ok: false, error: String(error && error.message || error) })
    );
    return true;
  }
  // The qualities a stream lists, for the player button's menu.
  if (message.type === "stream-qualities" && sender.tab && isWebURL(message.url)) {
    fetch(message.url, { credentials: "include" })
      .then((r) => (r.ok ? r.text() : ""))
      .then((text) => sendResponse(MediaMatch.streamQualities(text.slice(0, 2_000_000), message.format === "dash" ? "dash" : "hls")),
        () => sendResponse(null));
    return true;
  }
  const pageOf = (tab, frameURL) => ({ url: isWebURL(frameURL) ? frameURL : tab.url, title: tab.title, incognito: !!tab.incognito });
  const answer = (promise) => {
    promise.then(sendResponse, (error) => sendResponse({ ok: false, error: String((error && error.message) || error) }));
    return true;
  };
  // A link clicked with the "send to the app" keys held.
  if (message.type === "send-link" && sender.tab) {
    return answer(sendLinks("link", [{ url: String(message.url || ""), text: String(message.text || "") }], pageOf(sender.tab, message.frameURL)));
  }
  // A link clicked with the "let the browser download it" keys held. Downloads an extension starts are never taken over.
  if (message.type === "browser-download" && sender.tab && isWebURL(message.url) && CAN_CAPTURE) {
    return answer(downloadInBrowser(message.url).then((id) => ({ ok: true, id })));
  }
  // The panel next to a selection.
  if (message.type === "send-selection-links" && sender.tab && Array.isArray(message.links)) {
    const links = message.links.slice(0, 2000).map((l) => ({ url: String(l.url || ""), text: String(l.text || "") }));
    return answer(sendLinks("links", links, pageOf(sender.tab, message.frameURL)));
  }
  // The popup's "Download media on this page": files the tab's players loaded, plus the page's own media elements.
  if (message.type === "send-page-media" && message.tab) {
    return answer(pageMedia(message.tab).then((links) =>
      sendLinks("links", links, { url: message.tab.url, title: message.tab.title, incognito: !!message.tab.incognito })));
  }
  // The popup's "Explore this site…".
  if (message.type === "send-grab" && message.tab) {
    return answer(sendGrab({ url: message.tab.url, title: message.tab.title, incognito: !!message.tab.incognito }));
  }
  if (message.type === "send-page-links" && message.tab) {
    linksInTab(message.tab, undefined, false)
      .then((links) => sendLinks("links", links, { url: message.tab.url, title: message.tab.title, incognito: !!message.tab.incognito }))
      .then(() => sendResponse({ done: true }), (error) => sendResponse({ done: false, error: String(error && error.message || error) }));
    return true;
  }
  return false;
});

/** Runs in the page: addresses of its video and audio elements and links to media files. */
function collectMedia(pattern) {
  const media = new RegExp(pattern, "i");
  const out = [];
  const seen = new Set();
  const add = (url, text) => {
    if (!url || seen.has(url) || !/^https?:/i.test(url)) return;
    seen.add(url);
    out.push({ url, text: String(text || "").replace(/\s+/g, " ").trim().slice(0, 200) });
  };
  for (const m of document.querySelectorAll("video, audio, video source, audio source")) add(m.currentSrc || m.src, "");
  for (const a of document.querySelectorAll("a[href]")) {
    try {
      if (media.test(new URL(a.href).pathname)) add(a.href, a.textContent);
    } catch {}
  }
  return out;
}

async function pageMedia(tab) {
  const seen = new Set();
  const links = [];
  const add = (l) => {
    if (isWebURL(l.url) && !seen.has(l.url)) {
      seen.add(l.url);
      links.push(l);
    }
  };
  for (const m of await mediaFor(tab.id)) if (!m.stream) add({ url: m.url, text: "" });
  try {
    const results = await api.scripting.executeScript({ target: { tabId: tab.id, allFrames: true }, func: collectMedia, args: [MEDIA_NAME.source] });
    for (const r of results || []) for (const l of r.result || []) add(l);
  } catch {}
  return links;
}

/** A quality from the player menu, with only the fields the app reads. */
function cleanQuality(q) {
  if (!q || typeof q !== "object") return undefined;
  const out = {};
  if (Number.isInteger(q.height) && q.height > 0 && q.height < 10000) out.height = q.height;
  if (q.audioOnly === true) out.audioOnly = true;
  if (q.ask === true) out.ask = true;
  return out;
}
