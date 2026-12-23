// Runs the extension's scripts against a stub browser API: `node --test Extensions/tests/*.test.js`.
// Covers the decisions (which downloads to take over, which links to send) and the capture hand-off.
"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const shared = path.join(__dirname, "..", "shared");

// The browser's i18n API, answering from the English messages as the built extension would
// (scripts/build-extensions.py fills {APP_NAME} with the product's name).
const english = JSON.parse(fs.readFileSync(path.join(__dirname, "..", "_locales", "en", "messages.json"), "utf8"));
function i18nStub(appName = "TestApp") {
  return {
    getUILanguage: () => "en",
    getMessage(id, subs = []) {
      const entry = english[id];
      if (!entry) return "";
      const args = [].concat(subs);
      const named = {};
      for (const [name, p] of Object.entries(entry.placeholders || {})) {
        named[name.toLowerCase()] = p.content.replace(/\$(\d)/g, (_, n) => String(args[n - 1] ?? ""));
      }
      return entry.message.replaceAll("{APP_NAME}", appName).replace(/\$(\w+)\$/g, (_, name) => named[name.toLowerCase()] ?? "");
    },
  };
}

/** A context with MediaMatch (and the i18n.js helpers it uses for menu labels). */
function mediaMatchContext() {
  const ctx = vm.createContext({ URL, chrome: { i18n: i18nStub() } });
  for (const file of ["i18n.js", "media-match.js"]) vm.runInContext(fs.readFileSync(path.join(shared, file), "utf8"), ctx);
  return ctx;
}

function makeBrowser({ appReply = { ok: true, accepted: 1 }, stored = {}, withSession = true, finished = [] } = {}) {
  const finishedIds = new Set(finished);
  const calls = [];
  const listeners = {};
  // Several listeners on one event are all called (the last one's answer is returned).
  const on = (name) => ({
    addListener: (fn) => {
      const prev = listeners[name];
      listeners[name] = prev ? (...a) => (prev(...a), fn(...a)) : fn;
    },
  });
  const storage = { ...stored };
  const api = {
    runtime: {
      id: "self",
      lastError: undefined,
      getManifest: () => ({ version: "9.9.9" }),
      sendNativeMessage: async (host, message) => {
        calls.push(["native", host, message]);
        if (appReply instanceof Error) throw appReply;
        return appReply;
      },
      onInstalled: on("installed"),
      onStartup: on("startup"),
      onMessage: on("message"),
    },
    storage: {
      local: {
        get: async (keys) => {
          const out = {};
          for (const k of Array.isArray(keys) ? keys : Object.keys(storage)) if (k in storage) out[k] = storage[k];
          return out;
        },
        set: async (o) => Object.assign(storage, o),
        remove: async (keys) => keys.forEach((k) => delete storage[k]),
      },
    },
    contextMenus: { removeAll: async () => {}, create: (p) => calls.push(["menu", p.id, p.title]), onClicked: on("menu") },
    downloads: {
      pause: async (id) => calls.push(["pause", id]),
      resume: async (id) => calls.push(["resume", id]),
      cancel: async (id) => calls.push(["cancel", id]),
      erase: async (q) => calls.push(["erase", q.id]),
      search: async ({ id }) => [{ id, state: finishedIds.has(id) ? "complete" : "in_progress", filename: "" }],
      download: async ({ url }) => (calls.push(["browserDownload", url]), 41),
      onCreated: on("created"),
      onDeterminingFilename: on("determining"),
    },
    cookies: { getAll: async ({ url }) => (url.includes("private") ? [] : [{ name: "sid", value: "1" }]) },
    scripting: { executeScript: async () => [] },
    action: { setBadgeText: () => {}, setBadgeBackgroundColor: () => {} },
    webRequest: { onHeadersReceived: on("headers") },
    tabs: { onUpdated: on("tabUpdated"), onRemoved: on("tabRemoved") },
    i18n: i18nStub(),
  };
  if (withSession) {
    const session = {};
    api.storage.session = {
      get: async (k) => (k in session ? { [k]: session[k] } : {}),
      set: async (o) => Object.assign(session, o),
      remove: async (k) => delete session[k],
    };
  }
  const context = {
    chrome: api,
    BRAND: { appName: "TestApp", hostName: "test.host" },
    location: { protocol: "chrome-extension:" },
    navigator: { userAgent: "UA/1" },
    URL,
    setTimeout: () => 0,
    console,
  };
  vm.createContext(context);
  for (const file of ["i18n.js", "common.js", "media-match.js", "background.js"]) {
    vm.runInContext(fs.readFileSync(path.join(shared, file), "utf8"), context, { filename: file });
  }
  return { context, calls, listeners, storage };
}

const settings = (over = {}) => ({
  capture: true, captureTypes: "zip dmg pdf mp4", minSizeKB: 0, excludedSites: "", capturePrivate: false, sendCookies: true, ...over,
});
const dl = (over = {}) => ({ id: 7, url: "https://files.example.com/a.zip", filename: "", state: "in_progress", mime: "", totalBytes: -1, ...over });

test("lists parse loosely", () => {
  const { context: c } = makeBrowser();
  assert.deepEqual([...c.parseTypes(" .ZIP, rar;*.7z ")], ["zip", "rar", "7z"]);
  assert.deepEqual([...c.parseSites("https://www.Example.com/path\n*.cdn.net  bad")], ["example.com", "cdn.net", "bad"]);
  assert.ok(c.hostMatches("dl.example.com", ["example.com"]));
  assert.ok(!c.hostMatches("notexample.com", ["example.com"]));
});

test("decides which downloads to take over", () => {
  const { context: c } = makeBrowser();
  const now = 1000;
  assert.equal(c.keepInBrowser(dl(), settings(), now), "");
  assert.equal(c.keepInBrowser(dl({ filename: "/Users/x/Movies/movie.mp4", url: "https://x.com/get?id=1" }), settings(), now), "");
  assert.equal(c.keepInBrowser(dl({ url: "https://x.com/get?id=1", mime: "application/x-apple-diskimage" }), settings(), now), "");
  assert.equal(c.keepInBrowser(dl({ url: "https://x.com/page.html" }), settings(), now), "file type not in the list");
  assert.equal(c.keepInBrowser(dl(), settings({ capture: false }), now), "capture off");
  assert.equal(c.keepInBrowser(dl(), settings({ skipUntil: now + 1 }), now), "skip requested");
  assert.equal(c.keepInBrowser(dl({ incognito: true }), settings(), now), "private window");
  assert.equal(c.keepInBrowser(dl({ incognito: true }), settings({ capturePrivate: true }), now), "");
  assert.equal(c.keepInBrowser(dl(), settings({ excludedSites: "example.com" }), now), "excluded site");
  assert.equal(c.keepInBrowser(dl({ url: "https://cdn.net/a.zip", referrer: "https://www.example.com/" }), settings({ excludedSites: "example.com" }), now), "excluded site");
  assert.equal(c.keepInBrowser(dl({ totalBytes: 1000 }), settings({ minSizeKB: 10 }), now), "too small");
  assert.equal(c.keepInBrowser(dl(), settings({ minSizeKB: 10 }), now), "", "unknown size still qualifies");
  assert.equal(c.keepInBrowser(dl({ url: "blob:https://x.com/123" }), settings(), now), "not a web address");
  assert.equal(c.keepInBrowser(dl({ byExtensionId: "other" }), settings(), now), "started by an extension");
  assert.equal(c.keepInBrowser(dl({ state: "complete" }), settings(), now), "not running");
});

test("hands a captured download to the app and removes it from the browser", async () => {
  const { context: c, calls } = makeBrowser();
  await c.captureDownload(dl({ referrer: "https://files.example.com/", totalBytes: 5000 }));
  const native = calls.find((x) => x[0] === "native");
  assert.equal(native[1], "test.host");
  assert.equal(native[2].kind, "capture");
  assert.equal(native[2].items[0].cookies, "sid=1");
  assert.equal(native[2].items[0].size, 5000);
  assert.equal(native[2].userAgent, "UA/1");
  assert.deepEqual(calls.filter((x) => ["pause", "cancel", "erase", "resume"].includes(x[0])).map((x) => x[0]), ["pause", "cancel", "erase"]);
});

test("lets the browser finish when the app can't be reached", async () => {
  const { context: c, calls, storage } = makeBrowser({ appReply: new Error("Specified native messaging host not found.") });
  await c.captureDownload(dl());
  assert.deepEqual(calls.filter((x) => ["pause", "cancel", "resume"].includes(x[0])).map((x) => x[0]), ["pause", "resume"]);
  assert.match(storage.lastError, /not found/);
  assert.equal(storage.lastErrorUnreachable, true);
});

test("the skip button lets exactly one download through", async () => {
  const { context: c, calls, storage } = makeBrowser({ stored: { skipUntil: Date.now() + 60000 } });
  await c.captureDownload(dl({ url: "https://e.com/page.html" })); // not a capture type: doesn't use up the skip
  assert.ok(storage.skipUntil > 0);
  await c.captureDownload(dl({ id: 8 }));
  assert.equal(calls.filter((x) => x[0] === "native").length, 0);
  assert.equal(storage.skipUntil, 0);
  await c.captureDownload(dl({ id: 9 }));
  assert.equal(calls.filter((x) => x[0] === "native").length, 1);
});

test("never sends cookies from private windows", async () => {
  const { context: c, calls } = makeBrowser({ stored: { capturePrivate: true } });
  await c.captureDownload(dl({ incognito: true }));
  const native = calls.find((x) => x[0] === "native");
  assert.equal(native[2].items[0].cookies, undefined);
});

test("menus carry the product name and link commands send what was clicked", async () => {
  const { context: c, calls, listeners } = makeBrowser();
  await c.createMenus();
  assert.ok(calls.filter((x) => x[0] === "menu").every((x) => x[2].includes("TestApp")));
  listeners.menu({ menuItemId: "send-link", linkUrl: "https://e.com/f.dmg", pageUrl: "https://e.com/" }, { id: 1, title: "Page" });
  await new Promise((r) => setImmediate(r));
  await new Promise((r) => setImmediate(r));
  const native = calls.find((x) => x[0] === "native");
  assert.equal(native[2].kind, "link");
  assert.equal(native[2].items[0].url, "https://e.com/f.dmg");
  assert.equal(native[2].items[0].referrer, "https://e.com/");
  assert.equal(native[2].pageTitle, "Page");
});

test("collectLinks reads a page's links once each, web links only", () => {
  const { context: c } = makeBrowser();
  const anchors = [
    { href: "https://e.com/a.zip", textContent: " Get  A " },
    { href: "https://e.com/a.zip", textContent: "dup" },
    { href: "mailto:x@e.com", textContent: "mail" },
    { href: "javascript:void(0)", textContent: "js" },
  ];
  const media = [{ src: "https://e.com/v.mp4" }];
  const images = [
    { src: "https://e.com/small.jpg", currentSrc: "https://e.com/large.jpg", alt: "A picture" },
    { src: "https://e.com/a.zip" },
    { src: "data:image/png;base64,AAAA" },
  ];
  const page = vm.createContext({
    document: { querySelectorAll: (sel) => (sel.startsWith("a[href]") ? anchors : sel.startsWith("img") ? images : media) },
  });
  vm.runInContext("var collect = " + c.collectLinks.toString(), page);
  const links = vm.runInContext("collect(false)", page);
  assert.deepEqual(JSON.parse(JSON.stringify(links)), [
    { url: "https://e.com/a.zip", text: "Get A" },
    { url: "https://e.com/v.mp4", text: "" },
    { url: "https://e.com/large.jpg", text: "A picture", image: true },
  ]);
});

const response = (over = {}) => ({
  tabId: 3, statusCode: 206, url: "https://cdn.example.com/v/clip.mp4",
  responseHeaders: [{ name: "Content-Type", value: "video/mp4" }, { name: "Content-Range", value: "bytes 0-99/123456" }],
  ...over,
});

test("notes whole media files a tab plays, not stream pieces", () => {
  const { context: c } = makeBrowser();
  assert.deepEqual({ ...c.mediaFromResponse(response()) }, { url: "https://cdn.example.com/v/clip.mp4", mime: "video/mp4", size: 123456 });
  assert.equal(c.mediaFromResponse(response({ tabId: -1 })), null);
  assert.equal(c.mediaFromResponse(response({ statusCode: 404 })), null);
  assert.equal(c.mediaFromResponse(response({ url: "https://e.com/live.m3u8", responseHeaders: [{ name: "content-type", value: "application/vnd.apple.mpegurl" }] })), null);
  assert.equal(c.mediaFromResponse(response({ url: "https://e.com/seg1.ts", responseHeaders: [{ name: "content-type", value: "video/mp2t" }] })), null);
  assert.equal(c.mediaFromResponse(response({ url: "https://e.com/page", responseHeaders: [{ name: "content-type", value: "text/html" }] })), null);
  const byName = c.mediaFromResponse(response({ statusCode: 200, url: "https://e.com/a/song.mp3?x=1", responseHeaders: [{ name: "Content-Length", value: "500" }] }));
  assert.equal(byName.size, 500);
});

for (const withSession of [true, false]) {
  test(`player button: candidates per tab, cleared on navigation (${withSession ? "session storage" : "memory"})`, async () => {
    const { calls, listeners } = makeBrowser({ withSession });
    const ask = (message, tab = { id: 3, url: "https://e.com/watch", title: "Clip page" }) =>
      new Promise((resolve) => listeners.message(message, { id: "self", tab }, resolve));
    for (let i = 0; i < 15; i++) listeners.headers(response({ url: `https://cdn.example.com/${i}.mp4` }));
    listeners.headers(response({ url: "https://cdn.example.com/14.mp4" })); // seen again: not duplicated
    await new Promise((r) => setTimeout(r, 10));
    const list = await ask({ type: "media-candidates" });
    assert.equal(list.length, 12);
    assert.equal(list.at(-1).url, "https://cdn.example.com/14.mp4");
    assert.equal((await ask({ type: "media-candidates" }, { id: 4 })).length, 0, "other tabs see nothing");

    const reply = await ask({ type: "send-media", items: [{ url: "https://cdn.example.com/v/play?id=1", mime: "video/mp4", fileName: "Clip page.mp4" }] });
    assert.equal(reply.ok, true);
    const native = calls.find((x) => x[0] === "native");
    assert.equal(native[2].kind, "media");
    assert.equal(native[2].items[0].fileName, "Clip page.mp4");
    assert.equal(native[2].items[0].referrer, "https://e.com/watch");
    assert.equal(native[2].pageTitle, "Clip page");

    listeners.tabUpdated(3, { url: "https://e.com/other" });
    await new Promise((r) => setTimeout(r, 10));
    assert.equal((await ask({ type: "media-candidates" })).length, 0);
  });
}

test("messages from elsewhere are ignored", () => {
  const { listeners } = makeBrowser();
  assert.equal(listeners.message({ type: "send-media", items: [] }, { id: "someone-else", tab: { id: 1 } }, () => {}), false);
});

test("a download reported by both events is handed over once", async () => {
  const { calls, listeners } = makeBrowser();
  listeners.created(dl({ id: 11 }));
  listeners.determining(dl({ id: 11, filename: "a.zip" }), () => {});
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(calls.filter((x) => x[0] === "native").length, 1);
});

test("a download that finished before it could be paused stays in the browser", async () => {
  const { context: c, calls } = makeBrowser({ finished: [12] });
  await c.captureDownload(dl({ id: 12 }));
  assert.equal(calls.filter((x) => x[0] === "native" || x[0] === "cancel").length, 0);
});

test("player button offers only files that can be the player's own", () => {
  const ctx = mediaMatchContext();
  const M = ctx.MediaMatch;
  // What a video site's page loads besides its stream: interface sounds (the reported YouTube case).
  const sounds = ["success", "open", "no_input", "failure"].map((n) => ({ url: `https://www.youtube.com/s/sounds/${n}.mp3`, mime: "audio/mpeg", size: 6600 }));
  assert.equal(M.fallback("video", "blob:https://www.youtube.com/0f1e", sounds).length, 0, "streaming player: nothing");
  assert.equal(M.fallback("video", "", sounds).length, 0, "audio files are not a video player's");
  assert.equal(M.fallback("audio", "", sounds).length, 0, "tiny files are not the content");
  const clip = { url: "https://cdn.e.com/v/clip.mp4", mime: "video/mp4", size: 5_000_000 };
  const unknownSize = { url: "https://cdn.e.com/v/other.webm", mime: "" };
  const song = { url: "https://cdn.e.com/a/song.mp3", mime: "audio/mpeg", size: 4_000_000 };
  assert.deepEqual(M.fallback("video", "", [...sounds, clip, unknownSize, song]).map((i) => i.url), [clip.url, unknownSize.url]);
  assert.deepEqual(M.fallback("audio", "", [...sounds, clip, song]).map((i) => i.url), [song.url]);
  assert.equal(M.fallback("video", "blob:https://e.com/1", [clip]).length, 0);
});

test("remembers HLS/DASH streams a tab loads, earliest first, next to its files", async () => {
  const { calls, listeners } = makeBrowser();
  const ask = (message, tab = { id: 5, url: "https://site.example/watch/9", title: "Stream page" }) =>
    new Promise((resolve) => listeners.message(message, { id: "self", tab }, resolve));
  const xhr = (url, type) => ({ tabId: 5, statusCode: 200, url, type: "xmlhttprequest", responseHeaders: [{ name: "Content-Type", value: type }] });
  listeners.headers(xhr("https://cdn.example/hls/master.m3u8?token=1", "application/vnd.apple.mpegurl"));
  listeners.headers(xhr("https://cdn.example/hls/720/index.m3u8", "application/x-mpegURL"));
  listeners.headers(xhr("https://cdn.example/hls/master.m3u8?token=1", "application/vnd.apple.mpegurl")); // again
  listeners.headers(xhr("https://cdn.example/dash/manifest", "application/dash+xml"));
  listeners.headers(xhr("https://cdn.example/api/info.json", "application/json"));
  for (let i = 0; i < 9; i++) listeners.headers(xhr(`https://cdn.example/more/${i}.m3u8`, "text/plain"));
  for (let i = 0; i < 14; i++) listeners.headers(response({ tabId: 5, url: `https://cdn.example/f/${i}.mp4` }));
  await new Promise((r) => setTimeout(r, 10));
  const list = await ask({ type: "media-candidates" });
  const streams = list.filter((m) => m.stream);
  assert.equal(streams.length, 6, "a limited number of streams, the earliest");
  assert.deepEqual([...streams.slice(0, 3)].map((m) => m.stream), ["hls", "hls", "dash"]);
  assert.equal(streams[0].url, "https://cdn.example/hls/master.m3u8?token=1");
  assert.equal(list.filter((m) => !m.stream).length, 12, "files keep their own limit");

  const reply = await ask({ type: "send-media", kind: "stream", items: [{ url: streams[0].url }] });
  assert.equal(reply.ok, true);
  const native = calls.filter((x) => x[0] === "native").at(-1)[2];
  assert.equal(native.kind, "stream");
  assert.equal(native.items[0].url, streams[0].url);
  assert.equal(native.items[0].referrer, "https://site.example/watch/9");
  assert.equal(native.items[0].cookies, "sid=1");
});

test("a page video is sent as the player's frame address", async () => {
  const { calls, listeners } = makeBrowser();
  const tab = { id: 6, url: "https://blog.example/post", title: "A post" };
  const ask = (message) => new Promise((resolve) => listeners.message(message, { id: "self", tab }, resolve));
  const embed = "https://www.youtube.com/embed/KSXkNKyE6yI";
  await ask({ type: "send-media", kind: "page-video", frameURL: embed, items: [{ url: embed }] });
  const native = calls.filter((x) => x[0] === "native").at(-1)[2];
  assert.equal(native.kind, "page-video");
  assert.equal(native.items[0].url, embed);
  assert.equal(native.pageURL, embed);
  // Unknown kinds fall back to a plain media request.
  await ask({ type: "send-media", kind: "anything", items: [{ url: "https://e.com/a.mp4" }] });
  assert.equal(calls.filter((x) => x[0] === "native").at(-1)[2].kind, "media");
  const menu = calls.find((x) => x[0] === "menu" && x[1] === "send-page-video");
  assert.ok(menu === undefined || /TestApp/.test(menu[2]));
});

test("the player button offers streams, files, or the page", () => {
  const ctx = mediaMatchContext();
  const M = ctx.MediaMatch;
  assert.equal(M.streamFormat({ url: "https://e.com/a/master.m3u8?x=1" }), "hls");
  assert.equal(M.streamFormat({ url: "https://e.com/m.mpd" }), "dash");
  assert.equal(M.streamFormat({ url: "https://e.com/x", mime: "application/dash+xml" }), "dash");
  assert.equal(M.streamFormat({ url: "https://e.com/v.mp4", mime: "video/mp4" }), "");
  const sounds = ["success", "open"].map((n) => ({ url: `https://www.youtube.com/s/sounds/${n}.mp3`, mime: "audio/mpeg", size: 6600 }));
  // YouTube: a blob player, no stream, only interface sounds → the page itself.
  const yt = M.offers("video", "blob:https://www.youtube.com/0f1e", sounds, "https://www.youtube.com/watch?v=KSXkNKyE6yI");
  assert.deepEqual([...yt].map((o) => [o.offer, o.url]), [["page", "https://www.youtube.com/watch?v=KSXkNKyE6yI"]]);
  // A blob player whose stream was seen: the stream, not the page.
  const hls = { url: "https://cdn.e.com/master.m3u8", stream: "hls" };
  assert.deepEqual([...M.offers("video", "blob:https://e.com/1", [hls], "https://e.com/watch")].map((o) => o.offer), ["stream"]);
  // An ordinary player: its files.
  const clip = { url: "https://cdn.e.com/v/clip.mp4", mime: "video/mp4", size: 5_000_000 };
  assert.deepEqual([...M.offers("video", "", [clip], "https://e.com/p")].map((o) => o.offer), ["file"]);
  assert.equal(M.offers("video", "blob:x", [], "about:blank").length, 0, "no web page, nothing to offer");
});

test("modifier clicks: send to the app, or let the browser download", () => {
  const K = require(path.join(shared, "link-keys.js"));
  const keys = { forceKey: "alt", skipKey: "alt+shift" };
  const click = (over = {}) => ({ button: 0, altKey: false, shiftKey: false, ctrlKey: false, metaKey: false, ...over });
  assert.equal(K.action(click(), keys), "");
  assert.equal(K.action(click({ altKey: true }), keys), "force");
  assert.equal(K.action(click({ altKey: true, shiftKey: true }), keys), "skip");
  assert.equal(K.action(click({ altKey: true, metaKey: true }), keys), "", "⌘ clicks stay the browser's");
  assert.equal(K.action(click({ altKey: true, button: 1 }), keys), "");
  assert.equal(K.action(click({ altKey: true }), { forceKey: "none", skipKey: "ctrl+alt" }), "");
  assert.equal(K.action(click({ altKey: true, ctrlKey: true }), { forceKey: "none", skipKey: "ctrl+alt" }), "skip");
  assert.ok(K.isLink("ftp://h/f.iso") && K.isLink("https://h/") && !K.isLink("javascript:void 0"));
});

test("the right-click menu shows only the chosen commands", async () => {
  const { context: c, calls } = makeBrowser({ stored: { menuPage: false, menuPageVideo: false, menuGrab: false } });
  await c.createMenus();
  assert.deepEqual([...calls.filter((x) => x[0] === "menu").map((x) => x[1])], ["send-link", "send-media", "send-selection"]);
  const { context: c2, calls: calls2 } = makeBrowser();
  await c2.createMenus();
  const grab = calls2.find((x) => x[0] === "menu" && x[1] === "explore-site");
  assert.equal(grab[2], "Explore This Site with TestApp's Site Grabber…", "on by default, with the product's name");
});

test("clicks with keys, the selection panel and page media reach the right place", async () => {
  const { calls, listeners } = makeBrowser({ withSession: true });
  const tab = { id: 8, url: "https://e.com/list", title: "Files" };
  const ask = (message) => new Promise((resolve) => listeners.message(message, { id: "self", tab }, resolve));
  await ask({ type: "send-link", url: "ftp://files.e.com/pub/a.iso", text: "a" });
  let native = calls.filter((x) => x[0] === "native").at(-1)[2];
  assert.equal(native.kind, "link");
  assert.equal(native.items[0].url, "ftp://files.e.com/pub/a.iso");
  const reply = await ask({ type: "browser-download", url: "https://e.com/b.zip" });
  assert.equal(reply.ok, true);
  assert.deepEqual(calls.find((x) => x[0] === "browserDownload"), ["browserDownload", "https://e.com/b.zip"]);
  // The browser reports that download without saying an extension started it: it still stays in the browser.
  const sent = calls.filter((x) => x[0] === "native").length;
  listeners.created({ id: 99, url: "https://e.com/b.zip", filename: "", state: "in_progress", mime: "", totalBytes: -1 });
  await new Promise((r) => setTimeout(r, 5));
  assert.equal(calls.filter((x) => x[0] === "native").length, sent);
  assert.ok(!calls.some((x) => x[0] === "pause" && x[1] === 99));
  await ask({ type: "send-selection-links", links: [{ url: "https://e.com/1.zip" }, { url: "javascript:x" }, { url: "https://e.com/2.zip" }] });
  native = calls.filter((x) => x[0] === "native").at(-1)[2];
  assert.equal(native.kind, "links");
  assert.deepEqual([...native.items.map((i) => i.url)], ["https://e.com/1.zip", "https://e.com/2.zip"]);
  listeners.headers({ tabId: 8, statusCode: 200, url: "https://cdn.e.com/clip.mp4",
    responseHeaders: [{ name: "Content-Type", value: "video/mp4" }, { name: "Content-Length", value: "900" }] });
  await new Promise((r) => setTimeout(r, 5));
  await ask({ type: "send-page-media", tab });
  native = calls.filter((x) => x[0] === "native").at(-1)[2];
  assert.equal(native.kind, "links");
  assert.deepEqual([...native.items.map((i) => i.url)], ["https://cdn.e.com/clip.mp4"]);
});

test("the player menu lists a stream's qualities", () => {
  const ctx = mediaMatchContext();
  const M = ctx.MediaMatch;
  const hls = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",URI=\"a.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=1,RESOLUTION=640x360\nlow.m3u8\n" +
    "#EXT-X-STREAM-INF:BANDWIDTH=2,RESOLUTION=1920x1080\nhigh.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=3,RESOLUTION=1920x1080\nhigh2.m3u8\n";
  assert.deepEqual(JSON.parse(JSON.stringify(M.streamQualities(hls, "hls"))), { heights: [1080, 360], audio: true });
  const dash = '<MPD><AdaptationSet mimeType="video/mp4"><Representation id="1" width="1280" height="720"/></AdaptationSet>' +
    '<AdaptationSet mimeType="audio/mp4"><Representation id="2"/></AdaptationSet></MPD>';
  assert.deepEqual(JSON.parse(JSON.stringify(M.streamQualities(dash, "dash"))), { heights: [720], audio: true });
  assert.equal(M.streamQualities("#EXTM3U\n#EXTINF:4,\nseg.ts", "hls"), null);
  const rows = M.qualityRows({ heights: [720], audio: true }, "video").map((r) => r.label);
  assert.deepEqual([...rows], ["Best quality", "720p", "Audio only", "Other qualities…"]);
  assert.deepEqual([...M.qualityRows({ heights: [720], audio: false }, "audio").map((r) => r.label)], ["Best quality", "Audio only", "Other qualities…"]);
});

test("a quality picked in the player menu reaches the app, cleaned", async () => {
  const { calls, listeners } = makeBrowser();
  const tab = { id: 9, url: "https://v.example/watch", title: "Clip" };
  const ask = (message) => new Promise((resolve) => listeners.message(message, { id: "self", tab }, resolve));
  await ask({ type: "send-media", kind: "page-video", items: [{ url: tab.url }], quality: { height: 720, audioOnly: "yes", evil: 1 } });
  const native = calls.filter((x) => x[0] === "native").at(-1)[2];
  assert.deepEqual(JSON.parse(JSON.stringify(native.quality)), { height: 720 });
  await ask({ type: "send-media", kind: "media", items: [{ url: "https://v.example/a.mp4" }], quality: { height: 1 } });
  assert.equal(calls.filter((x) => x[0] === "native").at(-1)[2].quality, undefined, "plain files carry no quality");
});

test("address patterns leave matching downloads, and pages, in the browser", () => {
  const { context: c } = makeBrowser();
  const now = 1000;
  const list = "example.org\nhttps://files.example.com/private/*\n*.example.net/*.zip";
  assert.equal(c.keepInBrowser(dl({ url: "https://files.example.com/private/a.zip" }), settings({ excludedSites: list }), now), "excluded address");
  assert.equal(c.keepInBrowser(dl({ url: "https://files.example.com/public/a.zip" }), settings({ excludedSites: list }), now), "");
  assert.equal(c.keepInBrowser(dl({ url: "http://dl.example.net/x/b.zip" }), settings({ excludedSites: list }), now), "excluded address",
    "a pattern without a scheme matches any scheme");
  assert.equal(c.keepInBrowser(dl({ url: "https://www.example.org/a.zip" }), settings({ excludedSites: list }), now), "excluded site");
  assert.deepEqual([...c.parseSites(list)], ["example.org"], "patterns aren't sites");
  assert.equal(c.cleanExclusions(" https://www.Example.org/x \n*.cdn.net\nhttps://a.com/files/* \nexample.org"),
    "example.org\ncdn.net\nhttps://a.com/files/*");
  const K = require(path.join(shared, "link-keys.js"));
  assert.ok(K.listed("https://www.example.org/page", list));
  assert.ok(K.listed("https://files.example.com/private/x", list));
  assert.ok(!K.listed("https://files.example.com/open/x", list));
  assert.ok(K.isPageImageOrScript("https://e.com/") && K.isPageImageOrScript("https://e.com/a.PHP?x=1") && K.isPageImageOrScript("https://e.com/p.jpg"));
  assert.ok(!K.isPageImageOrScript("https://e.com/get?id=3") && !K.isPageImageOrScript("https://e.com/a.zip"));
});

test("holding the force key sends the next download whatever it is, once", async () => {
  const { context: c, calls } = makeBrowser({ stored: { excludedSites: "example.com" } });
  const page = dl({ url: "https://files.example.com/report.html" });
  await c.captureDownload(page);
  assert.equal(calls.filter((x) => x[0] === "native").length, 0, "not a capture type, and an excluded site");
  c.forceHeld(true);
  await c.captureDownload({ ...page, id: 8 });
  assert.equal(calls.filter((x) => x[0] === "native").length, 1, "taken over while the key is held");
  await c.captureDownload({ ...page, id: 9 });
  assert.equal(calls.filter((x) => x[0] === "native").length, 1, "only the next one");
  c.forceHeld(true);
  c.forceHeld(false, Date.now() - 5000);
  await c.captureDownload({ ...page, id: 10 });
  assert.equal(calls.filter((x) => x[0] === "native").length, 1, "let go a while ago: no longer");
});

test("the player button's cover image: the poster, or og:image on Instagram and Facebook", () => {
  const M = mediaMatchContext().MediaMatch;
  const page = "https://videos.example/watch/1";
  assert.equal(M.coverImage("https://img.example/p.jpg", "", page), "https://img.example/p.jpg");
  assert.equal(M.coverImage("/thumbs/p 1.jpg", "", page), "https://videos.example/thumbs/p%201.jpg", "relative posters resolve");
  assert.equal(M.coverImage("p.jpg", "", page, "https://cdn.example/base/"), "https://cdn.example/base/p.jpg", "against the base address");
  assert.equal(M.coverImage("", "https://img.example/og.jpg", page), "", "og:image only on the listed sites");
  assert.equal(M.coverImage(null, null, page), "");
  assert.equal(M.coverImage("data:image/png;base64,AAAA", "", page), "", "never data:");
  assert.equal(M.coverImage("blob:https://videos.example/1", "", page), "", "never blob:");
  const ig = "https://www.instagram.com/reel/abc/";
  assert.equal(M.coverImage("", "https://scontent.cdninstagram.com/v/c.jpg", ig), "https://scontent.cdninstagram.com/v/c.jpg");
  assert.equal(M.coverImage("https://img.example/p.jpg", "https://scontent.cdninstagram.com/v/c.jpg", ig), "https://img.example/p.jpg",
    "the poster comes first");
  assert.equal(M.coverImage("", "https://x.fbcdn.net/c.jpg", "https://m.facebook.com/watch/?v=1"), "https://x.fbcdn.net/c.jpg");
  assert.equal(M.coverImage("", "https://x.fbcdn.net/c.jpg", "https://facebook.com/v"), "https://x.fbcdn.net/c.jpg");
  assert.equal(M.coverImage("", "https://x/c.jpg", "https://notfacebook.com/v"), "", "not a subdomain");
  assert.equal(M.coverImage("", "data:image/jpeg;base64,AAAA", ig), "", "never data:, from og:image either");
  assert.equal(M.coverImage("ftp://h/p.jpg", "", page), "", "web addresses only");
});

test("the cover image goes to the app as an ordinary link, with the page as referrer and its cookies", async () => {
  for (const sendCookies of [true, false]) {
    const { calls, listeners } = makeBrowser({ stored: { sendCookies } });
    const tab = { id: 12, url: "https://www.instagram.com/reel/abc/", title: "Reel" };
    const ask = (message) => new Promise((resolve) => listeners.message(message, { id: "self", tab }, resolve));
    // What media.js sends for the "Download the cover image" row.
    const reply = await ask({ type: "send-link", url: "https://scontent.cdninstagram.com/v/c.jpg", text: "", frameURL: tab.url });
    assert.equal(reply.ok, true);
    const native = calls.filter((x) => x[0] === "native").at(-1)[2];
    assert.equal(native.type, "download");
    assert.equal(native.kind, "link");
    assert.equal(native.items.length, 1);
    assert.equal(native.items[0].url, "https://scontent.cdninstagram.com/v/c.jpg");
    assert.equal(native.items[0].referrer, tab.url);
    assert.equal(native.items[0].cookies, sendCookies ? "sid=1" : undefined);
    assert.equal(native.pageURL, tab.url);
  }
});

test("Explore this site sends the tab's page to the Site Grabber", async () => {
  const { calls, listeners, storage } = makeBrowser();
  const tab = { id: 14, url: "https://docs.example/guide/", title: "Guide", incognito: false };
  const ask = (message) => new Promise((resolve) => listeners.message(message, { id: "self" }, resolve));
  // From the popup.
  let reply = await ask({ type: "send-grab", tab });
  assert.equal(reply.ok, true);
  let native = calls.filter((x) => x[0] === "native").at(-1);
  assert.equal(native[1], "test.host");
  assert.deepEqual(JSON.parse(JSON.stringify(native[2])), {
    type: "grab", pageURL: tab.url, pageTitle: "Guide", userAgent: "UA/1", browser: "chrome", extensionVersion: "9.9.9",
    items: [{ url: tab.url, cookies: "sid=1" }],
  });
  // From the right-click menu inside a frame: still the tab's address.
  listeners.menu({ menuItemId: "explore-site", pageUrl: tab.url, frameUrl: "https://ads.example/frame" }, tab);
  await new Promise((r) => setTimeout(r, 5));
  native = calls.filter((x) => x[0] === "native").at(-1)[2];
  assert.equal(native.type, "grab");
  assert.equal(native.pageURL, tab.url);
  assert.equal(native.items[0].url, tab.url);
  // Private windows never send cookies; nor does the setting turned off.
  await ask({ type: "send-grab", tab: { ...tab, incognito: true } });
  assert.ok(!("cookies" in calls.filter((x) => x[0] === "native").at(-1)[2].items[0]));
  storage.sendCookies = false;
  await ask({ type: "send-grab", tab });
  assert.ok(!("cookies" in calls.filter((x) => x[0] === "native").at(-1)[2].items[0]));
  // Not a web page: nothing sent, the error is kept for the popup.
  const sent = calls.filter((x) => x[0] === "native").length;
  reply = await ask({ type: "send-grab", tab: { ...tab, url: "chrome://settings/" } });
  assert.equal(reply.ok, false);
  assert.equal(calls.filter((x) => x[0] === "native").length, sent);
  assert.equal(storage.lastError, "This page isn't a web page (http or https).");
});

test("Explore this site keeps the app's refusal for the popup", async () => {
  const { listeners, storage } = makeBrowser({ appReply: { ok: false, error: "Site Grabber is busy" } });
  const tab = { id: 15, url: "https://docs.example/", title: "Docs" };
  const reply = await new Promise((resolve) => listeners.message({ type: "send-grab", tab }, { id: "self" }, resolve));
  assert.equal(reply.ok, false);
  assert.equal(storage.lastError, "Site Grabber is busy");
});
