// macos-appium: the UI driver protocol (priv/ui_driver/protocol.schema.json) on stdin and stdout,
// driving a macOS app through an Appium server and its Mac2 driver, with WebdriverIO. Pictures and
// reports go under $UI_EVIDENCE_DIR.
import { mkdirSync, mkdtempSync, readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { remote } from "webdriverio";
import { createDriver } from "../lib/driver.mjs";
import * as host from "../lib/host.mjs";
import { inPixels, serve } from "../lib/protocol.mjs";

const folder = join(dirname(fileURLToPath(import.meta.url)), "..");
const require = createRequire(import.meta.url);
const readJson = (path) => JSON.parse(readFileSync(path, "utf8"));

const capabilities = readJson(join(folder, "capabilities.json"));
const ownVersion = readJson(join(folder, "package.json")).version;
const appiumVersion = readJson(require.resolve("appium/package.json")).version;
const mac2Version = readJson(require.resolve("appium-mac2-driver/package.json")).version;

const evidenceDirectory = process.env.UI_EVIDENCE_DIR;
if (!evidenceDirectory) {
  process.stderr.write("macos-appium: UI_EVIDENCE_DIR is not set\n");
  process.exit(2);
}

// The adapter's own logs (stage.log, xcodebuild.log, appium.log, WebDriverAgentMac's result
// bundle), one folder per adapter process, under the evidence directory.
mkdirSync(join(evidenceDirectory, "adapter-logs"), { recursive: true });
const logs = mkdtempSync(join(evidenceDirectory, "adapter-logs", `${new Date().toISOString().replaceAll(":", "")}-`));
const stage = host.stageLog(logs);

// The driver works in screen points; the protocol speaks the screenshot's pixels.
const servers = host.startedEarly(() => host.startServers({ folder, logs, stage }));
const pointDriver = createDriver({ servers, remote, evidenceDirectory, host, stage });
const driver = inPixels(pointDriver, pointDriver.pixelsPerPoint);
// A signal ends the adapter at once, whatever it is doing: what the servers started is killed and
// what they made removed (killServersNow), never waiting for a start in progress; then the driver
// closes (which puts the desktop user's appearance back) and the servers stop, for SIGNAL_CLOSE_MS
// at most, before whatever sent the signal (a cancelled CI job) kills the adapter. A second signal
// changes nothing.
//
// The trade-off of not waiting: a signal while WebDriverAgentMac starts kills xcodebuild before
// the session found its runner (launchd started it, so it is no child of the adapter's). That
// runner, if XCTest had launched it, is not ended here, and leftovers.mjs, which takes a runner by
// its port alone only while the record's xcodebuild runs, does not name it either; it ends when its
// test run's connection to the killed xcodebuild drops. Waiting for the start instead would hold
// the signal for up to the start's timeout, past what whatever sent it (a cancelled CI job) waits.
const SIGNAL_CLOSE_MS = 3_000;
let stopping = false;
for (const signal of ["SIGTERM", "SIGINT", "SIGHUP"]) {
  process.on(signal, () => {
    if (stopping) return;
    stopping = true;
    host.killServersNow(stage);
    const closed = Promise.resolve(driver.close()).then(() => servers.stop());
    const late = new Promise((resolve) => setTimeout(resolve, SIGNAL_CLOSE_MS).unref());
    Promise.race([closed, late])
      .catch((error) => stage(`signal ${signal}: the driver or the servers did not stop: ${error?.message ?? error}`))
      .finally(() => process.exit(0));
  });
}

await serve({
  input: process.stdin,
  output: process.stdout,
  identity: { adapter: capabilities.adapter, version: `${ownVersion} (appium ${appiumVersion}, mac2 ${mac2Version})`, capabilities },
  driver,
});
process.exit(0);
