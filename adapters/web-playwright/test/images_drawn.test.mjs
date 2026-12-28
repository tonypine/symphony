// A picture of a page whose images load late, on a real page in Chromium. The browser is roles.test.mjs's.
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

const RED = `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100"><rect width="100" height="100" fill="#f00"/></svg>`;
// Far enough below the window for the browser to leave the image out until the page is scrolled to it.
const PAGE = `<!doctype html><title>Late</title><style>body { margin: 0; height: 12000px } img { position: absolute; top: 10000px; left: 0; width: 100px; height: 100px; background: #00f }</style>
<img data-testid="photo" loading="lazy" alt="A photo" src="/late.svg">`;

test("a picture shows the image a scroll brought into the window, though it loads late", async (t) => {
  const server = createServer(({ url }, response) => {
    if (url !== "/late.svg") return response.writeHead(200, { "content-type": "text/html" }).end(PAGE);
    setTimeout(() => response.writeHead(200, { "content-type": "image/svg+xml" }).end(RED), 700);
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "web-playwright-images-"));
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory, launchOptions });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: `http://127.0.0.1:${server.address().port}` }, window: { width: 800, height: 600 } });

  const [photo] = (await driver.find({ test_id: "photo" })).elements;
  await driver.scroll({ target: { handle: photo.handle }, reveal: photo.handle });
  const { frame } = await driver.read({ handle: photo.handle }).then(({ element }) => element);
  const look = await driver.look({ target: "window" });
  const { rows, pixelBytes } = decodePng(await readFile(join(evidenceDirectory, look.picture)));
  const middle = 2 * (frame.x + 50) * pixelBytes;
  assert.deepEqual([...rows[2 * Math.round(frame.y + 50)].subarray(middle, middle + 3)], [255, 0, 0]);
});
