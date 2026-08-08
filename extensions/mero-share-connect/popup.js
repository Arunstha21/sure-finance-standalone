const CONNECTION_KEY = "sureMeroShareConnection";
const CAPTURES_KEY = "sureMeroShareCaptures";

const elements = {
  setupSection: document.querySelector("#setup-section"),
  captureSection: document.querySelector("#capture-section"),
  sureUrl: document.querySelector("#sure-url"),
  pairingCode: document.querySelector("#pairing-code"),
  pairButton: document.querySelector("#pair-button"),
  connectionName: document.querySelector("#connection-name"),
  disconnectButton: document.querySelector("#disconnect-button"),
  boid: document.querySelector("#boid"),
  accountName: document.querySelector("#account-name"),
  captureButton: document.querySelector("#capture-button"),
  syncButton: document.querySelector("#sync-button"),
  completeCapture: document.querySelector("#complete-capture"),
  captureSummary: document.querySelector("#capture-summary"),
  accountsList: document.querySelector("#accounts-list"),
  status: document.querySelector("#status")
};

document.addEventListener("DOMContentLoaded", initialize);
elements.pairButton.addEventListener("click", pairExtension);
elements.disconnectButton.addEventListener("click", disconnect);
elements.captureButton.addEventListener("click", captureCurrentPage);
elements.syncButton.addEventListener("click", syncCapturedAccounts);
elements.boid.addEventListener("input", () => {
  elements.boid.value = elements.boid.value.replace(/\D/g, "").slice(0, 16);
});

async function initialize() {
  const { [CONNECTION_KEY]: connection } = await chrome.storage.local.get(CONNECTION_KEY);
  const defaultUrl = connection?.sureUrl || "http://localhost:3000";
  elements.sureUrl.value = defaultUrl;

  if (connection) {
    showConnected(connection);
  } else {
    showSetup();
  }
}

function showSetup() {
  elements.setupSection.hidden = false;
  elements.captureSection.hidden = true;
}

function showConnected(connection) {
  elements.setupSection.hidden = true;
  elements.captureSection.hidden = false;
  elements.connectionName.textContent = connection.connectionName || "Paired with Sure";
  refreshCapturedAccounts();
}

async function pairExtension() {
  setBusy(elements.pairButton, true);
  clearStatus();

  try {
    const sureUrl = normalizeSureUrl(elements.sureUrl.value);
    const pairingCode = elements.pairingCode.value.trim();
    if (!pairingCode) throw new Error("Paste the one-time pairing code from Sure.");

    const originPattern = `${new URL(sureUrl).origin}/*`;
    const granted = await chrome.permissions.request({ origins: [originPattern] });
    if (!granted) throw new Error("Allow access to your Sure server to pair this extension.");

    const response = await fetch(`${sureUrl}/api/v1/mero_share/pair`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pairing_code: pairingCode, extension_name: "Sure MeroShare Connect" })
    });
    const body = await jsonResponse(response);
    if (!response.ok) throw new Error(body.message || "Pairing failed.");

    const connection = {
      sureUrl,
      connectionToken: body.connection_token,
      connectionName: body.connection_name
    };
    await chrome.storage.local.set({ [CONNECTION_KEY]: connection });
    elements.pairingCode.value = "";
    showConnected(connection);
    setStatus("Extension paired. Open a MeroShare Portfolio or My WACC page to capture it.", "success");
  } catch (error) {
    setStatus(error.message || "Could not pair the extension.", "error");
  } finally {
    setBusy(elements.pairButton, false);
  }
}

async function disconnect() {
  await chrome.storage.local.remove([CONNECTION_KEY, CAPTURES_KEY]);
  elements.pairingCode.value = "";
  elements.accountsList.replaceChildren();
  showSetup();
  setStatus("Extension data was removed from this browser. Remove the connection in Sure to revoke its server token.", "success");
}

async function captureCurrentPage() {
  setBusy(elements.captureButton, true);
  clearStatus();

  try {
    const boid = normalizedBoid();
    const accountName = elements.accountName.value.trim() || `MeroShare DEMAT •••• ${boid.slice(-4)}`;
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    if (!tab?.id || !tab.url?.startsWith("https://meroshare.cdsc.com.np/")) {
      throw new Error("Open the relevant MeroShare Portfolio or My WACC page first.");
    }

    const capture = await chrome.tabs.sendMessage(tab.id, { type: "captureMeroSharePage" });
    if (!capture?.ok) throw new Error(capture?.error || "This page does not contain a supported MeroShare table yet.");

    const { [CAPTURES_KEY]: captures = {} } = await chrome.storage.local.get(CAPTURES_KEY);
    const existing = captures[boid] || {};
    const capturedData = capture.kind === "portfolio"
      ? { ...capture.data, complete: elements.completeCapture.checked }
      : capture.data;
    captures[boid] = {
      ...existing,
      name: accountName,
      [capture.kind]: capturedData,
      updatedAt: new Date().toISOString()
    };
    await chrome.storage.local.set({ [CAPTURES_KEY]: captures });
    if (capture.kind === "portfolio") elements.completeCapture.checked = false;

    elements.captureSummary.textContent = `${capture.kind === "portfolio" ? "Portfolio" : "My WACC"} captured for ${accountName}.`;
    await refreshCapturedAccounts();
    setStatus(`${capture.kind === "portfolio" ? "Portfolio" : "My WACC"} captured. Capture the other page before syncing for WACC values.`, "success");
  } catch (error) {
    setStatus(error.message || "Could not capture this page.", "error");
  } finally {
    setBusy(elements.captureButton, false);
  }
}

async function syncCapturedAccounts() {
  setBusy(elements.syncButton, true);
  clearStatus();

  try {
    const { [CONNECTION_KEY]: connection } = await chrome.storage.local.get(CONNECTION_KEY);
    const { [CAPTURES_KEY]: captures = {} } = await chrome.storage.local.get(CAPTURES_KEY);
    if (!connection?.connectionToken) throw new Error("Pair the extension with Sure first.");

    const accounts = Object.entries(captures)
      .filter(([, capture]) => capture.portfolio?.holdings?.length)
      .map(([boid, capture]) => buildImportAccount(boid, capture));

    if (!accounts.length) throw new Error("Capture at least one MeroShare Portfolio page before syncing.");

    const response = await fetch(`${connection.sureUrl}/api/v1/mero_share/imports`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-MeroShare-Connection": connection.connectionToken
      },
      body: JSON.stringify({ snapshot_at: new Date().toISOString(), accounts })
    });
    const body = await jsonResponse(response);
    if (!response.ok) throw new Error(body.message || "Sure could not import the captured portfolio.");

    setStatus(`Synced ${body.imported_accounts.length} DEMAT account${body.imported_accounts.length === 1 ? "" : "s"} to Sure.`, "success");
  } catch (error) {
    setStatus(error.message || "Could not sync captured accounts.", "error");
  } finally {
    setBusy(elements.syncButton, false);
  }
}

function buildImportAccount(boid, capture) {
  const waccByTicker = new Map((capture.wacc?.rows || []).map((row) => [row.ticker, row.wacc_rate]));
  const holdings = capture.portfolio.holdings.map((holding) => ({
    ...holding,
    wacc_rate: waccByTicker.get(holding.ticker) ?? null
  }));

  return {
    boid,
    name: capture.name || `MeroShare DEMAT •••• ${boid.slice(-4)}`,
    currency: "NPR",
    total_value: capture.portfolio.total_value,
    complete: capture.portfolio.complete === true,
    holdings
  };
}

async function refreshCapturedAccounts() {
  const { [CAPTURES_KEY]: captures = {} } = await chrome.storage.local.get(CAPTURES_KEY);
  elements.accountsList.replaceChildren();

  for (const [boid, capture] of Object.entries(captures)) {
    const row = document.createElement("div");
    row.className = "account-row";
    const title = document.createElement("strong");
    title.textContent = capture.name || `DEMAT •••• ${boid.slice(-4)}`;
    const detail = document.createElement("span");
    const portfolioState = capture.portfolio
      ? `captured (${capture.portfolio.complete ? "complete" : "partial-safe"})`
      : "missing";
    detail.textContent = `Portfolio: ${portfolioState} · WACC: ${capture.wacc ? "captured" : "missing"}`;
    row.append(title, detail);
    elements.accountsList.append(row);
  }
}

function normalizedBoid() {
  const boid = elements.boid.value.replace(/\D/g, "");
  if (!/^\d{16}$/.test(boid)) throw new Error("Enter the 16-digit BOID for this DEMAT account.");
  return boid;
}

function normalizeSureUrl(value) {
  const url = new URL(value.trim());
  if (!/^https?:$/.test(url.protocol)) throw new Error("Sure server URL must start with http:// or https://.");
  return url.origin;
}

async function jsonResponse(response) {
  try {
    return await response.json();
  } catch (_) {
    return {};
  }
}

function setBusy(button, busy) {
  button.disabled = busy;
}

function setStatus(message, kind) {
  elements.status.textContent = message;
  elements.status.className = kind || "";
}

function clearStatus() {
  setStatus("", "");
}
