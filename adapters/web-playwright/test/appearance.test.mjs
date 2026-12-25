// What a switch of the appearance reaches on a page with a theme switch of its own, in Chromium. The browser
// is roles.test.mjs's.
import assert from "node:assert/strict";
import { mkdtemp } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";

process.env.PLAYWRIGHT_BROWSERS_PATH ??= "0";
const { chromium, selectors } = await import("playwright");

// It follows the system until its own switch stores a theme.
const PAGE = `<!doctype html><title>Themes</title><button data-testid="keep-light">Keep light</button><p data-testid="theme"></p><script>
const system = matchMedia("(prefers-color-scheme: dark)");
const show = () => { document.querySelector("p").textContent = localStorage.theme ?? (system.matches ? "dark" : "light"); };
system.addEventListener("change", show);
document.querySelector("button").onclick = () => { localStorage.theme = "light"; show(); };
show();
</script>`;

test("a page follows the switch until its own theme is stored, which a new route keeps and a relaunch does not", async (t) => {
  const server = createServer((_request, response) => response.writeHead(200, { "content-type": "text/html" }).end(PAGE));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const launchOptions = process.env.CHROMIUM_EXECUTABLE ? { executablePath: process.env.CHROMIUM_EXECUTABLE } : {};
  const driver = createDriver({ playwright: { chromium, selectors }, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-appearance-")), launchOptions });
  t.after(() => driver.stop());
  await driver.start({ target: { base_url: `http://127.0.0.1:${server.address().port}` }, window: { width: 400, height: 300 } });
  // The page hears of the switch as it draws its next frame.
  const shows = async (theme) => {
    const until = Date.now() + 2_000;
    let shown;
    do shown = (await driver.find({ test_id: "theme" })).elements[0].text;
    while (shown !== theme && Date.now() < until);
    assert.equal(shown, theme);
  };

  await driver.appearance({ mode: "dark" });
  await shows("dark");
  await driver.click({ target: { handle: (await driver.find({ test_id: "keep-light" })).elements[0].handle } });
  await driver.appearance({ mode: "light" });
  assert.deepEqual(await driver.appearance({ mode: "dark" }), { mode: "dark", was: "light" });
  await driver.open({ location: "/" });
  await shows("light");
  await driver.relaunch();
  await shows("dark");
});
