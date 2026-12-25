// What a switch of the appearance reaches on a page with a theme switch of its own, in Chromium. The browser
// is roles.test.mjs's.
import assert from "node:assert/strict";
import { mkdtemp, readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";

process.env.PLAYWRIGHT_BROWSERS_PATH ??= "0";
const { chromium, selectors } = await import("playwright");

// It follows the system until its own switch stores a theme.
const PAGE = `<!doctype html><title>Themes</title><button data-testid="keep-light">Keep light</button><p data-testid="theme"></p><script>
const system = matchMedia("(prefers-color-scheme: dark)");
const show = () => { document.querySelector("p").textContent = localStorage.theme ?? (system.matches ? "dark" : "light"); };
system.addEventListener("change", show);
document.querySelector("button").onclick = () => { localStorage.theme = "light"; show(); };
show();
</script>`;

// Light whatever the system prefers; its head reads the reader's stored choice before the page is painted, and
// only then. The link leads out of the app: another port is another origin.
const STORED_THEME_PAGE = `<!doctype html><title>Stored</title><script>
if (localStorage.getItem("site-theme") === "dark") document.documentElement.dataset.theme = "dark";
</script><button data-testid="toggle">Toggle</button><a data-testid="outside" href="http://localhost:PORT/">Outside</a><p data-testid="theme"></p><script>
const root = document.documentElement;
const show = () => { document.querySelector("p").textContent = (root.dataset.theme ?? "light") + " " + matchMedia("(prefers-color-scheme: dark)").matches + " " + (localStorage.visits ?? "none"); };
document.querySelector("button").onclick = () => {
  const theme = root.dataset.theme === "dark" ? "light" : "dark";
  if (theme === "dark") root.dataset.theme = "dark"; else delete root.dataset.theme;
  localStorage.setItem("site-theme", theme);
  localStorage.setItem("visits", "one");
  show();
};
show();
</script>`;

test("an app that keeps its theme in its page's storage starts in it, and is switched by storing the other and loading the page again", async (t) => {
  const server = createServer((_request, response) => response.writeHead(200, { "content-type": "text/html" }).end(STORED_THEME_PAGE.replace("PORT", String(server.address().port))));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-storage-")), launchOptions });
  t.after(() => driver.stop());
  const target = { base_url: `http://127.0.0.1:${server.address().port}` };
  const window = { width: 400, height: 300 };
  const elementOf = async (testId) => (await driver.find({ test_id: testId })).elements[0];
  const shown = async () => (await elementOf("theme")).text;
  const click = async (testId) => driver.click({ target: { handle: (await elementOf(testId)).handle } });
  const dark = { mode: "dark", local_storage: { "site-theme": "dark" } };
  const light = { mode: "light", local_storage: { "site-theme": null } };

  // The browser's own colour scheme is never the app's: it stays light throughout.
  await driver.start({ target: { ...target, local_storage: { "site-theme": "dark" } }, window });
  assert.equal(await shown(), "dark false none");

  // What the page stored itself since stays, through another page and beside a switch.
  await click("toggle");
  await driver.open({ location: "/other" });
  assert.equal(await shown(), "light false one");
  assert.deepEqual(await driver.appearance(dark), { mode: "dark", stored_before: { "site-theme": "light" } });
  assert.equal(await shown(), "dark false one");
  assert.equal((await driver.status()).page.url, `${target.base_url}/other`);
  assert.deepEqual(await driver.appearance(light), { mode: "light", stored_before: { "site-theme": "dark" } });
  assert.equal(await shown(), "light false one");

  // Asked for what is there already, the page is not loaded again: its element is the one it was.
  const { handle } = await elementOf("theme");
  assert.deepEqual(await driver.appearance(light), { mode: "light", stored_before: { "site-theme": null } });
  assert.equal((await driver.read({ handle })).element.text, "light false one");

  // A relaunch holds the appearance it was switched to, and nothing the page stored.
  await driver.appearance(dark);
  await driver.relaunch();
  assert.equal(await shown(), "dark false none");

  // From a page outside the app, the app's own opens.
  await click("outside");
  assert.equal(await shown(), "light false none");
  const back = await driver.appearance(light);
  assert.equal(back.page.url, `${target.base_url}/`);
  assert.deepEqual(back.stored_before, { "site-theme": "dark" });
  assert.equal(await shown(), "light false none");

  await driver.start({ target, window });
  assert.equal(await shown(), "light false none");
});

// Taller than its window, and at its top whenever it loads.
const SCROLLED_PAGE = `<!doctype html><title>Scrolled</title><style>body { height: 3000px; background: linear-gradient(white, gray); } [data-theme=dark] body { background: black; }</style><script>
history.scrollRestoration = "manual";
if (localStorage.getItem("site-theme") === "dark") document.documentElement.dataset.theme = "dark";
</script><h1>Scrolled</h1>`;

test("a scrolled page loaded with a stored key it does not read is the page loaded without it, to the byte; with the key it reads it is another", async (t) => {
  const server = createServer((_request, response) => response.writeHead(200, { "content-type": "text/html" }).end(SCROLLED_PAGE));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "web-playwright-scrolled-"));
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory, launchOptions });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: `http://127.0.0.1:${server.address().port}` }, window: { width: 400, height: 300 } });
  const pictured = async () => readFile(join(evidenceDirectory, (await driver.look({ target: "window" })).picture));

  // The loads Symphony compares (ui_tools.ex, compare_appearances): the one asked for, the other, the one asked for.
  const compared = async (key) => {
    assert.ok((await driver.scroll({ by: { y: 1200 } })).moved.y > 0);
    const scrolled = await pictured();
    await driver.appearance({ mode: "dark", local_storage: { [key]: "dark" } });
    await driver.appearance({ mode: "light", local_storage: { [key]: null } });
    const light = await pictured();
    await driver.appearance({ mode: "dark", local_storage: { [key]: "dark" } });
    assert.ok(!scrolled.equals(light), "the load alone changes what a scrolled page shows");
    return { light, dark: await pictured() };
  };

  const unread = await compared("another-key");
  assert.ok(unread.light.equals(unread.dark));
  const read = await compared("site-theme");
  assert.ok(!read.light.equals(read.dark));
});

test("a page follows the switch until its own theme is stored, which a new route keeps and a relaunch does not", async (t) => {
  const server = createServer((_request, response) => response.writeHead(200, { "content-type": "text/html" }).end(PAGE));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-appearance-")), launchOptions });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: `http://127.0.0.1:${server.address().port}` }, window: { width: 400, height: 300 } });
  // The page hears of the switch as it draws its next frame.
  const shows = async (theme) => {
    const until = Date.now() + 2_000;
    let shown;
    do shown = (await driver.find({ test_id: "theme" })).elements[0].text;
    while (shown !== theme && Date.now() < until);
    assert.equal(shown, theme);
  };

  await driver.appearance({ mode: "dark" });
  await shows("dark");
  await driver.click({ target: { handle: (await driver.find({ test_id: "keep-light" })).elements[0].handle } });
  await driver.appearance({ mode: "light" });
  assert.deepEqual(await driver.appearance({ mode: "dark" }), { mode: "dark", was: "light" });
  await driver.open({ location: "/" });
  await shows("light");
  await driver.relaunch();
  await shows("dark");
});
