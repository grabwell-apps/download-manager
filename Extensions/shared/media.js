// Content script: a "Download" button over video and audio players.
// Drawn inside the page in a closed shadow root, so page styles can't change it and page scripts can't read it.
// It offers the player's own file when it plays an ordinary web address, otherwise the media files the
// background script saw this tab load. Players that stream in pieces (blob: sources with no whole file)
// and DRM-protected players get an explanation instead of a download. A video with a cover image (its poster, or the
// page's og:image on Instagram and Facebook) also gets a "Download the cover image" row, sent as an ordinary link.
(() => {
  "use strict";
  if (globalThis.__downloadButtonLoaded) return;
  globalThis.__downloadButtonLoaded = true;

  const api = globalThis.browser ?? globalThis.chrome;
  const MIN_WIDTH = 200;
  const MIN_HEIGHT = 110;
  const MEDIA_NAME = /\.(mp4|m4v|webm|mov|mkv|ogv|mp3|m4a|aac|oga|ogg|opus|flac|wav)$/i;
  const MIME_EXT = { "video/mp4": "mp4", "video/webm": "webm", "video/quicktime": "mov", "video/ogg": "ogv",
    "audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/aac": "aac", "audio/ogg": "ogg", "audio/webm": "webm",
    "audio/flac": "flac", "audio/wav": "wav" };

  let enabled = false;
  let mini = false;
  let kinds = { VIDEO: true, AUDIO: true };
  let minSeconds = 0;
  let hideDRM = false;
  let host, button, label, menu, target, hideTimer, lastMove = 0;

  // ---------- Settings ----------

  // Sites (example.com covers its subdomains) and address patterns with * (as in link-keys.js).
  function siteExcluded(text) {
    const here = location.hostname.toLowerCase();
    return String(text || "").split(/[\s,;]+/).some((s) => {
      s = s.trim();
      if (!s) return false;
      if (s.includes("*") && !/^\*\.[^*]+$/.test(s)) {
        const re = new RegExp("^" + s.split("*").map((p) => p.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*") + "$", "i");
        return re.test(location.href) || (!/^[a-z][a-z0-9+.-]*:\/\//i.test(s) && re.test(location.href.replace(/^[a-z][a-z0-9+.-]*:\/\//i, "")));
      }
      s = s.toLowerCase().replace(/^[a-z]+:\/\//, "").replace(/\/.*$/, "").replace(/^\*\./, "").replace(/^www\./, "");
      return s && (here === s || here.endsWith("." + s));
    });
  }

  async function readSettings() {
    try {
      const s = await api.storage.local.get(["mediaButton", "mediaButtonMini", "mediaButtonVideo", "mediaButtonAudio",
        "mediaMinSeconds", "excludedSites", "mediaButtonHideDRM"]);
      hideDRM = s.mediaButtonHideDRM === true;
      enabled = s.mediaButton !== false && !siteExcluded(s.excludedSites);
      mini = s.mediaButtonMini === true;
      kinds = { VIDEO: s.mediaButtonVideo !== false, AUDIO: s.mediaButtonAudio !== false };
      minSeconds = Math.max(0, Number(s.mediaMinSeconds) || 0);
      if (host) host.classList.toggle("mini", mini);
    } catch {
      enabled = false; // extension reloaded: this old content script is orphaned
    }
    if (!enabled) hide(true);
  }
  readSettings();
  api.storage.onChanged.addListener(readSettings);

  // ---------- Finding players ----------

  function visibleRect(el) {
    const r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0 ? r : null;
  }

  function playerAt(x, y) {
    for (const el of document.querySelectorAll("video, audio")) {
      if (el.tagName === "AUDIO" && !el.controls) continue;
      if (!wanted(el)) continue;
      if (hideDRM && el.mediaKeys) continue; // protected: no button at all, as the user asked
      const r = visibleRect(el);
      if (!r || x < r.left || x > r.right || y < r.top || y > r.bottom) continue;
      if (el.tagName === "VIDEO" && (r.width < MIN_WIDTH || r.height < MIN_HEIGHT)) continue;
      return el;
    }
    return null;
  }

  /** The settings allow a button on this player: its kind is on, and it isn't shorter than the minimum. */
  function wanted(el) {
    if (!kinds[el.tagName]) return false;
    const length = el.duration;
    return !(minSeconds > 0 && Number.isFinite(length) && length > 0 && length < minSeconds);
  }

  function isWeb(url) {
    return /^https?:\/\//i.test(url || "");
  }

  /** The player's own sources that are ordinary web addresses. */
  function directSources(el) {
    const urls = [el.currentSrc, el.src, ...[...el.querySelectorAll("source[src]")].map((s) => s.src)];
    return [...new Set(urls.filter(isWeb))].map((url) => ({ url, mime: "" }));
  }

  /** A file name from the page title when the address has no proper media name (e.g. ".../play?id=3"). */
  function suggestedName(item) {
    let name = "";
    try {
      name = decodeURIComponent(new URL(item.url).pathname.split("/").pop() || "");
    } catch {}
    if (MEDIA_NAME.test(name)) return undefined;
    const ext = MIME_EXT[(item.mime || "").split(";")[0].trim().toLowerCase()];
    const title = document.title.replace(/[\\/:*?"<>|\u0000-\u001f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, 120);
    return ext && title ? `${title}.${ext}` : undefined;
  }

  // ---------- The button ----------

  function build() {
    host = document.createElement("div");
    host.style.cssText = "all: initial; position: fixed; z-index: 2147483647; top: 0; left: 0; display: none;";
    host.dir = textDirection();
    const root = host.attachShadow({ mode: "closed" });
    root.innerHTML = `
      <style>
        :host { all: initial; }
        :host(.mini) button { padding: 7px; border-radius: 50%; }
        :host(.mini) .label { display: none; }
        .wrap { font: 600 12px/1 -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif;
                display: flex; flex-direction: column; align-items: flex-end; }
        /* The button sits at the player's top right edge in either direction; the menu lines up under it. */
        :host([dir="rtl"]) .wrap { align-items: flex-start; }
        button {
          all: unset; box-sizing: border-box; display: inline-flex; align-items: center; gap: 6px; cursor: pointer;
          padding: 7px 10px 7px 8px; border-radius: 8px; color: #fff; background: rgba(20, 22, 28, 0.82);
          box-shadow: 0 1px 4px rgba(0,0,0,.35); backdrop-filter: blur(6px); -webkit-backdrop-filter: blur(6px);
          font: inherit; white-space: nowrap; transition: background .12s;
        }
        button:hover { background: rgba(26, 110, 245, 0.95); }
        button:focus-visible { outline: 2px solid #8fb8ff; outline-offset: 2px; }
        svg { width: 14px; height: 14px; flex: none; }
        .menu {
          margin-top: 4px; min-width: 240px; max-width: 420px; padding: 4px; border-radius: 8px; color: #fff;
          background: rgba(20, 22, 28, 0.94); box-shadow: 0 4px 16px rgba(0,0,0,.4);
        }
        .menu[hidden] { display: none; }
        .item { all: unset; box-sizing: border-box; display: block; width: 100%; padding: 7px 8px; border-radius: 6px; cursor: pointer; }
        .item:hover, .item:focus-visible { background: rgba(26, 110, 245, 0.95); }
        .name { display: block; font-weight: 600; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
        .meta { display: block; margin-top: 3px; font-weight: 400; opacity: .75; }
        .note { padding: 8px; font-weight: 400; line-height: 1.4; }
      </style>
      <div class="wrap">
        <button type="button" part="button">
          <svg viewBox="0 0 16 16" aria-hidden="true"><path fill="currentColor" d="M7.25 1.5h1.5v7.19l2.47-2.47 1.06 1.06L8 11.56 3.72 7.28l1.06-1.06 2.47 2.47V1.5zM2.5 13h11v1.5h-11z"/></svg>
          <span class="label"></span>
        </button>
        <div class="menu" role="menu" hidden></div>
      </div>`;
    button = root.querySelector("button");
    label = root.querySelector(".label");
    host.classList.toggle("mini", mini);
    menu = root.querySelector(".menu");
    button.addEventListener("click", onClick);
    // The menu widens the button's box: place it again so it stays on the player.
    if (typeof ResizeObserver === "function") new ResizeObserver(() => place()).observe(host);
    host.addEventListener("pointerenter", () => clearTimeout(hideTimer));
    host.addEventListener("pointerleave", () => scheduleHide());
  }

  function parentForHost() {
    return document.fullscreenElement || document.documentElement;
  }

  function place() {
    if (!host || !target) return;
    const r = visibleRect(target);
    if (!r) return hide(true);
    const width = host.offsetWidth || 120;
    host.style.top = `${Math.max(4, r.top + 10)}px`;
    host.style.left = `${Math.max(4, Math.min(r.right - width - 10, window.innerWidth - width - 4))}px`;
  }

  function show(el) {
    if (!host) build();
    if (host.parentNode !== parentForHost()) parentForHost().appendChild(host);
    clearTimeout(hideTimer);
    if (target !== el) {
      target = el;
      menu.hidden = true;
      menu.textContent = "";
      label.textContent = el.tagName === "AUDIO" ? t("playerDownloadAudio") : t("playerDownloadVideo");
      button.title = label.textContent;
    }
    host.style.display = "block";
    place();
  }

  function hide(now) {
    clearTimeout(hideTimer);
    if (!host) return;
    if (now) {
      host.style.display = "none";
      target = null;
    } else scheduleHide();
  }

  function scheduleHide() {
    clearTimeout(hideTimer);
    hideTimer = setTimeout(() => hide(true), 1200);
  }

  /** An explanation in the menu, followed by the cover image row when there is one. */
  function note(text, cover) {
    menu.hidden = false;
    menu.textContent = "";
    const p = document.createElement("div");
    p.className = "note";
    p.textContent = text;
    menu.appendChild(p);
    if (cover) menu.appendChild(coverRow(cover));
  }

  function formatSize(bytes) {
    if (!bytes) return "";
    const units = ["sizeBytes", "sizeKB", "sizeMB", "sizeGB"];
    let i = 0;
    while (bytes >= 1000 && i < units.length - 1) {
      bytes /= 1000;
      i++;
    }
    return t(units[i], bytes.toFixed(i ? 1 : 0));
  }

  function send(items, quality) {
    const offer = items[0] && items[0].offer;
    return deliver({
      type: "send-media",
      kind: offer === "stream" ? "stream" : offer === "page" ? "page-video" : "media",
      quality,
      frameURL: location.href,
      items: items.map((i) => ({ url: i.url, mime: i.mime || undefined, size: i.size || undefined,
        fileName: i.offer === "file" || !i.offer ? suggestedName(i) : undefined })),
    });
  }

  /** The cover image goes as an ordinary link (as a right-click "Download Link" would), with this frame as the page. */
  function sendCover(url) {
    return deliver({ type: "send-link", url, text: "", frameURL: location.href });
  }

  /** The video's cover image (its poster, or the page's og:image on some sites), or "". */
  function coverOf(el) {
    if (!el || el.tagName !== "VIDEO") return "";
    const og = document.querySelector('meta[property="og:image"]');
    return MediaMatch.coverImage(el.getAttribute("poster"), og && og.getAttribute("content"), location.href, document.baseURI);
  }

  function coverRow(url) {
    const row = document.createElement("button");
    row.className = "item";
    row.setAttribute("role", "menuitem");
    const name = document.createElement("span");
    name.className = "name";
    name.textContent = t("playerDownloadCover");
    const meta = document.createElement("span");
    meta.className = "meta";
    meta.textContent = new URL(url).hostname;
    row.append(name, meta);
    row.addEventListener("click", (e) => {
      e.stopPropagation();
      sendCover(url);
    });
    return row;
  }

  async function deliver(message) {
    label.textContent = t("playerSending");
    menu.hidden = true;
    let reply;
    try {
      reply = await api.runtime.sendMessage(message);
    } catch (error) {
      reply = { ok: false, error: String(error && error.message || error) };
    }
    if (reply && reply.ok) {
      label.textContent = t("playerSent");
      setTimeout(() => target && (label.textContent = target.tagName === "AUDIO" ? t("playerDownloadAudio") : t("playerDownloadVideo")), 2000);
    } else {
      label.textContent = t("playerNotSent");
      note(reply && reply.error ? reply.error : t("playerNoAnswer"));
    }
  }

  async function onClick(event) {
    event.preventDefault();
    event.stopPropagation();
    if (!target) return;
    if (!menu.hidden) {
      menu.hidden = true;
      return;
    }
    // With a cover image there is always a menu (the media, then the cover), so nothing is sent straight away.
    const cover = coverOf(target);
    if (target.mediaKeys) {
      return note(t("playerDRM"), cover);
    }
    const direct = directSources(target);
    if (direct.length === 1 && !cover) return send(direct);
    let seen = [];
    if (direct.length !== 1) {
      try {
        seen = (await api.runtime.sendMessage({ type: "media-candidates" })) || [];
      } catch {}
    }
    const kind = target.tagName === "AUDIO" ? "audio" : "video";
    const candidates = direct.length === 1
      ? direct
      : direct.length
        ? direct.map((d) => (MediaMatch.streamFormat(d) ? { ...d, offer: "stream" } : d))
        : MediaMatch.offers(kind, target.currentSrc, seen, location.href);
    if (!candidates.length) {
      return note(
        String(target.currentSrc || "").startsWith("blob:")
          ? t("playerStreamsInPieces")
          : t("playerNoMediaYet"),
        cover
      );
    }
    if (candidates.length === 1 && !cover) {
      const only = candidates[0];
      return only.offer === "stream" || only.offer === "page" ? chooseQuality(only) : send(candidates);
    }
    menu.hidden = false;
    menu.textContent = "";
    // Streams and the page first (best first), then files, newest first.
    const ordered = [...candidates.filter((c) => c.offer === "stream" || c.offer === "page"),
      ...candidates.filter((c) => c.offer !== "stream" && c.offer !== "page").reverse()];
    for (const item of ordered) {
      const row = document.createElement("button");
      row.className = "item";
      row.setAttribute("role", "menuitem");
      const name = document.createElement("span");
      name.className = "name";
      const meta = document.createElement("span");
      meta.className = "meta";
      if (item.offer === "page") {
        name.textContent = t("playerFindOnPage");
        meta.textContent = t("playerChooseQualityInApp");
      } else if (item.offer === "stream") {
        name.textContent = item.stream === "dash" ? t("playerStreamDASH") : t("playerStreamHLS");
        meta.textContent = t("playerChooseQualityInAppHost", new URL(item.url).hostname);
      } else {
        try {
          name.textContent = decodeURIComponent(new URL(item.url).pathname.split("/").pop()) || item.url;
        } catch {
          name.textContent = item.url;
        }
        meta.textContent = [item.mime, formatSize(item.size), new URL(item.url).hostname].filter(Boolean).join(" · ");
      }
      row.append(name, meta);
      row.addEventListener("click", (e) => {
        e.stopPropagation();
        if (item.offer === "stream" || item.offer === "page") chooseQuality(item);
        else send([item]);
      });
      menu.appendChild(row);
    }
    if (cover) menu.appendChild(coverRow(cover));
    menu.firstElementChild && menu.firstElementChild.focus();
  }

  /** For a stream or a page: the qualities, in the menu. A page's are typical heights (the app picks the nearest). */
  async function chooseQuality(item) {
    let qualities = { heights: MediaMatch.PRESET_HEIGHTS, audio: true };
    if (item.offer === "stream") {
      try {
        const listed = await api.runtime.sendMessage({ type: "stream-qualities", url: item.url, format: item.stream });
        qualities = listed || { heights: [], audio: false };
      } catch {}
    }
    const kind = target && target.tagName === "AUDIO" ? "audio" : "video";
    menu.hidden = false;
    menu.textContent = "";
    for (const row of MediaMatch.qualityRows(qualities, kind)) {
      const button = document.createElement("button");
      button.className = "item";
      button.setAttribute("role", "menuitem");
      const name = document.createElement("span");
      name.className = "name";
      name.textContent = row.label;
      button.append(name);
      if (row.quality.ask) {
        const meta = document.createElement("span");
        meta.className = "meta";
        meta.textContent = t("playerChooseInAppWithSizes");
        button.append(meta);
      }
      button.addEventListener("click", (e) => {
        e.stopPropagation();
        send([item], row.quality);
      });
      menu.appendChild(button);
    }
    menu.firstElementChild && menu.firstElementChild.focus();
  }

  // ---------- Events ----------

  document.addEventListener(
    "pointermove",
    (e) => {
      if (!enabled || e.timeStamp - lastMove < 80) return;
      lastMove = e.timeStamp;
      if (host && e.composedPath().includes(host)) return;
      const el = playerAt(e.clientX, e.clientY);
      if (el) show(el);
      else if (target) scheduleHide();
    },
    { capture: true, passive: true }
  );
  window.addEventListener("scroll", place, { capture: true, passive: true });
  window.addEventListener("resize", place, { passive: true });
  document.addEventListener("fullscreenchange", () => target && show(target));
})();
