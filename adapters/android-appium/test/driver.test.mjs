import assert from "node:assert/strict";
import { mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver, pngSize } from "../lib/driver.mjs";
import { apksOf, endApp, installApks, packageOfLine, pushDownload, startedEarly } from "../lib/host.mjs";
import { FIND_LIMIT } from "../lib/protocol.mjs";
import { NATIVE_ATTRIBUTES, flatten, frameOf, parseSource, xpathOf } from "../lib/source_model.mjs";
import { SOURCE } from "./source_model.test.mjs";
import { evaluateXPath } from "./xpath.mjs";

const ELEMENT_KEY = "element-6066-11e4-a52e-4f735466cecf";
const LAYOUT = "/hierarchy[1]/android.widget.FrameLayout[1]/android.widget.LinearLayout[1]";
const SAVE = `${LAYOUT}/android.widget.Button[1]`;
const ITEMS = `${LAYOUT}/android.widget.ScrollView[1]`;
const target = { app_package: "com.tonypine.symphony.qafixture", app_activity: ".HomeActivity" };

function png(width, height) {
  const bytes = Buffer.alloc(24);
  bytes.write("\x89PNG\r\n\x1a\n", 0, "latin1");
  bytes.write("IHDR", 12, "ascii");
  bytes.writeUInt32BE(width, 16);
  bytes.writeUInt32BE(height, 20);
  return bytes;
}

// The node an element id stands for, as UiAutomator2 resolves a cached element (its node, wherever
// its window now is in the list): gone, it is stale.
function elementNode(world, elementId) {
  const key = world.keys.get(elementId);
  const node = flatten(parseSource(world.source)).find((each) => (key ? each.key === key : each.path === elementId.replace(/^id:/, "")));
  if (!node) throw Object.assign(new Error(`The element '${elementId}' does not exist in DOM anymore`), { name: "stale element reference" });
  return node;
}

// The elements an XPath matches, as UiAutomator2 answers a find: with the attributes and rect the
// session's elementResponseAttributes names, unless world.compact.
function findByXPathAll(world, xpath, from = null) {
  world.finds.push([xpath, from?.path ?? null]);
  const root = parseSource(world.source);
  const start = from ? flatten(root).find((node) => node.path === from.path) : root;
  const fields = world.compact ? [] : world.sessions.at(-1).capabilities["appium:settings[elementResponseAttributes]"].split(",");
  return evaluateXPath(xpath, root, start).map((node) => {
    world.keys.set(`id:${node.path}`, node.key);
    // org.json drops a key put with null, as the UiAutomator2 server builds its answer.
    const carried = fields.map((field) => [field, field === "rect" ? frameOf(node) : attributeOf(node, field.slice("attribute/".length))]).filter(([, value]) => value !== null);
    return { [ELEMENT_KEY]: `id:${node.path}`, ...Object.fromEntries(carried) };
  });
}

function attributeOf(node, name) {
  return name === "class" ? node.type : (node.attributes[name] ?? null);
}

// An XPath found as UiAutomator2 finds it: the path, narrowed by one attribute. world.rebuilt marks
// the ids of elements the app built again.
function findByXPath(world, xpath) {
  const [, path, attribute, quoted] = /^(.*?)(?:\[@([\w-]+)=("[^"]*"|'[^']*')\])?$/.exec(xpath);
  const node = flatten(parseSource(world.source)).find((each) => each.path === path);
  return node && (attribute === undefined || node.attributes[attribute] === quoted.slice(1, -1)) ? { [ELEMENT_KEY]: `id:${node.path}${world.rebuilt}` } : { error: "no such element" };
}

// A WebdriverIO session stand-in, recording the UiAutomator2 methods the driver calls.
function fakeSession(world) {
  const record = (name) => async (...args) => {
    world.called.push([name, ...args]);
    if (world.hang) return new Promise(() => {});
    return null;
  };
  return {
    getPageSource: async () => (world.sourceReads++, world.hang ? new Promise(() => {}) : (world.sources?.shift() ?? world.source)),
    execute: async (method, args) => {
      world.executed.push([method, args]);
      if (world.hang) return new Promise(() => {});
      return world.answers[method]?.(args) ?? null;
    },
    findElement: async (using, value) => {
      if (using === "xpath") return findByXPath(world, value);
      world.finds.push([value, null]);
      return world.answers.scrollIntoView?.(value) ?? { error: "no such element" };
    },
    findElements: async (using, value) => (world.hang ? new Promise(() => {}) : using === "xpath" ? findByXPathAll(world, value) : []),
    // An XPath from an element reaches above it only while limitXPathContextScope is false: by
    // default UiAutomator2 evaluates it over the element's own subtree.
    findElementsFromElement: async (elementId, using, value) => {
      if (using !== "xpath") return [];
      world.wholeHierarchyFinds += world.settings.limitXPathContextScope === false ? 1 : 0;
      if (world.findsFromElementFail) throw new Error("the UiAutomator2 server is gone");
      return world.settings.limitXPathContextScope === false || !value.startsWith("ancestor::") ? findByXPathAll(world, value, elementNode(world, elementId)) : [];
    },
    // `settingsFail` names the setting's values whose change the device applies and then fails to
    // answer, as a call that times out after the device acted.
    updateSettings: async (settings) => {
      world.settingsChanged.push(settings);
      if (!world.settingsIgnored) Object.assign(world.settings, settings);
      if (world.settingsFail.includes(settings.limitXPathContextScope)) throw new Error(`no answer to limitXPathContextScope: ${settings.limitXPathContextScope}`);
    },
    getElementAttribute: async (elementId, name) => {
      world.elementReads += 1;
      return attributeOf(elementNode(world, elementId), name);
    },
    getElementRect: async (elementId) => {
      world.elementReads += 1;
      const frame = frameOf(elementNode(world, elementId));
      // UiObject2's visible bounds, where they differ from the page source's for a hidden element.
      return world.rectsDiffer ? { ...frame, x: frame.x + 1 } : frame;
    },
    takeScreenshot: async () => (world.picture ?? png(1080, 2400)).toString("base64"),
    elementClear: record("elementClear"),
    elementSendKeys: record("elementSendKeys"),
    performActions: record("performActions"),
    setOrientation: record("setOrientation"),
    deleteSession: async () => world.ended.push(true),
  };
}

async function fixture({ logsDirectory = null, revealWithinMs } = {}) {
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "android-appium-evidence-"));
  const world = { source: SOURCE, executed: [], called: [], finds: [], keys: new Map(), rebuilt: "", sourceReads: 0, elementReads: 0, compact: false, ended: [], sessions: [], shell: [], night: "no", stopped: [], uninstalled: [], preinstalled: [], installed: [], started: [], running: true, hang: false, serversStarted: 0, serversStopped: 0, answers: {}, downloads: [], removedDownloads: [], settings: {}, settingsChanged: [], settingsIgnored: false, settingsFail: [], findsFromElementFail: false, wholeHierarchyFinds: 0, deviceLogs: [] };
  const emulator = { serial: "emulator-5556", adbServerPort: 41234 };
  const host = {
    appPid: async () => (world.running ? 4242 : null),
    forceStop: async (_emulator, appPackage) => {
      if (world.forceStopFails) throw new Error("device offline");
      world.stopped.push(appPackage);
      if (!world.unstoppable) world.running = false;
    },
    endApp: (_emulator, appPackage, limits) =>
      endApp(_emulator, appPackage, { ...limits, adbTool: async (_device, args) => {
        if (args.includes("force-stop")) return host.forceStop(_device, appPackage);
        if (world.forceStopFails) throw new Error("device offline");
        return `${world.running ? `4242 ${appPackage}\n` : ""}asked\n`;
      } }),
    launcherActivity: async () => ".LauncherActivity",
    startActivity: async (_emulator, appPackage, appActivity) => {
      world.started.push(`${appPackage}/${appActivity}`);
      world.running = true;
    },
    deviceShell: async (_emulator, args) => {
      world.shell.push(args.join(" "));
      const [command, verb, , name, value] = args;
      if (command === "settings" && name === "symphony_night_mode_found") {
        if (verb === "put") world.nightFound = value;
        if (verb === "delete") world.nightFound = undefined;
        return `${world.nightFound ?? "null"}\n`;
      }
      if (!args.join(" ").startsWith("cmd uimode night")) return "";
      if (args[3] && !world.nightStays) world.night = args[3];
      return world.night === null ? "" : `Night mode: ${world.night}\n`;
    },
    screenDensity: async () => 2.5,
    apksOf,
    installApks: async (_emulator, appPackage, apks) => world.installed.push([appPackage, ...apks]),
    uninstallPackages: async (_emulator, packages) => world.uninstalled.push(...packages),
    installedPackages: async () => new Set(world.preinstalled.map((name) => `package:/data/app/${name}/base.apk=${name}`)),
    packageOfLine,
    pushDownload: async (_emulator, name, bytes) => {
      world.downloads.push([name, bytes.toString()]);
      return bytes.length;
    },
    removeDownloads: async (_emulator, names) => world.removedDownloads.push(...names),
    keepDeviceLog: async (_emulator, file) => world.deviceLogs.push(file),
  };
  const servers = startedEarly(async () => {
    world.serversStarted += 1;
    return { appiumPort: 4723, emulator, stop: () => (world.serversStopped += 1) };
  });
  const remote = async (options) => {
    world.sessions.push(options);
    world.running = true;
    return fakeSession(world);
  };
  const driver = createDriver({ servers, remote, evidenceDirectory, host, logsDirectory, actionTimeoutMs: 200, revealWithinMs, appEndMs: 50 });
  return { driver, world, evidenceDirectory };
}

test("start opens a UiAutomator2 session on the sandbox's emulator, launching the app by package and activity", async () => {
  const { driver, world } = await fixture();

  assert.deepEqual(await driver.start({ target }), { state: "running", appearance: "light" });
  assert.deepEqual(await driver.start({ target }), { state: "running", appearance: "light" });

  assert.equal(world.serversStarted, 1, "the servers start once, for the adapter's life");
  const { capabilities, hostname, port } = world.sessions[0];
  assert.deepEqual([hostname, port], ["127.0.0.1", 4723]);
  assert.equal(capabilities["appium:automationName"], "UiAutomator2");
  assert.equal(capabilities["appium:udid"], "emulator-5556");
  assert.equal(capabilities["appium:adbPort"], 41234);
  assert.equal(capabilities["appium:appPackage"], target.app_package);
  assert.equal(capabilities["appium:appActivity"], ".HomeActivity");
  assert.equal(capabilities["appium:settings[allowInvisibleElements]"], true, "an item scrolled out of view is still found");
  assert.equal(capabilities["appium:settings[limitXPathContextScope]"], undefined, "a find from an element stays within it");
  assert.equal(capabilities["appium:settings[enableMultiWindows]"], true, "a menu over the app does not hide its view");
  assert.deepEqual(world.stopped, [target.app_package], "the second start ended the first app");
  assert.deepEqual(world.shell.slice(0, 3), ["settings put system user_rotation 0", "settings put system font_scale 1.0", "cmd uimode night"]);
});

test("start passes the launch arguments on the start intent, quoting one a shell would split", async () => {
  const { driver, world } = await fixture();

  await driver.start({ target: { ...target, launch_arguments: ["--es", "screen", "new survey", "--ez", "seeded", "it's"] } });
  await driver.start({ target });

  assert.equal(world.sessions[0].capabilities["appium:optionalIntentArguments"], "--es screen 'new survey' --ez seeded 'it'\\''s'");
  assert.equal(world.sessions[1].capabilities["appium:optionalIntentArguments"], undefined, "a start without launch arguments sets none");
});

test("a target without a package is invalid", async () => {
  const { driver, world } = await fixture();
  await assert.rejects(driver.start({ target: { bundle_id: "x" } }), (error) => error.code === "invalid_params");
  assert.deepEqual(world.sessions, []);
});

test("an element found is clicked by its id; after a view change its handle is stale", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });

  const [save] = (await driver.find({ test_id: "save" })).elements;
  assert.deepEqual([save.role, save.name, save.test_id], ["button", "Save", "save"]);
  assert.equal((await driver.find({ role: "button", name: "Save" })).elements[0].name, "Save");
  assert.equal((await driver.read({ handle: save.handle })).element.text, "Save");
  await driver.click({ target: { handle: save.handle } });
  assert.deepEqual(world.executed.at(-1), ["mobile: clickGesture", { elementId: `id:${SAVE}` }]);
  await driver.click({ target: { point: { x: 5, y: 6 } }, count: 2 });
  assert.deepEqual(world.executed.at(-1), ["mobile: doubleClickGesture", { x: 5, y: 6 }]);
  await driver.click({ target: { handle: save.handle }, button: "right" });
  assert.deepEqual(world.executed.at(-1), ["mobile: longClickGesture", { elementId: `id:${SAVE}` }]);

  await driver.open({ location: "qa-fixture://other" });
  assert.deepEqual(world.executed.at(-1), ["mobile: deepLink", { url: "qa-fixture://other", package: target.app_package, waitForLaunch: true }]);
  await assert.rejects(driver.click({ target: { handle: save.handle } }), (error) => error.code === "stale");
  const otherView = (await driver.find({ test_id: "save" })).elements[0].handle;
  assert.deepEqual(await driver.open({ back: true }), {});
  assert.deepEqual(world.executed.at(-1), ["mobile: pressKey", { keycode: 4, metastate: 0 }]);
  await assert.rejects(driver.click({ target: { handle: otherView } }), (error) => error.code === "stale");
  await assert.rejects(driver.read({ handle: "nonsense" }), (error) => error.code === "not_found");
  await assert.rejects(driver.find({ test_id: "missing" }), (error) => error.code === "not_found");
});

// On the CI emulator a source read right after the deep link held the home activity still opening:
// no app window yet (find Save: not_found), or its window at the bounds it animates in from (Hang's
// handle then named bounds the window left: "no longer in the view").
test("a view change waits until the app's windows stop changing, so what is found there stays", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const opening = world.source.replace('package="com.tonypine.symphony.qafixture" resource-id="" bounds="[0,0][1080,2400]"', 'package="com.tonypine.symphony.qafixture" resource-id="" bounds="[0,1200][1080,3600]"');
  assert.notEqual(opening, world.source);
  const noApp = world.source.replaceAll('package="com.tonypine.symphony.qafixture"', 'package="com.android.launcher3"');
  world.sources = [noApp, opening, opening.replace("[0,1200][1080,3600]", "[0,600][1080,3000]"), world.source, world.source];

  await driver.open({ location: "qa-fixture://home" });

  assert.deepEqual(world.sources, [], "open read the source until two reads agreed");
  const [save] = (await driver.find({ test_id: "save" })).elements;
  await driver.click({ target: { handle: save.handle } });
  assert.deepEqual(world.executed.at(-1), ["mobile: clickGesture", { elementId: `id:${SAVE}` }]);
});

test("an element the app builds again is acted on as it is now once a look shows it again", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const saveOf = (element) => (element.test_id === "save" ? element : (element.children ?? []).map(saveOf).find(Boolean));
  const save = saveOf((await driver.look({ target: "screen" })).tree);
  await driver.click({ target: { handle: save.handle } });

  world.rebuilt = "#1";
  const again = saveOf((await driver.look({ target: "screen" })).tree);
  await driver.click({ target: { handle: again.handle } });
  assert.deepEqual(world.executed.at(-1), ["mobile: clickGesture", { elementId: `id:${SAVE}#1` }]);
});

test("a find is one UiAutomator2 XPath, from the root or from the element within, and reads no page source", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  world.finds = [];
  const readsBefore = world.sourceReads;

  const [items] = (await driver.find({ test_id: "items" })).elements;
  const [first] = (await driver.find({ name: "Item 1", within: items.handle })).elements;
  assert.deepEqual([first.role, first.name, first.text], ["text", "Item 1", "Item 1"]);
  assert.deepEqual(world.finds, [
    [xpathOf({ test_id: "items" }, target.app_package, { limit: FIND_LIMIT + 1 }), null],
    [xpathOf({ name: "Item 1" }, target.app_package, { within: true, limit: FIND_LIMIT + 1 }), ITEMS],
  ]);
  await assert.rejects(driver.find({ name: "Save", within: items.handle }), (error) => error.code === "not_found");
  await assert.rejects(driver.find({ role: "heading" }), (error) => error.code === "not_found");
  assert.equal(world.sourceReads, readsBefore, "a find reads no page source");
  assert.equal(world.elementReads, 0, "a find's answer carries the elements' attributes");
});

test("a find describes the first FIND_LIMIT elements it matched and says more matched; without carried attributes it reads them", async () => {
  const { driver, world } = await fixture();
  const lines = Array.from({ length: 40 }, (_, index) => `<android.widget.TextView index="${index + 1}" class="android.widget.TextView" text="Line ${index + 1}" resource-id="" bounds="[42,400][1038,526]" displayed="true" enabled="true"/>`);
  world.source = SOURCE.replace("</android.widget.LinearLayout>\n      </android.widget.ScrollView>", `${lines.join("\n")}</android.widget.LinearLayout>\n      </android.widget.ScrollView>`);
  await driver.start({ target });
  const [items] = (await driver.find({ test_id: "items" })).elements;

  const found = await driver.find({ role: "text", within: items.handle });
  assert.deepEqual([found.elements.length, found.more, found.elements[2].text], [FIND_LIMIT, true, "Line 1"]);
  assert.equal(world.elementReads, 0);

  world.compact = true;
  const read = await driver.find({ role: "text", within: items.handle });
  assert.deepEqual(read.elements.map((each) => each.text), found.elements.map((each) => each.text));
  assert.equal(world.elementReads, FIND_LIMIT * (NATIVE_ATTRIBUTES.length + 1));
  assert.equal((await driver.find({ test_id: "items" })).more, undefined);
});

test("a find by text answers the whole text first, then the shorter before the longer, within the limit", async () => {
  const { driver, world } = await fixture();
  const view = (text) => `<android.widget.TextView class="android.widget.TextView" text="${text}" resource-id="" bounds="[42,400][1038,526]" displayed="true" enabled="true"/>`;
  const show = (texts) => (world.source = SOURCE.replace("</android.widget.LinearLayout>\n      </android.widget.ScrollView>", `${texts.map(view).join("\n")}</android.widget.LinearLayout>\n      </android.widget.ScrollView>`));
  show(["All the runs of a ticket", "Past runs", "runs", "Runs"]);
  await driver.start({ target });
  world.finds = [];

  const found = await driver.find({ text: "Runs" });
  assert.deepEqual([found.elements.map((each) => each.text), found.more], [["Runs", "runs", "Past runs", "All the runs of a ticket"], undefined]);
  assert.equal(world.finds.length, 2, "the whole ones, then those that contain it");
  assert.deepEqual((await driver.find({ text: "Runs", whole_text_only: true })).elements.map((each) => each.text), ["Runs"]);
  await assert.rejects(driver.find({ text: "past", whole_text_only: true }), (error) => error.code === "not_found");
  assert.equal(world.finds.length, 4, "a whole text is one query");
  await assert.rejects(driver.find({ text: " " }), (error) => error.code === "not_found", "a blank text is in no element");

  show([...Array.from({ length: 30 }, (_none, index) => `Line ${index}`), "Line"]);
  const broad = await driver.find({ text: "Line" });
  assert.deepEqual([broad.elements.length, broad.more, broad.elements[0].text], [FIND_LIMIT, true, "Line"]);
  show(Array.from({ length: 30 }, () => "Line"));
  assert.deepEqual([(await driver.find({ text: "Line" })).elements.length, (await driver.find({ text: "Line" })).more], [FIND_LIMIT, true]);
});

test("a text no element has is looked for in the names, the whole one before a part, and never beside a name or as a whole text", async () => {
  const { driver, world } = await fixture();
  const view = (description) => `<android.widget.Switch class="android.widget.Switch" text="" content-desc="${description}" resource-id="" bounds="[42,400][1038,526]" displayed="true" enabled="true"/>`;
  const show = (descriptions) => (world.source = SOURCE.replace("</android.widget.LinearLayout>\n      </android.widget.ScrollView>", `${descriptions.map(view).join("\n")}</android.widget.LinearLayout>\n      </android.widget.ScrollView>`));
  show(["Dark mode at night", "Dark mode"]);
  await driver.start({ target });
  const found = async (fields) => (await driver.find({ role: "switch", ...fields })).elements.map((each) => each.name);

  assert.deepEqual(await found({ text: "Dark mode" }), ["Dark mode"]);
  assert.deepEqual(await found({ text: "dark" }), ["Dark mode at night", "Dark mode"]);
  assert.deepEqual((await driver.find({ text: "at night" })).elements.map((each) => each.name), ["Dark mode at night"]);
  for (const fields of [{ text: "light" }, { text: "Dark mode", whole_text_only: true }, { text: "dark", name: "Dark mode" }]) await assert.rejects(found(fields), (error) => error.code === "not_found");
});

test("an element UiAutomator2 no longer finds is stale, as it reports it, and so is a look's handle its XPath no longer finds", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  const look = await driver.look({ target: "screen" });
  const status = look.tree.children[0].children[0].children[2];
  assert.equal(status.test_id, "status");
  world.source = world.source.replace(/<android\.widget\.Button [^>]*\/>/, "").replace(":id/status", ":id/state");
  await assert.rejects(driver.read({ handle: save.handle }), (error) => error.code === "stale");
  await assert.rejects(driver.read({ handle: status.handle }), (error) => error.code === "stale");
});

test("look writes the screenshot under the evidence directory, with the tree, whole or within an element", async () => {
  const { driver, evidenceDirectory } = await fixture();
  await driver.start({ target });
  const look = await driver.look({ target: "screen" });
  assert.deepEqual([look.picture_size, look.pixel_density], [{ width: 1080, height: 2400 }, 2.5]);
  assert.deepEqual(look.frame, { x: 0, y: 0, width: 1080, height: 2400 });
  assert.deepEqual(pngSize(await readFile(join(evidenceDirectory, look.picture))), { width: 1080, height: 2400 });
  assert.equal(look.tree.role, "window");
  const [items] = (await driver.find({ test_id: "items" })).elements;
  const within = await driver.look({ target: "screen", within: items.handle, depth: 1 });
  assert.deepEqual([within.tree.role, within.tree.children], ["list", undefined]);
  assert.throws(() => pngSize(Buffer.from("nope")), (error) => error.code === "adapter_fault");
});

test("look within a found element finds its node by its place among the elements alike it, not by its frame", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
  world.rectsDiffer = true;
  world.finds = [];
  const within = await driver.look({ target: "screen", within: last.handle });
  assert.equal(within.tree.name, "Item 30 & more");
  assert.deepEqual(world.finds, [['//*[@package="com.tonypine.symphony.qafixture" and @class="android.widget.TextView" and @text="Item 30 & more"]', null]]);
});

test("typing replaces a field's text through the element, or types keys into the focused one", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [name] = (await driver.find({ test_id: "name" })).elements;
  assert.deepEqual([name.role, name.name, name.value], ["textbox", "Name", ""], "an empty field's hint is not its value");

  await driver.type({ target: { handle: name.handle }, text: "Ada", replace: true });
  assert.deepEqual(world.called.slice(-2), [["elementClear", `id:${LAYOUT}/android.widget.EditText[1]`], ["elementSendKeys", `id:${LAYOUT}/android.widget.EditText[1]`, "Ada"]]);

  await driver.type({ text: "Hi", replace: true });
  assert.deepEqual(world.executed.slice(-2), [["mobile: pressKey", { keycode: 29, metastate: 0x1000 }], ["mobile: pressKey", { keycode: 67, metastate: 0 }]]);
  assert.deepEqual(world.called.at(-1)[1][0].actions.map((action) => `${action.type}:${action.value}`), ["keyDown:H", "keyUp:H", "keyDown:i", "keyUp:i"]);

  await driver.key({ key: "Tab" });
  assert.deepEqual(world.executed.at(-1), ["mobile: pressKey", { keycode: 61, metastate: 0 }]);

  await driver.key({ key: "é" });
  assert.deepEqual(world.called.at(-1)[1][0].actions.map((action) => `${action.type}:${action.value}`), ["keyDown:é", "keyUp:é"], "a character no key types is entered as text");
});

// The fixture's Item 30 as a row below the list's view: its bounds clipped at the list's bottom edge,
// as UiAutomator2 reports a row scrolled out of view.
const HIDDEN_BELOW = 'bounds="[42,3893][1038,1030]" displayed="false"';

// A scroll gesture that shows Item 30 at its `shownAt`-th call; each answers whether the area can
// scroll more (`more`).
function scrollShowing(world, { shownAt = Infinity, more = true } = {}) {
  let gestures = 0;
  world.answers["mobile: scrollGesture"] = () => {
    gestures += 1;
    if (gestures === shownAt) world.source = world.source.replace(HIDDEN_BELOW, 'bounds="[42,900][1038,1026]" displayed="true"');
    return more;
  };
}

const gesturesOf = (world) => world.executed.filter(([method]) => method === "mobile: scrollGesture");

test("scrolling swipes the area by the distance asked, and reveal scrolls until the element shows", async () => {
  const { driver, world } = await fixture();
  world.source = SOURCE.replace('bounds="[0,0][0,0]" displayed="false"', HIDDEN_BELOW);
  await driver.start({ target });
  const [items] = (await driver.find({ test_id: "items" })).elements;
  await driver.scroll({ target: { handle: items.handle }, by: { y: 200 } });
  assert.deepEqual(world.executed.at(-1), ["mobile: scrollGesture", { elementId: `id:${ITEMS}`, direction: "down", percent: 200 / 630, speed: 1000 }]);
  await driver.scroll({ target: { point: { x: 500, y: 500 } }, by: { x: -1000 } });
  assert.deepEqual(world.executed.at(-1), ["mobile: scrollGesture", { top: 450, height: 100, left: 500, width: 580, percent: 1, direction: "left", speed: 1000 }], "the finger goes right from the point, to the screen's edge");
  // A scroll down by more than the old 100 px strip: the finger goes up from the point by all of it.
  await driver.scroll({ target: { point: { x: 500, y: 900 } }, by: { y: 525 } });
  assert.deepEqual(world.executed.at(-1), ["mobile: scrollGesture", { left: 450, width: 100, top: 375, height: 525, percent: 1, direction: "down", speed: 1000 }]);
  await driver.scroll({ by: { y: 200 } });
  assert.deepEqual(world.executed.at(-1), ["mobile: scrollGesture", { left: 490, width: 100, top: 1000, height: 200, percent: 1, direction: "down", speed: 1000 }], "with no target, from the middle of the screen");

  const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
  assert.ok(!last.states.includes("visible"));
  world.finds = [];
  world.executed = [];
  const sourceReads = world.sourceReads;
  scrollShowing(world, { shownAt: 2 });
  await driver.scroll({ reveal: last.handle });
  assert.equal(world.sourceReads, sourceReads, "a reveal reads no page source");
  assert.deepEqual(world.finds, [['ancestor::*[@package="com.tonypine.symphony.qafixture" and @scrollable="true"]', `${ITEMS}/android.widget.LinearLayout[1]/android.widget.TextView[2]`]]);
  assert.deepEqual(world.settingsChanged, [{ limitXPathContextScope: false }, { limitXPathContextScope: true }], "only the reveal's own query reaches the whole hierarchy");
  assert.deepEqual(gesturesOf(world), [1, 2].map(() => ["mobile: scrollGesture", { elementId: `id:${ITEMS}`, direction: "down", percent: 0.75 }]), "the list scrolls toward the row until it shows");
  assert.ok((await driver.read({ handle: last.handle })).element.states.includes("visible"));
  world.executed = [];
  await driver.scroll({ reveal: last.handle });
  assert.deepEqual(gesturesOf(world), [], "an element that shows is not scrolled to");
});

test("a find within an element stays within it: it never asks for the whole hierarchy", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [items] = (await driver.find({ test_id: "items" })).elements;
  assert.equal((await driver.find({ name: "Item 1", within: items.handle })).elements.length, 1);
  assert.equal(world.wholeHierarchyFinds, 0);
  assert.deepEqual(world.settingsChanged, []);
});

test("a reveal scrolls up to a row above the view, and an area with no resource-id by its own element", async () => {
  const { driver, world } = await fixture();
  world.source = SOURCE.replace(`resource-id="${target.app_package}:id/items"`, 'resource-id=""').replace('bounds="[0,0][0,0]" displayed="false"', 'bounds="[42,400][1038,365]" displayed="false"');
  await driver.start({ target });
  const [first] = (await driver.find({ name: "Item 30 & more" })).elements;
  world.executed = [];
  world.answers["mobile: scrollGesture"] = () => ((world.source = world.source.replace('bounds="[42,400][1038,365]" displayed="false"', 'bounds="[42,410][1038,536]" displayed="true"')), true);
  await driver.scroll({ reveal: first.handle });
  assert.deepEqual(gesturesOf(world), [["mobile: scrollGesture", { elementId: `id:${ITEMS}`, direction: "up", percent: 0.75 }]]);
});

test("a reveal stops when the area can scroll no more, and the element still hidden is not_found", async () => {
  const { driver, world } = await fixture();
  world.source = SOURCE.replace('bounds="[0,0][0,0]" displayed="false"', HIDDEN_BELOW);
  await driver.start({ target });
  const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
  world.executed = [];
  scrollShowing(world, { more: false });
  await assert.rejects(driver.scroll({ reveal: last.handle }), (error) => error.code === "not_found" && /did not show/.test(error.message));
  assert.equal(gesturesOf(world).length, 1);
  assert.deepEqual(world.settings, { limitXPathContextScope: true }, "the setting is put back");
});

test("a reveal whose area reaches its end before the row shows waits for the row to show", async () => {
  const { driver, world } = await fixture();
  world.source = SOURCE.replace('bounds="[0,0][0,0]" displayed="false"', HIDDEN_BELOW);
  await driver.start({ target });
  const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
  world.executed = [];
  world.answers["mobile: scrollGesture"] = () => {
    setTimeout(() => (world.source = world.source.replace(HIDDEN_BELOW, 'bounds="[42,900][1038,1026]" displayed="true"')), 300);
    return false;
  };
  await driver.scroll({ reveal: last.handle });
  assert.equal(gesturesOf(world).length, 1, "one gesture reached the end; the row showed after it");
});

test("a row that shows by a sliver at the list's end is brought in whole", async () => {
  const { driver, world } = await fixture();
  world.source = SOURCE.replace('bounds="[0,0][0,0]" displayed="false"', HIDDEN_BELOW);
  await driver.start({ target });
  const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
  world.executed = [];
  const steps = [HIDDEN_BELOW, 'bounds="[42,1010][1038,1030]" displayed="true"', 'bounds="[42,904][1038,1030]" displayed="true"', 'bounds="[42,890][1038,1016]" displayed="true"'];
  world.answers["mobile: scrollGesture"] = () => {
    world.source = world.source.replace(steps[0], steps[1]);
    steps.shift();
    return true;
  };
  await driver.scroll({ reveal: last.handle });
  assert.deepEqual(gesturesOf(world).map(([, { direction, percent }]) => [direction, percent]), [["down", 0.75], ["down", 0.2], ["down", 0.2]]);
  assert.equal((await driver.read({ handle: last.handle })).element.frame.height, 126);
});

test("a reveal that never shows the element makes at most 20 gestures: not_found, not a wait", async () => {
  const { driver, world } = await fixture();
  world.source = SOURCE.replace('bounds="[0,0][0,0]" displayed="false"', HIDDEN_BELOW);
  await driver.start({ target });
  const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
  world.executed = [];
  scrollShowing(world);
  await assert.rejects(driver.scroll({ reveal: last.handle }), (error) => error.code === "not_found");
  assert.equal(gesturesOf(world).length, 20);
});

test("a reveal makes no gesture begun after its time is up: not_found, not a wait", async () => {
  const { driver, world } = await fixture({ revealWithinMs: 0 });
  world.source = SOURCE.replace('bounds="[0,0][0,0]" displayed="false"', HIDDEN_BELOW);
  await driver.start({ target });
  const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
  world.executed = [];
  scrollShowing(world);
  await assert.rejects(driver.scroll({ reveal: last.handle }), (error) => error.code === "not_found");
  assert.equal(gesturesOf(world).length, 1);
});

test("a hidden row within the list's bounds is scrolled toward from the list's middle", async () => {
  for (const [bounds, direction] of [
    ['bounds="[42,900][1038,1000]" displayed="false"', "down"],
    ['bounds="[42,420][1038,500]" displayed="false"', "up"],
  ]) {
    const { driver, world } = await fixture();
    world.source = SOURCE.replace('bounds="[0,0][0,0]" displayed="false"', bounds);
    await driver.start({ target });
    const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
    world.executed = [];
    world.answers["mobile: scrollGesture"] = () => ((world.source = world.source.replace(bounds, bounds.replace('"false"', '"true"'))), true);
    await driver.scroll({ reveal: last.handle });
    assert.deepEqual(gesturesOf(world), [["mobile: scrollGesture", { elementId: `id:${ITEMS}`, direction, percent: 0.75 }]]);
  }
});

test("a reveal whose query fails, or whose setting change gets no answer, still sets the setting back", async () => {
  for (const fail of [(world) => (world.settingsFail = [false]), (world) => (world.findsFromElementFail = true), (world) => ((world.findsFromElementFail = true), (world.settingsFail = [true]))]) {
    const { driver, world } = await fixture();
    world.source = SOURCE.replace('bounds="[0,0][0,0]" displayed="false"', HIDDEN_BELOW);
    await driver.start({ target });
    const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
    world.executed = [];
    fail(world);
    await assert.rejects(driver.scroll({ reveal: last.handle }), (error) => /no answer to limitXPathContextScope: false|the UiAutomator2 server is gone/.test(error.message));
    assert.deepEqual(world.settingsChanged.at(-1), { limitXPathContextScope: true }, "the setting is set back");
    assert.equal(world.settings.limitXPathContextScope, true);
    assert.deepEqual(gesturesOf(world), []);
  }
});

test("an element in no scroll area that does not show cannot be revealed", async () => {
  const { driver, world } = await fixture();
  world.source = SOURCE.replace('content-desc="" bounds="[42,42][300,168]" displayed="true"', 'content-desc="" bounds="[0,0][0,0]" displayed="false"');
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  await assert.rejects(driver.scroll({ reveal: save.handle }), (error) => error.code === "not_found" && /not in a scroll area/.test(error.message));
  assert.deepEqual(gesturesOf(world), []);
});

test("a reveal scrolls the element's own scroll area, found among its ancestors, and keeps the page source when it finds none", async () => {
  const { driver, world, evidenceDirectory } = await fixture();
  world.source = SOURCE.replace('bounds="[0,0][0,0]" displayed="false"', HIDDEN_BELOW);
  await driver.start({ target });
  // Another scroll area after the list holds a row alike Item 30: the list's own row is revealed by
  // scrolling the list.
  const other = `<android.widget.ScrollView index="5" class="android.widget.ScrollView" text="" resource-id="${target.app_package}:id/other" content-desc="" scrollable="true" bounds="[42,1030][1038,1200]" displayed="true" enabled="true"><android.widget.TextView index="0" class="android.widget.TextView" text="Item 30 &amp; more" resource-id="" bounds="[0,0][0,0]" displayed="false" enabled="true"/></android.widget.ScrollView>`;
  world.source = world.source.replace("      </android.widget.ScrollView>\n", `      </android.widget.ScrollView>\n${other}\n`);
  const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
  world.executed = [];
  scrollShowing(world, { shownAt: 1 });
  await driver.scroll({ reveal: last.handle });
  assert.deepEqual(gesturesOf(world).map(([, args]) => args.elementId), [`id:${ITEMS}`]);

  world.source = world.source.replace('bounds="[42,900][1038,1026]" displayed="true"', HIDDEN_BELOW);
  world.settingsIgnored = true;
  let detail = "";
  await assert.rejects(driver.scroll({ reveal: last.handle }), (error) => ((detail = error.message), error.code === "not_found" && /not in a scroll area/.test(error.message)));
  const [, kept] = /the page source: ([^)]+)\)/.exec(detail);
  assert.equal(await readFile(join(evidenceDirectory, kept), "utf8"), world.source);
});

test("an element outside any scroll area that does not show cannot be revealed", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  world.source = world.source.replace(/(resource-id="[^"]*:id\/save"[^>]*?)displayed="true"/, '$1displayed="false"');
  const [save] = (await driver.find({ test_id: "save" })).elements;
  await assert.rejects(driver.scroll({ reveal: save.handle }), (error) => error.code === "not_found");
});

test("drag moves a finger between two elements' centres in its steps, holding first when asked", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  const [status] = (await driver.find({ test_id: "status" })).elements;
  assert.deepEqual(await driver.drag({ from: { handle: save.handle }, to: { handle: status.handle } }), { via: "hid", moves: 10 });
  const [{ actions: plain }] = world.called.at(-1)[1];
  assert.deepEqual([plain[0].x, plain[0].y, plain.at(-2).x, plain.at(-2).y], [171, 105, 540, 322]);
  assert.equal(plain.filter((action) => action.type === "pointerMove").length, 11);
  assert.deepEqual(await driver.drag({ from: { point: { x: 1, y: 2 } }, to: { point: { x: 31, y: 32 } }, hold_ms: 200, steps: 30 }), { via: "hid", moves: 30 });
  const [{ actions }] = world.called.at(-1)[1];
  assert.deepEqual(actions.slice(0, 3).map((action) => action.type), ["pointerMove", "pointerDown", "pause"]);
  assert.equal(actions[2].duration, 200);
  assert.deepEqual([actions[3].x, actions[3].y, actions.at(-2).x, actions.at(-1).type], [2, 3, 31, "pointerUp"]);
});

test("a context menu is a long press; its entries come back as menu items", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  const { items } = await driver.context_menu({ target: { handle: save.handle } });
  assert.deepEqual(world.executed.at(-1), ["mobile: longClickGesture", { elementId: `id:${SAVE}` }]);
  assert.deepEqual(items.map((item) => [item.role, item.text]), [["menuitem", "Copy"]]);

  world.source = world.source.replace(/<android\.widget\.FrameLayout index="1"[\s\S]*?<\/android\.widget\.FrameLayout>/, "");
  await assert.rejects(driver.context_menu({ target: { point: { x: 5, y: 6 } } }), (error) => error.code === "not_found" && /opened no menu/.test(error.message));
});

test("while a menu is open over the app, the app's elements are found, and earlier handles still read", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  await driver.context_menu({ target: { handle: save.handle } });
  // UiAutomator2 lists the menu's window first once it opens.
  const windows = /(<android\.widget\.FrameLayout index="0"[\s\S]*?<\/android\.widget\.FrameLayout>)\s*(<android\.widget\.FrameLayout index="1"[\s\S]*?<\/android\.widget\.FrameLayout>)/;
  world.source = world.source.replace(windows, "$2\n$1");

  const [item] = (await driver.find({ name: "Item 1" })).elements;
  assert.equal(item.role, "text");
  assert.equal((await driver.find({ test_id: "status" })).elements.length, 1, "the status bar's own status is not the app's");
  assert.equal((await driver.read({ handle: save.handle })).element.test_id, "save");
  await driver.click({ target: { handle: save.handle } });
  assert.deepEqual(world.executed.at(-1), ["mobile: clickGesture", { elementId: `id:${SAVE}` }], "the element's id stays its own");
});

test("device rotates and scales the font on the emulator, and replaces the view", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  assert.deepEqual(await driver.device({ rotation: "landscape", font_scale: 1.3 }), {});
  assert.deepEqual(world.called.at(-1), ["setOrientation", "LANDSCAPE"]);
  assert.deepEqual(world.shell.slice(-1), ["settings put system font_scale 1.3"]);
  await assert.rejects(driver.read({ handle: save.handle }), (error) => error.code === "stale");
});

test("appearance switches the emulator's night mode under the running app, and stop puts back the one it had", async () => {
  const { driver, world } = await fixture();
  world.night = "auto";
  await driver.start({ target, appearance: "dark" });
  const switched = () => world.shell.filter((line) => /^cmd uimode night ./.test(line));
  assert.deepEqual([world.night, switched()], ["yes", ["cmd uimode night yes"]]);

  const [save] = (await driver.find({ test_id: "save" })).elements;
  assert.deepEqual(await driver.appearance({ mode: "light" }), { mode: "light", was: "dark" });
  assert.equal(world.night, "no");
  assert.deepEqual(world.started, [], "the app is the one that was started");
  await assert.rejects(driver.read({ handle: save.handle }), (error) => error.code === "stale");
  assert.deepEqual(await driver.appearance({ mode: "light" }), { mode: "light", was: "light" });

  await driver.stop();
  assert.deepEqual([world.night, switched().length], ["auto", 3]);
});

test("close puts the night mode back too, and fails by name when it is not, once the rest is closed", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target, appearance: "dark" });
  await driver.close();
  assert.equal(world.night, "no");

  const stuck = await fixture();
  await stuck.driver.start({ target, appearance: "dark" });
  Object.assign(stuck.world, { nightStays: true, unstoppable: true });
  await assert.rejects(stuck.driver.close(), (error) => /pid 4242\) still running.*not put back to no: it is still yes/s.test(error.detail));
  assert.equal(stuck.world.serversStopped, 1);
});

test("the night mode an adapter that was killed left is still known as the session's, not the device's own", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target, appearance: "dark" });
  // Killed here; the next session's start finds the device dark.
  const next = await fixture();
  Object.assign(next.world, { night: world.night, nightFound: world.nightFound });
  await next.driver.start({ target, appearance: "dark" });
  await next.driver.stop();
  assert.deepEqual([next.world.night, next.world.nightFound], ["no", undefined]);
});

test("a night mode that is not put back fails the stop by name, and one not told fails the start", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target, appearance: "dark" });
  world.nightStays = true;
  await assert.rejects(driver.stop(), (error) => error.code === "environment_fault" && /not put back to no: it is still yes/.test(error.detail));

  const untold = await fixture();
  untold.world.night = null;
  await assert.rejects(untold.driver.start({ target }), (error) => error.code === "environment_fault" && /did not tell its night mode/.test(error.detail));
});

test("a scroll answers how far the content moved: the shift of the texts shown before and after", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [items] = (await driver.find({ test_id: "items" })).elements;
  world.answers["mobile: scrollGesture"] = () => {
    world.source = world.source.replace('bounds="[42,400][1038,526]"', 'bounds="[42,300][1038,426]"');
    return true;
  };
  assert.deepEqual(await driver.scroll({ target: { handle: items.handle }, by: { y: 100 } }), { moved: { x: 0, y: 100 } });
  assert.deepEqual(await driver.scroll({ target: { handle: items.handle }, by: { y: 100 } }), { moved: { x: 0, y: 0 } }, "a list at its end moves nothing");
});

test("a target that names no activity starts the one its launcher opens, and relaunches it", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target: { app_package: target.app_package } });
  await driver.relaunch();
  assert.deepEqual(world.started.at(-1), `${target.app_package}/.LauncherActivity`);
});

test("relaunch stops the app and starts its activity again", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  assert.deepEqual(await driver.relaunch({}), { state: "running" });
  assert.deepEqual(world.started, ["com.tonypine.symphony.qafixture/.HomeActivity"]);
});

test("status and stop go by the app's process, and answer while a call hangs", async () => {
  const { driver, world } = await fixture();
  assert.deepEqual(await driver.status({}), { state: "stopped" });
  await driver.start({ target });
  assert.deepEqual(await driver.status({}), { state: "running" });

  world.hang = true;
  await assert.rejects(driver.look({ target: "screen" }), (error) => error.code === "timeout");
  assert.equal((await driver.status({})).state, "not_responding");

  world.running = false;
  assert.equal((await driver.status({})).state, "crashed");
  await assert.rejects(driver.find({ test_id: "save" }), (error) => error.code === "app_crashed");

  world.hang = false;
  assert.deepEqual(await driver.stop({}), { state: "stopped" });
  assert.equal(world.ended.length, 1);
  await assert.rejects(driver.look({ target: "screen" }), (error) => error.code === "app_crashed");
});

test("an app that does not start, or a session Appium refuses, is reported as such", async () => {
  const appPid = async () => null;
  const refused = createDriver({
    servers: startedEarly(async () => ({ appiumPort: 1, emulator: {}, stop: () => {} })),
    remote: async () => {
      throw new Error("Could not find a connected Android device");
    },
    evidenceDirectory: tmpdir(),
    host: { appPid, endApp: async () => {}, deviceShell: async () => "Night mode: no", installedPackages: async () => new Set(), packageOfLine },
  });
  await assert.rejects(refused.start({ target }), (error) => error.code === "environment_fault" && /Could not find a connected Android device/.test(error.detail));

  const silent = createDriver({
    servers: startedEarly(async () => ({ appiumPort: 1, emulator: {}, stop: () => {} })),
    remote: async () => ({ deleteSession: async () => {} }),
    evidenceDirectory: tmpdir(),
    host: { appPid, endApp: async () => {}, deviceShell: async () => "Night mode: no", installedPackages: async () => new Set(), packageOfLine },
  });
  await assert.rejects(silent.start({ target }), (error) => error.code === "app_crashed");
});

test("close ends the app and the session and stops Appium, leaving the emulator warm", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  await driver.close();
  assert.deepEqual([world.ended.length, world.serversStopped], [1, 1]);
  assert.deepEqual(world.deviceLogs, [], "no logs folder, no device log kept");
});

test("close keeps the device's log in the adapter's logs folder", async () => {
  const { driver, world } = await fixture({ logsDirectory: "/logs/adapter" });
  await driver.close();
  assert.deepEqual(world.deviceLogs, [], "before a start there is no emulator to read");
  await driver.start({ target });
  await driver.close();
  assert.deepEqual(world.deviceLogs, ["/logs/adapter/logcat.log"]);
});

test("install replaces the app with the build's APKs and starts it again", async () => {
  const { driver, world } = await fixture();
  world.installed = [];
  const build = await mkdtemp(join(tmpdir(), "android-appium-build-"));
  await writeFile(join(build, "b.apk"), "");
  await writeFile(join(build, "a.apk"), "");
  await driver.start({ target: { ...target, builds: { main: build } } });
  const started = world.started.length;

  assert.deepEqual(await driver.install({ build: "main" }), { installed: "main" });
  assert.deepEqual(world.installed, [[target.app_package, join(build, "a.apk"), join(build, "b.apk")]]);
  assert.equal(world.started.length, started + 1, "the running app is started again");
  await assert.rejects(driver.install({ build: "other" }), (error) => error.code === "invalid_params");
  await driver.close();
  assert.deepEqual(world.uninstalled, [target.app_package], "the pass's app leaves with it");
});

test("close keeps a package the emulator held when the session started, and removes one new to it", async () => {
  const { driver, world } = await fixture();
  world.preinstalled = [target.app_package];
  const build = await mkdtemp(join(tmpdir(), "android-appium-kept-"));
  await writeFile(join(build, "app.apk"), "");
  await driver.start({ target: { ...target, builds: { main: build } } });
  await driver.install({ build: "main" });
  await driver.close();
  assert.deepEqual(world.uninstalled, [], "the package the session found survives close");

  const fresh = await fixture();
  await fresh.driver.start({ target: { ...target, builds: { main: build } } });
  await fresh.driver.install({ build: "main" });
  await fresh.driver.close();
  assert.deepEqual(fresh.world.uninstalled, [target.app_package], "the package new to the session leaves with it");
});

test("a stop that leaves the app running, or that the device refuses, is an error naming it, its session ended all the same", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  world.unstoppable = true;
  await assert.rejects(driver.stop(), (error) => error.code === "adapter_fault" && error.detail === `${target.app_package} (pid 4242) still running 0.05 s after ${target.app_package} was stopped`);
  assert.equal(world.ended.length, 1);
  world.forceStopFails = true;
  await assert.rejects(driver.stop(), (error) => error.detail === `the device did not say whether ${target.app_package} runs: device offline`);
  await assert.rejects(driver.close(), (error) => error.detail === `the device did not say whether ${target.app_package} runs: device offline`);
  assert.equal(world.serversStopped, 1, "close goes on");
});

test("start installs the target's app_path once, and close uninstalls it", async () => {
  const { driver, world } = await fixture();
  world.installed = [];
  const build = await mkdtemp(join(tmpdir(), "android-appium-path-"));
  await writeFile(join(build, "app.apk"), "");
  await driver.start({ target: { ...target, app_path: build } });
  await driver.stop();
  await driver.start({ target: { ...target, app_path: build } });
  assert.deepEqual(world.installed, [[target.app_package, join(build, "app.apk")]]);
  await driver.close();
  assert.deepEqual(world.uninstalled, [target.app_package]);
});

test("a start after close installs the app_path again: close forgets what it installed", async () => {
  const { driver, world } = await fixture();
  const build = await mkdtemp(join(tmpdir(), "android-appium-again-"));
  await writeFile(join(build, "app.apk"), "");
  await driver.start({ target: { ...target, app_path: build } });
  await driver.close();
  await driver.start({ target: { ...target, app_path: build } });
  assert.equal(world.installed.length, 2, "the app close uninstalled is installed again");
});

test("a build's APKs: the .apk, or a folder's; anything else is refused", async () => {
  const root = await mkdtemp(join(tmpdir(), "android-appium-apks-"));
  await writeFile(join(root, "app.apk"), "");
  await writeFile(join(root, "notes.txt"), "");
  await mkdir(join(root, "empty"));
  assert.deepEqual(await apksOf(join(root, "app.apk")), [join(root, "app.apk")]);
  await assert.rejects(apksOf(join(root, "notes.txt")), (error) => error.code === "invalid_params");
  await assert.rejects(apksOf(join(root, "empty")), (error) => error.code === "not_found");
  await assert.rejects(apksOf(join(root, "missing")), (error) => error.code === "not_found");
});

test("installing uninstalls the app first, then installs each APK; a refused APK is an adapter fault", async () => {
  const calls = [];
  const adbTool = async (_emulator, args) => {
    calls.push(args.join(" "));
    if (args[0] === "uninstall") throw new Error("not installed");
    if (args.at(-1) === "/bad.apk") throw Object.assign(new Error("failed"), { stderr: "INSTALL_FAILED_INVALID_APK" });
    return "Success";
  };
  await installApks({}, "com.example", ["/a.apk"], adbTool);
  assert.deepEqual(calls, ["uninstall com.example", "shell pm list packages -3 -f", "install -r /a.apk", "shell pm list packages -3 -f"]);
  await assert.rejects(installApks({}, "com.example", ["/bad.apk"], adbTool), (error) => error.code === "adapter_fault" && /INVALID_APK/.test(error.detail));
});

test("a build that installs a package outside the product's app is refused and uninstalled", async () => {
  const calls = [];
  let listed = 0;
  const adbTool = async (_emulator, args) => {
    calls.push(args.join(" "));
    if (args[1] === "pm") {
      listed += 1;
      return listed === 1 ? "package:/data/app/x/base.apk=com.kept\n" : "package:/data/app/x/base.apk=com.kept\npackage:/data/app/y/base.apk=com.example\npackage:/data/app/z/base.apk=com.stranger\n";
    }
    return "Success";
  };
  await assert.rejects(installApks({}, "com.example", ["/a.apk"], adbTool), (error) => error.code === "invalid_params" && /com\.stranger/.test(error.detail));
  assert.ok(calls.includes("uninstall com.stranger"));
  assert.ok(!calls.includes("uninstall com.kept"));
});

test("upload to downloads puts the files into the emulator's Downloads, and close removes them", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const content = Buffer.from("name,amount\nTea,3\n").toString("base64");

  assert.deepEqual(await driver.upload({ to: "downloads", files: [{ name: "rows.csv", content_base64: content }] }), { uploaded: [{ name: "rows.csv", size: 18, path: "Download/rows.csv" }] });
  assert.deepEqual(world.downloads, [["rows.csv", "name,amount\nTea,3\n"]]);

  await driver.close();
  assert.deepEqual(world.removedDownloads, ["rows.csv"]);
});

test("upload refuses a target, a name outside Downloads' own and a file over 1 MB", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });

  await assert.rejects(driver.upload({ target: { handle: "1.0" }, files: [{ name: "rows.csv", content_base64: "" }] }), (error) => error.code === "invalid_params" && /system picker/.test(error.detail));
  await assert.rejects(driver.upload({ to: "downloads", files: [{ name: "../rows.csv", content_base64: "" }] }), (error) => error.code === "invalid_params");
  await assert.rejects(driver.upload({ to: "downloads", files: [{ name: ".hidden", content_base64: "" }] }), (error) => error.code === "invalid_params");
  const large = Buffer.alloc(1024 * 1024 + 1).toString("base64");
  await assert.rejects(driver.upload({ to: "downloads", files: [{ name: "large.bin", content_base64: large }] }), (error) => error.code === "invalid_params" && /1048577 bytes/.test(error.detail));
  assert.deepEqual(world.downloads, []);
});

test("pushing a download pushes it, scans it and checks its size on the device", async () => {
  const calls = [];
  const adbTool = async (_emulator, args) => {
    calls.push(args[0] === "push" ? ["push", args[2]] : args.join(" "));
    return args.includes("stat") ? "5\n" : "";
  };

  assert.equal(await pushDownload({}, "a.txt", Buffer.from("hello"), adbTool), 5);
  assert.deepEqual(calls, [
    ["push", "/sdcard/Download/a.txt"],
    "shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file:///sdcard/Download/a.txt",
    "shell stat -c %s /sdcard/Download/a.txt",
  ]);
  await assert.rejects(pushDownload({}, "a.txt", Buffer.from("hello!"), adbTool), (error) => error.code === "adapter_fault" && /holds 5 bytes/.test(error.detail));
});

test("an action says whether the app showed something else after it, and nothing when the app does not say", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const point = { target: { point: { x: 10, y: 10 } } };
  assert.deepEqual(await driver.click(point), { changed: false });
  world.answers["mobile: clickGesture"] = () => {
    world.source = SOURCE.replace("Save", "Saved");
    world.picture = png(1080, 2401);
  };
  assert.deepEqual(await driver.click(point), { changed: true });
  assert.deepEqual(await driver.key({ key: "Tab" }), { changed: false });
  world.answers["mobile: clickGesture"] = () => void (world.hang = true);
  assert.deepEqual(await driver.click(point), {});
});
