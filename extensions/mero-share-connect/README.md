# Sure MeroShare Connect (development scaffold)

This is a Manifest V3 browser-extension scaffold for the first, read-only MeroShare integration. It supports multiple DEMAT accounts and imports a user-captured MeroShare Portfolio table plus the optional My WACC table into Sure.

It does not:

- read or transmit the MeroShare password, login session, cookies, CRN, or Transaction PIN;
- make requests to MeroShare APIs;
- run background scraping or automatic syncs; or
- apply for IPOs or submit any MeroShare form.

## Local development

1. Start Sure at `http://localhost:3000`.
2. In Chrome, open `chrome://extensions`, enable Developer mode, select **Load unpacked**, then choose this directory.
3. In Sure, open **Settings → Sync Providers → MeroShare (Nepal, beta)** and create a pairing code.
4. Open the extension, enter `http://localhost:3000`, paste the code, and grant it access to the local Sure URL.
5. Sign in to MeroShare directly. For each DEMAT account, enter its 16-digit BOID in the extension, open **Portfolio**, click **Capture current MeroShare page**, then do the same from **My WACC**.
6. Click **Sync captured accounts**. Portfolio capture is required; WACC is optional and becomes the per-share cost basis in Sure. Leave **This Portfolio capture includes every holding row** unchecked unless the page includes the complete portfolio; this prevents a partial page from removing an existing Sure position.

The content-script parser deliberately relies on visible table headings such as `Scrip Name`, `Current Balance`, `Last Transaction Price`, and `WACC Rate`. Validate it against a real MeroShare account before packaging or publishing the extension; page markup and labels can change.

The server API uses a short-lived one-time pairing code followed by a revocable, extension-local token. Removing the connection in Sure revokes future imports while keeping the imported Sure account history.
