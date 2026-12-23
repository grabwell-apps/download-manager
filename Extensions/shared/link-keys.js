// Content script: modifier-clicks on links, and a "Download N links" panel next to a selection with links.
// Drawn inside the page in a closed shadow root, so page styles can't change it and page scripts can't read it.
"use strict";

// The decisions, kept free of the page so the tests can run them.
const LinkKeys = {
  /** "alt", "alt+shift", "ctrl+alt" or "" for the modifiers held during a click (⌘ clicks are the browser's). */
  combo(e) {
    if (e.metaKey) return "";
    const parts = [];
    if (e.ctrlKey) parts.push("ctrl");
    if (e.altKey) parts.push("alt");
    if (e.shiftKey) parts.push("shift");
    return parts.join("+");
  },

  /** "force" (send to the app), "skip" (the browser downloads it) or "" (an ordinary click). */
  action(e, settings) {
    if (e.button !== 0) return "";
    const combo = LinkKeys.combo(e);
    if (!combo) return "";
    if (settings.forceKey && settings.forceKey !== "none" && combo === settings.forceKey) return "force";
    if (settings.skipKey && settings.skipKey !== "none" && combo === settings.skipKey) return "skip";
    return "";
  },

  isLink(href) {
    return /^(https?|ftp):\/\//i.test(href || "");
  },

  /** Whether a page address is in a list of sites (example.com covers its subdomains) and address patterns (with *). */
  listed(href, text) {
    let host = "";
    try {
      host = new URL(href).hostname.toLowerCase();
    } catch {}
    return String(text || "").split(/[\s,;]+/).some((line) => {
      line = line.trim();
      if (!line) return false;
      if (line.includes("*") && !/^\*\.[^*]+$/.test(line)) {
        const re = new RegExp("^" + line.split("*").map((p) => p.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*") + "$", "i");
        return re.test(href) || (!/^[a-z][a-z0-9+.-]*:\/\//i.test(line) && re.test(String(href).replace(/^[a-z][a-z0-9+.-]*:\/\//i, "")));
      }
      const s = line.toLowerCase().replace(/^[a-z]+:\/\//, "").replace(/\/.*$/, "").replace(/^\*\./, "").replace(/^www\./, "");
      return !!s && (host === s || host.endsWith("." + s));
    });
  },

  /** Links the force key leaves to the browser when asked to: pages, pictures and scripts. */
  isPageImageOrScript(href) {
    let path = "";
    try {
      path = new URL(href).pathname.toLowerCase();
    } catch {
      return false;
    }
    if (path === "" || path.endsWith("/")) return true;
    const m = /\.([a-z0-9]{1,6})$/.exec(path);
    return !!m && ["html", "htm", "shtml", "xhtml", "php", "asp", "aspx", "jsp", "cfm", "jpg", "jpeg", "png", "gif", "webp",
      "svg", "bmp", "ico", "avif", "js", "mjs", "css"].includes(m[1]);
  },
};

if (typeof window !== "undefined" && typeof document !== "undefined" && !globalThis.__linkKeysLoaded) {
  globalThis.__linkKeysLoaded = true;
  (() => {
    const api = globalThis.browser ?? globalThis.chrome;
    let settings = { forceKey: "alt", skipKey: "alt+shift", selectionPanel: true, excludedSites: "", forceKeyHold: true,
      forceKeySkipsPages: false, selectionPanelSites: "", selectionPanelMini: false };

    function siteExcluded(text) {
      return LinkKeys.listed(location.href, text);
    }

    /** The selection button is on here: switched on, this page isn't left alone, and it's a chosen site if any are. */
    function panelWanted() {
      return settings.selectionPanel && !siteExcluded(settings.excludedSites)
        && (!String(settings.selectionPanelSites || "").trim() || LinkKeys.listed(location.href, settings.selectionPanelSites));
    }

    async function readSettings() {
      try {
        const s = await api.storage.local.get(["forceKey", "skipKey", "selectionPanel", "excludedSites", "forceKeyHold",
          "forceKeySkipsPages", "selectionPanelSites", "selectionPanelMini"]);
        settings = { ...settings, ...s };
        if (host) host.classList.toggle("mini", !!settings.selectionPanelMini);
        // Safari can't download a link for the extension; an ordinary click already leaves it to Safari.
        if (String(api.runtime.getURL("")).startsWith("safari-web-extension:")) settings.skipKey = "none";
      } catch {
        settings = { forceKey: "none", skipKey: "none", selectionPanel: false }; // extension reloaded: stay out of the way
      }
      if (!panelWanted()) hidePanel();
    }
    readSettings();
    api.storage.onChanged.addListener(readSettings);

    function send(message) {
      try {
        return api.runtime.sendMessage(message);
      } catch {
        return Promise.resolve();
      }
    }

    // ---------- Modifier clicks ----------

    document.addEventListener(
      "click",
      (e) => {
        const action = LinkKeys.action(e, settings);
        if (!action || siteExcluded(settings.excludedSites)) return;
        const a = e.target instanceof Element ? e.target.closest("a[href], area[href]") : null;
        if (!a || !LinkKeys.isLink(a.href)) return;
        if (action === "force" && settings.forceKeySkipsPages && LinkKeys.isPageImageOrScript(a.href)) return;
        e.preventDefault();
        e.stopImmediatePropagation();
        const text = String(a.textContent || a.title || "").replace(/\s+/g, " ").trim().slice(0, 200);
        send(action === "force" ? { type: "send-link", url: a.href, text, frameURL: location.href }
                                : { type: "browser-download", url: a.href });
      },
      true
    );

    // Holding the force key: the next download that starts meanwhile goes to the app (the background script decides).
    let forceDown = false;
    function trackForce(e) {
      if (!settings.forceKeyHold || !settings.forceKey || settings.forceKey === "none") return;
      const down = e.type === "keydown" && LinkKeys.combo(e) === settings.forceKey;
      if (down === forceDown) return;
      forceDown = down;
      send({ type: "force-held", held: down });
    }
    document.addEventListener("keydown", trackForce, true);
    document.addEventListener("keyup", trackForce, true);
    addEventListener("blur", () => forceDown && trackForce({ type: "blur" }));

    // ---------- Selection panel ----------

    let host, button, timer, shownFor = [];

    function linksInSelection() {
      const selection = getSelection();
      if (!selection || selection.isCollapsed) return [];
      const seen = new Set();
      const out = [];
      const add = (a) => {
        if (!a || !LinkKeys.isLink(a.href) || seen.has(a.href)) return;
        seen.add(a.href);
        out.push({ url: a.href, text: String(a.textContent || "").replace(/\s+/g, " ").trim().slice(0, 200) });
      };
      for (let i = 0; i < selection.rangeCount; i++) {
        const range = selection.getRangeAt(i);
        let root = range.commonAncestorContainer;
        if (root.nodeType !== 1) root = root.parentElement;
        if (!root) continue;
        add(root.closest("a[href]"));
        for (const a of root.querySelectorAll("a[href]")) if (range.intersectsNode(a)) add(a);
      }
      return out;
    }

    function build() {
      host = document.createElement("div");
      host.style.cssText = "all: initial; position: fixed; z-index: 2147483647; top: 0; left: 0; display: none;";
      host.dir = textDirection();
      const root = host.attachShadow({ mode: "closed" });
      root.innerHTML = `
        <style>
          button {
            all: unset; box-sizing: border-box; display: inline-flex; align-items: center; gap: 6px; cursor: pointer;
            padding: 6px 10px 6px 8px; border-radius: 8px; color: #fff; background: rgba(20, 22, 28, 0.86);
            box-shadow: 0 1px 4px rgba(0,0,0,.35); font: 600 12px/1 -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
            white-space: nowrap;
          }
          button:hover { background: rgba(26, 110, 245, 0.95); }
          :host(.mini) button { padding: 7px; border-radius: 50%; }
          :host(.mini) span { display: none; }
          button:focus-visible { outline: 2px solid #8fb8ff; outline-offset: 2px; }
          svg { width: 13px; height: 13px; flex: none; }
        </style>
        <button type="button">
          <svg viewBox="0 0 16 16" aria-hidden="true"><path fill="currentColor" d="M7.25 1.5h1.5v7.19l2.47-2.47 1.06 1.06L8 11.56 3.72 7.28l1.06-1.06 2.47 2.47V1.5zM2.5 13h11v1.5h-11z"/></svg>
          <span></span>
        </button>`;
      button = root.querySelector("button");
      host.classList.toggle("mini", !!settings.selectionPanelMini);
      button.addEventListener("mousedown", (e) => e.preventDefault()); // keep the selection
      button.addEventListener("click", () => {
        const links = shownFor;
        hidePanel();
        send({ type: "send-selection-links", links, frameURL: location.href });
      });
      document.documentElement.appendChild(host);
    }

    function hidePanel() {
      if (host) host.style.display = "none";
      shownFor = [];
    }

    function showPanel() {
      if (!panelWanted()) return hidePanel();
      const links = linksInSelection();
      if (!links.length) return hidePanel();
      const selection = getSelection();
      const rect = selection.getRangeAt(selection.rangeCount - 1).getBoundingClientRect();
      if (!rect || (!rect.width && !rect.height)) return hidePanel();
      if (!host || !host.isConnected) build();
      shownFor = links;
      button.lastElementChild.textContent =
        links.length === 1 ? t("selectionDownloadLink") : t("selectionDownloadLinks", links.length);
      button.title = button.lastElementChild.textContent;
      button.setAttribute("aria-label", button.lastElementChild.textContent);
      host.style.display = "block";
      const width = host.offsetWidth || 200;
      const top = rect.bottom + 8 + 30 < innerHeight ? rect.bottom + 8 : Math.max(4, rect.top - 38);
      host.style.top = `${top}px`;
      host.style.left = `${Math.max(4, Math.min(rect.right - width, innerWidth - width - 4))}px`;
    }

    document.addEventListener("mouseup", (e) => {
      if (host && e.composedPath().includes(host)) return;
      clearTimeout(timer);
      timer = setTimeout(showPanel, 250);
    });
    document.addEventListener("selectionchange", () => {
      const selection = getSelection();
      if (!selection || selection.isCollapsed) hidePanel();
    });
    addEventListener("scroll", hidePanel, { passive: true, capture: true });
    document.addEventListener("keydown", (e) => e.key === "Escape" && hidePanel());
  })();
}

if (typeof module !== "undefined") module.exports = LinkKeys;
