// Where an action or a back takes the tab, on real pages in Chromium: another page, one outside the app, one
// that fails to load, one that never answers. The browser is roles.test.mjs's.
import assert from "node:assert/strict";
import { mkdtemp } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";

process.env.PLAYWRIGHT_BROWSERS_PATH ??= "0";
const { chromium, selectors } = await import("playwright");

const home = ({ outside, refusing }) => `<!doctype html><title>Home</title>
<a data-testid="failing" href="${refusing}">Failing</a>
<a data-testid="other" href="/other">Other</a>
<a data-testid="outside" href="${outside}/">Outside</a>
<a data-testid="hanging" href="/hanging">Hanging</a>
<a data-testid="new-tab" href="${refusing}" target="_blank">New tab</a>
<a data-testid="download" href="/download">Download</a>
<button data-testid="view" onclick="history.pushState({}, '', '/view'); document.title = 'View'">View</button>
<form action="/other"><input data-testid="field"></form>
<button data-testid="plain" onclick="this.textContent = 'Pressed'">Plain</button>`;

async function listening(t, answer) {
  const server = createServer(answer);
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => {
    server.closeAllConnections();
    server.close();
  });
  return `http://127.0.0.1:${server.address().port}`;
}

// An address outside the app that refuses every connection: its server has closed.
async function refusingAddress() {
  const server = createServer();
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  return `http://127.0.0.1:${port}/form`;
}

async function started(t) {
  const refusing = await refusingAddress();
  const html = (response, body) => response.writeHead(200, { "content-type": "text/html" }).end(body);
  const outside = await listening(t, (_request, response) => html(response, "<!doctype html><title>Elsewhere</title>"));
  const base = await listening(t, ({ url }, response) => {
    const path = url.split("?")[0];
    if (path === "/hanging") return;
    if (path === "/slow") return html(response, `<!doctype html><title>Slow</title><p>Slow<img src="/hanging">`);
    if (path === "/missing") return response.writeHead(404, { "content-type": "text/html" }).end(`<!doctype html><title>Missing</title><h1>Not here</h1><button data-testid="view" onclick="history.pushState({}, '', '/view')">View</button>`);
    if (path === "/download") response.writeHead(200, { "content-disposition": "attachment; filename=a.bin" }).end("a");
    else html(response, path === "/other" ? "<!doctype html><title>Other</title><p>Other" : home({ outside, refusing }));
  });
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-navigation-")), launchOptions });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: base }, window: { width: 800, height: 600 } });
  const find = async (testId) => (await driver.find({ test_id: testId })).elements[0];
  const click = async (testId) => driver.click({ target: { handle: (await find(testId)).handle } });
  return { driver, base, outside, refusing, find, click };
}

// Whether a page just shown has finished loading is a matter of moments.
const settled = ({ page: { loading, ...page } }) => page;

test("a click on a link that fails to load says so, with the address, and back answers the app's page", async (t) => {
  const { driver, base, refusing, find, click } = await started(t);
  assert.deepEqual(await click("failing"), { changed: true, page: { url: refusing, outside_app: true, error: "net::ERR_CONNECTION_REFUSED" } });
  assert.deepEqual((await driver.status()).page, { url: refusing, outside_app: true, error: "net::ERR_CONNECTION_REFUSED" }, "status says it as long as it shows");
  assert.deepEqual(await driver.open({ back: true }), { page: { url: `${base}/`, title: "Home" } });
  assert.deepEqual((await driver.status()).page, { url: `${base}/`, title: "Home" });
  assert.equal((await find("plain")).name, "Plain");
});

test("a click, a key and a view the page's script shows say the page they lead to; what stays on the page says none", async (t) => {
  const { driver, base, outside, find, click } = await started(t);
  assert.deepEqual(settled(await click("outside")), { url: `${outside}/`, title: "Elsewhere", outside_app: true });
  await driver.open({ back: true });
  assert.deepEqual(settled(await click("other")), { url: `${base}/other`, title: "Other" });
  await driver.open({ back: true });
  assert.deepEqual(await click("view"), { changed: true, page: { url: `${base}/view`, title: "View" } });
  assert.deepEqual((await driver.open({ back: true })).page.url, `${base}/`);
  assert.deepEqual(await click("plain"), { changed: true });
  assert.equal((await click("download")).page, undefined, "a download leaves the tab where it is");
  await driver.type({ target: { handle: (await find("field")).handle }, text: "a" });
  assert.equal((await driver.key({ key: "Enter" })).page.url, `${base}/other?`);
});

test("a handle outlives a change of the address that keeps the page, and is stale once another page took its place", async (t) => {
  const { driver, find, click } = await started(t);
  const { handle } = await find("plain");
  await click("view");
  assert.equal((await driver.read({ handle })).element.name, "Plain");
  assert.equal((await find("plain")).handle, handle);
  await driver.open({ location: "/?second" });
  await assert.rejects(driver.read({ handle }), (error) => error.code === "stale");
  assert.notEqual((await find("plain")).handle, handle);
});

test("a link that opens a tab of its own leaves the tab and says no page", async (t) => {
  const { driver, base, click } = await started(t);
  assert.deepEqual(await click("new-tab"), { changed: true });
  const { tabs } = await driver.tabs({});
  assert.deepEqual(tabs.map(({ url, current }) => [url, current])[0], [`${base}/`, true]);
  assert.equal(tabs.length, 2);
});

test("a click on a link whose page never answers was done, the page still loading; back gives it up", async (t) => {
  const { driver, base, find, click } = await started(t);
  await click("other");
  await driver.open({ back: true });
  await driver.open({ location: "/?second" });
  const { page } = await click("hanging");
  assert.deepEqual(page, { url: `${base}/hanging`, loading: true });
  assert.deepEqual((await driver.status()).page, page);
  assert.deepEqual(await driver.open({ back: true }), { page: { url: `${base}/`, title: "Home" } });
  assert.equal((await find("plain")).name, "Plain");
});

test("back with no earlier page is not_found and stays: the blank page a tab starts on is none", async (t) => {
  const { driver, find, click } = await started(t);
  const refused = (error) => error.code === "not_found" && /no earlier page/.test(error.detail);
  await assert.rejects(driver.open({ back: true }), refused);
  await click("other");
  await driver.open({ back: true });
  await assert.rejects(driver.open({ back: true }), refused);
  assert.equal((await find("plain")).name, "Plain");
});

test("after a route that fails to load, the next call finds the error page in place, and back leaves it", async (t) => {
  const { driver, base, refusing } = await started(t);
  await assert.rejects(driver.open({ location: refusing }), (error) => error.code === "not_found" && /ERR_CONNECTION_REFUSED/.test(error.detail));
  assert.deepEqual(await driver.open({ back: true }), { page: { url: `${base}/`, title: "Home" } });
  // Back onto the page that failed fails again, and says so.
  await assert.rejects(driver.open({ location: refusing }));
  await driver.open({ location: "/other" });
  assert.deepEqual(await driver.open({ back: true }), { page: { url: refusing, outside_app: true, error: "net::ERR_CONNECTION_REFUSED" } });
});

test("open answers the page once it has loaded, and one whose load event is late as still loading", async (t) => {
  const { driver, base } = await started(t);
  assert.deepEqual(await driver.open({ location: "/other" }), { page: { url: `${base}/other`, title: "Other" } });
  assert.deepEqual(await driver.open({ location: "/slow" }), { page: { url: `${base}/slow`, title: "Slow", loading: true } });
});

test("a page the server answers with an error is open and says its status", async (t) => {
  const { driver, base, click } = await started(t);
  const missing = { url: `${base}/missing`, title: "Missing", http_status: 404 };
  assert.deepEqual(await driver.open({ location: "/missing#part" }), { page: { ...missing, url: `${base}/missing#part` } });
  assert.equal((await driver.find({ role: "heading" })).elements[0].name, "Not here");
  assert.deepEqual((await driver.status()).page, { ...missing, url: `${base}/missing#part` });
  assert.deepEqual((await click("view")).page, { url: `${base}/view`, title: "Missing" }, "the status is of the address the server answered");
  await driver.open({ location: "/missing" });
  await driver.open({ location: "/other" });
  assert.deepEqual(await driver.open({ back: true }), { page: missing });
  assert.deepEqual(await driver.open({ location: "/other" }), { page: { url: `${base}/other`, title: "Other" } });
});
