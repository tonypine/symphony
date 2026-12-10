// web-playwright: the UI driver protocol (priv/ui_driver/protocol.schema.json) on stdin and stdout,
// driving Chromium through the Playwright library. Pictures go under $UI_EVIDENCE_DIR.
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { createDriver } from "../lib/driver.mjs";
import { inPixels, serve } from "../lib/protocol.mjs";

const folder = join(dirname(fileURLToPath(import.meta.url)), "..");
const require = createRequire(import.meta.url);
const playwright = require("playwright");
const readJson = (path) => JSON.parse(readFileSync(path, "utf8"));

const capabilities = readJson(join(folder, "capabilities.json"));
const ownVersion = readJson(join(folder, "package.json")).version;
const playwrightVersion = readJson(require.resolve("playwright/package.json")).version;

const evidenceDirectory = process.env.UI_EVIDENCE_DIR;
if (!evidenceDirectory) {
  process.stderr.write("web-playwright: UI_EVIDENCE_DIR is not set\n");
  process.exit(2);
}

const cssDriver = createDriver({ playwright, evidenceDirectory });

await serve({
  input: process.stdin,
  output: process.stdout,
  identity: { adapter: capabilities.adapter, version: `${ownVersion} (playwright ${playwrightVersion})`, capabilities },
  // The driver works in the page's CSS pixels; the protocol speaks the screenshot's pixels.
  driver: inPixels(cssDriver, cssDriver.pixelsPerCssPixel),
});
process.exit(0);
