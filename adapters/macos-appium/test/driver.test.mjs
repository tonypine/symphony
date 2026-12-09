import assert from "node:assert/strict";
import { appendFile, mkdir, mkdtemp, readFile, readdir, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver, pngSize } from "../lib/driver.mjs";
import { checkScreenCapture, startedEarly } from "../lib/host.mjs";
import { encodePng } from "../lib/png.mjs";
import { FIND_LIMIT } from "../lib/protocol.mjs";
import { FIRST_ATTRIBUTES, NATIVE_ATTRIBUTES, attributesFixedBy, describeNative, flatten, frameOf, isVisible, nodeAt, parseSource, remainingAttributes, typeCodesOf } from "../lib/source_model.mjs";
import { SOURCE } from "./source_model.test.mjs";

const ELEMENT_KEY = "element-6066-11e4-a52e-4f735466cecf";
const BUTTON = "/XCUIElementTypeApplication[1]/XCUIElementTypeWindow[1]/XCUIElementTypeButton[1]";
const ITEMS = "/XCUIElementTypeApplication[1]/XCUIElementTypeWindow[1]/XCUIElementTypeScrollView[1]";

function png(width, height) {
  const bytes = Buffer.alloc(24);
  bytes.write("\x89PNG\r\n\x1a\n", 0, "latin1");
  bytes.write("IHDR", 12, "ascii");
  bytes.writeUInt32BE(width, 16);
  bytes.writeUInt32BE(height, 20);
  return bytes;
}

// An XPath found as WebDriverAgentMac finds it: against the app's element, a leading "/" made
// "./" (FBXPath's fb_toFixedXPathQuery). What it finds answers as the node's id, what it does not
// as WebdriverIO answers a 404 of findElement: an error value, not a throw.
function findByXPath(world, xpath) {
  const app = parseSource(world.source);
  const [, query, attribute, quoted] = /^(.*?)(?:\[@(\w+)=("[^"]*"|'[^']*')\])?$/.exec(xpath);
  const path = query === "." ? app.path : `${app.path}${query.replace(/^\./, "")}`;
  const atPath = query.startsWith("/") || query.startsWith("./") || query === "." ? nodeAt(app, path) : null;
  const node = atPath && (attribute === undefined || atPath.attributes[attribute] === quoted.slice(1, -1)) ? atPath : null;
  return node ? { [ELEMENT_KEY]: `id:${node.path}` } : { error: "no such element", message: `unable to find an element using 'xpath', value '${query}'` };
}

// An NSPredicate of the grammar predicateOf writes, matched as XCTest matches it against an
// element: comparisons (==, >, IN {…}) of a key path, joined by AND, OR, NOT and parentheses.
function matchesPredicate(predicate, node) {
  const tokens = predicate.match(/"(?:[^"\\]|\\.)*"|[A-Za-z][\w.]*|-?\d+(?:\.\d+)?|==|[(){},>]/g);
  let at = 0;
  const next = () => tokens[at++];
  const peek = () => tokens[at];
  const valueOf = (keyPath) => {
    if (keyPath === "elementType") return typeCodesOf([node.type])[0] ?? 1;
    if (keyPath.startsWith("amRect.")) return frameOf(node)[keyPath.slice("amRect.".length)];
    return node.attributes[keyPath] ?? "";
  };
  const literal = (token) => (token.startsWith('"') ? JSON.parse(token) : Number(token));
  function primary() {
    const token = next();
    if (token === "(") {
      const inner = or();
      next();
      return inner;
    }
    if (token === "NOT") return !primary();
    if (token === "TRUEPREDICATE") return true;
    if (token === "FALSEPREDICATE") return false;
    const operator = next();
    if (operator === "IN") {
      next();
      const values = [];
      while (peek() !== "}") {
        const each = next();
        if (each !== ",") values.push(literal(each));
      }
      next();
      return values.includes(valueOf(token));
    }
    const value = literal(next());
    return operator === ">" ? valueOf(token) > value : valueOf(token) === value;
  }
  function and() {
    let result = primary();
    while (peek() === "AND") {
      next();
      result = primary() && result;
    }
    return result;
  }
  function or() {
    let result = and();
    while (peek() === "OR") {
      next();
      result = and() || result;
    }
    return result;
  }
  return or();
}

// The element an id stands for, as WebDriverAgentMac resolves a cached element: gone from the view,
// it is stale.
function elementNode(world, elementId) {
  const node = nodeAt(parseSource(world.source), elementId.replace(/^id:/, ""));
  if (!node) throw Object.assign(new Error(`The element identified by "${elementId}" is not present on the current view`), { name: "stale element reference" });
  return node;
}

// Elements a predicate matches under (and with) an element, as WebDriverAgentMac's predicate
// strategy finds them.
function findByPredicate(world, using, predicate, from) {
  world.finds.push([using, predicate, from?.path ?? null]);
  return flatten(from ?? parseSource(world.source))
    .filter((node) => matchesPredicate(predicate, node))
    .map((node) => ({ [ELEMENT_KEY]: `id:${node.path}` }));
}

// An attribute as WebDriverAgentMac answers it: elementType as its number, hittable as whether it shows.
function attributeOf(node, name) {
  if (name === "elementType") return String(typeCodesOf([node.type])[0] ?? 1);
  if (name === "hittable") return String(isVisible(node));
  if (name === "focused") return "false";
  if (name === "enabled") return node.attributes.enabled ?? "true";
  if (name === "selected") return node.attributes.selected ?? "false";
  return node.attributes[name] ?? null;
}

// Refuses pointer actions as XCTest refused them on ci-macos. A move of 1 ms or less fails
// "duration > 0.001". A move leaves an event at its end, its offset in seconds plus its duration
// (WebDriverAgentMac counts offsets in ms and turns each into seconds), and an event that starts
// before the last one fails "decreasing offsets": 0.152 + 0.010 is past 0.162 in floating point.
function refuseAsXCTest(items) {
  let offsetMs = 0;
  let lastEventAt = 0;
  for (const item of items) {
    if (item.type === "pause") {
      offsetMs += item.duration ?? 0;
      continue;
    }
    const startsAt = offsetMs / 1000;
    if (startsAt < lastEventAt) throw new Error(`Events cannot be added to paths with decreasing offsets (new event at ${startsAt}s)`);
    if (item.type !== "pointerMove") {
      lastEventAt = startsAt;
      continue;
    }
    if (!(item.duration > 1)) throw new Error("Invalid parameter not satisfying: duration > 0.001");
    lastEventAt = startsAt + item.duration / 1000;
    offsetMs += item.duration;
  }
}

// A WebdriverIO session stand-in, recording the Mac2 methods the driver executes.
function fakeSession(world) {
  return {
    getPageSource: async () => {
      world.sourceReads += 1;
      return world.source;
    },
    // `macos: keys` takes single keys, as WebDriverAgentMac does: it refused "Ada" on ci-macos.
    execute: async (method, args) => {
      if (method === "macos: keys" && args.keys.some((key) => typeof key === "string" && Array.from(key).length > 1))
        throw new Error("Input key is too long. Use XCUIElement.typeText to type text");
      world.executed.push([method, args]);
      if (world.hang) return new Promise(() => {});
      return world.answers[method]?.(args) ?? null;
    },
    performActions: async (actions) => {
      for (const source of actions) refuseAsXCTest(source.actions);
      world.executed.push(["actions", actions]);
    },
    elementSendKeys: async (elementId, text) => world.executed.push(["send keys", { elementId, text }]),
    releaseActions: async () => world.executed.push(["release actions"]),
    findElement: async (using, query) => (using === "class name" ? { [ELEMENT_KEY]: `id:${parseSource(world.source).path}` } : findByXPath(world, query)),
    findElements: async (using, value) => (world.hang ? new Promise(() => {}) : using === "-ios predicate string" ? findByPredicate(world, using, value) : []),
    findElementsFromElement: async (elementId, using, value) => findByPredicate(world, using, value, elementNode(world, elementId)),
    getElementAttribute: (elementId, name) => elementRead(world, () => attributeOf(elementNode(world, elementId), name)),
    // The app's element has no frame: WebDriverAgentMac cannot write its CGRectNull rect.
    getElementRect: (elementId) =>
      elementRead(world, () => {
        const node = elementNode(world, elementId);
        if (node.type === "Application") throw new Error('Invalid number value (infinite) in JSON write when running "element/rect" with method "GET"');
        return frameOf(node);
      }),
    takeScreenshot: async () => (world.picture ?? png(2880, 1800)).toString("base64"),
    deleteSession: async () => world.ended.push(true),
  };
}

// One element read, as WebDriverAgentMac answers it a moment later; the world counts the reads and
// the most it had in flight at once.
async function elementRead(world, answer) {
  world.elementReads += 1;
  world.readsInFlight += 1;
  world.mostReadsInFlight = Math.max(world.mostReadsInFlight, world.readsInFlight);
  try {
    await new Promise((resolve) => setImmediate(resolve));
    if (world.failReads) throw new Error("timed out waiting for the element's attribute");
    return answer();
  } finally {
    world.readsInFlight -= 1;
  }
}

async function fixture({ windows = null, recordedGrants = { "screen-capture": true }, clickAnswerWaitMs = 500 } = {}) {
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "macos-appium-evidence-"));
  const crashReports = await mkdtemp(join(tmpdir(), "macos-appium-crashes-"));
  const previousAppearanceFile = join(await mkdtemp(join(tmpdir(), "macos-appium-appearance-")), "appearance.json");
  const world = { source: SOURCE, executed: [], ended: [], sessions: [], killed: [], ran: [], finds: [], sourceReads: 0, elementReads: 0, readsInFlight: 0, mostReadsInFlight: 0, alive: true, hang: false, serversStarted: 0, stopped: 0, instances: [] };
  world.answers = { "macos: listWindows": () => windows ?? [{ isMain: true, rect: frameOf(flatten(parseSource(world.source)).find((node) => node.type === "Window")) }], "macos: launchApp": () => void (world.alive = true), "macos: adjustWindow": (args) => ({ rect: { x: 0, y: 0, width: args.width, height: args.height } }) };
  const host = {
    appPid: async () => 4242,
    appPids: async () => world.instances,
    appInstances: async () => world.instances.map((pid) => ({ pid, path: "/Applications/QaFixture.app" })),
    processName: async () => "QaFixture",
    alive: () => world.alive,
    kill: (pid) => {
      world.killed.push(pid);
      world.alive = false;
      world.instances = world.instances.filter((each) => each !== pid);
    },
    run: async (file, args, options) => {
      world.ran.push([file, ...args]);
      return world.toolAnswers?.[file]?.(args, options) ?? "";
    },
    executablePath: async () => "/Applications/QaFixture.app/Contents/MacOS/QaFixture",
    screenWidthPoints: async () => world.screenPoints ?? 1440,
    grants: async () => recordedGrants,
    checkScreenCapture,
  };
  const servers = startedEarly(async () => {
    world.serversStarted += 1;
    return { appiumPort: 4723, wdaUrl: "http://127.0.0.1:10100", stop: () => (world.stopped += 1) };
  });
  const remote = async (options) => {
    world.sessions.push(options);
    world.alive = true;
    return fakeSession(world);
  };
  const stages = [];
  const driver = createDriver({ servers, remote, evidenceDirectory, host, stage: (line) => stages.push(line), actionTimeoutMs: 200, clickAnswerWaitMs, previousAppearanceFile, crashReports });
  return { driver, world, stages, evidenceDirectory, crashReports, previousAppearanceFile };
}

// The fixture's QA root: a variable the adapter knows only from the target, never by name.
const qaRoot = { env: "FIXTURE_QA_FOLDER", element_report: "reports/{pid}.json", request_logs: ["moves.jsonl", "reads.jsonl"] };
const target = { bundle_id: "com.tonypine.symphony.qa-fixture", launch_arguments: ["-QaFixturePad", "conformance"] };
const reportingTarget = { ...target, qa_root: qaRoot };

test("start opens a Mac2 session on the prebuilt WebDriverAgentMac, launching the app with its arguments", async () => {
  const { driver, world } = await fixture();

  assert.deepEqual(await driver.start({ target }), { state: "running" });
  assert.deepEqual(await driver.start({ target }), { state: "running" });

  assert.equal(world.serversStarted, 1, "the servers start once, for the adapter's life");
  const { capabilities, hostname } = world.sessions[0];
  assert.equal(hostname, "127.0.0.1");
  assert.equal(capabilities["appium:automationName"], "Mac2");
  assert.equal(capabilities["appium:bundleId"], target.bundle_id);
  assert.equal(capabilities["appium:webDriverAgentMacUrl"], "http://127.0.0.1:10100");
  assert.deepEqual(capabilities["appium:arguments"], target.launch_arguments);
  assert.deepEqual(capabilities["appium:environment"], {}, "a target that names no QA root gives the app no variable");
  assert.deepEqual(world.killed, [4242], "the second start ended the first app");
});

test("a target's QA root is a new folder in the variable it names, or the one its environment already sets", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target: reportingTarget });
  const made = world.sessions[0].capabilities["appium:environment"];
  assert.deepEqual(Object.keys(made), ["FIXTURE_QA_FOLDER"]);
  assert.ok(made.FIXTURE_QA_FOLDER.startsWith(tmpdir()));

  await driver.start({ target: { ...reportingTarget, environment: { FIXTURE_QA_FOLDER: "/tmp/given" } } });
  assert.deepEqual(world.sessions[1].capabilities["appium:environment"], { FIXTURE_QA_FOLDER: "/tmp/given" });
});

test("a target that names no QA root answers gap to look with app_report and to requests", async () => {
  const { driver } = await fixture();
  await driver.start({ target });
  await assert.rejects(driver.look({ app_report: true }), (error) => error.code === "gap" && /names no element_report/.test(error.message));
  await assert.rejects(driver.requests({}), (error) => error.code === "gap" && /names no request_logs/.test(error.message));
  await driver.start({ target: { ...target, qa_root: { env: "FIXTURE_QA_FOLDER" } } });
  await assert.rejects(driver.requests({}), (error) => error.code === "gap", "a QA root with no request logs has none to read");
});

// On ci-macos a copy of the fixture another build registered, opened by a deep link, outlived the
// session; the next start's launch then waited on it until the suite's 30 s ran out.
test("start and stop end every running copy of the app, not only the one launched", async () => {
  const { driver, world } = await fixture();
  world.instances = [1467, 1501];

  await driver.start({ target });
  assert.deepEqual(world.killed, [1467, 1501], "copies left running are ended before the session launches the app");
  assert.ok(world.sessions.length === 1);

  world.instances = [4242, 1600];
  world.alive = true;
  await driver.stop();
  assert.deepEqual(world.killed.slice(2).sort(), [1600, 4242]);
  assert.deepEqual(world.instances, []);
});

test("a target without a bundle id is invalid", async () => {
  const { driver } = await fixture();
  await assert.rejects(driver.start({ target: { base_url: "http://x" } }), (error) => error.code === "invalid_params");
});

test("without Accessibility the start is an environment_fault naming the grant", async () => {
  const { driver } = await fixture({ windows: [{ isMain: null }] });
  await assert.rejects(driver.start({ target }), (error) => {
    assert.deepEqual([error.code, error.grant], ["environment_fault", "accessibility-grant"]);
    return true;
  });
});

test("without Screen Recording the start is an environment_fault naming the grant, before any session", async () => {
  const { driver, world } = await fixture({ recordedGrants: { "screen-capture": { unknown: "authorization denied" } } });
  await assert.rejects(driver.start({ target }), (error) => {
    assert.deepEqual([error.code, error.grant], ["environment_fault", "screen-capture-grant"]);
    return true;
  });
  assert.deepEqual(world.sessions, [], "no session, so no blank picture");
});

test("an element found is clicked by its id; after a view change its handle is stale", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });

  const [save] = (await driver.find({ test_id: "save" })).elements;
  assert.deepEqual([save.role, save.name], ["button", "Save"]);
  assert.equal((await driver.find({ role: "button", name: "Save" })).elements[0].name, "Save");
  assert.equal((await driver.read({ handle: save.handle })).element.handle, save.handle);
  await driver.click({ target: { handle: save.handle } });
  assert.deepEqual(world.executed.at(-1), ["macos: click", { elementId: `id:${BUTTON}` }]);
  await driver.click({ target: { point: { x: 5, y: 6 } }, button: "right" });
  assert.deepEqual(world.executed.at(-1), ["macos: rightClick", { x: 5, y: 6 }]);

  await driver.open({ location: "qa-fixture://other" });
  assert.deepEqual(world.executed.at(-1), ["macos: deepLink", { url: "qa-fixture://other", bundleId: target.bundle_id }]);
  await assert.rejects(driver.click({ target: { handle: save.handle } }), (error) => error.code === "stale");
});

test("a find reads the first FIND_LIMIT elements it matched, and says more matched", async () => {
  const { driver, world, stages } = await fixture();
  const lines = Array.from({ length: 40 }, (_, index) => `<XCUIElementTypeStaticText identifier="" label="Line ${index + 1}" value="Line ${index + 1}" enabled="true" x="120" y="240" width="200" height="20"/>`);
  world.source = SOURCE.replace("</XCUIElementTypeScrollView>", `${lines.join("\n")}</XCUIElementTypeScrollView>`);
  await driver.start({ target });
  const [items] = (await driver.find({ test_id: "items" })).elements;
  const readsBefore = world.elementReads;

  const found = await driver.find({ role: "text", within: items.handle });
  assert.equal(found.elements.length, FIND_LIMIT);
  assert.equal(found.more, true);
  assert.equal(found.elements[0].name, "Item 1");
  assert.equal(world.elementReads - readsBefore, FIND_LIMIT * 5, "a labelled text costs its rect, test id, label, hittable and value: its role fixed its type, and a text is never disabled");
  assert.ok(world.mostReadsInFlight <= 4, `at most 4 reads in flight at once, not ${world.mostReadsInFlight}`);
  assert.match(stages.at(-1), /^find: 42 matched, 20 described with 1 \+ 100 calls in \d+ ms$/);
  assert.equal((await driver.find({ test_id: "items" })).more, undefined);
});

test("a find whose read failed sends none of its reads still queued, so later calls do not wait behind them", async () => {
  const { driver, world } = await fixture();
  const lines = Array.from({ length: 40 }, (_, index) => `<XCUIElementTypeStaticText identifier="" label="Line ${index + 1}" value="Line ${index + 1}" enabled="true" x="120" y="240" width="200" height="20"/>`);
  world.source = SOURCE.replace("</XCUIElementTypeScrollView>", `${lines.join("\n")}</XCUIElementTypeScrollView>`);
  await driver.start({ target });
  const [items] = (await driver.find({ test_id: "items" })).elements;
  const readsBefore = world.elementReads;

  world.failReads = true;
  await assert.rejects(driver.find({ role: "text", within: items.handle }), (error) => error.code === "timeout");
  assert.ok(world.elementReads - readsBefore <= 4, `only the reads already in flight were sent, not ${world.elementReads - readsBefore}`);
});

test("a find Symphony cancels sends none of its reads still queued", async () => {
  const { driver, world } = await fixture();
  const lines = Array.from({ length: 40 }, (_, index) => `<XCUIElementTypeStaticText identifier="" label="Line ${index + 1}" value="Line ${index + 1}" enabled="true" x="120" y="240" width="200" height="20"/>`);
  world.source = SOURCE.replace("</XCUIElementTypeScrollView>", `${lines.join("\n")}</XCUIElementTypeScrollView>`);
  await driver.start({ target });
  const [items] = (await driver.find({ test_id: "items" })).elements;
  const readsBefore = world.elementReads;

  const cancel = new AbortController();
  const finding = driver.find({ role: "text", within: items.handle }, { signal: cancel.signal });
  await new Promise((resolve) => setImmediate(resolve));
  cancel.abort();
  await assert.rejects(finding, (error) => error.code === "timeout" && /gave up/.test(error.message));
  assert.ok(world.elementReads - readsBefore <= 8, `only the reads already in flight were sent, not ${world.elementReads - readsBefore}`);
});

test("what a find's fields fix of an element is not read, and describes it as the read would", () => {
  assert.deepEqual(attributesFixedBy({ role: "text", test_id: "status" }), { elementType: String(typeCodesOf(["StaticText"])[0]), identifier: "status" });
  assert.deepEqual(attributesFixedBy({ role: "button", name: "Save" }), {}, "a button is one of several element types");
  for (const node of flatten(parseSource(SOURCE)).filter((each) => each.type === "StaticText")) {
    const all = Object.fromEntries(NATIVE_ATTRIBUTES.map((name) => [name, attributeOf(node, name)]));
    const fixed = attributesFixedBy({ role: "text", test_id: all.identifier ?? undefined });
    const first = { ...fixed, ...Object.fromEntries(FIRST_ATTRIBUTES.filter((name) => !(name in fixed)).map((name) => [name, all[name]])) };
    const read = { ...Object.fromEntries(NATIVE_ATTRIBUTES.map((name) => [name, null])), ...first, ...Object.fromEntries(remainingAttributes(first).map((name) => [name, all[name]])) };
    assert.deepEqual(describeNative(read, frameOf(node)), describeNative(all, frameOf(node)), node.attributes.label);
  }
});

test("the attributes a description reads describe every element as all its attributes do", () => {
  for (const node of flatten(parseSource(SOURCE))) {
    const all = Object.fromEntries(NATIVE_ATTRIBUTES.map((name) => [name, attributeOf(node, name)]));
    const first = Object.fromEntries(FIRST_ATTRIBUTES.map((name) => [name, all[name]]));
    const read = { ...Object.fromEntries(NATIVE_ATTRIBUTES.map((name) => [name, null])), ...first, ...Object.fromEntries(remainingAttributes(first).map((name) => [name, all[name]])) };
    assert.deepEqual(describeNative(read, frameOf(node)), describeNative(all, frameOf(node)), node.type);
  }
});

test("a find is WebDriverAgentMac's predicate, from the app or from the element within, and reads no page source", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const readsBefore = world.sourceReads;

  const [items] = (await driver.find({ test_id: "items" })).elements;
  const found = await driver.find({ name: "Item 1", within: items.handle });
  assert.deepEqual(found.elements.map((each) => [each.role, each.name, each.text]), [["text", "Item 1", "Item 1"]]);
  assert.deepEqual(world.finds.map(([using, predicate, from]) => [using, predicate, from]), [
    ["-ios predicate string", 'identifier == "items"', null],
    ["-ios predicate string", '(label == "Item 1" OR title == "Item 1" OR (elementType IN {49, 50, 45, 52, 15} AND placeholderValue == "Item 1"))', ITEMS],
  ]);
  await assert.rejects(driver.find({ name: "Save", within: items.handle }), (error) => error.code === "not_found");
  assert.equal(world.sourceReads, readsBefore, "a find reads no page source");
});

test("an element WebDriverAgentMac no longer finds is stale, as it reports it", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  world.source = SOURCE.replace(/<XCUIElementTypeButton [^>]*\/>/, "");
  await assert.rejects(driver.read({ handle: save.handle }), (error) => error.code === "stale");
  await assert.rejects(driver.find({ test_id: "save" }), (error) => error.code === "not_found");
});

test("a look's handle finds its element by the look's XPath at its first use, narrowed by its identifier", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save, status] = (await driver.look({})).tree.children[0].children;
  assert.deepEqual([save.test_id, status.test_id], ["save", "status"]);

  await driver.click({ target: { handle: save.handle } });
  assert.deepEqual(world.executed.at(-1), ["macos: click", { elementId: `id:${BUTTON}` }]);

  world.source = SOURCE.replace('identifier="status"', 'identifier="state"');
  await assert.rejects(driver.click({ target: { handle: status.handle } }), (error) => error.code === "not_found");
});

test("typing with replace selects all and deletes before typing", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [name] = (await driver.find({ test_id: "name" })).elements;
  world.executed = [];

  await driver.type({ target: { handle: name.handle }, text: "Ada", replace: true });

  assert.deepEqual(
    world.executed.map(([method, args]) => [method, args.keys ?? args.text ?? args.elementId]),
    [
      ["macos: click", "id:/XCUIElementTypeApplication[1]/XCUIElementTypeWindow[1]/XCUIElementTypeTextField[1]"],
      ["macos: keys", [{ key: "a", modifierFlags: 1 << 4 }, { key: "\u007f", modifierFlags: 0 }]],
      ["send keys", "Ada"],
    ],
  );
});

test("typing with no target sends the text a key at a time, a line break as Return", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  world.executed = [];

  await driver.type({ text: "Hi\nyo" });

  assert.deepEqual(world.executed, [["macos: keys", { keys: ["H", "i", "\r", "y", "o"] }]]);
});

test("revealing an element scrolls its scroll area until it shows", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [last] = (await driver.find({ name: "Item 30 & more" })).elements;
  assert.ok(!last.states.includes("visible"));
  world.answers["macos: scroll"] = () => {
    world.source = SOURCE.replace('y="800"', 'y="240"');
  };

  await driver.scroll({ reveal: last.handle });

  const [method, args] = world.executed.at(-1);
  assert.equal(method, "macos: scroll");
  assert.equal(args.elementId, `id:${ITEMS}`);
  assert.ok(args.deltaY < 0, "content below is revealed by a negative delta");
  assert.ok((await driver.read({ handle: last.handle })).element.states.includes("visible"));
});

test("look keeps the screen under the evidence directory and merges the app's report when asked", async () => {
  const { driver, world, evidenceDirectory } = await fixture();
  await driver.start({ target: reportingTarget });
  const root = world.sessions[0].capabilities["appium:environment"].FIXTURE_QA_FOLDER;
  await mkdir(join(root, "reports"), { recursive: true });
  await writeFile(join(root, "reports", "4242.json"), JSON.stringify({ version: 1, elements: [{ name: "queue-row-TP-1", frame: { x: 10, y: 20, w: 100, h: 40 }, visible: true, selected: true, focused: false }] }));

  const plain = await driver.look({});
  assert.deepEqual([plain.width, plain.height], [2880, 1800]);
  assert.deepEqual(pngSize(await readFile(join(evidenceDirectory, plain.picture))), { width: 2880, height: 1800 });

  const merged = await driver.look({ app_report: true });
  const reported = merged.tree.children.at(-1);
  assert.deepEqual([reported.name, reported.test_id, reported.states, reported.frame], ["queue-row-TP-1", "queue-row-TP-1", ["enabled", "selected", "visible"], { x: 10, y: 20, width: 100, height: 40 }]);
  await driver.click({ target: { handle: reported.handle } });
  assert.deepEqual(world.executed.at(-1), ["macos: click", { x: 60, y: 40 }]);

  const within = await driver.look({ within: (await driver.find({ test_id: "items" })).elements[0].handle, depth: 1 });
  assert.equal(within.tree.role, "list");
  assert.equal(within.tree.children, undefined);
});

test("a missing element report is not_found", async () => {
  const { driver } = await fixture();
  await driver.start({ target: reportingTarget });
  await assert.rejects(driver.look({ app_report: true }), (error) => error.code === "not_found");
});

test("a call to a hung app is a timeout, and stop ends it by its pid without WebDriver", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  world.hang = true;

  await assert.rejects(driver.click({ target: { point: { x: 1, y: 1 } } }), (error) => error.code === "timeout");
  assert.equal((await driver.status()).state, "not_responding");
  assert.deepEqual(await driver.stop(), { state: "stopped" });
  assert.deepEqual(world.killed, [4242]);
  assert.deepEqual(await driver.status(), { state: "stopped" });
});

test("a click that hangs the app counts as delivered, and the next call meets the hang as a timeout", async () => {
  const { driver, world } = await fixture({ clickAnswerWaitMs: 50 });
  await driver.start({ target });
  // XCTest answers a click once the app is idle again: a click that hangs it does not answer.
  world.answers["macos: click"] = () => {
    world.hang = true;
    return new Promise(() => {});
  };

  assert.deepEqual(await driver.click({ target: { point: { x: 1, y: 1 } } }), {});
  await assert.rejects(driver.type({ text: "a" }), (error) => error.code === "timeout");
});

test("an app that went away is crashed, with its crash reports kept", async () => {
  const { driver, world, crashReports, evidenceDirectory } = await fixture();
  await driver.start({ target });
  await writeFile(join(crashReports, "QaFixture-2026-12-08-101010.ips"), "crash");
  await writeFile(join(crashReports, "Other-2026-12-08-101010.ips"), "not ours");
  world.alive = false;

  const status = await driver.status();
  assert.equal(status.state, "crashed");
  assert.deepEqual(status.crash_reports, ["crash-QaFixture-2026-12-08-101010.ips"]);
  assert.equal(await readFile(join(evidenceDirectory, status.crash_reports[0]), "utf8"), "crash");
  await assert.rejects(driver.look({}), (error) => error.code === "app_crashed");
});

test("resize answers the window's new size", async () => {
  const { driver } = await fixture();
  await driver.start({ target });

  assert.deepEqual(await driver.resize({ width: 800, height: 600 }), { width: 800, height: 600 });
});

// The desktop user's global defaults as `defaults` keeps them, and the window server's theme as the
// SkyLight scripts set it.
function globalDefaults(world, style) {
  world.globalStyle = style;
  world.darkTheme = style === "Dark";
  world.themeChanges = 0;
  world.toolAnswers = {
    "/usr/bin/defaults": async ([verb, , , value]) => {
      if (verb === "read") return world.globalStyle === null ? Promise.reject(new Error("does not exist")) : `${world.globalStyle}\n`;
      if (verb === "write") world.globalStyle = value;
      if (verb === "delete") world.globalStyle = null;
      return "";
    },
    "/usr/bin/osascript": async ([, , , script]) => {
      if (world.themeFails) throw new Error("SkyLight cannot be loaded");
      world.darkTheme = /SLSSetAppearanceThemeLegacy\(true\)/.test(script);
      world.themeChanges += 1;
      return "";
    },
  };
}

test("appearance sets the desktop user's global appearance and relaunches the app; start and close put the user's back", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  globalDefaults(world, null);
  const launches = () => world.executed.filter(([method]) => method === "macos: launchApp").map(([, args]) => args.arguments);

  assert.deepEqual(await driver.appearance({ mode: "dark" }), { mode: "dark" });
  assert.deepEqual([world.globalStyle, world.darkTheme], ["Dark", true]);
  assert.deepEqual(await driver.appearance({ mode: "light" }), { mode: "light" });
  assert.deepEqual([world.globalStyle, world.darkTheme], [null, false]);
  assert.deepEqual(launches(), [target.launch_arguments, target.launch_arguments], "relaunched on each, with no appearance arguments");
  assert.equal(world.themeChanges, 2);

  await driver.appearance({ mode: "dark" });
  await driver.start({ target });
  assert.equal(world.globalStyle, null, "a new start puts back the user's light appearance");

  world.globalStyle = "Dark";
  await driver.appearance({ mode: "light" });
  await driver.close();
  assert.deepEqual([world.globalStyle, world.darkTheme], ["Dark", true], "close puts back the user's dark appearance");
});

test("appearance fails when the window server's theme cannot be set; close still closes", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  globalDefaults(world, null);
  world.themeFails = true;

  await assert.rejects(driver.appearance({ mode: "dark" }), (error) => error.code === "environment_fault" && /SkyLight cannot be loaded/.test(error.detail));
  await driver.close();
});

test("start puts back the appearance an adapter killed before its close left recorded", async () => {
  const { driver, world, previousAppearanceFile } = await fixture();
  globalDefaults(world, "Dark");
  await writeFile(previousAppearanceFile, JSON.stringify({ style: null }));

  await driver.start({ target });

  assert.equal(world.globalStyle, null);
  await assert.rejects(readFile(previousAppearanceFile), (error) => error.code === "ENOENT");
});

test("a drag is one mouse drag of HID pointer actions: pressed, held, moved in steps, released", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  const [items] = (await driver.find({ test_id: "items" })).elements;

  assert.deepEqual(await driver.drag({ from: { handle: save.handle }, to: { handle: items.handle }, hold_ms: 500 }), { via: "hid", moves: 30 });
  const [, [{ actions }]] = world.executed.findLast(([method]) => method === "actions");
  assert.deepEqual(actions.slice(0, 4), [{ type: "pointerMove", duration: 2, origin: "viewport", x: 160, y: 135 }, { type: "pause", duration: 1 }, { type: "pointerDown", button: 0 }, { type: "pause", duration: 500 }]);
  assert.equal(actions.filter((action) => action.type === "pointerMove").length, 31);
  assert.deepEqual(actions.slice(-3), [{ type: "pointerMove", duration: 20, origin: "viewport", x: 220, y: 270 }, { type: "pause", duration: 1 }, { type: "pointerUp", button: 0 }]);

  // The holds the conformance cases asked for on ci-macos, where the moves' offsets clashed.
  for (const hold of [150, 200]) assert.deepEqual(await driver.drag({ from: { handle: save.handle }, to: { handle: items.handle }, hold_ms: hold }), { via: "hid", moves: 30 });

  assert.deepEqual(await driver.drag({ from: { handle: save.handle }, to: { point: { x: 150, y: 200 } }, steps: 4 }), { via: "hid", moves: 4 });
  const [, [{ actions: stepped }]] = world.executed.findLast(([method]) => method === "actions");
  assert.deepEqual(stepped.filter((action) => action.type === "pointerMove").map(({ x, y }) => [x, y]), [[160, 135], [158, 151], [155, 168], [153, 184], [150, 200]]);
});

test("a scroll by points or lines answers how far the content moved; an edge scroll scrolls until it stops", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [items] = (await driver.find({ test_id: "items" })).elements;
  // The content: rows 1 to 10 at 20 points each, offset by how far it was scrolled, bounded.
  let offset = 0;
  const rows = () =>
    Array.from({ length: 10 }, (_each, index) => `<XCUIElementTypeStaticText identifier="" value="Row ${index + 1}" enabled="true" x="120" y="${220 + index * 20 - offset}" width="200" height="20"/>`).join("");
  const render = () => {
    world.source = SOURCE.replace(/<XCUIElementTypeScrollView([^>]*)>[\s\S]*<\/XCUIElementTypeScrollView>/, `<XCUIElementTypeScrollView$1>${rows()}</XCUIElementTypeScrollView>`);
  };
  render();
  world.answers["macos: scroll"] = ({ deltaY }) => {
    offset = Math.min(Math.max(offset - deltaY, 0), 100);
    render();
  };

  assert.deepEqual(await driver.scroll({ target: { handle: items.handle }, y: 30 }), { moved: { x: 0, y: 30 } });
  assert.deepEqual(world.executed.findLast(([method]) => method === "macos: scroll")[1], { x: 220, y: 270, deltaX: -0, deltaY: -30 });
  assert.deepEqual(await driver.scroll({ target: { point: { x: 150, y: 250 } }, lines: 2 }), { moved: { x: 0, y: 32 } });

  const bottom = await driver.scroll({ target: { point: { x: 150, y: 250 } }, to: "bottom" });
  assert.deepEqual([bottom.at_edge, bottom.scroll_area, bottom.visible], [true, { x: 120, y: 220, width: 200, height: 100 }, { first: "Row 6", last: "Row 10" }]);
  assert.ok(bottom.rounds >= 2 && bottom.rounds < 40);
  const top = await driver.scroll({ target: { handle: items.handle }, to: "top" });
  assert.deepEqual([top.at_edge, top.visible.first], [true, "Row 1"]);

  await assert.rejects(driver.scroll({ target: { point: { x: 5, y: 5 } }, to: "top" }), (error) => error.code === "not_found");
});

test("a drag to a point off the app's windows is refused and sends nothing", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  const sent = world.executed.length;

  await assert.rejects(driver.drag({ from: { handle: save.handle }, to: { point: { x: 1, y: 2 } } }), (error) => error.code === "not_found");
  assert.deepEqual(world.executed.slice(sent).map(([method]) => method), ["macos: listWindows"], "only the windows were asked for: no pointer action was sent");
});

test("look with crop keeps the region at full resolution, its frame in screen points", async () => {
  const { driver, evidenceDirectory, world } = await fixture();
  await driver.start({ target });
  const rows = Array.from({ length: 20 }, () => Buffer.alloc(40 * 3, 200));
  world.picture = encodePng({ width: 40, height: 20, colour: 2, rows });
  world.screenPoints = 20;

  const { picture, width, height } = await driver.look({ crop: { x: 2, y: 1, width: 5, height: 4 }, depth: 1 });
  assert.deepEqual([width, height], [10, 8], "40 pixels over a 20-point screen: 2 pixels a point");
  assert.deepEqual(pngSize(await readFile(join(evidenceDirectory, picture))), { width: 10, height: 8 });
});

test("requests answers what the app logged under its QA root that no earlier call returned, oldest first", async () => {
  const { driver } = await fixture();
  const root = await mkdtemp(join(tmpdir(), "macos-appium-qa-root-"));
  await writeFile(join(root, "moves.jsonl"), JSON.stringify({ at: "2026-01-01T00:00:00Z", method: "POST", path: "/old", body: {} }) + "\n");
  await driver.start({ target: { ...reportingTarget, environment: { FIXTURE_QA_FOLDER: root } } });

  await writeFile(join(root, "reads.jsonl"), JSON.stringify({ at: "2026-01-01T00:00:02Z", method: "GET", path: "/api/items", query: "page=1", status: 200 }) + "\n");
  await appendFile(join(root, "moves.jsonl"), JSON.stringify({ at: "2026-01-01T00:00:01Z", method: "POST", path: "/api/items", body: { name: "a" } }) + "\n");

  assert.deepEqual(await driver.requests({ method: "get" }), {
    requests: [{ method: "GET", url: "/api/items?page=1", status: 200, duration_ms: null, at: "2026-01-01T00:00:02Z" }],
    dropped: 0,
    root: 1,
  });
  assert.deepEqual((await driver.requests({ path: "/api/other" })).requests, [], "a path matches the logged path whole");
  assert.deepEqual((await driver.requests({})).requests, [{ method: "POST", url: "/api/items", status: null, duration_ms: null, at: "2026-01-01T00:00:01Z", body: { name: "a" } }]);
  assert.deepEqual((await driver.requests({})).requests, [], "each request is returned once");
});

test("requests keeps the last 500 that match, counting the older ones dropped, and reads the root asked for", async () => {
  const { driver } = await fixture();
  const first = await mkdtemp(join(tmpdir(), "macos-appium-qa-root-"));
  await driver.start({ target: { ...reportingTarget, environment: { FIXTURE_QA_FOLDER: first } } });
  const lines = Array.from({ length: 503 }, (_each, index) => JSON.stringify({ at: `2026-01-01T00:${String(Math.floor(index / 60)).padStart(2, "0")}:${String(index % 60).padStart(2, "0")}Z`, method: "POST", path: `/n/${index}`, body: {} }));
  await writeFile(join(first, "moves.jsonl"), lines.join("\n") + "\n");
  await driver.start({ target: reportingTarget });

  assert.deepEqual(await driver.requests({}), { requests: [], dropped: 0, root: 2 }, "the last start's root by default");
  const { requests, dropped, root } = await driver.requests({ root: 1 });
  assert.deepEqual([requests.length, dropped, root, requests[0].url, requests.at(-1).url], [500, 3, 1, "/n/3", "/n/502"]);
  await assert.rejects(driver.requests({ root: 3 }), (error) => error.code === "invalid_params");
});

test("install copies the build's app, registers it, and relaunches the app from that copy; close unregisters it", async () => {
  const { driver, world } = await fixture();
  const builds = await mkdtemp(join(tmpdir(), "macos-appium-builds-"));
  await mkdir(join(builds, "release-pair", "1", "QaFixture.app"), { recursive: true });
  await driver.start({ target: { ...target, builds: { main: join(builds, "release-pair") } } });

  assert.deepEqual(await driver.install({ build: "main" }), { installed: "main" });
  const copied = world.ran.find(([file]) => file === "/usr/bin/ditto");
  assert.equal(copied[1], join(builds, "release-pair", "1", "QaFixture.app"));
  assert.ok(world.ran.some(([file, flag, path]) => file.endsWith("/lsregister") && flag === "-f" && path === copied[2]));
  const [, launched] = world.executed.findLast(([method]) => method === "macos: launchApp");
  assert.equal(launched.path, copied[2]);
  assert.equal(launched.bundleId, undefined);

  await assert.rejects(driver.install({ build: "other" }), (error) => error.code === "invalid_params");
  await assert.rejects(driver.install({ build: "main", feed: "feed" }), (error) => error.code === "invalid_params", "a target without update names no updater to feed");

  await driver.close();
  assert.ok(
    world.ran.some(([file, flag, path]) => file.endsWith("/lsregister") && flag === "-u" && path === copied[2]),
    "close unregisters the copy, so no later launch by bundle id picks it",
  );
});

test("install with a feed serves the update to the app's updater; relaunch follows the update helper's ask", async () => {
  const { driver, world } = await fixture();
  const builds = await mkdtemp(join(tmpdir(), "macos-appium-builds-"));
  await mkdir(join(builds, "pair", "1", "QaFixture.app"), { recursive: true });
  await mkdir(join(builds, "pair", "feed"), { recursive: true });
  await writeFile(join(builds, "pair", "manifest.json"), JSON.stringify({ n: { version: "1.0", build: "1" } }));
  await writeFile(join(builds, "pair", "feed", "version.json"), JSON.stringify({ version: "2.0", build: 2 }));
  await writeFile(join(builds, "pair", "feed", "QaFixture-2.0.zip"), "zip");
  const update = { feed_url_env: "QA_FIXTURE_UPDATE_URL", relaunch_env: "QA_FIXTURE_UPDATE_OPEN" };
  await driver.start({ target: { ...target, update, builds: { pair: join(builds, "pair"), feed: join(builds, "pair", "feed") } } });

  const installed = await driver.install({ build: "pair", feed: "feed" });
  assert.equal(installed.feed.mode, "publish");
  const [, launched] = world.executed.findLast(([method]) => method === "macos: launchApp");
  assert.equal(launched.environment.QA_FIXTURE_UPDATE_URL, installed.feed.url);
  const standIn = launched.environment.QA_FIXTURE_UPDATE_OPEN;

  const latest = await (await fetch(installed.feed.url)).json();
  assert.equal(latest.tag_name, "v2.0");
  assert.equal(await (await fetch(latest.assets.find((asset) => asset.name === "QaFixture-2.0.zip").browser_download_url)).text(), "zip");
  assert.equal((await driver.update_feed({ mode: "none" })).mode, "none");
  assert.equal((await (await fetch(installed.feed.url)).json()).tag_name, "v1.0");
  await driver.update_feed({ mode: "forbidden" });
  assert.equal((await fetch(installed.feed.url)).status, 403);
  const { requests } = await driver.update_feed({});
  assert.deepEqual(requests.map(({ path, status }) => [path, status]), [["/releases/latest", 200], ["/QaFixture-2.0.zip", 200], ["/releases/latest", 200], ["/releases/latest", 403]]);

  await assert.rejects(driver.relaunch({ follow_update: true, wait_seconds: 1 }), (error) => error.code === "timeout");
  const { execFile } = await import("node:child_process");
  await new Promise((resolve, reject) => execFile(standIn, ["/tmp/updated/QaFixture.app"], { env: {} }, (error) => (error ? reject(error) : resolve())));
  world.toolAnswers = { "/usr/bin/plutil": (args) => ({ CFBundleIdentifier: target.bundle_id, CFBundleShortVersionString: "2.0", CFBundleVersion: "2" })[args[1]] };
  world.alive = false;
  assert.deepEqual(await driver.relaunch({ follow_update: true, wait_seconds: 2 }), { state: "running", app: "/tmp/updated/QaFixture.app", version: "2.0", build: "2" });
  assert.equal(world.executed.findLast(([method]) => method === "macos: launchApp")[1].path, "/tmp/updated/QaFixture.app");

  await driver.close();
  await assert.rejects(fetch(installed.feed.url), "the feed stops with the session");
});

test("a catalog entry relaunches the app with the catalog's arguments filled; catalog_list runs the gallery", async () => {
  const { driver, world } = await fixture();
  const catalog = { kind: "gallery", launch_arguments: ["--open", "{component}", "--variation", "{state}"] };
  await driver.start({ target: { ...target, catalog } });
  world.toolAnswers = { "/Applications/QaFixture.app/Contents/MacOS/QaFixture": () => JSON.stringify({ entries: [{ id: "Button", variations: ["pressed", "idle"] }] }) };

  assert.deepEqual(await driver.open({ component: "Button", state: "pressed" }), {});
  const [, launched] = world.executed.findLast(([method]) => method === "macos: launchApp");
  assert.deepEqual(launched.arguments, [...target.launch_arguments, "--open", "Button", "--variation", "pressed"]);

  assert.deepEqual(await driver.catalog_list({}), { entries: [{ component: "Button", states: ["pressed", "idle"] }] });
  assert.deepEqual(world.ran.at(-1), ["/Applications/QaFixture.app/Contents/MacOS/QaFixture", "--entries"]);
});

test("catalog_draw runs the gallery with the draw arguments into a new folder and answers its pictures", async () => {
  const { driver, world, evidenceDirectory } = await fixture();
  const catalog = { kind: "gallery", launch_arguments: ["--open", "{component}"], draw_arguments: ["--shot", "{component}", "--variation", "{state}", "--width", "{width}", "--appearance", "{appearance}", "--out", "{out}"] };
  await driver.start({ target: { ...target, catalog } });
  world.toolAnswers = {
    "/Applications/QaFixture.app/Contents/MacOS/QaFixture": async (args) => {
      const out = args[args.indexOf("--out") + 1];
      await writeFile(join(out, "Button-pressed-light.png"), "png");
      return "";
    },
  };

  const { pictures } = await driver.catalog_draw({ component: "Button", state: "pressed", appearance: "dark" });
  assert.equal(pictures.length, 1);
  assert.equal(await readFile(join(evidenceDirectory, pictures[0]), "utf8"), "png");
  const ran = world.ran.at(-1);
  assert.deepEqual(ran.slice(1, 7), ["--shot", "Button", "--variation", "pressed", "--appearance", "dark"], "no width given: --width is left out");

  world.toolAnswers = {};
  await assert.rejects(driver.catalog_draw({ component: "Nope", state: "x" }), (error) => error.code === "not_found");

  // A gallery exits non-zero on an entry it does not have, as the QA fixture's did on ci-macos.
  const listedOnlyButton = JSON.stringify({ entries: [{ id: "Button", variations: ["pressed"] }] });
  world.toolAnswers = {
    "/Applications/QaFixture.app/Contents/MacOS/QaFixture": async (args) => {
      if (args[0] === "--entries") return listedOnlyButton;
      throw Object.assign(new Error("exit 1"), { stderr: "no such component" });
    },
  };
  await assert.rejects(driver.catalog_draw({ component: "Nope", state: "x" }), (error) => error.code === "not_found");
  await assert.rejects(driver.catalog_draw({ component: "Button", state: "pressed" }), (error) => error.code === "adapter_fault", "a listed entry it fails to draw is the gallery's fault");
});

test("a target without a catalog has none to list or open", async () => {
  const { driver } = await fixture();
  await driver.start({ target });
  await assert.rejects(driver.catalog_list({}), (error) => error.code === "not_found");
  await assert.rejects(driver.open({ component: "Button", state: "pressed" }), (error) => error.code === "not_found");
});

test("sample keeps the report under the evidence directory; close stops the servers", async () => {
  const { driver, world, evidenceDirectory } = await fixture();
  await driver.start({ target });

  const { report } = await driver.sample({ seconds: 1 });
  assert.deepEqual(world.ran[0], ["/usr/bin/sample", "4242", "1", "-file", join(evidenceDirectory, report)]);

  await driver.close();
  assert.equal(world.stopped, 1);
});
