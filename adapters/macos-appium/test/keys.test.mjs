import assert from "node:assert/strict";
import { test } from "node:test";
import { keyPress, MODIFIER_FLAGS } from "../lib/keys.mjs";

test("a named key becomes its XCUIKeyboardKey, with its modifiers' flags", () => {
  assert.deepEqual(keyPress("Tab"), { key: "\t", modifierFlags: 0 });
  assert.deepEqual(keyPress("ArrowDown", ["shift", "meta"]), { key: "", modifierFlags: MODIFIER_FLAGS.shift | MODIFIER_FLAGS.meta });
  assert.deepEqual(keyPress("a", ["meta"]), { key: "a", modifierFlags: 1 << 20 });
});

test("a key that is neither one character nor a named key is invalid", () => {
  assert.throws(() => keyPress("Tabb"), (error) => error.code === "invalid_params");
  assert.throws(() => keyPress("a", ["hyper"]), (error) => error.code === "invalid_params");
});
