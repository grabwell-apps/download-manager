// Test copy only: scripts/e2e-firefox.sh adds this to the Firefox extension it installs for the test, never to the
// built extension. Firefox's automation can't click menus or open extension pages, so the test page asks for the
// commands here and they run through the extension's own code (handleMenu, sendGrab, saveSettings).
browser.runtime.onMessage.addListener((message, sender) => {
  if (!message || sender.id !== browser.runtime.id || !sender.tab || !String(message.type).startsWith("e2e-")) return;
  if (message.type === "e2e-menu") return handleMenu({ menuItemId: message.menuItemId, pageUrl: sender.tab.url }, sender.tab);
  if (message.type === "e2e-settings") return saveSettings(message.changes).then(() => ({ ok: true }));
  if (message.type === "e2e-grab-url") return sendGrab({ url: message.url });
});
