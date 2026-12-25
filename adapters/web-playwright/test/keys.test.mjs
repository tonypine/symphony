import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { keyPress, pressKey } from "../lib/keys.mjs";

const { enum: KEY_NAMES } = JSON.parse(readFileSync(new URL("../../../priv/ui_driver/protocol.schema.json", import.meta.url), "utf8")).definitions.key_name;

test("every key name of the protocol is Playwright's own, but Android's Back, which is refused with what goes back", () => {
  for (const name of KEY_NAMES.filter((name) => name !== "BrowserBack")) assert.equal(keyPress(name), name);
  assert.throws(() => keyPress("BrowserBack"), (error) => error.code === "invalid_params" && /ui_open's `back`/.test(error.detail));
});

test("a key is pressed with its modifiers held, a plus sign with them too", () => {
  assert.equal(keyPress("a", ["control", "shift"]), "Control+Shift+a");
  assert.equal(keyPress("ArrowLeft", ["alt"]), "Alt+ArrowLeft");
  assert.equal(keyPress("+", ["meta"]), "Meta++");
});

// A keyboard as Playwright's: it holds a chord's modifiers before it finds its key unknown.
function keyboardKnowing(...known) {
  const calls = [];
  return {
    calls,
    press: async (chord) => {
      if (!known.includes(chord)) throw new Error(`keyboard.press: Unknown key: "${chord}"`);
      calls.push(`press ${chord}`);
    },
    up: async (key) => calls.push(`up ${key}`),
    insertText: async (text) => calls.push(`insert ${text}`),
  };
}

test("a character the keyboard has no key for is entered as text, in capitals with shift", async () => {
  const keyboard = keyboardKnowing("a");
  await pressKey(keyboard, "a");
  await pressKey(keyboard, "é");
  await pressKey(keyboard, "é", ["shift"]);
  assert.deepEqual(keyboard.calls, ["press a", "insert é", "up Shift", "insert É"]);
});

test("a key the keyboard does not have is refused with why, its modifiers let go", async () => {
  const keyboard = keyboardKnowing();
  await assert.rejects(pressKey(keyboard, "é", ["control"]), (error) => error.code === "invalid_params" && /no key for é.*without modifiers/.test(error.detail));
  await assert.rejects(pressKey(keyboard, "F13"), (error) => error.code === "invalid_params" && /no F13 key/.test(error.detail));
  assert.deepEqual(keyboard.calls, ["up Control"]);
  const closed = { press: async () => Promise.reject(new Error("Target page has been closed")) };
  await assert.rejects(pressKey(closed, "a"), /has been closed/);
});
