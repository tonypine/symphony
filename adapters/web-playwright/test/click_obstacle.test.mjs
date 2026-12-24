// A click on an element it can't reach, on real pages in Chromium. The browser is roles.test.mjs's.
import assert from "node:assert/strict";
import { mkdtemp } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";

process.env.PLAYWRIGHT_BROWSERS_PATH ??= "0";
const { chromium, selectors } = await import("playwright");

const PAGE = `<!doctype html><html><head><title>Clicks</title><style>
body { margin: 0; height: 3000px } .at { position: absolute; left: 20px; width: 120px; height: 30px }
@keyframes away { from { margin-left: 0 } to { margin-left: 90px } } [data-cy=moving] { animation: away 0.3s linear infinite alternate }
.sheet { position: absolute; left: 0; top: 0; width: 300px; height: 90px; background: white }
</style></head><body>
<button class="at" style="top: 20px" data-cy="under">Under</button>
<div class="sheet" role="dialog" aria-label="Cookies" data-cy="sheet"></div>
<button class="at" style="top: 120px" data-cy="plain"><span>Plain</span></button>
<button class="at" style="top: 160px; visibility: hidden" data-cy="hidden">Hidden</button>
<button style="display: none" data-cy="none">None</button>
<div data-cy="empty" style="width: 0; height: 0"></div>
<div data-cy="holder" class="at" style="top: 200px"><i data-cy="inert" style="pointer-events: none">Inert</i></div>
<button class="at" style="left: -500px" data-cy="away">Away</button>
<button class="at" style="top: 1500px" data-cy="below">Below</button>
<div class="at" style="top: 260px" data-cy="host"></div>
<button class="at" style="top: 420px" data-cy="off" disabled>Off</button>
<input class="at" style="top: 460px; display: none" data-cy="hidden-field"><input class="at" style="top: 460px" data-cy="read-only" readonly value="kept">
<select class="at" style="top: 500px" data-cy="size" disabled><option>Small</option><option>Large</option></select>
<button class="at" style="top: 540px" data-cy="moving">Moving</button>
<button class="at" style="top: 300px" data-cy="late">Late</button><div class="sheet" style="top: 290px" data-cy="fading"></div>
<script>
window.clicked = [];
addEventListener("click", (event) => { const at = event.composedPath().find((each) => each.dataset?.cy); clicked.push(at?.dataset.cy); document.title = clicked.join(" "); if (at?.dataset.cy === "plain") setTimeout(() => document.querySelector("[data-cy=fading]").remove(), 700); });
document.querySelector("[data-cy=host]").attachShadow({ mode: "open" }).innerHTML = '<button data-cy="shadowed" style="width: 100px; height: 20px">Shadowed</button>';
</script>
</body></html>`;

async function started(t) {
  const server = createServer((_request, response) => response.writeHead(200, { "content-type": "text/html" }).end(PAGE));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-clicks-")), launchOptions });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: `http://127.0.0.1:${server.address().port}`, test_id_attribute: "data-cy" }, window: { width: 800, height: 600 } });
  return driver;
}

const handleOf = async (driver, testId) => (await driver.find({ test_id: testId })).elements[0].handle;

// The refusal of an action on an element, which comes long before Playwright's own 15 seconds.
async function refused(driver, testId, code, action) {
  const handle = await handleOf(driver, testId);
  const begun = Date.now();
  const error = await action({ handle }).then(() => assert.fail(`${testId} was acted on`), (refusal) => refusal);
  assert.ok(Date.now() - begun < 5_000, `${testId}: ${Date.now() - begun} ms`);
  assert.equal(error.code, code, error.detail);
  assert.ok(error.detail.includes(handle), error.detail);
  return error.detail;
}

test("a click an element can't get is refused within seconds, with why and what covers it", async (t) => {
  const driver = await started(t);
  const refusal = (testId, code = "not_shown") => refused(driver, testId, code, (target) => driver.click({ target }));

  const sheet = await handleOf(driver, "sheet");
  assert.match(await refusal("under"), new RegExp(`is covered by ${sheet.replace(".", "\\.")}, \\{"role":"dialog","name":"Cookies","test_id":"sheet"\\}`));
  assert.match(await refusal("hidden"), /is hidden/);
  assert.match(await refusal("none"), /is hidden/);
  assert.match(await refusal("empty"), /has no size/);
  assert.match(await refusal("away"), /is outside the window/);
  assert.match(await refusal("inert"), /reaches .*"test_id":"holder".*, which holds it/);
  assert.match(await refusal("off"), /is disabled, so nothing was clicked/);
  assert.match(await refusal("moving", "timeout"), /nothing covers it.*may still be moving/);
  assert.equal((await driver.status()).report.title, "Clicks", "nothing was clicked");
});

test("a field that can't be emptied and a list that can't be chosen from are refused as soon, with why", async (t) => {
  const driver = await started(t);
  const replace = (target) => driver.type({ target, text: "new", replace: true });
  assert.match(await refused(driver, "hidden-field", "not_shown", replace), /is hidden, so nothing was typed/);
  assert.match(await refused(driver, "read-only", "not_shown", replace), /is read-only, so nothing was typed/);
  assert.equal((await driver.find({ test_id: "read-only" })).elements[0].value, "kept");
  assert.match(await refused(driver, "size", "not_shown", (target) => driver.select({ target, values: ["Large"] })), /is disabled, so nothing was chosen/);
});

test("an element a click reaches is clicked: below the window, in a shadow root, and once what covers it is gone", async (t) => {
  const driver = await started(t);
  for (const testId of ["below", "shadowed"]) await driver.click({ target: { handle: await handleOf(driver, testId) } });

  // The page takes away what covers it a moment after the click before.
  const late = await handleOf(driver, "late");
  await driver.click({ target: { handle: await handleOf(driver, "plain") } });
  await driver.click({ target: { handle: late } });
  const { tabs } = await driver.tabs({ action: "list" });
  assert.equal(tabs[0].title, "below shadowed plain late");
});
