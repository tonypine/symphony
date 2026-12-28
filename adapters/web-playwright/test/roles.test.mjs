// find by role agrees with look, on a real page in Chromium: every element look gives a role (and
// a name) is found by that role (and name), hidden ones included, and every element a find by a
// role answers is one look gives that role. Chromium is the one installed in the adapter's folder,
// as bin/adapter runs it (PLAYWRIGHT_BROWSERS_PATH=0), unless CHROMIUM_EXECUTABLE names another.
import assert from "node:assert/strict";
import { mkdtemp } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";

process.env.PLAYWRIGHT_BROWSERS_PATH ??= "0";
const { chromium, selectors } = await import("playwright");

const PAGE = `<!doctype html><html><head><title>Roles</title></head><body>
<button data-cy="button">Go</button>
<button data-cy="upper" style="text-transform: uppercase">Save upper</button>
<a href="/x" data-cy="link">Link</a>
<a data-cy="anchor-without-href">Anchor</a>
<input data-cy="text-input" aria-label="Text">
<input type="number" data-cy="number-input" aria-label="Quantity">
<input type="search" data-cy="search-input" aria-label="Search">
<input type="password" data-cy="password-input" aria-label="Password">
<input type="date" data-cy="date-input" aria-label="Date">
<input type="file" data-cy="file-input" aria-label="File">
<input type="range" data-cy="range-input" aria-label="Range">
<input type="radio" data-cy="radio-input" aria-label="Radio">
<input type="checkbox" data-cy="checkbox-input" aria-label="Check">
<input type="color" data-cy="color-input" aria-label="Colour">
<input type="submit" data-cy="submit-input" value="Send">
<label for="labelled">Labelled</label><input id="labelled" data-cy="labelled-input">
<textarea data-cy="textarea" aria-label="Notes"></textarea>
<div contenteditable="true" data-cy="editor" aria-label="Editor"><p>inner</p></div>
<select data-cy="select" aria-label="Size"><option>S</option></select>
<select multiple data-cy="select-multiple" aria-label="Many"><option>A</option></select>
<img src="data:," alt="Picture" data-cy="image">
<h2 data-cy="heading">Head</h2>
<ul data-cy="list"><li data-cy="item">One</li></ul>
<table data-cy="table"><tr data-cy="row"><th data-cy="header-cell">H</th><td data-cy="cell">C</td></tr></table>
<section data-cy="section-unnamed"><span>s</span></section>
<section aria-label="Named" data-cy="section-named"><span>s</span></section>
<form data-cy="form-unnamed"><span>f</span></form>
<form aria-label="Form" data-cy="form-named"><span>f</span></form>
<fieldset data-cy="fieldset"><span>fs</span></fieldset>
<nav data-cy="nav"><span>n</span></nav>
<main data-cy="main"><header data-cy="header-in-main"><span>h</span></header></main>
<header data-cy="header"><span>h</span></header>
<footer data-cy="footer"><span>f</span></footer>
<aside data-cy="aside"><span>a</span></aside>
<article data-cy="article"><header data-cy="header-in-article"><span>h</span></header></article>
<p data-cy="paragraph">Para</p>
<span data-cy="span" title="Spanned">Spanned text</span>
<div data-cy="div-text">Divided</div>
<div data-cy="div-without-text" aria-label="Box"><button>Inner</button></div>
<div role="status" data-cy="status">St</div>
<dialog open data-cy="dialog">Dialog</dialog>
<details data-cy="details"><summary data-cy="summary">Summary</summary>body</details>
<ul role="menu" hidden data-cy="menu"><li role="menuitem" data-cy="menuitem">Delete</li></ul>
<div style="display: none"><button data-cy="hidden-button">Hidden</button></div>
<div role="spinbutton" aria-label="Spin" data-cy="spin">1</div>
<div role="combobox" aria-label="Combo" data-cy="combo"></div>
</body></html>`;

const flatten = (element) => [element, ...(element.children ?? []).flatMap(flatten)];

// A driver started on a page served from this process, in the test's headless Chromium.
async function startedOn(t, page) {
  const server = createServer((_request, response) => response.writeHead(200, { "content-type": "text/html" }).end(page));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-roles-")), launchOptions });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: `http://127.0.0.1:${server.address().port}`, test_id_attribute: "data-cy" } });
  return driver;
}

test("find by role, and by role and name, agrees with look on every element of a page", async (t) => {
  const driver = await startedOn(t, PAGE);

  const looked = flatten((await driver.look({ target: "window" })).tree).filter((element) => element.test_id !== null);
  assert.ok(looked.length >= 45, `look gave ${looked.length} elements a role`);
  const missed = [];
  for (const element of looked) {
    const byRole = await driver.find({ role: element.role, test_id: element.test_id }).catch(() => ({ elements: [] }));
    if (!byRole.elements.some((each) => each.handle === element.handle)) missed.push(`${element.test_id} as ${element.role}`);
    if (element.name === null) continue;
    const byName = await driver.find({ role: element.role, name: element.name, test_id: element.test_id }).catch(() => ({ elements: [] }));
    if (!byName.elements.some((each) => each.handle === element.handle)) missed.push(`${element.test_id} as ${element.role} named ${element.name}`);
  }
  assert.deepEqual(missed, [], "find by look's role misses these");

  const roleOf = new Map(looked.map((element) => [element.test_id, element.role]));
  const strays = [];
  for (const role of new Set(roleOf.values())) {
    const found = await driver.find({ role });
    assert.ok(!found.more, `the page has more ${role} elements than a find describes, so strays past them go unseen`);
    for (const element of found.elements) {
      if (element.role !== role) strays.push(`${element.test_id ?? element.text ?? element.name} found as ${role}, looks ${element.role}`);
    }
  }
  assert.deepEqual(strays, [], "find by role answers elements look gives another role");
  assert.equal(roleOf.get("hidden-button"), "button");
  assert.equal(looked.find((element) => element.test_id === "upper").name, "Save upper", "a name is the text as written, not as CSS transforms it");
  assert.equal(looked.find((element) => element.test_id === "row").name, "H C", "a row's cells are apart in its name");
  assert.equal(roleOf.get("header-in-main"), "group", "a header inside main is no banner, a group by its test id");
});

test("a name leaves out aria-hidden children in look and in find, and a hidden element is found by its name", async (t) => {
  const driver = await startedOn(
    t,
    `<!doctype html><html><body>
<button data-cy="icon-button"><span aria-hidden="true">delete</span>Delete</button>
<button data-cy="starred">Save <span aria-hidden="true">*</span></button>
<div style="display: none"><button data-cy="hidden-button">Hidden</button></div>
</body></html>`,
  );
  const nameOf = new Map(flatten((await driver.look({ target: "window" })).tree).map((element) => [element.test_id, element.name]));
  assert.equal(nameOf.get("icon-button"), "Delete", "an aria-hidden icon is not in the name");
  assert.equal(nameOf.get("starred"), "Save", "an aria-hidden mark is not in the name");
  for (const [testId, name] of [["icon-button", "Delete"], ["starred", "Save"], ["hidden-button", "Hidden"]]) {
    const found = await driver.find({ role: "button", name }).catch(() => ({ elements: [] }));
    assert.deepEqual(found.elements.map((each) => each.test_id), [testId], `a button named ${name}`);
  }
});

// On a page of their own: PAGE already holds as many text elements as one find describes.
test("a separator, a progress bar, a meter and a figure are other, an output text, in look and in find", async (t) => {
  const driver = await startedOn(
    t,
    `<!doctype html><html><body>
<hr data-cy="separator">
<progress value="1" max="2" aria-label="Progress" data-cy="progress"></progress>
<meter value="1" max="2" aria-label="Meter" data-cy="meter"></meter>
<figure data-cy="figure"></figure>
<output data-cy="output">Out</output>
</body></html>`,
  );

  const looked = flatten((await driver.look({ target: "window" })).tree).filter((element) => element.test_id !== null);
  const roleOf = new Map(looked.map((element) => [element.test_id, element.role]));
  assert.deepEqual(Object.fromEntries(roleOf), { separator: "other", progress: "other", meter: "other", figure: "other", output: "text" });

  for (const element of looked) {
    const found = await driver.find({ role: element.role, test_id: element.test_id });
    assert.ok(found.elements.some((each) => each.handle === element.handle), `${element.test_id} is not found as ${element.role}`);
  }
  const groups = await driver.find({ role: "group" }).catch(() => ({ elements: [] }));
  const implicit = new Set(["separator", "progress", "meter", "figure", "output"]);
  assert.deepEqual(groups.elements.filter((each) => implicit.has(each.test_id)), [], "an element with an implicit role is no test-id group");
});

test("the window is found by its role and by the page's title, as look names it", async (t) => {
  const driver = await startedOn(t, PAGE);
  const { children: _children, ...window_ } = (await driver.look({ target: "window" })).tree;
  assert.deepEqual((await driver.find({ role: "window" })).elements, [window_]);
  assert.deepEqual((await driver.find({ role: "window", name: "Roles" })).elements, [window_]);
  assert.deepEqual((await driver.read({ handle: window_.handle })).element, window_);
  for (const other of [{ name: "Other" }, { test_id: "main" }, { within: window_.handle }]) {
    await assert.rejects(driver.find({ role: "window", ...other }), (error) => error.code === "not_found");
  }
});

test("what an element's blocks and lines say is apart in its text, and that text finds it", async (t) => {
  const driver = await startedOn(
    t,
    `<!doctype html><html><head><meta charset="utf-8"></head><body>
<div data-cy="lines">Advert<br>728 × 90<br>300 × 250</div>
<p data-cy="spans">Notice<span style="display: block">first</span><span style="display: block">second</span></p>
<div data-cy="flex" style="display: flex">Left<span>right</span></div>
<p data-cy="words">Save <b>3</b> dra<i>ft</i>s, it's "a &gt;&gt; b"</p>
<h2 data-cy="heading">How it was made</h2>
<button data-cy="button"><span>Go</span><small style="display: block">now</small></button>
<ul><li data-cy="item"><div>Row</div><div>1</div></li></ul>
<div id="host"></div><script>host.attachShadow({ mode: "open" }).innerHTML = "<p>In the shadow</p>"</script>
<input type="submit" value="Send" data-cy="send">
<div data-cy="slot">Publicity<!-- the box --><div><span>970 × 250</span><span style="display: none">300 × 250</span></div></div>
</body></html>`,
  );
  const looked = new Map(flatten((await driver.look({ target: "window" })).tree).map((element) => [element.test_id, element]));
  // What the page leaves out of its layout (the size of another width) is in no text.
  const texts = { lines: "Advert 728 × 90 300 × 250", spans: "Notice first second", flex: "Left right", words: `Save 3 drafts, it's "a >> b"`, heading: "How it was made", button: "Go now", item: "Row 1", slot: "Publicity 970 × 250" };
  const idsOf = async (locator) => (await driver.find(locator).catch(() => ({ elements: [] }))).elements.map((each) => each.test_id);
  for (const [testId, text] of Object.entries(texts)) {
    const { role } = looked.get(testId);
    assert.equal(looked.get(testId).text, text);
    assert.deepEqual(await idsOf({ text }), [testId], text);
    assert.deepEqual(await idsOf({ role, text }), [testId], `${text} as ${role}`);
  }
  // A list item's name is its text, a heading's words are its text and its name, and its role is no text.
  assert.deepEqual(await idsOf({ role: "listitem", name: "Row 1" }), ["item"]);
  assert.deepEqual(await idsOf({ name: "How it was made" }), ["heading"]);
  assert.deepEqual(await idsOf({ role: "text", text: "How it was made" }), []);
  // A line of an element's own finds it: a word over a box, a line between line breaks; a text beside a block.
  for (const [line, testId] of [["Publicity", "slot"], ["Advert", "lines"], ["728 × 90", "lines"], ["Notice", "spans"], ["Left", "flex"]]) {
    assert.deepEqual(await idsOf({ text: line }), [testId], line);
    assert.deepEqual(await idsOf({ role: "text", text: line }), [testId], `${line} as text`);
  }
  // A whole text is never a part of a line, another case or words beside others in their line; no text holds what is left out of the layout.
  for (const part of ["row 1", "How it was", "Save", "drafts", "300 × 250 300"]) assert.deepEqual(await idsOf({ text: part, whole_text_only: true }), [], part);
  for (const part of ["300 × 250 300", "Publicity 970 × 250 300 × 250"]) assert.deepEqual(await idsOf({ text: part }), [], part);
  assert.deepEqual(await idsOf({ text: "In the shadow" }), [null]);
  assert.deepEqual(await idsOf({ text: "Send" }), ["send"]);
});

test("a text finds the elements that contain it, in any case: the whole ones first, then the shortest, and only the innermost", async (t) => {
  const many = Array.from({ length: 25 }, (_none, index) => `<li>Lote ${index + 1}</li>`).join("");
  const driver = await startedOn(
    t,
    `<!doctype html><html><head><meta charset="utf-8"><title>Runs</title></head><body><main>
<p data-cy="intro">The runs of a ticket, with every step each of them took.</p>
<p data-cy="short">Past runs</p>
<div role="tablist"><button role="tab" data-cy="tab">Runs</button><a href="/runs" data-cy="link"><span>RUNS</span></a></div>
<p data-cy="limits">Limites das áreas:
  <a href="/geo">GeoSampa</a>, Prefeitura de São Paulo</p>
<p data-cy="districts">A cidade se divide em distritos de tamanhos <b>muito</b> diferentes.</p>
<a href="/why" data-cy="why">Por que o gasto <b>caiu</b> em 2025? −32%</a>
<p data-cy="status">Not <b>saved</b></p>
<ul>${many}</ul>
</main></body></html>`,
  );
  const find = async (locator) => (await driver.find(locator).catch((error) => (assert.equal(error.code, "not_found"), { elements: [] }))).elements.map((each) => each.test_id);
  // What a tab and a link say is a text as any other: whole, whole in another case, then the shorter before the longer.
  assert.deepEqual(await find({ text: "Runs" }), ["tab", null, "short", "intro"]);
  assert.deepEqual(await find({ role: "tab", text: "Runs" }), ["tab"]);
  assert.deepEqual(await find({ role: "link", text: "runs" }), ["link"]);
  assert.deepEqual(await find({ text: "Limites das áreas:" }), ["limits"]);
  assert.deepEqual(await find({ role: "text", text: "limites  das áreas: geosampa," }), ["limits"], "words over an element's children, their white space collapsed");
  assert.deepEqual(await find({ text: "Distritos" }), ["districts"]);
  assert.deepEqual(await find({ role: "link", text: "gasto caiu" }), ["why"]);
  assert.deepEqual(await find({ role: "button", text: "gasto caiu" }), []);
  assert.deepEqual(await find({ test_id: "status", text: "saved" }), ["status"], "beside another field, any element that contains it");
  assert.deepEqual(await find({ test_id: "status", text: "saved", whole_text_only: true }), []);
  assert.deepEqual(await find({ text: "runs", whole_text_only: true }), []);
  assert.deepEqual(await find({ text: " " }), [], "a blank text is in no element");
  // The answer stays bounded, the whole text first.
  const { elements, more } = await driver.find({ text: "lote 2" });
  assert.deepEqual([elements.length, more, elements[0].text], [7, undefined, "Lote 2"]);
  const broad = await driver.find({ text: "lote" });
  assert.deepEqual([broad.elements.length, broad.more, broad.elements[0].text], [20, true, "Lote 1"]);
  // A name is still the whole one.
  assert.deepEqual(await find({ name: "runs" }), []);
});

test("a link says where it goes and whether that is a new tab, an image its file and a field its placeholder", async (t) => {
  const page = `<!doctype html><html><head><title>Links</title><base href="http://site.test/shop/"></head><body>
<a data-cy="relative" href="cart?x=1#pay">Cart</a><a data-cy="tab" href="https://example.test/" target="_BLANK">Out</a><a data-cy="framed" href="/a" target="side">Framed</a>
<a data-cy="unreadable" href="http://[">Broken</a><a data-cy="as-button" role="button" href="/b">Go</a>
<svg width="20" height="20"><a data-cy="drawn" href="/drawn"><text y="10">Drawn</text></a></svg>
<img data-cy="logo" src="/logo.png" alt="Logo"><img data-cy="inline" src="data:image/gif;base64,R0lGODlhAQABAAAAACw=" alt="Inline">
<input data-cy="email" aria-label="Email" placeholder="you@example.test" value="ada@example.test"><textarea data-cy="notes" aria-label="Notes" placeholder="Notes"></textarea><button data-cy="plain">Plain</button>
</body></html>`;
  const driver = await startedOn(t, page);
  const said = async (testId) => {
    const { url, opens_new_tab, placeholder } = (await driver.find({ test_id: testId })).elements[0];
    return JSON.parse(JSON.stringify({ url, opens_new_tab, placeholder }));
  };
  assert.deepEqual(await said("relative"), { url: "http://site.test/shop/cart?x=1#pay" });
  assert.deepEqual(await said("tab"), { url: "https://example.test/", opens_new_tab: true });
  assert.deepEqual(await said("framed"), { url: "http://site.test/a" });
  assert.deepEqual(await said("unreadable"), { url: "http://[" });
  assert.deepEqual(await said("as-button"), { url: "http://site.test/b" });
  assert.deepEqual(await said("drawn"), { url: "http://site.test/drawn" });
  assert.deepEqual(await said("logo"), { url: "http://site.test/logo.png" });
  assert.deepEqual(await said("inline"), {});
  assert.deepEqual(await said("email"), { placeholder: "you@example.test" });
  assert.deepEqual(await said("notes"), { placeholder: "Notes" });
  assert.deepEqual(await said("plain"), {});
});

test("the item a page marks as the current one is current, not selected", async (t) => {
  const driver = await startedOn(
    t,
    `<!doctype html><html><body><nav><a href="/data" data-cy="page" aria-current="page">Data</a><a href="/a" data-cy="other">A</a>
<a href="/b" data-cy="not" aria-current="false">B</a><a href="/c" data-cy="empty" aria-current="">C</a></nav><button role="tab" aria-selected="true" data-cy="tab">T</button></body></html>`,
  );
  const statesOf = async (id) => (await driver.find({ test_id: id })).elements[0].states.filter((state) => /current|selected/.test(state));
  const states = {};
  for (const id of ["page", "other", "not", "empty", "tab"]) states[id] = await statesOf(id);
  assert.deepEqual(states, { page: ["current"], other: [], not: [], empty: [], tab: ["selected"] });
});

test("a control drawn as its label is in view where the label is", async (t) => {
  const clipped = "position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0 0 0 0); clip-path: inset(50%); margin: -1px; border: 0; padding: 0";
  const radio = (id, hiding, label = "") => `<label style="display: block; height: 20px; ${label}"><span style="${hiding}"><input type="radio" name="layout" data-cy="${id}"></span>${id}</label>`;
  const driver = await startedOn(
    t,
    `<!doctype html><html><body style="margin: 0">${radio("pair", clipped)}${radio("wide", "display: none")}${radio("left-out", clipped, "display: none")}
<input type="radio" data-cy="unlabelled" style="display: none"><div style="height: 4000px"></div>${radio("low", "display: none")}</body></html>`,
  );
  const stateOf = async (id) => (await driver.find({ test_id: id })).elements[0].states.filter((state) => /visible|out_of_view/.test(state)).join();
  const states = {};
  for (const id of ["pair", "wide", "left-out", "unlabelled", "low"]) states[id] = await stateOf(id);
  assert.deepEqual(states, { pair: "visible", wide: "visible", "left-out": "", unlabelled: "", low: "out_of_view" });
});

test("what a scroll would bring into view is out_of_view, and what no scroll reaches is hidden", async (t) => {
  const at = (id, style, inner = id) => `<div data-cy="${id}" style="${style}">${inner}</div>`;
  const driver = await startedOn(
    t,
    `<!doctype html><html><body style="margin: 0">${at("top", "height: 20px")}
${at("list", "height: 40px; overflow: auto", at("space", "height: 200px") + at("row", "height: 20px"))}
${at("folded", "height: 0; overflow: hidden", at("panel", "height: 20px"))}
${at("skip", "position: absolute; left: -9999px; width: 50px; height: 20px")}
${at("drawer", "position: fixed; left: 100vw; top: 0; width: 200px; height: 100vh", at("entry", "height: 20px"))}
${at("not-shown", "visibility: hidden; height: 20px")}<div style="display: none">${at("left-out", "")}</div>
<div style="height: 4000px"></div><h2 data-cy="sources">Sources</h2>${at("low-list", "height: 40px; overflow: auto", at("low-space", "height: 200px") + at("low-row", "height: 20px"))}</body></html>`,
  );
  const stateOf = async (id) => (await driver.find({ test_id: id })).elements[0].states.filter((state) => /visible|out_of_view/.test(state)).join();
  const states = {};
  for (const id of ["top", "row", "sources", "low-row", "panel", "skip", "entry", "not-shown", "left-out"]) states[id] = await stateOf(id);
  assert.deepEqual(states, { top: "visible", row: "out_of_view", sources: "out_of_view", "low-row": "out_of_view", panel: "", skip: "", entry: "", "not-shown": "", "left-out": "" });
  await driver.scroll({ to: "bottom" });
  assert.deepEqual([await stateOf("sources"), await stateOf("top"), await stateOf("low-row")], ["visible", "out_of_view", "out_of_view"]);
});
