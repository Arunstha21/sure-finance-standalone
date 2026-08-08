# Sure MeroShare Connect (legacy scaffold)

This Manifest V3 extension was the first read-only MeroShare import path. New connections now use Sure's direct CDSC integration, which loads the DP list and imports profile, portfolio, and WACC data from MeroShare's JSON endpoints.

The extension remains in the repository so existing paired installations can continue sending user-captured snapshots to the compatibility API. It does not read or transmit MeroShare passwords, sessions, cookies, CRNs, or Transaction PINs. It also cannot submit IPO applications, trades, or other MeroShare forms.

New pairing codes are no longer created by the settings UI. The pairing model and extension API remain covered by tests only for backward compatibility.

The content-script parser relies on visible table headings such as `Scrip Name`, `Current Balance`, `Last Transaction Price`, and `WACC Rate`. MeroShare markup can change, so do not treat this scaffold as a supported path for new installations.
