// A gallery drawn one entry at a time and several at once, in Chromium. The browser is roles.test.mjs's.
import assert from "node:assert/strict";
import { mkdtemp, readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";

process.env.PLAYWRIGHT_BROWSERS_PATH ??= "0";
const { chromium, selectors } = await import("playwright");

const STATES = ["one", "two", "three", "four", "five", "six"];

// Each story shows what would tell one drawing from another: how many stories the page's storage has seen, an
// animation that never ends and a transition that has just begun. Its body is named as Storybook names it.
const STORY = `<!doctype html><title>Story</title><style>
@keyframes spin { to { transform: rotate(360deg); } }
body { background: Canvas; color: CanvasText; color-scheme: light dark; }
.spinner { width: 60px; height: 20px; background: teal; animation: spin 0.7s linear infinite; }
.bar { width: 10px; height: 20px; background: crimson; transition: width 5s linear; }
.bar.open { width: 200px; }
</style><h1></h1><p></p><div class="spinner"></div><div class="bar"></div><script>
document.querySelector("h1").textContent = new URLSearchParams(location.search).get("id");
localStorage.stories = Number(localStorage.stories ?? 0) + 1;
document.querySelector("p").textContent = "stories seen: " + localStorage.stories;
document.querySelector(".bar").getBoundingClientRect();
document.querySelector(".bar").classList.add("open");
navigator.permissions.query({ name: "clipboard-write" }).then(({ state }) => fetch("/clipboard/" + state)).then(() => document.body.classList.add("sb-show-main"));
</script>`;

test("a gallery drawn several entries at once gives the pictures of one drawn an entry at a time, byte for byte", async (t) => {
  const entries = Object.fromEntries(STATES.map((state) => [`card--${state}`, { id: `card--${state}`, type: "story" }]));
  const clipboardStates = [];
  const server = createServer((request, response) => {
    if (request.url.startsWith("/clipboard/")) clipboardStates.push(request.url.split("/").at(-1));
    if (request.url === "/index.json") response.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ entries }));
    else response.writeHead(200, { "content-type": "text/html" }).end(STORY);
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const baseUrl = `http://127.0.0.1:${server.address().port}`;
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const asked = STATES.flatMap((state) => ["light", "dark"].map((appearance) => ({ component: "card", state, appearance })));

  const drawnBy = async (drawnAtOnce) => {
    const evidenceDirectory = await mkdtemp(join(tmpdir(), "web-playwright-draw-"));
    const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory, launchOptions, drawnAtOnce });
    t.after(() => driver.stop());
    await driver.start({ target: { base_url: baseUrl, catalog: { kind: "storybook", url_template: `${baseUrl}/iframe.html?id={component}--{state}` } } });
    const { drawn } = await driver.catalog_draw({ width: 320, entries: asked });
    return Promise.all(drawn.map(async ({ pictures, error }) => (await readFile(join(evidenceDirectory, pictures?.[0] ?? error.detail))).toString("base64")));
  };

  const inTurn = await drawnBy(1);
  assert.deepEqual(await drawnBy(4), inTurn);
  assert.equal(new Set(inTurn).size, asked.length, "each entry and appearance is a picture of its own");
  assert.deepEqual([...new Set(clipboardStates)], ["granted"], "an entry's page may use the clipboard, as the app's may");
});
