// The protocol's methods on a macOS app, through the Appium server's Mac2 driver (WebDriverAgentMac,
// XCTest) with WebdriverIO. One driver drives one app: `start` opens a Mac2 session, which launches
// the app by its bundle id, `stop` ends the app and the session. `servers` holds the servers
// (host.mjs startedEarly), the same ones for the adapter's life; `close` stops them.
//
// Look, find and read read one page source each (source_model.mjs). WebDriverAgentMac snapshots the
// whole app for every request it answers, one request at a time, so a page source, which carries
// every element, costs what one attribute read of one element costs: a find matches its fields
// against the source's nodes (matchesFind) and describes the first FIND_LIMIT with no further call,
// and the stage log has each find's time. An element shows in a find as in a look (isVisible).
// Handles are "<generation>.<id>": the id stands for a node of the view, by its path in the page
// source and the identifier it had. Its element id is found only when an action needs one, by
// WebDriverAgentMac's XPath (boundQueryOf), and kept. The generation moves on whenever the view is
// replaced (start, open, relaunch): XCTest finds an element again by its query, so
// after a relaunch an old id would act on the new app's element; a handle of an earlier generation
// is stale. Handles of the app's own element report are "<generation>.r<n>" and stand for the
// element's frame.
//
// `stop` and `status` go by the app's pid, never through WebDriverAgentMac, so they answer while a
// call waits on an app that does not respond.
//
// `install` copies a build's app (install.mjs) and every later launch opens that copy by its path;
// with a feed it also serves that feed to the app's own updater (feed.mjs, update.mjs), and
// `relaunch {follow_update}` starts the app the updater asks for. `open {component, state}`
// opens a catalog entry (in the gallery that runs, when it stays open, else in a new launch of it) and `catalog_draw` has the gallery draw a list in one run, with no window
// (catalog.mjs); `requests` reads what the app logged under its QA root that no earlier call
// returned (requests.mjs); `look {crop}` cuts the region out of a new screenshot (png.mjs).
//
// The QA root is the product's, never the adapter's: the target's `qa_root` names the variable the
// app reads the folder from (`env`), its element report in it (`element_report`, `{pid}` filled in)
// and its request logs (`request_logs`). The adapter makes the folder and sets that variable for
// each start; a product whose target names no QA root gets no variable, and `look {app_report}` and
// `requests` answer gap.
//
// Pointer input is the OS's: clicks, scrolls and drags go through XCTest's event synthesis, which
// posts HID events as a mouse does, so a drag answers via "hid".
import { copyFile, mkdir, mkdtemp, readFile, readdir, rm, stat, writeFile } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { catalogOf, drawEntries, entryArguments, followArguments, listEntries, requestEntry, staysOpen } from "./catalog.mjs";
import { awaitShown, clearRequest, writeRequest } from "./app_requests.mjs";
import { changedBy } from "./screen_change.mjs";
import { AdapterError, fromWebDriver } from "./errors.mjs";
import { PROVISIONING_HINT } from "./host.mjs";
import { LSREGISTER, installBuild } from "./install.mjs";
import { keyPress, typedKeys } from "./keys.mjs";
import { cropPng } from "./png.mjs";
import { CALL_BUDGET_MS, FIND_LIMIT, findResult } from "./protocol.mjs";
import { startFeed } from "./feed.mjs";
import { createSystemAppearance, PREVIOUS_APPEARANCE_FILE } from "./system_appearance.mjs";
import { rootReading, takeRequests } from "./requests.mjs";
import { boundQueryOf, describe, flatten, frameOf, isVisible, nodeAt, nodesMatching, overlaps, parseSource, roleOf, scrollAreaOf, windowView } from "./source_model.mjs";
import { awaitRelaunch, bundleInfo, infoValue, writeRelaunchStandIn } from "./update.mjs";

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
const CRASH_REPORTS = join(homedir(), "Library", "Logs", "DiagnosticReports");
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
// An edge scroll of an area with no scroll bar in the view scrolls EDGE_PAGES of it at a time until
// the content stays where it is EDGE_STILL times. XCTest plays a scroll at about 5 points per ms,
// however long the content is, so an area with a bar has its knob dragged to the end instead.
const EDGE_PAGES = 3;
const EDGE_STILL = 2;
// The bar's end counts as the content's when a nudge of the wheel past it, and a rest for a page that
// comes late, leave the bar where it is. The nudge tells the bar what grew while its knob was held:
// AppKit moves no knob under the mouse, and after the release the bar goes on reading its end.
const EDGE_REST_MS = 1_000;
const EDGE_NUDGE = 48;
// How long a context menu has to show its items after the right click.
const MENU_WAIT_MS = 2_000;
const LINE_POINTS = 16;
// XCTest answers a scroll or a drag before the app has drawn what it did, so the view is read until
// it changed and two reads agree: within SETTLED_WITHIN_MS, and for CHANGE_WAIT_MS at most while it
// is as it was, when the act changed nothing.
const CHANGE_WAIT_MS = 1_500;
const SETTLED_WITHIN_MS = 5_000;
// How long a click, a typing or a key has to show in the app's own report, which it writes a moment
// after its last change.
const REPORTED_WITHIN_MS = 1_000;
const SETTLE_POLL_MS = 50;
// The menu bar at the most pixels it takes (a notched Mac's, at 2 a point): its clock changes by itself.
const MENU_BAR_STRIP_PX = 76;
// How long a drag rests over its target before it lets go, as a person does: the app shows where the
// row would land and takes the drop there. The end-to-end tests' drag (HomeTests.swift) rests so.
const DROP_HOLD_MS = 500;
const FOLLOW_WAIT_SECONDS = 60;
const QUIT_WAIT_MS = 10_000;
// XCUIApplication.State.notRunning; unknown is 0, the running states are above it.
const XCTEST_NOT_RUNNING = 1;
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

// The folder the app writes its QA reports in, for a target that names a QA root: the one its
// environment already sets, else a new one; null for a target that names none.
export async function prepareQaRootFolder(target) {
  const variable = target.qa_root?.env;
  if (!variable) return null;
  return target.environment?.[variable] ?? (await mkdtemp(join(tmpdir(), "macos-appium-qa-root-")));
}

export function createDriver({ servers, remote, evidenceDirectory, host, stage = () => {}, actionTimeoutMs = ACTION_TIMEOUT_MS, callBudgetMs = CALL_BUDGET_MS, changeWaitMs = CHANGE_WAIT_MS, reportedWithinMs = REPORTED_WITHIN_MS, edgeRestMs = EDGE_REST_MS, previousAppearanceFile = PREVIOUS_APPEARANCE_FILE, crashReports = CRASH_REPORTS, instancesEndMs = INSTANCES_END_MS }) {
  let browser = null;
  let target = null;
  // What host lookups say of themselves (a Launch Services listing that failed), each distinct line
  // once a session: a lookup polled every few hundred ms would say it again and again.
  const said = new Set();
  const sayOnce = (line) => {
    if (said.has(line)) return;
    said.add(line);
    stage(line);
  };
  let pid = null;
  let processName = null;
  let launchedAt = 0;
  let qaRootFolder = null;
  let stops = 0;
  let generation = 0;
  // What each handle of the view stands for: a node's path, its identifier and the XPath that finds it.
  let handles = [];
  let lookHandles = new Map();
  let report = [];
  let pictures = 0;
  let installedApp = null;
  let installs = null;
  // The copies install registered with Launch Services, unregistered at close: a copy left
  // registered is a second app of the bundle id, which a later launch by bundle id may pick.
  const registered = new Set();
  const systemAppearance = createSystemAppearance({ runTool: host.run, previousAppearanceFile, alive: host.alive });
  let catalogEntry = null;
  // What a gallery that stays open reads (catalog.mjs), in a folder of the session's, and how many were asked.
  let requestFile = null;
  let entriesAsked = 0;
  let requestsAsked = 0;
  let roots = [];
  let feed = null;
  let relaunchStandIn = null;
  let relaunchRequests = null;
  let screenDensity = null;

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

  // A method is done once WebDriverAgentMac answers it, never before: a refusal may take seconds.
  // XCTest answers an action once the app is idle again, which an open menu or modal dialog leaves it,
  // so an action that gets no answer is one that hangs the app: a timeout.
  const execute = (method, args = {}) => bounded(running().execute(method, args));

  function newView() {
    generation += 1;
    handles = [];
    lookHandles = new Map();
    report = [];
  }

  function handleFor(entry) {
    handles.push(entry);
    return `${generation}.${handles.length - 1}`;
  }

  // A node's handle: one per node of the view.
  function lookHandleOf(node) {
    if (!lookHandles.has(node.path)) lookHandles.set(node.path, handleFor({ query: boundQueryOf(node), path: node.path, identifier: node.attributes.identifier ?? null }));
    return lookHandles.get(node.path);
  }

  function toWire(node, depth = Infinity) {
    const wire = { ...describe(node), handle: lookHandleOf(node) };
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

  // What an element's handle stands for; a handle of the app's report stands for a frame only.
  function entryOf(handle) {
    const { fromReport, index } = parseHandle(handle);
    if (fromReport) throw new AdapterError("invalid_params", `${handle} is from the app's report: it has a frame, not an element; use it as a target`);
    const entry = handles[index];
    if (!entry) throw new AdapterError("not_found", `${handle} is not a handle of this view`);
    return entry;
  }

  // The WebDriver element id a handle stands for now, found for each action and never kept: an app
  // that builds a row again gives it a new element, and WebDriverAgentMac goes on answering that the
  // id of the old one is not in the view.
  async function elementIdOf(handle) {
    const entry = entryOf(handle);
    const findAt = async (query) =>
      idOfFound(
        await bounded(running().findElement("xpath", query)).catch((error) => {
          if (error.code === "not_found") return null;
          throw error;
        }),
      );
    const id = (await findAt(entry.query)) ?? (entry.identifier ? await findAt(boundQueryOf(nodeOf(handle, await source()))) : null);
    if (!id) throw new AdapterError("stale", `${handle} is no longer in the view; find the element again`);
    return id;
  }

  // The element id WebdriverIO answers a find with; a miss answers an error value, not a throw.
  function idOfFound(found) {
    return found?.[ELEMENT_KEY] ?? found?.ELEMENT ?? null;
  }

  // The node of a handle's element in a page source: the node at its path, while it has the
  // identifier it had, else the only node with that identifier (the view changed around it).
  function nodeOf(handle, root) {
    const entry = entryOf(handle);
    let node = nodeAt(root, entry.path);
    if (node && (node.attributes.identifier ?? null) !== entry.identifier) node = null;
    if (!node && entry.identifier) {
      const named = flatten(root).filter((each) => each.attributes.identifier === entry.identifier);
      if (named.length === 1) [node] = named;
    }
    if (!node) throw new AdapterError("stale", `${handle} is no longer in the view; find the element again`);
    return node;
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
    return { elementId: await elementIdOf(where.handle) };
  }

  async function pointOf(where) {
    if (where.point) return where.point;
    if (parseHandle(where.handle).fromReport) return located(where);
    return center(frameOf(nodeOf(where.handle, await source())));
  }

  async function evidenceFile(prefix, extension) {
    await mkdir(evidenceDirectory, { recursive: true });
    pictures += 1;
    return `${prefix}-${process.pid}-${pictures}.${extension}`;
  }

  // The screen's pixels per point, the px an app is laid out in. The driver and the protocol speak
  // points; only a picture is in pixels. The screen keeps its density, so one screenshot's width
  // tells it for the adapter's life.
  async function densityOfScreen(pictureWidth) {
    screenDensity ??= pictureWidth / (await host.screenWidthPoints());
    return screenDensity;
  }

  // A picture of one region of the screen (frame, in points), of all of it when there is none, and
  // the frame it shows: the region clamped to the screen, on whole pixels.
  async function screenshot(frame) {
    const whole = Buffer.from(await bounded(running().takeScreenshot()), "base64");
    const screen = pngSize(whole);
    const density = await densityOfScreen(screen.width);
    if (frame && !overlaps(frame, { x: 0, y: 0, width: screen.width / density, height: screen.height / density })) {
      throw new AdapterError("not_found", `the region ${JSON.stringify(frame)} is off the screen (${screen.width / density} by ${screen.height / density} px, counted from its top left corner). What a scroll area hides is brought into view by ui_scroll with reveal, its handle, and pictured in that call with look: "window"`);
    }
    const cut = frame
      ? cropPng(whole, { x: frame.x * density, y: frame.y * density, width: frame.width * density, height: frame.height * density })
      : { bytes: whole, x: 0, y: 0, ...screen };
    const name = await evidenceFile("look", "png");
    await writeFile(join(evidenceDirectory, name), cut.bytes);
    return {
      picture: name,
      frame: { x: cut.x / density, y: cut.y / density, width: cut.width / density, height: cut.height / density },
      pixel_density: density,
      picture_size: { width: cut.width, height: cut.height },
    };
  }

  // Puts the app's window, of this size in points, in the middle of the screen, so a picture of the
  // screen shows it whole and at the same place each time.
  async function centerWindow({ width, height }) {
    const screen = pngSize(Buffer.from(await bounded(running().takeScreenshot()), "base64"));
    const density = await densityOfScreen(screen.width);
    const before = (screenSide, side) => Math.max(0, Math.round((screenSide / density - side) / 2));
    await execute("macos: adjustWindow", { x: before(screen.width, width), y: before(screen.height, height) });
  }

  // What a look's target shows: the whole screen, the region crop gives, or the app's window with
  // what it has open (windowView).
  async function pictureOf({ target: pictured, crop, node, root }) {
    if (pictured === "screen") return screenshot(null);
    if (pictured === "crop") return screenshot(crop);
    const view = windowView(root, node);
    if (!view) throw new AdapterError("not_found", `${target.bundle_id} shows no window: look at the screen (target screen), or bring its window up first`);
    const picture = await screenshot(view.frame);
    return view.notShown.length === 0 ? picture : { ...picture, not_shown: view.notShown };
  }

  function launchArguments() {
    const given = target.launch_arguments ?? [];
    if (staysOpen(target.catalog)) return [...given, ...followArguments(target.catalog, requestFile)];
    return [...given, ...(catalogEntry ? entryArguments(catalogOf(target), catalogEntry) : [])];
  }

  // The entry in the gallery that runs, with the Mac in its appearance first, as the gallery follows it.
  async function openInOpenGallery(entry) {
    if (!entry.appearance || !entry.window) throw new AdapterError("invalid_params", "an entry is opened at a window size and in an appearance: the call names both");
    await systemAppearance.switchTo(entry.appearance);
    entriesAsked += 1;
    await requestEntry(requestFile, entriesAsked, entry);
    if (!host.alive(pid)) await relaunchApp();
    await awaitShown(requestFile, entriesAsked, { alive: () => host.alive(pid), app: "the gallery", what: "the entry" });
    await execute("macos: activateApp", { bundleId: target.bundle_id });
    newView();
    return {};
  }

  // A catalog's own program, run apart from the app: the running app's, or, of an app that is not started
  // (builtTarget), the one its build left.
  async function catalogProgram(builtTarget) {
    if (!builtTarget) {
      running();
      const executable = await host.executablePath(pid);
      if (!executable) throw new AdapterError("app_crashed", "the app is no longer running");
      return { catalog: catalogOf(target), executable, variables: environment() };
    }
    if (!builtTarget.app_path) throw new AdapterError("invalid_params", `${builtTarget.bundle_id}'s target names no built app (app_path) whose program lists or draws its catalog`);
    const program = builtTarget.executable ?? join("Contents/MacOS", await infoValue(builtTarget.app_path, "CFBundleExecutable", host.run));
    return { catalog: catalogOf(builtTarget), executable: join(builtTarget.app_path, program), variables: builtTarget.environment ?? {} };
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
    const qaRoot = qaRootFolder ? { [target.qa_root.env]: qaRootFolder } : {};
    return { ...(target.environment ?? {}), ...updater, ...qaRoot };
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

  // A target launched through another app's bundle (a gallery the QA build carries as a helper)
  // names the program it runs: a process running any other one is not this target, never taken
  // for it.
  async function checkExecutable() {
    if (!target.executable) return;
    const running = await host.executablePath(pid);
    if (!running?.endsWith(`/${target.executable}`)) {
      endApp();
      throw new AdapterError("app_crashed", `${target.bundle_id} started ${running ?? "a program that is gone"}, not ${target.executable}: this target is not that app`);
    }
  }

  // Without Accessibility, WebDriverAgentMac drives the app but reads none of its windows' traits.
  async function checkAccessibility() {
    const windows = await execute("macos: listWindows");
    if (Array.isArray(windows) && windows.some((window) => window.isMain === null)) {
      throw new AdapterError("environment_fault", `WebDriverAgentMac has no Accessibility grant on this Mac: ${PROVISIONING_HINT}`, "accessibility-grant");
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
  // launch until it times out. A copy that outlives its KILL is an error naming it.
  async function endInstances(bundleId) {
    const deadline = Date.now() + instancesEndMs;
    let running = await host.appPids(bundleId, { stage: sayOnce });
    while (running.length > 0) {
      stage(`end ${bundleId}: ending pid ${running.join(", ")}`);
      running.forEach((each) => host.kill(each));
      if (Date.now() >= deadline) throw new AdapterError("adapter_fault", `${bundleId} is still running ${instancesEndMs / 1000} s after it was killed (pid ${running.join(", ")})`);
      await pause(SETTLE_MS / 3);
      running = await host.appPids(bundleId, { stage: sayOnce });
    }
  }

  async function launch() {
    await clearOpenRequest();
    await bounded(session().execute("macos: launchApp", { ...whichApp(), arguments: launchArguments(), environment: environment() }));
    await findPid();
    newView();
  }

  // Ends the app for XCTest too, before a launch. XCTest starts an app only while it holds it for
  // not running: one it holds for running is brought to the front instead, and nothing starts. It
  // learns that an app quit on its own (its updater's quit) a moment after the process ended, so
  // the launch waits until XCTest itself says the app is not running.
  async function endForLaunch() {
    await bounded(session().execute("macos: terminateApp", { bundleId: target.bundle_id })).catch(() => {});
    endApp();
    const until = Date.now() + QUIT_WAIT_MS;
    while ((await bounded(session().execute("macos: queryAppState", whichApp()))) > XCTEST_NOT_RUNNING) {
      if (Date.now() >= until) throw new AdapterError("app_crashed", `XCTest still holds ${target.bundle_id} for running ${QUIT_WAIT_MS / 1000} s after it ended, so it cannot start it`);
      await pause(SETTLE_MS / 3);
    }
  }

  async function relaunchApp() {
    await endForLaunch();
    await launch();
    return { state: "running" };
  }

  // Starts the app the app's own update helper asked for, once the app it replaces has quit.
  async function followUpdate(waitSeconds) {
    session();
    if (!feed) throw new AdapterError("invalid_params", "no update feed is served: install a build with a feed first");
    const app = await awaitRelaunch(relaunchRequests, waitSeconds);
    const info = await bundleInfo(app, host.run);
    if (info.bundleId !== target.bundle_id) throw new AdapterError("not_found", `the update helper asked to start ${app}, which is not ${target.bundle_id}`);
    const until = Date.now() + QUIT_WAIT_MS;
    while (pid && host.alive(pid) && Date.now() < until) await pause(SETTLE_MS);
    installedApp = app;
    await endForLaunch();
    await launch();
    return { state: "running", app, version: info.version, build: info.build };
  }

  // A scroll's answer (how far the content moved, whether it reached its edge, what shows) is read
  // from page sources taken before and after: XCTest reports no scroll area's offset, nor which
  // element is under a point, nor an element's parent.
  //
  // Where a scroll with no target acts: the middle of the app's window, as a wheel over it would.
  async function windowMiddle() {
    const view = windowView(await source());
    if (!view) throw new AdapterError("not_found", "the app shows no window to scroll");
    return { point: center(view.frame) };
  }

  // The scroll area a scroll acts on: the element's own, or the innermost one under the point.
  async function scrollAreaAt(where, root) {
    if (where.handle) {
      const node = nodeOf(where.handle, root);
      const area = CLIPPING_TYPES.has(node.type) ? node : scrollAreaOf(node);
      if (!area) throw new AdapterError("not_found", `${where.handle} is not in a scroll area`);
      return area;
    }
    const { x, y } = where.point;
    const under = flatten(root).filter((node) => {
      const frame = frameOf(node);
      return CLIPPING_TYPES.has(node.type) && isVisible(node) && x >= frame.x && x <= frame.x + frame.width && y >= frame.y && y <= frame.y + frame.height;
    });
    if (under.length === 0) throw new AdapterError("not_found", `no scroll area is at ${x}, ${y}: name one with target`);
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
    return { path: area.path, frame: frameOf(area), texts: shownTexts(area), bar: verticalBar(area) };
  }

  // The area's own vertical scroll bar: where its track and its knob are, and how far down the
  // content is, from 0 to 1. Null when the view shows none.
  function verticalBar(area) {
    const bar = area.children.find((node) => node.type === "ScrollBar" && isVisible(node) && frameOf(node).height > frameOf(node).width);
    const knob = bar?.children.find((node) => node.type === "ValueIndicator");
    return knob ? { track: frameOf(bar), knob: frameOf(knob), value: Number(bar.attributes.value) } : null;
  }

  // How far the content moved between two looks at the area: the shift most of the texts both show
  // once made, none when none of them moved, so a heading that stays in place does not hide it; null
  // when no text shows in both.
  function movedBetween(before, after) {
    const once = (texts) => new Map(texts.filter((each) => texts.filter((other) => other.text === each.text).length === 1).map((each) => [each.text, each.frame]));
    const earlier = once(before.texts);
    const shifts = new Map();
    let shared = false;
    for (const [text, frame] of once(after.texts)) {
      if (!earlier.has(text)) continue;
      shared = true;
      const moved = { x: earlier.get(text).x - frame.x, y: earlier.get(text).y - frame.y };
      if (moved.x === 0 && moved.y === 0) continue;
      const key = `${Math.round(moved.x)},${Math.round(moved.y)}`;
      shifts.set(key, { moved, texts: (shifts.get(key)?.texts ?? 0) + 1 });
    }
    return [...shifts.values()].sort((first, second) => second.texts - first.texts)[0]?.moved ?? (shared ? { x: 0, y: 0 } : null);
  }

  // What `read` answers once the app has drawn an act's result, told by `drawn` (a look's
  // signature): not as it was before the act, unless it stays so for CHANGE_WAIT_MS, and twice alike.
  async function settledAfter(before, read, drawn) {
    const started = Date.now();
    let last = await read();
    for (;;) {
      await pause(SETTLE_POLL_MS);
      const next = await read();
      const waited = Date.now() - started;
      const unchanged = drawn(next) === drawn(before) && waited < changeWaitMs;
      if ((!unchanged && drawn(next) === drawn(last)) || waited >= SETTLED_WITHIN_MS) return next;
      last = next;
    }
  }

  // Where everything the app shows is, and what it says: what a drop changes.
  const placesOf = (root) => JSON.stringify(flatten(root).map((node) => [describe(node).name, describe(node).text, Math.round(frameOf(node).x), Math.round(frameOf(node).y)]));

  const signature = (look) => JSON.stringify(look.texts.map((each) => [each.text, Math.round(each.frame.x), Math.round(each.frame.y)]));

  // The system sends a scroll to what the pointer is over, and the pointer of a desktop nobody
  // has used since it started is over nothing: it is put on the point first.
  async function scrollAt(point, deltaX, deltaY) {
    await execute("macos: hover", { x: point.x, y: point.y });
    await execute("macos: scroll", { x: point.x, y: point.y, deltaX, deltaY });
  }

  async function scrollBy(where, area, x, y) {
    await scrollAt(where.point ? where.point : center(area.frame), -x, -y);
  }

  async function scrollDelta(where, x, y) {
    const before = await areaNow(where);
    await scrollBy(where, before, x, y);
    const moved = movedBetween(before, await settledAfter(before, () => areaNow(where, before.path), signature));
    return moved ? { moved } : {};
  }

  async function scrollToEdge(where, edge, deadline) {
    let look = await areaNow(where);
    const end = edge === "bottom" ? 1 : 0;
    let still = 0;
    let rounds = 0;
    let rested = false;
    const atEnd = () => look.bar?.value === end;
    const atEdge = () => (look.bar ? atEnd() && rested : still >= EDGE_STILL);
    while (!atEdge() && Date.now() < deadline) {
      const before = look;
      if (atEnd()) {
        await scrollBy(where, look, 0, edge === "bottom" ? EDGE_NUDGE : -EDGE_NUDGE);
        await pause(edgeRestMs);
        look = await areaNow(where, before.path);
        // The bar tells it, not the texts: a list at its end may show a running clock.
        rested = JSON.stringify(look.bar) === JSON.stringify(before.bar);
        continue;
      }
      rested = false;
      if (look.bar) await dragKnob(look.bar, edge);
      else await scrollBy(where, look, 0, Math.max(look.frame.height, 50) * EDGE_PAGES * (edge === "bottom" ? 1 : -1));
      rounds += 1;
      look = look.bar ? await settledAfter(before, () => areaNow(where, before.path), signature) : await areaNow(where, before.path);
      still = signature(look) === signature(before) ? still + 1 : 0;
    }
    const visible = { first: look.texts[0]?.text ?? null, last: look.texts[look.texts.length - 1]?.text ?? null };
    return { at_edge: atEdge(), rounds, scroll_area: look.frame, visible };
  }

  // The knob dragged by its middle to the track's end: it stops there, half of it short of the pointer.
  async function dragKnob({ track, knob }, edge) {
    await moveHeldMouse(center(knob), { x: center(knob).x, y: edge === "bottom" ? track.y + track.height : track.y });
  }

  // The mouse pressed at start, held there for holdMs, moved to end in `steps` moves, rested there
  // for DROP_HOLD_MS and released.
  async function moveHeldMouse(start, end, { holdMs = 0, steps = DRAG_STEPS } = {}) {
    const at = (fraction) => ({ x: Math.round(start.x + (end.x - start.x) * fraction), y: Math.round(start.y + (end.y - start.y) * fraction) });
    const moveTo = (fraction, duration) => [{ type: "pointerMove", duration, origin: "viewport", ...at(fraction) }, MOVE_GAP];
    const actions = [
      ...moveTo(0, SHORTEST_MOVE_MS),
      { type: "pointerDown", button: 0 },
      { type: "pause", duration: holdMs },
      ...Array.from({ length: steps }, (_each, step) => moveTo((step + 1) / steps, DRAG_MOVE_MS)).flat(),
      { type: "pause", duration: DROP_HOLD_MS },
      { type: "pointerUp", button: 0 },
    ];
    await bounded(running().performActions([{ type: "pointer", id: "mouse", parameters: { pointerType: "mouse" }, actions }]));
    // The drag is done, its button let go above: what this release answers changes nothing of it.
    await bounded(running().releaseActions()).catch((error) => stage(`the pointer's release after a drag failed: ${error.message}`));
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

  // The QA root the target names, with the part asked for; gap when the product declares none.
  function declaredQaRoot(part, tool) {
    const declared = target?.qa_root;
    if (!declared?.[part]) throw new AdapterError("gap", `${target?.bundle_id ?? "the app"}'s target names no ${part} in its qa_root (the product's ui.target.qa_root): the app writes nothing ${tool} can read`);
    return declared;
  }

  async function readReport() {
    const { env, element_report: reportPath } = declaredQaRoot("element_report", "look with app_report");
    const file = reportPath.replaceAll("{pid}", String(pid));
    try {
      return JSON.parse(await readFile(join(qaRootFolder, file), "utf8"));
    } catch (error) {
      throw new AdapterError("not_found", `the app wrote no element report at ${file} under its QA root (${env}: ${error.code ?? error.message})`);
    }
  }

  // What the app's own report says, as one text to compare, null for an app that writes none: the page,
  // the named elements and their places, which are selected or focused. Reading it asks the app nothing.
  async function reported() {
    if (!target?.qa_root?.element_report) return null;
    try {
      const { state, elements, windows } = await readReport();
      return JSON.stringify([state, elements, windows]);
    } catch {
      return null;
    }
  }

  // An action, and whether the screen changed after it, where that is known (screen_change.mjs). The whole
  // screen is compared, since a menu, a sheet or an alert opens over the app's window or beside it.
  async function acted(action) {
    const startedAt = Date.now();
    let spent = 0;
    const { changed } = await changedBy(
      async () => {
        const begun = Date.now();
        await action();
        spent = Date.now() - begun;
      },
      { picture: screenPicture, said: reported, within: reportedWithinMs, strip: MENU_BAR_STRIP_PX },
    );
    stage(`changed ${changed ?? "not known"}: told in ${Date.now() - startedAt - spent} ms`);
    return changed === undefined ? {} : { changed };
  }

  // The screen as XCTest pictures it, which holds no mouse pointer; null when it does not come, as from an
  // app the action quit (its updater's button).
  const screenPicture = async () => {
    try {
      return Buffer.from(await bounded(running().takeScreenshot()), "base64");
    } catch {
      return null;
    }
  };

  // The single values of the report's state: what the app says of itself now. Nothing before its first report.
  async function reportedState() {
    if (!target?.qa_root?.element_report) return {};
    const state = await readReport().then((written) => written.state ?? {}, () => null);
    return state === null ? {} : { report: Object.fromEntries(Object.entries(state).filter(([, value]) => value === null || typeof value !== "object")) };
  }

  // A request asked of an earlier launch is nobody's: the app that starts finds none.
  async function clearOpenRequest() {
    if (qaRootFolder && target.qa_root.open_request) await clearRequest(join(qaRootFolder, target.qa_root.open_request));
  }

  async function openRequested(request) {
    const { open_request: file } = declaredQaRoot("open_request", "open with a request");
    running();
    requestsAsked += 1;
    await writeRequest(join(qaRootFolder, file), requestsAsked, request);
    await awaitShown(join(qaRootFolder, file), requestsAsked, { alive: () => host.alive(pid), app: target.bundle_id });
    newView();
    return {};
  }

  // XCTest has no scroll into view on macOS: the element's scroll area, as a page source shows it
  // (XCTest answers no element's parent), is scrolled toward it until the source shows it.
  async function revealElement(handle, deadline) {
    for (let tries = 0; ; tries += 1) {
      const node = nodeOf(handle, await source());
      if (isVisible(node)) return;
      const area = scrollAreaOf(node);
      if (!area) throw new AdapterError("not_found", `${handle} is not in a scroll area and does not show`);
      const frame = frameOf(area);
      const distance = center(frameOf(node)).y - center(frame).y;
      if (tries >= REVEAL_TRIES || distance === 0 || Date.now() >= deadline) throw new AdapterError("timeout", `${handle} did not show after ${tries} scrolls`);
      const step = Math.sign(distance) * Math.min(Math.abs(distance), frame.height * 0.8);
      await scrollAt(center(frame), 0, -step);
    }
  }

  // A point drag ends in, or starts from, must be on one of the app's windows: anywhere else it
  // would act on another app, so it is refused before anything is sent.
  async function checkOnApp(points) {
    if (points.length === 0) return;
    const listed = await execute("macos: listWindows");
    const windows = (Array.isArray(listed) ? listed : []).map((window) => window.rect).filter(Boolean);
    const off = points.find(({ x, y }) => !windows.some((frame) => x >= frame.x && x <= frame.x + frame.width && y >= frame.y && y <= frame.y + frame.height));
    if (off) throw new AdapterError("not_found", "the drag's point is outside the app's windows: a drag there would reach another app");
  }

  // The elements of the types given that have a size, as one page source shows them: an open
  // menu's items, the menu bar's.
  async function visibleOfTypes(types, holds = () => true) {
    return flatten(await source())
      .filter((node) => types.has(node.type) && frameOf(node).width > 0 && frameOf(node).height > 0 && holds(node))
      .map((node) => toWire(node, 1));
  }

  function contextMenuItems() {
    return visibleOfTypes(MENU_TYPES, (node) => {
      for (let ancestor = node.parent; ancestor; ancestor = ancestor.parent) if (MENU_BAR_TYPES.has(ancestor.type)) return false;
      return true;
    });
  }

  return {
    async start({ target: appTarget, appearance }) {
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
      catalogEntry = null;
      if (staysOpen(target.catalog) && !requestFile) requestFile = join(await mkdtemp(join(tmpdir(), "macos-appium-gallery-")), "request.json");
      if (requestFile) await rm(requestFile, { force: true });
      await endInstances(target.bundle_id);
      await (appearance ? systemAppearance.switchTo(appearance) : systemAppearance.restoreAfterKilled());
      const openedIn = appearance ?? (await systemAppearance.mode());
      stage(`start ${target.bundle_id}: waiting for the servers`);
      const { appiumPort, wdaUrl } = await servers.get();
      stage(`start ${target.bundle_id}: requesting a Mac2 session`);
      qaRootFolder = await prepareQaRootFolder(target);
      await clearOpenRequest();
      if (qaRootFolder) roots.push(await rootReading(qaRootFolder, target.qa_root.request_logs ?? []));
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
      await checkExecutable();
      await checkAccessibility();
      const [window] = flatten(await source()).filter((node) => node.type === "Window");
      // An app with no window yet, or one that cannot move, starts as it is.
      if (window) await centerWindow(frameOf(window)).catch((error) => {
          if (error.code === "environment_fault") throw error;
          stage(`start ${target.bundle_id}: its window stays where it opened: ${error.message}`);
        });
      newView();
      const launched = (await host.appInstances(target.bundle_id, { stage: sayOnce })).find((instance) => instance.pid === pid);
      stage(`start ${target.bundle_id}: running as pid ${pid} from ${launched?.path ?? "an unknown path"}`);
      return { state: "running", appearance: openedIn };
    },

    async stop() {
      stops += 1;
      endApp();
      await endSession();
      const running = target ? await endInstances(target.bundle_id).then(() => null, (error) => error) : null;
      const changed = await systemAppearance.restore().then(() => null, (error) => error);
      if (running && changed) throw new AdapterError(changed.code, `${running.message}; ${changed.message}`);
      if (running ?? changed) throw running ?? changed;
      return { state: "stopped" };
    },

    async status() {
      if (!browser) return { state: "stopped" };
      if (!host.alive(pid)) return { state: "crashed", crash_reports: await crashReportsSince(), detail: "the app is no longer running" };
      const answered = await Promise.race([
        browser.findElements("class name", "XCUIElementTypeWindow").then(() => true, () => true),
        pause(RESPONSIVE_WITHIN_MS).then(() => false),
      ]);
      const report = await reportedState();
      return answered ? { state: "running", ...report } : { state: "not_responding", detail: `the app did not answer within ${RESPONSIVE_WITHIN_MS} ms` };
    },

    async relaunch({ follow_update: follow = false, wait_seconds: waitSeconds = FOLLOW_WAIT_SECONDS } = {}) {
      return follow ? followUpdate(waitSeconds) : relaunchApp();
    },

    async open({ location, request, component, state, window, appearance }) {
      if (request !== undefined) return openRequested(request);
      if (component !== undefined) {
        const entry = { component, state, window, appearance };
        if (staysOpen(catalogOf(target))) return openInOpenGallery(entry);
        // Arguments the catalog cannot take are refused with the app left as it runs.
        entryArguments(catalogOf(target), entry);
        catalogEntry = entry;
        return relaunchApp().then(() => ({}));
      }
      await execute("macos: deepLink", { url: location, bundleId: target.bundle_id });
      newView();
      await pause(SETTLE_MS);
      return {};
    },

    async look({ target: pictured, within, depth, crop, app_report: appReport }) {
      const root = await source();
      const node = within ? nodeOf(within, root) : root;
      const tree = toWire(node, depth ?? Infinity);
      if (appReport) {
        report = (await readReport()).elements ?? [];
        tree.children = [...(tree.children ?? []), ...reportElements({ elements: report }, generation)];
      }
      return { ...(await pictureOf({ target: pictured, crop, node, root })), tree };
    },

    async find({ role, name, test_id: testId, text, whole_text_only: isWholeTextOnly, within }) {
      const startedAt = Date.now();
      const wanted = { role, name, test_id: testId, text, whole_text_only: isWholeTextOnly };
      const root = await source();
      const matched = nodesMatching(within ? nodeOf(within, root) : root, wanted);
      stage(`find: ${matched.length} matched in one page source in ${Date.now() - startedAt} ms`);
      if (matched.length === 0) throw new AdapterError("not_found", `nothing matches ${JSON.stringify(Object.fromEntries(Object.entries(wanted).filter(([, value]) => value !== undefined)))}`);
      return findResult(matched.slice(0, FIND_LIMIT).map((node) => toWire(node, 1)), matched.length);
    },

    async read({ handle }) {
      return { element: { ...toWire(nodeOf(handle, await source()), 1), handle } };
    },

    async click({ target: clickTarget, button = "left", count = 1 }) {
      const where = await located(clickTarget);
      return acted(async () => {
        if (button === "right") await execute("macos: rightClick", where);
        else if (count === 2) await execute("macos: doubleClick", where);
        else for (let click = 0; click < count; click += 1) await execute("macos: click", where);
      });
    },

    // Text goes in through XCUIElement typeText (WebDriver's send keys) on an element; with no
    // element, one key at a time, since `macos: keys` takes single keys only.
    async type({ target: typeTarget, text, replace = false }) {
      const where = typeTarget ? await located(typeTarget) : null;
      return acted(async () => {
        if (where) await execute("macos: click", where);
        if (replace) await execute("macos: keys", { keys: [keyPress("a", ["meta"]), keyPress("Backspace")] });
        if (text === "") return;
        if (where?.elementId) await bounded(running().elementSendKeys(where.elementId, text));
        else await execute("macos: keys", { keys: typedKeys(text) });
      });
    },

    async key({ key, modifiers = [] }) {
      return acted(() => execute("macos: keys", { keys: [keyPress(key, modifiers)] }));
    },

    // A delta (points, or lines of LINE_POINTS) answers how far the content moved; an edge scroll
    // ends where the scroll bar reads its end, or where the content stops moving when there is no bar.
    async scroll({ target: scrollTarget, by: { x = 0, y = 0 } = {}, lines, to, reveal }) {
      const deadline = Date.now() + callBudgetMs;
      if (reveal) {
        await revealElement(reveal, deadline);
        return {};
      }
      const where = scrollTarget ?? (await windowMiddle());
      if (to) return scrollToEdge(where, to, deadline);
      return lines === undefined ? scrollDelta(where, x, y) : scrollDelta(where, 0, lines * LINE_POINTS);
    },

    // One mouse drag as W3C pointer actions, which XCTest posts as HID events: pressed at from,
    // held for hold_ms, moved to to in `steps` moves, rested there for DROP_HOLD_MS and released, and
    // answered once the app has drawn the drop. Points are the screen's, as
    // WebDriverAgentMac takes a "viewport" action's x and y: it posts them as they are. The app's
    // element has no frame to take them from (its rect is CGRectNull, which WebDriverAgentMac
    // cannot answer: "Invalid number value (infinite) in JSON write").
    async drag({ from, to, hold_ms: holdMs = 0, steps = DRAG_STEPS }) {
      await checkOnApp([from.point, to.point].filter(Boolean));
      const start = await pointOf(from);
      const end = await pointOf(to);
      const before = await source();
      await moveHeldMouse(start, end, { holdMs, steps });
      await settledAfter(before, source, placesOf);
      return { via: "hid", moves: steps };
    },

    async hover({ target: hoverTarget, hold_ms: holdMs = 0 }) {
      await execute("macos: hover", await located(hoverTarget));
      await pause(holdMs);
      return {};
    },

    // The menu's items as soon as a page source shows them, within MENU_WAIT_MS of the click. The
    // menu bar's own menus, which a page source holds while they are shut, are none of them.
    async context_menu({ target: menuTarget }) {
      await execute("macos: rightClick", await located(menuTarget));
      const until = Date.now() + MENU_WAIT_MS;
      let items = await contextMenuItems();
      while (items.length === 0 && Date.now() < until) items = await contextMenuItems();
      if (items.length === 0) throw new AdapterError("not_found", `the right click opened no menu within ${MENU_WAIT_MS} ms: this element has no context menu`);
      return { items };
    },

    async menu_bar() {
      return { items: await visibleOfTypes(MENU_BAR_TYPES) };
    },

    async resize({ width, height }) {
      // macOS cuts a window at the screen's edge: from the top left corner it has the whole screen.
      await execute("macos: adjustWindow", { x: 0, y: 0 });
      const adjusted = await execute("macos: adjustWindow", { width, height });
      const rect = adjusted?.rect ?? { width, height };
      await centerWindow(rect);
      // Another app of the pass may be in front of it.
      await execute("macos: activateApp", { bundleId: target.bundle_id });
      return { width: Math.round(rect.width), height: Math.round(rect.height) };
    },

    // The app follows the desktop user's appearance, which the adapter switches under it
    // (system_appearance.mjs) and puts back when it stops the app, a gallery that stays open among them.
    // One that opens one entry a launch was told that entry's appearance, so it alone is launched again.
    async appearance({ mode }) {
      const was = await systemAppearance.switchTo(mode);
      if (!catalogEntry) return { mode, was };
      const opened = catalogEntry.appearance;
      catalogEntry = { ...catalogEntry, appearance: mode };
      if (opened !== mode) await relaunchApp();
      return { mode, was: opened };
    },

    async catalog_list({ target: builtTarget } = {}) {
      const { executable, variables } = await catalogProgram(builtTarget);
      return { entries: await listEntries({ executable, environment: variables, runTool: host.run }) };
    },

    // The gallery draws the entries with no window: its program (catalogProgram), run once with the
    // catalog's draw_arguments into a new folder under the evidence directory.
    async catalog_draw({ width, entries, target: builtTarget }) {
      const { catalog, executable, variables } = await catalogProgram(builtTarget);
      await mkdir(evidenceDirectory, { recursive: true });
      return { drawn: await drawEntries({ catalog, executable, environment: variables, runTool: host.run, evidenceDirectory, width, entries }) };
    },

    // What the app logged that no earlier call returned, from one of the session's roots (one per
    // start, numbered from 1; the last start's by default).
    async requests({ method, path, root } = {}) {
      session();
      declaredQaRoot("request_logs", "requests");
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
        relaunchRequests = join(installs, "relaunch-requests");
        relaunchStandIn = await writeRelaunchStandIn(join(installs, "bin"), relaunchRequests);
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

    // What it could not put back is said once the rest is closed.
    async close() {
      endApp();
      await endSession();
      await stopFeed();
      for (const app of registered) await host.run(LSREGISTER, ["-u", app]).catch(() => {});
      registered.clear();
      if (requestFile) await rm(dirname(requestFile), { recursive: true, force: true });
      const left = await systemAppearance.restore().then(() => null, (error) => error);
      await servers.stop();
      if (left) throw left;
    },
  };
}
