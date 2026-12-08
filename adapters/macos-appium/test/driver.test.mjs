import assert from "node:assert/strict";
import { mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver, pngSize } from "../lib/driver.mjs";
import { checkScreenCapture, startedEarly } from "../lib/host.mjs";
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

// A WebdriverIO session stand-in, recording the Mac2 methods the driver executes.
function fakeSession(world) {
  return {
    getPageSource: async () => world.source,
    execute: async (method, args) => {
      world.executed.push([method, args]);
      if (world.hang) return new Promise(() => {});
      return world.answers[method]?.(args) ?? null;
    },
    findElement: async (_using, path) => ({ [ELEMENT_KEY]: `id:${path}` }),
    findElements: async () => (world.hang ? new Promise(() => {}) : []),
    takeScreenshot: async () => png(2880, 1800).toString("base64"),
    deleteSession: async () => world.ended.push(true),
  };
}

async function fixture({ windows = [{ isMain: true }], recordedGrants = { "screen-capture": true } } = {}) {
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "macos-appium-evidence-"));
  const crashReports = await mkdtemp(join(tmpdir(), "macos-appium-crashes-"));
  const world = { source: SOURCE, executed: [], ended: [], sessions: [], killed: [], ran: [], alive: true, hang: false, serversStarted: 0, stopped: 0, instances: [] };
  world.answers = { "macos: listWindows": () => windows, "macos: adjustWindow": (args) => ({ rect: { x: 0, y: 0, width: args.width, height: args.height } }) };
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
    run: async (file, args) => world.ran.push([file, ...args]),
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
  const driver = createDriver({ servers, remote, evidenceDirectory, host, actionTimeoutMs: 200, crashReports });
  return { driver, world, evidenceDirectory, crashReports };
}

const target = { bundle_id: "com.tonypine.symphony.qa-fixture", launch_arguments: ["-QaFixturePad", "conformance"] };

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
  assert.ok(capabilities["appium:environment"].SYMPHONY_BAR_QA_ROOT, "the app is given a folder for its element report");
  assert.deepEqual(world.killed, [4242], "the second start ended the first app");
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
  assert.equal((await driver.find({ role: "button", name: "Save" })).elements[0].handle, save.handle);
  assert.equal((await driver.read({ handle: save.handle })).element.handle, save.handle);
  await driver.click({ target: { handle: save.handle } });
  assert.deepEqual(world.executed.at(-1), ["macos: click", { elementId: `id:${BUTTON}` }]);
  await driver.click({ target: { point: { x: 5, y: 6 } }, button: "right" });
  assert.deepEqual(world.executed.at(-1), ["macos: rightClick", { x: 5, y: 6 }]);

  await driver.open({ location: "qa-fixture://other" });
  assert.deepEqual(world.executed.at(-1), ["macos: deepLink", { url: "qa-fixture://other", bundleId: target.bundle_id }]);
  await assert.rejects(driver.click({ target: { handle: save.handle } }), (error) => error.code === "stale");
});

test("a handle whose place now holds another element is not_found", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  world.source = SOURCE.replace('identifier="save"', 'identifier="cancel"');
  await assert.rejects(driver.read({ handle: save.handle }), (error) => error.code === "not_found");
  await assert.rejects(driver.find({ test_id: "save" }), (error) => error.code === "not_found");
});

test("typing with replace selects all and deletes before typing", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [name] = (await driver.find({ test_id: "name" })).elements;
  world.executed = [];

  await driver.type({ target: { handle: name.handle }, text: "Ada", replace: true });

  assert.deepEqual(
    world.executed.map(([method, args]) => [method, args.keys ?? args.elementId]),
    [
      ["macos: click", "id:/XCUIElementTypeApplication[1]/XCUIElementTypeWindow[1]/XCUIElementTypeTextField[1]"],
      ["macos: keys", [{ key: "a", modifierFlags: 1 << 20 }, { key: "\u007f", modifierFlags: 0 }]],
      ["macos: keys", ["Ada"]],
    ],
  );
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
  await driver.start({ target });
  const root = world.sessions[0].capabilities["appium:environment"].SYMPHONY_BAR_QA_ROOT;
  await mkdir(join(root, "elements"), { recursive: true });
  await writeFile(join(root, "elements", "4242.json"), JSON.stringify({ version: 1, elements: [{ name: "queue-row-TP-1", frame: { x: 10, y: 20, w: 100, h: 40 }, visible: true, selected: true, focused: false }] }));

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
  await driver.start({ target });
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

test("resize answers the window's new size; appearance relaunches the app dark", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });

  assert.deepEqual(await driver.resize({ width: 800, height: 600 }), { width: 800, height: 600 });
  assert.deepEqual(await driver.appearance({ mode: "dark" }), { mode: "dark" });

  const [, launched] = world.executed.find(([method]) => method === "macos: launchApp");
  assert.deepEqual(launched.arguments, [...target.launch_arguments, "-AppleInterfaceStyle", "Dark"]);
});

test("drag between two elements is XCTest's click and drag between them", async () => {
  const { driver, world } = await fixture();
  await driver.start({ target });
  const [save] = (await driver.find({ test_id: "save" })).elements;
  const [items] = (await driver.find({ test_id: "items" })).elements;

  await driver.drag({ from: { handle: save.handle }, to: { handle: items.handle }, hold_ms: 500 });
  assert.deepEqual(world.executed.at(-1), ["macos: clickAndDrag", { sourceElementId: `id:${BUTTON}`, destinationElementId: `id:${ITEMS}`, duration: 0.5 }]);

  await driver.drag({ from: { handle: save.handle }, to: { point: { x: 1, y: 2 } } });
  assert.deepEqual(world.executed.at(-1), ["macos: clickAndDrag", { startX: 160, startY: 135, endX: 1, endY: 2, duration: 0.1 }]);
});

test("sample keeps the report under the evidence directory; close stops the servers", async () => {
  const { driver, world, evidenceDirectory } = await fixture();
  await driver.start({ target });

  const { report } = await driver.sample({ seconds: 1 });
  assert.deepEqual(world.ran[0], ["/usr/bin/sample", "4242", "1", "-file", join(evidenceDirectory, report)]);

  await driver.close();
  assert.equal(world.stopped, 1);
});
