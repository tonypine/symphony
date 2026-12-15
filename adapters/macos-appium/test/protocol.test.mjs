import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { PassThrough } from "node:stream";
import { test } from "node:test";
import { errorObject, fromWebDriver } from "../lib/errors.mjs";
import { FIND_LIMIT, PROTOCOL, TOOLS, VARIANTS, toolsOf, answer, inPixels, serve } from "../lib/protocol.mjs";

const capabilities = JSON.parse(readFileSync(new URL("../capabilities.json", import.meta.url), "utf8"));
const identity = { adapter: "macos-appium", version: "1.0.0", capabilities };

test("a WebDriver error's text reaches the result only as the detail", () => {
  const text = "An unknown server-side error occurred while processing the command.";
  assert.deepEqual(errorObject(new Error(text)), { code: -32603, message: "adapter_fault", data: { detail: text } });
});

test("WebDriver's errors map onto the protocol's codes", () => {
  assert.equal(fromWebDriver(Object.assign(new Error("waited"), { name: "TimeoutError" })).code, "timeout");
  assert.equal(fromWebDriver(new Error("no such element: An element could not be located")).code, "not_found");
  assert.equal(fromWebDriver(Object.assign(new Error("The element identified by \"5\" is not present on the current view"), { name: "stale element reference" })).code, "stale");
  assert.equal(fromWebDriver(new Error("The application under test with bundle id 'x' is not running")).code, "app_crashed");
});


test("every method of the protocol is declared, and each unsupported tool gives a reason", async () => {
  for (const tool of Object.values(TOOLS)) assert.ok(capabilities.tools[tool], `${tool} is not declared`);
  for (const [tool, declaration] of Object.entries(capabilities.tools)) {
    if (declaration.status === "unsupported") assert.ok(declaration.reason, `${tool} gives no reason`);
  }
  const driver = { device: () => assert.fail("the driver was called") };
  await assert.rejects(answer({ identity, driver }, { method: "device", params: {} }), (error) => error.code === "gap");
  await assert.rejects(answer({ identity, driver }, { method: "logs", params: {} }), (error) => error.code === "gap");
});

test("the adapter needs Xcode, the desktop user, Node 22 and its three grants on its host", () => {
  assert.deepEqual(capabilities.requires, {
    xcode: true,
    desktop: "symphony-desktop",
    node: "22",
    "accessibility-grant": true,
    "screen-capture-grant": true,
    "automation-mode-grant": true,
  });
});

test("the protocol version and the find limit are the schema's", () => {
  const schema = JSON.parse(readFileSync(new URL("../../../priv/ui_driver/protocol.schema.json", import.meta.url), "utf8"));
  assert.equal(PROTOCOL, schema.protocol);
  assert.equal(FIND_LIMIT, schema.definitions.find_result.properties.elements.allOf[1].maxItems);
});

test("a cancelled request in progress has its signal aborted, and one not yet started answers timeout without running", async () => {
  const input = new PassThrough();
  const output = new PassThrough();
  const ran = [];
  let lookSignal = null;
  const driver = {
    look: (_params, { signal }) => {
      lookSignal = signal;
      return new Promise((resolve) => signal.addEventListener("abort", () => resolve({ tree: null })));
    },
    find: async () => (ran.push("find"), { elements: [] }),
    read: async () => (ran.push("read"), { element: {} }),
    close: async () => {},
  };
  const lines = [];
  output.on("data", (chunk) => lines.push(...chunk.toString().split("\n").filter(Boolean)));

  const served = serve({ input, output, identity, driver });
  input.write('{"jsonrpc":"2.0","id":1,"method":"look","params":{"target":"screen"}}\n');
  input.write('{"jsonrpc":"2.0","id":2,"method":"find","params":{}}\n');
  input.write('{"jsonrpc":"2.0","id":3,"method":"read","params":{}}\n');
  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.equal(lookSignal.aborted, false);
  input.write('{"jsonrpc":"2.0","method":"$/cancel","params":{"id":2}}\n');
  input.write('{"jsonrpc":"2.0","method":"$/cancel","params":{"id":1}}\n');
  input.write('{"jsonrpc":"2.0","method":"$/cancel","params":{"id":99}}\n');
  input.end();
  await served;

  assert.equal(lookSignal.aborted, true);
  assert.deepEqual(ran, ["read"]);
  assert.deepEqual(lines.map((line) => JSON.parse(line)).map(({ id, result, error }) => [id, result ? "result" : error.message]), [[1, "result"], [2, "timeout"], [3, "result"]]);
});

test("each method's tool and each variant's method and param are the schema's", () => {
  const schema = JSON.parse(readFileSync(new URL("../../../priv/ui_driver/protocol.schema.json", import.meta.url), "utf8"));
  assert.deepEqual(TOOLS, Object.fromEntries(Object.entries(schema.methods).map(([method, { tool }]) => [method, tool])));
  assert.deepEqual(VARIANTS, Object.fromEntries(Object.entries(schema.variants).map(([tool, { method, param, value }]) => [tool, value === undefined ? { method, param } : { method, param, value }])));
});

test("a variant param of null or false asks for no variant, as Symphony reads it; any other value asks for it", () => {
  assert.deepEqual(toolsOf("appearance", { mode: "dark", reduced_motion: false }), ["ui_appearance"]);
  assert.deepEqual(toolsOf("scroll", { lines: null }), ["ui_scroll"]);
  assert.deepEqual(toolsOf("appearance", { mode: "dark", reduced_motion: true }), ["ui_appearance", "ui_appearance.reduced_motion"]);
  assert.deepEqual(toolsOf("scroll", { to: "bottom", lines: 0 }), ["ui_scroll", "ui_scroll.edge", "ui_scroll.lines"]);
  assert.deepEqual(toolsOf("look", { target: "window" }), ["ui_look", "ui_look.window"], "a variant with a value is asked for by that value alone");
  assert.deepEqual(toolsOf("look", { target: "crop", crop: { x: 0, y: 0, width: 1, height: 1 } }), ["ui_look", "ui_look.crop"]);
});

test("the three adapters carry the same protocol module", () => {
  const copies = ["web-playwright", "macos-appium", "android-appium"].map((adapter) =>
    readFileSync(new URL(`../../${adapter}/lib/protocol.mjs`, import.meta.url), "utf8"),
  );
  assert.equal(new Set(copies).size, 1);
});

test("inPixels puts a driver's own unit in the screenshot's pixels, both ways, asking the scale only for a call that carries a coordinate", async () => {
  const calls = [];
  let asked = 0;
  const driver = {
    find: async (params) => (calls.push(["find", params]), { elements: [{ role: "button", frame: { x: 10, y: 20, width: 30, height: 40 }, states: [], handle: "1.0", children: [{ frame: { x: 1, y: 2, width: 3, height: 4 } }] }] }),
    click: async (params) => (calls.push(["click", params]), {}),
    scroll: async (params) => (calls.push(["scroll", params]), { moved: { x: 0, y: 50 }, scroll_area: { x: 0, y: 0, width: 100, height: 60 } }),
    resize: async (params) => (calls.push(["resize", params]), { width: 400, height: 300 }),
    look: async (params) => (calls.push(["look", params]), { picture: "p.png", width: 800, height: 600, frame: { x: 10, y: 20, width: 400, height: 300 }, not_shown: [{ role: "menu", name: null, frame: { x: 1, y: 2, width: 3, height: 4 } }], tree: { frame: { x: 0, y: 0, width: 400, height: 300 } } }),
    catalog_draw: async (params) => (calls.push(["catalog_draw", params]), { pictures: [] }),
    status: async () => ({ state: "running" }),
    close: () => "closed",
  };
  const pixels = inPixels(driver, async () => (asked++, 2));

  assert.deepEqual(await pixels.status({}), { state: "running" });
  assert.equal(asked, 0, "a call with no coordinate asks no scale");
  const [found] = (await pixels.find({ test_id: "save" })).elements;
  assert.deepEqual(found.frame, { x: 20, y: 40, width: 60, height: 80 });
  assert.deepEqual(found.children[0].frame, { x: 2, y: 4, width: 6, height: 8 });
  await pixels.click({ target: { point: { x: 100, y: 60 } } });
  assert.deepEqual(calls.at(-1), ["click", { target: { point: { x: 50, y: 30 } } }]);
  assert.deepEqual(await pixels.scroll({ target: { handle: "1.0" }, y: 100 }), { moved: { x: 0, y: 100 }, scroll_area: { x: 0, y: 0, width: 200, height: 120 } });
  assert.deepEqual(calls.at(-1), ["scroll", { target: { handle: "1.0" }, y: 50 }]);
  assert.deepEqual(await pixels.resize({ width: 801, height: 600 }), { width: 800, height: 600 });
  assert.deepEqual(calls.at(-1), ["resize", { width: 401, height: 300 }]);
  const look = await pixels.look({ target: "crop", crop: { x: 10, y: 10, width: 100, height: 50 } });
  assert.deepEqual(calls.at(-1), ["look", { target: "crop", crop: { x: 5, y: 5, width: 50, height: 25 } }]);
  assert.deepEqual([look.width, look.height, look.tree.frame.width], [800, 600, 800], "the picture's own size is pixels already");
  assert.deepEqual(look.frame, { x: 20, y: 40, width: 800, height: 600 }, "what the picture shows is the screen's pixels");
  assert.deepEqual(look.not_shown[0].frame, { x: 2, y: 4, width: 6, height: 8 });
  await pixels.catalog_draw({ component: "Row", state: "rest", width: 2881 });
  assert.deepEqual(calls.at(-1), ["catalog_draw", { component: "Row", state: "rest", width: 1441 }], "a width drawn at is asked in pixels, and is whole points");
  assert.equal(pixels.close(), "closed", "what is not a method of the protocol is the driver's own");
});
