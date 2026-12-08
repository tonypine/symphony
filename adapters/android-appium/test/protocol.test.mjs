import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { errorObject, fromWebDriver } from "../lib/errors.mjs";
import { FIND_LIMIT, PROTOCOL, answer, TOOLS } from "../lib/protocol.mjs";

const capabilities = JSON.parse(readFileSync(new URL("../capabilities.json", import.meta.url), "utf8"));
const identity = { adapter: "android-appium", version: "1.0.0", capabilities };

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
  const driver = { hover: () => assert.fail("the driver was called") };
  await assert.rejects(answer({ identity, driver }, { method: "hover", params: {} }), (error) => error.code === "gap");
  await assert.rejects(answer({ identity, driver }, { method: "look", params: { crop: { x: 0, y: 0, width: 1, height: 1 } } }), (error) => error.code === "gap");
});

test("the adapter needs an Android emulator and Node 22 on its host, and no desktop", () => {
  assert.deepEqual(capabilities.requires, { "android-emulator": true, node: "22" });
});

test("the protocol version and the find limit are the schema's", () => {
  const schema = JSON.parse(readFileSync(new URL("../../../priv/ui_driver/protocol.schema.json", import.meta.url), "utf8"));
  assert.equal(PROTOCOL, schema.protocol);
  assert.equal(FIND_LIMIT, schema.definitions.find_result.properties.elements.allOf[1].maxItems);
});
