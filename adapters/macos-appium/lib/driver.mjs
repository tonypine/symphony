// The protocol's methods on a macOS app, through the Appium server's Mac2 driver (WebDriverAgentMac,
// XCTest) with WebdriverIO. One driver drives one app: `start` opens a Mac2 session, which launches
// the app by its bundle id, `stop` ends the app and the session. `servers` holds the servers
// (host.mjs startedEarly), the same ones for the adapter's life; `close` stops them.
//
// Handles are "<generation>.<id>": the id stands for an element's signature in the page source
// (source_model.mjs: its type and identifier, else its type and name), found again in a fresh
// source at each use, and the generation moves on whenever the view is replaced (start, open,
// relaunch, appearance). A handle of an earlier generation is stale; one whose element the fresh
// source no longer holds is not_found. Handles of the app's own element report are "<generation>.r<n>"
// and stand for the element's frame.
//
// `stop` and `status` go by the app's pid, never through WebDriverAgentMac, so they answer while a
// call waits on an app that does not respond.
//
// `install` copies a build's app (install.mjs) and every later launch opens that copy by its path;
// with a feed it also serves that feed to the app's own updater (feed.mjs, update.mjs), and
// `relaunch {follow_update}` starts the app the updater asks for. `open {component, state}`
// relaunches the app on a catalog entry and `catalog_draw` has the gallery draw one with no window
// (catalog.mjs); `requests` reads what the app logged under its QA root that no earlier call
// returned (requests.mjs); `look {crop}` cuts the region out of a new screenshot (png.mjs).
//
// Pointer input is the OS's: clicks, scrolls and drags go through XCTest's event synthesis, which
// posts HID events as a mouse does, so a drag answers via "hid".
import { copyFile, mkdir, mkdtemp, readFile, readdir, stat, writeFile } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import { basename, join } from "node:path";
import { catalogOf, drawEntry, entryArguments, listEntries } from "./catalog.mjs";
import { AdapterError, fromWebDriver } from "./errors.mjs";
import { LSREGISTER, installBuild } from "./install.mjs";
import { keyPress, typedKeys } from "./keys.mjs";
import { cropPng } from "./png.mjs";
import { startFeed } from "./feed.mjs";
import { createSystemAppearance } from "./system_appearance.mjs";
import { rootReading, takeRequests } from "./requests.mjs";
import { describe, flatten, frameOf, isVisible, nodeAt, nodeWithSignature, parseSource, queryOf, roleOf, scrollAreaOf, signatureOf } from "./source_model.mjs";
import { awaitRelaunch, bundleInfo, writeRelaunchStandIn } from "./update.mjs";

// How long one WebDriver call may take before it is a timeout; Symphony bounds every call too.
const ACTION_TIMEOUT_MS = 15_000;
const RESPONSIVE_WITHIN_MS = 2_000;
const SESSION_END_MS = 5_000;
const INSTANCES_END_MS = 3_000;
const SETTLE_MS = 300;
const REVEAL_TRIES = 20;
const ELEMENT_KEY = "element-6066-11e4-a52e-4f735466cecf";
const MENU_TYPES = new Set(["MenuItem"]);
const MENU_BAR_TYPES = new Set(["MenuBarItem", "StatusItem"]);
const WINDOW_TYPES = new Set(["Window"]);
// The variable a QA-mode Symphony app (and the fixture) writes its element report under.
const REPORT_ROOT = "SYMPHONY_BAR_QA_ROOT";
const CRASH_REPORTS = join(homedir(), "Library", "Logs", "DiagnosticReports");
// Where the desktop user's appearance from before the session's first change is recorded.
const PREVIOUS_APPEARANCE_FILE = join(tmpdir(), "symphony-macos-appium-appearance.json");
// How long a click waits for its answer. XCTest answers a click only once the app is idle again,
// so a click on a button that hangs the app would wait out the hang and hide it from the next
// call. Past this wait the click counts as delivered: WebDriverAgentMac runs one command at a time,
// so the next call waits behind it and meets the hang as a timeout.
const CLICK_ANSWER_WAIT_MS = 500;
const MISSES_KEPT = 3;
// XCTest's snapshot keeps at most this many children of an element: on ci-macos a pane of 1800
// lines read as 1000, without the button after them. XCTest's own query still finds such an
// element, as an XCUITest does (Mac2's "predicate string" is an XCUIElementQuery).
const SNAPSHOT_CHILDREN_LIMIT = 1000;
// The attributes a queried element is read with, as the page source gives them.
const QUERIED_ATTRIBUTES = ["identifier", "label", "title", "value", "placeholderValue", "enabled", "selected"];
const DRAG_STEPS = 30;
// Each move lasts more than a display frame (16.7 ms at 60 Hz). AppKit hands an app at most one
// mouse-dragged event per frame, merging the rest, so what arrives is about the drag's length in
// frames: at 10 ms a move, 30 moves arrived as 18 to 21 on ci-macos. At 20 ms each move gets a
// frame of its own, as the old XCUITest driver's 16 ms pace between steps did.
const DRAG_MOVE_MS = 20;
// The shortest pointer move XCTest takes: it refuses "events that last 1ms or less".
const SHORTEST_MOVE_MS = 2;
// A pause after each move. A move leaves an event at its end, at its offset in seconds plus its
// duration, and XCTest refuses an event that starts before it; WebDriverAgentMac counts offsets in
// ms, so the next move starts at exactly that end, which floating point can put just past it
// (0.152 + 0.010 > 0.162): on ci-macos, "Events cannot be added to paths with decreasing offsets".
const MOVE_GAP = { type: "pause", duration: 1 };
// An edge scroll scrolls a page at a time until the content stays where it is twice running.
const EDGE_ROUNDS = 40;
const EDGE_STILL = 2;
const LINE_POINTS = 16;
const FOLLOW_WAIT_SECONDS = 60;
const QUIT_WAIT_MS = 10_000;
const CLIPPING_TYPES = new Set(["ScrollView", "Table", "Outline", "CollectionView"]);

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

// Whether an element has every field a find asked for.
function isWanted(element, wanted) {
  return Object.entries(wanted).every(([field, value]) => value === undefined || element[field] === value);
}

// Whether the snapshot cut some element's children short.
function isCutShort(root) {
  return flatten(root).some((node) => node.children.length >= SNAPSHOT_CHILDREN_LIMIT);
}

// A string as an NSPredicate literal.
function predicateLiteral(text) {
  return `"${String(text).replaceAll("\\", "\\\\").replaceAll('"', '\\"')}"`;
}

// The NSPredicate an XCTest query finds a find's elements with, wider than the find (describe
// picks among label, title and value); null when the find names no text to query by.
function predicateOf({ name, test_id: testId, text }) {
  const anyOf = (keys, value) => `(${keys.map((key) => `${key} == ${predicateLiteral(value)}`).join(" OR ")})`;
  const clauses = [];
  if (name !== undefined) clauses.push(anyOf(["label", "title", "placeholderValue"], name));
  if (testId !== undefined) clauses.push(anyOf(["identifier"], testId));
  if (text !== undefined) clauses.push(anyOf(["value", "label", "title"], text));
  return clauses.length > 0 ? clauses.join(" AND ") : null;
}

export function createDriver({ servers, remote, evidenceDirectory, host, stage = () => {}, actionTimeoutMs = ACTION_TIMEOUT_MS, clickAnswerWaitMs = CLICK_ANSWER_WAIT_MS, previousAppearanceFile = PREVIOUS_APPEARANCE_FILE, crashReports = CRASH_REPORTS }) {
  let browser = null;
  let target = null;
  let pid = null;
  let processName = null;
  let launchedAt = 0;
  let reportRoot = null;
  let stops = 0;
  let generation = 0;
  let ids = new Map();
  let paths = [];
  let report = [];
  let pictures = 0;
  let installedApp = null;
  let installs = null;
  // The copies install registered with Launch Services, unregistered at close: a copy left
  // registered is a second app of the bundle id, which a later launch by bundle id may pick.
  const registered = new Set();
  const systemAppearance = createSystemAppearance({ runTool: host.run, previousAppearanceFile });
  let catalogEntry = null;
  let roots = [];
  let feed = null;
  let relaunchStandIn = null;
  let screenScale = null;
  let lastSource = null;
  // The elements found by a query past a snapshot cut short, by their handle's index.
  let queried = [];
  let missesKept = 0;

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

  // A click answered within its wait, or delivered: an error past the wait is only logged.
  async function clicked(method, where) {
    let timer;
    const answer = execute(method, where);
    const waited = new Promise((resolve) => {
      timer = setTimeout(() => resolve(false), clickAnswerWaitMs);
    });
    try {
      const answered = await Promise.race([answer.then(() => true), waited]);
      if (!answered) answer.catch((error) => stage(`a late ${method} failed: ${error.message}`));
    } finally {
      clearTimeout(timer);
    }
  }

  function newView() {
    generation += 1;
    ids = new Map();
    paths = [];
    report = [];
    queried = [];
  }

  function handleOf(node) {
    if (!ids.has(node.path)) {
      ids.set(node.path, paths.length);
      paths.push(signatureOf(node));
    }
    return `${generation}.${ids.get(node.path)}`;
  }

  function toWire(node, depth = Infinity) {
    const wire = { ...describe(node), handle: handleOf(node) };
    if (depth > 1 && node.children.length > 0) wire.children = node.children.map((child) => toWire(child, depth - 1));
    return wire;
  }

  async function source() {
    lastSource = await bounded(running().getPageSource());
    return parseSource(lastSource);
  }

  // The page source a find matched nothing in, kept as evidence for the first few misses of a
  // session: what the app showed is what tells a missing element from a wrongly read one.
  async function keepMissedSource() {
    if (missesKept >= MISSES_KEPT || lastSource === null) return;
    missesKept += 1;
    await writeFile(join(evidenceDirectory, await evidenceFile("find-miss", "xml")), lastSource).catch(() => {});
  }

  // A handle's generation and kind: a page source node's (1.4), the app report's (1.r4), or a
  // queried element's (1.q4).
  function parseHandle(handle) {
    const match = /^(\d+)\.([rq]?)(\d+)$/.exec(handle);
    if (!match) throw new AdapterError("not_found", `${handle} is not a handle`);
    if (Number(match[1]) !== generation) throw new AdapterError("stale", `${handle} belongs to an earlier view; find the element again`);
    return { fromReport: match[2] === "r", fromQuery: match[2] === "q", index: Number(match[3]) };
  }

  function queriedIdOf(handle, index) {
    const entry = queried[index];
    if (!entry) throw new AdapterError("not_found", `${handle} is not a handle of this view`);
    return entry.elementId;
  }

  // The node a handle stands for in a fresh page source (a queried element read afresh), or not_found.
  async function nodeOf(handle, root = null) {
    const { fromReport, fromQuery, index } = parseHandle(handle);
    if (fromReport) throw new AdapterError("invalid_params", `${handle} is from the app's report: it has a frame, not an element; use it as a target`);
    if (fromQuery) return queriedNode(queriedIdOf(handle, index));
    const known = paths[index];
    if (!known) throw new AdapterError("not_found", `${handle} is not a handle of this view`);
    const node = nodeWithSignature(root ?? (await source()), known);
    if (!node) throw new AdapterError("not_found", `${handle} is no longer in the view`);
    return node;
  }

  async function elementIdOf(node) {
    const found = await bounded(running().findElement("xpath", queryOf(node.path)));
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
    const { fromReport, fromQuery, index } = parseHandle(where.handle);
    if (fromQuery) return { elementId: queriedIdOf(where.handle, index) };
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

  // A queried element as a page source node, read attribute by attribute; it has no parent or
  // children, since the query answers the element alone.
  async function queriedNode(elementId) {
    const browser = running();
    const attributes = {};
    for (const key of QUERIED_ATTRIBUTES) {
      const value = await bounded(browser.getElementAttribute(elementId, key));
      if (value !== null && value !== undefined) attributes[key] = String(value);
    }
    const rect = await bounded(browser.getElementRect(elementId));
    for (const key of ["x", "y", "width", "height"]) attributes[key] = String(rect[key]);
    const type = String(await bounded(browser.getElementTagName(elementId))).replace(/^XCUIElementType/, "");
    return { type, attributes, path: `query:${elementId}`, children: [], counts: {}, parent: null };
  }

  // The elements XCTest's query finds for what a find asked, with their handles: none when the
  // find names nothing to query by (a role alone).
  async function queriedElements(wanted) {
    const predicate = predicateOf(wanted);
    if (!predicate) return [];
    const found = await bounded(running().findElements("predicate string", predicate));
    const elements = [];
    for (const reference of found ?? []) {
      const elementId = reference?.[ELEMENT_KEY] ?? reference?.ELEMENT;
      if (!elementId) continue;
      const element = describe(await queriedNode(elementId));
      if (!isWanted(element, wanted)) continue;
      queried.push({ elementId });
      elements.push({ ...element, handle: `${generation}.q${queried.length - 1}` });
    }
    return elements;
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
    return [...(target.launch_arguments ?? []), ...(catalogEntry ? entryArguments(catalogOf(target), catalogEntry) : [])];
  }

  // The app's copy to launch: the installed build's, the target's built app, or the one Launch
  // Services knows by bundle id.
  function appPath() {
    return installedApp ?? target.app_path ?? null;
  }

  function whichApp() {
    return appPath() ? { path: appPath() } : { bundleId: target.bundle_id };
  }

  function environment() {
    const updater = feed ? { [target.update.feed_url_env]: feed.latestUrl, [target.update.relaunch_env]: relaunchStandIn } : {};
    return { ...(target.environment ?? {}), ...updater, [REPORT_ROOT]: reportRoot };
  }

  async function stopFeed() {
    const stopping = feed;
    feed = null;
    if (stopping) await stopping.stop();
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

  // Ends every running copy of bundleId, not only the one this driver launched, and waits until
  // Launch Services lists none: XCTest launches an app by bundle id and waits for the copy it asked
  // for, so one left running (another registered build, or one a deep link opened) holds the next
  // launch until it times out.
  async function endInstances(bundleId) {
    const deadline = Date.now() + INSTANCES_END_MS;
    let running = await host.appPids(bundleId);
    while (running.length > 0) {
      stage(`end ${bundleId}: ending pid ${running.join(", ")}`);
      running.forEach((each) => host.kill(each));
      if (Date.now() >= deadline) return;
      await pause(SETTLE_MS / 3);
      running = await host.appPids(bundleId);
    }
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

  // Starts the app the app's own update helper asked for, once the app it replaces has quit.
  async function followUpdate(waitSeconds) {
    session();
    if (!feed) throw new AdapterError("invalid_params", "no update feed is served: install a build with a feed first");
    const app = await awaitRelaunch(reportRoot, waitSeconds);
    const info = await bundleInfo(app, host.run);
    if (info.bundleId !== target.bundle_id) throw new AdapterError("not_found", `the update helper asked to start ${app}, which is not ${target.bundle_id}`);
    const until = Date.now() + QUIT_WAIT_MS;
    while (pid && host.alive(pid) && Date.now() < until) await pause(SETTLE_MS);
    endApp();
    installedApp = app;
    await launch();
    return { state: "running", app, version: info.version, build: info.build };
  }

  // The scroll area a scroll acts on: the element's own, or the innermost one under the point.
  async function scrollAreaAt(where, root) {
    if (where.handle) {
      const node = await nodeOf(where.handle, root);
      const area = CLIPPING_TYPES.has(node.type) ? node : scrollAreaOf(node);
      if (!area) throw new AdapterError("not_found", `${where.handle} is not in a scroll area`);
      return area;
    }
    const { x, y } = where.point;
    const under = flatten(root).filter((node) => {
      const frame = frameOf(node);
      return CLIPPING_TYPES.has(node.type) && isVisible(node) && x >= frame.x && x <= frame.x + frame.width && y >= frame.y && y <= frame.y + frame.height;
    });
    if (under.length === 0) throw new AdapterError("not_found", `no scroll area is under (${x}, ${y})`);
    return under[under.length - 1];
  }

  // The texts a scroll area shows, top to bottom: where each is, by its text.
  function shownTexts(area) {
    return flatten(area)
      .filter((node) => node !== area && roleOf(node) === "text" && isVisible(node))
      .map((node) => ({ text: describe(node).text ?? describe(node).name, frame: frameOf(node) }))
      .filter((each) => each.text)
      .sort((first, second) => first.frame.y - second.frame.y || first.frame.x - second.frame.x);
  }

  // The area at where, as a fresh page source shows it: its frame, its path and its texts.
  async function areaNow(where, known = null) {
    const root = await source();
    const area = known ? nodeAt(root, known) : await scrollAreaAt(where, root);
    if (!area) throw new AdapterError("not_found", "the scroll area is no longer in the view");
    return { path: area.path, frame: frameOf(area), texts: shownTexts(area) };
  }

  // How far the content moved between two looks at the area: by the first text both show once.
  function movedBetween(before, after) {
    const once = (texts) => new Map(texts.filter((each) => texts.filter((other) => other.text === each.text).length === 1).map((each) => [each.text, each.frame]));
    const earlier = once(before.texts);
    for (const [text, frame] of once(after.texts)) {
      if (earlier.has(text)) return { x: earlier.get(text).x - frame.x, y: earlier.get(text).y - frame.y };
    }
    return null;
  }

  const signature = (look) => JSON.stringify(look.texts.map((each) => [each.text, Math.round(each.frame.x), Math.round(each.frame.y)]));

  async function scrollBy(where, area, x, y) {
    const at = where.point ? where.point : center(area.frame);
    await execute("macos: scroll", { x: at.x, y: at.y, deltaX: -x, deltaY: -y });
    await pause(SETTLE_MS / 3);
  }

  async function scrollDelta(where, x, y) {
    const before = await areaNow(where);
    await scrollBy(where, before, x, y);
    const moved = movedBetween(before, await areaNow(where, before.path));
    return moved ? { moved } : {};
  }

  async function scrollToEdge(where, edge) {
    let look = await areaNow(where);
    const step = Math.max(look.frame.height * 0.9, 50) * (edge === "bottom" ? 1 : -1);
    let still = 0;
    let rounds = 0;
    while (still < EDGE_STILL && rounds < EDGE_ROUNDS) {
      await scrollBy(where, look, 0, step);
      await pause(SETTLE_MS);
      rounds += 1;
      const next = await areaNow(where, look.path);
      still = signature(next) === signature(look) ? still + 1 : 0;
      look = next;
    }
    const visible = { first: look.texts[0]?.text ?? null, last: look.texts[look.texts.length - 1]?.text ?? null };
    return { at_edge: still >= EDGE_STILL, rounds, scroll_area: look.frame, visible };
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
      if (appTarget.bundle_id !== target?.bundle_id) {
        installedApp = null;
        await stopFeed();
      }
      target = appTarget;
      await systemAppearance.restore();
      catalogEntry = null;
      await endInstances(target.bundle_id);
      stage(`start ${target.bundle_id}: waiting for the servers`);
      const { appiumPort, wdaUrl } = await servers.get();
      stage(`start ${target.bundle_id}: requesting a Mac2 session`);
      reportRoot = target.environment?.[REPORT_ROOT] ?? (await mkdtemp(join(tmpdir(), "macos-appium-report-")));
      roots.push(await rootReading(reportRoot));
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
            ...(appPath() ? { "appium:appPath": appPath() } : {}),
            "appium:arguments": launchArguments(),
            "appium:environment": environment(),
            "appium:webDriverAgentMacUrl": wdaUrl,
            "appium:newCommandTimeout": 0,
          },
        });
      } catch (error) {
        const detail = `the Mac2 session did not start: ${String(error?.message ?? error).trim()}`;
        stage(`start ${target.bundle_id}: ${detail}`);
        throw new AdapterError("environment_fault", detail);
      }
      if (stops !== stopsBefore) {
        await Promise.race([session.deleteSession().catch(() => {}), pause(SESSION_END_MS)]);
        throw new AdapterError("app_crashed", "the app was stopped while it started");
      }
      browser = session;
      await findPid();
      await checkAccessibility();
      newView();
      const launched = (await host.appInstances(target.bundle_id)).find((instance) => instance.pid === pid);
      stage(`start ${target.bundle_id}: running as pid ${pid} from ${launched?.path ?? "an unknown path"}`);
      return { state: "running" };
    },

    async stop() {
      stops += 1;
      endApp();
      await endSession();
      if (target) await endInstances(target.bundle_id);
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

    async relaunch({ follow_update: follow = false, wait_seconds: waitSeconds = FOLLOW_WAIT_SECONDS } = {}) {
      return follow ? followUpdate(waitSeconds) : relaunchApp();
    },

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
        .filter(({ element }) => isWanted(element, wanted))
        .map(({ node }) => toWire(node, 1));
      if (elements.length === 0 && !within && isCutShort(root)) elements.push(...(await queriedElements(wanted)));
      if (elements.length === 0) {
        await keepMissedSource();
        throw new AdapterError("not_found", `nothing matches ${JSON.stringify(Object.fromEntries(Object.entries(wanted).filter(([, value]) => value !== undefined)))}`);
      }
      return { elements };
    },

    async read({ handle }) {
      return { element: { ...describe(await nodeOf(handle)), handle } };
    },

    async click({ target: clickTarget, button = "left", count = 1 }) {
      const where = await located(clickTarget);
      if (button === "right") await clicked("macos: rightClick", where);
      else if (count === 2) await clicked("macos: doubleClick", where);
      else for (let click = 0; click < count; click += 1) await clicked("macos: click", where);
      return {};
    },

    // Text goes in through XCUIElement typeText (WebDriver's send keys) on an element; with no
    // element, one key at a time, since `macos: keys` takes single keys only.
    async type({ target: typeTarget, text, replace = false }) {
      const where = typeTarget ? await located(typeTarget) : null;
      if (where) await execute("macos: click", where);
      if (replace) await execute("macos: keys", { keys: [keyPress("a", ["meta"]), keyPress("Backspace")] });
      if (text === "") return {};
      if (where?.elementId) await bounded(running().elementSendKeys(where.elementId, text));
      else await execute("macos: keys", { keys: typedKeys(text) });
      return {};
    },

    async key({ key, modifiers = [] }) {
      await execute("macos: keys", { keys: [keyPress(key, modifiers)] });
      return {};
    },

    // A delta (points, or lines of LINE_POINTS) answers how far the content moved; an edge scroll
    // scrolls a page at a time until the content stops moving, past every page the area loads.
    async scroll({ target: scrollTarget, x = 0, y = 0, lines, to, reveal }) {
      if (reveal) {
        await revealed(reveal);
        await pause(SETTLE_MS / 3);
        return {};
      }
      if (to) return scrollToEdge(scrollTarget, to);
      return lines === undefined ? scrollDelta(scrollTarget, x, y) : scrollDelta(scrollTarget, 0, lines * LINE_POINTS);
    },

    // One mouse drag as W3C pointer actions, which XCTest posts as HID events: pressed at from,
    // held for hold_ms, moved to to in `steps` moves, released there. Points are the screen's; the
    // actions take them from the app's frame.
    async drag({ from, to, hold_ms: holdMs = 0, steps = DRAG_STEPS }) {
      await checkOnApp([from.point, to.point].filter(Boolean));
      const root = await source();
      const origin = frameOf(root);
      const start = await pointOf(from);
      const end = await pointOf(to);
      const at = (fraction) => ({ x: Math.round(start.x + (end.x - start.x) * fraction - origin.x), y: Math.round(start.y + (end.y - start.y) * fraction - origin.y) });
      const moveTo = (fraction, duration) => [{ type: "pointerMove", duration, origin: "viewport", ...at(fraction) }, MOVE_GAP];
      const actions = [
        ...moveTo(0, SHORTEST_MOVE_MS),
        { type: "pointerDown", button: 0 },
        { type: "pause", duration: holdMs },
        ...Array.from({ length: steps }, (_each, step) => moveTo((step + 1) / steps, DRAG_MOVE_MS)).flat(),
        { type: "pointerUp", button: 0 },
      ];
      await bounded(running().performActions([{ type: "pointer", id: "mouse", parameters: { pointerType: "mouse" }, actions }]));
      await bounded(running().releaseActions()).catch(() => {});
      return { via: "hid", moves: steps };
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

    // The app follows the desktop user's appearance, which the adapter sets (system_appearance.mjs)
    // and puts back at the next start and at close. The app is relaunched on it: an app that did
    // not take the theme-changed notification reads it as it launches.
    async appearance({ mode }) {
      await systemAppearance.force(mode);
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

    // The gallery draws the entry with no window: its program, the running app's, run with the
    // catalog's draw_arguments into a new folder under the evidence directory.
    async catalog_draw({ component, state, width, appearance }) {
      const catalog = catalogOf(target);
      running();
      const executable = await host.executablePath(pid);
      if (!executable) throw new AdapterError("app_crashed", "the app is no longer running");
      await mkdir(evidenceDirectory, { recursive: true });
      const pictures = await drawEntry({ catalog, executable, environment: environment(), runTool: host.run, evidenceDirectory, entry: { component, state, width, appearance } });
      return { pictures };
    },

    // What the app logged that no earlier call returned, from one of the session's roots (one per
    // start, numbered from 1; the last start's by default).
    async requests({ method, path, root } = {}) {
      session();
      const number = root ?? roots.length;
      const reading = roots[number - 1];
      if (!reading) throw new AdapterError("invalid_params", `the session has no root ${number}: its roots are 1 to ${roots.length}`);
      return { ...(await takeRequests(reading, { method, path })), root: number };
    },

    // The build's app replaces the session's app: copied, registered, and relaunched when the app
    // runs, so the next look sees the installed build. With a feed, the feed build's folder is
    // served to the app's own updater (target.update) from then on.
    async install({ build, feed: feedBuild }) {
      session();
      if (feedBuild !== undefined && !target.update) throw new AdapterError("invalid_params", `${target.bundle_id}'s target names no update (feed_url_env, relaunch_env): its updater cannot be pointed at a feed`);
      const feedFolder = feedBuild === undefined ? null : target.builds?.[feedBuild];
      if (feedBuild !== undefined && !feedFolder) throw new AdapterError("invalid_params", `the target gives no artifact for the build ${feedBuild}: its builds are ${Object.keys(target.builds ?? {}).join(", ") || "none"}`);
      installs ??= await mkdtemp(join(tmpdir(), "macos-appium-installs-"));
      installedApp = await installBuild({ builds: target.builds, build, installs, runTool: host.run });
      registered.add(installedApp);
      if (feedFolder) {
        await stopFeed();
        feed = await startFeed(feedFolder);
        relaunchStandIn = await writeRelaunchStandIn(join(installs, "bin"));
      }
      if (feedFolder || host.alive(pid)) await relaunchApp();
      return feed && feedFolder ? { installed: build, feed: { mode: feed.mode(), url: feed.latestUrl } } : { installed: build };
    },

    // The feed install serves: its mode, switched when asked, and the requests it answered.
    async update_feed({ mode } = {}) {
      if (!feed) throw new AdapterError("invalid_params", "no update feed is served: install a build with a feed first");
      if (mode !== undefined) feed.setMode(mode);
      return { mode: feed.mode(), url: feed.latestUrl, requests: feed.requests() };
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
      await stopFeed();
      for (const app of registered) await host.run(LSREGISTER, ["-u", app]).catch(() => {});
      registered.clear();
      await systemAppearance.restore().catch((error) => stage(`close: the appearance was not put back: ${error.message}`));
      await servers.stop();
    },
  };
}
