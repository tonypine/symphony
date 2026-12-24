import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { keyPress, MODIFIER_FLAGS } from "../lib/keys.mjs";

const { enum: KEY_NAMES } = JSON.parse(readFileSync(new URL("../../../priv/ui_driver/protocol.schema.json", import.meta.url), "utf8")).definitions.key_name;

test("every key name of the protocol has an XCUIKeyboardKey of its own, but Android's Back", () => {
  const names = KEY_NAMES.filter((name) => name !== "BrowserBack");
  const keys = names.map((name) => keyPress(name).key);
  assert.equal(new Set(keys).size, names.length);
  assert.ok(keys.every((key) => key.length === 1));
  assert.throws(() => keyPress("BrowserBack"), (error) => error.code === "invalid_params");
});

test("a named key becomes its XCUIKeyboardKey, with its modifiers' flags", () => {
  assert.deepEqual(keyPress("Tab"), { key: "\t", modifierFlags: 0 });
  assert.deepEqual(keyPress("ArrowDown", ["shift", "meta"]), { key: "", modifierFlags: MODIFIER_FLAGS.shift | MODIFIER_FLAGS.meta });
  // XCUIKeyModifierShift, Control, Option and Command.
  assert.deepEqual(
    ["shift", "control", "alt", "meta"].map((modifier) => keyPress("a", [modifier]).modifierFlags),
    [1 << 1, 1 << 2, 1 << 3, 1 << 4],
  );
});

test("a key that is neither one character nor a named key is invalid", () => {
  assert.throws(() => keyPress("Tabb"), (error) => error.code === "invalid_params");
  assert.throws(() => keyPress("a", ["hyper"]), (error) => error.code === "invalid_params");
});
