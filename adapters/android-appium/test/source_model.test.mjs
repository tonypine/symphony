import assert from "node:assert/strict";
import { test } from "node:test";
import { describe, flatten, frameOf, isVisible, nodeAt, parseSource, scrollAreaOf, testIdOf } from "../lib/source_model.mjs";

const PACKAGE = "com.tonypine.symphony.qafixture";

export const SOURCE = `<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
<hierarchy index="0" class="hierarchy" rotation="0" width="1080" height="2400">
  <android.widget.FrameLayout index="0" class="android.widget.FrameLayout" resource-id="" bounds="[0,0][1080,2400]" displayed="true" enabled="true">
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
  <android.widget.FrameLayout index="1" class="android.widget.FrameLayout" resource-id="" bounds="[100,600][700,800]" displayed="true" enabled="true">
    <android.widget.ListView index="0" class="android.widget.ListView" resource-id="" bounds="[100,600][700,800]" displayed="true" enabled="true">
      <android.widget.TextView index="0" class="android.widget.TextView" text="Copy" resource-id="android:id/title" bounds="[100,600][700,700]" displayed="true" enabled="true"/>
    </android.widget.ListView>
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

test("a node Android does not show, or with no size, is not visible; its scroll area is the scrollable ancestor", () => {
  const root = parseSource(SOURCE);
  const last = byText(root, "Item 30 & more");
  assert.equal(isVisible(last), false);
  assert.equal(isVisible(byText(root, "Item 1")), true);
  assert.equal(scrollAreaOf(last), byTestId(root, "items"));
  assert.equal(scrollAreaOf(byTestId(root, "save")), null);
  assert.equal(describe(last).name, "Item 30 & more");
  assert.deepEqual(frameOf({ attributes: {}, children: [] }), { x: 0, y: 0, width: 0, height: 0 });
});
