import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { keyPress } from "../lib/keys.mjs";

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
