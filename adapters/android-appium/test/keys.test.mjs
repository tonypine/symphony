import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { characterText, keyPress } from "../lib/keys.mjs";

const { enum: KEY_NAMES } = JSON.parse(readFileSync(new URL("../../../priv/ui_driver/protocol.schema.json", import.meta.url), "utf8")).definitions.key_name;

test("every key name of the protocol has a key code of its own, but the ones Android has only from API 36", () => {
  const late = KEY_NAMES.filter((name) => /^F(1[3-9]|2\d)$/.test(name));
  const names = KEY_NAMES.filter((name) => !late.includes(name));
  assert.equal(new Set(names.map((name) => keyPress(name).keycode)).size, names.length);
  assert.equal(late.length, 12);
  for (const name of late) assert.throws(() => keyPress(name), (error) => error.code === "invalid_params" && /API 36/.test(error.detail));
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
  assert.throws(() => keyPress("é", ["control"]), (error) => error.code === "invalid_params" && /no key for é.*without modifiers/.test(error.detail));
  assert.throws(() => keyPress("a", ["fn"]), (error) => error.code === "invalid_params");
});

test("a character no key code types is text, in capitals with shift, and only without another modifier", () => {
  assert.deepEqual(["é", "!", "?"].map((character) => characterText(character)), ["é", "!", "?"]);
  assert.deepEqual([characterText("é", ["shift"]), characterText("?", ["shift"])], ["É", "?"]);
  for (const [key, modifiers] of [["é", ["control"]], ["a"], ["+"], ["Tab"], [" "], ["Hyper"]]) assert.equal(characterText(key, modifiers), null, key);
});
