// A small crop drawn magnified, on a real page in Chromium. The browser is roles.test.mjs's.
import assert from "node:assert/strict";
import { mkdtemp, readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";
import { decodePng } from "../lib/png.mjs";

process.env.PLAYWRIGHT_BROWSERS_PATH ??= "0";
const { chromium, selectors } = await import("playwright");

// A cell 5.1 px wide, light for its first 71% and dark for the rest, below the window until it is scrolled to.
const PAGE = `<!doctype html><html><head><title>Cells</title><style>
body { margin: 0; height: 3000px; background: white }
i { position: absolute; left: 180px; top: 710px; width: 5.1px; height: 12px; background: linear-gradient(to right, #ddd 71%, #111 71%) }
</style></head><body><i data-cy="cell"></i><script>scrollTo(0, 700); window.resized = 0; addEventListener("resize", () => { resized += 1; document.title = "Resized " + resized; });</script></body></html>`;

async function started(t) {
  const server = createServer((_request, response) => response.writeHead(200, { "content-type": "text/html" }).end(PAGE));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "web-playwright-magnified-"));
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory, launchOptions });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: `http://127.0.0.1:${server.address().port}`, test_id_attribute: "data-cy" }, window: { width: 800, height: 600 } });
  return { driver, pictureOf: async (look) => decodePng(await readFile(join(evidenceDirectory, look.picture))) };
}

const CROP = { x: 176, y: 6, width: 24, height: 30 };

test("a small crop is drawn at the density asked, a detail of a few px with its real edges", async (t) => {
  const { driver, pictureOf } = await started(t);
  const look = await driver.look({ target: "crop", crop: CROP, least_pixel_density: 14 });
  assert.deepEqual({ size: look.picture_size, density: look.pixel_density, frame: look.frame }, { size: { width: 336, height: 420 }, density: 14, frame: CROP });

  // The row across the cell's middle: white, then light from 180 px, dark from 71% of the cell, white after it.
  const picture = await pictureOf(look);
  assert.deepEqual([picture.width, picture.height], [336, 420]);
  const row = picture.rows[10 * 14];
  const shades = Array.from({ length: picture.width }, (_none, x) => row[x * picture.pixelBytes]);
  const dark = shades.filter((shade) => shade < 0x40).length / 14;
  const light = shades.filter((shade) => shade > 0xc0 && shade < 0xf0).length / 14;
  assert.ok(Math.abs(light - 5.1 * 0.71) < 0.3 && Math.abs(dark - 5.1 * 0.29) < 0.3, `light ${light} px, dark ${dark} px`);

  const plain = await driver.look({ target: "crop", crop: CROP });
  assert.deepEqual({ size: plain.picture_size, density: plain.pixel_density }, { size: { width: 48, height: 60 }, density: 2 });
  assert.equal((await driver.look({ target: "crop", crop: CROP, least_pixel_density: 1 })).pixel_density, 2, "never fewer pixels than the screen's");
});

test("a magnified picture leaves the page's size and density as they were, through a resize and another page", async (t) => {
  const { driver, pictureOf } = await started(t);
  const magnified = () => driver.look({ target: "crop", crop: { ...CROP, x: 0, y: 0 }, least_pixel_density: 14 });
  const windowSize = async () => {
    const look = await driver.look({ target: "window" });
    const { width, height } = await pictureOf(look);
    return { density: look.pixel_density, page: [look.tree.frame.width, look.tree.frame.height], picture: [width, height] };
  };
  const before = await windowSize();
  await magnified();
  assert.deepEqual(await windowSize(), before);
  assert.equal((await driver.status()).report.title, "Cells", "the page saw no resize");

  await driver.resize({ width: 500, height: 400 });
  const resized = await windowSize();
  assert.deepEqual([resized.density, resized.picture], [2, [1000, 800]]);
  assert.deepEqual((await magnified()).picture_size, { width: 336, height: 420 });
  await driver.open({ location: "/other" });
  assert.deepEqual(await windowSize(), { ...resized });
});

test("an element's frame is a crop as it is: below the window, above it and across its edge, with nothing scrolled", async (t) => {
  const { driver, pictureOf } = await started(t);
  const cell = async () => (await driver.find({ test_id: "cell" })).elements[0].frame;
  const isDrawn = (picture) => picture.rows.some((row) => row.some((shade) => shade < 0x40));

  for (const [scroll, side] of [[{ to: "top" }, "below"], [{ to: "bottom" }, "above"], [{ y: -(3000 - 600 - 716) }, "across the top edge of"]]) {
    await driver.scroll(scroll);
    const frame = await cell();
    for (const least of [{}, { least_pixel_density: 20 }]) {
      const look = await driver.look({ target: "crop", crop: { x: 176, y: frame.y, width: 24, height: 12 }, ...least });
      assert.deepEqual(look.frame, { x: 176, y: frame.y, width: 24, height: 12 });
      const density = least.least_pixel_density ?? 2;
      assert.deepEqual([look.pixel_density, look.picture_size], [density, { width: 24 * density, height: 12 * density }], `${side} the window`);
      const picture = await pictureOf(look);
      assert.deepEqual([picture.width, picture.height], [24 * density, 12 * density]);
      assert.ok(isDrawn(picture), `the cell ${side} the window is not in its picture`);
    }
    assert.deepEqual(await cell(), frame, "the page was scrolled");
  }
  assert.equal((await driver.look({ target: "window" })).pixel_density, 2);
  await assert.rejects(driver.look({ target: "crop", crop: { x: 0, y: 5000, width: 10, height: 10 } }), (error) => error.code === "not_found" && /from the window's top left corner/.test(error.detail));
});
