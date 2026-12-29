// The protocol's methods on Chromium, through the Playwright library. One driver drives one app:
// `start` launches a headless Chromium on the target's base URL, `stop` closes it.
//
// A find is Playwright's own query (locators.mjs): getByRole, getByTestId and a text engine (text_engine.mjs), from the
// page or chained from the element it is found within. Only look reads the whole page, since
// reporting the whole page is its job.
//
// The pages a page shows in its iframes are read as part of it: look puts each one's elements under its iframe, a find
// asks every one shown, and each element's frame counts from the window's corner (frames.mjs).
//
// Handles are "<document>.<id>", given by the page (page_model.mjs), which keeps each mapped to the
// element itself. A handle is good for as long as its element is in the page: a change of the address
// that keeps the document (history.pushState, a hash) keeps its handles too. The document's number is
// one the driver gives once, so a handle never names an element of another document, tab or launch:
// it is stale there, and so is one whose element left the page.
//
// A page whose main thread never yields (a loop that never ends) answers no evaluate: each one is
// bounded (`timeout`, the page not responding), and `stop`, which the protocol answers at once
// (protocol.mjs), closes the browser under whatever call waits on it.
//
// Every tab of the browser's context is watched: one a link opens is listed by `tabs` and acted on
// once selected. A dialog the page opens (alert, confirm, prompt) stays open until `dialog` answers
// it, as it would for a person: the action that opened it answers at once, and every other call on
// the page is refused, naming the dialog, until it is answered.
import { mkdir, writeFile } from "node:fs/promises";
import { availableParallelism } from "node:os";
import { join } from "node:path";
import { entryAddress, known, listEntries, listEntriesWithSources, requireKnown, storyDrawn } from "./catalog.mjs";
import { describeObstacle, inPageElementHit, inPageIsDrawnAt, inPageRevealLabel, inPageRevealLabelled } from "./click_obstacle.mjs";
import { grantClipboardPermissions } from "./clipboard_permissions.mjs";
import { AdapterError } from "./errors.mjs";
import { convertPointToPage, convertRegionToWindow, isGone, placeOf, shownFrames } from "./frames.mjs";
import { pressKey } from "./keys.mjs";
import { ELEMENT_ENGINE_NAME, elementEngine, elementLocator, locatorOf } from "./locators.mjs";
import { goBack, originOf, watchNavigation } from "./navigation.mjs";
import { inPage } from "./page_model.mjs";
import { captureMagnified, keepMagnifierSized } from "./magnified_picture.mjs";
import { withDensity } from "./picture_density.mjs";
import { CALL_BUDGET_MS, FIND_LIMIT, findResult } from "./protocol.mjs";
import { changedBy } from "./screen_change.mjs";
import { inPageScrollArea, inPageScrollBy, inPageScrollsAt, inPageWindowScrollArea, scrollToEdgeForATurn } from "./scroll_edge.mjs";
import { TEXT_ENGINE_NAME, textEngine } from "./text_engine.mjs";

// The colour scheme Playwright gives a context that names none.
const UNSET_COLOUR_SCHEME = "light";
const DEFAULT_TEST_ID_ATTRIBUTE = "data-testid";
// How long one Playwright action may take before it is a timeout; Symphony bounds every call too.
const ACTION_TIMEOUT_MS = 15_000;
const RESPONSIVE_WITHIN_MS = 2_000;
// How long the page has to answer one evaluate (the page model, finding an element).
const EVALUATE_TIMEOUT_MS = ACTION_TIMEOUT_MS;
const LOG_LEVELS = { debug: "debug", log: "info", info: "info", warning: "warning", error: "error" };
const API_REQUESTS = new Set(["fetch", "xhr"]);
const MAX_REQUESTS = 500;
// A file upload gives: its name (protocol.schema.json, file_name) and its most bytes.
const FILE_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const MAX_FILE_BYTES = 1024 * 1024;
// What a person clicks to be asked for a file: a page may take a drop anywhere (to keep the browser from
// opening the file), so what is dropped onto one of these says nothing of where the file went.
const CLICKED_FOR_FILES = "button, a, label, summary, input, [role=button], [role=link], [role=menuitem]";
// How long a click has to open the browser's file picker.
const FILE_PICKER_WITHIN_MS = 2_000;
// How long a wheel's scroll has to stop.
const SCROLL_STOP_MS = 2_000;
// How long a scroll area stays at its edge before the edge is its last: a page of rows it loads there
// comes later. A turn ends after EDGE_TURN_MS, for a call Symphony gave up on to stop.
const EDGE_REST_MS = 1_000;
const EDGE_TURN_MS = 3_000;
const EDGE_POLL_MS = 50;
// How long after an action the tab it opened (a link's) has to show among the browser's.
const TAB_OPENS_WITHIN_MS = 500;
// How long the page has to show what a click, a typing or a key did.
const CHANGES_WITHIN_MS = 500;
const SHOWN_WITHIN_MS = 1_000;
const CHANGES_POLL_MS = 25;
const BLOCKED_SCRIPT_CAUSE = "(The iframe's sandbox attribute asks for this. This tool's own mouse prints it too, so it is no fault of the page.)";
// How long the images in the window have to load before a picture of them is taken.
const IMAGES_LOAD_WITHIN_MS = 3_000;
const IMAGES_POLL_MS = 25;
// A page may leave its images' decoding to the background (`decoding="async"`). Chromium then paints without the ones still
// decoding at the size they are shown, loaded as they are, and a picture taken at that moment has empty places.
const DRAW_WITH_IMAGES = "--disable-checker-imaging";
// How long a context menu has to show its items after the right click.
const MENU_WAIT_MS = 1_000;
// How long Playwright waits for an element to be one it can act on: a sheet over it that fades out, a panel
// that slides in.
const REACHABLE_WITHIN_MS = 1_000;
// What a person types into, as Playwright's selector of what is shown, and the most of them a refusal names.
const TYPED_INTO = ":is(input, textarea, select, [contenteditable]):visible";
const NAMED_FIELDS = 5;
// The height a catalog entry is laid out in when it is drawn with no window; its picture is as tall
// as what it draws.
const DRAWN_ENTRY_HEIGHT = 900;
// A picture's pixels to a CSS px each way, a Retina screen's: small text and hairlines stay sharp to who
// judges them. Every size and frame stays in CSS px.
const PIXEL_DENSITY = 2;
// The longest side, in pixels, of a picture a model is shown as it is: a longer one is shown scaled down.
const SHOWN_WHOLE_SIDE = 1568;

// A URL's path, without its query.
export function pathOf(url) {
  try {
    return new URL(url).pathname;
  } catch {
    return url.split("?")[0];
  }
}

// The Playwright libraries the element selector engine is registered with: once a process.
const registriesWithElementEngine = new WeakSet();

async function registerElementEngine(playwright) {
  if (registriesWithElementEngine.has(playwright.selectors)) return;
  registriesWithElementEngine.add(playwright.selectors);
  await playwright.selectors.register(ELEMENT_ENGINE_NAME, elementEngine);
  await playwright.selectors.register(TEXT_ENGINE_NAME, textEngine);
}

// The part of region inside the bounds (the viewport, whose corner is 0, 0), in CSS pixels; null when none is.
function partInside({ x: left = 0, y: top = 0, width: across, height: down }, region) {
  const x = Math.max(left, region.x);
  const y = Math.max(top, region.y);
  const width = Math.min(left + across, region.x + region.width) - x;
  const height = Math.min(top + down, region.y + region.height) - y;
  return width <= 0 || height <= 0 ? null : { x, y, width, height };
}

// The middle of the part of an element's box the window shows, since the middle of one longer than the
// window may be out of sight; of the whole box when it shows none.
function shownMiddle(viewport, box) {
  const { x, y, width, height } = partInside(viewport, box) ?? box;
  return { x: x + width / 2, y: y + height / 2 };
}

// What `answer` gives, or undefined once the time passed.
async function answerWithin(answer, milliseconds) {
  let timer;
  const passed = new Promise((resolve) => (timer = setTimeout(resolve, milliseconds)));
  try {
    return await Promise.race([answer, passed]);
  } finally {
    clearTimeout(timer);
  }
}

// Runs in the page: whether every image a picture of the window, or of the whole page, shows is loaded, once they are
// decoded too. On the whole page a lazy one is loaded at once.
async function inPageImagesDrawn(wholePage) {
  const isPictured = (image) => {
    const box = image.getBoundingClientRect();
    const inWindow = box.right > 0 && box.bottom > 0 && box.left < innerWidth && box.top < innerHeight;
    return box.width > 0 && box.height > 0 && (wholePage || inWindow);
  };
  const pictured = [...document.images].filter(isPictured);
  if (wholePage) for (const image of pictured) image.loading = "eager";
  if (pictured.some((image) => !image.complete)) return false;
  await Promise.allSettled(pictured.map((image) => image.decode()));
  return true;
}

// Runs in the page: puts the entries in its local storage, null removing a key, and answers what it held before.
function inPageStore(entries) {
  const before = {};
  for (const [key, value] of Object.entries(entries)) {
    before[key] = localStorage.getItem(key);
    if (value === null) localStorage.removeItem(key);
    else localStorage.setItem(key, value);
  }
  return before;
}

export function createDriver({ playwright, evidenceDirectory, launchOptions = {}, evaluateTimeoutMs = EVALUATE_TIMEOUT_MS, callBudgetMs = CALL_BUDGET_MS, drawnAtOnce = availableParallelism(), fetchPage = fetch, log = () => {} }) {
  let browser = null;
  // Moves on at every stop, so a start that a stop overtook closes what it launched.
  let stops = 0;
  let context = null;
  let page = null;
  let target = null;
  let attribute = DEFAULT_TEST_ID_ATTRIBUTE;
  // Moves on with every navigation of the page's main frame, one that keeps its document too, and with the tab.
  let generation = 0;
  // The last number given to a document that has none yet, for its handles.
  let lastDocument = 0;
  let crashed = false;
  // The window's size and what the page is told of the system's appearance, which every tab and a
  // relaunch keep, as a browser's window does; a start begins afresh. A start that names no size
  // takes the browser's own window's (browserWindowSize), never Playwright's default.
  let viewport = null;
  let media = {};
  // What the app's local storage is given as its context opens, by key: the target's (local_storage), with
  // what an appearance stored since, so a relaunch opens the app in it.
  let storage = {};
  // The last action: when it ended, and how many tabs there were before it.
  let acted = { at: 0, tabs: 0 };
  let requests = [];
  let logs = [];
  let pictures = 0;
  // The dialog a tab opened and no call has answered yet, and the signal its opening gives the
  // action waiting on it.
  let openDialog = null;
  let dialogOpened = signal();
  // Each tab's navigation (navigation.mjs).
  const navigations = new WeakMap();

  function signal() {
    let resolve;
    const promise = new Promise((done) => (resolve = done));
    return { promise, resolve };
  }

  function running() {
    if (!page) throw new AdapterError("app_crashed", "the app is not started: call start first");
    if (crashed) throw new AdapterError("app_crashed", "the page crashed");
    if (openDialog) throw new AdapterError("invalid_params", `a ${openDialog.type()} dialog is open ("${openDialog.message()}"): answer it with dialog first`);
    return page;
  }

  // An action that may open a dialog: it answers once it is done, or as soon as the dialog opens,
  // since the page waits on the dialog and the action with it.
  async function acting(action) {
    const opened = dialogOpened.promise;
    const tabs = context.pages?.().length;
    action.catch(() => {});
    await Promise.race([action, opened]);
    acted = { at: Date.now(), tabs };
  }

  // What the page shows, as one number to compare: its markup, what its fields hold and how far it is
  // scrolled. Null when the page does not say in time (a page busy with what the action started).
  async function fingerprint() {
    const read = page.evaluate(() => {
      const fields = Array.from(document.querySelectorAll("input, textarea, select"), (field) => `${field.value}|${field.checked}`);
      const text = `${location.href}\n${scrollX},${scrollY}\n${fields.join("\n")}\n${document.documentElement.outerHTML}`;
      let hash = 5381;
      for (let index = 0; index < text.length; index += 1) hash = (Math.imul(hash, 33) ^ text.charCodeAt(index)) | 0;
      return hash;
    });
    return Promise.race([read.catch(() => null), pause(SHOWN_WITHIN_MS).then(() => null)]);
  }

  // An action, and whether the screen changed after it, where that is known (screen_change.mjs): the
  // markup holds no canvas, no iframe's page and no shadow tree, so the page's picture is compared beside
  // it. Another page, a dialog and a tab it opened are changes no picture has to tell. When it took the tab
  // to another page, or on its way to one, the answer says which.
  async function actingOnPage(action) {
    const view = generation;
    const tabs = context.pages().length;
    const navigation = navigations.get(page);
    const pendingBefore = navigation.pending();
    const isLeaving = () => navigation.pending() !== null && navigation.pending() !== pendingBefore;
    // Playwright holds an action until the page it leads to answers, and calls it timed out when that takes
    // too long; the action itself was done.
    const done = async () => {
      try {
        await action();
      } catch (error) {
        if (error?.name !== "TimeoutError" || !isLeaving()) throw error;
      }
    };
    const { changed } = await changedBy(() => acting(done()), {
      picture: pagePicture,
      said: fingerprint,
      sure: () => openDialog !== null || generation !== view || context.pages().length !== tabs,
      within: CHANGES_WITHIN_MS,
      every: CHANGES_POLL_MS,
    });
    const answer = changed === undefined ? {} : { changed };
    if (openDialog === null && (generation !== view || isLeaving())) answer.page = await navigation.describe(target.base_url);
    return answer;
  }

  // The page as it shows, without its caret; null when it does not draw in time (a busy page).
  const pagePicture = () => Promise.race([page.screenshot({ timeout: SHOWN_WITHIN_MS, scale: "css" }).catch(() => null), pause(SHOWN_WITHIN_MS).then(() => null)]);

  // The browser's tabs, once one the last action opened has had its time to show.
  async function openTabs() {
    while (context.pages().length === acted.tabs && Date.now() - acted.at < TAB_OPENS_WITHIN_MS) await pause(20);
    return context.pages();
  }

  async function makeCurrent(tab) {
    page = tab;
    generation += 1;
    await setWindowSize(viewport);
    await tab.emulateMedia(media);
  }

  async function launch() {
    try {
      return await playwright.chromium.launch({ headless: true, ...launchOptions, args: [...(launchOptions.args ?? []), DRAW_WITH_IMAGES] });
    } catch (error) {
      // A host without Chromium's libraries, or without the browser build, is the host's fault.
      throw new AdapterError("environment_fault", `Chromium cannot start on this host: ${String(error?.message ?? error).trim()}`);
    }
  }

  // The size a page has in the browser's own window, read from a page Playwright leaves alone. It is
  // then named like any other size: Playwright sets a density only on a page whose size it is given.
  async function browserWindowSize() {
    const unsized = await browser.newContext({ viewport: null });
    try {
      const blank = await unsized.newPage();
      return await blank.evaluate(() => ({ width: window.innerWidth, height: window.innerHeight }));
    } finally {
      await unsized.close().catch(() => {});
    }
  }

  // The context's option that has the app's local storage hold `storage` before its first page loads. Set once,
  // never again at each load, so what the page stores itself stays.
  function storageOption() {
    const localStorage = Object.entries(storage).map(([name, value]) => ({ name, value }));
    return localStorage.length === 0 ? {} : { storageState: { cookies: [], origins: [{ origin: new URL(target.base_url).origin, localStorage }] } };
  }

  // Puts the entries in the app's local storage (null removes a key) and loads its page again, so that it
  // reads them as it loads; loads nothing when they were there already. A tab outside the app opens the app's
  // first page for it, which the answer then names. Answers what it held before.
  async function storeAndReload(entries) {
    const live = running();
    const isOutside = () => originOf(live.url()) !== originOf(target.base_url);
    const left = isOutside();
    if (left) {
      await go(target.start_route ?? "/");
      if (isOutside()) throw new AdapterError("not_found", `the app's first page leads to ${live.url()}, outside ${target.base_url}, whose local storage holds its appearance`);
    }
    const before = await answered(live.evaluate(inPageStore, entries));
    for (const [key, value] of Object.entries(entries)) {
      if (value === null) delete storage[key];
      else storage[key] = value;
    }
    if (Object.entries(entries).some(([key, value]) => before[key] !== value)) await acting(reload(live));
    return left ? { stored_before: before, page: await navigations.get(live).describe(target.base_url) } : { stored_before: before };
  }

  async function reload(tab) {
    try {
      await tab.reload();
    } catch (error) {
      const navigation = navigations.get(tab);
      await navigation.untilErrorPageShows();
      // A page that is there and whose load event is late is loaded again.
      const page = navigation.pending() === null ? await navigation.describe(target.base_url) : {};
      if (!page.loading) throw new AdapterError("not_found", `the page did not load again: ${String(error?.message ?? error).trim()}`);
    }
  }

  // A new context and page on the target: the test id attribute is set first, so no page ever
  // opens reading another.
  async function openApp() {
    playwright.selectors.setTestIdAttribute(attribute);
    await registerElementEngine(playwright);
    viewport ??= await browserWindowSize();
    context = await browser.newContext({ baseURL: target.base_url, viewport, deviceScaleFactor: PIXEL_DENSITY, ...media, ...storageOption() });
    context.setDefaultTimeout(ACTION_TIMEOUT_MS);
    crashed = false;
    requests = [];
    logs = [];
    openDialog = null;
    dialogOpened = signal();
    context.on("page", watch);
    page = await context.newPage();
    await grantClipboardPermissions(browser, context, page);
    // The route a launch setting picked (start_route), else the app's root.
    await go(target.start_route ?? "/");
    return { state: "running" };
  }

  function watch(watched) {
    navigations.set(watched, watchNavigation(watched));
    watched.on("framenavigated", (frame) => {
      if (watched === page && frame === watched.mainFrame()) generation += 1;
    });
    watched.on("crash", () => {
      if (watched === page) crashed = true;
    });
    watched.on("dialog", (dialog) => {
      openDialog = dialog;
      dialogOpened.resolve();
    });
    watched.on("console", (message) => {
      logs.push({ level: LOG_LEVELS[message.type()] ?? "info", text: printedText(message), source: "console", ...blockedByIframe(message) });
    });
    watched.on("pageerror", (error) => logs.push({ level: "error", text: String(error?.message ?? error), source: "page" }));
    watched.on("requestfinished", (request) => record(request, false));
    watched.on("requestfailed", (request) => record(request, true));
  }

  // The browser answers a mouse or a key action on another way than it sends what the page printed meanwhile, so a
  // line may come after the action is done. A frame's answer comes on the same way as its lines, behind those printed
  // before it: once every frame of every tab answered, they are all in `logs`. A frame that does not answer in time (a
  // stuck page) holds up nothing: its lines so far are the answer.
  async function waitForPrintedLines() {
    const frames = context.pages().flatMap((tab) => tab.frames());
    await Promise.race([Promise.allSettled(frames.map((frame) => frame.evaluate(() => null))), pause(SHOWN_WITHIN_MS)]);
  }

  // The browser's own line (a page's has arguments) of what did not load says why and leaves the address out.
  function printedText(message) {
    const text = message.text();
    if (message.args().length > 0) return text;
    const { url } = message.location();
    return url === "" || text.includes(url) ? text : `${text} (${url})`;
  }

  // Playwright listens for the mouse in every page. In an iframe whose `sandbox` lets no script run, the browser prints an
  // error each time it holds such a listener back, the same one as for a script of the page: nothing that went wrong, as
  // the app asked for it.
  function blockedByIframe(message) {
    const isBlocked = message.args().length === 0 && /^Blocked script execution in .* because the document's frame is sandboxed/.test(message.text());
    return isBlocked ? { level: "info", text: `${message.text()} ${BLOCKED_SCRIPT_CAUSE}` } : {};
  }

  async function record(request, failed) {
    if (!API_REQUESTS.has(request.resourceType())) return;
    const timing = request.timing();
    const response = failed ? null : await request.response().catch(() => null);
    const entry = {
      method: request.method(),
      url: request.url(),
      status: response ? response.status() : null,
      duration_ms: timing.responseEnd >= 0 ? timing.responseEnd : null,
    };
    const body = request.method() === "GET" ? null : request.postData();
    if (body !== null && body !== undefined) entry.body = parsedBody(body);
    requests.push(entry);
  }

  // What a move sent: its JSON as data, any other body as its text.
  function parsedBody(text) {
    try {
      return JSON.parse(text);
    } catch {
      return text;
    }
  }

  async function visit(location, tab) {
    try {
      return await tab.goto(location);
    } catch (error) {
      // A drawn entry's page is not watched, and goes with its error page.
      await navigations.get(tab)?.untilErrorPageShows();
      throw new AdapterError("not_found", `${location} did not open: ${String(error?.message ?? error).trim()}`);
    }
  }

  // Where the app or a catalog entry is expected: a page the server has not, or fails at, is none.
  async function go(location, tab = page) {
    const response = await visit(location, tab);
    if (response && response.status() >= 400) throw new AdapterError("not_found", `no page at ${location} (HTTP ${response.status()})`);
  }

  // An evaluate that the page answers in time, or a timeout naming the page as not responding.
  async function answered(evaluation) {
    let timer;
    const limit = new Promise((_resolve, reject) => {
      timer = setTimeout(
        () => reject(new AdapterError("timeout", `the page did not answer within ${evaluateTimeoutMs} ms: it is not responding`)),
        evaluateTimeoutMs,
      );
    });
    try {
      return await Promise.race([evaluation, limit]);
    } finally {
      clearTimeout(timer);
    }
  }

  function model(args) {
    lastDocument += 1;
    return { attribute, document: lastDocument, ...args };
  }

  // The page model of a whole page: evaluate hands a function only its argument, so the
  // model is sent as an expression that calls it with no element.
  function pageModel(frame, args) {
    return answered(frame.evaluate(`(${inPage})(null, ${JSON.stringify(model(args))})`));
  }

  const placeOn = (iframe, place) => answered(iframe.evaluate(inPage, model({ mode: "frame_place", place })));

  // Where the window shows the page an element is in; null for the window's own page.
  async function placeAround(node) {
    return running().frames().length === 1 ? null : placeOf(await node.ownerFrame(), placeOn);
  }

  // The pages shown now, the window's own first, and those an element of `frame` holds, itself an iframe or not.
  const framesShown = async (tab = running()) => [{ frame: tab.mainFrame(), place: null }, ...(await shownFrames(tab.mainFrame(), null, placeOn))];
  const framesWithin = async (node, frame) => shownFrames(frame, await placeOf(frame, placeOn), placeOn, (iframe) => answered(iframe.evaluate((inner, outer) => outer.contains(inner), node)));

  // What `read` answers of each page shown, without one that left meanwhile.
  async function ofEach(shown, read) {
    const answers = await Promise.all(
      shown.map((each) =>
        read(each).catch((error) => {
          if (each.place && isGone(error)) return null;
          throw error;
        }),
      ),
    );
    return answers.filter((answer) => answer !== null);
  }

  function checkHandle(handle) {
    if (!/^\d+\.\d+$/.test(handle)) throw new AdapterError("not_found", `${handle} is not a handle`);
    return handle;
  }

  async function element(handle) {
    const frames = running().frames();
    checkHandle(handle);
    for (const frame of frames) {
      const found = await answered(
        frame.evaluateHandle((wanted) => {
          const node = window.__symphonyElements?.elements.get(wanted);
          return node?.isConnected ? node : null;
        }, handle),
      ).catch((error) => {
        if (frame.parentFrame() && isGone(error)) return null;
        throw error;
      });
      const node = found?.asElement();
      if (node) return node;
    }
    throw new AdapterError("stale", `${handle} is no longer in the view; find the element again`);
  }

  async function describe(node, mode = "describe") {
    return answered(node.evaluate(inPage, model({ mode, place: await placeAround(node) })));
  }

  // The tree of a page, or of the element `within` it, each iframe in it holding the elements of the page it shows.
  async function treeOf(frame, place, { within = null, depth = null }) {
    const tree = await pageModel(frame, { mode: "tree", within, depth, place });
    if (!tree) return null;
    for (const child of await shownFrames(frame, place, placeOn)) {
      const { handle } = await answered(child.iframe.evaluate(inPage, model({ mode: "describe", place })));
      const holder = nodeOf(tree, handle, depth);
      if (!holder?.node.children) continue;
      const [shown] = await ofEach([child], (each) => pageModel(each.frame, { mode: "tree", depth: holder.depth, place: each.place }));
      if (shown) holder.node.children = shown.children;
    }
    return tree;
  }

  // The node of `handle` in a tree cut at `depth`, and the depth left at it.
  function nodeOf(node, handle, depth) {
    if (node.handle === handle) return { node, depth };
    for (const child of node.children ?? []) {
      const found = nodeOf(child, handle, depth === null ? null : depth - 1);
      if (found) return found;
    }
    return null;
  }

  // An action Playwright has REACHABLE_WITHIN_MS to find possible, by its own checks: it waits for the element
  // to be shown, still, enabled and, for a pointer, not covered, and does nothing when it is not. What it
  // found is then told from the element's own state: `enabled`, `edits` and `pointer` say what the action needs of it.
  // With `byLabel`, an action the element's own label takes the mouse for is made on that label: it is then
  // given the label and where in it. When nothing stands in the way any more, what did went meanwhile (a sheet
  // faded, a panel came to rest), and the action has the time once more.
  async function withinReach(node, handle, { undone, enabled = true, edits = false, pointer = false, byLabel = false, again = true }, action) {
    try {
      return await action({ timeout: REACHABLE_WITHIN_MS });
    } catch (error) {
      if (error?.name !== "TimeoutError") throw error;
      // One that left the page meanwhile is stale.
      await element(handle);
      const { reason, hit, label } = await answered(obstacleTo(node, { enabled, edits, pointer, byLabel }));
      if (label) return withinReach(label.node, handle, { undone, enabled, pointer }, (bound) => action(bound, label));
      if (reason) throw new AdapterError("not_shown", describeObstacle(handle, reason, undone, hit));
      if (again) return withinReach(node, handle, { undone, enabled, edits, pointer, byLabel, again: false }, action);
      throw new AdapterError("timeout", `${handle} is shown and nothing covers it, and it was not ready within ${2 * REACHABLE_WITHIN_MS} ms, so nothing was ${undone}: it may still be moving, or the page is busy; try again`);
    }
  }

  async function obstacleTo(node, { enabled, edits, pointer, byLabel }) {
    const bound = { timeout: RESPONSIVE_WITHIN_MS };
    const box = await node.boundingBox(bound);
    const hasSize = box && box.width > 0 && box.height > 0;
    const label = byLabel ? await labelInPlaceOf(node, hasSize ? box : null) : null;
    if (box && !hasSize && !label) return { reason: "no_size" };
    if (!label && !(await node.isVisible())) return { reason: "hidden" };
    if (enabled && !(await node.isEnabled(bound))) return { reason: "disabled" };
    if (edits && !(await node.isEditable(bound))) return { reason: "read_only" };
    if (!pointer) return {};
    const place = await placeAround(node);
    const answer = await node.evaluateHandle(inPageElementHit, convertPointToPage(place, shownMiddle(viewport, label ? await label.boundingBox(bound) : box)));
    if ((await answer.jsonValue()) === null) return {};
    const hit = (await answer.getProperty("element")).asElement();
    if (!hit) return { reason: "off_screen" };
    const [holdsAsked, position] = await Promise.all(["holdsAsked", "position"].map(async (name) => (await answer.getProperty(name)).jsonValue()));
    const labelHit = (await answer.getProperty("label")).asElement();
    const scale = place?.scale ?? 1;
    const at = position && { position: { x: position.x * scale, y: position.y * scale } };
    return { reason: holdsAsked ? "passed_through" : "covered", hit: await describe(hit, "describe_obstacle"), label: byLabel && labelHit ? { node: labelHit, at } : null };
  }

  // The label a page shows in place of a control it draws nowhere (hidden, clipped away, or with no size), brought
  // into the window; null for a control that is drawn, and for one with no label shown.
  async function labelInPlaceOf(node, box) {
    if (box && (await node.evaluate(inPageIsDrawnAt, convertPointToPage(await placeAround(node), shownMiddle(viewport, box))))) return null;
    return (await node.evaluateHandle(inPageRevealLabel)).asElement();
  }

  // Playwright's checks of a click, without the click.
  const checkTakesClick = (node, handle, button) => withinReach(node, handle, { undone: "clicked", pointer: true }, (bound) => node.click({ button, trial: true, ...bound }));

  // What a left click or a hover on an element is made on, by Playwright's checks of that `action` without it: the
  // element, or its label where that takes the mouse for it. HTML gives a label's click, and its hover, to its
  // control, and nothing else of the mouse's. A control with a label is looked at first, since Playwright would
  // wait out its checks of one its label is over.
  async function takerOf(node, handle, action, { undone, enabled }) {
    const needs = { undone, enabled, pointer: true };
    const check = async (bound, taker = { node, at: {} }) => {
      await taker.node[action]({ ...taker.at, trial: true, ...bound });
      return taker;
    };
    if (await answered(node.evaluate(inPageRevealLabelled))) {
      const { label } = await answered(obstacleTo(node, { ...needs, byLabel: true }));
      if (label) return withinReach(label.node, handle, needs, (bound) => check(bound, label));
    }
    return withinReach(node, handle, { ...needs, byLabel: true }, check);
  }

  // The element of a target the mouse moves onto, brought into the window with nothing over it, by Playwright's
  // checks of a hover, without the hover; null for a point, which is where it is.
  async function elementUnderMouse({ handle }, undone) {
    if (!handle) return null;
    const node = await element(handle);
    await withinReach(node, handle, { undone, enabled: false, pointer: true }, (bound) => node.hover({ trial: true, ...bound }));
    return node;
  }

  // Playwright's checks of an element keys are typed at: shown and enabled. One that is read-only takes keys
  // too: a list a page opens as they come.
  async function checkTakesKeys(node, handle) {
    await withinReach(node, handle, { undone: "typed" }, async (bound) => {
      await node.waitForElementState("visible", bound);
      await node.waitForElementState("enabled", bound);
    });
  }

  // The keyboard's focus on an element, or on what it holds; refused when it takes none, since the keys would
  // go to whatever had the focus. The fields it holds are named and none is picked: an answer has no way to say
  // that another element than the one asked for was typed into.
  async function focusForKeys(node, handle) {
    await node.focus();
    // The page as a whole takes its keys with nothing focused; the document says of a shadow root's own only its host.
    if (await answered(node.evaluate((each) => each.contains(document.activeElement) || each.matches(":focus-within")))) return;
    const { elements } = await describeElements(await scopesOf(handle), (scope) => scope.locator(TYPED_INTO), NAMED_FIELDS);
    const fields = elements.map(({ handle: field, role, name }) => `${field}, ${JSON.stringify(name ? { role, name } : { role })}`);
    const next = fields.length > 0 ? `name the field in it: ${fields.join("; ")}` : "name the field itself, or click what opens it and type with no target";
    throw new AdapterError("invalid_params", `${handle} takes no keyboard focus, so nothing was typed: ${next}`);
  }

  // Files dropped onto an element, and whether it takes them: a page takes a drag by cancelling its
  // dragover. One that does not is told that the drag left it, and is dropped nothing.
  async function dropFiles(node, payloads) {
    const given = payloads.map(({ name, mimeType, buffer }) => ({ name, mimeType, content: buffer.toString("base64") }));
    const dropping = node.evaluate((zone, files) => {
      const transfer = new DataTransfer();
      for (const file of files) {
        const bytes = Uint8Array.from(atob(file.content), (character) => character.charCodeAt(0));
        transfer.items.add(new File([bytes], file.name, { type: file.mimeType }));
      }
      const isCancelled = (type) => !zone.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, dataTransfer: transfer }));
      isCancelled("dragenter");
      const isTaken = isCancelled("dragover");
      isCancelled(isTaken ? "drop" : "dragleave");
      return isTaken;
    }, given);
    await acting(dropping);
    // A dialog the drop opened holds the page, which took the files to open it.
    return openDialog !== null || dropping;
  }

  // Files picked in the browser's file picker, which a click on the element opens.
  async function pickFiles(node, handle, payloads) {
    const taker = await takerOf(node, handle, "click", { undone: "clicked", enabled: true });
    const opened = running().waitForEvent("filechooser", { timeout: ACTION_TIMEOUT_MS }).catch(() => null);
    await acting(taker.node.click(taker.at));
    const picker = await Promise.race([opened, pause(FILE_PICKER_WITHIN_MS).then(() => null)]);
    if (!picker) throw new AdapterError("not_shown", `${handle} was clicked and opened no file picker, and it takes no dropped files, so the app got no file: name the file input, the button that opens the picker or the drop zone`);
    await acting(picker.setFiles(payloads));
  }

  async function bringIntoView(node, handle, undone) {
    await withinReach(node, handle, { undone, enabled: false }, async (bound) => {
      await node.waitForElementState("visible", bound);
      await node.scrollIntoViewIfNeeded(bound);
    });
  }

  // The first `limit` (null: all) of the elements Playwright's query finds in the scopes, described in each page
  // in one call, and how many it found.
  async function describeElements(scopes, query, limit = FIND_LIMIT) {
    const found = await ofEach(scopes, ({ scope, place }) => answered(query(scope).evaluateAll(inPage, model({ mode: "describe_all", limit, place }))));
    const elements = found.flatMap((each) => each.elements);
    return { elements: limit === null ? elements : elements.slice(0, limit), matched: found.reduce((sum, each) => sum + each.matched, 0) };
  }

  // The element that has the keyboard focus, the innermost one where it is in a shadow tree: null when none
  // has it, undefined when the page does not say.
  async function focusedElement() {
    try {
      return (await describeElements(await scopesOf(), (scope) => scope.locator("*:focus"))).elements.at(-1) ?? null;
    } catch {
      return undefined;
    }
  }

  // Where a find looks: every page shown, or the element of the handle it is found within and the pages that one holds.
  async function scopesOf(within) {
    if (within === undefined) return (await framesShown()).map(({ frame, place }) => ({ scope: frame, place }));
    const node = await element(within);
    const frame = await node.ownerFrame();
    const held = running().frames().length === 1 ? [] : await framesWithin(node, frame);
    return [{ scope: elementLocator(frame, within), place: await placeAround(node) }, ...held.map((each) => ({ scope: each.frame, place: each.place }))];
  }

  // A point the mouse can be at: Chromium drops, without a word, what is sent to one outside the window.
  // A target with none passes: its element is brought into the window.
  function checkInWindow({ point }) {
    if (!point) return;
    const { x, y } = point;
    if (x >= 0 && y >= 0 && x < viewport.width && y < viewport.height) return;
    throw new AdapterError("not_shown", `the point ${x}, ${y} is outside the window (${viewport.width} by ${viewport.height} px), so nothing was done: name the element there by its handle or a locator, which brings it into view, or scroll to it first`);
  }

  async function center(targetParams) {
    if (targetParams.point) return targetParams.point;
    const box = await (await element(targetParams.handle)).boundingBox();
    if (!box) throw new AdapterError("not_found", `${targetParams.handle} is not shown`);
    return shownMiddle(viewport, box);
  }

  function pictureName(prefix) {
    pictures += 1;
    return `${prefix}-${process.pid}-${pictures}.png`;
  }

  async function picture(prefix, options, tab = running(), density = PIXEL_DENSITY) {
    await mkdir(evidenceDirectory, { recursive: true });
    const name = pictureName(prefix);
    const png = await tab.screenshot({ timeout: ACTION_TIMEOUT_MS, ...options });
    await writeFile(join(evidenceDirectory, name), withDensity(png, density));
    return name;
  }

  async function setWindowSize(size) {
    await page.setViewportSize(size);
    await keepMagnifierSized(page, metrics(size));
    viewport = size;
  }

  const metrics = ({ width, height }) => ({ width, height, deviceScaleFactor: PIXEL_DENSITY });

  // The images in the window drawn, as a visitor soon sees them: a page loads one marked lazy only once it is scrolled near,
  // and until then its place is empty. One that does not load in time is pictured as it is. For a picture of the whole page
  // (`wholePage`), which nobody scrolls, every image shown on it counts, and a lazy one is loaded at once.
  const imagesDrawn = async (tab = running(), wholePage = false) => ofEach(await framesShown(tab), ({ frame }) => imagesDrawnIn(frame, wholePage));
  // Waited for here and not in the page: one that lets no script run (a sandboxed iframe) runs no timer either, and
  // prints an error for each it is asked for.
  const imagesDrawnIn = async (frame, wholePage) => {
    const until = Date.now() + IMAGES_LOAD_WITHIN_MS;
    const areDrawn = () => answerWithin(answered(frame.evaluate(inPageImagesDrawn, wholePage)), until - Date.now());
    while (!(await areDrawn()) && Date.now() < until) await pause(IMAGES_POLL_MS);
  };

  // Has the images that offer versions of themselves (`srcset`) pick theirs again, one frame after the other. Chromium
  // takes a larger version than the one that fits when its memory cache holds it, so which one an image shows depends on
  // what loaded before it, and one page's pictures differ from drawing to drawing. With the cache emptied before each frame
  // picks, an image picks after the ones before it in its frame, whatever loaded first. A picture of the whole page has the
  // images pick once more while it is taken: from the cache emptied again, they pick the same.
  const pickImageVersionsAgain = async (window, tab) => {
    const network = await window.newCDPSession(tab);
    // Turning the cache off is what empties it.
    const emptyMemoryCache = async () => {
      for (const cacheDisabled of [true, false]) await network.send("Network.setCacheDisabled", { cacheDisabled });
    };
    const pickIn = async ({ frame }) => {
      await emptyMemoryCache();
      await answered(
        frame.evaluate(() => {
          for (const offer of document.querySelectorAll("img[srcset], source[srcset]")) offer.setAttribute("srcset", offer.getAttribute("srcset"));
        }),
      );
      await imagesDrawnIn(frame, true);
    };
    for (const shown of await framesShown(tab)) await ofEach([shown], pickIn);
    await emptyMemoryCache();
  };

  // The part of a region the page has, counted from the window's corner as every frame is, and Playwright's shot
  // of it. One not whole in the window is taken of the whole page, which Playwright counts from the page's
  // corner and draws where it is: nothing is scrolled.
  async function shotOf(region) {
    const shown = partInside(viewport, region);
    if (shown && shown.width === region.width && shown.height === region.height) return { frame: shown, beyondWindow: false, shot: { clip: shown } };
    const whole = await answered(
      running().evaluate(() => {
        const { scrollWidth: width, scrollHeight: height } = document.documentElement;
        return { x: -window.visualViewport.pageLeft, y: -window.visualViewport.pageTop, width, height };
      }),
    );
    const frame = partInside(whole, region);
    if (!frame) {
      const bounds = `x ${whole.x} to ${whole.x + whole.width} and y ${whole.y} to ${whole.y + whole.height}, in px from the window's top left corner`;
      throw new AdapterError("not_found", `the region ${JSON.stringify(region)} is outside the page, which has ${bounds}. What a scroll area hides is brought into view by ui_scroll with reveal, its handle, and pictured in that call with look: "window"`);
    }
    return { frame, beyondWindow: true, shot: { fullPage: true, clip: { ...frame, x: frame.x - whole.x, y: frame.y - whole.y } } };
  }

  // A region at more pixels a px than the screen has. The file says the screen's own density, so that a
  // viewer shows it magnified too.
  async function magnifiedPicture({ frame, beyondWindow }, density) {
    const name = pictureName("look");
    const { png, size } = await answered(captureMagnified(running(), frame, density, metrics(viewport), beyondWindow));
    await mkdir(evidenceDirectory, { recursive: true });
    await writeFile(join(evidenceDirectory, name), withDensity(png, PIXEL_DENSITY));
    return { picture: name, picture_size: size };
  }

  async function closeBrowser() {
    const closing = browser;
    browser = context = page = null;
    openDialog = null;
    if (!closing) return;
    try {
      // Answers once the browser's process ended.
      await closing.close();
    } catch (error) {
      // A browser that had already gone is closed.
      if (closing.isConnected()) throw new AdapterError("adapter_fault", `the browser did not close: ${error?.message ?? error}`);
    }
  }

  // A catalog entry in the window, at the size and in the appearance its call names.
  async function openEntry({ window: size, ...entry }) {
    const { catalog, base_url: baseUrl } = target;
    const address = entryAddress(catalog, entry);
    await known(catalog, baseUrl, fetchPage, entry);
    if (size) {
      await setWindowSize(size);
    }
    if (entry.appearance) {
      media = { ...media, colorScheme: entry.appearance };
      await page.emulateMedia(media);
    }
    await go(address);
    await storyDrawn(page, catalog, entry);
  }

  // Each entry drawn on a page of its own, never one of the app's tabs, as many at once as the run has cores: its
  // picture, or why it was not drawn, in the order asked. What Symphony gave up on is not drawn further.
  async function drawEntries(entries, width, signal) {
    const { catalog, base_url: baseUrl } = target;
    const listed = catalog?.kind === "storybook" ? await listEntries(catalog, baseUrl, fetchPage) : null;
    const drawing = { drawer: browser, catalog, listed, page: { baseURL: baseUrl, viewport: { width, height: DRAWN_ENTRY_HEIGHT }, deviceScaleFactor: PIXEL_DENSITY, ...media } };
    const drawn = new Array(entries.length);
    const waiting = [...entries.entries()];
    const drawInTurn = async () => {
      while (waiting.length > 0 && !signal?.aborted) {
        const [position, entry] = waiting.shift();
        drawn[position] = await drawEntry(drawing, entry);
      }
    };
    await Promise.all(Array.from({ length: Math.min(drawnAtOnce, entries.length) }, drawInTurn));
    if (waiting.length > 0) throw new AdapterError("timeout", `Symphony gave up on the drawing after ${entries.length - waiting.length} of ${entries.length} entries`);
    return drawn;
  }

  // In a browser context of its own, so that nothing another entry's page stored reaches it: its picture is the same
  // whatever was drawn before it or beside it.
  async function drawEntry({ drawer, catalog, listed, page: pageOptions }, entry) {
    let window = null;
    try {
      const address = entryAddress(catalog, entry);
      if (listed) requireKnown(listed, entry);
      window = await drawer.newContext({ ...pageOptions, colorScheme: entry.appearance });
      window.setDefaultTimeout(ACTION_TIMEOUT_MS);
      const tab = await window.newPage();
      await grantClipboardPermissions(drawer, window, tab);
      await go(address, tab);
      await storyDrawn(tab, catalog, entry);
      await imagesDrawn(tab, true);
      await pickImageVersionsAgain(window, tab);
      // An animation caught midway would be another picture at each drawing: one that ends is drawn ended, and one
      // that never does as it is before it starts.
      return { pictures: [await picture("catalog", { fullPage: true, animations: "disabled" }, tab)] };
    } catch (error) {
      return { error: { code: error?.code === "not_found" ? "not_found" : "adapter_fault", detail: String(error?.detail ?? error?.message ?? error) } };
    } finally {
      await window?.close().catch(() => {});
    }
  }

  const pause = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

  // The pages at a point of the window, the innermost first, each with the point as it counts it.
  async function framesAt(point) {
    const at = [];
    for (const { frame, place, iframe } of await framesShown()) {
      const around = at.find((each) => each.frame === frame.parentFrame());
      const isThere = !iframe || (around && (await answered(iframe.evaluate((node, { x, y }) => node.getRootNode().elementFromPoint(x, y) === node, around.point))));
      if (isThere) at.unshift({ frame, place, point: convertPointToPage(place, point) });
    }
    return at;
  }

  // The innermost page at a point that has something to scroll there, else the window's own.
  async function scrolledFrameAt(point) {
    const at = await framesAt(point);
    for (const each of at.slice(0, -1)) {
      if (await answered(each.frame.evaluate(inPageScrollsAt, each.point))) return each;
    }
    return at.at(-1);
  }

  // The scroll offset of the scroll area under a page's point: the innermost element there that scrolls,
  // else the page.
  function scrollOffsetAt({ frame, point }) {
    return answered(
      frame.evaluate(({ x, y }) => {
        const scrolls = (node) => /(auto|scroll|overlay)/.test(getComputedStyle(node).overflowY + getComputedStyle(node).overflowX) && (node.scrollHeight > node.clientHeight || node.scrollWidth > node.clientWidth);
        let node = document.elementFromPoint(x, y);
        while (node && node !== document.body && node !== document.documentElement && !scrolls(node)) node = node.parentElement;
        const area = node && node !== document.body && node !== document.documentElement ? node : document.scrollingElement;
        return { x: area.scrollLeft, y: area.scrollTop };
      }, point),
    );
  }

  // The offset once two reads a frame apart agree, within SCROLL_STOP_MS.
  async function stoppedScrollOffsetAt(scrolled) {
    const until = Date.now() + SCROLL_STOP_MS;
    let last = await scrollOffsetAt(scrolled);
    for (;;) {
      await answered(running().evaluate(() => new Promise((resolve) => requestAnimationFrame(() => resolve()))));
      const now = await scrollOffsetAt(scrolled);
      if ((now.x === last.x && now.y === last.y) || Date.now() >= until) return now;
      last = now;
    }
  }

  // The page's scroll area, else that of the pages at the middle of the window, the outermost first.
  async function windowScrollArea(sideways) {
    const middle = { x: viewport.width / 2, y: viewport.height / 2 };
    const areaOf = async (frame) => (await answered(frame.evaluateHandle(inPageWindowScrollArea, { sideways }))).asElement();
    const own = await areaOf(running().mainFrame());
    if (own) return own;
    for (const { frame } of (await framesAt(middle)).reverse().slice(1)) {
      const area = await areaOf(frame);
      if (area) return area;
    }
    return (await answered(running().evaluateHandle(() => document.scrollingElement ?? document.documentElement))).asElement();
  }

  // What a scroll at an element scrolls from: an iframe stands for the page it shows.
  async function scrolledFrom(node) {
    const inner = await node.contentFrame();
    return inner ? (await answered(inner.evaluateHandle(() => document.documentElement))).asElement() : node;
  }

  // The scroll area at the target, or the page with none, at its edge for good, or as near as it got before the call's budget
  // passed or Symphony gave up on it.
  async function scrollToEdge(scrollTarget, edge, signal) {
    const until = Date.now() + callBudgetMs;
    const scrolled = scrollTarget?.point ? await scrolledFrameAt(scrollTarget.point) : null;
    const turn = { edge, restMs: EDGE_REST_MS, turnMs: EDGE_TURN_MS, pollMs: EDGE_POLL_MS, ask: answered };
    let rounds = 0;
    for (;;) {
      let node = null;
      if (!scrollTarget) node = await windowScrollArea(false);
      else if (scrollTarget.handle) node = await scrolledFrom(await element(scrollTarget.handle));
      const held = await answered(node ? node.evaluateHandle(inPageScrollArea) : scrolled.frame.evaluateHandle(`(${inPageScrollArea})(null, ${JSON.stringify(scrolled.point)})`));
      const reached = await scrollToEdgeForATurn(held, turn);
      rounds += reached.rounds;
      const place = node ? await placeAround(node) : scrolled.place;
      if (reached.rested || signal?.aborted || Date.now() >= until) return { at_edge: reached.rested, rounds, scroll_area: convertRegionToWindow(place, reached.scroll_area), visible: reached.visible };
    }
  }

  return {
    async start({ target: appTarget, window: size = null, appearance }) {
      const stopsBefore = stops;
      await closeBrowser();
      target = appTarget;
      viewport = size;
      media = appearance ? { colorScheme: appearance } : {};
      storage = { ...appTarget.local_storage };
      attribute = appTarget.test_id_attribute ?? DEFAULT_TEST_ID_ATTRIBUTE;
      const launched = await launch();
      if (stops !== stopsBefore) {
        await launched.close().catch(() => {});
        throw new AdapterError("app_crashed", "the app was stopped while it started");
      }
      browser = launched;
      log("browser launched");
      // The browser's end, whether this driver closed it or it died: the adapter lives on either way.
      launched.on?.("disconnected", () => log("browser exited"));
      return { ...(await openApp()), appearance: media.colorScheme ?? UNSET_COLOUR_SCHEME };
    },

    async stop() {
      stops += 1;
      await closeBrowser();
      return { state: "stopped" };
    },

    async status() {
      if (!page) return { state: "stopped" };
      if (crashed) return { state: "crashed", detail: "the page crashed" };
      // A page waiting on its dialog answers nothing until the dialog is answered; it runs.
      if (openDialog) return { state: "running" };
      const navigation = navigations.get(page);
      const answered = await Promise.race([page.evaluate(() => ({ path: location.pathname + location.search, title: document.title })).catch(() => false), pause(RESPONSIVE_WITHIN_MS).then(() => null)]);
      // A page on its way to another answers nothing until that one does: the page says which.
      if (answered === null) return { state: "not_responding", detail: `the page did not answer within ${RESPONSIVE_WITHIN_MS} ms`, page: await navigation.describe(target.base_url) };
      return answered ? { state: "running", report: answered, page: await navigation.describe(target.base_url) } : { state: "crashed", detail: "the page is gone" };
    },

    async relaunch() {
      running();
      await context.close().catch(() => {});
      return openApp();
    },

    async open({ location, back, component, ...entry }) {
      const live = running();
      if (component !== undefined) {
        await openEntry({ component, ...entry });
        return {};
      }
      if (back) {
        const view = generation;
        const navigation = navigations.get(live);
        const wentBack = await goBack(live).catch(async (error) => {
          await navigation.untilErrorPageShows();
          // It went back to a page that does not load, or not yet: the answer says so.
          if (generation !== view || navigation.pending() !== null) return true;
          throw new AdapterError("not_found", `the page did not go back: ${String(error?.message ?? error).trim()}`);
        });
        if (!wentBack) throw new AdapterError("not_found", "there is no earlier page in this tab's history");
        return { page: await navigation.describe(target.base_url) };
      }
      const navigation = navigations.get(live);
      try {
        // The page the server answers an error with is a page as any other: the answer says its status.
        await visit(location, live);
      } catch (error) {
        // A page that is there and whose load event is late is open, and its answer says it still loads.
        const page = navigation.pending() === null ? await navigation.describe(target.base_url) : {};
        if (!page.loading) throw error;
        return { page };
      }
      return { page: await navigation.describe(target.base_url) };
    },

    // Files given to a file input, as a person picks them; dropped onto an element that takes dropped
    // files (a drop zone), as a person drags them in from outside the page; or picked in the file picker
    // the element's click opens, as a button in front of a hidden file input does.
    async upload({ target: uploadTarget, files }) {
      if (!uploadTarget.handle) throw new AdapterError("invalid_params", "upload takes the handle of a file input, a button that opens the file picker or a drop zone, not a point");
      const payloads = files.map(({ name, content_base64: content, mime_type: mimeType }) => {
        if (!FILE_NAME.test(name ?? "")) throw new AdapterError("invalid_params", `${name} is not a file name: 1 to 128 letters, digits, ".", "_" or "-", starting with a letter or digit`);
        const buffer = Buffer.from(content ?? "", "base64");
        if (buffer.length > MAX_FILE_BYTES) throw new AdapterError("invalid_params", `${name} is ${buffer.length} bytes, more than the ${MAX_FILE_BYTES} a file may be`);
        return { name, mimeType: mimeType ?? "application/octet-stream", buffer };
      });
      const node = await element(uploadTarget.handle);
      const kind = await answered(
        node.evaluate((dom, clicked) => {
          if (dom instanceof HTMLInputElement && dom.type === "file") return "file_input";
          return dom.closest(clicked) ? "clicked" : "other";
        }, CLICKED_FOR_FILES),
      );
      if (kind === "file_input") await acting(node.setInputFiles(payloads));
      else if (kind === "clicked" || !(await dropFiles(node, payloads))) await pickFiles(node, uploadTarget.handle, payloads);
      return { uploaded: payloads.map(({ name, buffer }) => ({ name, size: buffer.length })) };
    },

    // Options of a select, each by its value or its label; answers the values selected.
    async select({ target: selectTarget, values }) {
      if (!selectTarget.handle) throw new AdapterError("invalid_params", "select takes the handle of a select, not a point");
      const node = await element(selectTarget.handle);
      const chosen = await answered(
        node.evaluate((select, wanted) => {
          if (!(select instanceof HTMLSelectElement)) return { refused: "it is not a select" };
          const options = Array.from(select.options);
          const missing = wanted.filter((each) => !options.some((option) => option.value === each || option.label === each));
          if (missing.length > 0) return { refused: `it has no option ${missing.join(", ")}` };
          return { values: wanted.map((each) => (options.find((option) => option.value === each) ?? options.find((option) => option.label === each)).value) };
        }, values),
      );
      if (chosen.refused) throw new AdapterError("not_found", `${selectTarget.handle} cannot be chosen from: ${chosen.refused}`);
      await acting(withinReach(node, selectTarget.handle, { undone: "chosen" }, (bound) => node.selectOption(chosen.values, bound)));
      return { selected: chosen.values };
    },

    // The dialog a tab opened: read, or accepted (with a prompt's text) or dismissed.
    async dialog({ accept, prompt_text: promptText }) {
      if (!page) throw new AdapterError("app_crashed", "the app is not started: call start first");
      if (!openDialog) throw new AdapterError("not_found", "no dialog is open");
      const dialog = openDialog;
      const described = { type: dialog.type(), message: dialog.message() };
      if (dialog.type() === "prompt") described.default_value = dialog.defaultValue();
      if (accept === undefined) return described;
      // Cleared before the answer: the answer may open the next dialog (a confirm, then an alert)
      // before it resolves, and that one must stay open; a page gone mid-answer leaves none.
      openDialog = null;
      dialogOpened = signal();
      const next = dialogOpened.promise;
      if (accept) await dialog.accept(promptText);
      else await dialog.dismiss();
      // The answer resolves as the page takes it, before the page's script goes on: a dialog that
      // script opens next (a confirm's alert) comes after. A round trip through the page waits for
      // the script to finish, or ends as that dialog opens, so the next call finds it open.
      await Promise.race([answered(page.evaluate(() => true)).catch(() => {}), next]);
      return { ...described, handled: accept ? "accepted" : "dismissed" };
    },

    // The browser's tabs: listed, or one selected, opened on a URL or closed. The tab acted on is
    // the current one; a change of tab is a new view.
    async tabs({ action = "list", index, url }) {
      running();
      const tabs = await openTabs();
      const at = (wanted) => {
        if (wanted === undefined || wanted >= tabs.length) throw new AdapterError("not_found", `there is no tab ${wanted}: the browser has ${tabs.length}`);
        return tabs[wanted];
      };
      if (action === "select") {
        const chosen = at(index);
        await chosen.bringToFront();
        await makeCurrent(chosen);
        await chosen.waitForLoadState().catch(() => {});
      } else if (action === "new") {
        if (!url) throw new AdapterError("invalid_params", "a new tab takes the url it opens");
        await makeCurrent(await context.newPage());
        await go(url);
      } else if (action === "close") {
        const closing = index === undefined ? page : at(index);
        if (tabs.length === 1) throw new AdapterError("invalid_params", "the last tab is the app: stop it with ui_stop_app");
        await closing.close();
        if (closing === page) await makeCurrent(context.pages().at(-1));
      }
      const listed = [];
      for (const [position, tab] of context.pages().entries()) {
        listed.push({ index: position, url: tab.url(), title: await answered(tab.title()), current: tab === page });
      }
      return { tabs: listed };
    },

    // window is the page as its visitor sees it, the viewport; there is no screen around it
    // (capabilities.json). crop is cut to the page, so the frame is what the picture shows.
    async look({ target: pictured, within, depth, crop, preview, least_pixel_density: leastDensity = 0 }) {
      await imagesDrawn();
      const frame = within ? await (await element(within)).ownerFrame() : page.mainFrame();
      const tree = await treeOf(frame, await placeOf(frame, placeOn), { within, depth });
      if (!tree) throw new AdapterError("stale", `${within} is no longer in the view; find the element again`);
      const taken = pictured === "crop" ? await shotOf(crop) : { frame: { x: 0, y: 0, ...viewport }, shot: {} };
      const { frame: pictureFrame, shot } = taken;
      const density = await answered(page.evaluate(() => window.devicePixelRatio));
      if (pictured === "crop" && leastDensity > density) return { ...(await magnifiedPicture(taken, leastDensity)), frame: pictureFrame, pixel_density: leastDensity, tree };
      const inPictures = (length) => Math.max(1, Math.round(length * density));
      const size = { width: inPictures(pictureFrame.width), height: inPictures(pictureFrame.height) };
      const answer = { picture: await picture("look", shot), frame: pictureFrame, pixel_density: density, picture_size: size, tree };
      // The same shot at one pixel a CSS px, when one is asked for and the picture is too large to be shown as it is.
      if (preview && density > 1 && Math.max(size.width, size.height) > SHOWN_WHOLE_SIDE) answer.preview = await picture("look-preview", { ...shot, scale: "css" }, page, 1);
      return answer;
    },

    async find({ role, name, test_id: testId, text, whole_text_only: isWholeTextOnly, within }) {
      const wanted = { role, name, test_id: testId, text, whole_text_only: isWholeTextOnly };
      // The window's own page alone is the window.
      const scopes = (await scopesOf(within)).filter(({ place }) => role !== "window" || !place);
      const query = (fields, options) => describeElements(scopes, (scope) => locatorOf(scope, fields, { testIdAttribute: attribute, ...options }));
      let found = await query(wanted);
      // A text no element has is a name's, whole, else a part of it: a row, a field and a dialog have a name and no text.
      if (found.matched === 0 && text?.trim() && name === undefined && !isWholeTextOnly) {
        const byName = { role, name: text, test_id: testId };
        found = await query(byName);
        if (found.matched === 0) found = await query(byName, { partOfName: true });
      }
      // The window's name is the page's title, which no query reads.
      const { elements, matched } = role === "window" && name !== undefined && found.elements[0]?.name !== name ? { elements: [], matched: 0 } : found;
      if (elements.length === 0) throw new AdapterError("not_found", `nothing matches ${JSON.stringify(Object.fromEntries(Object.entries(wanted).filter(([, value]) => value !== undefined)))}`);
      return findResult(elements, matched);
    },

    async read({ handle }) {
      return { element: await describe(await element(handle)) };
    },

    async click({ target: clickTarget, button = "left", count = 1 }) {
      if (clickTarget.handle) {
        const node = await element(clickTarget.handle);
        if (button === "left") {
          const taker = await takerOf(node, clickTarget.handle, "click", { undone: "clicked", enabled: true });
          return actingOnPage(() => taker.node.click({ ...taker.at, clickCount: count }));
        }
        await checkTakesClick(node, clickTarget.handle, button);
        return actingOnPage(() => node.click({ button, clickCount: count }));
      }
      const { mouse } = running();
      checkInWindow(clickTarget);
      return actingOnPage(() => mouse.click(clickTarget.point.x, clickTarget.point.y, { button, clickCount: count }));
    },

    async type({ target: typeTarget, text, replace = false }) {
      const keyboard = running().keyboard;
      const node = typeTarget?.handle ? await element(typeTarget.handle) : null;
      if (typeTarget) checkInWindow(typeTarget);
      return actingOnPage(async () => {
        if (node) {
          if (replace) await withinReach(node, typeTarget.handle, { undone: "typed", edits: true }, (bound) => node.fill("", bound));
          else {
            await checkTakesKeys(node, typeTarget.handle);
            await focusForKeys(node, typeTarget.handle);
          }
        } else {
          if (typeTarget?.point) await page.mouse.click(typeTarget.point.x, typeTarget.point.y);
          if (replace) await keyboard.press("ControlOrMeta+A");
        }
        await keyboard.type(text);
      });
    },

    async key({ key, modifiers = [] }) {
      const { keyboard } = running();
      const answer = await actingOnPage(() => pressKey(keyboard, key, modifiers));
      if (openDialog !== null || answer.page) return answer;
      const focused = await focusedElement();
      return focused === undefined ? answer : { ...answer, focused };
    },

    // A wheel at the target, answering how far the scroll area under it moved once it stopped:
    // the browser scrolls after the wheel event, and may animate it. Or the area at the target to its
    // edge (`to`). With no target it is the page that scrolls, by its own scroll and not a wheel, which would
    // scroll whatever area the pointer is over.
    async scroll({ target: scrollTarget, by: { x = 0, y = 0 } = {}, to, reveal }, { signal } = {}) {
      if (reveal) {
        await bringIntoView(await element(reveal), reveal, "scrolled");
        return {};
      }
      if (to) return scrollToEdge(scrollTarget, to, signal);
      if (!scrollTarget) return { moved: await answered((await windowScrollArea(y === 0)).evaluate(inPageScrollBy, { x, y })) };
      checkInWindow(scrollTarget);
      const point = await center(scrollTarget);
      const scrolled = await scrolledFrameAt(point);
      const before = await scrollOffsetAt(scrolled);
      await page.mouse.move(point.x, point.y);
      await page.mouse.wheel(x, y);
      const after = await stoppedScrollOffsetAt(scrolled);
      return { moved: { x: after.x - before.x, y: after.y - before.y } };
    },

    async drag({ from, to, hold_ms: holdMs = 0, steps = 10 }) {
      const { mouse } = running();
      // A drag may end outside the window, never start there.
      checkInWindow(from);
      // Both before anything is pressed, and the one dragged last, so that it is in the window when it is.
      const destination = await elementUnderMouse(to, "dragged");
      await elementUnderMouse(from, "dragged");
      const start = await center(from);
      await mouse.move(start.x, start.y);
      await mouse.down();
      try {
        await pause(holdMs);
        // One too far from the other to be in the window with it is brought there with the button held.
        if (destination) await bringIntoView(destination, to.handle, "dropped");
        const end = await center(to);
        await mouse.move(end.x, end.y, { steps });
      } finally {
        await mouse.up();
      }
      // Playwright dispatches the mouse's events into the browser, not through the OS.
      return { via: "synthetic", moves: steps };
    },

    async hover({ target: hoverTarget, hold_ms: holdMs = 0 }) {
      const { mouse } = running();
      checkInWindow(hoverTarget);
      if (hoverTarget.handle) {
        const taker = await takerOf(await element(hoverTarget.handle), hoverTarget.handle, "hover", { undone: "hovered", enabled: false });
        await taker.node.hover(taker.at);
      } else await mouse.move(hoverTarget.point.x, hoverTarget.point.y);
      await pause(holdMs);
      return {};
    },

    // The menu the page draws itself on a right click; the browser's own menu is not in the page.
    // The menu's items as soon as the page shows them, within MENU_WAIT_MS of the click.
    async context_menu({ target: menuTarget }) {
      const { mouse } = running();
      if (menuTarget.handle) {
        const node = await element(menuTarget.handle);
        await checkTakesClick(node, menuTarget.handle, "right");
        await node.click({ button: "right" });
      } else {
        checkInWindow(menuTarget);
        await mouse.click(menuTarget.point.x, menuTarget.point.y, { button: "right" });
      }
      const until = Date.now() + MENU_WAIT_MS;
      const shown = async () => (await describeElements(await scopesOf(), (scope) => locatorOf(scope, { role: "menuitem" }, { testIdAttribute: attribute }), null)).elements.filter((item) => item.states.includes("visible"));
      let items = await shown();
      while (items.length === 0 && Date.now() < until) items = await shown();
      if (items.length === 0) throw new AdapterError("not_found", `the right click opened no menu within ${MENU_WAIT_MS} ms: the page draws no context menu for this element`);
      return { items };
    },

    async resize({ width, height }) {
      running();
      await setWindowSize({ width, height });
      return { width, height };
    },

    // The colour scheme, or, for an app that keeps its own appearance, what its page stores (local_storage);
    // and with reduced_motion the prefers-reduced-motion media feature.
    async appearance({ mode, reduced_motion: reducedMotion, local_storage: entries }) {
      const was = media.colorScheme ?? UNSET_COLOUR_SCHEME;
      const asked = entries ? { ...media } : { ...media, colorScheme: mode };
      if (reducedMotion !== undefined) asked.reducedMotion = reducedMotion ? "reduce" : "no-preference";
      await running().emulateMedia(asked);
      media = asked;
      return entries ? { mode, ...(await storeAndReload(entries)) } : { mode, was };
    },

    // The requests no earlier call returned, narrowed by method (any case) and path (the URL's path,
    // whole); the ones left out are kept for a later call. At most the last MAX_REQUESTS that
    // match, `dropped` counting the older ones left out. A page has one root.
    async requests({ method, path, root = 1 } = {}) {
      running();
      if (root !== 1) throw new AdapterError("invalid_params", `the page has one root, 1; there is no root ${root}`);
      const matches = (request) => (method === undefined || request.method.toUpperCase() === method.toUpperCase()) && (path === undefined || pathOf(request.url) === path);
      const selected = requests.filter(matches);
      requests = requests.filter((request) => !matches(request));
      const dropped = Math.max(selected.length - MAX_REQUESTS, 0);
      return { requests: selected.slice(dropped), dropped, root: 1 };
    },

    async catalog_list() {
      running();
      return { entries: await listEntriesWithSources(target.catalog, target.base_url, fetchPage, log) };
    },

    async catalog_draw({ width, entries }, { signal } = {}) {
      running();
      return { drawn: await drawEntries(entries, width, signal) };
    },

    async logs() {
      running();
      await waitForPrintedLines();
      return { entries: [...logs] };
    },

    async close() {
      await closeBrowser();
    },
  };
}
