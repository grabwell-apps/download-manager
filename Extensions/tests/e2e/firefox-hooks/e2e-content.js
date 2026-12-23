// Test copy only (see e2e-background.js): passes the test page's requests to the extension and the answers back.
// "popup" sends exactly what the popup's "Explore this site…" button sends for this tab.
window.addEventListener("message", (event) => {
  if (event.source !== window || !event.data || !event.data.e2e) return;
  const { e2e, id, ...rest } = event.data;
  const message = e2e === "popup"
    ? { type: "send-grab", tab: { url: location.href, title: document.title, incognito: browser.extension.inIncognitoContext } }
    : { type: "e2e-" + e2e, ...rest };
  browser.runtime.sendMessage(message).then(
    (reply) => window.postMessage({ e2eReply: id, reply }, "*"),
    (error) => window.postMessage({ e2eReply: id, reply: { ok: false, error: String(error && error.message || error) } }, "*"));
});
