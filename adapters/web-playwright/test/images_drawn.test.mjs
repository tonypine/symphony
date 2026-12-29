// The pictures of pages whose images load late, on real pages in Chromium. The browser is roles.test.mjs's.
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

async function startedOn(t, pageOf, target = {}) {
  const server = createServer(({ url }, response) => {
    if (url !== "/late.svg") return response.writeHead(200, { "content-type": "text/html" }).end(pageOf(url));
    setTimeout(() => response.writeHead(200, { "content-type": "image/svg+xml" }).end(RED), 700);
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "web-playwright-images-"));
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory, launchOptions });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: `http://127.0.0.1:${server.address().port}`, ...target }, window: { width: 800, height: 600 } });
  // The colour of a picture at a point of the page, in its own px.
  const colourAt = async (picture, x, y) => {
    const { rows, pixelBytes } = decodePng(await readFile(join(evidenceDirectory, picture)));
    return [...rows[2 * y].subarray(2 * x * pixelBytes, 2 * x * pixelBytes + 3)];
  };
  return { driver, colourAt };
}

test("a picture shows the image a scroll brought into the window, though it loads late", async (t) => {
  const { driver, colourAt } = await startedOn(t, () => PAGE);

  const [photo] = (await driver.find({ test_id: "photo" })).elements;
  await driver.scroll({ target: { handle: photo.handle }, reveal: photo.handle });
  const { frame } = await driver.read({ handle: photo.handle }).then(({ element }) => element);
  const look = await driver.look({ target: "window" });
  assert.deepEqual(await colourAt(look.picture, Math.round(frame.x) + 50, Math.round(frame.y) + 50), [255, 0, 0]);
});

test("a catalog entry's picture shows every image of its page, below the window and in a page inside it too", async (t) => {
  const framed = `<!doctype html><style>body { margin: 0 } img { display: block; background: #00f }</style><img loading="lazy" width="100" height="100" src="/late.svg">`;
  const entry = PAGE.replace("</style>", "iframe { position: absolute; top: 11000px; left: 0; width: 100px; height: 100px; border: 0 }</style>") + `<iframe src="/framed"></iframe>`;
  const catalog = { kind: "page", url_template: "/entry/{component}/{state}" };
  const { driver, colourAt } = await startedOn(t, (url) => (url === "/framed" ? framed : entry), { catalog });

  const { drawn } = await driver.catalog_draw({ width: 800, entries: [{ component: "Photos", state: "Late", appearance: "light" }] });
  assert.deepEqual(drawn[0].error, undefined);
  const [picture] = drawn[0].pictures;
  assert.deepEqual([await colourAt(picture, 50, 10050), await colourAt(picture, 50, 11050)], [[255, 0, 0], [255, 0, 0]]);
});

// Seen on a Storybook page only, about one drawing in two of it: a loaded photo's place empty in the picture.
test("the browser paints a page with its images, never first without the ones it still decodes", async () => {
  let started;
  const launch = async (options) => {
    started = options;
    throw new Error("no browser in this test");
  };
  const driver = createDriver({ playwright: { chromium: { launch }, selectors }, evidenceDirectory: tmpdir(), launchOptions: { args: ["--lang=pt-BR"] } });

  await assert.rejects(driver.start({ target: { base_url: "http://127.0.0.1:1" } }), /no browser in this test/);
  assert.deepEqual(started.args, ["--lang=pt-BR", "--disable-checker-imaging"]);
});
