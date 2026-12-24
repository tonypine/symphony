import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { keyPress } from "../lib/keys.mjs";

const { enum: KEY_NAMES } = JSON.parse(readFileSync(new URL("../../../priv/ui_driver/protocol.schema.json", import.meta.url), "utf8")).definitions.key_name;

test("every key name of the protocol has a key code of its own", () => {
  const codes = KEY_NAMES.map((name) => keyPress(name).keycode);
  assert.equal(new Set(codes).size, KEY_NAMES.length);
  assert.deepEqual([keyPress("Space").keycode, keyPress("Insert").keycode], [62, 124]);
});

test("named keys, characters and modifiers become Android key codes and meta state", () => {
  assert.deepEqual(keyPress("Tab"), { keycode: 61, metastate: 0 });
  assert.deepEqual(keyPress("Enter", ["control", "shift"]), { keycode: 66, metastate: 0x1001 });
  assert.deepEqual(keyPress("a", ["meta"]), { keycode: 29, metastate: 0x10000 });
  assert.deepEqual(keyPress("Z"), { keycode: 54, metastate: 0x1 });
  assert.deepEqual(keyPress("7"), { keycode: 14, metastate: 0 });
  assert.deepEqual(keyPress("/", ["alt"]), { keycode: 76, metastate: 0x2 });
  assert.deepEqual(keyPress("F12"), { keycode: 142, metastate: 0 });
  assert.deepEqual(keyPress("BrowserBack"), { keycode: 4, metastate: 0 });
  assert.deepEqual(keyPress("NumpadEnter"), { keycode: 160, metastate: 0 });
});

test("a key no Android key types, or an unknown modifier, is invalid", () => {
  assert.throws(() => keyPress("Hyper"), (error) => error.code === "invalid_params");
  assert.throws(() => keyPress("é"), (error) => error.code === "invalid_params");
  assert.throws(() => keyPress("a", ["fn"]), (error) => error.code === "invalid_params");
});
