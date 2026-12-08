import assert from "node:assert/strict";
import { test } from "node:test";
import { describe, flatten, isVisible, nodeAt, nodeWithSignature, parseSource, queryOf, scrollAreaOf, signatureOf } from "../lib/source_model.mjs";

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

// On ci-macos every click answered "no longer in the view": WebDriverAgentMac read
// /XCUIElementTypeApplication[1]/… as ./XCUIElementTypeApplication[1]/…, a child of the app.
test("an XPath names the path below the app, since WebDriverAgentMac reads it from the app's element", () => {
  const all = flatten(parseSource(SOURCE));
  assert.equal(queryOf(all[0].path), ".");
  assert.equal(queryOf(all[2].path), "/XCUIElementTypeWindow[1]/XCUIElementTypeButton[1]");
});

test("a signature finds its element wherever it now is, by identifier, else by name", () => {
  const [, , save, , , , , , last] = flatten(parseSource(SOURCE));
  const moved = parseSource(
    SOURCE.replace("<XCUIElementTypeButton ", '<XCUIElementTypeButton identifier="cancel" title="Cancel" x="1" y="1" width="9" height="9"/>\n    <XCUIElementTypeButton ').replace(
      '<XCUIElementTypeStaticText identifier="" label="Item 1"',
      '<XCUIElementTypeStaticText identifier="" label="Item 0" value="Item 0" x="120" y="200" width="200" height="20"/>\n      <XCUIElementTypeStaticText identifier="" label="Item 1"',
    ),
  );
  assert.equal(nodeWithSignature(moved, signatureOf(save)).path, "/XCUIElementTypeApplication[1]/XCUIElementTypeWindow[1]/XCUIElementTypeButton[2]");
  assert.equal(nodeWithSignature(moved, signatureOf(last)).attributes.label, "Item 30 & more");
  assert.equal(nodeWithSignature(parseSource(SOURCE.replace('identifier="save"', 'identifier="cancel"')), signatureOf(save)), null);
});

test("among elements alike, a signature finds the one at its path, else the one at its frame", () => {
  const twins = (first, second) =>
    parseSource(`<XCUIElementTypeApplication><XCUIElementTypeWindow>
      <XCUIElementTypeButton identifier="row" title="Open" x="${first}" y="0" width="10" height="10"/>
      <XCUIElementTypeButton identifier="row" title="Open" x="${second}" y="0" width="10" height="10"/>
    </XCUIElementTypeWindow></XCUIElementTypeApplication>`);
  const second = flatten(twins(0, 50))[3];
  assert.equal(nodeWithSignature(twins(0, 50), signatureOf(second)).attributes.x, "50");
  const signature = { ...signatureOf(second), path: "/elsewhere" };
  assert.equal(nodeWithSignature(twins(50, 0), signature).path, second.path.replace("Button[2]", "Button[1]"));
  assert.equal(nodeWithSignature(twins(1, 2), signature), null);
});
