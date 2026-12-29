// The pages a page shows in its iframes, read, found, clicked and scrolled as part of it, in the adapter's Chromium.
import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";

process.env.PLAYWRIGHT_BROWSERS_PATH ??= "0";
const { chromium, selectors } = await import("playwright");
const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};

const article = `<!doctype html><title>Article</title><body style="margin: 0; font: 16px/20px monospace">
<h1 style="margin: 0; height: 40px">Budget</h1>
<button data-testid="open" style="display: block; width: 100px; height: 40px; padding: 0; border: 0" onclick="this.textContent = 'Opened'">Open</button>
<input aria-label="Comment" style="display: block; width: 100px; height: 20px; padding: 0; border: 0">
<div style="height: 1000px"></div><p style="margin: 0">Sources</p></body>`;

const admin = `<!doctype html><title>Admin</title><body style="margin: 0">
<iframe title="Phone preview" src="/article" style="position: absolute; left: 100px; top: 50px; width: 200px; height: 300px; border: 4px solid; padding: 6px; transform: scale(0.5); transform-origin: 0 0"></iframe>
<iframe title="Closed preview" src="/article" style="display: none"></iframe>
<button data-testid="save" style="position: absolute; left: 0; top: 0; width: 60px; height: 20px">Save</button></body>`;

const prototype = `<!doctype html><title>Prototype</title><body style="margin: 0; overflow: hidden"><iframe title="Article" src="/article" style="display: block; width: 100vw; height: 100vh; border: 0"></iframe></body>`;

const nested = `<!doctype html><title>Nested</title><body style="margin: 0"><iframe title="Outer" src="/admin" style="position: absolute; left: 20px; top: 30px; width: 600px; height: 400px; border: 0"></iframe></body>`;

// A preview that lets nothing in it run, as one of a message is: the browser runs no script there, a timer's included.
const message = `<!doctype html><title>Message</title><body style="margin: 0"><h1>Budget</h1><a href="#sources">Read</a>
<div style="height: 1000px"></div><p id="sources">Sources</p></body>`;
const preview = `<!doctype html><title>Editor</title><body style="margin: 0">
<iframe title="Preview" src="/message" sandbox="" style="display: block; width: 400px; height: 300px; border: 0"></iframe></body>`;

async function startedOn(t, path) {
  const pages = { "/article": article, "/admin": admin, "/prototype": prototype, "/nested": nested, "/message": message, "/preview": preview };
  const server = createServer((request, response) => response.writeHead(pages[request.url] ? 200 : 404, { "content-type": "text/html" }).end(pages[request.url] ?? ""));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "frames-"));
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory, launchOptions });
  t.after(async () => {
    await driver.stop();
    server.close();
    await rm(evidenceDirectory, { recursive: true, force: true });
  });
  await driver.start({ target: { base_url: `http://127.0.0.1:${server.address().port}`, start_route: path }, window: { width: 800, height: 600 } });
  return driver;
}

const only = async (driver, locator) => {
  const { elements } = await driver.find(locator);
  assert.equal(elements.length, 1, JSON.stringify(elements));
  return elements[0];
};

const viewOf = ({ states }) => states.filter((state) => ["visible", "out_of_view"].includes(state)).join();

test("look gives an iframe the elements of the page it shows, where the window shows them", async (t) => {
  const driver = await startedOn(t, "/admin");
  const { tree } = await driver.look({ target: "window" });
  const [phone, closed] = tree.children;
  assert.deepEqual([phone.role, phone.name, closed.name, closed.children], ["group", "Phone preview", "Closed preview", []]);
  const [heading, open] = phone.children;
  // Its page's corner is at the iframe's, past its border and its padding, all at half the size.
  assert.deepEqual([heading.name, heading.frame], ["Budget", { x: 105, y: 55, width: 100, height: 20 }]);
  assert.deepEqual([open.name, open.frame, viewOf(open)], ["Open", { x: 105, y: 75, width: 50, height: 20 }, "visible"]);
  assert.equal(viewOf(phone.children.at(-1)), "out_of_view");

  const cut = await driver.look({ target: "window", depth: 2 });
  assert.equal(cut.tree.children[0].children, undefined);
  const inner = await driver.look({ target: "window", within: open.handle });
  assert.deepEqual([inner.tree.name, inner.tree.frame], ["Open", open.frame]);
});

test("a find looks in every page shown, and within an iframe in the page it shows", async (t) => {
  const driver = await startedOn(t, "/admin");
  const open = await only(driver, { role: "button", name: "Open" });
  assert.deepEqual(open.frame, { x: 105, y: 75, width: 50, height: 20 });
  assert.deepEqual((await driver.read({ handle: open.handle })).element.frame, open.frame);
  assert.equal((await driver.find({ role: "button" })).elements.map(({ name }) => name).join(), "Save,Open");
  assert.equal((await only(driver, { role: "window" })).name, "Admin");

  const phone = await only(driver, { role: "group", name: "Phone preview" });
  assert.equal((await only(driver, { role: "button", within: phone.handle })).name, "Open");
  await assert.rejects(driver.find({ role: "button", name: "Save", within: phone.handle }), { code: "not_found" });
});

test("a page in a page in the window is read, clicked and typed into where the window shows it", async (t) => {
  const driver = await startedOn(t, "/nested");
  const open = await only(driver, { test_id: "open" });
  assert.deepEqual(open.frame, { x: 125, y: 105, width: 50, height: 20 });
  await driver.click({ target: { handle: open.handle } });
  assert.equal((await driver.read({ handle: open.handle })).element.name, "Opened");

  const comment = await only(driver, { role: "textbox", name: "Comment" });
  await driver.type({ target: { handle: comment.handle }, text: "Seen" });
  const { focused } = await driver.key({ key: "End" });
  assert.deepEqual([focused.name, focused.value], ["Comment", "Seen"]);
});

test("a scroll over an iframe says how far its page moved, and one with no target scrolls the page that fills the window", async (t) => {
  const driver = await startedOn(t, "/admin");
  assert.deepEqual(await driver.scroll({ target: { point: { x: 150, y: 150 } }, by: { y: 200 } }), { moved: { x: 0, y: 200 } });
  const { at_edge: isAtEdge, scroll_area: area, visible } = await driver.scroll({ target: { point: { x: 150, y: 150 } }, to: "bottom" });
  assert.deepEqual([isAtEdge, area, visible.last], [true, { x: 105, y: 55, width: 100, height: 150 }, "Sources"]);

  const phone = await only(driver, { role: "group", name: "Phone preview" });
  assert.equal((await driver.scroll({ target: { handle: phone.handle }, to: "top" })).visible.first, "Budget");
  const sources = await only(driver, { text: "Sources" });
  assert.equal(viewOf(sources), "out_of_view");
  await driver.scroll({ reveal: sources.handle });
  assert.equal(viewOf((await driver.read({ handle: sources.handle })).element), "visible");

  await driver.open({ location: "/prototype" });
  assert.deepEqual(await driver.scroll({ by: { y: 300 } }), { moved: { x: 0, y: 300 } });
});

test("a page that lets no script run is pictured, scrolled and pressed as any other, and prints no error of it", async (t) => {
  const driver = await startedOn(t, "/preview");
  const { tree } = await driver.look({ target: "window" });
  assert.deepEqual(tree.children[0].children.slice(0, 2).map(({ name }) => name), ["Budget", "Read"]);

  const { at_edge: isAtEdge, visible } = await driver.scroll({ target: { handle: tree.children[0].handle }, to: "bottom" });
  assert.deepEqual([isAtEdge, visible.last], [true, "Sources"]);
  const read = await only(driver, { role: "link", name: "Read" });
  await driver.scroll({ reveal: read.handle });
  await driver.click({ target: { handle: read.handle } });
  // The browser holds back Playwright's listeners for the mouse there, and prints that as an error of the page's.
  const { entries } = await driver.logs({});
  assert.ok(entries.length > 0);
  for (const { level, text } of entries) assert.deepEqual([level, /This tool's own mouse prints it too/.test(text)], ["info", true]);
});
