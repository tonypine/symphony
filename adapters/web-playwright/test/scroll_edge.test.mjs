// Scrolling to an edge on real pages in Chromium: the area the target is in, past what loads there. The
// browser is roles.test.mjs's.
import assert from "node:assert/strict";
import { mkdtemp } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";

process.env.PLAYWRIGHT_BROWSERS_PATH ??= "0";
const { chromium, selectors } = await import("playwright");

const rows = (name, count) => Array.from({ length: count }, (_none, index) => `<li>${name} <b>${index + 1}</b></li>`).join("");

const PAGE = `<!doctype html><html><head><title>Edges</title><style>
body { margin: 0 } li { height: 20px } ul { margin: 0; padding: 0 } .area { height: 100px; overflow: auto; scroll-behavior: smooth }
</style></head><body>
<h1>Title</h1>
<div class="area" data-cy="area"><ul data-cy="list">${rows("Row", 30)}</ul></div>
<div class="area" data-cy="upward" style="display: flex; flex-direction: column-reverse"><ul>${rows("Message", 30)}</ul></div>
<div class="area" data-cy="short"><p>Short</p></div>
<div style="height: 3000px"></div>
<p>The end</p><p style="visibility: hidden">Hidden</p>
</body></html>`;

async function startedOn(t, page, options = {}) {
  const server = createServer((_request, response) => response.writeHead(200, { "content-type": "text/html" }).end(page));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-edges-")), launchOptions, ...options });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: `http://127.0.0.1:${server.address().port}`, test_id_attribute: "data-cy" }, window: { width: 800, height: 600 } });
  return driver;
}

const handleOf = async (driver, locator) => ({ handle: (await driver.find(locator)).elements[0].handle });

test("the scroll area the target is in goes to its bottom and back to its top, and the page stays", async (t) => {
  const driver = await startedOn(t, PAGE);
  const target = await handleOf(driver, { test_id: "list" });
  const area = (await driver.find({ test_id: "area" })).elements[0].frame;

  const bottom = await driver.scroll({ target, to: "bottom" });
  assert.deepEqual(bottom, { at_edge: true, rounds: 1, scroll_area: area, visible: { first: "Row 26", last: "Row 30" } });
  const top = await driver.scroll({ target: { point: { x: area.x + 10, y: area.y + 10 } }, to: "top" });
  assert.deepEqual(top.visible, { first: "Row 1", last: "Row 5" });
  assert.equal((await driver.scroll({ target, to: "top" })).rounds, 0, "an area at its edge is not moved");
  assert.deepEqual((await driver.find({ test_id: "area" })).elements[0].frame, area);
});

test("the window, and a target in no scroll area of its own, scroll the page", async (t) => {
  const driver = await startedOn(t, PAGE);
  const window_ = await handleOf(driver, { role: "window" });

  const bottom = await driver.scroll({ target: window_, to: "bottom" });
  assert.equal(bottom.at_edge, true);
  assert.deepEqual(bottom.scroll_area, { x: 0, y: 0, width: 800, height: 600 });
  assert.equal(bottom.visible.last, "The end");
  const top = await driver.scroll({ target: await handleOf(driver, { test_id: "short" }), to: "top" });
  assert.deepEqual([top.at_edge, top.visible.first], [true, "Title"]);
  // By pixels at the window's middle, on a page longer than the window.
  assert.deepEqual(await driver.scroll({ target: window_, y: 300 }), { moved: { x: 0, y: 300 } });
});

test("an area laid out from its bottom up reaches both edges", async (t) => {
  const driver = await startedOn(t, PAGE);
  const target = await handleOf(driver, { test_id: "upward" });
  assert.equal((await driver.scroll({ target, to: "top" })).visible.first, "Message 1");
  assert.equal((await driver.scroll({ target, to: "bottom" })).visible.last, "Message 30");
});

test("a body that is the page's scroll area is the window's", async (t) => {
  const driver = await startedOn(t, `<!doctype html><html style="height: 100%; overflow: hidden"><body style="height: 100%; margin: 0; overflow: auto"><ul>${rows("Row", 200)}</ul></body></html>`);
  const reached = await driver.scroll({ target: await handleOf(driver, { role: "window" }), to: "bottom" });
  assert.deepEqual([reached.at_edge, reached.visible.last], [true, "Row 200"]);
});

// A list that puts 10 more rows at its end, `delay` ms after it is scrolled there, up to `limit`.
const growing = (delay, limit) => `<!doctype html><html><body><ul data-cy="list" style="height: 100px; overflow: auto">${rows("Row", 30)}</ul><script>
const list = document.querySelector("ul"); let loading = false;
list.addEventListener("scroll", () => {
  if (loading || list.children.length >= ${limit} || list.scrollTop + list.clientHeight < list.scrollHeight - 2) return;
  loading = true;
  setTimeout(() => {
    for (let row = 0; row < 10; row++) list.insertAdjacentHTML("beforeend", "<li>Row " + (list.children.length + 1) + "</li>");
    loading = false;
  }, ${delay});
});
</script></body></html>`;

test("the bottom is past every page of rows the area loads there", async (t) => {
  const driver = await startedOn(t, growing(400, 60));
  const reached = await driver.scroll({ target: await handleOf(driver, { test_id: "list" }), to: "bottom" });
  assert.deepEqual([reached.at_edge, reached.rounds, reached.visible.last], [true, 4, "Row 60"]);
});

test("an area that never stops loading answers what it reached once the call's budget passed, or Symphony gave up", async (t) => {
  const driver = await startedOn(t, growing(100, Infinity), { callBudgetMs: 100 });
  const target = await handleOf(driver, { test_id: "list" });
  const reached = await driver.scroll({ target, to: "bottom" });
  assert.equal(reached.at_edge, false);
  assert.ok(reached.rounds > 1);

  const patient = await startedOn(t, growing(100, Infinity));
  const given = { target: await handleOf(patient, { test_id: "list" }), to: "bottom" };
  const started = Date.now();
  assert.equal((await patient.scroll(given, { signal: AbortSignal.abort() })).at_edge, false);
  assert.ok(Date.now() - started < 10_000);
});
