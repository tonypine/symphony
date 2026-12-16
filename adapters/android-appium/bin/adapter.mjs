// android-appium: the UI driver protocol (priv/ui_driver/protocol.schema.json) on stdin and stdout,
// driving an Android app on the sandbox's emulator through an Appium server and its UiAutomator2
// driver, with WebdriverIO. Pictures go under $UI_EVIDENCE_DIR.
import { existsSync, mkdtempSync, readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { remote } from "webdriverio";
import { createDriver } from "../lib/driver.mjs";
import { inLayoutPx } from "../lib/layout_px.mjs";
import * as host from "../lib/host.mjs";
import { serve } from "../lib/protocol.mjs";

const folder = join(dirname(fileURLToPath(import.meta.url)), "..");
const require = createRequire(import.meta.url);
const readJson = (path) => JSON.parse(readFileSync(path, "utf8"));

const capabilities = readJson(join(folder, "capabilities.json"));
const ownVersion = readJson(join(folder, "package.json")).version;
const appiumVersion = readJson(require.resolve("appium/package.json")).version;
const uiautomator2Version = readJson(require.resolve("appium-uiautomator2-driver/package.json")).version;

const evidenceDirectory = process.env.UI_EVIDENCE_DIR;
if (!evidenceDirectory) {
  process.stderr.write("android-appium: UI_EVIDENCE_DIR is not set\n");
  process.exit(2);
}

// The adapter's own logs (appium.log, and at close the device's logcat.log), one folder per adapter
// process, kept only when asked: when $UI_EVIDENCE_DIR/adapter-logs is already there, as the
// conformance suite makes it. A QA run on a product never makes it, so what its tester typed and
// its app logged is never kept there.
const adapterLogs = join(evidenceDirectory, "adapter-logs");
const logsDirectory = existsSync(adapterLogs) ? mkdtempSync(join(adapterLogs, `${new Date().toISOString().replaceAll(":", "")}-`)) : null;

const pixelDriver = createDriver({ servers: host.startedEarly(() => host.startServers({ folder, logsDirectory })), remote, evidenceDirectory, host, logsDirectory });

await serve({
  input: process.stdin,
  output: process.stdout,
  identity: { adapter: capabilities.adapter, version: `${ownVersion} (appium ${appiumVersion}, uiautomator2 ${uiautomator2Version})`, capabilities },
  // The driver works in the screen's pixels; the protocol speaks the px the app is laid out in.
  driver: inLayoutPx(pixelDriver, pixelDriver.pixelDensity),
});
process.exit(0);
