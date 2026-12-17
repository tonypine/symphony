// Whether the screen changed after an action, told from pictures of it: what an app says of itself (an
// element report, a page source, the markup) leaves out unnamed controls, drawn content and menus.
// `true` and `false` are only what is known; anything else says nothing:
//
// - false: past the time a change has to show, a picture is the one from before the action, to the byte.
// - true: what the app says of itself changed, and the picture with it; or the pictures of STILL_MS on end
//   differ from the one before, outside whatever moves among them (a caret that blinks, a spinner) and
//   outside the strip at the top that holds the system's clock.
//
// The same file in each adapter that tells, with the same png.mjs.
import { setTimeout as pause } from "node:timers/promises";
import { decodePng } from "./png.mjs";

// Longer than a caret stays lit or dark.
const STILL_MS = 650;
// When it gives up, however slowly the pictures come: a call has its own bound.
const GIVE_UP_MS = 6_000;
// A channel's difference an eye does not see, as a scaled or blended edge has.
const TOLERANCE = 8;

// `picture` answers a PNG of what shows, or null when there is none in time; `said` what the app says of
// itself as one text, or null; `sure` whether something no picture holds changed (another tab). `within`
// is how long a change has to begin to show; `strip` how many pixels from the top are the system's.
export async function changedBy(action, { picture, said = async () => null, sure = () => false, within, strip = 0, every = 50, giveUp = GIVE_UP_MS }) {
  const before = { picture: await picture(), said: await said() };
  const answer = await action();
  const started = Date.now();
  const decoded = new Map();
  let shots = [];
  for (;;) {
    if (sure()) return { answer, changed: true };
    const at = Date.now();
    const now = { picture: await picture(), said: await said(), at };
    if (sure()) return { answer, changed: true };
    if (now.picture === null || before.picture === null) return { answer };
    const same = now.picture.equals(before.picture);
    // An app too busy with what the action began to say what it shows may still draw it.
    const busy = now.said === null && before.said !== null;
    if (same && at - started >= within) return busy ? { answer } : { answer, changed: false };
    if (!same && before.said !== null && now.said !== null && now.said !== before.said) return { answer, changed: true };
    shots = same ? [] : [...shots, now];
    const spans = (from) => shots.length > from && at - shots[from].at >= STILL_MS;
    while (spans(1)) shots = shots.slice(1);
    if (spans(0) && differs(before.picture, shots.map((shot) => shot.picture), strip, decoded)) return { answer, changed: true };
    // Pictures that come slowly still get to be compared.
    const waited = Date.now() - started;
    if (waited >= giveUp || (waited >= within + 2 * STILL_MS && shots.length >= 3)) return { answer };
    await pause(every);
  }
}

// Whether `pictures` all differ from `before` somewhere none of them moves.
function differs(before, pictures, strip, decoded) {
  const image = (bytes) => {
    const known = [...decoded].find(([each]) => each.equals(bytes));
    if (known) return known[1];
    const read = decodePng(bytes);
    decoded.set(bytes, read);
    return read;
  };
  const from = image(before);
  const [first, ...rest] = pictures.map(image);
  if (from.width !== first.width || from.height !== first.height) return true;
  const moving = rest.reduce((box, each) => boxOf(first, each, box), null);
  const changed = boxOf(from, first, null, (row, column) => row >= strip && !inside(moving, row, column));
  return changed !== null && !isCaret(changed, from.width);
}

// A bar as thin as a caret: pictures that come slowly may all show it lit, and the one before dark.
function isCaret({ top, bottom, left, right }, screenWidth) {
  const width = right - left + 1;
  return width <= Math.max(2, screenWidth / 150) && bottom - top + 1 >= 3 * width;
}

const inside = (box, row, column) => box !== null && row >= box.top && row <= box.bottom && column >= box.left && column <= box.right;

// The box around the pixels two pictures differ in and `counts` takes, widening `box`; null for none.
function boxOf(one, other, box, counts = () => true) {
  const { pixelBytes, depth } = one;
  const step = depth === 16 ? 2 : 1;
  for (let row = 0; row < Math.min(one.height, other.height); row += 1) {
    const [left, right] = [one.rows[row], other.rows[row]];
    if (left.equals(right)) continue;
    for (let index = 0; index < left.length; index += step) {
      if (Math.abs(left[index] - right[index]) <= TOLERANCE) continue;
      const column = Math.floor(index / pixelBytes);
      if (!counts(row, column)) continue;
      box = box === null
        ? { top: row, bottom: row, left: column, right: column }
        : { top: Math.min(box.top, row), bottom: Math.max(box.bottom, row), left: Math.min(box.left, column), right: Math.max(box.right, column) };
    }
  }
  return box;
}
