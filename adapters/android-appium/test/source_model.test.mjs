import assert from "node:assert/strict";
import { test } from "node:test";
import { appWindowsOf, boundQueryOf, describe, describeNative, flatten, frameOf, isVisible, nodeAt, nodesAlike, nodeWithKey, parseSource, testIdOf, xpathOf, xpathOfElementsAlike, xpathOfScrollAreasAround, xpathString } from "../lib/source_model.mjs";
import { evaluateXPath } from "./xpath.mjs";

const PACKAGE = "com.tonypine.symphony.qafixture";

export const SOURCE = `<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
<hierarchy index="0" class="hierarchy" rotation="0" width="1080" height="2400">
  <android.widget.FrameLayout index="0" class="android.widget.FrameLayout" package="${PACKAGE}" resource-id="" bounds="[0,0][1080,2400]" displayed="true" enabled="true">
    <android.widget.LinearLayout index="0" class="android.widget.LinearLayout" resource-id="" bounds="[0,0][1080,2400]" displayed="true" enabled="true" scrollable="false">
      <android.widget.Button index="0" class="android.widget.Button" text="Save" resource-id="${PACKAGE}:id/save" content-desc="" bounds="[42,42][300,168]" displayed="true" enabled="true" focused="false" selected="false"/>
      <android.widget.EditText index="1" class="android.widget.EditText" text="Name" hint="Name" resource-id="${PACKAGE}:id/name" content-desc="Name" bounds="[42,168][1038,294]" displayed="true" enabled="true" focused="true"/>
      <android.widget.TextView index="2" class="android.widget.TextView" text="Ready" resource-id="${PACKAGE}:id/status" content-desc="" bounds="[42,294][1038,350]" displayed="true" enabled="true"/>
      <android.widget.CheckBox index="3" class="android.widget.CheckBox" text="Agree" resource-id="" checked="true" bounds="[42,350][300,400]" displayed="true" enabled="false"/>
      <android.widget.ScrollView index="4" class="android.widget.ScrollView" text="" resource-id="${PACKAGE}:id/items" content-desc="Items" scrollable="true" bounds="[42,400][1038,1030]" displayed="true" enabled="true">
        <android.widget.LinearLayout index="0" class="android.widget.LinearLayout" resource-id="" bounds="[42,400][1038,1030]" displayed="true" enabled="true">
          <android.widget.TextView index="0" class="android.widget.TextView" text="Item 1" resource-id="" bounds="[42,400][1038,526]" displayed="true" enabled="true"/>
          <android.widget.TextView index="29" class="android.widget.TextView" text="Item 30 &amp; more" resource-id="" bounds="[0,0][0,0]" displayed="false" enabled="true"/>
        </android.widget.LinearLayout>
      </android.widget.ScrollView>
    </android.widget.LinearLayout>
  </android.widget.FrameLayout>
  <android.widget.FrameLayout index="1" class="android.widget.FrameLayout" package="${PACKAGE}" resource-id="" bounds="[100,600][700,800]" displayed="true" enabled="true">
    <android.widget.ListView index="0" class="android.widget.ListView" resource-id="" bounds="[100,600][700,800]" displayed="true" enabled="true">
      <android.widget.TextView index="0" class="android.widget.TextView" text="Copy" resource-id="android:id/title" bounds="[100,600][700,700]" displayed="true" enabled="true"/>
    </android.widget.ListView>
  </android.widget.FrameLayout>
  <android.widget.FrameLayout index="2" class="android.widget.FrameLayout" package="com.android.systemui" resource-id="" bounds="[0,0][1080,63]" displayed="true" enabled="true">
    <android.widget.TextView index="0" class="android.widget.TextView" text="8:09" resource-id="com.android.systemui:id/status" bounds="[42,0][200,63]" displayed="true" enabled="true"/>
  </android.widget.FrameLayout>
</hierarchy>`;

const byTestId = (root, testId) => flatten(root).find((node) => testIdOf(node.attributes["resource-id"]) === testId);
const byText = (root, text) => flatten(root).find((node) => node.attributes.text === text);

test("the page source becomes a tree whose paths find each node again", () => {
  const root = parseSource(SOURCE);
  assert.equal(root.type, "hierarchy");
  const save = byTestId(root, "save");
  assert.equal(save.path, "/hierarchy[1]/android.widget.FrameLayout[1]/android.widget.LinearLayout[1]/android.widget.Button[1]");
  assert.equal(nodeAt(root, save.path), save);
  assert.equal(nodeAt(root, "/hierarchy[1]/nothing[1]"), null);
  assert.equal(byText(root, "Item 30 & more").parent.parent.attributes["resource-id"], `${PACKAGE}:id/items`);
  assert.throws(() => parseSource("<?xml version='1.0'?>"), /no element/);
});

test("a node's key names its window by package and bounds, so a window opening over the app keeps it", () => {
  const root = parseSource(SOURCE);
  const save = byTestId(root, "save");
  assert.equal(save.key, `/hierarchy[1]/window(${PACKAGE}@[0,0][1080,2400])[1]/android.widget.LinearLayout[1]/android.widget.Button[1]`);
  assert.equal(nodeWithKey(root, save.key), save);

  // A menu opens over the app: UiAutomator2 lists it first, so the app's window moves down a place.
  const windows = /(<android\.widget\.FrameLayout index="0"[\s\S]*?<\/android\.widget\.FrameLayout>)\s*(<android\.widget\.FrameLayout index="1"[\s\S]*?<\/android\.widget\.FrameLayout>)/;
  const menuFirst = parseSource(SOURCE.replace(windows, "$2\n$1"));
  const moved = byTestId(menuFirst, "save");
  assert.notEqual(moved.path, save.path);
  assert.equal(moved.key, save.key);
  assert.equal(nodeWithKey(menuFirst, save.key), moved);
  assert.equal(nodeWithKey(root, "/hierarchy[1]/window(@nowhere)[1]"), null);
});

test("only the app's windows are kept: the system bars' ids never answer for the app's", () => {
  const root = appWindowsOf(parseSource(SOURCE), PACKAGE);
  assert.equal(root.children.length, 2);
  assert.deepEqual(flatten(root).filter((node) => testIdOf(node.attributes["resource-id"]) === "status").map((node) => node.attributes.text), ["Ready"]);
});

test("each node is the protocol's element: role, name, test id without the package, text, value, states", () => {
  const root = parseSource(SOURCE);
  assert.deepEqual(describe(byTestId(root, "save")), {
    role: "button",
    name: "Save",
    test_id: "save",
    text: "Save",
    value: null,
    states: ["enabled", "visible"],
    frame: { x: 42, y: 42, width: 258, height: 126 },
  });
  const name = describe(byTestId(root, "name"));
  assert.deepEqual([name.role, name.name, name.value, name.states], ["textbox", "Name", "", ["enabled", "focused", "visible"]]);
  assert.equal(name.placeholder, "Name");
  assert.deepEqual([describe(byTestId(root, "status")).role, describe(byTestId(root, "status")).text], ["text", "Ready"]);
  const agree = describe(byText(root, "Agree"));
  assert.deepEqual([agree.role, agree.value, agree.states], ["checkbox", true, ["checked", "visible"]]);
  const items = describe(byTestId(root, "items"));
  assert.deepEqual([items.role, items.name], ["list", "Items"]);
  assert.equal(describe(byText(root, "Copy")).role, "menuitem");
  assert.equal(describe(root).role, "window");
  assert.deepEqual(frameOf(root), { x: 0, y: 0, width: 1080, height: 2400 });
  assert.equal(testIdOf(""), null);
  assert.equal(testIdOf("plain"), "plain");
});

test("a node Android does not show, or with no size, is not visible", () => {
  const root = parseSource(SOURCE);
  const last = byText(root, "Item 30 & more");
  assert.equal(isVisible(last), false);
  assert.equal(isVisible(byText(root, "Item 1")), true);
  assert.equal(describe(last).name, "Item 30 & more");
  assert.deepEqual(frameOf({ attributes: {}, children: [] }), { x: 0, y: 0, width: 0, height: 0 });
});

test("a find's XPath matches each node of the app by the role, name, test id and text describe gives it, exactly", () => {
  const root = parseSource(SOURCE);
  const app = flatten(root).filter((node) => node.type !== "hierarchy" && (node.attributes.package ?? PACKAGE) === PACKAGE && !flatten(root).some((window) => window.attributes.package === "com.android.systemui" && flatten(window).includes(node)));
  assert.equal(app.length, 13, "both of the app's windows");
  for (const node of app) {
    const described = describe(node);
    for (const field of ["role", "name", "test_id", "text"].filter((each) => described[each] !== null)) {
      const found = evaluateXPath(xpathOf({ [field]: described[field] }, PACKAGE), root);
      assert.ok(found.includes(node), `${node.path} is not found by its ${field} ${described[field]}`);
      for (const other of found) assert.equal(describe(other)[field], described[field], `${other.path} is found by ${field} ${described[field]}`);
    }
  }
  assert.deepEqual(evaluateXPath(xpathOf({ text: "8:09" }, PACKAGE), root), [], "the system bars are not the app's");
  assert.deepEqual(evaluateXPath(xpathOf({ test_id: "sav" }, PACKAGE), root), []);
  assert.deepEqual(evaluateXPath(xpathOf({ name: "save" }, PACKAGE), root), []);
  assert.equal(xpathOf({ role: "heading" }, PACKAGE), null, "no view class is a heading");
  const items = byTestId(root, "items");
  assert.deepEqual(evaluateXPath(xpathOf({ role: "text" }, PACKAGE, { within: true }), root, items).map((node) => describe(node).text), ["Item 1", "Item 30 & more"]);
  assert.equal(xpathOf({ role: "text" }, PACKAGE, { limit: 1 }), `(${xpathOf({ role: "text" }, PACKAGE)})[position() <= 1]`);
  assert.deepEqual(evaluateXPath(xpathOf({ role: "text" }, PACKAGE, { within: true, limit: 1 }), root, items).map((node) => describe(node).text), ["Item 1"]);
});

test("a part of a text finds the nodes that contain it in any case, and none whose whole text it is", () => {
  const root = parseSource(SOURCE.replace('text="Ready"', 'text="Áreas  à&#160;venda, it&apos;s &quot;new&quot;"'));
  const found = (text) => evaluateXPath(xpathOf({ text }, PACKAGE, { partOfText: true }), root).map((node) => describe(node).text);
  for (const part of ["áreas à", "ÁREAS À VENDA", `it's "NEW"`]) assert.deepEqual(found(part), [`Áreas  à\u00a0venda, it's "new"`], part);
  assert.deepEqual(found("item"), ["Item 1", "Item 30 & more"]);
  assert.deepEqual(found("Item 1"), [], "the whole text");
  assert.deepEqual(found("nowhere"), []);
});

test("a part of a name finds the nodes whose name contains it in any case, a text box by its hint", () => {
  const root = parseSource(SOURCE.replace('content-desc="Name"', 'content-desc=""'));
  const found = (fields) => evaluateXPath(xpathOf(fields, PACKAGE, { partOfName: true }), root).map((node) => describe(node).name);
  assert.deepEqual(found({ name: "ITEM" }), ["Items", "Item 1", "Item 30 & more"]);
  assert.deepEqual(found({ role: "textbox", name: "nam" }), ["Name"]);
  assert.deepEqual(found({ role: "button", name: "item" }), []);
});

test("a text box is named by its hint, never by what was typed into it", () => {
  const typed = SOURCE.replace('text="Name" hint="Name"', 'text="Ada" hint="Name"').replace('content-desc="Name"', 'content-desc=""');
  const root = parseSource(typed);
  const name = byTestId(root, "name");
  assert.deepEqual([describe(name).name, describe(name).value], ["Name", "Ada"]);
  assert.deepEqual(evaluateXPath(xpathOf({ role: "textbox", name: "Name" }, PACKAGE), root), [name]);
  assert.deepEqual(evaluateXPath(xpathOf({ name: "Ada" }, PACKAGE), root), []);
});

test("a find's strings are XPath literals, whatever quotes they hold", () => {
  assert.equal(xpathString("Save"), '"Save"');
  assert.equal(xpathString('Say "hi"'), `'Say "hi"'`);
  const both = `Say "hi" \\ it's (1)`;
  const root = parseSource(SOURCE.replace('text="Save"', `text="${both.replace(/"/g, "&quot;")}"`));
  assert.equal(xpathString(both), `concat("Say ", '"', "hi", '"', " \\ it's (1)")`);
  assert.deepEqual(evaluateXPath(xpathOf({ role: "button", name: both }, PACKAGE), root), [byTestId(root, "save")]);
});

test("an element's scroll area is found by XPath among its ancestors", () => {
  const root = parseSource(SOURCE);
    assert.deepEqual(evaluateXPath(xpathOfScrollAreasAround(PACKAGE), root, byText(root, "Item 30 & more")), [byTestId(root, "items")]);
  assert.deepEqual(evaluateXPath(xpathOfScrollAreasAround(PACKAGE), root, byTestId(root, "save")), []);
});

test("an element's own attributes read as the page source's node does; a look's node is found by its narrowed XPath", () => {
  const root = parseSource(SOURCE);
  const save = byTestId(root, "save");
  const attributes = { class: "android.widget.Button", "resource-id": `${PACKAGE}:id/save`, "content-desc": "", text: "Save", hint: null, checked: "false", enabled: "true", selected: "false", focused: "false", displayed: "true", scrollable: "false" };
  assert.deepEqual(describeNative(attributes, { x: 42, y: 42, width: 258, height: 126 }), describe(save));
  assert.equal(boundQueryOf(save), `${save.path}[@resource-id="${PACKAGE}:id/save"]`);
  assert.equal(boundQueryOf(byText(root, "Item 1")), `${byText(root, "Item 1").path}[@text="Item 1"]`);
  const app = appWindowsOf(parseSource(SOURCE), PACKAGE);
  for (const node of flatten(app).filter((each) => each.type !== "hierarchy")) {
    const attributes = { class: node.attributes.class ?? node.type, "resource-id": node.attributes["resource-id"] ?? "", text: node.attributes.text ?? "", "content-desc": node.attributes["content-desc"] ?? "" };
    const paths = (nodes) => nodes.map((each) => each.path);
    assert.deepEqual(paths(nodesAlike(app, attributes)), paths(evaluateXPath(xpathOfElementsAlike(attributes, PACKAGE), root)), "the app's nodes alike an element are those its XPath finds on the whole source, in order");
    assert.ok(nodesAlike(app, attributes).includes(node));
  }
});
