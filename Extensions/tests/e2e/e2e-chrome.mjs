// End-to-end test of the browser extension in Chrome for Testing, against the real app.
// Run through scripts/e2e-chrome.sh, which builds a separately branded test copy of the app first.
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import puppeteer from "puppeteer-core";

const [chromePath, extDir, hostPath, siteDir, dlDir, outDir] = process.argv.slice(2);
// Name and ID come from the built extension, so the test follows branding.env.
const manifest = JSON.parse(fs.readFileSync(path.join(extDir, "manifest.json"), "utf8"));
const APP_NAME = manifest.name;
const EXPECTED_ID = crypto.createHash("sha256").update(Buffer.from(manifest.key, "base64")).digest("hex").slice(0, 32)
  .replace(/[0-9a-f]/g, (c) => "abcdefghijklmnop"[parseInt(c, 16)]);
const HOST_NAME = process.argv[8];
const STATE_FILE = process.argv[9];
const appItems = () => { try { return JSON.parse(fs.readFileSync(STATE_FILE, "utf8")).items || []; } catch { return []; } };
const results = [];
const check = (name, ok, detail = "") => { results.push({ name, ok, detail }); console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? " — " + detail : ""}`); };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const sha = (f) => crypto.createHash("sha256").update(fs.readFileSync(f)).digest("hex");
async function waitFor(fn, ms = 20000) { const end = Date.now() + ms; while (Date.now() < end) { const v = await fn(); if (v) return v; await sleep(200); } return null; }
const finished = (name) => waitFor(() => { const f = path.join(dlDir, name); return fs.existsSync(f) && !fs.existsSync(f + ".partial") ? f : null; });

// Files under /files/ trickle out at about 2 MB/s, like a real download; media is served at full speed.
function send(stream, res, url) {
  if (!url.pathname.startsWith("/files/")) return stream.pipe(res);
  stream.on("data", (chunk) => { stream.pause(); res.write(chunk); setTimeout(() => stream.resume(), 30); });
  stream.on("end", () => res.end());
  res.on("close", () => stream.destroy());
}

// ---- Local test site (with byte ranges, like a real server) ----
const types = { ".html": "text/html; charset=utf-8", ".mp4": "video/mp4", ".zip": "application/zip", ".pdf": "application/pdf", ".mp3": "audio/mpeg",
  ".m3u8": "application/vnd.apple.mpegurl", ".ts": "video/mp2t" };
// Every request the site gets, to see which ones carried the sign-in cookie ("Explore this site").
const requests = [];
const server = http.createServer((req, res) => {
  const url = new URL(req.url, "http://x");
  requests.push({ host: req.headers.host || "", path: url.pathname, cookie: req.headers.cookie || "", agent: req.headers["user-agent"] || "" });
  // A members' area for "Explore this site": the visit signs in (an HttpOnly cookie); each run (/grab/<run>/) links to
  // a page and a file here, and to a file on another host (localhost), which must never get the cookie.
  const grab = /^\/grab\/(\w+)\/(.*)$/.exec(url.pathname);
  if (grab) {
    const [, run, rest] = grab;
    const port = server.address().port;
    if (rest === "") {
      // Only the browser signs in; the app must get the sign-in from the extension, never from the site.
      const signIn = /Chrome/.test(req.headers["user-agent"] || "") ? { "Set-Cookie": "e2esession=members-only; Path=/; HttpOnly" } : {};
      res.writeHead(200, { "Content-Type": "text/html; charset=utf-8", ...signIn });
      return res.end(`<!doctype html><title>Members ${run}</title><a href="more.html">More</a> <a href="doc-${run}.pdf">Doc</a>
<a href="http://localhost:${port}/offsite/${run}.txt">Elsewhere</a>`);
    }
    if (rest === "more.html") { res.writeHead(200, { "Content-Type": "text/html" }); return res.end("<title>More</title>"); }
    res.writeHead(200, { "Content-Type": "application/pdf", "Content-Length": 4 }); return res.end("%PDF");
  }
  // The other site sets a cookie of its own: the app may keep it for that run, never on disk or for a later run.
  if (url.pathname.startsWith("/offsite/")) {
    res.writeHead(200, { "Content-Type": "text/plain", "Content-Length": 2, "Set-Cookie": `tracker=${path.basename(url.pathname, ".txt")}; Path=/` });
    return res.end("ok");
  }
  const file = path.join(siteDir, path.normalize(url.pathname === "/" ? "/index.html" : url.pathname));
  if (!file.startsWith(siteDir) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) { res.writeHead(404, { "Content-Type": "text/html" }); return res.end("<h1>Not found</h1>"); }
  const size = fs.statSync(file).size;
  const headers = { "Content-Type": types[path.extname(file)] || "application/octet-stream", "Accept-Ranges": "bytes", ETag: '"v1"' };
  if (url.pathname.startsWith("/files/")) headers["Content-Disposition"] = `attachment; filename="${path.basename(file)}"`;
  const m = /bytes=(\d*)-(\d*)/.exec(req.headers.range || "");
  if (m) {
    const start = m[1] ? +m[1] : size - +m[2], end = m[1] && m[2] ? Math.min(+m[2], size - 1) : size - 1;
    res.writeHead(206, { ...headers, "Content-Range": `bytes ${start}-${end}/${size}`, "Content-Length": end - start + 1 });
    return send(fs.createReadStream(file, { start, end, highWaterMark: 64 * 1024 }), res, url);
  }
  res.writeHead(200, { ...headers, "Content-Length": size });
  send(fs.createReadStream(file, { highWaterMark: 64 * 1024 }), res, url);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;

// ---- Throwaway profile with the native host registered only for it ----
const profile = fs.mkdtempSync(path.join(path.dirname(outDir), "profile-"));
fs.mkdirSync(path.join(profile, "NativeMessagingHosts"));
// Every download the browser keeps goes to a throwaway folder, never the real Downloads folder.
const chromeDl = fs.mkdtempSync(path.join(path.dirname(outDir), "chrome-dl-"));
fs.mkdirSync(path.join(profile, "Default"));
fs.writeFileSync(path.join(profile, "Default", "Preferences"), JSON.stringify({
  download: { default_directory: chromeDl, prompt_for_download: false, directory_upgrade: true },
  savefile: { default_directory: chromeDl },
}));
fs.writeFileSync(path.join(profile, "NativeMessagingHosts", HOST_NAME + ".json"), JSON.stringify({
  name: HOST_NAME, description: "test helper", path: hostPath, type: "stdio",
  allowed_origins: [`chrome-extension://${EXPECTED_ID}/`],
}));

const browser = await puppeteer.launch({
  executablePath: chromePath, headless: true, userDataDir: profile, pipe: true,
  enableExtensions: [extDir],
  args: ["--no-first-run", "--window-size=1100,800"],
});
try {
  const workerTarget = await browser.waitForTarget((t) => t.type() === "service_worker" && t.url().endsWith("/background.js"), { timeout: 15000 });
  const extId = new URL(workerTarget.url()).host;
  check("extension loads with the fixed ID", extId === EXPECTED_ID, extId);
  const worker = await workerTarget.worker();

  // 1. Popup talks to the app through the helper
  const popup = await browser.newPage();
  await popup.setViewport({ width: 320, height: 360, deviceScaleFactor: 2 });
  await popup.goto(`chrome-extension://${extId}/popup.html`);
  const status = await waitFor(async () => { const t = await popup.$eval("#status", (e) => e.textContent); return t.startsWith("Checking") ? null : t; });
  check("popup reaches the app", (status || "").startsWith(`Connected to ${APP_NAME}`), status);
  await popup.screenshot({ path: path.join(outDir, "popup.png") });

  // 2. A download the browser starts is handed over
  const page = await browser.newPage();
  await page.setViewport({ width: 1000, height: 640, deviceScaleFactor: 2 });
  const cdp = await browser.target().createCDPSession();
  await cdp.send("Browser.setDownloadBehavior", { behavior: "allow", downloadPath: chromeDl });
  await page.goto(base + "/index.html");
  await page.click("#zip");
  const zip = await finished("sample-archive.zip");
  check("captured download arrives in the app's folder, identical", !!zip && sha(zip) === sha(path.join(siteDir, "files/sample-archive.zip")));
  await sleep(1000);
  const left = await worker.evaluate(() => chrome.downloads.search({}).then((l) => l.map((d) => d.state)));
  check("browser's own copy cancelled and removed from its list", left.length === 0 && fs.readdirSync(chromeDl).length === 0, JSON.stringify(left));

  // 3. Right-click "Download Link" (menu handler called directly: menus can't be clicked headless)
  const tab = await worker.evaluate((u) => chrome.tabs.query({ url: u }).then((t) => t[0]), base + "/index.html");
  await worker.evaluate((t, u) => handleMenu({ menuItemId: "send-link", linkUrl: u, pageUrl: t.url }, t), tab, base + "/files/notes.pdf");
  const pdf = await finished("notes.pdf");
  check("Download Link sends the link", !!pdf && sha(pdf) === sha(path.join(siteDir, "files/notes.pdf")));

  // 4. The button over a video
  await waitFor(() => worker.evaluate((id) => chrome.storage.session.get("media:" + id).then((s) => (s["media:" + id] || []).length), tab.id));
  const box = await page.$eval("#player", (v) => { const r = v.getBoundingClientRect(); return { x: r.left, y: r.top, w: r.width, h: r.height }; });
  await page.mouse.move(box.x + box.w / 2, box.y + box.h / 2);
  await sleep(150);
  await page.mouse.move(box.x + box.w / 2 + 5, box.y + box.h / 2 + 5);
  await sleep(400);
  await page.screenshot({ path: path.join(outDir, "video-button.png"), clip: { x: box.x - 10, y: box.y - 10, width: box.w + 20, height: box.h + 20 } });
  await page.mouse.move(box.x + box.w - 60, box.y + 24);
  await sleep(200);
  await page.screenshot({ path: path.join(outDir, "video-button-hover.png"), clip: { x: box.x + box.w - 260, y: box.y - 10, width: 270, height: 80 } });
  await page.mouse.click(box.x + box.w - 60, box.y + 24);
  const clip = await finished("sample-clip.mp4");
  check("video button sends the player's file", !!clip && sha(clip) === sha(path.join(siteDir, "media/sample-clip.mp4")));

  // 4b. The button's settings: off for video players, or for media shorter than a minimum.
  const buttonShown = async () => {
    await page.mouse.move(10, 10);
    await sleep(1600); // the button hides 1.2 s after the pointer leaves
    await page.mouse.move(box.x + box.w / 2, box.y + box.h / 2);
    await sleep(150);
    await page.mouse.move(box.x + box.w / 2 + 5, box.y + box.h / 2 + 5);
    await sleep(400);
    return page.evaluate((b) => [...document.documentElement.children].some((d) => {
      if (d.tagName !== "DIV" || d.style.display !== "block") return false;
      const r = d.getBoundingClientRect();
      return r.top >= b.y - 5 && r.top < b.y + b.h && r.left >= b.x && r.left < b.x + b.w;
    }), box);
  };
  const clipSeconds = await page.$eval("#player", (v) => v.duration);
  await worker.evaluate(() => chrome.storage.local.set({ mediaButtonVideo: false }));
  check("no button over video players when they're switched off", !(await buttonShown()));
  await worker.evaluate((s) => chrome.storage.local.set({ mediaButtonVideo: true, mediaMinSeconds: Math.ceil(s) + 5 }), clipSeconds);
  check("no button over media shorter than the minimum", !(await buttonShown()), `clip ${clipSeconds}s`);
  await worker.evaluate(() => chrome.storage.local.set({ mediaMinSeconds: 0 }));
  check("the button is back with the defaults", await buttonShown());

  // 5. A player fed from a blob with no stream seen (how YouTube plays): the page goes to the app, whose
  //    video tools would find the video there. The test copy has no tools installed, so the app reports that.
  const stream = await browser.newPage();
  await stream.setViewport({ width: 1000, height: 640, deviceScaleFactor: 2 });
  await stream.goto(base + "/stream.html");
  await waitFor(() => stream.$eval("#player", (v) => v.currentSrc.startsWith("blob:")));
  const sbox = await stream.$eval("#player", (v) => { const r = v.getBoundingClientRect(); return { x: r.left, y: r.top, w: r.width, h: r.height }; });
  await stream.mouse.move(sbox.x + sbox.w / 2, sbox.y + sbox.h / 2);
  await sleep(150);
  await stream.mouse.move(sbox.x + sbox.w - 60, sbox.y + 24);
  await sleep(300);
  await stream.mouse.click(sbox.x + sbox.w - 60, sbox.y + 24);
  await sleep(500);
  await stream.screenshot({ path: path.join(outDir, "quality-menu.png"), clip: { x: sbox.x + sbox.w - 440, y: sbox.y - 10, width: 450, height: 260 } });
  await stream.keyboard.press("Enter"); // the menu's first row, "Best quality", has the focus
  await sleep(500);
  check("streaming player: the page's interface sound was seen", await waitFor(() => worker.evaluate((u) => chrome.tabs.query({ url: u })
    .then(([t]) => chrome.storage.session.get("media:" + t.id).then((s) => (s["media:" + t.id] || []).some((m) => m.url.endsWith("ui-sound.mp3")))), base + "/stream.html"), 5000));
  check("blob player: no file sent (not even the sound)", fs.readdirSync(dlDir).filter((f) => !f.startsWith(".")).length === 3, fs.readdirSync(dlDir).join(", "));
  const pageItem = await waitFor(() => appItems().find((i) => i.media && i.media.source === "extractor" && i.media.address === base + "/stream.html"), 10000);
  check("blob player: the page is sent to the app to find the video", !!pageItem, pageItem ? pageItem.errorMessage || pageItem.status : "");
  check("without video tools the app says what's needed", !!pageItem && pageItem.status === "failed" && /tools/i.test(pageItem.errorMessage || ""));

  // 5b. A JavaScript HLS player: its playlist is offered, the app reads it and downloads the pieces.
  const hls = await browser.newPage();
  await hls.setViewport({ width: 1000, height: 640, deviceScaleFactor: 2 });
  await hls.goto(base + "/hls.html");
  await waitFor(() => hls.$eval("#player", (v) => v.currentSrc.startsWith("blob:")));
  const hbox = await hls.$eval("#player", (v) => { const r = v.getBoundingClientRect(); return { x: r.left, y: r.top, w: r.width, h: r.height }; });
  await hls.mouse.move(hbox.x + hbox.w / 2, hbox.y + hbox.h / 2);
  await sleep(150);
  await hls.mouse.move(hbox.x + hbox.w - 60, hbox.y + 24);
  await sleep(300);
  await hls.mouse.click(hbox.x + hbox.w - 60, hbox.y + 24);
  await sleep(500);
  await hls.keyboard.press("Enter");
  const joined = await finished("HLS player.ts");
  const expected = Buffer.concat([0, 1, 2].map((i) => fs.readFileSync(path.join(siteDir, `hls/v/seg${i}.ts`))));
  await sleep(1500);
  const hlsItem = appItems().find((i) => i.media && i.media.source === "hls");
  check("HLS player: the stream is downloaded and joined", !!joined && fs.readFileSync(joined).equals(expected),
    joined || "nothing arrived; app has: " + JSON.stringify(hlsItem && { status: hlsItem.status, phase: hlsItem.media.phase, error: hlsItem.errorMessage, name: hlsItem.fileName }));
  check("no hidden parts folder left behind", fs.readdirSync(dlDir).filter((f) => f.endsWith(".parts")).length === 0);

  // 5c. Clicking with keys held: ⌥ sends any link to the app; ⌥⇧ lets the browser download it.
  await page.bringToFront();
  await page.keyboard.down("Alt");
  await page.click("#txt");
  await page.keyboard.up("Alt");
  const txt = await finished("readme.txt");
  check("⌥-click sends a link of any type to the app", !!txt && sha(txt) === sha(path.join(siteDir, "files/readme.txt")));
  // The app saves its list about a second after a change: let it settle, then count only this file's downloads.
  const notesInApp = () => appItems().filter((i) => String(i.url).endsWith("/files/notes.pdf")).length;
  await sleep(1500);
  const before = notesInApp();
  await page.keyboard.down("Alt");
  await page.keyboard.down("Shift");
  await page.click("#pdf");
  await page.keyboard.up("Shift");
  await page.keyboard.up("Alt");
  const inBrowser = await waitFor(() => fs.readdirSync(chromeDl).find((f) => f.startsWith("notes") && !f.endsWith(".crdownload")), 15000);
  const seen = inBrowser ? "" : JSON.stringify(await worker.evaluate(async (u) => {
    const listed = (await chrome.downloads.search({})).map((d) => ({ url: d.url, state: d.state, error: d.error, file: d.filename, by: d.byExtensionId }));
    const direct = await chrome.downloads.download({ url: u }).then((id) => "started " + id, (e) => "error " + e.message);
    await new Promise((r) => setTimeout(r, 1500));
    const after = (await chrome.downloads.search({})).map((d) => ({ state: d.state, error: d.error, file: d.filename }));
    return { listed, direct, after };
  }, base + "/files/notes.pdf"));
  await sleep(1500);
  check("⌥⇧-click leaves the download to the browser", !!inBrowser && notesInApp() === before, inBrowser ? `${inBrowser}; in the app: ${before} → ${notesInApp()}` : seen);

  // 5d. Selecting text with links offers to download them.
  await page.evaluate(() => {
    const range = document.createRange();
    range.selectNodeContents(document.getElementById("sel"));
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    document.dispatchEvent(new MouseEvent("mouseup", { bubbles: true }));
  });
  await sleep(600);
  const panel = await page.evaluate(() => {
    const sel = document.getElementById("sel").getBoundingClientRect();
    const hosts = [...document.documentElement.children].filter((d) => d.tagName === "DIV" && d.style.display === "block");
    const r = hosts.map((h) => h.getBoundingClientRect()).find((r) => r.top >= sel.bottom && r.top < sel.bottom + 40);
    return r ? { x: r.left + r.width / 2, y: r.top + r.height / 2, box: { x: Math.max(0, r.left - 160), y: sel.top - 10, width: r.width + 300, height: r.bottom - sel.top + 60 } } : null;
  });
  check("a selection with links shows the download panel", !!panel);
  if (panel) {
    await page.screenshot({ path: path.join(outDir, "selection-panel.png"), clip: panel.box });
    await worker.evaluate(() => chrome.storage.local.remove("lastError"));
    await page.mouse.click(panel.x, panel.y);
    const badge = await waitFor(() => worker.evaluate(() => chrome.action.getBadgeText({})).then((t) => (t === "✓" ? t : null)), 5000);
    check("the panel sends the selected links to the app", badge === "✓");
  }

  // 5. "Explore this site": the app opens its Site Grabber on the tab's page, signed in with the tab's cookies, and
  // (this test copy only) explores at once. The cookie must reach the page's site and nothing else.
  const appRequests = (run) => requests.filter((r) => !/Chrome/.test(r.agent) &&
    (r.path.startsWith(`/grab/${run}/`) || r.path === `/offsite/${run}.txt` || r.path === "/robots.txt"));
  const explored = (run) => waitFor(() => requests.some((r) => r.path === `/offsite/${run}.txt`) && requests.some((r) => r.path === `/grab/${run}/more.html`), 30000);
  const exploreCheck = (run, label, withCookie) => {
    const own = appRequests(run).filter((r) => r.host.startsWith("127.0.0.1") && r.path.startsWith(`/grab/${run}/`));
    const away = appRequests(run).filter((r) => r.host.startsWith("localhost"));
    check(`${label}: the app explored the page's site`, own.length >= 2, own.map((r) => r.path).join(", "));
    check(`${label}: ${withCookie ? "every request to the site carried the sign-in" : "no cookie sent"}`,
      own.length > 0 && own.every((r) => withCookie ? r.cookie.includes("e2esession=members-only") : !r.cookie), own.map((r) => r.cookie || "-").join(" | "));
    check(`${label}: the file on another site got no cookie (not the sign-in, nor its own from an earlier run)`,
      away.length > 0 && away.every((r) => !r.cookie), away.map((r) => `${r.path} ${r.cookie || "-"}`).join(" | "));
  };
  const members = await browser.newPage();
  await members.goto(base + "/grab/menu/");
  const membersTab = await worker.evaluate((u) => chrome.tabs.query({ url: u }).then((t) => t[0]), base + "/grab/menu/");
  await worker.evaluate(() => chrome.storage.local.remove("lastError"));
  await worker.evaluate((t) => handleMenu({ menuItemId: "explore-site", pageUrl: t.url }, t), membersTab);
  await explored("menu");
  exploreCheck("menu", "Explore This Site (right-click)", true);
  const shoot = process.env.SHOOT_WINDOWS;
  if (shoot) {
    await sleep(1500);
    const { execFileSync } = await import("node:child_process");
    let shots = "";
    try { shots = execFileSync("swift", [shoot, APP_NAME, outDir, "grabber"], { encoding: "utf8", timeout: 120000 }); } catch (e) { shots = String(e.message || e); }
    console.log(`grabber window capture (${APP_NAME}): ${shots.trim() || "no windows on screen"}`);
    // Every window of the test copy, on screen or not (another Space, a full-screen app in front).
    let windows = "";
    try { windows = execFileSync("swift", [process.env.LIST_WINDOWS, APP_NAME], { encoding: "utf8", timeout: 120000 }); } catch (e) { windows = String(e.message); }
    const grabWindow = windows.split("\n").find((l) => l.includes("grab/menu"));
    check("Explore This Site (right-click): the app opens a grabber window for the page", !!grabWindow, (grabWindow || windows).trim().slice(0, 160));
  }
  // The popup's button sends the same request through the background page.
  await members.goto(base + "/grab/popup/");
  const popupTab = await worker.evaluate((u) => chrome.tabs.query({ url: u }).then((t) => t[0]), base + "/grab/popup/");
  const reply = await popup.evaluate((tab) => chrome.runtime.sendMessage({ type: "send-grab", tab }), popupTab);
  check("Explore this site… (popup): the app accepts it", !!reply && reply.ok === true, JSON.stringify(reply));
  await explored("popup");
  exploreCheck("popup", "Explore this site… (popup)", true);
  // With "Send the site's cookies" off, the grabber starts without the sign-in.
  await worker.evaluate(async () => { const s = await loadSettings(); await saveSettings({ ...s, sendCookies: false }); });
  await members.goto(base + "/grab/nocookies/");
  const plainTab = await worker.evaluate((u) => chrome.tabs.query({ url: u }).then((t) => t[0]), base + "/grab/nocookies/");
  await worker.evaluate((t) => handleMenu({ menuItemId: "explore-site", pageUrl: t.url }, t), plainTab);
  await explored("nocookies");
  exploreCheck("nocookies", "Explore This Site with cookies off", false);
  await worker.evaluate(async () => { const s = await loadSettings(); await saveSettings({ ...s, sendCookies: true }); });
  // A browser page isn't a web page: nothing is sent.
  const notWeb = await worker.evaluate(() => sendGrab({ url: "chrome://settings/" }));
  check("Explore this site on a browser page is refused", notWeb.ok === false);
  await worker.evaluate(() => chrome.storage.local.remove(["lastError", "lastErrorAt"]));

  // 6. Settings page renders
  const options = await browser.newPage();
  await options.setViewport({ width: 700, height: 1900, deviceScaleFactor: 2 });
  await options.goto(`chrome-extension://${extId}/options.html`);
  await sleep(300);
  check("options page loads settings", await options.$eval("#mediaButton", (e) => e.checked));
  await options.screenshot({ path: path.join(outDir, "options.png"), fullPage: true });

  const errors = await worker.evaluate(() => chrome.storage.local.get("lastError"));
  check("no errors recorded by the extension", !errors.lastError, errors.lastError || "");
} catch (error) {
  check("test ran to the end", false, String(error && error.stack || error));
} finally {
  await browser.close();
  server.close();
  fs.writeFileSync(path.join(outDir, "results.json"), JSON.stringify(results, null, 2));
  console.log(`${results.filter((r) => r.ok).length}/${results.length} passed`);
}
