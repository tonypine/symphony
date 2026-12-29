// An action on an element it can't reach, on real pages in Chromium. The browser is roles.test.mjs's.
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
<div class="at" style="top: 580px" data-cy="keys" tabindex="0">Keys</div><input class="at" style="top: 620px" data-cy="field" value="a">
<div class="at" style="top: 780px" data-cy="wrapper"><input type="hidden"><input aria-label="Search" data-cy="search" style="width: 80px"></div>
<div class="at" style="top: 660px" data-cy="source">Source</div><div class="at" style="top: 700px" data-cy="drop">Drop</div>
<div class="at" style="top: 2500px; height: 2000px" data-cy="far-drop">Far</div>
<button class="at" style="top: 740px" data-cy="with-menu">Menu</button><div role="menu" data-cy="menu" style="position: fixed; right: 0; top: 0" hidden><button role="menuitem">Copy</button></div>
<script>
let pressed = false;
const at = (event) => event.target.dataset?.cy;
addEventListener("mouseover", (event) => { if (!pressed && ["plain", "off", "below"].includes(at(event))) console.log("over " + at(event)); });
addEventListener("mousedown", (event) => { if (at(event) === "source") { pressed = true; console.log("down source"); } });
addEventListener("mouseup", (event) => { if (pressed) console.log("up " + at(event)); pressed = false; });
addEventListener("keydown", (event) => { if (["keys", "read-only"].includes(at(event))) console.log(at(event) + " got " + event.key); });
addEventListener("contextmenu", (event) => { event.preventDefault(); console.log("menu " + at(event)); if (at(event) === "with-menu") document.querySelector("[data-cy=menu]").hidden = false; });
window.clicked = [];
addEventListener("click", (event) => { const at = event.composedPath().find((each) => each.dataset?.cy); clicked.push(at?.dataset.cy); document.title = clicked.join(" "); if (at?.dataset.cy === "plain") setTimeout(() => document.querySelector("[data-cy=fading]").remove(), 700); });
document.querySelector("[data-cy=host]").attachShadow({ mode: "open" }).innerHTML = '<button data-cy="shadowed" style="width: 100px; height: 20px">Shadowed</button>';
</script>
</body></html>`;

// Switches whose own place the mouse finds taken: by their label, which the click is as good on, or by what is not theirs.
// `aria` is as react-aria draws one: a role-less label around an input clipped to 1 px.
const SWITCHES = `<!doctype html><html><head><title>Switches</title><style>
body { margin: 0; height: 3000px } label, .group, .at { position: absolute; left: 20px; height: 30px } label, .group { width: 200px; border: 3px solid }
.clipped { position: absolute; width: 1px; height: 1px; margin: -1px; overflow: hidden; clip: rect(0 0 0 0); clip-path: inset(50%) }
label:has(:checked), :checked + label, [aria-checked=true] { background: gold }
.group::after { content: ""; position: absolute; inset: 0 } .cover { position: absolute; inset: 0; background: white }
</style></head><body>
<label style="top: 20px"><span class="clipped"><input type="checkbox" role="switch" data-cy="aria"></span>Dark mode<i>track</i></label>
<input class="at" style="top: 80px" type="checkbox" role="switch" id="sibling" data-cy="sibling"><label style="top: 80px" for="sibling">Sibling</label>
<label style="top: 140px"><input type="checkbox" role="switch" style="width: 0; height: 0; opacity: 0" data-cy="no-size">No size</label>
<label style="top: 1500px"><input type="checkbox" role="switch" style="width: 0; height: 0; opacity: 0" data-cy="below">Below</label>
<div role="group" class="at" style="top: 200px"><button role="switch" aria-checked="false" data-cy="thumbed"><span style="display: block; width: 40px; height: 20px">thumb</span></button></div>
<div role="group" class="group" style="top: 260px" data-cy="group"><button role="switch" aria-checked="false" data-cy="grouped">Grouped</button></div>
<label style="top: 320px"><input class="at" type="checkbox" role="switch" style="left: 0" data-cy="linked"><a href="#terms" class="cover" data-cy="terms">Terms</a></label>
<input class="at" style="top: 380px" type="checkbox" role="switch" data-cy="other"><label style="top: 380px" data-cy="other-label"><input type="checkbox" style="display: none">Another's</label>
<label style="top: 440px"><span class="clipped"><input type="checkbox" role="switch" data-cy="off" disabled></span>Off</label>
<label style="top: 500px"><span class="clipped"><input type="checkbox" role="switch" data-cy="under"></span>Under</label><div role="dialog" aria-label="Cookies" class="at" style="top: 495px; width: 300px; height: 45px; background: white"></div>
<input class="at" style="top: 500px; left: 400px" type="checkbox" role="switch" id="drawn" data-cy="drawn"><label style="top: 500px; left: 500px" for="drawn">Drawn</label><div role="dialog" aria-label="Banner" class="at" style="top: 495px; left: 390px; width: 60px; height: 45px; background: white"></div>
<label style="top: 20px; left: 300px"><input type="checkbox" role="switch" style="display: none" data-cy="undrawn">Undrawn</label>
<input type="checkbox" id="hidden-box" hidden data-cy="hidden-box"><label style="top: 80px; left: 300px" for="hidden-box">Hidden box</label>
<label style="top: 140px; left: 300px"><input type="radio" style="visibility: hidden" data-cy="invisible">Invisible</label>
<label style="top: 200px; left: 300px"><input type="file" hidden data-cy="file">Choose a file</label>
<label style="top: 260px; left: 300px"><input type="checkbox" hidden disabled data-cy="hidden-off">Hidden off</label>
<label style="top: 320px; left: 300px"><input type="checkbox" hidden data-cy="hidden-under">Hidden under</label><div role="dialog" aria-label="Notice" class="at" style="top: 315px; left: 290px; width: 260px; height: 45px; background: white"></div>
<label hidden><input type="checkbox" data-cy="hidden-label">Hidden label</label><input type="checkbox" hidden aria-label="Bare" data-cy="bare">
<script>
document.querySelector("[data-cy=file]").addEventListener("click", (event) => { event.preventDefault(); console.log("click file"); });
for (const each of document.querySelectorAll("button")) each.addEventListener("click", () => each.setAttribute("aria-checked", each.getAttribute("aria-checked") !== "true"));
addEventListener("mousedown", (event) => console.log("down " + event.target.dataset.cy));
addEventListener("mouseover", () => { if (document.querySelector("[data-cy=aria]").matches(":hover")) console.log("over aria"); });
</script>
</body></html>`;

async function serve(t, html, host = "127.0.0.1") {
  const server = createServer((_request, response) => response.writeHead(200, { "content-type": "text/html" }).end(html));
  await new Promise((resolve) => server.listen(0, host, resolve));
  t.after(() => server.close());
  return `http://${host}:${server.address().port}`;
}

async function started(t, html = PAGE) {
  const baseUrl = await serve(t, html);
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-clicks-")), launchOptions });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: baseUrl, test_id_attribute: "data-cy" }, window: { width: 800, height: 600 } });
  return driver;
}

const handleOf = async (driver, testId) => (await driver.find({ test_id: testId })).elements[0].handle;

// What the page's own listeners said of the mouse and the keys they got.
const seen = async (driver) => (await driver.logs()).entries.map(({ text }) => text);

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
  assert.match(await refusal("inert"), /reaches [\d.]+, \{"tag":"div","test_id":"holder"\}, which holds it/);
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

test("an element that comes to rest only after the first wait is clicked by the same call", async (t) => {
  const driver = await started(t, `<!doctype html><title>Sliding</title><style>
@keyframes in { from { margin-left: 600px } to { margin-left: 0 } } .in { animation: in 1.5s linear }</style>
<button data-cy="open">Open</button><br><button data-cy="sliding">Sliding</button><script>
const [open, sliding] = document.querySelectorAll("button");
open.addEventListener("click", () => sliding.classList.add("in"));
sliding.addEventListener("click", () => { sliding.textContent = "Clicked"; });
</script>`);
  const sliding = await handleOf(driver, "sliding");
  await driver.click({ target: { handle: await handleOf(driver, "open") } });
  await driver.click({ target: { handle: sliding } });
  assert.equal((await driver.find({ test_id: "sliding" })).elements[0].name, "Clicked");
});

test("a click on a page's copy button copies: the button says so, and the page reads back the text it wrote", async (t) => {
  const driver = await started(t, `<!doctype html><title>Copy</title><button data-cy="copy">Copy</button><button data-cy="paste">Paste</button><script>
const on = (testId, act) => document.querySelector("[data-cy=" + testId + "]").addEventListener("click", ({ target }) => act(target).catch((error) => { target.textContent = error.name; }));
on("copy", async (button) => { await navigator.clipboard.writeText("the page's text"); button.textContent = "Copied"; });
on("paste", async (button) => { button.textContent = await navigator.clipboard.readText(); });
</script>`);
  for (const [testId, name] of [["copy", "Copied"], ["paste", "the page's text"]]) {
    assert.deepEqual(await driver.click({ target: { handle: await handleOf(driver, testId) } }), { changed: true });
    assert.equal((await driver.find({ test_id: testId })).elements[0].name, name);
  }
});

// What a page is told it may do, asked before it asks for any of it, and what asking to notify answers.
const PERMISSIONS = `<!doctype html><title>Permissions</title><button data-cy="ask">Ask</button><script>
const said = async () => {
  const names = ["notifications", "geolocation", "camera", "microphone", "persistent-storage", "midi", "local-fonts", "window-management", "clipboard-read", "clipboard-write"];
  const states = await Promise.all(names.map(async (name) => [name, (await navigator.permissions.query({ name })).state]));
  return JSON.stringify({ ...Object.fromEntries(states), Notification: Notification.permission, asked: await Notification.requestPermission() });
};
document.querySelector("button").addEventListener("click", async ({ target }) => { console.log(await said()); target.textContent = "Asked"; });
</script>`;

test("a page may use the clipboard, on a relaunch too, and is told of every other permission what a fresh browser says", async (t) => {
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const freshBrowser = await chromium.launch(launchOptions);
  t.after(() => freshBrowser.close());
  const freshPage = await freshBrowser.newPage();
  await freshPage.goto(await serve(t, PERMISSIONS));
  const [line] = await Promise.all([freshPage.waitForEvent("console"), freshPage.click("button")]);
  const fresh = JSON.parse(line.text());
  assert.deepEqual([fresh.notifications, fresh.geolocation, fresh["clipboard-write"], fresh.asked], ["prompt", "prompt", "prompt", "default"]);

  const driver = await started(t, PERMISSIONS);
  for (const launch of ["start", "relaunch"]) {
    if (launch === "relaunch") await driver.relaunch();
    assert.deepEqual(await driver.click({ target: { handle: await handleOf(driver, "ask") } }), { changed: true });
    assert.deepEqual(JSON.parse((await seen(driver)).at(-1)), { ...fresh, "clipboard-read": "granted", "clipboard-write": "granted" }, launch);
  }
});

const isChecked = async (driver, testId) => (await driver.find({ test_id: testId })).elements[0].states.includes("checked");

test("a click on a switch its own label takes the mouse for toggles it at once, and says that the screen changed", async (t) => {
  const driver = await started(t, SWITCHES);
  for (const testId of ["aria", "sibling", "no-size", "below", "thumbed", "undrawn", "hidden-box"]) {
    const target = { handle: await handleOf(driver, testId) };
    for (const checked of [true, false]) {
      const begun = Date.now();
      const { changed } = await driver.click({ target });
      assert.ok(Date.now() - begun < 1_000, `${testId}: ${Date.now() - begun} ms, as long as Playwright's own checks have`);
      assert.deepEqual([testId, changed, await isChecked(driver, testId)], [testId, true, checked]);
    }
  }
});

test("a click on a hidden radio or file input whose label is shown is made on the label, for a handle a look or a find gives", async (t) => {
  const driver = await started(t, SWITCHES);
  const { tree } = await driver.look({ target: "window" });
  const looked = tree.children.flatMap(({ children }) => children).find(({ name }) => name === "Invisible");
  assert.deepEqual([looked.role, looked.states], ["other", ["enabled", "visible"]]);
  await driver.click({ target: { handle: looked.handle } });
  assert.deepEqual((await driver.read({ handle: looked.handle })).element.states, ["enabled", "checked", "visible"]);

  await driver.click({ target: { handle: (await driver.find({ role: "switch", name: "Undrawn" })).elements[0].handle } });
  assert.equal(await isChecked(driver, "undrawn"), true);
  await driver.click({ target: { handle: await handleOf(driver, "file") } });
  assert.equal((await seen(driver)).at(-1), "click file");
});

test("a click on a switch is refused where what takes the mouse does not switch it: its group, a link in its label, another's label", async (t) => {
  const driver = await started(t, SWITCHES);
  const refusal = (testId, button) => refused(driver, testId, "not_shown", (target) => driver.click({ target, button }));
  assert.match(await refusal("grouped"), /reaches [\d.]+, \{"role":"group","test_id":"group"\}, which holds it, so nothing was clicked/);
  assert.match(await refusal("linked"), /is covered by [\d.]+, \{"role":"link","name":"Terms","test_id":"terms"/);
  assert.match(await refusal("other"), /is covered by [\d.]+, \{"tag":"label","test_id":"other-label","text":"Another's"\}/);
  assert.match(await refusal("under"), /is covered by .*"name":"Cookies"/);
  assert.match(await refusal("drawn"), /is covered by .*"name":"Banner"/);
  assert.match(await refusal("off"), /is disabled/);
  assert.match(await refusal("hidden-off"), /is disabled/);
  assert.match(await refusal("hidden-under"), /is covered by .*"name":"Notice"/);
  assert.match(await refusal("hidden-label"), /is hidden/);
  assert.match(await refusal("bare"), /is hidden/);
  assert.match(await refusal("aria", "right"), /reaches .*, which holds it, so nothing was clicked/);
  assert.deepEqual(await seen(driver), [], "nothing was clicked");

  // A person's click there does not switch it either.
  const { frame } = (await driver.find({ test_id: "grouped" })).elements[0];
  await driver.click({ target: { point: { x: frame.x + frame.width / 2, y: frame.y + frame.height / 2 } } });
  assert.deepEqual([await seen(driver), await isChecked(driver, "grouped")], [["down group"], false]);
});

test("a hover on a switch goes to the label that takes the mouse for it, and a drag and a context menu do not", async (t) => {
  const driver = await started(t, SWITCHES);
  const target = { handle: await handleOf(driver, "aria") };
  await driver.hover({ target });
  assert.deepEqual(await seen(driver), ["over aria"]);
  assert.match(await refused(driver, "aria", "not_shown", (from) => driver.drag({ from, to: { point: { x: 400, y: 300 } } })), /nothing was dragged/);
  assert.match(await refused(driver, "aria", "not_shown", (menu) => driver.context_menu({ target: menu })), /nothing was clicked/);
});

test("a hover, a drag and a context menu an element can't get are refused as a click is, and the page sees none", async (t) => {
  const driver = await started(t);
  const hover = (target) => driver.hover({ target });
  assert.match(await refused(driver, "under", "not_shown", hover), /is covered by .*"name":"Cookies".*nothing was hovered/);
  assert.match(await refused(driver, "hidden", "not_shown", hover), /is hidden, so nothing was hovered/);
  assert.match(await refused(driver, "under", "not_shown", (target) => driver.context_menu({ target })), /is covered by .*nothing was clicked/);
  assert.match(await refused(driver, "off", "not_shown", (target) => driver.context_menu({ target })), /is disabled/);

  const source = { handle: await handleOf(driver, "source") };
  assert.match(await refused(driver, "under", "not_shown", (to) => driver.drag({ from: source, to })), /is covered by .*nothing was dragged/);
  assert.match(await refused(driver, "none", "not_shown", (from) => driver.drag({ from, to: source })), /is hidden, so nothing was dragged/);
  assert.deepEqual(await seen(driver), []);
});

test("a hover, a drag and a context menu reach what a person's would: disabled, below the window, and longer than it", async (t) => {
  const driver = await started(t);
  const target = async (testId) => ({ handle: await handleOf(driver, testId) });
  await driver.hover({ target: await target("off") });
  await driver.hover({ target: await target("below") });
  assert.deepEqual(await seen(driver), ["over off", "over below"]);

  await driver.drag({ from: await target("source"), to: await target("drop") });
  await driver.drag({ from: await target("source"), to: await target("far-drop") });
  assert.deepEqual((await seen(driver)).filter((text) => !text.startsWith("over")), ["down source", "up drop", "down source", "up far-drop"]);

  const { items } = await driver.context_menu({ target: await target("with-menu") });
  assert.deepEqual(items.map(({ name }) => name), ["Copy"]);
  assert.equal((await seen(driver)).at(-1), "menu with-menu");
});

// The frame is of another site. Many lines, so that they take longer than the answer to the mouse.
test("the logs read right after an action hold every line it had the page and its frame print", async (t) => {
  const printing = (name) => `<script>addEventListener("mouseup", () => { for (let line = 1; line <= 500; line += 1) console.log("${name} " + line); });</script>`;
  const frameUrl = await serve(t, `<!doctype html>${printing("frame")}`, "localhost");
  const driver = await started(t, `<!doctype html><title>Printing</title><iframe src="${frameUrl}" style="position: absolute; top: 200px; left: 0"></iframe>${printing("page")}`);
  let printed = 0;
  for (const [y, name] of [[50, "page"], [250, "frame"], [60, "page"], [260, "frame"], [70, "page"], [270, "frame"]]) {
    await driver.drag({ from: { point: { x: 50, y } }, to: { point: { x: 60, y } }, steps: 1 });
    printed += 500;
    const lines = await seen(driver);
    assert.deepEqual([lines.length, lines.at(-1)], [printed, `${name} 500`]);
  }
});

test("the browser's own line of what did not load names its address, and the page's own lines stay as printed", async (t) => {
  const picture = "http://pictures.invalid/bench.png";
  const driver = await started(t, `<!doctype html><title>Picture</title><script>console.error("mine");</script><img src="${picture}" alt="">`);
  assert.deepEqual((await driver.logs()).entries, [
    { level: "error", text: "mine", source: "console" },
    { level: "error", text: `Failed to load resource: net::ERR_NAME_NOT_RESOLVED (${picture})`, source: "console" },
  ]);
});

test("typing without replace is refused where no text would land, and types into a field and into what takes keys", async (t) => {
  const driver = await started(t);
  const type = (target) => driver.type({ target, text: "b" });
  assert.match(await refused(driver, "hidden-field", "not_shown", type), /is hidden, so nothing was typed/);
  assert.match(await refused(driver, "off", "not_shown", type), /is disabled, so nothing was typed/);

  await type({ handle: await handleOf(driver, "field") });
  assert.match((await driver.find({ test_id: "field" })).elements[0].value, /^(ab|ba)$/);
  await type({ handle: await handleOf(driver, "keys") });
  await type({ handle: await handleOf(driver, "read-only") });
  assert.deepEqual(await seen(driver), ["keys got b", "read-only got b"]);
  assert.equal((await driver.find({ test_id: "read-only" })).elements[0].value, "kept");
});

test("a key press reaches the page: a character of no US key as text, a modifier alone, and none held after a refusal", async (t) => {
  const driver = await started(t);
  const field = await handleOf(driver, "field");
  await driver.type({ target: { handle: field }, text: "", replace: true });
  await driver.key({ key: "é" });
  await driver.key({ key: "é", modifiers: ["shift"] });
  await driver.key({ key: "?" });
  await assert.rejects(driver.key({ key: "é", modifiers: ["control"] }), (error) => error.code === "invalid_params");
  await assert.rejects(driver.key({ key: "F13" }), (error) => error.code === "invalid_params");
  await driver.key({ key: "a" });
  assert.equal((await driver.find({ test_id: "field" })).elements[0].value, "éÉ?a");

  await driver.click({ target: { handle: await handleOf(driver, "keys") } });
  for (const key of ["Shift", "CapsLock", "MediaPlayPause"]) await driver.key({ key });
  await driver.key({ key: "?", modifiers: ["shift"] });
  assert.deepEqual(await seen(driver), ["keys got Shift", "keys got CapsLock", "keys got MediaPlayPause", "keys got Shift", "keys got ?"]);
});

test("typing at an element that takes no focus is refused, naming the fields in it, and never types into what had the focus", async (t) => {
  const driver = await started(t);
  const valueOf = async (testId) => (await driver.find({ test_id: testId })).elements[0].value;
  const type = (target) => driver.type({ target, text: "b" });
  await driver.click({ target: { handle: await handleOf(driver, "field") } });

  const search = await handleOf(driver, "search");
  assert.ok((await refused(driver, "wrapper", "invalid_params", type)).endsWith(`takes no keyboard focus, so nothing was typed: name the field in it: ${search}, {"role":"textbox","name":"Search"}`));
  assert.match(await refused(driver, "drop", "invalid_params", type), /name the field itself, or click what opens it/);
  assert.equal(await valueOf("field"), "a");

  // One whose field has the focus holds it, a shadow root's host and the page too.
  await driver.click({ target: { handle: search } });
  await type({ handle: await handleOf(driver, "wrapper") });
  assert.equal(await valueOf("search"), "b");
  await type({ handle: (await driver.find({ role: "window" })).elements[0].handle });
  assert.equal(await valueOf("search"), "bb");
  await type({ handle: await handleOf(driver, "shadowed") });
});

test("a reveal shows an element below the window, and refuses a hidden one as soon as a click does", async (t) => {
  const driver = await started(t);
  const reveal = ({ handle }) => driver.scroll({ reveal: handle });
  assert.match(await refused(driver, "none", "not_shown", reveal), /is hidden, so nothing was scrolled/);
  assert.match(await refused(driver, "hidden", "not_shown", reveal), /is hidden, so nothing was scrolled/);
  await reveal({ handle: await handleOf(driver, "below") });
  const { frame } = (await driver.find({ test_id: "below" })).elements[0];
  assert.ok(frame.y >= 0 && frame.y + frame.height <= 600, JSON.stringify(frame));
});
