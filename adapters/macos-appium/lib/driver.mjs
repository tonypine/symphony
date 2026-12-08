// The protocol's methods on a macOS app, through the Appium server's Mac2 driver (WebDriverAgentMac,
// XCTest) with WebdriverIO. One driver drives one app: `start` opens a Mac2 session, which launches
// the app by its bundle id, `stop` ends the app and the session. `servers` holds the servers
// (host.mjs startedEarly), the same ones for the adapter's life; `close` stops them.
//
// Handles are "<generation>.<id>": the id stands for an element's path in the page source
// (source_model.mjs), and the generation moves on whenever the view is replaced (start, open,
// relaunch, appearance). A handle of an earlier generation is stale; one whose path now holds
// another element is not_found. Handles of the app's own element report are "<generation>.r<n>"
// and stand for the element's frame.
//
// `stop` and `status` go by the app's pid, never through WebDriverAgentMac, so they answer while a
// call waits on an app that does not respond.
//
// `install` copies a build's app (install.mjs) and every later launch opens that copy by its path;
// `open {component, state}` relaunches the app on a catalog entry (catalog.mjs); `requests` reads
// what the app logged under its QA root since it started (requests.mjs); `look {crop}` cuts the
// region out of the screenshot (png.mjs).
import { copyFile, mkdir, mkdtemp, readFile, readdir, stat, writeFile } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import { basename, join } from "node:path";
import { catalogOf, entryArguments, listEntries } from "./catalog.mjs";
import { AdapterError, fromWebDriver } from "./errors.mjs";
import { installBuild } from "./install.mjs";
import { keyPress } from "./keys.mjs";
import { cropPng } from "./png.mjs";
import { logEnds, requestsSince } from "./requests.mjs";
import { describe, flatten, frameOf, isVisible, nodeAt, parseSource, scrollAreaOf } from "./source_model.mjs";

// How long one WebDriver call may take before it is a timeout; Symphony bounds every call too.
const ACTION_TIMEOUT_MS = 15_000;
const RESPONSIVE_WITHIN_MS = 2_000;
const SESSION_END_MS = 5_000;
const SETTLE_MS = 300;
const REVEAL_TRIES = 20;
const ELEMENT_KEY = "element-6066-11e4-a52e-4f735466cecf";
const MENU_TYPES = new Set(["MenuItem"]);
const MENU_BAR_TYPES = new Set(["MenuBarItem", "StatusItem"]);
const WINDOW_TYPES = new Set(["Window"]);
// The variable a QA-mode Symphony app (and the fixture) writes its element report under.
const REPORT_ROOT = "SYMPHONY_BAR_QA_ROOT";
const CRASH_REPORTS = join(homedir(), "Library", "Logs", "DiagnosticReports");

const pause = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

// The width and height a PNG's header gives.
export function pngSize(bytes) {
  if (bytes.length < 24 || bytes.toString("ascii", 12, 16) !== "IHDR") throw new AdapterError("adapter_fault", "the screenshot is not a PNG");
  return { width: bytes.readUInt32BE(16), height: bytes.readUInt32BE(20) };
}

// The report's elements as the protocol's, under handles of generation.
export function reportElements(report, generation) {
  return (report?.elements ?? []).map((element, index) => {
    const frame = { x: element.frame.x, y: element.frame.y, width: element.frame.w, height: element.frame.h };
    const states = ["enabled"];
    if (element.selected) states.push("selected");
    if (element.focused) states.push("focused");
    if (element.visible) states.push("visible");
    return { role: "other", name: element.name, test_id: element.name, text: null, value: null, states, frame, handle: `${generation}.r${index}` };
  });
}

export function createDriver({ servers, remote, evidenceDirectory, host, actionTimeoutMs = ACTION_TIMEOUT_MS, crashReports = CRASH_REPORTS }) {
  let browser = null;
  let target = null;
  let pid = null;
  let processName = null;
  let launchedAt = 0;
  let reportRoot = null;
  let dark = false;
  let stops = 0;
  let generation = 0;
  let ids = new Map();
  let paths = [];
  let report = [];
  let pictures = 0;
  let installedApp = null;
  let installs = null;
  let catalogEntry = null;
  let requestLogEnds = {};
  let screenScale = null;

  function session() {
    if (!browser) throw new AdapterError("app_crashed", "the app is not started: call start first");
    return browser;
  }

  function running() {
    const active = session();
    if (!host.alive(pid)) throw new AdapterError("app_crashed", "the app is no longer running");
    return active;
  }

  // A WebDriver call that answers in time, its errors as the protocol's.
  async function bounded(call) {
    let timer;
    const limit = new Promise((_resolve, reject) => {
      timer = setTimeout(() => reject(new AdapterError("timeout", `the app did not answer within ${actionTimeoutMs} ms: it is not responding`)), actionTimeoutMs);
    });
    try {
      return await Promise.race([call, limit]);
    } catch (error) {
      throw error instanceof AdapterError ? error : fromWebDriver(error);
    } finally {
      clearTimeout(timer);
    }
  }

  const execute = (method, args = {}) => bounded(running().execute(method, args));

  function newView() {
    generation += 1;
    ids = new Map();
    paths = [];
    report = [];
  }

  function handleOf(node) {
    if (!ids.has(node.path)) {
      ids.set(node.path, paths.length);
      paths.push({ path: node.path, type: node.type, identifier: node.attributes.identifier });
    }
    return `${generation}.${ids.get(node.path)}`;
  }

  function toWire(node, depth = Infinity) {
    const wire = { ...describe(node), handle: handleOf(node) };
    if (depth > 1 && node.children.length > 0) wire.children = node.children.map((child) => toWire(child, depth - 1));
    return wire;
  }

  async function source() {
    return parseSource(await bounded(running().getPageSource()));
  }

  function parseHandle(handle) {
    const match = /^(\d+)\.(r?)(\d+)$/.exec(handle);
    if (!match) throw new AdapterError("not_found", `${handle} is not a handle`);
    if (Number(match[1]) !== generation) throw new AdapterError("stale", `${handle} belongs to an earlier view; find the element again`);
    return { fromReport: match[2] === "r", index: Number(match[3]) };
  }

  // The node a handle stands for in a fresh page source, or not_found.
  async function nodeOf(handle, root = null) {
    const { fromReport, index } = parseHandle(handle);
    if (fromReport) throw new AdapterError("invalid_params", `${handle} is from the app's report: it has a frame, not an element; use it as a target`);
    const known = paths[index];
    if (!known) throw new AdapterError("not_found", `${handle} is not a handle of this view`);
    const node = nodeAt(root ?? (await source()), known.path);
    if (!node || node.type !== known.type || node.attributes.identifier !== known.identifier) throw new AdapterError("not_found", `${handle} is no longer in the view`);
    return node;
  }

  async function elementIdOf(node) {
    const found = await bounded(running().findElement("xpath", node.path));
    const id = found?.[ELEMENT_KEY] ?? found?.ELEMENT;
    if (!id) throw new AdapterError("not_found", `${node.path} is no longer in the view`);
    return id;
  }

  function center(frame) {
    return { x: frame.x + frame.width / 2, y: frame.y + frame.height / 2 };
  }

  // A target as Mac2's arguments: the element's id, or a point on the screen.
  async function located(where) {
    if (where.point) return { x: where.point.x, y: where.point.y };
    const { fromReport, index } = parseHandle(where.handle);
    if (fromReport) {
      const element = report[index];
      if (!element) throw new AdapterError("not_found", `${where.handle} is not in the app's report`);
      return center({ x: element.frame.x, y: element.frame.y, width: element.frame.w, height: element.frame.h });
    }
    return { elementId: await elementIdOf(await nodeOf(where.handle)) };
  }

  async function pointOf(where) {
    if (where.point) return where.point;
    if (parseHandle(where.handle).fromReport) return located(where);
    return center(frameOf(await nodeOf(where.handle)));
  }

  async function evidenceFile(prefix, extension) {
    await mkdir(evidenceDirectory, { recursive: true });
    pictures += 1;
    return `${prefix}-${process.pid}-${pictures}.${extension}`;
  }

  // Screenshot pixels per screen point: frames are in points, the picture is in pixels.
  async function pixelsPerPoint(pictureWidth) {
    screenScale ??= await host.screenWidthPoints().then((points) => (points ? pictureWidth / points : 1));
    return screenScale;
  }

  async function screenshot(crop) {
    let bytes = Buffer.from(await bounded(running().takeScreenshot()), "base64");
    if (crop) {
      const scale = await pixelsPerPoint(pngSize(bytes).width);
      bytes = cropPng(bytes, { x: crop.x * scale, y: crop.y * scale, width: crop.width * scale, height: crop.height * scale }).bytes;
    }
    const name = await evidenceFile("look", "png");
    await writeFile(join(evidenceDirectory, name), bytes);
    return { picture: name, ...pngSize(bytes) };
  }

  function launchArguments() {
    const given = [...(target.launch_arguments ?? []), ...(catalogEntry ? entryArguments(catalogOf(target), catalogEntry) : [])];
    return dark ? [...given, "-AppleInterfaceStyle", "Dark"] : given;
  }

  // The app's copy to launch: the installed build's, or the one Launch Services knows by bundle id.
  function whichApp() {
    return installedApp ? { path: installedApp } : { bundleId: target.bundle_id };
  }

  function environment() {
    return { ...(target.environment ?? {}), [REPORT_ROOT]: reportRoot };
  }

  async function findPid() {
    const found = await host.appPid(target.bundle_id);
    if (!found) throw new AdapterError("app_crashed", `${target.bundle_id} did not start`);
    pid = found;
    processName = await host.processName(found);
    launchedAt = Date.now();
  }

  // Without Accessibility, WebDriverAgentMac drives the app but reads none of its windows' traits.
  async function checkAccessibility() {
    const windows = await execute("macos: listWindows");
    if (Array.isArray(windows) && windows.some((window) => window.isMain === null)) {
      throw new AdapterError("environment_fault", "WebDriverAgentMac has no Accessibility grant on this Mac: provision it with scripts/qa-vm/provision.sh", "accessibility-grant");
    }
  }

  async function endSession() {
    const ending = browser;
    browser = null;
    if (ending) await Promise.race([ending.deleteSession().catch(() => {}), pause(SESSION_END_MS)]);
  }

  function endApp() {
    if (pid && host.alive(pid)) host.kill(pid);
    pid = null;
  }

  async function launch() {
    await bounded(session().execute("macos: launchApp", { ...whichApp(), arguments: launchArguments(), environment: environment() }));
    await findPid();
    newView();
  }

  async function relaunchApp() {
    await bounded(session().execute("macos: terminateApp", { bundleId: target.bundle_id })).catch(() => {});
    endApp();
    await launch();
    return { state: "running" };
  }

  // Crash reports of the app written since it launched, copied under the evidence directory.
  async function crashReportsSince() {
    if (!processName) return [];
    const files = await readdir(crashReports).catch(() => []);
    const kept = [];
    for (const file of files.filter((each) => each.startsWith(`${processName}-`) && /\.(ips|crash)$/.test(each))) {
      const source = join(crashReports, file);
      if ((await stat(source)).mtimeMs < launchedAt) continue;
      await mkdir(evidenceDirectory, { recursive: true });
      const name = `crash-${basename(file)}`;
      await copyFile(source, join(evidenceDirectory, name));
      kept.push(name);
    }
    return kept;
  }

  async function readReport() {
    try {
      return JSON.parse(await readFile(join(reportRoot, "elements", `${pid}.json`), "utf8"));
    } catch (error) {
      throw new AdapterError("not_found", `the app wrote no element report under ${REPORT_ROOT} (${error.code ?? error.message})`);
    }
  }

  async function revealed(handle) {
    for (let tries = 0; tries < REVEAL_TRIES; tries += 1) {
      const node = await nodeOf(handle);
      if (isVisible(node)) return;
      const area = scrollAreaOf(node);
      if (!area) throw new AdapterError("not_found", `${handle} is not in a scroll area and does not show`);
      const distance = center(frameOf(node)).y - center(frameOf(area)).y;
      const step = Math.sign(distance) * Math.min(Math.abs(distance), frameOf(area).height * 0.8);
      await execute("macos: scroll", { elementId: await elementIdOf(area), deltaX: 0, deltaY: -step });
      await pause(SETTLE_MS / 3);
    }
    throw new AdapterError("timeout", `${handle} did not show after ${REVEAL_TRIES} scrolls`);
  }

  // A point drag ends in, or starts from, must be on one of the app's windows: anywhere else it
  // would act on another app, so it is refused before anything is sent.
  async function checkOnApp(points) {
    if (points.length === 0) return;
    const windows = flatten(await source()).filter((node) => WINDOW_TYPES.has(node.type)).map(frameOf);
    const off = points.find(({ x, y }) => !windows.some((frame) => x >= frame.x && x <= frame.x + frame.width && y >= frame.y && y <= frame.y + frame.height));
    if (off) throw new AdapterError("not_found", `(${off.x}, ${off.y}) is outside the app's windows: a drag there would reach another app`);
  }

  async function visibleOfTypes(types) {
    return flatten(await source())
      .filter((node) => types.has(node.type) && isVisible(node))
      .map((node) => toWire(node, 1));
  }

  return {
    async start({ target: appTarget }) {
      if (!appTarget.bundle_id) throw new AdapterError("invalid_params", "a macOS target names its app's bundle_id");
      host.checkScreenCapture(await host.grants());
      const stopsBefore = stops;
      endApp();
      await endSession();
      if (appTarget.bundle_id !== target?.bundle_id) installedApp = null;
      target = appTarget;
      dark = false;
      catalogEntry = null;
      const { appiumPort, wdaUrl } = await servers.get();
      reportRoot = target.environment?.[REPORT_ROOT] ?? (await mkdtemp(join(tmpdir(), "macos-appium-report-")));
      requestLogEnds = await logEnds(reportRoot);
      let session;
      try {
        session = await remote({
          hostname: "127.0.0.1",
          port: appiumPort,
          path: "/",
          logLevel: "silent",
          connectionRetryCount: 0,
          capabilities: {
            platformName: "mac",
            "appium:automationName": "Mac2",
            "appium:bundleId": target.bundle_id,
            ...(installedApp ? { "appium:appPath": installedApp } : {}),
            "appium:arguments": launchArguments(),
            "appium:environment": environment(),
            "appium:webDriverAgentMacUrl": wdaUrl,
            "appium:newCommandTimeout": 0,
          },
        });
      } catch (error) {
        throw new AdapterError("environment_fault", `the Mac2 session did not start: ${String(error?.message ?? error).trim()}`);
      }
      if (stops !== stopsBefore) {
        await Promise.race([session.deleteSession().catch(() => {}), pause(SESSION_END_MS)]);
        throw new AdapterError("app_crashed", "the app was stopped while it started");
      }
      browser = session;
      await findPid();
      await checkAccessibility();
      newView();
      return { state: "running" };
    },

    async stop() {
      stops += 1;
      endApp();
      await endSession();
      return { state: "stopped" };
    },

    async status() {
      if (!browser) return { state: "stopped" };
      if (!host.alive(pid)) return { state: "crashed", crash_reports: await crashReportsSince(), detail: "the app is no longer running" };
      const answered = await Promise.race([
        browser.findElements("class name", "XCUIElementTypeWindow").then(() => true, () => true),
        pause(RESPONSIVE_WITHIN_MS).then(() => false),
      ]);
      return answered ? { state: "running" } : { state: "not_responding", detail: `the app did not answer within ${RESPONSIVE_WITHIN_MS} ms` };
    },

    relaunch: relaunchApp,

    async open({ location, component, state }) {
      if (component !== undefined) {
        catalogOf(target);
        catalogEntry = { component, state };
        return relaunchApp().then(() => ({}));
      }
      await execute("macos: deepLink", { url: location, bundleId: target.bundle_id });
      newView();
      await pause(SETTLE_MS);
      return {};
    },

    async look({ within, depth, crop, app_report: appReport }) {
      const root = await source();
      const node = within ? await nodeOf(within, root) : root;
      const tree = toWire(node, depth ?? Infinity);
      if (appReport) {
        report = (await readReport()).elements ?? [];
        tree.children = [...(tree.children ?? []), ...reportElements({ elements: report }, generation)];
      }
      return { ...(await screenshot(crop)), tree };
    },

    async find({ role, name, test_id: testId, text, within }) {
      const root = await source();
      const scope = within ? await nodeOf(within, root) : root;
      const wanted = { role, name, test_id: testId, text };
      const elements = flatten(scope)
        .map((node) => ({ node, element: describe(node) }))
        .filter(({ element }) => Object.entries(wanted).every(([field, value]) => value === undefined || element[field] === value))
        .map(({ node }) => toWire(node, 1));
      if (elements.length === 0) throw new AdapterError("not_found", `nothing matches ${JSON.stringify(Object.fromEntries(Object.entries(wanted).filter(([, value]) => value !== undefined)))}`);
      return { elements };
    },

    async read({ handle }) {
      return { element: { ...describe(await nodeOf(handle)), handle } };
    },

    async click({ target: clickTarget, button = "left", count = 1 }) {
      const where = await located(clickTarget);
      if (button === "right") await execute("macos: rightClick", where);
      else if (count === 2) await execute("macos: doubleClick", where);
      else for (let click = 0; click < count; click += 1) await execute("macos: click", where);
      return {};
    },

    async type({ target: typeTarget, text, replace = false }) {
      const where = typeTarget ? await located(typeTarget) : null;
      if (where) await execute("macos: click", where);
      if (replace) await execute("macos: keys", { keys: [keyPress("a", ["meta"]), keyPress("Backspace")] });
      if (text !== "") await execute("macos: keys", { keys: [text] });
      return {};
    },

    async key({ key, modifiers = [] }) {
      await execute("macos: keys", { keys: [keyPress(key, modifiers)] });
      return {};
    },

    async scroll({ target: scrollTarget, x = 0, y = 0, reveal }) {
      if (reveal) await revealed(reveal);
      else await execute("macos: scroll", { ...(await located(scrollTarget)), deltaX: -x, deltaY: -y });
      await pause(SETTLE_MS / 3);
      return {};
    },

    // XCTest's click-and-drag: pressed for hold_ms, then dragged; between two elements when both
    // are, between their points otherwise.
    async drag({ from, to, hold_ms: holdMs = 0 }) {
      const duration = Math.max(holdMs, 100) / 1000;
      await checkOnApp([from.point, to.point].filter(Boolean));
      const source = await located(from);
      const destination = await located(to);
      if (source.elementId && destination.elementId) {
        await execute("macos: clickAndDrag", { sourceElementId: source.elementId, destinationElementId: destination.elementId, duration });
      } else {
        const start = await pointOf(from);
        const end = await pointOf(to);
        await execute("macos: clickAndDrag", { startX: start.x, startY: start.y, endX: end.x, endY: end.y, duration });
      }
      return {};
    },

    async hover({ target: hoverTarget, hold_ms: holdMs = 0 }) {
      await execute("macos: hover", await located(hoverTarget));
      await pause(holdMs);
      return {};
    },

    async context_menu({ target: menuTarget }) {
      await execute("macos: rightClick", await located(menuTarget));
      await pause(SETTLE_MS);
      return { items: await visibleOfTypes(MENU_TYPES) };
    },

    async menu_bar() {
      return { items: await visibleOfTypes(MENU_BAR_TYPES) };
    },

    async resize({ width, height }) {
      const adjusted = await execute("macos: adjustWindow", { width, height });
      const rect = adjusted?.rect ?? { width, height };
      return { width: Math.round(rect.width), height: Math.round(rect.height) };
    },

    // The app follows the system's appearance; the adapter relaunches it with the appearance
    // given as its argument, so the change never reaches another app or the next session.
    async appearance({ mode }) {
      dark = mode === "dark";
      await relaunchApp();
      return { mode };
    },

    async catalog_list() {
      const catalog = catalogOf(target);
      running();
      const executable = await host.executablePath(pid);
      if (!executable) throw new AdapterError("app_crashed", "the app is no longer running");
      return { entries: await listEntries({ catalog, executable, environment: environment(), runTool: host.run }) };
    },

    async requests() {
      session();
      return { requests: await requestsSince(reportRoot, requestLogEnds) };
    },

    // The build's app replaces the session's app: copied, registered, and relaunched when the app
    // runs, so the next look sees the installed build.
    async install({ build }) {
      session();
      installs ??= await mkdtemp(join(tmpdir(), "macos-appium-installs-"));
      installedApp = await installBuild({ builds: target.builds, build, installs, runTool: host.run });
      if (host.alive(pid)) await relaunchApp();
      return { installed: build };
    },

    async sample({ seconds }) {
      running();
      const name = await evidenceFile("sample", "txt");
      await host.run("/usr/bin/sample", [String(pid), String(seconds), "-file", join(evidenceDirectory, name)], { timeout: (seconds + 30) * 1000 });
      return { report: name };
    },

    async close() {
      endApp();
      await endSession();
      await servers.stop();
    },
  };
}
