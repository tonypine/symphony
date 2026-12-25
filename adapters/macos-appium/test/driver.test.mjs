import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { appendFile, mkdir, mkdtemp, readFile, readdir, rename, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { createDriver, pngSize } from "../lib/driver.mjs";
import { awaitShown } from "../lib/app_requests.mjs";
import { AdapterError } from "../lib/errors.mjs";
import { checkScreenCapture, startedEarly } from "../lib/host.mjs";
import { encodePng } from "../lib/png.mjs";
import { FIND_LIMIT } from "../lib/protocol.mjs";
import { flatten, frameOf, nodeAt, parseSource } from "../lib/source_model.mjs";
import { createSystemAppearance } from "../lib/system_appearance.mjs";
import { SOURCE } from "./source_model.test.mjs";

const ELEMENT_KEY = "element-6066-11e4-a52e-4f735466cecf";
const BUTTON = "/XCUIElementTypeApplication[1]/XCUIElementTypeWindow[@identifier=\"main\"][1]/XCUIElementTypeButton[1]";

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
  return node ? { [ELEMENT_KEY]: idOfNode(world, node) } : { error: "no such element", message: `unable to find an element using 'xpath', value '${query}'` };
}

// A node's element id: a new one each time the app built its element again (world.rebuilt, by path).
function idOfNode(world, node) {
  const rebuilt = world.rebuilt[node.path];
  return rebuilt ? `id:${node.path}#${rebuilt}` : `id:${node.path}`;
}

// The element an id stands for, as WebDriverAgentMac resolves a cached element: gone from the view,
// or built again, it is stale, in the words ci-macos answered.
function elementNode(world, elementId) {
  const node = nodeAt(parseSource(world.source), elementId.replace(/^id:/, "").replace(/#\d+$/, ""));
  if (!node || idOfNode(world, node) !== elementId) {
    throw new Error(`The element ""save" Button" identified by "${elementId}" is not present on the current view (No matches found for Identity Binding). Make sure the current view is the expected one`);
  }
  return node;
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
      if (args.elementId) elementNode(world, args.elementId);
      world.executed.push([method, args]);
      if (world.hang) return new Promise(() => {});
      return world.answers[method]?.(args) ?? null;
    },
    performActions: async (actions) => {
      for (const source of actions) refuseAsXCTest(source.actions);
      world.executed.push(["actions", actions]);
      world.answers.actions?.(actions);
    },
    elementSendKeys: async (elementId, text) => world.executed.push(["send keys", { elementId, text }]),
    releaseActions: async () => world.executed.push(["release actions"]),
    findElement: async (using, query) => {
      world.elementFinds.push([using, query]);
      return using === "class name" ? { [ELEMENT_KEY]: `id:${parseSource(world.source).path}` } : findByXPath(world, query);
    },
    findElements: async () => (world.hang ? new Promise(() => {}) : []),
    getElementAttribute: async (elementId, name) => {
      world.elementReads += 1;
      return elementNode(world, elementId).attributes[name] ?? null;
    },
    takeScreenshot: async () => (world.picture ?? png(2880, 1800)).toString("base64"),
    deleteSession: async () => world.ended.push(true),
  };
}

async function fixture({ windows = null, recordedGrants = { "screen-capture": true }, actionTimeoutMs = 200, callBudgetMs = 20_000, changeWaitMs = 5, edgeRestMs = 5, reportedWithinMs = 150 } = {}) {
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "macos-appium-evidence-"));
  const crashReports = await mkdtemp(join(tmpdir(), "macos-appium-crashes-"));
  const previousAppearanceFile = join(await mkdtemp(join(tmpdir(), "macos-appium-appearance-")), "appearance.json");
  // lookups are the host's app lookups, each [name, bundle id, options]; appPidFails makes appPid's
  // listing fail as host.appPid does, with an environment_fault.
  const world = { lookups: [], source: SOURCE, executed: [], ended: [], sessions: [], killed: [], ran: [], elementFinds: [], rebuilt: {}, sourceReads: 0, elementReads: 0, alive: true, hang: false, serversStarted: 0, stopped: 0, instances: [] };
  world.answers = { "macos: listWindows": () => windows ?? [{ isMain: true, rect: frameOf(flatten(parseSource(world.source)).find((node) => node.type === "Window")) }], "macos: launchApp": () => void (world.alive = true), "macos: adjustWindow": (args) => ({ rect: { x: 0, y: 0, width: args.width, height: args.height } }) };
  const host = {
    appPid: async (bundleId, options) => {
      world.lookups.push(["appPid", bundleId, options]);
      if (world.appPidFails) throw new AdapterError("environment_fault", `Launch Services did not list the running apps, so ${bundleId}'s pid is not known (lsappinfo: status 1)`);
      return 4242;
    },
    appPids: async (bundleId, options) => {
      world.lookups.push(["appPids", bundleId, options]);
      options?.stage?.("Launch Services did not list the running apps (lsappinfo: status 1); the app is taken for not running");
      return world.instances;
    },
    appInstances: async (bundleId, options) => {
      world.lookups.push(["appInstances", bundleId, options]);
      return world.instances.map((pid) => ({ pid, path: "/Applications/QaFixture.app" }));
    },
    processName: async () => "QaFixture",
    alive: () => world.alive,
    kill: (pid) => {
      world.killed.push(pid);
      world.alive = false;
      world.instances = world.instances.filter((each) => each !== pid || each === world.unkillable);
    },
    run: async (file, args, options) => {
      world.ran.push([file, ...args]);
      return world.toolAnswers?.[file]?.(args, options) ?? "";
    },
    executablePath: async () => world.executable ?? "/Applications/QaFixture.app/Contents/MacOS/QaFixture",
    screenWidthPoints: async () => {
      if (world.screenFails) throw new AdapterError("environment_fault", "the screen's width could not be read: no window server");
      return world.screenPoints ?? 1440;
    },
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
  const driver = createDriver({ servers, remote, evidenceDirectory, host, stage: (line) => stages.push(line), actionTimeoutMs, callBudgetMs, changeWaitMs, edgeRestMs, reportedWithinMs, previousAppearanceFile, crashReports, instancesEndMs: 50 });
  return { driver, world, stages, evidenceDirectory, crashReports, previousAppearanceFile };
}

// The fixture's QA root: a variable the adapter knows only from the target, never by name.
const qaRoot = { env: "FIXTURE_QA_FOLDER", element_report: "reports/{pid}.json", request_logs: ["moves.jsonl", "reads.jsonl"] };
const target = { bundle_id: "com.tonypine.symphony.qa-fixture", launch_arguments: ["-QaFixturePad", "conformance"] };
const reportingTarget = { ...target, qa_root: qaRoot };

test("start opens a Mac2 session on the prebuilt WebDriverAgentMac, launching the app with its arguments", async () => {
  const { driver, world } = await fixture();

  assert.deepEqual(await driver.start({ target }), { state: "running", appearance: "light" });
  assert.deepEqual(await driver.start({ target }), { state: "running", appearance: "light" });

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
  await assert.rejects(driver.look({ target: "screen", app_report: true }), (error) => error.code === "gap" && /names no element_report/.test(error.message));
  await assert.rejects(driver.requests({}), (error) => error.code === "gap" && /names no request_logs/.test(error.message));
  await driver.start({ target: { ...target, qa_root: { env: "FIXTURE_QA_FOLDER" } } });
  await assert.rejects(driver.requests({}), (error) => error.code === "gap", "a QA root with no request logs has none to read");
});

// The app's side of the QA root: its report, written as the app writes it after a change, and its answers to requests.
async function appWithQaRoot(qa_root) {
  const made = await fixture();
  const root = await mkdtemp(join(tmpdir(), "macos-appium-app-root-"));
  await mkdir(join(root, "reports"), { recursive: true });
  const report = (state, elements = []) => writeFile(join(root, "reports/4242.json"), JSON.stringify({ at: String(Math.random()), state, elements, windows: [] }));
  await writeFile(join(root, "open.json"), JSON.stringify({ id: 1, page: "left by an earlier start" }));
  await writeFile(join(root, "open.json.shown"), JSON.stringify({ id: 1, shown: true }));
  await made.driver.start({ target: { ...target, qa_root: { ...qaRoot, ...qa_root }, environment: { [qaRoot.env]: root } } });
  return { ...made, root, report };
}

test("an app that reads its requests from a file is asked through it, and what it answers is the call's answer", async () => {
  const { driver, world, root } = await appWithQaRoot({ open_request: "open.json" });
  const file = join(root, "open.json");
  // The app answers one look at a time: two at once would both move the same answer.
  const opening = async (answer) => {
    let open = true;
    const answering = (async () => {
      for (; open; await new Promise((resolve) => setTimeout(resolve, 20))) {
        const request = await readFile(file, "utf8").then(JSON.parse, () => null);
        if (!request) continue;
        await writeFile(`${file}.answer`, JSON.stringify(answer(request)));
        await rename(`${file}.answer`, `${file}.shown`);
      }
    })();
    try {
      return await driver.open({ request: { page: "tickets", ticket: "TP-1" } });
    } finally {
      open = false;
      await answering;
    }
  };

  assert.deepEqual(await opening(({ id }) => ({ id, shown: true })), {}, "the earlier start's answer is not this request's");
  assert.deepEqual(JSON.parse(await readFile(file, "utf8")), { page: "tickets", ticket: "TP-1", id: 1 });
  await assert.rejects(opening(({ id }) => ({ id, not_found: "no page is named tickets" })), (error) => error.code === "not_found" && error.message === "no page is named tickets");
  assert.equal(world.executed.some(([method]) => method === "macos: deepLink"), false);

  const { driver: asksNothing } = await appWithQaRoot({});
  await assert.rejects(asksNothing.open({ request: { page: "tickets" } }), (error) => error.code === "gap" && /names no open_request/.test(error.message));
});

test("status says the report's own state, and an action whether the screen changed, with or without a report", async () => {
  const { driver, world, report } = await appWithQaRoot({});
  assert.deepEqual(await driver.status(), { state: "running" }, "the app wrote no report yet");
  await report({ page: "home", ticket: null, selected: ["sidebar-home"] });
  assert.deepEqual(await driver.status(), { state: "running", report: { page: "home", ticket: null } });

  const changing = setTimeout(() => {
    world.picture = png(2880, 1801);
    report({ page: "tickets" });
  }, 30);
  assert.deepEqual(await driver.click({ target: { point: { x: 10, y: 10 } } }), { changed: true });
  clearTimeout(changing);
  assert.deepEqual(await driver.key({ key: "Escape" }), { changed: false });
  assert.deepEqual(await driver.type({ text: "" }), { changed: false });

  const { driver: silent } = await fixture();
  await silent.start({ target });
  assert.deepEqual(await silent.status(), { state: "running" });
  assert.deepEqual(await silent.click({ target: { point: { x: 10, y: 10 } } }), { changed: false });
});

test("a click that quits the app is done, and says nothing of the screen", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  world.answers["macos: click"] = () => {
    world.alive = false;
    return null;
  };
  assert.deepEqual(await driver.click({ target: { point: { x: 10, y: 10 } } }), {});
});

test("a request of an earlier launch is gone before the app starts again", async () => {
  const { driver, root } = await appWithQaRoot({ open_request: "open.json" });
  const file = join(root, "open.json");
  await writeFile(file, JSON.stringify({ id: 1, page: "audit" }));
  await writeFile(`${file}.shown`, JSON.stringify({ id: 1, shown: true }));
  await driver.relaunch({});
  await assert.rejects(readFile(file), { code: "ENOENT" });
  await assert.rejects(readFile(`${file}.shown`), { code: "ENOENT" });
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

test("a copy that outlives its KILL is an error naming it, at a stop and at a start", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  world.instances = [1600];
  world.unkillable = 1600;
  const named = (error) => error.code === "adapter_fault" && error.detail === `${target.bundle_id} is still running 0.05 s after it was killed (pid 1600)`;
  await assert.rejects(driver.stop(), named);
  await assert.rejects(driver.start({ target }), named);
});

// The lookups that read a failed listing as "not running" say so, through the driver's stage, once a
// session for each distinct failure, however often they poll; the pid lookup fails instead, as an
// environment_fault, never as the app gone.
test("host app lookups say a failed listing once a session through the driver's stage, and a pid not known is an environment_fault", async () => {
  const { driver, world, stages } = await fixture();
  world.instances = [1467];
  await driver.start({ target });
  await driver.stop();
  const names = world.lookups.map(([name]) => name);
  assert.ok(names.includes("appPids") && names.includes("appInstances") && names.includes("appPid"), names.join(" "));
  for (const [name, bundleId, options] of world.lookups) {
    assert.equal(bundleId, target.bundle_id);
    if (name !== "appPid") assert.equal(typeof options?.stage, "function", `${name} is given the driver's stage`);
  }
  assert.ok(names.filter((name) => name === "appPids").length > 1, "the listing was polled more than once");
  assert.equal(stages.filter((line) => line.startsWith("Launch Services did not list")).length, 1, "said once a session");

  const failing = await fixture();
  failing.world.appPidFails = true;
  await assert.rejects(failing.driver.start({ target }), (error) => error.code === "environment_fault" && /pid is not known/.test(error.detail));
});

test("a target naming its executable runs only as that program, never as the app whose bundle it is launched through", async () => {
  const gallery = { ...target, executable: "Contents/Helpers/SymphonyGallery" };
  const { driver, world } = await fixture();

  await assert.rejects(driver.start({ target: gallery }), (error) => error.code === "app_crashed" && /not Contents\/Helpers\/SymphonyGallery/.test(error.message));
  assert.deepEqual(world.killed, [4242], "the app that started in its place is ended");

  world.executable = "/Applications/QaFixture.app/Contents/Helpers/SymphonyGallery";
  assert.deepEqual(await driver.start({ target: gallery }), { state: "running", appearance: "light" });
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

// On ci-macos a sidebar row rebuilt by its page's change was clicked four times by the id of the
// element it had been: each click missed, though a find before it matched the row.
test("an element the app builds again is acted on as it is now, by its old handle and by a new find", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  await driver.click({ target: { handle: save.handle } });

  world.rebuilt[BUTTON] = 1;
  await driver.click({ target: { handle: save.handle } });
  assert.deepEqual(world.executed.at(-1), ["macos: click", { elementId: `id:${BUTTON}#1` }]);
  world.rebuilt[BUTTON] = 2;
  const [found] = (await driver.find({ test_id: "save" })).elements;
  await driver.hover({ target: { handle: found.handle } });
  assert.deepEqual(world.executed.at(-1), ["macos: hover", { elementId: `id:${BUTTON}#2` }]);

  // Built again between the action's find and the action.
  world.answers["macos: click"] = () => {
    world.rebuilt[BUTTON] = 3;
    elementNode(world, `id:${BUTTON}#2`);
  };
  await assert.rejects(driver.click({ target: { handle: found.handle } }), (error) => error.code === "stale" && /Identity Binding/.test(error.message));
});

test("a find describes the first FIND_LIMIT elements one page source matched, and says more matched", async () => {
  const { driver, world, stages } = await fixture();
  const lines = Array.from({ length: 40 }, (_, index) => `<XCUIElementTypeStaticText identifier="" label="Line ${index + 1}" value="Line ${index + 1}" enabled="true" x="120" y="240" width="200" height="20"/>`);
  world.source = SOURCE.replace("</XCUIElementTypeScrollView>", `${lines.join("\n")}</XCUIElementTypeScrollView>`);
  await driver.start({ target });
  const [items] = (await driver.find({ test_id: "items" })).elements;
  const [sourcesBefore, readsBefore] = [world.sourceReads, world.elementReads];

  const found = await driver.find({ role: "text", within: items.handle });
  assert.equal(found.elements.length, FIND_LIMIT);
  assert.equal(found.more, true);
  assert.equal(found.elements[0].name, "Item 1");
  assert.equal(world.sourceReads - sourcesBefore, 1, "a find reads one page source");
  assert.equal(world.elementReads - readsBefore, 0, "and no element's attribute");
  assert.deepEqual(world.elementFinds, [], "nor finds an element id: no action needed one");
  assert.match(stages.at(-1), /^find: 42 matched in one page source in \d+ ms$/);
  assert.equal((await driver.find({ test_id: "items" })).more, undefined);
});

test("a find and a look agree on what shows: a row scrolled out of its list is found, not visible", async () => {
  const { driver } = await fixture();
  await driver.start({ target });
  const [hidden] = (await driver.find({ name: "Item 30 & more" })).elements;
  const shown = (await driver.look({ target: "screen" })).tree.children[0].children.at(-1).children.at(-1);
  assert.equal(shown.handle, hidden.handle, "the look's node is the found element");
  assert.deepEqual(shown.states, hidden.states);
  assert.deepEqual(hidden.states, ["enabled", "out_of_view"], "a scroll of its list brings it into view");
});

test("a find within an element matches only below it, and a handle found is read from the page source", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });

  const [items] = (await driver.find({ test_id: "items" })).elements;
  const found = await driver.find({ name: "Item 1", within: items.handle });
  assert.deepEqual(found.elements.map((each) => [each.role, each.name, each.text]), [["text", "Item 1", "Item 1"]]);
  await assert.rejects(driver.find({ name: "Save", within: items.handle }), (error) => error.code === "not_found");

  const [status] = (await driver.find({ test_id: "status" })).elements;
  world.source = SOURCE.replace('value="Ready"', 'value="Saved"');
  assert.equal((await driver.read({ handle: status.handle })).element.text, "Saved");
  assert.equal(world.elementReads, 0, "a read reads no element's attribute");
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
  const [save, status] = (await driver.look({ target: "screen" })).tree.children[0].children;
  assert.deepEqual([save.test_id, status.test_id], ["save", "status"]);

  await driver.click({ target: { handle: save.handle } });
  assert.deepEqual(world.executed.at(-1), ["macos: click", { elementId: `id:${BUTTON}` }]);

  world.source = SOURCE.replace('identifier="status"', 'identifier="state"');
  await assert.rejects(driver.click({ target: { handle: status.handle } }), (error) => error.code === "stale");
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
      ["macos: click", "id:/XCUIElementTypeApplication[1]/XCUIElementTypeWindow[@identifier=\"main\"][1]/XCUIElementTypeTextField[1]"],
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
  assert.deepEqual([args.x, args.y], [220, 270], "at the scroll area's centre");
  assert.deepEqual(world.executed.at(-2), ["macos: hover", { x: 220, y: 270 }], "the pointer is put there first");
  assert.ok(args.deltaY < 0, "content below is revealed by a negative delta");
  assert.deepEqual(world.elementFinds, [], "no element id was needed");
  assert.ok((await driver.read({ handle: last.handle })).element.states.includes("visible"));
});

test("a scroll with no target scrolls the area at the middle of the app's window", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  await assert.rejects(driver.scroll({ by: { y: 40 } }), (error) => error.code === "not_found" && /no scroll area is at 400, 300/.test(error.detail));

  world.source = SOURCE.replace('x="120" y="220" width="200" height="100"', 'x="120" y="220" width="500" height="200"');
  world.executed = [];
  await driver.scroll({ by: { y: 40 } });
  assert.deepEqual(world.executed, [["macos: hover", { x: 400, y: 300 }], ["macos: scroll", { x: 400, y: 300, deltaX: -0, deltaY: -40 }]]);

  world.source = SOURCE.replace(/<XCUIElementTypeWindow[\s\S]*<\/XCUIElementTypeWindow>/, "");
  await assert.rejects(driver.scroll({ to: "bottom" }), (error) => error.code === "not_found" && /shows no window/.test(error.detail));
});

test("look keeps the screen under the evidence directory and merges the app's report when asked", async () => {
  const { driver, world, evidenceDirectory } = await fixture();
  await driver.start({ target: reportingTarget });
  const root = world.sessions[0].capabilities["appium:environment"].FIXTURE_QA_FOLDER;
  await mkdir(join(root, "reports"), { recursive: true });
  await writeFile(join(root, "reports", "4242.json"), JSON.stringify({ version: 1, elements: [{ name: "queue-row-TP-1", frame: { x: 10, y: 20, w: 100, h: 40 }, visible: true, selected: true, focused: false }] }));

  const plain = await driver.look({ target: "screen" });
  assert.deepEqual(plain.picture_size, { width: 2880, height: 1800 });
  assert.deepEqual(pngSize(await readFile(join(evidenceDirectory, plain.picture))), { width: 2880, height: 1800 });

  const merged = await driver.look({ target: "screen", app_report: true });
  const reported = merged.tree.children.at(-1);
  assert.deepEqual([reported.name, reported.test_id, reported.states, reported.frame], ["queue-row-TP-1", "queue-row-TP-1", ["enabled", "selected", "visible"], { x: 10, y: 20, width: 100, height: 40 }]);
  await driver.click({ target: { handle: reported.handle } });
  assert.deepEqual(world.executed.at(-1), ["macos: click", { x: 60, y: 40 }]);

  const within = await driver.look({ target: "screen", within: (await driver.find({ test_id: "items" })).elements[0].handle, depth: 1 });
  assert.equal(within.tree.role, "list");
  assert.equal(within.tree.children, undefined);
});

test("a missing element report is not_found", async () => {
  const { driver } = await fixture();
  await driver.start({ target: reportingTarget });
  await assert.rejects(driver.look({ target: "screen", app_report: true }), (error) => error.code === "not_found");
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

// On ci-macos WebDriverAgentMac refused a click 2 to 3 s after it was asked.
test("an action refused late is its caller's error, and one answered late is done", async () => {
  const { driver, world } = await fixture({ actionTimeoutMs: 5_000 });
  await driver.start({ target });
  const at = { point: { x: 1, y: 1 } };
  const late = (answer) => () => new Promise((resolve, reject) => setTimeout(() => answer(resolve, reject), 600));
  const acts = {
    "macos: click": [() => driver.click({ target: at }), () => driver.type({ target: at, text: "a" })],
    "macos: rightClick": [() => driver.click({ target: at, button: "right" }), () => driver.context_menu({ target: at })],
    "macos: doubleClick": [() => driver.click({ target: at, count: 2 })],
    "macos: hover": [() => driver.hover({ target: at })],
    "macos: keys": [() => driver.key({ key: "Tab" })],
  };

  for (const [method, actions] of Object.entries(acts)) {
    world.answers[method] = late((_resolve, reject) => reject(new Error(`${method} was refused`)));
    await Promise.all(actions.map((act) => assert.rejects(act(), (error) => error.message === `${method} was refused`)));
  }
  world.answers["macos: click"] = late((resolve) => resolve(null));
  assert.deepEqual(await driver.click({ target: at }), { changed: false });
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
  await assert.rejects(driver.look({ target: "screen" }), (error) => error.code === "app_crashed");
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
      if (verb === "read") return world.globalStyle === null ? Promise.reject(Object.assign(new Error("does not exist"), { code: 1 })) : `${world.globalStyle}\n`;
      if (verb === "write") world.globalStyle = value;
      if (verb === "delete") world.globalStyle = null;
      return "";
    },
    "/usr/bin/osascript": async ([, , , script]) => {
      if (world.themeFails) throw new Error("SkyLight cannot be loaded");
      if (/SLSGetAppearanceThemeLegacy/.test(script)) return `${world.darkTheme}\n`;
      world.darkTheme = /SLSSetAppearanceThemeLegacy\(true\)/.test(script);
      world.themeChanges += 1;
      return "";
    },
  };
}

const starts = (world) => world.sessions.length + world.executed.filter(([method]) => method === "macos: launchApp").length;

test("appearance switches the desktop under the running app, which keeps its process; stop puts the user's back", async () => {
  const { driver, world } = await fixture();
  globalDefaults(world, null);
  await driver.start({ target });

  assert.deepEqual(await driver.appearance({ mode: "dark" }), { mode: "dark", was: "light" });
  assert.deepEqual([world.globalStyle, world.darkTheme], ["Dark", true]);
  assert.deepEqual(await driver.appearance({ mode: "dark" }), { mode: "dark", was: "dark" });
  assert.equal(world.themeChanges, 1, "the one it has is left as it is");
  assert.deepEqual([starts(world), world.killed], [1, []], "the app is the one that was started");

  await driver.stop();
  assert.deepEqual([world.globalStyle, world.darkTheme], [null, false]);
});

test("start opens the app in the appearance asked for, told to no app, and stop puts back the user's dark one", async () => {
  const { driver, world } = await fixture();
  globalDefaults(world, "Dark");
  await driver.start({ target, appearance: "light" });

  assert.deepEqual([world.globalStyle, world.darkTheme], [null, false]);
  const { "appium:arguments": launched, "appium:environment": environment } = world.sessions[0].capabilities;
  assert.deepEqual([launched, environment], [target.launch_arguments, {}]);
  await driver.stop();
  assert.deepEqual([world.globalStyle, world.darkTheme], ["Dark", true]);
});

test("an appearance that cannot be switched fails, and one not put back fails the stop by name", async () => {
  const { driver, world } = await fixture();
  globalDefaults(world, null);
  await driver.start({ target });
  await driver.appearance({ mode: "dark" });

  world.themeFails = true;
  await assert.rejects(driver.appearance({ mode: "light" }), (error) => error.code === "environment_fault" && /SkyLight cannot be loaded/.test(error.detail));
  world.themeFails = false;
  world.globalStyle = "Dark";
  const defaults = world.toolAnswers["/usr/bin/defaults"];
  world.toolAnswers["/usr/bin/defaults"] = async (args) => (args[0] === "delete" ? "" : defaults(args));
  await assert.rejects(driver.stop(), (error) => error.code === "environment_fault" && /not put back to light: it is still dark/.test(error.detail));

  // What an app that stays running says is not lost beside it.
  world.instances = [77];
  world.unkillable = 77;
  await assert.rejects(driver.stop(), (error) => /still running.*pid 77.*not put back to light/s.test(error.detail));
  await assert.rejects(driver.close(), (error) => /not put back to light/.test(error.detail));
  assert.equal(world.stopped, 1, "the rest is closed first");
});

test("bin/end-app's look puts back what an adapter that was killed left, and says what it could not", async () => {
  const { driver, world, previousAppearanceFile } = await fixture();
  globalDefaults(world, null);
  const left = () => createSystemAppearance({ runTool: (file, args) => world.toolAnswers[file](args), previousAppearanceFile }).leftChanged();
  assert.equal(await left(), null);
  assert.equal(world.themeChanges, 0, "with nothing recorded the desktop is left alone");

  await driver.start({ target, appearance: "dark" });
  // The adapter is killed here: neither its stop nor its close runs.
  world.themeFails = true;
  assert.equal(await left(), "the desktop's appearance was not put back to light: the desktop's appearance theme could not be set: SkyLight cannot be loaded");
  world.themeFails = false;
  const osascript = world.toolAnswers["/usr/bin/osascript"];
  world.toolAnswers["/usr/bin/osascript"] = async (args) => (/SLSSet/.test(args[3]) ? "" : osascript(args));
  world.darkTheme = true;
  assert.equal(await left(), "the desktop's appearance was not put back to light: it is still dark", "the setting alone is not what apps draw");
  world.toolAnswers["/usr/bin/osascript"] = osascript;
  assert.equal(await left(), null);
  assert.deepEqual([world.globalStyle, world.darkTheme], [null, false]);
  await assert.rejects(readFile(previousAppearanceFile), (error) => error.code === "ENOENT");
});

test("a desktop whose appearance cannot be told is no answer", async () => {
  const { driver, world, previousAppearanceFile } = await fixture();
  globalDefaults(world, null);
  await driver.start({ target, appearance: "dark" });
  const defaults = world.toolAnswers["/usr/bin/defaults"];
  world.toolAnswers["/usr/bin/defaults"] = async (args) => (args[0] === "read" ? Promise.reject(new Error("timed out")) : defaults(args));
  const left = () => createSystemAppearance({ runTool: (file, args) => world.toolAnswers[file](args), previousAppearanceFile }).leftChanged();
  await assert.rejects(left(), (error) => error.detail === "the desktop's appearance could not be read: timed out");
});

// bin/end-app as the host runs it, a real process. With nothing it can read as a record it touches no desktop.
test("bin/end-app answers on stdout, and a record it cannot read is an error", async () => {
  const home = await mkdtemp(join(tmpdir(), "macos-end-app-"));
  const script = fileURLToPath(new URL("../bin/end-app", import.meta.url));
  const ended = () => new Promise((resolve) => execFile(script, ["{}"], { env: { HOME: home, PATH: process.env.PATH } }, (error, stdout, stderr) => resolve({ status: error?.code ?? 0, stdout, stderr })));
  assert.deepEqual(await ended(), { status: 0, stdout: '{"closed":true}\n', stderr: "" });
  const folder = join(home, "Library", "Application Support", "symphony-macos-appium");
  await mkdir(folder, { recursive: true });
  await writeFile(join(folder, "previous-appearance.json"), "torn");
  const unread = await ended();
  assert.equal(unread.status, 1);
  assert.match(unread.stderr, /^macos-appium: .*previous-appearance\.json does not read: .*JSON/);
});

test("start puts back the appearance an adapter that was killed left, and leaves one whose adapter still runs", async () => {
  const { driver, world, previousAppearanceFile } = await fixture();
  globalDefaults(world, "Dark");
  // The app's adapter of the same pass, which still runs.
  await writeFile(previousAppearanceFile, JSON.stringify({ style: null, adapter: 4242 }));
  assert.equal((await driver.start({ target })).appearance, "dark", "the desktop's own");
  assert.equal(world.globalStyle, "Dark");

  world.alive = false;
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
  assert.deepEqual(actions.slice(-4), [{ type: "pointerMove", duration: 20, origin: "viewport", x: 220, y: 270 }, { type: "pause", duration: 1 }, { type: "pause", duration: 500 }, { type: "pointerUp", button: 0 }]);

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

  assert.deepEqual(await driver.scroll({ target: { handle: items.handle }, by: { y: 30 } }), { moved: { x: 0, y: 30 } });
  assert.deepEqual(world.executed.findLast(([method]) => method === "macos: scroll")[1], { x: 220, y: 270, deltaX: -0, deltaY: -30 });
  assert.deepEqual(await driver.scroll({ target: { point: { x: 150, y: 250 } }, lines: 2 }), { moved: { x: 0, y: 32 } });

  const bottom = await driver.scroll({ target: { point: { x: 150, y: 250 } }, to: "bottom" });
  assert.deepEqual([bottom.at_edge, bottom.scroll_area, bottom.visible], [true, { x: 120, y: 220, width: 200, height: 100 }, { first: "Row 6", last: "Row 10" }]);
  assert.ok(bottom.rounds >= 2 && bottom.rounds < 40);
  const top = await driver.scroll({ target: { handle: items.handle }, to: "top" });
  assert.deepEqual([top.at_edge, top.visible.first], [true, "Row 1"]);

  await assert.rejects(driver.scroll({ target: { point: { x: 5, y: 5 } }, to: "top" }), (error) => error.code === "not_found");
});

// On a 4,000-element window XCTest answered a scroll of three lines before the app had drawn it, and
// moved said 0 while the content moved 48.
test("a scroll and a drag answer once the app has drawn them, and a heading that stays does not hide how far the rows moved", async () => {
  const { driver, world } = await fixture({ changeWaitMs: 400 });
  await driver.start({ target });
  const heading = '<XCUIElementTypeStaticText identifier="" value="Heading" enabled="true" x="120" y="220" width="200" height="20"/>';
  const render = (offset) => {
    const rows = Array.from({ length: 4 }, (_each, index) => `<XCUIElementTypeStaticText identifier="" value="Row ${index + 1}" enabled="true" x="120" y="${280 + index * 10 - offset}" width="200" height="10"/>`).join("");
    world.source = SOURCE.replace(/<XCUIElementTypeScrollView([^>]*)>[\s\S]*<\/XCUIElementTypeScrollView>/, `<XCUIElementTypeScrollView$1>${heading}${rows}</XCUIElementTypeScrollView>`);
  };
  render(0);
  world.answers["macos: scroll"] = () => void setTimeout(() => render(30), 50);
  assert.deepEqual(await driver.scroll({ target: { point: { x: 150, y: 250 } }, by: { y: 30 } }), { moved: { x: 0, y: 30 } });

  world.answers.actions = () => setTimeout(() => render(0), 50);
  await driver.drag({ from: { point: { x: 150, y: 250 } }, to: { point: { x: 150, y: 300 } } });
  assert.match(world.source, /Row 1" enabled="true" x="120" y="280"/, "the drop was drawn when the drag answered");
});

// On the QA VM, the Home queue of 1,246 rows: scrolling 3 pages at a time ran out of time at row 669.
test("an edge scroll drags the scroll bar's knob until the bar reads its end, past what the area loads as it is reached", async () => {
  const { driver, world } = await fixture({ changeWaitMs: 50, edgeRestMs: 200 });
  await driver.start({ target });
  let value = 0;
  let loads = 1;
  const render = () => {
    const bar = `<XCUIElementTypeScrollBar identifier="" value="${value}" enabled="true" x="305" y="220" width="15" height="100"><XCUIElementTypeValueIndicator identifier="" value="${value}" enabled="false" x="307" y="${222 + value * 76}" width="11" height="20"/></XCUIElementTypeScrollBar>`;
    world.source = SOURCE.replace(/<XCUIElementTypeScrollView([^>]*)>[\s\S]*<\/XCUIElementTypeScrollView>/, `<XCUIElementTypeScrollView$1><XCUIElementTypeStaticText identifier="" value="At ${value} with ${loads} more" enabled="true" x="120" y="220" width="180" height="20"/>${bar}</XCUIElementTypeScrollView>`);
  };
  render();
  const drags = [];
  world.answers.actions = ([{ actions }]) => {
    const moves = actions.filter((action) => action.type === "pointerMove");
    drags.push([moves[0], moves.at(-1)].map(({ x, y }) => [x, y]));
    const down = moves.at(-1).y > moves[0].y;
    value = down ? (loads > 0 ? 0.5 : 1) : 0;
    if (down) loads = Math.max(loads - 1, 0);
    render();
  };
  const bottom = await driver.scroll({ target: { point: { x: 150, y: 250 } }, to: "bottom" });
  assert.deepEqual([bottom.at_edge, bottom.rounds, bottom.visible.first], [true, 2, "At 1 with 0 more"]);
  assert.deepEqual(drags, [[[313, 232], [313, 320]], [[313, 270], [313, 320]]]);
  const top = await driver.scroll({ target: { point: { x: 150, y: 250 } }, to: "top" });
  assert.deepEqual([top.at_edge, top.rounds, drags.at(-1)], [true, 1, [[313, 308], [313, 220]]]);

  // The page came while the knob was held: the bar reads its end until the wheel turns.
  let stale = true;
  world.answers.actions = () => ((value = 1), render());
  world.answers["macos: scroll"] = () => {
    if (stale) value = 0.5;
    stale = false;
    render();
  };
  const held = await driver.scroll({ target: { point: { x: 150, y: 250 } }, to: "bottom" });
  assert.deepEqual([held.at_edge, held.rounds], [true, 2]);
  delete world.answers["macos: scroll"];
  value = 0;
  render();

  // A page that comes after the list rested at its end for a moment is gone past too.
  loads = 0;
  world.answers.actions = () => {
    value = 1;
    render();
    if (drags.push("down") === 4) setTimeout(() => ((value = 0.5), render()), 120);
  };
  const late = await driver.scroll({ target: { point: { x: 150, y: 250 } }, to: "bottom" });
  assert.deepEqual([late.at_edge, late.rounds], [true, 2]);

  // A text that keeps changing at the end, a running clock, is no late page.
  const clock = setInterval(() => ((loads += 1), render()), 50);
  const ticking = await driver.scroll({ target: { point: { x: 150, y: 250 } }, to: "bottom" });
  clearInterval(clock);
  assert.deepEqual([ticking.at_edge, ticking.rounds], [true, 0]);
});

// On ci-macos an edge scroll of a 200-row List ran 13 rounds past the suite's 30 s call bound.
test("an edge scroll whose content never stops answers what it reached once the call's budget is spent", async () => {
  const { driver, world } = await fixture({ callBudgetMs: 50 });
  await driver.start({ target });
  let offset = 0;
  const render = () => {
    world.source = SOURCE.replace(/<XCUIElementTypeScrollView([^>]*)>[\s\S]*<\/XCUIElementTypeScrollView>/, `<XCUIElementTypeScrollView$1><XCUIElementTypeStaticText identifier="" value="Row" enabled="true" x="120" y="${220 - offset}" width="200" height="20"/></XCUIElementTypeScrollView>`);
  };
  render();
  world.answers["macos: scroll"] = async () => {
    offset += 1;
    render();
    await new Promise((resolve) => setTimeout(resolve, 10));
  };
  const started = Date.now();
  const answer = await driver.scroll({ target: { point: { x: 150, y: 250 } }, to: "bottom" });
  assert.equal(answer.at_edge, false);
  assert.ok(answer.rounds >= 1);
  assert.ok(Date.now() - started < 500, "it stopped at the budget");
  assert.ok(!world.executed.some(([method, args]) => method === "macos: scroll" && Math.abs(args.deltaY) < 300), "a round scrolls several pages of the area");
});

test("a screen whose width cannot be read is a fault with its cause, at the start too, and is read again after it", async () => {
  const { driver, world } = await fixture();
  world.screenFails = true;
  const fault = (error) => error.code === "environment_fault" && error.message.includes("no window server");
  await assert.rejects(driver.start({ target }), fault);
  await assert.rejects(driver.look({ target: "screen", depth: 1 }), fault);
  world.screenFails = false;
  assert.equal((await driver.look({ target: "screen", depth: 1 })).pixel_density, 2);
});

test("a drag to a point off the app's windows is refused and sends nothing", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  const sent = world.executed.length;

  await assert.rejects(driver.drag({ from: { handle: save.handle }, to: { point: { x: 1, y: 2 } } }), (error) => error.code === "not_found");
  assert.deepEqual(world.executed.slice(sent).map(([method]) => method), ["macos: listWindows"], "only the windows were asked for: no pointer action was sent");
});

test("look at a crop keeps the region at full resolution, and says which region of the screen it shows", async () => {
  const { driver, evidenceDirectory, world } = await fixture();
  await driver.start({ target });
  const rows = Array.from({ length: 20 }, () => Buffer.alloc(40 * 3, 200));
  world.picture = encodePng({ width: 40, height: 20, colour: 2, rows });
  world.screenPoints = 20;

  const { picture, picture_size: size, frame, pixel_density: density } = await driver.look({ target: "crop", crop: { x: 2, y: 1, width: 5, height: 4 }, depth: 1 });
  assert.deepEqual([size, density], [{ width: 10, height: 8 }, 2], "40 pixels over a 20-point screen: 2 pixels a point");
  assert.deepEqual(frame, { x: 2, y: 1, width: 5, height: 4 });
  assert.deepEqual(pngSize(await readFile(join(evidenceDirectory, picture))), { width: 10, height: 8 });
  const clamped = await driver.look({ target: "crop", crop: { x: 18, y: -1, width: 10, height: 4 }, depth: 1 });
  assert.deepEqual(clamped.frame, { x: 18, y: 0, width: 2, height: 3 }, "the frame is what the picture shows, not what was asked");
  await assert.rejects(driver.look({ target: "crop", crop: { x: 2, y: 30, width: 5, height: 4 }, depth: 1 }), (error) => error.code === "not_found" && /off the screen \(20 by 10 px, counted from its top left corner\).*ui_scroll with reveal/.test(error.detail));
});

// A screen of 200 by 100 points at 2 pixels each.
async function screenWith(elements) {
  const opened = await fixture();
  await opened.driver.start({ target });
  opened.world.picture = encodePng({ width: 400, height: 200, colour: 2, rows: Array.from({ length: 200 }, () => Buffer.alloc(400 * 3, 90)) });
  opened.world.screenPoints = 200;
  opened.world.source = `<XCUIElementTypeApplication x="0" y="0" width="0" height="0">${elements}</XCUIElementTypeApplication>`;
  return opened;
}
const element = (type, [x, y, width, height], attributes = "", inner = "") => `<XCUIElementType${type} ${attributes} x="${x}" y="${y}" width="${width}" height="${height}">${inner}</XCUIElementType${type}>`;

test("look at the window shows the front window alone, with an attached sheet and a submenu that reach past it, and names what it leaves out", async () => {
  const { driver, evidenceDirectory } = await screenWith(
    element("Window", [20, 20, 80, 40], 'title="Main"', element("Sheet", [30, 50, 40, 20], 'label="Rename"') + element("Menu", [90, 30, 20, 10], "", element("Menu", [110, 30, 10, 10]))) +
      element("Window", [150, 10, 40, 40], 'title="Settings"') +
      element("MenuBar", [0, 0, 200, 5], "", element("MenuBarItem", [0, 0, 10, 5], "", element("Menu", [0, 5, 0, 0]))) +
      element("Popover", [180, 80, 10, 10], 'label="Status"'),
  );
  const look = await driver.look({ target: "window", depth: 1 });
  assert.deepEqual(look.frame, { x: 20, y: 20, width: 100, height: 50 }, "the sheet reaches 10 below the window, the submenu 20 to its right");
  assert.deepEqual(look.picture_size, { width: 200, height: 100 });
  assert.deepEqual(pngSize(await readFile(join(evidenceDirectory, look.picture))), { width: 200, height: 100 });
  assert.deepEqual(look.not_shown, [
    { role: "dialog", name: "Status", frame: { x: 180, y: 80, width: 10, height: 10 } },
    { role: "window", name: "Settings", frame: { x: 150, y: 10, width: 40, height: 40 } },
  ], "a closed menu is nothing left out");
});

test("look at the window is the window alone when nothing else is open, and the one holding within", async () => {
  const { driver } = await screenWith(element("Window", [20, 20, 80, 40], 'title="Main"') + element("Window", [150, 10, 40, 40], 'title="Settings"', element("Button", [155, 15, 10, 10], 'identifier="done"')));
  const { handle } = (await driver.find({ test_id: "done" })).elements[0];
  const look = await driver.look({ target: "window", within: handle });
  assert.deepEqual(look.frame, { x: 150, y: 10, width: 40, height: 40 });
  assert.deepEqual(look.not_shown.map((each) => each.name), ["Main"]);

  const alone = await screenWith(element("Window", [20, 20, 80, 40], 'title="Main"'));
  assert.equal("not_shown" in (await alone.driver.look({ target: "window" })), false);
});

test("look at the window of an app that shows none names the screen instead; one with only a popover open shows that", async () => {
  const none = await screenWith("");
  await assert.rejects(none.driver.look({ target: "window" }), (error) => error.code === "not_found" && /target screen/.test(error.message));
  const popover = await screenWith(element("Popover", [100, 5, 50, 60]));
  assert.deepEqual((await popover.driver.look({ target: "window" })).frame, { x: 100, y: 5, width: 50, height: 60 });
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
  // XCTest still holds the app that quit for running (4) at first: launched then, it would only be
  // brought to the front, so the launch waits until XCTest holds it for not running (1).
  const states = [4, 4, 1];
  world.answers["macos: queryAppState"] = () => states.shift() ?? 1;
  assert.deepEqual(await driver.relaunch({ follow_update: true, wait_seconds: 2 }), { state: "running", app: "/tmp/updated/QaFixture.app", version: "2.0", build: "2" });
  assert.equal(world.executed.findLast(([method]) => method === "macos: launchApp")[1].path, "/tmp/updated/QaFixture.app");
  const sinceQuit = world.executed.slice(world.executed.findLastIndex(([method]) => method === "macos: terminateApp")).map(([method, args]) => [method, args.path ?? args.bundleId]);
  assert.deepEqual(sinceQuit, [["macos: terminateApp", target.bundle_id], ...Array(3).fill(["macos: queryAppState", "/tmp/updated/QaFixture.app"]), ["macos: launchApp", "/tmp/updated/QaFixture.app"]]);

  await driver.close();
  await assert.rejects(fetch(installed.feed.url), "the feed stops with the session");
});

test("a catalog entry relaunches the app with the catalog's arguments filled; catalog_list runs the gallery", async () => {
  const { driver, world } = await fixture();
  const catalog = { kind: "gallery", launch_arguments: ["--open", "{component}", "--variation", "{state}", "--width", "{width}", "--height", "{height}", "--appearance", "{appearance}"] };
  await driver.start({ target: { ...target, catalog } });
  world.toolAnswers = { "/Applications/QaFixture.app/Contents/MacOS/QaFixture": () => JSON.stringify({ entries: [{ id: "Button", variations: ["pressed", "idle"] }] }) };

  const launched = () => world.executed.findLast(([method]) => method === "macos: launchApp")[1].arguments;
  const opened = (appearance) => [...target.launch_arguments, "--open", "Button", "--variation", "pressed", "--width", "1300", "--height", "850", "--appearance", appearance];
  assert.deepEqual(await driver.open({ component: "Button", state: "pressed", window: { width: 1300, height: 850 }, appearance: "light" }), {});
  assert.deepEqual(launched(), opened("light"));
  await driver.appearance({ mode: "dark" });
  assert.deepEqual(launched(), opened("dark"), "the entry is opened again in the appearance switched to");

  assert.deepEqual(await driver.catalog_list({}), { entries: [{ component: "Button", states: ["pressed", "idle"] }] });
  assert.deepEqual(world.ran.at(-1), ["/Applications/QaFixture.app/Contents/MacOS/QaFixture", "--entries"]);
});

// A gallery that stays open, as the app under test: it answers each request file it is given with `answer`.
async function openGallery(answer = ({ id }) => ({ id, shown: true })) {
  const made = await fixture();
  globalDefaults(made.world, null);
  const catalog = { kind: "gallery", launch_arguments: ["--follow", "{request}"], draw_arguments: ["--shot-list", "{list}"] };
  await made.driver.start({ target: { ...target, catalog } });
  const file = made.world.sessions.at(-1).capabilities["appium:arguments"].at(-1);
  const asked = [];
  const watching = setInterval(async () => {
    const request = await readFile(file, "utf8").then(JSON.parse, () => null);
    if (!request || asked.at(-1)?.id === request.id) return;
    asked.push(request);
    const answered = answer(request);
    if (answered) await writeFile(`${file}.shown`, JSON.stringify(answered));
  }, 5);
  return { ...made, asked, file, done: () => clearInterval(watching) };
}

test("a gallery that stays open shows entry after entry in the same process, each in the Mac's appearance switched first", async () => {
  const { driver, world, asked, done } = await openGallery();
  try {
    const launches = () => world.executed.filter(([method]) => method === "macos: launchApp").length;
    const before = launches();
    const entry = { component: "Button", state: "pressed", window: { width: 1300, height: 850 } };
    assert.deepEqual(await driver.open({ ...entry, appearance: "light" }), {});
    assert.deepEqual(await driver.open({ ...entry, state: "idle", appearance: "dark" }), {});
    assert.deepEqual(asked, [
      { id: 1, component: "Button", state: "pressed", width: 1300, height: 850, appearance: "light" },
      { id: 2, component: "Button", state: "idle", width: 1300, height: 850, appearance: "dark" },
    ]);
    assert.equal((await driver.appearance({ mode: "light" })).was, "dark", "the Mac was switched for the entry");
    assert.equal(launches(), before, "no entry and no switch starts the gallery again");
    assert.deepEqual(world.executed.at(-1), ["macos: activateApp", { bundleId: target.bundle_id }]);
  } finally {
    done();
    await driver.close();
  }
});

test("an entry named with no size or no appearance is refused before the Mac is switched", async () => {
  const { driver, world, asked, done } = await openGallery();
  const entry = { component: "Button", state: "pressed" };
  for (const lacking of [{ ...entry, appearance: "dark" }, { ...entry, window: { width: 1300, height: 850 } }])
    await assert.rejects(driver.open(lacking), (error) => error.code === "invalid_params");
  assert.deepEqual([world.themeChanges, asked], [0, []]);
  done();
  await driver.close();
});

test("a gallery that stays open says what it could not show, and one that says nothing fails by name", async () => {
  const answers = [["not_found", ({ id }) => ({ id, not_found: "no entry is named Nope" }), "no entry is named Nope"], ["not_shown", ({ id }) => ({ id, error: "its view drew nothing" }), "its view drew nothing"]];
  for (const [code, answer, detail] of answers) {
    const { driver, done } = await openGallery(answer);
    await assert.rejects(driver.open({ component: "Nope", state: "x", window: { width: 1300, height: 850 }, appearance: "dark" }), (error) => error.code === code && error.message === detail);
    done();
    await driver.close();
  }
  const folder = await mkdtemp(join(tmpdir(), "gallery-request-"));
  const file = join(folder, "request.json");
  await writeFile(`${file}.shown`, JSON.stringify({ id: 1, shown: true }));
  await assert.rejects(awaitShown(file, 2, { alive: () => true, within: 60, app: "the gallery", what: "the entry" }), (error) => error.code === "timeout" && /did not show the entry/.test(error.message));
  await assert.rejects(awaitShown(file, 2, { alive: () => false }), (error) => error.code === "app_crashed");
  await writeFile(`${file}.shown`, "{");
  await assert.rejects(awaitShown(file, 2, { alive: () => true }), (error) => error.code === "adapter_fault");
});

test("a catalog is listed and drawn by its built program, with no app started", async () => {
  const { driver, world, evidenceDirectory } = await fixture();
  const built = { ...target, app_path: "/tmp/Gallery.app", environment: { FIXTURES: "/tmp/fixtures" }, catalog: { kind: "gallery", launch_arguments: ["--follow", "{request}"], draw_arguments: ["--shot-list", "{list}"] } };
  const program = async ([flag, list]) => {
    if (flag === "--entries") return JSON.stringify({ entries: [{ id: "Button", variations: ["idle"] }] });
    const listed = JSON.parse(await readFile(list, "utf8"));
    return `${(await Promise.all(listed.map(drawListed))).join("\n")}\n`;
  };
  world.toolAnswers = { "/usr/bin/plutil": () => "Gallery\n", "/tmp/Gallery.app/Contents/MacOS/Gallery": program, "/tmp/Gallery.app/Contents/Helpers/Drawer": program };
  for (const asked of [built, { ...built, executable: "Contents/Helpers/Drawer" }]) {
    assert.deepEqual(await driver.catalog_list({ target: asked }), { entries: [{ component: "Button", states: ["idle"] }] });
    const { drawn } = await driver.catalog_draw({ width: 800, entries: [{ component: "Button", state: "idle", appearance: "dark" }], target: asked });
    assert.equal(await readFile(join(evidenceDirectory, drawn[0].pictures[0]), "utf8"), "idle");
  }
  assert.deepEqual(world.executed, [], "nothing was started or asked of an app");
  await assert.rejects(driver.catalog_list({ target: { ...built, app_path: undefined } }), (error) => error.code === "invalid_params" && /no built app/.test(error.message));
});

test("a gallery whose arguments take no appearance, or no list to draw, is refused", async () => {
  const { driver } = await fixture();
  await driver.start({ target: { ...target, catalog: { kind: "gallery", launch_arguments: ["--open", "{component}"], draw_arguments: ["--shot", "{component}"] } } });
  const entry = { component: "Button", state: "pressed", appearance: "dark" };
  await assert.rejects(driver.open(entry), (error) => error.code === "invalid_params" && /launch_args hold no \{appearance\}/.test(error.message));
  await assert.rejects(driver.catalog_draw({ width: 800, entries: [entry] }), (error) => error.code === "invalid_params" && /draw_args hold no \{list\}/.test(error.message));
});

// A driver whose gallery (the app's own program) draws a list as `gallery(listed)` answers: the
// output it leaves, or an error to throw.
async function drawingFixture(gallery) {
  const made = await fixture();
  const catalog = { kind: "gallery", launch_arguments: ["--open", "{component}"], draw_arguments: ["--shot-list", "{list}"] };
  await made.driver.start({ target: { ...target, catalog } });
  made.world.toolAnswers = {
    "/Applications/QaFixture.app/Contents/MacOS/QaFixture": async ([flag, list]) => {
      assert.equal(flag, "--shot-list");
      return gallery(JSON.parse(await readFile(list, "utf8")));
    },
  };
  return made;
}

async function drawListed({ component, state, out }) {
  const path = join(out, `${component}-${state}.png`);
  await mkdir(out, { recursive: true });
  await writeFile(path, state);
  return JSON.stringify({ pictures: [path] });
}

const listedEntries = ["pressed", "nope", "idle"].map((state) => ({ component: "Button", state, appearance: "dark" }));

test("catalog_draw draws a list in one run of the gallery: an entry it cannot draw answers its own error, and the others their pictures", async () => {
  let runs = 0;
  const asked = [...listedEntries, { component: "Field", state: "broken", appearance: "light" }, { component: "Field", state: "blank", appearance: "light" }];
  const { driver, evidenceDirectory } = await drawingFixture(async (listed) => {
    runs += 1;
    assert.deepEqual(listed.map(({ out, ...picture }) => picture), asked.map((entry) => ({ ...entry, width: 800 })));
    const answers = { nope: { not_found: "no variation named nope" }, broken: { error: "past the limit" }, blank: { pictures: [] } };
    const lines = await Promise.all(listed.map((picture) => (answers[picture.state] ? JSON.stringify(answers[picture.state]) : drawListed(picture))));
    return `${lines.join("\n")}\n`;
  });

  const { drawn } = await driver.catalog_draw({ width: 800, entries: asked });
  assert.equal(runs, 1);
  assert.equal(await readFile(join(evidenceDirectory, drawn[0].pictures[0]), "utf8"), "pressed");
  assert.equal(await readFile(join(evidenceDirectory, drawn[2].pictures[0]), "utf8"), "idle");
  assert.deepEqual(drawn[1], { error: { code: "not_found", detail: "no variation named nope" } });
  assert.deepEqual(drawn[3], { error: { code: "adapter_fault", detail: "past the limit" } });
  assert.deepEqual(drawn[4], { error: { code: "adapter_fault", detail: "the gallery drew no picture of it" } });
});

test("a gallery that ends before it drew its whole list names the entry it was on, and why", async () => {
  const draw = async (gallery) => {
    const { driver } = await drawingFixture(gallery);
    return driver.catalog_draw({ width: 800, entries: listedEntries }).then(() => assert.fail("it was drawn"), (error) => `${error.code}: ${error.message}`);
  };
  const ends = (ended) => async ([first]) => {
    throw Object.assign(new Error("Command failed"), { stdout: `${await drawListed(first)}\n{"pict`, stderr: "Fatal error: Index out of range\n", ...ended });
  };
  const on = "after 1 of 3 entries, on Button/nope in dark";

  assert.equal(await draw(ends({ signal: "SIGTRAP" })), `adapter_fault: the gallery ended early (SIGTRAP) ${on}: Fatal error: Index out of range`);
  assert.equal(await draw(ends({ code: 2 })), `adapter_fault: the gallery ended early (exit 2) ${on}: Fatal error: Index out of range`);
  assert.equal(await draw(ends({ killed: true, signal: "SIGTERM" })), `adapter_fault: the gallery did not finish within 123 s ${on}: Fatal error: Index out of range`);
  assert.equal(await draw(async ([first]) => `${await drawListed(first)}\n`), `adapter_fault: the gallery ended ${on}: it exited with no error`);
  assert.match(await draw(async () => "a\nb\nc\n"), /the gallery's answer for an entry is not JSON: a/);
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
  assert.deepEqual(world.ran.find(([file]) => file === "/usr/bin/sample"), ["/usr/bin/sample", "4242", "1", "-file", join(evidenceDirectory, report)]);

  await driver.close();
  assert.equal(world.stopped, 1);
});

test("a window is centred when the app starts, and a resize takes the whole screen before it is centred", async () => {
  const { world, driver } = await fixture();
  await driver.start({ target });
  const adjusted = () => world.executed.filter(([name]) => name === "macos: adjustWindow").map(([, args]) => args);
  assert.equal(adjusted().length, 1);
  world.executed.length = 0;
  assert.deepEqual(await driver.resize({ width: 1000, height: 700 }), { width: 1000, height: 700 });
  // The screen is 2880 by 1800 pixels, 1440 by 900 points.
  assert.deepEqual(adjusted(), [{ x: 0, y: 0 }, { width: 1000, height: 700 }, { x: 220, y: 100 }]);
});

test("a right click that opens no menu says so: the menu bar's own menus are none of it", async () => {
  const { world, driver } = await fixture();
  const item = '<XCUIElementTypeMenuItem title="Pause" x="0" y="700" width="90" height="20" enabled="true"/>';
  const before = world.source;
  const withItem = (wrapped) => before.replace(/<\/XCUIElementTypeApplication>/, `${wrapped}</XCUIElementTypeApplication>`);
  await driver.start({ target });
  world.source = withItem(`<XCUIElementTypeStatusItem x="0" y="0" width="20" height="20"><XCUIElementTypeMenu x="0" y="700" width="90" height="20">${item}</XCUIElementTypeMenu></XCUIElementTypeStatusItem>`);
  await assert.rejects(driver.context_menu({ target: { point: { x: 5, y: 6 } } }), (error) => error.code === "not_found" && /opened no menu/.test(error.message));
  world.source = withItem(`<XCUIElementTypeMenu x="0" y="700" width="90" height="20">${item}</XCUIElementTypeMenu>`);
  assert.equal((await driver.context_menu({ target: { point: { x: 5, y: 6 } } })).items.length, 1);
});
