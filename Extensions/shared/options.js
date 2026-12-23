"use strict";

localizePage();
document.title = t("optionsPageTitle");

const fields = ["capture", "captureTypes", "minSizeKB", "excludedSites", "capturePrivate", "sendCookies", "mediaButton",
  "mediaButtonMini", "mediaButtonVideo", "mediaButtonAudio", "mediaMinSeconds", "forceKey", "skipKey", "selectionPanel", "menuLink", "menuMedia", "menuSelection", "menuPage", "menuPageVideo", "menuGrab",
  "forceKeyHold", "forceKeySkipsPages", "selectionPanelSites", "selectionPanelMini", "mediaButtonHideDRM"];
let savedTimer;

async function load() {
  const settings = await loadSettings();
  for (const key of fields) {
    const el = document.getElementById(key);
    if (el.type === "checkbox") el.checked = !!settings[key];
    else el.value = settings[key];
  }
}

async function save() {
  const changes = {};
  for (const key of fields) {
    const el = document.getElementById(key);
    if (el.type === "checkbox") changes[key] = el.checked;
    else if (el.type === "number") changes[key] = Math.max(0, Math.floor(Number(el.value) || 0));
    else changes[key] = el.value;
  }
  changes.captureTypes = parseTypes(changes.captureTypes).join(" ");
  changes.excludedSites = cleanExclusions(changes.excludedSites);
  changes.selectionPanelSites = cleanExclusions(changes.selectionPanelSites);
  if (changes.forceKey !== "none" && changes.forceKey === changes.skipKey) changes.skipKey = "none"; // one key, one meaning
  await saveSettings(changes);
  const saved = document.getElementById("saved");
  saved.hidden = false;
  clearTimeout(savedTimer);
  savedTimer = setTimeout(() => (saved.hidden = true), 1500);
}

for (const key of fields) document.getElementById(key).addEventListener("change", () => save().then(load));
for (const button of document.querySelectorAll("[data-restore]")) {
  button.addEventListener("click", async () => {
    const key = button.dataset.restore;
    await saveSettings({ [key]: DEFAULT_SETTINGS[key] });
    await load();
  });
}
if (!CAN_CAPTURE) {
  // Safari: only the settings that apply there.
  document.getElementById("noCapture").hidden = false;
  for (const id of ["capture", "captureTypes", "minSizeKB", "capturePrivate"]) document.getElementById(id).closest("label").hidden = true;
  document.getElementById("skipKeyField").hidden = true;
  document.getElementById("forceKeyHoldField").hidden = true;
  for (const b of document.querySelectorAll("[data-restore=captureTypes]")) b.hidden = true;
}
load();
