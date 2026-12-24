// A picture file that says its own density, as a Mac's screenshots do: a viewer shows a 1440x900
// window's picture as 1440x900, however many pixels it holds.
import { crc32 } from "node:zlib";

// Viewers show a picture of 72 pixels an inch at its own size, and one of 144 at half of it.
const PIXELS_PER_METER = 72 / 0.0254;
// The signature (8 bytes) and the header chunk (25), which comes first in every PNG.
const HEADER_END = 33;

export function withDensity(png, density) {
  const chunk = Buffer.alloc(21);
  const perMeter = Math.round(PIXELS_PER_METER * density);
  chunk.writeUInt32BE(9, 0);
  chunk.write("pHYs", 4, "latin1");
  chunk.writeUInt32BE(perMeter, 8);
  chunk.writeUInt32BE(perMeter, 12);
  chunk.writeUInt8(1, 16);
  chunk.writeUInt32BE(crc32(chunk.subarray(4, 17)), 17);
  return Buffer.concat([png.subarray(0, HEADER_END), chunk, png.subarray(HEADER_END)]);
}
