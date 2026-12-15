// A region of a PNG at full resolution, for a look at a window or a crop: the screenshot is decoded
// (8 or 16 bits a channel, RGB or RGBA, not interlaced, as a macOS screenshot is) down to the
// region's last row, the region is cut out, and a new PNG is written from it, each row as its
// difference from the one above, which packs a screen about as small as macOS does. Nothing but node:zlib: no image package in the adapter.
import { deflateSync, inflateSync } from "node:zlib";
import { AdapterError } from "./errors.mjs";

const SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
const CHANNELS = { 2: 3, 6: 4 };

const CRC_TABLE = Array.from({ length: 256 }, (_unused, index) => {
  let crc = index;
  for (let bit = 0; bit < 8; bit += 1) crc = crc & 1 ? 0xedb88320 ^ (crc >>> 1) : crc >>> 1;
  return crc >>> 0;
});

function crc32(bytes) {
  let crc = 0xffffffff;
  for (const byte of bytes) crc = CRC_TABLE[(crc ^ byte) & 0xff] ^ (crc >>> 8);
  return (crc ^ 0xffffffff) >>> 0;
}

function chunk(type, data) {
  const length = Buffer.alloc(4);
  length.writeUInt32BE(data.length);
  const body = Buffer.concat([Buffer.from(type, "ascii"), data]);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(body));
  return Buffer.concat([length, body, crc]);
}

function chunks(bytes) {
  if (!bytes.subarray(0, 8).equals(SIGNATURE)) throw new AdapterError("adapter_fault", "the screenshot is not a PNG");
  const found = [];
  for (let at = 8; at + 8 <= bytes.length; ) {
    const length = bytes.readUInt32BE(at);
    found.push({ type: bytes.toString("ascii", at + 4, at + 8), data: bytes.subarray(at + 8, at + 8 + length) });
    at += 12 + length;
  }
  return found;
}

function paeth(left, up, upLeft) {
  const estimate = left + up - upLeft;
  const [toLeft, toUp, toUpLeft] = [Math.abs(estimate - left), Math.abs(estimate - up), Math.abs(estimate - upLeft)];
  if (toLeft <= toUp && toLeft <= toUpLeft) return left;
  return toUp <= toUpLeft ? up : upLeft;
}

// The image's first `lastRow` rows (all of them by default), unfiltered: width * pixelBytes bytes each.
export function decodePng(bytes, lastRow = Infinity) {
  const all = chunks(bytes);
  const header = all.find((each) => each.type === "IHDR")?.data;
  if (!header) throw new AdapterError("adapter_fault", "the screenshot has no PNG header");
  const [width, height, depth, colour, interlace] = [header.readUInt32BE(0), header.readUInt32BE(4), header[8], header[9], header[12]];
  const channels = CHANNELS[colour];
  if ((depth !== 8 && depth !== 16) || !channels || interlace !== 0) {
    throw new AdapterError("adapter_fault", `the screenshot is a PNG this adapter does not crop (depth ${depth}, colour type ${colour}, interlace ${interlace})`);
  }
  const packed = inflateSync(Buffer.concat(all.filter((each) => each.type === "IDAT").map((each) => each.data)));
  const pixelBytes = (channels * depth) / 8;
  const stride = width * pixelBytes;
  const rows = [];
  let previous = Buffer.alloc(stride);
  for (let row = 0; row < Math.min(height, lastRow); row += 1) {
    const start = row * (stride + 1);
    const filter = packed[start];
    if (filter > 4) throw new AdapterError("adapter_fault", `the screenshot's row ${row} has an unknown filter ${filter}`);
    const line = Buffer.from(packed.subarray(start + 1, start + 1 + stride));
    for (let index = 0; filter !== 0 && index < stride; index += 1) {
      const left = index >= pixelBytes ? line[index - pixelBytes] : 0;
      const up = previous[index];
      let add = left;
      if (filter === 2) add = up;
      else if (filter === 3) add = (left + up) >> 1;
      else if (filter === 4) add = paeth(left, up, index >= pixelBytes ? previous[index - pixelBytes] : 0);
      line[index] = (line[index] + add) & 0xff;
    }
    rows.push(line);
    previous = line;
  }
  return { width, height, depth, colour, pixelBytes, rows };
}

function differenceFrom(above, row) {
  const difference = Buffer.alloc(row.length);
  for (let index = 0; index < row.length; index += 1) difference[index] = (row[index] - above[index]) & 0xff;
  return difference;
}

export function encodePng({ width, height, depth = 8, colour, rows }) {
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header[8] = depth;
  header[9] = colour;
  const raw = Buffer.concat(rows.flatMap((row, index) => (index === 0 ? [Buffer.from([0]), row] : [Buffer.from([2]), differenceFrom(rows[index - 1], row)])));
  return Buffer.concat([SIGNATURE, chunk("IHDR", header), chunk("IDAT", deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]);
}

// The region `frame` (in the picture's pixels, clamped to it) of a PNG, as a PNG, with the pixels it
// covers (x, y, width, height).
export function cropPng(bytes, frame) {
  const image = decodePng(bytes, Math.ceil(frame.y + frame.height));
  const left = Math.max(0, Math.floor(frame.x));
  const top = Math.max(0, Math.floor(frame.y));
  const right = Math.min(image.width, Math.ceil(frame.x + frame.width));
  const bottom = Math.min(image.height, Math.ceil(frame.y + frame.height));
  if (right - left === image.width && bottom - top === image.height) return { bytes, x: 0, y: 0, width: image.width, height: image.height };
  if (right <= left || bottom <= top) throw new AdapterError("not_found", `the region ${JSON.stringify(frame)} is off the screen (${image.width} by ${image.height} pixels)`);
  const rows = image.rows.slice(top, bottom).map((row) => row.subarray(left * image.pixelBytes, right * image.pixelBytes));
  return { bytes: encodePng({ ...image, width: right - left, height: bottom - top, rows }), x: left, y: top, width: right - left, height: bottom - top };
}
