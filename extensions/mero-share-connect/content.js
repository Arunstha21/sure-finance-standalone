/*
 * This content script reads only the rendered table on the current MeroShare
 * page after the user presses Capture in the popup. It does not inspect login
 * fields, cookies, session storage, network requests, CRN, or Transaction PIN.
 */
chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  if (message?.type !== "captureMeroSharePage") return;

  try {
    sendResponse(captureMeroSharePage());
  } catch (error) {
    sendResponse({ ok: false, error: error.message || "Could not read this MeroShare page." });
  }
});

function captureMeroSharePage() {
  const waccTable = findTable(["scripname", "waccrate"]);
  if (waccTable) return { ok: true, kind: "wacc", data: captureWacc(waccTable) };

  const portfolioTable = findTable(["scripname", "currentbalance"])
    || findTable(["scripname", "valueoflasttransactionprice"])
    || findTable(["scrip", "currentbalance"]);
  if (portfolioTable) return { ok: true, kind: "portfolio", data: capturePortfolio(portfolioTable) };

  return {
    ok: false,
    error: "Could not find a Portfolio or My WACC table. Wait for the MeroShare page to finish loading, then try again."
  };
}

function findTable(requiredHeaders) {
  return [...document.querySelectorAll("table")].find((table) => {
    const headers = headerMap(table);
    return requiredHeaders.every((header) => headerIndex(headers, [header]) !== -1);
  });
}

function captureWacc(table) {
  const headers = headerMap(table);
  const tickerIndex = headerIndex(headers, ["scripname", "scrip", "symbol"]);
  const waccIndex = headerIndex(headers, ["waccrate", "wacc"]);
  const rows = tableRows(table)
    .map((cells) => ({
      ticker: tickerFrom(cells[tickerIndex]),
      wacc_rate: numberFrom(cells[waccIndex])
    }))
    .filter((row) => row.ticker && row.wacc_rate !== null);

  if (!rows.length) throw new Error("The My WACC table has no usable scrip rows.");
  return { rows };
}

function capturePortfolio(table) {
  const headers = headerMap(table);
  const tickerIndex = headerIndex(headers, ["scripname", "scrip", "symbol"]);
  const quantityIndex = headerIndex(headers, ["currentbalance", "balance", "quantity", "currentquantity"]);
  const priceIndex = headerIndex(headers, ["lasttransactionprice", "ltp", "marketprice", "closingprice"]);
  const valueIndex = headerIndex(headers, ["valueoflasttransactionprice", "marketvalue", "currentvalue", "value"]);

  const holdings = tableRows(table)
    .map((cells) => {
      const ticker = tickerFrom(cells[tickerIndex]);
      const quantity = numberFrom(cells[quantityIndex]);
      const market_price = priceIndex === -1 ? null : numberFrom(cells[priceIndex]);
      const market_value = valueIndex === -1 ? null : numberFrom(cells[valueIndex]);
      return { ticker, name: textFrom(cells[tickerIndex]), quantity, market_price, market_value };
    })
    .filter((holding) => holding.ticker && holding.quantity !== null && (holding.market_price !== null || holding.market_value !== null));

  if (!holdings.length) throw new Error("The Portfolio table has no usable holdings.");

  const total_value = holdings.reduce((total, holding) => {
    const value = holding.market_value ?? (holding.quantity * holding.market_price);
    return total + value;
  }, 0);

  return { holdings, total_value };
}

function headerMap(table) {
  const headerCells = [...table.querySelectorAll("thead th")];
  const cells = headerCells.length ? headerCells : [...table.querySelectorAll("tr:first-child th, tr:first-child td")];
  return new Map(cells.map((cell, index) => [normalizeHeader(textFrom(cell)), index]));
}

function headerIndex(headers, candidates) {
  for (const candidate of candidates) {
    if (headers.has(candidate)) return headers.get(candidate);
    const partialMatch = [...headers.keys()].find((header) => header.includes(candidate) || candidate.includes(header));
    if (partialMatch) return headers.get(partialMatch);
  }
  return -1;
}

function tableRows(table) {
  const bodyRows = [...table.querySelectorAll("tbody tr")];
  const rows = bodyRows.length ? bodyRows : [...table.querySelectorAll("tr")].slice(1);
  return rows.map((row) => [...row.querySelectorAll("td")]);
}

function tickerFrom(cell) {
  const text = textFrom(cell).toUpperCase();
  const match = text.match(/[A-Z0-9][A-Z0-9.\-]{0,31}/);
  return match ? match[0] : null;
}

function numberFrom(cell) {
  const text = textFrom(cell);
  if (!text) return null;
  const normalized = text.replace(/,/g, "").replace(/[^0-9.\-]/g, "");
  if (!normalized || normalized === "-" || normalized === ".") return null;
  const value = Number(normalized);
  return Number.isFinite(value) && value >= 0 ? value : null;
}

function textFrom(cell) {
  return cell?.textContent?.trim() || "";
}

function normalizeHeader(value) {
  return value.toLowerCase().replace(/[^a-z0-9]/g, "");
}
