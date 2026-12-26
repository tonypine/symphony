import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { PassThrough, Writable } from "node:stream";
import { test } from "node:test";
import { errorObject, fromPlaywright } from "../lib/errors.mjs";
import { FIND_LIMIT, PROTOCOL, TOOLS, VARIANTS, toolsOf, answer, gapReason, logLine, serve } from "../lib/protocol.mjs";

const capabilities = {
  adapter: "web-playwright",
  protocol: 8,
  tools: {
    ui_look: { status: "supported" },
    ui_device: { status: "unsupported", reason: "no device on a desktop browser" },
    "ui_look.crop": { status: "supported" },
    "ui_look.app_report": { status: "unsupported", reason: "no app report on the web" },
  },
  requires: { node: "22" },
};
const identity = { adapter: "web-playwright", version: "1.0.0", capabilities };

function playwrightError(name, message) {
  const error = new Error(message);
  error.name = name;
  return error;
}

test("a Playwright error's text reaches the result only as the detail", () => {
  const text = "locator.click: Element is not attached to the DOM\nCall log:\n  - waiting for locator('#save')";
  const error = errorObject(playwrightError("Error", text));

  assert.deepEqual(error, { code: -32001, message: "stale", data: { detail: text } }, "an element that left the page is stale, as on every platform");
});

test("Playwright's errors map onto the protocol's codes", () => {
  assert.equal(fromPlaywright(playwrightError("TimeoutError", "page.screenshot: Timeout 15000ms exceeded.")).code, "timeout");
  assert.equal(fromPlaywright(new Error("page.goto: Target page, context or browser has been closed")).code, "app_crashed");
  assert.equal(fromPlaywright(new Error('keyboard.press: Unknown key: "Tabb"')).code, "invalid_params");
  assert.equal(fromPlaywright("thrown as a string").detail, "thrown as a string");
});

test("a declared gap answers gap with its reason and never reaches the driver", async () => {
  const driver = { device: () => assert.fail("the driver was called"), look: async () => ({ looked: true }) };

  assert.equal(gapReason(capabilities, "look", { app_report: true }), "no app report on the web");
  assert.equal(gapReason(capabilities, "look", { target: "crop", crop: { x: 0, y: 0, width: 1, height: 1 } }), null);
  await assert.rejects(answer({ identity, driver }, { method: "device", params: { appearance: "dark" } }), (error) => {
    assert.equal(error.code, "gap");
    assert.equal(error.detail, "no device on a desktop browser");
    return true;
  });
  assert.deepEqual(await answer({ identity, driver }, { method: "look", params: { target: "window" } }), { looked: true });
});

test("hello answers the protocol, the adapter and its capabilities", async () => {
  assert.deepEqual(await answer({ identity, driver: {} }, { method: "hello", params: { protocol: 8 } }), { protocol: 8, ...identity });
  await assert.rejects(answer({ identity, driver: {} }, { method: "fly", params: {} }), (error) => error.code === "invalid_params");
});

test("serve answers calls in order, status at once, and closes the driver when its input ends", async () => {
  const input = new PassThrough();
  const output = new PassThrough();
  let closed = false;
  const driver = {
    look: async () => {
      await new Promise((resolve) => setTimeout(resolve, 20));
      return { first: true };
    },
    find: async () => ({ elements: [] }),
    status: async () => ({ state: "running" }),
    close: async () => (closed = true),
  };
  const lines = [];
  output.on("data", (chunk) => lines.push(...chunk.toString().split("\n").filter(Boolean)));

  const served = serve({ input, output, identity, driver });
  input.write('{"jsonrpc":"2.0","id":1,"method":"look","params":{"target":"window"}}\n');
  input.write("not json\n\n");
  input.write('{"jsonrpc":"2.0","id":2,"method":"find","params":{}}\n');
  input.write('{"jsonrpc":"2.0","id":3,"method":"status","params":{}}\n');
  input.end();
  await served;

  assert.deepEqual(lines.map((line) => JSON.parse(line)), [
    { jsonrpc: "2.0", id: 3, result: { state: "running" } },
    { jsonrpc: "2.0", id: 1, result: { first: true } },
    { jsonrpc: "2.0", id: 2, result: { elements: [] } },
  ]);
  assert.equal(closed, true);
});

test("a call that never answers holds neither stop nor the end of the session", async () => {
  const input = new PassThrough();
  const output = new PassThrough();
  let closed = false;
  const driver = {
    look: () => new Promise(() => {}),
    stop: async () => ({ state: "stopped" }),
    close: async () => (closed = true),
  };
  const lines = [];
  output.on("data", (chunk) => lines.push(...chunk.toString().split("\n").filter(Boolean)));

  const served = serve({ input, output, identity, driver, closeGraceMs: 50 });
  input.write('{"jsonrpc":"2.0","id":1,"method":"look","params":{"target":"window"}}\n');
  input.write('{"jsonrpc":"2.0","id":2,"method":"stop","params":{}}\n');
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.deepEqual(lines.map((line) => JSON.parse(line)), [{ jsonrpc: "2.0", id: 2, result: { state: "stopped" } }]);

  input.end();
  await served;
  assert.equal(closed, true);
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
  input.write('{"jsonrpc":"2.0","id":1,"method":"look","params":{"target":"window"}}\n');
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

test("the log has one line per request, with its method, id and outcome but never its params, and says input ended", async () => {
  const input = new PassThrough();
  const output = new PassThrough();
  output.resume();
  const driver = {
    type: async () => ({}),
    find: async () => {
      throw Object.assign(new Error("nothing"), { code: "not_found" });
    },
  };
  const logged = [];
  const told = [];
  const served = serve({ input, output, identity, driver, log: (line) => logged.push(line), stderr: (line) => told.push(line) });
  input.write('{"jsonrpc":"2.0","id":1,"method":"type","params":{"text":"a-typed-secret"}}\n');
  input.write('{"jsonrpc":"2.0","id":2,"method":"no_such","params":{"url":"https://example.com/?token=x"}}\n');
  input.end();
  await served;

  assert.match(logged[0], /^request type id=1 ok \d+ms$/);
  assert.match(logged[1], /^request unknown id=2 invalid_params \d+ms$/);
  assert.equal(logged[2], "input ended");
  assert.doesNotMatch(logged.join("\n"), /a-typed-secret|example\.com|token/);
  assert.deepEqual(told, ["the adapter's input ended: it stops what it drives and exits"]);
  assert.equal(logLine({ id: "x", method: 3 }, "ok", 1), "request unknown id=? ok 1ms");
});
