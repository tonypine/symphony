// The protocol's key names (protocol.schema.json, key_name) as the ones Playwright's `keyboard.press` takes:
// the same but for BrowserBack, which its keyboard does not have. A character it cannot press it refuses itself.
import { AdapterError } from "./errors.mjs";

const MODIFIERS = { shift: "Shift", control: "Control", alt: "Alt", meta: "Meta" };

// One key press for `keyboard.press`: its modifiers and its key, joined.
export function keyPress(key, modifiers = []) {
  if (key === "BrowserBack") throw new AdapterError("invalid_params", "A browser's keyboard has no BrowserBack: go back with ui_open's `back`.");
  return [...modifiers.map((modifier) => MODIFIERS[modifier]), key].join("+");
}
