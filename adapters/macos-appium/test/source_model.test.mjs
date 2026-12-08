import assert from "node:assert/strict";
import { test } from "node:test";
import { describe, flatten, isVisible, nodeAt, parseSource, scrollAreaOf } from "../lib/source_model.mjs";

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
  assert.equal(last.path, "/XCUIElementTypeApplication[1]/XCUIElementTypeWindow[1]/XCUIElementTypeScrollView[1]/XCUIElementTypeStaticText[2]");
  assert.equal(nodeAt(root, last.path), last);
  assert.equal(last.attributes.label, "Item 30 & more");
});

test("each node reads as the protocol's element", () => {
  const [, , save, status, name, agree, items] = flatten(parseSource(SOURCE));
  assert.deepEqual(describe(save), { role: "button", name: "Save", test_id: "save", text: "Save", value: null, states: ["enabled", "visible"], frame: { x: 120, y: 120, width: 80, height: 30 } });
  assert.equal(describe(status).text, "Ready");
  assert.equal(describe(status).name, null);
  assert.deepEqual([describe(name).role, describe(name).name, describe(name).value], ["textbox", "Name", ""]);
  assert.deepEqual([describe(agree).value, describe(agree).states], [true, ["checked", "visible"]]);
  assert.equal(describe(items).role, "list");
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
