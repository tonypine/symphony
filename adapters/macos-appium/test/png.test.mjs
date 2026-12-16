import assert from "node:assert/strict";
import { test } from "node:test";
import { cropPng, decodePng, encodePng } from "../lib/png.mjs";

function gradient(width, height) {
  const rows = [];
  for (let y = 0; y < height; y += 1) {
    const row = Buffer.alloc(width * 4);
    for (let x = 0; x < width; x += 1) row.set([x, y, x + y, 255], x * 4);
    rows.push(row);
  }
  return { width, height, colour: 6, rows };
}

test("a PNG encoded is decoded back to the same pixels", () => {
  const image = gradient(7, 5);
  const decoded = decodePng(encodePng(image));
  assert.deepEqual([decoded.width, decoded.height], [7, 5]);
  assert.deepEqual(decoded.rows, image.rows);
});

test("a PNG of 16 bits a channel is cropped", () => {
  const rows = Array.from({ length: 3 }, (_row, y) => Buffer.from(Array.from({ length: 4 * 6 }, (_byte, index) => y * 40 + index)));
  const cropped = cropPng(encodePng({ width: 4, height: 3, depth: 16, colour: 2, rows }), { x: 1, y: 1, width: 2, height: 2 });
  assert.deepEqual(decodePng(cropped.bytes).rows, [rows[1].subarray(6, 18), rows[2].subarray(6, 18)]);
});

test("a whole 5120 by 2880 screen is cut within a few seconds", () => {
  const row = Buffer.from(Array.from({ length: 5120 * 4 }, (_byte, index) => (index * 7) & 0xff));
  const screen = encodePng({ width: 5120, height: 2880, colour: 6, rows: Array.from({ length: 2880 }, () => row) });
  const startedAt = Date.now();
  assert.equal(cropPng(screen, { x: 0, y: 0, width: 5120, height: 2880 }).bytes, screen, "the whole picture is the one taken, not written again");
  assert.ok(Date.now() - startedAt < 10_000, `${Date.now() - startedAt} ms`);
});

test("a crop keeps the region's pixels, clamped to the picture", () => {
  const cropped = cropPng(encodePng(gradient(10, 10)), { x: 8, y: 2, width: 5, height: 3 });
  assert.deepEqual([cropped.width, cropped.height], [2, 3]);
  const { rows } = decodePng(cropped.bytes);
  assert.deepEqual([...rows[0].subarray(0, 4)], [8, 2, 10, 255]);
});

test("a region off the picture is not_found; bytes that are no PNG are an adapter fault", () => {
  assert.throws(() => cropPng(encodePng(gradient(4, 4)), { x: 10, y: 10, width: 2, height: 2 }), (error) => error.code === "not_found");
  assert.throws(() => cropPng(Buffer.from("not a png"), { x: 0, y: 0, width: 1, height: 1 }), (error) => error.code === "adapter_fault");
});
