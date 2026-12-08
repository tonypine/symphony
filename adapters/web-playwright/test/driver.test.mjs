import assert from "node:assert/strict";
import { mkdtemp } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";

// A Playwright stand-in that records the calls the driver makes, in order.
function fakePlaywright({ launchError, launched } = {}) {
  const calls = [];
  const listeners = {};
  const page = {
    on: (event, listener) => (listeners[event] = listener),
    mainFrame: () => ({}),
    // A page whose main thread never yields: no evaluate is ever answered.
    evaluate: () => new Promise(() => {}),
    goto: async (location) => {
      calls.push(["goto", location]);
      return { status: () => 200 };
    },
  };
  const context = {
    setDefaultTimeout: () => {},
    newPage: async () => {
      calls.push(["newPage"]);
      return page;
    },
    close: async () => {},
  };
  const browser = {
    newContext: async (options) => {
      calls.push(["newContext", options.baseURL]);
      return context;
    },
    close: async () => calls.push(["close"]),
  };
  return {
    calls,
    listeners,
    selectors: { setTestIdAttribute: (attribute) => calls.push(["setTestIdAttribute", attribute]) },
    chromium: {
      launch: async () => {
        if (launchError) throw launchError;
        await launched;
        return browser;
      },
    },
  };
}

async function driverWith(playwright) {
  return createDriver({ playwright, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-")) });
}

test("start sets the target's test id attribute before the first page opens", async () => {
  const playwright = fakePlaywright();
  const driver = await driverWith(playwright);

  assert.deepEqual(await driver.start({ target: { base_url: "http://127.0.0.1:4173", test_id_attribute: "data-cy" } }), { state: "running" });

  const names = playwright.calls.map(([name]) => name);
  assert.deepEqual(playwright.calls[0], ["setTestIdAttribute", "data-cy"]);
  assert.ok(names.indexOf("setTestIdAttribute") < names.indexOf("newPage"));
});

test("start without a test id attribute reads data-testid, not the attribute of an earlier start", async () => {
  const playwright = fakePlaywright();
  const driver = await driverWith(playwright);

  await driver.start({ target: { base_url: "http://127.0.0.1:4173", test_id_attribute: "data-cy" } });
  await driver.start({ target: { base_url: "http://127.0.0.1:4173" } });

  const attributes = playwright.calls.filter(([name]) => name === "setTestIdAttribute").map(([, attribute]) => attribute);
  assert.deepEqual(attributes, ["data-cy", "data-testid"]);
});

test("a Chromium that cannot start is the host's environment fault", async () => {
  const driver = await driverWith(fakePlaywright({ launchError: new Error("Host system is missing dependencies to run browsers.") }));

  await assert.rejects(driver.start({ target: { base_url: "http://127.0.0.1:4173" } }), (error) => {
    assert.equal(error.code, "environment_fault");
    assert.match(error.detail, /missing dependencies/);
    return true;
  });
});

test("a handle of an earlier view is stale and a call before start finds no app", async () => {
  const driver = await driverWith(fakePlaywright());

  await assert.rejects(driver.read({ handle: "1.1" }), (error) => error.code === "app_crashed");
  await driver.start({ target: { base_url: "http://127.0.0.1:4173" } });
  await assert.rejects(driver.read({ handle: "7.1" }), (error) => error.code === "stale");
  await assert.rejects(driver.read({ handle: "not-a-handle" }), (error) => error.code === "not_found");
});

test("an evaluate the page never answers is a bounded timeout naming the page as not responding", async () => {
  const playwright = fakePlaywright();
  const driver = createDriver({ playwright, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-")), evaluateTimeoutMs: 30 });
  await driver.start({ target: { base_url: "http://127.0.0.1:4173" } });

  await assert.rejects(driver.find({ role: "button" }), (error) => {
    assert.equal(error.code, "timeout");
    assert.match(error.detail, /not responding/);
    return true;
  });
});

test("a stop that overtakes a start closes the browser the start launched", async () => {
  let launch;
  const playwright = fakePlaywright({ launched: new Promise((resolve) => (launch = resolve)) });
  const driver = await driverWith(playwright);

  const starting = driver.start({ target: { base_url: "http://127.0.0.1:4173" } });
  assert.deepEqual(await driver.stop(), { state: "stopped" });
  launch();

  await assert.rejects(starting, (error) => error.code === "app_crashed");
  assert.deepEqual(playwright.calls.map(([name]) => name), ["close"]);
  assert.deepEqual(await driver.status(), { state: "stopped" });
});

test("requests answers the API requests no earlier call returned, narrowed by method and path, at most the last 500", async () => {
  const playwright = fakePlaywright();
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" } });
  const request = (method, url) => ({ resourceType: () => "fetch", timing: () => ({ responseEnd: 5 }), response: async () => ({ status: () => 200 }), method: () => method, url: () => url });
  await playwright.listeners.requestfinished(request("GET", "http://app.test/api/items?page=1"));
  await playwright.listeners.requestfinished(request("POST", "http://app.test/api/items"));

  assert.deepEqual(await driver.requests({ method: "post", path: "/api/items" }), {
    requests: [{ method: "POST", url: "http://app.test/api/items", status: 200, duration_ms: 5 }],
    dropped: 0,
    root: 1,
  });
  assert.deepEqual((await driver.requests({})).requests.map(({ method }) => method), ["GET"]);
  assert.deepEqual((await driver.requests({})).requests, []);

  for (let index = 0; index < 502; index += 1) await playwright.listeners.requestfinished(request("GET", `http://app.test/n/${index}`));
  const { requests, dropped } = await driver.requests({});
  assert.deepEqual([requests.length, dropped, requests[0].url], [500, 2, "http://app.test/n/2"]);
  await assert.rejects(driver.requests({ root: 2 }), (error) => error.code === "invalid_params");
});
