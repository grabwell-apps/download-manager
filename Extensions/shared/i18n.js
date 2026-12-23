// The extension's text in the browser's language, from _locales/<lang>/messages.json (source: Extensions/_locales).
// Loaded by the background script, the popup, the options page and both content scripts. It may be loaded more
// than once in one page (two content-script groups list it), so it only declares functions.
// scripts/build-extensions.py fills {APP_NAME} in the messages from branding.env.
"use strict";

/** The message `id` with its placeholders filled from `subs`; the id itself when there is no such message. */
function t(id, ...subs) {
  let text = "";
  try {
    text = (globalThis.browser ?? globalThis.chrome).i18n.getMessage(id, subs.map(String));
  } catch {
    // No i18n API here, or the extension was reloaded and this content script is orphaned.
  }
  return text || id;
}

/** The browser's interface language ("en-US", "pt-BR"), or "en". */
function uiLanguage() {
  try {
    return (globalThis.browser ?? globalThis.chrome).i18n.getUILanguage() || "en";
  } catch {
    return "en";
  }
}

/** "rtl" or "ltr" for the browser's interface language. */
function textDirection() {
  let dir = "";
  try {
    dir = (globalThis.browser ?? globalThis.chrome).i18n.getMessage("@@bidi_dir");
  } catch {}
  if (dir === "rtl" || dir === "ltr") return dir;
  return ["ar", "he", "fa"].includes(uiLanguage().toLowerCase().split(/[-_]/)[0]) ? "rtl" : "ltr";
}

/** Fills elements marked data-i18n (text), data-i18n-title, data-i18n-placeholder and data-i18n-aria-label, and sets
 *  the page's language and direction. */
function localizePage(root = document) {
  for (const el of root.querySelectorAll("[data-i18n]")) el.textContent = t(el.dataset.i18n);
  for (const [attribute, target] of [["data-i18n-title", "title"], ["data-i18n-placeholder", "placeholder"],
    ["data-i18n-aria-label", "aria-label"]]) {
    for (const el of root.querySelectorAll(`[${attribute}]`)) el.setAttribute(target, t(el.getAttribute(attribute)));
  }
  if (root === document) {
    document.documentElement.lang = uiLanguage();
    document.documentElement.dir = textDirection();
  }
}
