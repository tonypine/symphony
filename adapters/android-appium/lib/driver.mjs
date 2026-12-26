// The protocol's methods on an Android app, through the Appium server's UiAutomator2 driver with
// WebdriverIO, on the sandbox's emulator (host.mjs). One driver drives one app: `start` opens a
// UiAutomator2 session, which launches the app by its package and activity, `stop` ends the app and
// the session. `servers` holds the servers (host.mjs startedEarly), the same ones for the adapter's
// life; `close` stops Appium and leaves the emulator warm.
//
// A find is UiAutomator2's own: one XPath (source_model.mjs xpathOf) it evaluates on the device (by text
// two: the elements whose whole text it is, then those that contain it; where no text has it, the names are asked the same), from the app's root or from the `within` element. Its answer carries each element's attributes
// and rect (the session's elementResponseAttributes), so the first FIND_LIMIT elements are described
// with no further call; were they missing, each element's are read, all at once. A reveal finds the
// element's scroll area by XPath too, among the element's own ancestors, and scrolls it with
// UiAutomator2's scroll gesture toward the element until the element shows or the area can scroll
// no more: it reads no page source unless it finds no area, when it keeps one as evidence. Handles are
// "<generation>.<id>": the id stands for the element's WebDriver element id, which every later call
// acts on. A handle of a look stands for the look's node until its first use, when UiAutomator2's
// XPath finds it (boundQueryOf) and its element id is kept until the next look. The generation moves on whenever the
// view is replaced (start, open, relaunch, a device or appearance change); a handle of an earlier
// generation is stale, and so is one whose element UiAutomator2 no longer finds.
//
// `stop` and `status` go by the app's process on the emulator, through adb, never through
// UiAutomator2, so they answer while a call waits on an app that does not respond.
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { AdapterError, fromWebDriver } from "./errors.mjs";
import { characterText, keyPress } from "./keys.mjs";
import { CALL_BUDGET_MS, FIND_LIMIT, findResult } from "./protocol.mjs";
import { createNightMode } from "./night_mode.mjs";
import { changedBy } from "./screen_change.mjs";
import { compareTextMatches, matchText, squeezed } from "./text_match.mjs";
import { NATIVE_ATTRIBUTES, appWindowsOf, boundQueryOf, chosenItemXpathOf, describe, describeNative, flatten, frameOf, nodeAt, nodesAlike, parseSource, xpathOf, xpathOfElementsAlike, xpathOfScrollAreasAround } from "./source_model.mjs";

// How long one WebDriver call may take before it is a timeout; Symphony bounds every call too.
const ACTION_TIMEOUT_MS = 15_000;
const RESPONSIVE_WITHIN_MS = 2_000;
const SESSION_END_MS = 5_000;
// How long a stopped app's process has to be gone, and how often it is looked for.
const APP_END_MS = 5_000;
const APP_END_POLL_MS = 100;
const SETTLE_MS = 300;
// A distance scroll's swipe speed, in pixels a second: slow enough that the list does not fling on
// past the distance asked once the finger lifts (UiAutomator2's default flings it several times
// further).
const SWIPE_SPEED = 1_000;
// How wide, in pixels, the strip a scroll at a point swipes along.
const SWIPE_WIDTH = 100;
// How long a swipe's content has to start moving before the scroll answers it moved nothing.
const MOVE_WAIT_MS = 1_000;
// The longest a view change waits for the app's windows to stop changing.
const SETTLED_WITHIN_MS = 5_000;
// How long one read of what the app shows may take beside an action, and how long the action has to show.
// A page's read takes a fraction of a second; one of about 2,000 nodes, 1 to 2 s on an emulator.
const SHOWN_WITHIN_MS = 3_000;
const CHANGES_WITHIN_MS = 600;
// The status bar at its tallest (a cut-out's), in layout px: its clock changes by itself.
const STATUS_BAR_LAYOUT_PX = 56;
// The most scroll gestures a reveal makes, how much of its area each one scrolls, and how long it
// goes on making them: the call's budget, less the reads that check the element once it stops.
const REVEAL_SWIPES = 20;
// A revealed element the area still cuts is brought in whole by short swipes, this many at most.
const WHOLE_SWIPES = 5;
const WHOLE_PERCENT = 0.2;
const REVEAL_PERCENT = 0.75;
const REVEAL_WITHIN_MS = CALL_BUDGET_MS - 5_000;
// How long the element has to show once the area answers it can scroll no more: a slow device
// reports the end before its fling and its accessibility tree have caught up.
const REVEAL_SETTLE_MS = 2_000;
// How long a context menu has to show its items after the long press.
const MENU_WAIT_MS = 2_000;
// What a find's answer carries of each element (UiAutomator2's elementResponseAttributes).
const RESPONSE_ATTRIBUTES = ["rect", ...NATIVE_ATTRIBUTES.map((name) => `attribute/${name}`)];
// A drag's moves when the call names none, and how long they take together.
const DRAG_STEPS = 10;
const DRAG_MS = 300;
const ELEMENT_KEY = "element-6066-11e4-a52e-4f735466cecf";
const ROTATIONS = { portrait: "PORTRAIT", landscape: "LANDSCAPE" };
// A file upload puts into Downloads: its name (protocol.schema.json, file_name) and its most bytes.
const FILE_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const MAX_FILE_BYTES = 1024 * 1024;

const pause = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

// The width and height a PNG's header gives.
export function pngSize(bytes) {
  if (bytes.length < 24 || bytes.toString("ascii", 12, 16) !== "IHDR") throw new AdapterError("adapter_fault", "the screenshot is not a PNG");
  return { width: bytes.readUInt32BE(16), height: bytes.readUInt32BE(20) };
}

// The area a scroll at a point swipes across, whole: from the point, the way the finger goes to
// scroll by `distance` along `size` (width or height), as far as the screen lets it.
function fingerPath(point, distance, size, screen) {
  const [position, start] = size === "height" ? [point.y, "top"] : [point.x, "left"];
  const [from, to] = distance > 0 ? [Math.max(0, position - distance), position] : [position, Math.min(screen[size], position - distance)];
  const across = size === "height" ? { left: Math.max(0, point.x - SWIPE_WIDTH / 2), width: SWIPE_WIDTH } : { top: Math.max(0, point.y - SWIPE_WIDTH / 2), height: SWIPE_WIDTH };
  return { ...across, [start]: from, [size]: Math.max(1, to - from) };
}

export function createDriver({ servers, remote, evidenceDirectory, host, logsDirectory = null, actionTimeoutMs = ACTION_TIMEOUT_MS, revealWithinMs = REVEAL_WITHIN_MS, appEndMs = APP_END_MS }) {
  let density = null;
  let browser = null;
  let emulator = null;
  let target = null;
  let pid = null;
  const nightMode = createNightMode((args) => host.deviceShell(emulator, args));
  let stops = 0;
  let generation = 0;
  // What each handle of the view stands for: an element id, or a look's node until its first use.
  let handles = [];
  let lookHandles = new Map();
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
    handles = [];
    lookHandles = new Map();
  }

  function handleFor(entry) {
    handles.push(entry);
    return `${generation}.${handles.length - 1}`;
  }

  // A look's node's handle: one per node of the view, bound to its element at its first use after
  // the look: the app may have built the element again since an earlier one.
  function lookHandleOf(node) {
    const entry = { query: boundQueryOf(node), path: node.path };
    const handle = lookHandles.get(node.path);
    if (handle) handles[parseHandle(handle)] = entry;
    else lookHandles.set(node.path, handleFor(entry));
    return lookHandles.get(node.path);
  }

  function toWire(node, depth = Infinity) {
    const wire = { ...describe(node), handle: lookHandleOf(node) };
    if (depth > 1 && node.children.length > 0) wire.children = node.children.map((child) => toWire(child, depth - 1));
    return wire;
  }

  async function source() {
    return appWindowsOf(parseSource(await bounded((await running()).getPageSource())), target.app_package);
  }

  // What a source says of the app's windows: each node's key, which names its window by bounds.
  const layoutOf = (root) => flatten(root).map((node) => node.key).join("\n");
  // Where each node of a source is.
  const placesOf = (root) => flatten(root).map((node) => `${node.key}@${node.attributes.bounds ?? ""}`).join("\n");

  // What a source shows, as one text to compare: each node, its attributes and where it is.
  const shownBy = (root) => JSON.stringify(flatten(root).map((node) => [node.key, node.attributes]));

  // What the app shows, or null when it does not say within SHOWN_WITHIN_MS (an app busy with what the action began).
  const shownNow = () => Promise.race([source().then(shownBy, () => null), pause(SHOWN_WITHIN_MS).then(() => null)]);

  // An action, and whether the screen changed after it, where that is known (screen_change.mjs): a page
  // source holds no drawn content, so the screen's picture is compared beside it.
  async function acted(action) {
    const strip = STATUS_BAR_LAYOUT_PX * (await pixelDensity());
    const { changed } = await changedBy(action, { picture: screenPicture, said: shownNow, within: CHANGES_WITHIN_MS, strip, every: SETTLE_MS });
    return changed === undefined ? {} : { changed };
  }

  const screenPicture = async () => {
    const taken = running().then((live) => live.takeScreenshot()).then((picture) => Buffer.from(picture, "base64"));
    return Promise.race([taken.catch(() => null), pause(SHOWN_WITHIN_MS).then(() => null)]);
  };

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

  // A source once two read a moment apart agree, within SETTLED_WITHIN_MS: a swipe's content may
  // start moving after its gesture answers, and a fling still be moving it. Until the view differs
  // from the one before the swipe (or MOVE_WAIT_MS pass, when nothing moved), it is not settled.
  async function stillSource(before) {
    const started = Date.now();
    const deadline = started + SETTLED_WITHIN_MS;
    let root = await source();
    for (;;) {
      const unmoved = placesOf(root) === placesOf(before) && Date.now() - started < MOVE_WAIT_MS;
      const next = await source();
      if ((!unmoved && placesOf(next) === placesOf(root)) || Date.now() >= deadline) return next;
      root = next;
    }
  }

  // How far the content moved between two sources: the shift most of the texts shown once in both
  // made, or none (0, 0) when none moved; null when no text shows in both.
  function movedBetween(before, after) {
    const once = (root) => {
      const shown = flatten(root).map(describe).filter((element) => element.text && element.states.includes("visible"));
      return new Map(shown.filter((each) => shown.filter((other) => other.text === each.text).length === 1).map((each) => [each.text, each.frame]));
    };
    const earlier = once(before);
    // A row the scroll area clips has its frame cut to what shows, so only rows shown whole in both
    // (the same size) tell how far the content moved.
    const whole = (text, frame) => earlier.has(text) && earlier.get(text).width === frame.width && earlier.get(text).height === frame.height;
    const shifts = [...once(after)].filter(([text, frame]) => whole(text, frame)).map(([text, frame]) => ({ x: earlier.get(text).x - frame.x, y: earlier.get(text).y - frame.y }));
    if (shifts.length === 0) return null;
    const moving = shifts.filter((shift) => shift.x !== 0 || shift.y !== 0);
    if (moving.length === 0) return { x: 0, y: 0 };
    const counts = new Map();
    for (const shift of moving) counts.set(`${shift.x},${shift.y}`, (counts.get(`${shift.x},${shift.y}`) ?? 0) + 1);
    const [most] = [...counts].sort((first, second) => second[1] - first[1])[0];
    const [shiftX, shiftY] = most.split(",").map(Number);
    return { x: shiftX, y: shiftY };
  }

  function parseHandle(handle) {
    const match = /^(\d+)\.(\d+)$/.exec(handle);
    if (!match) throw new AdapterError("not_found", `${handle} is not a handle`);
    if (Number(match[1]) !== generation) throw new AdapterError("stale", `${handle} belongs to an earlier view; find the element again`);
    return Number(match[2]);
  }

  // The element id WebdriverIO answers a find with; a miss answers an error value, not a throw.
  function idOfFound(found) {
    return found?.[ELEMENT_KEY] ?? found?.ELEMENT ?? null;
  }

  // The WebDriver element id a handle stands for: kept since its find, or found by a look's XPath.
  async function elementIdOf(handle) {
    const entry = handles[parseHandle(handle)];
    if (!entry) throw new AdapterError("not_found", `${handle} is not a handle of this view`);
    if (!entry.elementId) {
      const found = await bounded((await running()).findElement("xpath", entry.query)).catch((error) => {
        if (error.code === "not_found") return null;
        throw error;
      });
      const id = idOfFound(found);
      if (!id) throw new AdapterError("stale", `${handle} is no longer in the view; find the element again`);
      entry.elementId = id;
    }
    return entry.elementId;
  }

  async function nativeAttributes(elementId) {
    const session = await running();
    const values = await Promise.all(NATIVE_ATTRIBUTES.map((name) => bounded(session.getElementAttribute(elementId, name))));
    return Object.fromEntries(NATIVE_ATTRIBUTES.map((name, index) => [name, values[index]]));
  }

  async function rectOf(elementId) {
    const rect = await bounded((await running()).getElementRect(elementId));
    return { x: rect.x, y: rect.y, width: rect.width, height: rect.height };
  }

  // One element as the protocol's, from its own attributes and rect.
  async function nativeElement(elementId) {
    const [attributes, rect] = await Promise.all([nativeAttributes(elementId), rectOf(elementId)]);
    return withChosenItem(describeNative(attributes, rect), attributes, elementId);
  }

  // A spinner's or a radio group's element, its value the text of the item chosen in it, which its own
  // attributes don't have: one more call, for those alone.
  async function withChosenItem(element, attributes, elementId) {
    const query = chosenItemXpathOf(attributes);
    if (query === null) return element;
    const [chosen] = (await bounded((await running()).findElementsFromElement(elementId, "xpath", query))) ?? [];
    return chosen ? { ...element, value: (await nativeFound(chosen)).attributes.text } : element;
  }

  // One element a find answered, as the protocol's: from the attributes the answer carries, else
  // read from the element. UiAutomator2 leaves an attribute that is null out of the answer (org.json
  // drops a null value), so the answer carries attributes when it has the rect and the class, which
  // every element has, and an attribute it lacks is null.
  async function nativeFound(found) {
    const elementId = idOfFound(found);
    if ("rect" in found && "attribute/class" in found) return { attributes: Object.fromEntries(NATIVE_ATTRIBUTES.map((name) => [name, found[`attribute/${name}`] ?? null])), rect: found.rect };
    const [attributes, rect] = await Promise.all([nativeAttributes(elementId), rectOf(elementId)]);
    return { attributes, rect };
  }

  async function describeFound(found) {
    const { attributes, rect } = await nativeFound(found);
    const element = await withChosenItem(describeNative(attributes, rect), attributes, idOfFound(found));
    return { ...element, handle: handleFor({ elementId: idOfFound(found) }) };
  }

  // The first `limit` elements a find's fields match, from the root or from an element, each with
  // a handle on its element id, and how many matched, counted up to one past the limit: the XPath
  // asks the device for no more.
  async function findElements(fields, { withinId = null, limit = FIND_LIMIT } = {}) {
    const most = limit + 1;
    const whole = await findByFields(fields, { withinId, most });
    if (fields.text === undefined || squeezed(fields.text) === "" || fields.whole_text_only || whole.length === most) return describeFirst(whole, limit);

    // By text, those that contain it come after those whose whole text it is, the shorter text first.
    const containing = await describeFirst(await findByFields(fields, { withinId, most: most - whole.length, partOfText: true }), limit - whole.length);
    const matchOf = (element) => matchText(element.text, fields.text) ?? { rank: 2, length: Infinity };
    if (whole.length + containing.matched === 0 && fields.name === undefined) return findByName(fields, { withinId, limit });
    const elements = [...(await describeFirst(whole, limit)).elements, ...containing.elements.sort((one, other) => compareTextMatches(matchOf(one), matchOf(other)))];
    return { elements, matched: whole.length + containing.matched };
  }

  // A text no element has is a name's, whole, else a part of it: a row, a field and a switch have a name and no text.
  async function findByName({ role, test_id: testId, text }, { withinId, limit }) {
    const fields = { role, test_id: testId, name: text };
    const whole = await findByFields(fields, { withinId, most: limit + 1 });
    return describeFirst(whole.length > 0 ? whole : await findByFields(fields, { withinId, most: limit + 1, partOfName: true }), limit);
  }

  async function findByFields(fields, { withinId, most, partOfText = false, partOfName = false }) {
    const query = xpathOf(fields, target.app_package, { within: withinId !== null, limit: Number.isFinite(most) ? most : null, partOfText, partOfName });
    if (query === null) return [];
    const session = await running();
    const answer = withinId === null ? await bounded(session.findElements("xpath", query)) : await bounded(session.findElementsFromElement(withinId, "xpath", query));
    return (Array.isArray(answer) ? answer : []).filter((each) => idOfFound(each) !== null);
  }

  async function describeFirst(found, limit) {
    return { elements: await Promise.all(found.slice(0, limit).map(describeFound)), matched: found.length };
  }

  // The place of an element among the elements an XPath finds on the device: by its element id,
  // else by its rect, the one element there (both UiAutomator2's own answers); -1 when neither tells.
  async function placeAmong(query, elementId, rect) {
    const found = ((await bounded((await running()).findElements("xpath", query))) ?? []).filter((each) => idOfFound(each) !== null);
    const byId = found.findIndex((each) => idOfFound(each) === elementId);
    if (byId !== -1) return byId;
    const rects = await Promise.all(found.map(async (each) => (await nativeFound(each)).rect));
    const sameRect = rects.map((each) => ["x", "y", "width", "height"].every((side) => each[side] === rect[side]));
    return sameRect.filter(Boolean).length === 1 ? sameRect.indexOf(true) : -1;
  }

  // The page source's node of a handle's element, for look within: a look's node by its path; a
  // found element as the one at its place among the elements alike it, which UiAutomator2's XPath
  // finds on the device in the order of the page source it dumps (nodesAlike).
  async function nodeOf(handle, root) {
    const path = handles[parseHandle(handle)]?.path;
    let node = null;
    if (path) node = nodeAt(root, path);
    else {
      const elementId = await elementIdOf(handle);
      const [attributes, rect] = await Promise.all([nativeAttributes(elementId), rectOf(elementId)]);
      const place = await placeAmong(xpathOfElementsAlike(attributes, target.app_package), elementId, rect);
      node = place === -1 ? null : (nodesAlike(root, attributes)[place] ?? null);
    }
    if (!node) throw new AdapterError("stale", `${handle} is no longer in the view; find the element again`);
    return node;
  }

  function center(frame) {
    return { x: Math.round(frame.x + frame.width / 2), y: Math.round(frame.y + frame.height / 2) };
  }

  // A target as UiAutomator2's gesture arguments: the element's id, or a point on the screen.
  async function located(where) {
    if (where.point) return { x: where.point.x, y: where.point.y };
    return { elementId: await elementIdOf(where.handle) };
  }

  async function pointOf(where) {
    if (where.point) return where.point;
    return center(await rectOf(await elementIdOf(where.handle)));
  }

  async function evidenceFile(prefix, extension) {
    await mkdir(evidenceDirectory, { recursive: true });
    pictures += 1;
    return `${prefix}-${process.pid}-${pictures}.${extension}`;
  }

  // The screen's pixels per px of the app's layout, asked once: the emulator keeps it.
  async function pixelDensity() {
    density ??= await host.screenDensity(emulator);
    return density;
  }

  async function screenshot() {
    const bytes = Buffer.from(await bounded((await running()).takeScreenshot()), "base64");
    const name = await evidenceFile("look", "png");
    await writeFile(join(evidenceDirectory, name), bytes);
    const screen = pngSize(bytes);
    return { picture: name, picture_size: screen, pixel_density: await pixelDensity(), frame: { x: 0, y: 0, ...screen } };
  }

  async function endSession() {
    const ending = browser;
    browser = null;
    if (ending) await Promise.race([ending.deleteSession().catch(() => {}), pause(SESSION_END_MS)]);
  }

  // Ends the app and puts the night mode back, each whatever becomes of the other: what failed, as one
  // error, else null.
  async function notEnded() {
    const failed = [];
    await endApp().catch((error) => failed.push(error));
    if (emulator) await nightMode.restore().catch((error) => failed.push(error));
    if (failed.length < 2) return failed[0] ?? null;
    return new AdapterError(failed[0].code ?? "adapter_fault", failed.map((error) => error.detail ?? error.message).join("; "));
  }

  // Stops the app and waits until its process is gone: one that stays is an error naming it.
  async function endApp() {
    pid = null;
    if (!emulator || !target) return;
    await host.endApp(emulator, target.app_package, { withinMs: appEndMs, pollMs: APP_END_POLL_MS });
  }

  // The device as every session starts it: upright, the default font scale.
  async function installArtifact(artifact) {
    const apks = await host.apksOf(artifact);
    if (!present.has(target.app_package)) installed.add(target.app_package);
    await host.installApks(emulator, target.app_package, apks);
  }

  async function resetDevice() {
    await host.deviceShell(emulator, ["settings", "put", "system", "user_rotation", "0"]);
    await host.deviceShell(emulator, ["settings", "put", "system", "font_scale", "1.0"]);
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

  // The element id of an element's own scroll area: the innermost of its scrollable ancestors,
  // which UiAutomator2's XPath finds from the element (xpathOfScrollAreasAround); null when it is
  // in no scroll area. An XPath from an element reaches its ancestors only while
  // limitXPathContextScope is false, which makes UiAutomator2 dump the whole hierarchy for it, so
  // the setting is false for this query only: every other find from an element stays within it.
  // The setting is set back even when a call fails, the one that changed it included (it may time
  // out here after the device applied it); a failure to set it back then does not hide the first.
  async function scrollAreaOf(elementId) {
    const session = await running();
    const scopeToElement = () => bounded(session.updateSettings({ limitXPathContextScope: true }));
    let around;
    try {
      await bounded(session.updateSettings({ limitXPathContextScope: false }));
      around = (await bounded(session.findElementsFromElement(elementId, "xpath", xpathOfScrollAreasAround(target.app_package)))) ?? [];
    } catch (error) {
      await scopeToElement().catch(() => {});
      throw error;
    }
    await scopeToElement();
    return idOfFound(around.filter((each) => idOfFound(each) !== null).at(-1));
  }

  // The app's page source, kept with the evidence, for a reveal that finds the element in no
  // scroll area: what the device showed then.
  async function keptSource() {
    const name = await evidenceFile("reveal", "xml");
    await writeFile(join(evidenceDirectory, name), await bounded((await running()).getPageSource()));
    return name;
  }

  // Which way an area scrolls to bring a hidden element into view: toward the side of the area
  // the element lies past (a hidden element's bounds are clipped at the area's edge it lies beyond).
  // An element within the area's bounds that does not show (under a bar the list scrolls beneath)
  // is scrolled toward from the area's middle: down when its middle is below the area's, else up.
  function directionToward(element, area) {
    if (element.y >= area.y + area.height) return "down";
    if (element.y + element.height <= area.y) return "up";
    if (element.x >= area.x + area.width) return "right";
    if (element.x + element.width <= area.x) return "left";
    return element.y + element.height / 2 > area.y + area.height / 2 ? "down" : "up";
  }

  // UiAutomator2's scroll gesture on the element's own scroll area (scrollAreaOf), toward the
  // element, one gesture at a time until the element shows or the area answers it can scroll no
  // more, at most REVEAL_SWIPES gestures and none begun after revealWithinMs. Each is one short
  // call, so a reveal that fails leaves no scroll running on the device. The handle's element must
  // then show, as itself.
  // Whether the element shows, read again until it does or the wait is over.
  async function shownWithin(session, elementId, waitMs) {
    const deadline = Date.now() + waitMs;
    for (;;) {
      if (String(await bounded(session.getElementAttribute(elementId, "displayed"))) === "true") return true;
      if (Date.now() >= deadline) return false;
      await pause(100);
    }
  }

  async function revealElement(handle) {
    const elementId = await elementIdOf(handle);
    const attributes = await nativeAttributes(elementId);
    const shows = String(attributes.displayed) === "true";
    const areaId = await scrollAreaOf(elementId);
    if (shows) return areaId ? showWhole(elementId, areaId) : undefined;
    if (!areaId) throw new AdapterError("not_found", `${handle} is not in a scroll area and does not show (the page source: ${await keptSource()})`);
    const direction = directionToward(await rectOf(elementId), await rectOf(areaId));
    const session = await running();
    const deadline = Date.now() + revealWithinMs;
    for (let gesture = 0; gesture < REVEAL_SWIPES && (gesture === 0 || Date.now() < deadline); gesture += 1) {
      const more = await execute("mobile: scrollGesture", { elementId: areaId, direction, percent: REVEAL_PERCENT });
      if ((await shownWithin(session, elementId, more === false ? REVEAL_SETTLE_MS : 0)) || more === false) break;
    }
    const before = describeNative(attributes, { x: 0, y: 0, width: 0, height: 0 });
    const after = await nativeElement(elementId).catch(() => null);
    const stillItself = after && ["role", "test_id", "name"].every((field) => after[field] === before[field]);
    if (!stillItself || !after.states.includes("visible")) throw new AdapterError("not_found", `${handle} did not show after scrolling its scroll area ${direction}`);
    await showWhole(elementId, areaId);
  }

  // An element shows from its first pixel inside the area: one whose far edge is the area's is cut
  // there, and the area scrolls on until it is in whole, the area ends, or it is taller than the area.
  async function showWhole(elementId, areaId) {
    for (let swipe = 0; swipe < WHOLE_SWIPES; swipe += 1) {
      const [rect, area] = [await rectOf(elementId), await rectOf(areaId)];
      const above = rect.y <= area.y;
      const below = rect.y + rect.height >= area.y + area.height;
      if (above === below) return;
      if ((await execute("mobile: scrollGesture", { elementId: areaId, direction: below ? "down" : "up", percent: WHOLE_PERCENT, speed: SWIPE_SPEED })) === false) return;
    }
  }

  // `am start` reads its arguments as a shell does: one with a space or a quote is single-quoted.
  function intentArguments(launchArguments) {
    return launchArguments.map((argument) => (/^[A-Za-z0-9_\-.,:/=@%+]+$/.test(argument) ? argument : `'${argument.replaceAll("'", "'\\''")}'`)).join(" ");
  }

  return {
    // Not a method of the protocol: what inLayoutPx (layout_px.mjs) converts the screen's pixels with.
    pixelDensity,

    async start({ target: appTarget, appearance = "light" }) {
      if (!appTarget.app_package) throw new AdapterError("invalid_params", "an Android target names its app's app_package");
      const stopsBefore = stops;
      await endApp();
      await endSession();
      target = appTarget;
      const started = await servers.get();
      emulator = started.emulator;
      present ??= new Set([...(await host.installedPackages(emulator))].map(host.packageOfLine));
      await resetDevice();
      await nightMode.switchTo(appearance);
      if (target.app_path && installedFrom !== target.app_path) {
        await installArtifact(target.app_path);
        installedFrom = target.app_path;
      }
      // A repository's manifest names the app alone: the activity is then the one its icon opens.
      if (!target.app_activity) target = { ...target, app_activity: await host.launcherActivity(emulator, target.app_package) };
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
            // The launch arguments (the target's, then its launch settings') ride on the start
            // intent, as `am start` takes them.
            ...(target.launch_arguments?.length ? { "appium:optionalIntentArguments": intentArguments(target.launch_arguments) } : {}),
            "appium:noReset": true,
            "appium:autoGrantPermissions": true,
            "appium:newCommandTimeout": 0,
            "appium:settings[allowInvisibleElements]": true,
            // Every window the user can reach, so a menu or dialog the app opens never hides its view.
            "appium:settings[enableMultiWindows]": true,
            "appium:settings[waitForIdleTimeout]": 0,
            // A find answers each element's attributes and rect with its id (findElements).
            "appium:settings[shouldUseCompactResponses]": false,
            "appium:settings[elementResponseAttributes]": RESPONSE_ATTRIBUTES.join(","),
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
      return { state: "running", appearance };
    },

    async stop() {
      stops += 1;
      const left = await notEnded();
      await endSession();
      if (left) throw left;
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

    // screen and window are one picture here: the app fills the emulator's screen (capabilities.json
    // says the window's limit, and that no region is cut).
    async look({ within, depth }) {
      const root = await source();
      const node = within ? await nodeOf(within, root) : root;
      return { ...(await screenshot()), tree: toWire(node, depth ?? Infinity) };
    },

    async find({ role, name, test_id: testId, text, whole_text_only: isWholeTextOnly, within }) {
      const wanted = { role, name, test_id: testId, text, whole_text_only: isWholeTextOnly };
      const { elements, matched } = await findElements(wanted, { withinId: within ? await elementIdOf(within) : null });
      if (elements.length === 0) throw new AdapterError("not_found", `nothing matches ${JSON.stringify(Object.fromEntries(Object.entries(wanted).filter(([, value]) => value !== undefined)))}`);
      return findResult(elements, matched);
    },

    async read({ handle }) {
      return { element: { ...(await nativeElement(await elementIdOf(handle))), handle } };
    },

    // A touch screen has one button: right is a long press, which opens a context menu.
    async click({ target: clickTarget, button = "left", count = 1 }) {
      const where = await located(clickTarget);
      return acted(async () => {
        if (button === "right") await execute("mobile: longClickGesture", where);
        else if (count === 2) await execute("mobile: doubleClickGesture", where);
        else for (let click = 0; click < count; click += 1) await execute("mobile: clickGesture", where);
      });
    },

    async type({ target: typeTarget, text, replace = false }) {
      const where = typeTarget ? await located(typeTarget) : null;
      return acted(async () => {
        if (where) await execute("mobile: clickGesture", where);
        if (replace && where?.elementId) {
          await bounded((await running()).elementClear(where.elementId));
          if (text !== "") await bounded((await running()).elementSendKeys(where.elementId, text));
          return;
        }
        if (replace) {
          await execute("mobile: pressKey", keyPress("a", ["control"]));
          await execute("mobile: pressKey", keyPress("Backspace"));
        }
        if (text !== "") await typeKeys(text);
      });
    },

    async key({ key, modifiers = [] }) {
      const text = characterText(key, modifiers);
      return acted(() => (text === null ? execute("mobile: pressKey", keyPress(key, modifiers)) : typeKeys(text)));
    },

    // A swipe of the area by the distance asked, answering how far the content moved: by the texts
    // the app showed once before and once after, as the view stands once two sources agree.
    // With no target, a swipe from the middle of the screen.
    async scroll({ target: scrollTarget, by: { x = 0, y = 0 } = {}, reveal }) {
      if (reveal) {
        await revealElement(reveal);
        return {};
      }
      const named = scrollTarget ? await located(scrollTarget) : null;
      const frame = named?.elementId ? await rectOf(named.elementId) : null;
      const percent = (distance, size) => Math.min(1, Math.max(0.05, Math.abs(distance) / Math.max(size, 1)));
      const before = await source();
      const screen = flatten(before).map(frameOf).reduce((most, each) => ({ width: Math.max(most.width, each.x + each.width), height: Math.max(most.height, each.y + each.height) }), { width: 0, height: 0 });
      const where = named ?? center(frameOf(before));
      const along = (distance, size) => (frame ? { elementId: where.elementId, percent: percent(distance, frame[size]) } : { ...fingerPath(where, distance, size, screen), percent: 1 });
      if (y !== 0) await execute("mobile: scrollGesture", { ...along(y, "height"), direction: y > 0 ? "down" : "up", speed: SWIPE_SPEED });
      if (x !== 0) await execute("mobile: scrollGesture", { ...along(x, "width"), direction: x > 0 ? "right" : "left", speed: SWIPE_SPEED });
      const moved = movedBetween(before, await stillSource(before));
      return moved ? { moved } : {};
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

    // The menu's items as soon as a find shows them, within MENU_WAIT_MS of the long press.
    async context_menu({ target: menuTarget }) {
      await execute("mobile: longClickGesture", await located(menuTarget));
      const until = Date.now() + MENU_WAIT_MS;
      const shown = async () => (await findElements({ role: "menuitem" }, { limit: Infinity })).elements.filter((item) => item.states.includes("visible"));
      let items = await shown();
      while (items.length === 0 && Date.now() < until) items = await shown();
      if (items.length === 0) throw new AdapterError("not_found", `the long press opened no menu within ${MENU_WAIT_MS} ms: this element has no context menu`);
      return { items };
    },

    // Rotation and font scale are the emulator's own, and every session starts them over
    // (resetDevice), so a change never reaches the next session.
    async device({ rotation, font_scale: fontScale }) {
      await running();
      if (rotation) await bounded(browser.setOrientation(ROTATIONS[rotation]));
      if (fontScale !== undefined) await host.deviceShell(emulator, ["settings", "put", "system", "font_scale", String(fontScale)]);
      newView();
      await settled();
      return {};
    },

    async appearance({ mode }) {
      await running();
      const was = await nightMode.switchTo(mode);
      newView();
      await settled();
      return { mode, was };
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
    // Files go into the device's shared Downloads, where the system file picker lists them; an
    // Android app has no file input to give them to (a target).
    async upload({ target: uploadTarget, to, files }) {
      session();
      if (uploadTarget || to !== "downloads") throw new AdapterError("invalid_params", "an Android app takes files from the system picker: upload them to downloads, then pick them in the app");
      const checked = files.map(({ name, content_base64: content }) => {
        if (!FILE_NAME.test(name ?? "")) throw new AdapterError("invalid_params", `${name} is not a file name: 1 to 128 letters, digits, ".", "_" or "-", starting with a letter or digit`);
        const bytes = Buffer.from(content ?? "", "base64");
        if (bytes.length > MAX_FILE_BYTES) throw new AdapterError("invalid_params", `${name} is ${bytes.length} bytes, more than the ${MAX_FILE_BYTES} a file may be`);
        return { name, bytes };
      });
      const uploaded = [];
      for (const { name, bytes } of checked) {
        downloads.add(name);
        uploaded.push({ name, size: await host.pushDownload(emulator, name, bytes), path: `Download/${name}` });
      }
      return { uploaded };
    },

    // The session's installs leave with it: the apps it installed that the emulator did not hold
    // when it started are uninstalled, and the files it put into Downloads are removed. What did not end,
    // or was not put back, is said once the rest is closed.
    async close() {
      const left = await notEnded();
      await endSession();
      if (emulator && installed.size > 0) await host.uninstallPackages(emulator, [...installed]);
      if (emulator && downloads.size > 0) await host.removeDownloads(emulator, [...downloads]);
      downloads.clear();
      installed.clear();
      installedFrom = null;
      await servers.stop();
      // Read last, once Appium is down: reading the log drives nothing on the device.
      if (emulator && logsDirectory) await host.keepDeviceLog(emulator, join(logsDirectory, "logcat.log")).catch(() => {});
      if (left) throw left;
    },
  };
}
