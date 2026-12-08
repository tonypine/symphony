// The protocol's methods on an Android app, through the Appium server's UiAutomator2 driver with
// WebdriverIO, on the sandbox's emulator (host.mjs). One driver drives one app: `start` opens a
// UiAutomator2 session, which launches the app by its package and activity, `stop` ends the app and
// the session. `servers` holds the servers (host.mjs startedEarly), the same ones for the adapter's
// life; `close` stops Appium and leaves the emulator warm.
//
// Handles are "<generation>.<id>": the id stands for an element's key in the page source
// (source_model.mjs), and the generation moves on whenever the view is replaced (start, open,
// relaunch, a device change). A handle of an earlier generation is stale; one whose path now holds
// another element is not_found.
//
// `stop` and `status` go by the app's process on the emulator, through adb, never through
// UiAutomator2, so they answer while a call waits on an app that does not respond.
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { AdapterError, fromWebDriver } from "./errors.mjs";
import { keyPress } from "./keys.mjs";
import { appWindowsOf, describe, flatten, frameOf, isVisible, nodeWithKey, parseSource, scrollAreaOf, testIdOf } from "./source_model.mjs";

// How long one WebDriver call may take before it is a timeout; Symphony bounds every call too.
const ACTION_TIMEOUT_MS = 15_000;
const RESPONSIVE_WITHIN_MS = 2_000;
const SESSION_END_MS = 5_000;
const SETTLE_MS = 300;
// The longest a view change waits for the app's windows to stop changing.
const SETTLED_WITHIN_MS = 5_000;
const REVEAL_TRIES = 20;
// A drag's moves when the call names none, and how long they take together.
const DRAG_STEPS = 10;
const DRAG_MS = 300;
const ELEMENT_KEY = "element-6066-11e4-a52e-4f735466cecf";
const ROTATIONS = { portrait: "PORTRAIT", landscape: "LANDSCAPE" };
// A file put_file puts: its name (protocol.schema.json, file_name) and its most bytes.
const FILE_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const MAX_FILE_BYTES = 1024 * 1024;

const pause = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

// The width and height a PNG's header gives.
export function pngSize(bytes) {
  if (bytes.length < 24 || bytes.toString("ascii", 12, 16) !== "IHDR") throw new AdapterError("adapter_fault", "the screenshot is not a PNG");
  return { width: bytes.readUInt32BE(16), height: bytes.readUInt32BE(20) };
}

export function createDriver({ servers, remote, evidenceDirectory, host, actionTimeoutMs = ACTION_TIMEOUT_MS }) {
  let browser = null;
  let emulator = null;
  let target = null;
  let pid = null;
  let stops = 0;
  let generation = 0;
  let ids = new Map();
  let keys = [];
  let pictures = 0;
  // The packages on the emulator when the session started, the ones it installed that were not
  // among them (uninstalled at close: a package the session found stays), and the target's
  // app_path installed.
  let present = null;
  const installed = new Set();
  let installedFrom = null;
  // The files the session put into the emulator's Downloads, removed at close.
  const downloads = new Set();

  function session() {
    if (!browser) throw new AdapterError("app_crashed", "the app is not started: call start first");
    return browser;
  }

  async function running() {
    const active = session();
    if (!(await host.appPid(emulator, target.app_package))) throw new AdapterError("app_crashed", "the app is no longer running");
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

  const execute = async (method, args = {}) => bounded((await running()).execute(method, args));

  function newView() {
    generation += 1;
    ids = new Map();
    keys = [];
  }

  function handleOf(node) {
    if (!ids.has(node.key)) {
      ids.set(node.key, keys.length);
      keys.push({ key: node.key, type: node.type, testId: testIdOf(node.attributes["resource-id"]) });
    }
    return `${generation}.${ids.get(node.key)}`;
  }

  function toWire(node, depth = Infinity) {
    const wire = { ...describe(node), handle: handleOf(node) };
    if (depth > 1 && node.children.length > 0) wire.children = node.children.map((child) => toWire(child, depth - 1));
    return wire;
  }

  async function source() {
    return appWindowsOf(parseSource(await bounded((await running()).getPageSource())), target.app_package);
  }

  // What a source says of the app's windows: each node's key, which names its window by bounds.
  const layoutOf = (root) => flatten(root).map((node) => node.key).join("\n");

  // Waits, after a view change, until two sources a moment apart show the app's windows alike.
  // UiAutomator2 does not wait for the app to be idle (waitForIdleTimeout 0, so a hung app still
  // answers), so a source read while an activity opens holds a window still animating in, at other
  // bounds, or none: an element found then is gone, or keyed to bounds the window leaves, a moment
  // later. Past SETTLED_WITHIN_MS the view is taken as it is.
  async function settled() {
    const deadline = Date.now() + SETTLED_WITHIN_MS;
    let before = null;
    while (Date.now() < deadline) {
      await pause(SETTLE_MS);
      const root = await source();
      const layout = root.children.length > 0 ? layoutOf(root) : null;
      if (layout !== null && layout === before) return;
      before = layout;
    }
  }

  function parseHandle(handle) {
    const match = /^(\d+)\.(\d+)$/.exec(handle);
    if (!match) throw new AdapterError("not_found", `${handle} is not a handle`);
    if (Number(match[1]) !== generation) throw new AdapterError("stale", `${handle} belongs to an earlier view; find the element again`);
    return Number(match[2]);
  }

  // The node a handle stands for in a fresh page source, or not_found.
  async function nodeOf(handle, root = null) {
    const known = keys[parseHandle(handle)];
    if (!known) throw new AdapterError("not_found", `${handle} is not a handle of this view`);
    const node = nodeWithKey(root ?? (await source()), known.key);
    if (!node || node.type !== known.type || testIdOf(node.attributes["resource-id"]) !== known.testId) throw new AdapterError("not_found", `${handle} is no longer in the view`);
    return node;
  }

  async function elementIdOf(node) {
    const found = await bounded((await running()).findElement("xpath", node.path));
    const id = found?.[ELEMENT_KEY] ?? found?.ELEMENT;
    if (!id) throw new AdapterError("not_found", `${node.path} is no longer in the view`);
    return id;
  }

  function center(frame) {
    return { x: Math.round(frame.x + frame.width / 2), y: Math.round(frame.y + frame.height / 2) };
  }

  // A target as UiAutomator2's gesture arguments: the element's id, or a point on the screen.
  async function located(where) {
    if (where.point) return { x: where.point.x, y: where.point.y };
    return { elementId: await elementIdOf(await nodeOf(where.handle)) };
  }

  async function pointOf(where) {
    if (where.point) return where.point;
    return center(frameOf(await nodeOf(where.handle)));
  }

  async function evidenceFile(prefix, extension) {
    await mkdir(evidenceDirectory, { recursive: true });
    pictures += 1;
    return `${prefix}-${process.pid}-${pictures}.${extension}`;
  }

  async function screenshot() {
    const bytes = Buffer.from(await bounded((await running()).takeScreenshot()), "base64");
    const name = await evidenceFile("look", "png");
    await writeFile(join(evidenceDirectory, name), bytes);
    return { picture: name, ...pngSize(bytes) };
  }

  async function endSession() {
    const ending = browser;
    browser = null;
    if (ending) await Promise.race([ending.deleteSession().catch(() => {}), pause(SESSION_END_MS)]);
  }

  async function endApp() {
    if (emulator && target) await host.forceStop(emulator, target.app_package);
    pid = null;
  }

  // The device as every session starts it: upright, the default font scale, light.
  async function installArtifact(artifact) {
    const apks = await host.apksOf(artifact);
    if (!present.has(target.app_package)) installed.add(target.app_package);
    await host.installApks(emulator, target.app_package, apks);
  }

  async function resetDevice() {
    await host.deviceShell(emulator, ["settings", "put", "system", "user_rotation", "0"]);
    await host.deviceShell(emulator, ["settings", "put", "system", "font_scale", "1.0"]);
    await host.deviceShell(emulator, ["cmd", "uimode", "night", "no"]);
  }

  async function findPid() {
    pid = await host.appPid(emulator, target.app_package);
    if (!pid) throw new AdapterError("app_crashed", `${target.app_package} did not start`);
  }

  async function relaunchApp() {
    await endApp();
    await host.startActivity(emulator, target.app_package, target.app_activity);
    await findPid();
    newView();
    await settled();
    return { state: "running" };
  }

  async function typeKeys(text) {
    const actions = Array.from(text).flatMap((character) => [
      { type: "keyDown", value: character },
      { type: "keyUp", value: character },
    ]);
    await bounded((await running()).performActions([{ type: "key", id: "keyboard", actions }]));
  }

  async function revealed(handle) {
    for (let tries = 0, direction = "down"; tries < REVEAL_TRIES; tries += 1) {
      const node = await nodeOf(handle);
      if (isVisible(node)) return;
      const area = scrollAreaOf(node);
      if (!area) throw new AdapterError("not_found", `${handle} is not in a scroll area and does not show`);
      const more = await execute("mobile: scrollGesture", { elementId: await elementIdOf(area), direction, percent: 0.75 });
      if (more === false) direction = direction === "down" ? "up" : "down";
      await pause(SETTLE_MS / 3);
    }
    throw new AdapterError("timeout", `${handle} did not show after ${REVEAL_TRIES} scrolls`);
  }

  return {
    async start({ target: appTarget }) {
      if (!appTarget.app_package || !appTarget.app_activity) throw new AdapterError("invalid_params", "an Android target names its app's app_package and app_activity");
      const stopsBefore = stops;
      await endApp();
      await endSession();
      target = appTarget;
      const started = await servers.get();
      emulator = started.emulator;
      present ??= new Set([...(await host.installedPackages(emulator))].map(host.packageOfLine));
      await resetDevice();
      if (target.app_path && installedFrom !== target.app_path) {
        await installArtifact(target.app_path);
        installedFrom = target.app_path;
      }
      let opened;
      try {
        opened = await remote({
          hostname: "127.0.0.1",
          port: started.appiumPort,
          path: "/",
          logLevel: "silent",
          connectionRetryCount: 0,
          capabilities: {
            platformName: "Android",
            "appium:automationName": "UiAutomator2",
            "appium:udid": emulator.serial,
            "appium:adbPort": emulator.adbServerPort,
            "appium:appPackage": target.app_package,
            "appium:appActivity": target.app_activity,
            "appium:noReset": true,
            "appium:autoGrantPermissions": true,
            "appium:newCommandTimeout": 0,
            "appium:settings[allowInvisibleElements]": true,
            // Every window the user can reach, so a menu or dialog the app opens never hides its view.
            "appium:settings[enableMultiWindows]": true,
            "appium:settings[waitForIdleTimeout]": 0,
          },
        });
      } catch (error) {
        throw new AdapterError("environment_fault", `the UiAutomator2 session did not start: ${String(error?.message ?? error).trim()}`);
      }
      if (stops !== stopsBefore) {
        await Promise.race([opened.deleteSession().catch(() => {}), pause(SESSION_END_MS)]);
        throw new AdapterError("app_crashed", "the app was stopped while it started");
      }
      browser = opened;
      await findPid();
      newView();
      await settled();
      return { state: "running" };
    },

    async stop() {
      stops += 1;
      await endApp();
      await endSession();
      return { state: "stopped" };
    },

    async status() {
      if (!browser) return { state: "stopped" };
      if (!(await host.appPid(emulator, target.app_package))) return { state: "crashed", crash_reports: [], detail: "the app is no longer running" };
      const answered = await Promise.race([
        browser.findElements("id", "android:id/content").then(() => true, () => true),
        pause(RESPONSIVE_WITHIN_MS).then(() => false),
      ]);
      return answered ? { state: "running" } : { state: "not_responding", detail: `the app did not answer within ${RESPONSIVE_WITHIN_MS} ms` };
    },

    relaunch: relaunchApp,

    // A deep link, or back: the system Back, which goes back to the screen before (the app's
    // history is its activities and their back stack).
    async open({ location, back }) {
      if (back) await execute("mobile: pressKey", keyPress("BrowserBack"));
      else await execute("mobile: deepLink", { url: location, package: target.app_package, waitForLaunch: true });
      newView();
      await settled();
      return {};
    },

    async look({ within, depth }) {
      const root = await source();
      const node = within ? await nodeOf(within, root) : root;
      return { ...(await screenshot()), tree: toWire(node, depth ?? Infinity) };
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

    // A touch screen has one button: right is a long press, which opens a context menu.
    async click({ target: clickTarget, button = "left", count = 1 }) {
      const where = await located(clickTarget);
      if (button === "right") await execute("mobile: longClickGesture", where);
      else if (count === 2) await execute("mobile: doubleClickGesture", where);
      else for (let click = 0; click < count; click += 1) await execute("mobile: clickGesture", where);
      return {};
    },

    async type({ target: typeTarget, text, replace = false }) {
      if (typeTarget) {
        const where = await located(typeTarget);
        await execute("mobile: clickGesture", where);
        if (replace && where.elementId) {
          await bounded((await running()).elementClear(where.elementId));
          if (text !== "") await bounded((await running()).elementSendKeys(where.elementId, text));
          return {};
        }
      }
      if (replace) {
        await execute("mobile: pressKey", keyPress("a", ["control"]));
        await execute("mobile: pressKey", keyPress("Backspace"));
      }
      if (text !== "") await typeKeys(text);
      return {};
    },

    async key({ key, modifiers = [] }) {
      await execute("mobile: pressKey", keyPress(key, modifiers));
      return {};
    },

    async scroll({ target: scrollTarget, x = 0, y = 0, reveal }) {
      if (reveal) {
        await revealed(reveal);
      } else {
        const where = await located(scrollTarget);
        const frame = where.elementId ? frameOf(await nodeOf(scrollTarget.handle)) : null;
        const area = where.elementId ? { elementId: where.elementId } : { left: where.x - 50, top: where.y - 50, width: 100, height: 100 };
        const percent = (distance, size) => Math.min(1, Math.max(0.05, Math.abs(distance) / Math.max(size ?? 100, 1)));
        if (y !== 0) await execute("mobile: scrollGesture", { ...area, direction: y > 0 ? "down" : "up", percent: percent(y, frame?.height) });
        if (x !== 0) await execute("mobile: scrollGesture", { ...area, direction: x > 0 ? "right" : "left", percent: percent(x, frame?.width) });
      }
      await pause(SETTLE_MS / 3);
      return {};
    },

    // A touch drag from one point to another in `steps` moves, injected through Android's input
    // system as a finger's are (UiAutomator2's W3C actions), so it answers via "hid"; a hold
    // presses first, as a long press would.
    async drag({ from, to, hold_ms: holdMs = 0, steps = DRAG_STEPS }) {
      const start = await pointOf(from);
      const end = await pointOf(to);
      const moves = Array.from({ length: steps }, (_unused, index) => ({
        type: "pointerMove",
        duration: Math.round(DRAG_MS / steps),
        x: Math.round(start.x + ((end.x - start.x) * (index + 1)) / steps),
        y: Math.round(start.y + ((end.y - start.y) * (index + 1)) / steps),
      }));
      const actions = [
        { type: "pointerMove", duration: 0, x: start.x, y: start.y },
        { type: "pointerDown", button: 0 },
        { type: "pause", duration: holdMs },
        ...moves,
        { type: "pointerUp", button: 0 },
      ];
      await bounded((await running()).performActions([{ type: "pointer", id: "finger", parameters: { pointerType: "touch" }, actions }]));
      return { via: "hid", moves: steps };
    },

    async context_menu({ target: menuTarget }) {
      await execute("mobile: longClickGesture", await located(menuTarget));
      await pause(SETTLE_MS);
      const items = flatten(await source())
        .filter((node) => describe(node).role === "menuitem" && isVisible(node))
        .map((node) => toWire(node, 1));
      return { items };
    },

    // Rotation, font scale and dark mode are the emulator's own, and every session starts them
    // over (resetDevice), so a change never reaches the next session.
    async device({ rotation, font_scale: fontScale, appearance }) {
      await running();
      if (rotation) await bounded(browser.setOrientation(ROTATIONS[rotation]));
      if (fontScale !== undefined) await host.deviceShell(emulator, ["settings", "put", "system", "font_scale", String(fontScale)]);
      if (appearance) await host.deviceShell(emulator, ["cmd", "uimode", "night", appearance === "dark" ? "yes" : "no"]);
      newView();
      await settled();
      return {};
    },

    // The build's APKs replace the app (its data with it), and a running app is started again.
    async install({ build }) {
      session();
      const artifact = target.builds?.[build];
      if (!artifact) throw new AdapterError("invalid_params", `the target gives no artifact for the build ${build}: its builds are ${Object.keys(target.builds ?? {}).join(", ") || "none"}`);
      const wasRunning = Boolean(await host.appPid(emulator, target.app_package));
      await endApp();
      await installArtifact(artifact);
      if (wasRunning) await relaunchApp();
      return { installed: build };
    },

    // A file into the emulator's shared Downloads, where the system file picker lists it, so a
    // step that imports a file picks it there. It stays across a reinstall, until the session closes.
    async put_file({ name, content_base64: content }) {
      session();
      if (!FILE_NAME.test(name ?? "")) throw new AdapterError("invalid_params", `${name} is not a file name: 1 to 128 letters, digits, ".", "_" or "-", starting with a letter or digit`);
      const bytes = Buffer.from(content ?? "", "base64");
      if (bytes.length > MAX_FILE_BYTES) throw new AdapterError("invalid_params", `${name} is ${bytes.length} bytes, more than the ${MAX_FILE_BYTES} a file may be`);
      downloads.add(name);
      const size = await host.pushDownload(emulator, name, bytes);
      return { path: `Download/${name}`, size };
    },

    // The session's installs leave with it: the apps it installed that the emulator did not hold
    // when it started are uninstalled, and the files it put into Downloads are removed.
    async close() {
      await endApp();
      await endSession();
      if (emulator && installed.size > 0) await host.uninstallPackages(emulator, [...installed]);
      if (emulator && downloads.size > 0) await host.removeDownloads(emulator, [...downloads]);
      downloads.clear();
      installed.clear();
      installedFrom = null;
      await servers.stop();
    },
  };
}
