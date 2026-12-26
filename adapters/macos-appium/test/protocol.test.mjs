import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { PassThrough, Writable } from "node:stream";
import { test } from "node:test";
import { errorObject, fromWebDriver } from "../lib/errors.mjs";
import { FIND_LIMIT, PROTOCOL, TOOLS, VARIANTS, toolsOf, answer, serve } from "../lib/protocol.mjs";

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

test("an output that fails ends no adapter: it says so once, writes no more, and still stops what it drives", async () => {
  const input = new PassThrough();
  const writes = [];
  const output = new Writable({
    write(chunk, _encoding, done) {
      writes.push(chunk.toString());
      done(Object.assign(new Error("write EPIPE"), { code: "EPIPE" }));
    },
  });
  const said = [];
  const logged = [];
  let isClosed = false;
  const driver = { find: async () => ({ elements: [] }), read: async () => ({ element: {} }), close: async () => (isClosed = true) };

  const served = serve({ input, output, identity, driver, log: (line) => logged.push(line), stderr: (line) => said.push(line) });
  input.write('{"jsonrpc":"2.0","id":1,"method":"find","params":{}}\n');
  await new Promise((resolve) => setTimeout(resolve, 10));
  input.write('{"jsonrpc":"2.0","id":2,"method":"read","params":{}}\n');
  await new Promise((resolve) => setTimeout(resolve, 10));
  input.end();
  await served;

  assert.equal(writes.length, 1, "an answer was written after the output failed");
  assert.deepEqual(said, ["the adapter's output failed (EPIPE): no answer is read any more", "the adapter's input ended: it stops what it drives and exits"]);
  assert.ok(logged.includes("output failed: EPIPE"));
  assert.equal(isClosed, true);
});

test("the three adapters carry the same protocol module", () => {
  const copies = ["web-playwright", "macos-appium", "android-appium"].map((adapter) =>
    readFileSync(new URL(`../../${adapter}/lib/protocol.mjs`, import.meta.url), "utf8"),
  );
  assert.equal(new Set(copies).size, 1);
});
