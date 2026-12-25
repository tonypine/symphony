// The protocol's key names (protocol.schema.json, key_name) as the ones Playwright's `keyboard.press` takes:
// the same but for the ones its keyboard does not have (BrowserBack, F13 and on), which are refused.
import { AdapterError } from "./errors.mjs";

const MODIFIERS = { shift: "Shift", control: "Control", alt: "Alt", meta: "Meta", control_or_meta: "ControlOrMeta" };

// One key press for `keyboard.press`: its modifiers and its key, joined.
export function keyPress(key, modifiers = []) {
  if (key === "BrowserBack") throw new AdapterError("invalid_params", "A browser's keyboard has no BrowserBack: go back with ui_open's `back`.");
  return [...modifiers.map((modifier) => MODIFIERS[modifier]), key].join("+");
}

// Presses the key, or, for a character Playwright's keyboard (the US layout) has no key for, enters it as text:
// shift alone is its capital. Playwright holds the modifiers before it looks up the key, so they are let go.
export async function pressKey(keyboard, key, modifiers = []) {
  try {
    return await keyboard.press(keyPress(key, modifiers));
  } catch (error) {
    if (!/Unknown key/.test(error.message)) throw error;
  }
  for (const modifier of modifiers) await keyboard.up(MODIFIERS[modifier]);
  if (Array.from(key).length !== 1) throw new AdapterError("invalid_params", `Playwright's keyboard has no ${key} key.`);
  if (modifiers.some((modifier) => modifier !== "shift"))
    throw new AdapterError("invalid_params", `Playwright's keyboard, a US one, has no key for ${key}, so nothing can be pressed with it: press it without modifiers to enter it as text.`);
  await keyboard.insertText(modifiers.length > 0 ? key.toUpperCase() : key);
}
