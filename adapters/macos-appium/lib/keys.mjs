// The protocol's key names (the web's KeyboardEvent.key names) as XCUIKeyboardKey strings, which
// Mac2's `macos: keys` types, and its modifiers as XCUIKeyModifierFlags.
import { AdapterError } from "./errors.mjs";

export const MODIFIER_FLAGS = { shift: 1 << 17, control: 1 << 18, alt: 1 << 19, meta: 1 << 20 };

const NAMED_KEYS = {
  Tab: "\t",
  Enter: "\r",
  Return: "\r",
  Escape: "\u001b",
  Backspace: "\u007f",
  Delete: "\uF728",
  ArrowUp: "\uF700",
  ArrowDown: "\uF701",
  ArrowLeft: "\uF702",
  ArrowRight: "\uF703",
  Home: "\uF729",
  End: "\uF72B",
  PageUp: "\uF72C",
  PageDown: "\uF72D",
  Space: " ",
  " ": " ",
};

for (let number = 1; number <= 19; number += 1) NAMED_KEYS[`F${number}`] = String.fromCharCode(0xf703 + number);

// One key press for `macos: keys`: the key's string and its modifiers' flags.
export function keyPress(key, modifiers = []) {
  const typed = NAMED_KEYS[key] ?? (Array.from(key).length === 1 ? key : null);
  if (typed === null) throw new AdapterError("invalid_params", `${key} is not a key: a single character or one of ${Object.keys(NAMED_KEYS).join(", ")}`);
  let modifierFlags = 0;
  for (const modifier of modifiers) {
    if (!(modifier in MODIFIER_FLAGS)) throw new AdapterError("invalid_params", `${modifier} is not a modifier`);
    modifierFlags |= MODIFIER_FLAGS[modifier];
  }
  return { key: typed, modifierFlags };
}
