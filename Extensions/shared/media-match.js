// Which files the player button may offer. Loaded before media.js; kept separate so it can be unit-tested.
"use strict";

globalThis.MediaMatch = Object.freeze({
  // Files smaller than this are interface sounds, previews and the like, not the thing being played.
  MIN_BYTES: 200 * 1024,

  VIDEO_NAME: /\.(mp4|m4v|webm|mov|mkv|ogv)(?:$|[?#])/i,
  AUDIO_NAME: /\.(mp3|m4a|aac|oga|ogg|opus|flac|wav)(?:$|[?#])/i,

  /** "video", "audio" or "" for a file the tab loaded. */
  kindOf(item) {
    const mime = String(item.mime || "").toLowerCase();
    if (mime.startsWith("video/")) return "video";
    if (mime.startsWith("audio/")) return "audio";
    let path = "";
    try {
      path = new URL(item.url).pathname;
    } catch {}
    if (this.VIDEO_NAME.test(path)) return "video";
    if (this.AUDIO_NAME.test(path)) return "audio";
    return "";
  },

  STREAM_NAME: /\.(m3u8|mpd)(?:$|[?#])/i,

  /** "hls", "dash" or "" for a response: stream playlists and manifests by type or name. */
  streamFormat(item) {
    const mime = String(item.mime || "").toLowerCase();
    if (/mpegurl/.test(mime)) return "hls";
    if (/dash\+xml/.test(mime)) return "dash";
    let path = "";
    try {
      path = new URL(item.url).pathname;
    } catch {}
    const m = this.STREAM_NAME.exec(path);
    return m ? (m[1].toLowerCase() === "mpd" ? "dash" : "hls") : "";
  },

  /**
   * What the player button offers, best first:
   *  - streams (HLS/DASH) the tab loaded: the app reads them and asks for a quality;
   *  - whole files that can be the player's own (see `fallback`);
   *  - for players fed from blob: with no stream seen (YouTube and other sites that assemble the video in
   *    the page), the page itself: the app finds the video there with its video tools.
   */
  offers(playerKind, playerSource, seen, pageURL) {
    const list = seen || [];
    const streams = list.filter((i) => i.stream);
    const files = this.fallback(playerKind, playerSource, list.filter((i) => !i.stream));
    const out = [...streams.map((s) => ({ ...s, offer: "stream" })), ...files.map((f) => ({ ...f, offer: "file" }))];
    if (String(playerSource || "").startsWith("blob:") && !streams.length && /^https?:\/\//i.test(pageURL || "")) {
      out.push({ url: pageURL, offer: "page" });
    }
    return out;
  },

  /** Sites whose video players usually have no poster, where the page's og:image is the video's cover instead. */
  COVER_FROM_PAGE_SITES: ["instagram.com", "facebook.com"],

  /**
   * The address of a video's cover image for the player button's "Download the cover image" row, or "".
   * poster: the <video>'s poster attribute (may be relative). ogImage: the page's <meta property="og:image">
   * content, used only on the sites above (and their subdomains) when the video has no usable poster.
   * pageURL: the frame's address (decides the site). baseURL: what relative addresses resolve against.
   * Only http(s) addresses are offered: never data: or blob:.
   */
  coverImage(poster, ogImage, pageURL, baseURL = pageURL) {
    const web = (value) => {
      const text = String(value || "").trim();
      if (!text) return "";
      try {
        const u = new URL(text, baseURL || undefined);
        return (u.protocol === "http:" || u.protocol === "https:") && u.hostname ? u.href : "";
      } catch {
        return "";
      }
    };
    const fromPoster = web(poster);
    if (fromPoster) return fromPoster;
    let host = "";
    try {
      host = new URL(pageURL).hostname.toLowerCase();
    } catch {}
    const listed = this.COVER_FROM_PAGE_SITES.some((s) => host === s || host.endsWith("." + s));
    return listed ? web(ogImage) : "";
  },

  /** Heights offered for a page video, where the qualities aren't known until the app reads the page. */
  PRESET_HEIGHTS: [1080, 720, 480, 360],

  /**
   * The qualities a stream's playlist (HLS) or manifest (DASH) lists: video heights, best first, and
   * whether a separate audio track exists. Returns null when the text lists none (e.g. a single-quality playlist).
   */
  streamQualities(text, format) {
    text = String(text || "");
    let heights = [];
    let audio = false;
    if (format === "dash") {
      for (const m of text.matchAll(/<Representation\b[^>]*?\bheight="(\d+)"/g)) heights.push(Number(m[1]));
      audio = /mimeType="audio\//.test(text) || /contentType="audio"/.test(text);
    } else {
      for (const m of text.matchAll(/#EXT-X-STREAM-INF:[^\n]*?RESOLUTION=\d+x(\d+)/g)) heights.push(Number(m[1]));
      audio = /#EXT-X-MEDIA:[^\n]*TYPE=AUDIO/.test(text);
    }
    heights = [...new Set(heights.filter((h) => h > 0))].sort((a, b) => b - a);
    return heights.length ? { heights, audio } : null;
  },

  /** The rows of the quality menu: [{ label, quality }], best first, ending with "Other qualities…". */
  qualityRows(qualities, kind) {
    const rows = [{ label: t("qualityBest"), quality: {} }];
    if (kind !== "audio") for (const h of qualities.heights) rows.push({ label: t("qualityHeight", h), quality: { height: h } });
    if (qualities.audio || kind === "audio") rows.push({ label: t("qualityAudioOnly"), quality: { audioOnly: true } });
    rows.push({ label: t("qualityOther"), quality: { ask: true } });
    return rows;
  },

  /**
   * Files the tab loaded that could be what this player shows.
   * playerKind: "video" or "audio". playerSource: the element's currentSrc.
   * A player fed from blob: (adaptive streaming) assembles its media from pieces, so no whole file the tab
   * loaded is its content: nothing is offered. Otherwise only files of the player's kind that aren't tiny.
   */
  fallback(playerKind, playerSource, seen) {
    if (String(playerSource || "").startsWith("blob:")) return [];
    return (seen || []).filter((item) => this.kindOf(item) === playerKind && !(item.size > 0 && item.size < this.MIN_BYTES));
  },
});
