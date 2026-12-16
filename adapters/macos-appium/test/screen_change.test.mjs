import assert from "node:assert/strict";
import { test } from "node:test";
import { setTimeout as pause } from "node:timers/promises";
import { encodePng } from "../lib/png.mjs";
import { changedBy } from "../lib/screen_change.mjs";

// A white picture of 60 by 40 with black boxes [left, top, width, height].
function drawn(...boxes) {
  const rows = Array.from({ length: 40 }, () => Buffer.alloc(60 * 3, 255));
  for (const [left, top, width, height] of boxes) for (let row = top; row < top + height; row += 1) rows[row].fill(0, left * 3, (left + width) * 3);
  return encodePng({ width: 60, height: 40, colour: 2, rows });
}

const BOX = [10, 20, 8, 8];
const CARET = [40, 20, 1, 10];

// A screen that draws `show(ms since the action, or null before it)`.
async function told(show, options = {}) {
  let acted = null;
  const picture = async () => (await pause(options.slow ?? 0), show(acted === null ? null : Date.now() - acted));
  const { changed } = await changedBy(async () => (acted = Date.now()), { picture, within: 200, every: 20, ...options });
  return changed;
}

test("false is said only of a screen that is, to the byte, the one before", async () => {
  assert.equal(await told(() => drawn(BOX)), false);
  // A box drawn late, yet in time, is a change.
  assert.equal(await told((at) => (at !== null && at > 120 ? drawn(BOX) : drawn())), true);
});

test("a change the app says nothing of is told from the picture, and one it says is told at once", async () => {
  assert.equal(await told((at) => (at === null ? drawn() : drawn(BOX))), true);
  assert.equal(await told((at) => (at === null ? drawn() : drawn(BOX)), { slow: 900 }), true);
  const started = Date.now();
  let words = 0;
  assert.equal(await told((at) => (at === null ? drawn() : drawn(BOX)), { said: async () => String((words += 1)) }), true);
  assert.ok(Date.now() - started < 400);
  // What it says of a thing no one sees is no change of the screen.
  assert.equal(await told(() => drawn(BOX), { said: async () => String((words += 1)) }), false);
});

test("a caret that blinks is no change, and hides none", async () => {
  const blink = () => Math.floor(Date.now() / 250) % 2 === 0;
  const caret = (...boxes) => (blink() ? drawn(CARET, ...boxes) : drawn(...boxes));
  assert.notEqual(await told(() => caret()), true);
  assert.equal(await told((at) => (at === null ? caret() : caret(BOX))), true);
});

test("a caret every picture after shows lit, and the one before dark, is not taken for a change", async () => {
  assert.equal(await told((at) => (at === null ? drawn() : drawn(CARET))), undefined);
});

test("a screen pictured slowly is given up in time", async () => {
  const started = Date.now();
  let turn = 0;
  assert.equal(await told((at) => (at === null ? drawn() : drawn([10 + (turn += 3), 20, 3, 3])), { slow: 400, giveUp: 500 }), undefined);
  assert.ok(Date.now() - started < 2_000);
});

test("what never stands still, and the system's strip, leave it unsaid", async () => {
  let turn = 0;
  const spinner = () => drawn([10 + ((turn += 1) % 12), 20, 3, 3]);
  assert.notEqual(await told(spinner), true);
  assert.equal(await told((at) => (at === null ? drawn([50, 1, 4, 4]) : drawn([50, 1, 2, 4])), { strip: 8 }), undefined);
});

test("a screen that could not be read leaves it unsaid, and what no picture holds is told by the adapter", async () => {
  assert.equal(await told((at) => (at === null ? drawn() : null)), undefined);
  let asked = 0;
  assert.equal(await told(() => drawn(), { said: async () => ((asked += 1) === 1 ? "home" : null) }), undefined);
  asked = 0;
  assert.equal(await told((at) => (at === null ? drawn() : drawn(BOX)), { said: async () => ((asked += 1) === 1 ? "home" : null) }), true);
  assert.equal(await told(() => drawn(), { sure: () => true }), true);
  assert.equal(await told((at) => (at === null ? drawn() : encodePng({ width: 2, height: 1, colour: 2, rows: [Buffer.alloc(6)] }))), true);
});
