// End-to-end test of the Firefox extension in Firefox (headless, throwaway profile), against the real app.
// Run through scripts/e2e-firefox.sh, which builds a separately branded test copy of the app and registers its helper.
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import puppeteer from "puppeteer-core";

const [firefoxPath, extDir, , siteDir, dlDir, outDir] = process.argv.slice(2);
const manifest = JSON.parse(fs.readFileSync(path.join(extDir, "manifest.json"), "utf8"));
const GECKO_ID = manifest.browser_specific_settings.gecko.id;
const STATE_FILE = process.argv[9];
const APP_NAME = path.basename(path.dirname(STATE_FILE));   // ".../Application Support/<app name>/downloads.json"
const appItems = () => { try { return JSON.parse(fs.readFileSync(STATE_FILE, "utf8")).items || []; } catch { return []; } };
const results = [];
const check = (name, ok, detail = "") => { results.push({ name, ok, detail }); console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? " — " + detail : ""}`); };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const sha = (f) => crypto.createHash("sha256").update(fs.readFileSync(f)).digest("hex");
async function waitFor(fn, ms = 20000) { const end = Date.now() + ms; while (Date.now() < end) { const v = await fn(); if (v) return v; await sleep(200); } return null; }
const finished = (name) => waitFor(() => { const f = path.join(dlDir, name); return fs.existsSync(f) && !fs.existsSync(f + ".partial") ? f : null; });

// ---- Local test site (byte ranges; files trickle out like a real download) ----
const types = { ".html": "text/html; charset=utf-8", ".mp4": "video/mp4", ".zip": "application/zip", ".pdf": "application/pdf", ".mp3": "audio/mpeg",
  ".txt": "text/plain", ".m3u8": "application/vnd.apple.mpegurl", ".ts": "video/mp2t" };
function send(stream, res, url) {
  if (!url.pathname.startsWith("/files/")) return stream.pipe(res);
  stream.on("data", (chunk) => { stream.pause(); res.write(chunk); setTimeout(() => stream.resume(), 30); });
  stream.on("end", () => res.end());
  res.on("close", () => stream.destroy());
}
// Every request the site gets, to see which ones carried the sign-in cookie ("Explore this site").
const requests = [];
const server = http.createServer((req, res) => {
  const url = new URL(req.url, "http://x");
  requests.push({ host: req.headers.host || "", path: url.pathname, cookie: req.headers.cookie || "", agent: req.headers["user-agent"] || "" });
  // A members' area for "Explore this site": only the browser signs in (an HttpOnly cookie); each run (/grab/<run>/)
  // links to a page and a file here and to a file on another host (localhost), which must never get the sign-in.
  const grab = /^\/grab\/(\w+)\/(.*)$/.exec(url.pathname);
  if (grab) {
    const [, run, rest] = grab;
    const port = server.address().port;
    if (rest === "") {
      const signIn = /Firefox/.test(req.headers["user-agent"] || "") ? { "Set-Cookie": "e2esession=members-only; Path=/; HttpOnly" } : {};
      res.writeHead(200, { "Content-Type": "text/html; charset=utf-8", ...signIn });
      return res.end(`<!doctype html><title>Members ${run}</title><a href="more.html">More</a> <a href="doc-${run}.pdf">Doc</a>
<a href="http://localhost:${port}/offsite/${run}.txt">Elsewhere</a>`);
    }
    if (rest === "more.html") { res.writeHead(200, { "Content-Type": "text/html" }); return res.end("<title>More</title>"); }
    res.writeHead(200, { "Content-Type": "application/pdf", "Content-Length": 4 }); return res.end("%PDF");
  }
  // The other site sets a cookie of its own: the app may keep it for that run, never for a later one.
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

// Firefox keeps its own downloads in a throwaway folder; the extension gets a fixed internal address.
const ffDl = fs.mkdtempSync(path.join(path.dirname(outDir), "firefox-dl-"));
const UUID = "7b1d3c52-4f1e-4a8e-9d55-0c7f2e1a9b31";
const browser = await puppeteer.launch({
  browser: "firefox", executablePath: firefoxPath, headless: true,   // puppeteer makes a throwaway profile and deletes it after
  extraPrefsFirefox: {
    "extensions.webextensions.uuids": JSON.stringify({ [GECKO_ID]: UUID }),
    "browser.download.dir": ffDl, "browser.download.folderList": 2, "browser.download.useDownloadDir": true,
    "browser.download.always_ask_before_handling_new_types": false, "browser.download.start_downloads_in_tmp_dir": false,
    "media.autoplay.default": 0,
  },
});
try {
  const installed = await browser.installExtension(extDir);
  check("extension installs in Firefox", installed === GECKO_ID, String(installed));
  await sleep(1500);

  // (Firefox's automation can't open extension pages, so the popup and options page aren't checked here;
  //  every check below goes through the helper to the app, which is what the popup's status shows.)
  // 2. A download Firefox starts is handed over, and Firefox's own copy goes away
  const page = await browser.newPage();
  await page.setViewport({ width: 1000, height: 640, deviceScaleFactor: 2 });
  await page.goto(base + "/index.html");
  await sleep(800);
  await page.click("#zip");
  const zip = await finished("sample-archive.zip");
  check("captured download arrives in the app's folder, identical", !!zip && sha(zip) === sha(path.join(siteDir, "files/sample-archive.zip")));
  await sleep(1500);
  const leftovers = fs.readdirSync(ffDl);
  check("Firefox's own copy cancelled", leftovers.length === 0, JSON.stringify(leftovers));

  // 3. ⌥-click sends a link of a type the extension wouldn't take
  await page.keyboard.down("Alt");
  await page.click("#txt");
  await page.keyboard.up("Alt");
  const txt = await finished("readme.txt");
  check("⌥-click sends a link of any type to the app", !!txt && sha(txt) === sha(path.join(siteDir, "files/readme.txt")));

  // 4. The button over a video
  const box = await page.$eval("#player", (v) => { const r = v.getBoundingClientRect(); return { x: r.left, y: r.top, w: r.width, h: r.height }; });
  await page.mouse.move(box.x + box.w / 2, box.y + box.h / 2);
  await sleep(150);
  await page.mouse.move(box.x + box.w / 2 + 5, box.y + box.h / 2 + 5);
  await sleep(500);
  await page.screenshot({ path: path.join(outDir, "firefox-video-button.png"), clip: { x: box.x - 10, y: box.y - 10, width: box.w + 20, height: box.h + 20 } });
  await page.mouse.click(box.x + box.w - 60, box.y + 24);
  const clip = await finished("sample-clip.mp4");
  check("video button sends the player's file", !!clip && sha(clip) === sha(path.join(siteDir, "media/sample-clip.mp4")));

  // The app saves its list about a second after a change.
  const saw = await waitFor(() => ["sample-archive.zip", "readme.txt", "sample-clip.mp4"].every((n) => appItems().some((i) => i.fileName === n)), 8000);
  check("the app saw every link", !!saw);

  // 5. "Explore this site" (through the test copy's hooks: Firefox's automation can't click menus or open the popup).
  // The app opens its Site Grabber on the tab's page with the tab's sign-in and (test copy only) explores at once.
  const ask = (tab, data) => tab.evaluate((d) => new Promise((resolve) => {
    const id = Math.random().toString(36).slice(2);
    addEventListener("message", function answer(e) { if (e.data && e.data.e2eReply === id) { removeEventListener("message", answer); resolve(e.data.reply); } });
    postMessage({ ...d, id }, "*");
    setTimeout(() => resolve({ timeout: true }), 15000);
  }), data);
  const appRequests = (run) => requests.filter((r) => !/Firefox/.test(r.agent) && (r.path.startsWith(`/grab/${run}/`) || r.path === `/offsite/${run}.txt`));
  const explored = (run) => waitFor(() => requests.some((r) => r.path === `/offsite/${run}.txt`) && requests.some((r) => r.path === `/grab/${run}/more.html`), 30000);
  const exploreCheck = (run, label, withCookie) => {
    const own = appRequests(run).filter((r) => r.host.startsWith("127.0.0.1"));
    const away = appRequests(run).filter((r) => r.host.startsWith("localhost"));
    check(`${label}: the app explored the page's site`, own.length >= 2, own.map((r) => r.path).join(", "));
    check(`${label}: ${withCookie ? "every request to the site carried the sign-in" : "no cookie sent"}`,
      own.length > 0 && own.every((r) => withCookie ? r.cookie.includes("e2esession=members-only") : !r.cookie), own.map((r) => r.cookie || "-").join(" | "));
    check(`${label}: the file on another site got no cookie (not the sign-in, nor its own from an earlier run)`,
      away.length > 0 && away.every((r) => !r.cookie), away.map((r) => `${r.path} ${r.cookie || "-"}`).join(" | "));
  };
  const members = await browser.newPage();
  await members.goto(base + "/grab/menu/");
  await sleep(800);
  const menuReply = await ask(members, { e2e: "menu", menuItemId: "explore-site" });
  check("Explore This Site (right-click): the app accepts it", !!menuReply && menuReply.ok === true, JSON.stringify(menuReply));
  await explored("menu");
  exploreCheck("menu", "Explore This Site (right-click)", true);
  if (process.env.LIST_WINDOWS) {
    await sleep(1500);
    const { execFileSync } = await import("node:child_process");
    let windows = "";
    try { windows = execFileSync("swift", [process.env.LIST_WINDOWS, APP_NAME], { encoding: "utf8", timeout: 120000 }); } catch (e) { windows = String(e.message); }
    const grabWindow = windows.split("\n").find((l) => l.includes("grab/menu"));
    check("Explore This Site (right-click): the app opens a grabber window for the page", !!grabWindow, (grabWindow || windows).trim().slice(0, 160));
  }
  await members.goto(base + "/grab/popup/");
  await sleep(800);
  const popupReply = await ask(members, { e2e: "popup" });
  check("Explore this site… (popup's message): the app accepts it", !!popupReply && popupReply.ok === true, JSON.stringify(popupReply));
  await explored("popup");
  exploreCheck("popup", "Explore this site… (popup's message)", true);
  await members.goto(base + "/grab/nocookies/");
  await sleep(800);
  await ask(members, { e2e: "settings", changes: { sendCookies: false } });
  const plainReply = await ask(members, { e2e: "menu", menuItemId: "explore-site" });
  check("Explore This Site with cookies off: the app accepts it", !!plainReply && plainReply.ok === true, JSON.stringify(plainReply));
  await explored("nocookies");
  exploreCheck("nocookies", "Explore This Site with cookies off", false);
  await ask(members, { e2e: "settings", changes: { sendCookies: true } });
  const notWeb = await ask(members, { e2e: "grab-url", url: "about:config" });
  check("Explore this site on a browser page is refused", !!notWeb && notWeb.ok === false, JSON.stringify(notWeb));
} catch (error) {
  check("test ran to the end", false, String(error && error.stack || error));
} finally {
  await browser.close();
  server.close();
  fs.writeFileSync(path.join(outDir, "results.json"), JSON.stringify(results, null, 2));
  console.log(`${results.filter((r) => r.ok).length}/${results.length} passed`);
}
