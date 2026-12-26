import assert from "node:assert/strict";
import { test } from "node:test";
import { boundQueryOf, describe, flatten, isVisible, matchesFind, nodeAt, nodesMatching, parseSource, queryOf, scrollAreaOf } from "../lib/source_model.mjs";

export const SOURCE = `<?xml version="1.0" encoding="UTF-8"?>
<XCUIElementTypeApplication elementType="2" identifier="" label="Fixture" title="" enabled="true" selected="false" x="0" y="0" width="1440" height="900">
  <XCUIElementTypeWindow identifier="main" title="Fixture" enabled="true" x="100" y="100" width="600" height="400">
    <XCUIElementTypeButton identifier="save" title="Save" label="" enabled="true" selected="false" x="120" y="120" width="80" height="30"/>
    <XCUIElementTypeStaticText identifier="status" value="Ready" label="" enabled="true" x="220" y="120" width="80" height="20"/>
    <XCUIElementTypeTextField identifier="name" label="Name" value="" placeholderValue="Your name" enabled="true" x="120" y="160" width="200" height="24"/>
    <XCUIElementTypeCheckBox identifier="agree" title="Agree" value="1" enabled="false" x="120" y="190" width="80" height="20"/>
    <XCUIElementTypeScrollView identifier="items" enabled="true" x="120" y="220" width="200" height="100">
      <XCUIElementTypeStaticText identifier="" label="Item 1" value="Item 1" enabled="true" x="120" y="220" width="200" height="20"/>
      <XCUIElementTypeStaticText identifier="" label="Item 30 &amp; more" value="Item 30 &amp; more" enabled="true" x="120" y="800" width="200" height="20"/>
    </XCUIElementTypeScrollView>
  </XCUIElementTypeWindow>
</XCUIElementTypeApplication>`;

test("the page source becomes a tree whose paths find each node again", () => {
  const root = parseSource(SOURCE);
  const all = flatten(root);
  assert.equal(all.length, 9);
  const last = all.at(-1);
  assert.equal(last.path, "/XCUIElementTypeApplication[1]/XCUIElementTypeWindow[@identifier=\"main\"][1]/XCUIElementTypeScrollView[1]/XCUIElementTypeStaticText[2]");
  assert.equal(nodeAt(root, last.path), last);
  assert.equal(last.attributes.label, "Item 30 & more");
});

test("each node reads as the protocol's element", () => {
  const [, , save, status, name, agree, items] = flatten(parseSource(SOURCE));
  assert.deepEqual(describe(save), { role: "button", name: "Save", test_id: "save", text: "Save", value: null, states: ["enabled", "visible"], frame: { x: 120, y: 120, width: 80, height: 30 } });
  assert.equal(describe(status).text, "Ready");
  assert.equal(describe(status).name, null);
  assert.deepEqual([describe(name).role, describe(name).name, describe(name).value], ["textbox", "Name", ""]);
  assert.equal(describe(name).placeholder, "Your name");
  assert.equal("placeholder" in describe(save), false);
  assert.deepEqual([describe(agree).value, describe(agree).states], [true, ["checked", "visible"]]);
  assert.equal(describe(items).role, "list");
});

test("a control reads what is chosen in it: its value, or its radio button or segment that is on", () => {
  const item = (name, value) => `<XCUIElementTypeRadioButton label="${name}" value="${value}" enabled="true" x="0" y="0" width="20" height="20"/>`;
  const source = `<XCUIElementTypeApplication x="0" y="0" width="900" height="900">
    <XCUIElementTypePopUpButton identifier="options" value="Small" x="0" y="0" width="80" height="20"/>
    <XCUIElementTypeSlider identifier="volume" value="4" x="0" y="0" width="80" height="20"/>
    <XCUIElementTypeStepper identifier="count" value="2" x="0" y="0" width="80" height="20"/>
    <XCUIElementTypeRadioGroup identifier="density" x="0" y="0" width="80" height="20">${item("Regular", 0)}${item("Compact", 1)}</XCUIElementTypeRadioGroup>
    <XCUIElementTypeRadioGroup identifier="none" x="0" y="0" width="80" height="20">${item("Regular", 0)}</XCUIElementTypeRadioGroup>
  </XCUIElementTypeApplication>`;
  const nodes = flatten(parseSource(source));
  const values = Object.fromEntries(nodes.map(describe).filter((each) => each.test_id).map((each) => [each.test_id, each.value]));
  assert.deepEqual(values, { options: "Small", volume: "4", count: "2", density: "Compact", none: null });
  const compact = describe(nodes.find((node) => node.attributes.label === "Compact"));
  assert.deepEqual([compact.text, compact.states], ["Compact", ["enabled", "selected", "visible"]]);
});

test("a node scrolled out of its scroll area does not show, and the area is found", () => {
  const all = flatten(parseSource(SOURCE));
  const [first, last] = all.slice(-2);
  assert.equal(isVisible(first), true);
  assert.equal(isVisible(last), false);
  assert.equal(scrollAreaOf(last).attributes.identifier, "items");
});

test("a source with no element is refused", () => {
  assert.throws(() => parseSource(`<?xml version="1.0"?>`));
});

// On ci-macos every click answered "no longer in the view": WebDriverAgentMac read
// /XCUIElementTypeApplication[1]/… as ./XCUIElementTypeApplication[1]/…, a child of the app.
test("an XPath names the path below the app, since WebDriverAgentMac reads it from the app's element", () => {
  const all = flatten(parseSource(SOURCE));
  assert.equal(queryOf(all[0].path), ".");
  assert.equal(queryOf(all[2].path), "/XCUIElementTypeWindow[@identifier=\"main\"][1]/XCUIElementTypeButton[1]");
});

test("a find's fields match a node as WebDriverAgentMac's predicate of them did: every field, a name and a test id exact and case-sensitive", () => {
  const all = flatten(parseSource(SOURCE));
  const [app, , save, status, name, , items] = all;
  assert.equal(matchesFind(save, { test_id: "save" }), true);
  assert.equal(matchesFind(save, { role: "button", name: "Save" }), true, "a name is the title when there is no label");
  assert.equal(matchesFind(save, { role: "button", name: "save" }), false);
  assert.equal(matchesFind(save, { role: "link", name: "Save" }), false);
  assert.equal(matchesFind(save, { role: "heading" }), false, "a role no element type maps onto matches nothing");
  assert.equal(matchesFind(name, { name: "Your name" }), true, "a text box is named by its placeholder");
  assert.equal(matchesFind(status, { name: "Your name" }), false);
  assert.equal(matchesFind(status, { text: "Ready" }), true);
  assert.equal(matchesFind(status, { text: "READ" }), true, "a text is contained, in any case");
  assert.equal(matchesFind(status, { text: "Saved" }), false);
  assert.equal(matchesFind(status, { text: "Ready", whole_text_only: true }), true);
  for (const text of ["Read", "ready"]) assert.equal(matchesFind(status, { text, whole_text_only: true }), false);
  assert.equal(matchesFind(items, { text: "items" }), false, "a list bears no text");
  assert.equal(matchesFind(app, { role: "other" }), false, "an Application is a window");
  assert.deepEqual(nodesMatching(app, { role: "text" }).map((node) => describe(node).text), ["Ready", "Item 1", "Item 30 & more"]);
  assert.deepEqual(nodesMatching(items, { role: "list" }), [], "a find within an element never matches the element itself");
});

test("a find by text answers the whole text first, then the shorter before the longer", () => {
  const texts = ["All the runs of a ticket", "Past  runs", "runs", "Runs"].map((label) => `<XCUIElementTypeStaticText label="${label}"/>`).join("");
  const app = parseSource(`<XCUIElementTypeApplication>${texts}</XCUIElementTypeApplication>`);
  const found = (wanted) => nodesMatching(app, wanted).map((node) => node.attributes.label);
  assert.deepEqual(found({ text: "Runs" }), ["Runs", "runs", "Past  runs", "All the runs of a ticket"]);
  assert.deepEqual(found({ text: "past runs" }), ["Past  runs"]);
  assert.deepEqual(found({ text: " " }), [], "a blank text is in no element");
  assert.deepEqual(found({ text: "Runs", whole_text_only: true }), ["Runs"]);
});

test("a text no element has is looked for in the names, the whole one before a part, and never beside a name or as a whole text", () => {
  const boxes = ["Dark mode at night", "Dark mode"].map((title) => `<XCUIElementTypeCheckBox title="${title}"/>`).join("");
  const app = parseSource(`<XCUIElementTypeApplication>${boxes}<XCUIElementTypeTextField label="" placeholderValue="Your name"/></XCUIElementTypeApplication>`);
  const found = (wanted) => nodesMatching(app, wanted).map((node) => node.attributes.title ?? node.attributes.placeholderValue);
  assert.deepEqual(found({ role: "checkbox", text: "Dark mode" }), ["Dark mode"]);
  assert.deepEqual(found({ role: "checkbox", text: "dark" }), ["Dark mode at night", "Dark mode"]);
  assert.deepEqual(found({ role: "textbox", text: "your" }), ["Your name"]);
  assert.deepEqual(found({ text: "at night" }), ["Dark mode at night"]);
  for (const wanted of [{ role: "row", text: "dark" }, { text: "Dark mode", whole_text_only: true }, { text: "dark", name: "Dark mode" }, { text: " " }]) assert.deepEqual(found(wanted), [], JSON.stringify(wanted));
});

test("a look's node is found again by its XPath narrowed by its identifier, else its label", () => {
  const all = flatten(parseSource(SOURCE));
  assert.equal(boundQueryOf(all[0]), ".");
  assert.equal(boundQueryOf(all[2]), '/XCUIElementTypeWindow[@identifier=\"main\"][1]/XCUIElementTypeButton[1][@identifier="save"]');
  assert.equal(boundQueryOf(all.at(-1)), '/XCUIElementTypeWindow[@identifier=\"main\"][1]/XCUIElementTypeScrollView[1]/XCUIElementTypeStaticText[2][@label="Item 30 & more"]');
  const quoted = parseSource(`<XCUIElementTypeApplication><XCUIElementTypeStaticText label="say &quot;hi&quot;"/><XCUIElementTypeStaticText label="it's &quot;x&quot;"/></XCUIElementTypeApplication>`);
  assert.equal(boundQueryOf(flatten(quoted)[1]), `/XCUIElementTypeStaticText[1][@label='say "hi"']`);
  assert.equal(boundQueryOf(flatten(quoted)[2]), "/XCUIElementTypeStaticText[2]");
});

test("a window's path names it by identifier, else title, so a window brought forward keeps its nodes' paths", () => {
  const window = (title) => `<XCUIElementTypeWindow title="${title}" x="0" y="0" width="10" height="10"><XCUIElementTypeButton label="Go" x="0" y="0" width="5" height="5"/></XCUIElementTypeWindow>`;
  const app = (windows) => `<XCUIElementTypeApplication title="App">${windows.join("")}</XCUIElementTypeApplication>`;
  const pathOfGo = (root, title) => flatten(root).find((node) => node.type === "Button" && node.parent.attributes.title === title).path;
  const before = parseSource(app([window("main"), window("deep")]));
  const after = parseSource(app([window("deep"), window("main")]));
  assert.equal(pathOfGo(before, "deep"), pathOfGo(after, "deep"));
  assert.equal(pathOfGo(before, "deep"), '/XCUIElementTypeApplication[1]/XCUIElementTypeWindow[@title="deep"][1]/XCUIElementTypeButton[1]');
});
