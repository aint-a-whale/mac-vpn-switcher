const traceUrl = "https://www.cloudflare.com/cdn-cgi/trace";
const refreshAlarm = "network-country";
const countryNames = new Intl.DisplayNames(chrome.i18n.getUILanguage(), { type: "region" });
let pendingCheck;

async function updateBadge() {
  let code = "?";
  let title = "Network country unavailable · Click to retry";
  let color = "#545C66";

  try {
    const response = await fetch(traceUrl, {
      cache: "no-store",
      credentials: "omit",
      redirect: "error",
      signal: AbortSignal.timeout(8000),
    });
    if (!response.ok) throw new Error("Country lookup failed");

    // loc is the visitor country. colo is the Cloudflare data center.
    const match = /^loc=([A-Z]{2})\r?$/m.exec(await response.text());
    if (!match || ["XX", "ZZ"].includes(match[1])) throw new Error("No country reported");

    const country = countryNames.of(match[1]);
    code = match[1];
    title = `Network exit: ${country} (${code}) · Click to refresh`;
    color = "#226347";
  } catch {
    // Replace the previous location when a disconnected route cannot be checked.
  }

  await Promise.all([
    chrome.action.setBadgeText({ text: code }),
    chrome.action.setBadgeBackgroundColor({ color }),
    chrome.action.setTitle({ title }),
  ]);
}

function refresh() {
  pendingCheck ??= updateBadge().finally(() => { pendingCheck = undefined; });
  return pendingCheck;
}

async function ensureAlarm() {
  if (!await chrome.alarms.get(refreshAlarm)) {
    await chrome.alarms.create(refreshAlarm, { periodInMinutes: 1 });
  }
}

chrome.runtime.onInstalled.addListener(refresh);
chrome.runtime.onStartup.addListener(refresh);
chrome.action.onClicked.addListener(refresh);
chrome.alarms.onAlarm.addListener(({ name }) => {
  if (name === refreshAlarm) refresh();
});

// Chrome can clear alarms on restart. Check whenever the worker starts.
ensureAlarm();
