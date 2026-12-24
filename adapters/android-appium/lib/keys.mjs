// The protocol's key names (protocol.schema.json, key_name) as Android key codes, which
// UiAutomator2's `mobile: pressKey` presses, and its modifiers as KeyEvent meta state flags.
// BrowserBack is the system Back (KEYCODE_BACK, as the web's key table maps it), and NumpadEnter
// the key a text field's IME action answers (KEYCODE_NUMPAD_ENTER, qa_android_key's ime_action).
import { AdapterError } from "./errors.mjs";

export const META_STATE = { shift: 0x1, alt: 0x2, control: 0x1000, meta: 0x10000 };

const NAMED_KEYS = {
  Tab: 61,
  Enter: 66,
  Return: 66,
  Escape: 111,
  BrowserBack: 4,
  NumpadEnter: 160,
  Backspace: 67,
  Delete: 112,
  Insert: 124,
  ArrowUp: 19,
  ArrowDown: 20,
  ArrowLeft: 21,
  ArrowRight: 22,
  Home: 122,
  End: 123,
  PageUp: 92,
  PageDown: 93,
  Space: 62,
  " ": 62,
};

for (let number = 1; number <= 12; number += 1) NAMED_KEYS[`F${number}`] = 130 + number;

const PUNCTUATION = { ",": 55, ".": 56, "\t": 61, "`": 68, "-": 69, "=": 70, "[": 71, "]": 72, "\\": 73, ";": 74, "'": 75, "/": 76, "@": 77, "+": 81 };

// One character's key code, and whether it needs shift; null for a character no key types.
function characterKey(character) {
  if (/^[a-z]$/.test(character)) return { keycode: 29 + character.charCodeAt(0) - 97, shifted: false };
  if (/^[A-Z]$/.test(character)) return { keycode: 29 + character.charCodeAt(0) - 65, shifted: true };
  if (/^[0-9]$/.test(character)) return { keycode: 7 + Number(character), shifted: false };
  if (character in PUNCTUATION) return { keycode: PUNCTUATION[character], shifted: false };
  return null;
}

// One key press for `mobile: pressKey`: its key code and meta state.
export function keyPress(key, modifiers = []) {
  let metastate = 0;
  for (const modifier of modifiers) {
    if (!(modifier in META_STATE)) throw new AdapterError("invalid_params", `${modifier} is not a modifier`);
    metastate |= META_STATE[modifier];
  }
  if (key in NAMED_KEYS) return { keycode: NAMED_KEYS[key], metastate };
  const character = Array.from(key).length === 1 ? characterKey(key) : null;
  if (character === null) {
    throw new AdapterError("invalid_params", `${key} is not a key: a letter, a digit, common punctuation or one of ${Object.keys(NAMED_KEYS).join(", ")}`);
  }
  return { keycode: character.keycode, metastate: character.shifted ? metastate | META_STATE.shift : metastate };
}
