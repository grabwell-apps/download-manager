"use strict";

const $ = (id) => document.getElementById(id);
localizePage();
for (const el of document.querySelectorAll("[data-brand]")) el.textContent = BRAND.appName;

async function currentTab() {
  const [tab] = await api.tabs.query({ active: true, currentWindow: true });
  return tab;
}

async function showStatus() {
  const reply = await sendToApp({ type: "ping" });
  $("dot").className = "dot " + (reply.ok ? "ok" : "bad");
  if (reply.ok) {
    $("status").textContent = reply.version
      ? t("popupConnectedVersion", reply.app || BRAND.appName, reply.version)
      : t("popupConnected", reply.app || BRAND.appName);
    $("help").hidden = true;
  } else {
    $("status").textContent = t("popupCannotReach");
    $("help").hidden = false;
    $("help").textContent = reply.unreachable
      ? (browserName() === "safari"
        ? t("popupHelpSafari")
        : t("popupHelpConnect"))
      : reply.error;
  }
}

async function showSettings() {
  const settings = await loadSettings();
  $("capture").checked = settings.capture;
  const { lastError, lastErrorAt } = await api.storage.local.get(["lastError", "lastErrorAt"]);
  if (lastError && Date.now() - (lastErrorAt || 0) < 10 * 60 * 1000) {
    $("lastError").hidden = false;
    $("lastError").textContent = lastError;
  }
  api.action.setBadgeText({ text: "" });

  const tab = await currentTab();
  const host = tab && isWebURL(tab.url) ? hostOf(tab.url).replace(/^www\./, "") : "";
  if (host) {
    $("siteRow").hidden = false;
    $("site").textContent = t("popupTakeOverOnSite", host);
    $("siteCapture").checked = !hostMatches(host, parseSites(settings.excludedSites));
    $("siteCapture").onchange = async () => {
      const current = await loadSettings();
      let sites = parseSites(current.excludedSites).filter((s) => !(host === s || host.endsWith("." + s)));
      if (!$("siteCapture").checked) sites.push(host);
      await saveSettings({ excludedSites: sites.join("\n") });
    };
  }
  $("pageLinks").disabled = !host;
  $("pageMedia").disabled = !host;
  $("grab").disabled = !host;
  if (!CAN_CAPTURE) {
    // Safari can't hand its downloads over: no take-over switches there.
    $("capture").closest("label").hidden = true;
    $("siteRow").hidden = true;
    $("skip").hidden = true;
  }
}

$("capture").onchange = () => saveSettings({ capture: $("capture").checked });

$("skip").onclick = async () => {
  await saveSettings({ skipUntil: Date.now() + 60 * 1000 });
  $("skip").textContent = t("popupSkipNextDone");
  $("skip").disabled = true;
};

$("pageLinks").onclick = async () => {
  const tab = await currentTab();
  $("pageLinks").disabled = true;
  $("pageLinks").textContent = t("popupSending");
  const reply = await api.runtime.sendMessage({ type: "send-page-links", tab });
  if (reply && reply.done) window.close();
  else {
    $("pageLinks").textContent = t("popupDownloadPageLinks");
    $("pageLinks").disabled = false;
    showSettings();
  }
};

$("grab").onclick = async () => {
  const tab = await currentTab();
  $("grab").disabled = true;
  $("grab").textContent = t("popupSending");
  const reply = await api.runtime.sendMessage({ type: "send-grab", tab });
  if (reply && reply.ok) window.close();
  else {
    $("grab").textContent = t("popupExploreSite");
    $("grab").disabled = false;
    showSettings();
  }
};

$("pageMedia").onclick = async () => {
  const tab = await currentTab();
  $("pageMedia").disabled = true;
  $("pageMedia").textContent = t("popupLookingForMedia");
  const reply = await api.runtime.sendMessage({ type: "send-page-media", tab });
  if (reply && reply.ok) window.close();
  else {
    $("pageMedia").textContent = t("popupDownloadPageMedia");
    $("pageMedia").disabled = false;
    showSettings();
  }
};

$("options").onclick = () => {
  api.runtime.openOptionsPage();
  window.close();
};

showStatus();
showSettings();
