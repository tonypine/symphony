import assert from "node:assert/strict";
import { test } from "node:test";
import { boundQueryOf, describe, describeNative, flatten, isVisible, nodeAt, nodeMatching, parseSource, predicateOf, queryOf, scrollAreaOf } from "../lib/source_model.mjs";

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

test("a find's fields are one NSPredicate, every comparison exact, a literal's quotes escaped", () => {
  assert.equal(predicateOf({ test_id: "save" }), 'identifier == "save"');
  assert.equal(predicateOf({ role: "button" }), "elementType IN {9, 17, 16, 14, 13}");
  assert.equal(predicateOf({ role: "heading" }), "FALSEPREDICATE");
  assert.match(predicateOf({ role: "other" }), /^NOT \(elementType IN \{9, /);
  assert.equal(
    predicateOf({ role: "button", name: 'Say "hi" \\ bye' }),
    'elementType IN {9, 17, 16, 14, 13} AND (label == "Say \\"hi\\" \\\\ bye" OR title == "Say \\"hi\\" \\\\ bye" OR (elementType IN {49, 50, 45, 52, 15} AND placeholderValue == "Say \\"hi\\" \\\\ bye"))',
  );
  assert.match(predicateOf({ text: "Ready" }), /^\(elementType IN \{.*48.*\} AND \(value == "Ready" OR label == "Ready" OR title == "Ready"\)\)$/);
  assert.equal(predicateOf({}), "TRUEPREDICATE");
});

test("an element's own attributes read as the page source's node does; it shows when XCTest can hit it", () => {
  const save = flatten(parseSource(SOURCE))[2];
  const attributes = { elementType: "9", identifier: "save", label: "", title: "Save", value: null, placeholderValue: null, enabled: "true", selected: "false", hittable: "true", focused: "false" };
  assert.deepEqual(describeNative(attributes, { x: 120, y: 120, width: 80, height: 30 }), describe(save));
  const hidden = describeNative({ ...attributes, hittable: "false", focused: "true" }, { x: 0, y: 0, width: 80, height: 30 });
  assert.deepEqual(hidden.states, ["enabled", "focused"]);
  assert.equal(describeNative({ elementType: "48", value: "Ready" }, null).text, "Ready");
});

test("a look's node is found again by its XPath narrowed by its identifier, else its label", () => {
  const all = flatten(parseSource(SOURCE));
  assert.equal(boundQueryOf(all[0]), ".");
  assert.equal(boundQueryOf(all[2]), '/XCUIElementTypeWindow[1]/XCUIElementTypeButton[1][@identifier="save"]');
  assert.equal(boundQueryOf(all.at(-1)), '/XCUIElementTypeWindow[1]/XCUIElementTypeScrollView[1]/XCUIElementTypeStaticText[2][@label="Item 30 & more"]');
  const quoted = parseSource(`<XCUIElementTypeApplication><XCUIElementTypeStaticText label="say &quot;hi&quot;"/><XCUIElementTypeStaticText label="it's &quot;x&quot;"/></XCUIElementTypeApplication>`);
  assert.equal(boundQueryOf(flatten(quoted)[1]), `/XCUIElementTypeStaticText[1][@label='say "hi"']`);
  assert.equal(boundQueryOf(flatten(quoted)[2]), "/XCUIElementTypeStaticText[2]");
});

test("a found element's node in a page source is the one of its role, test id and name at its frame", () => {
  const root = parseSource(SOURCE);
  const items = flatten(root)[6];
  assert.equal(nodeMatching(root, describe(items)), items);
  assert.equal(nodeMatching(root, { ...describe(items), frame: { x: 0, y: 0, width: 1, height: 1 } }), null);
});
