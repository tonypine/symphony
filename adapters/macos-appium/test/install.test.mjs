import assert from "node:assert/strict";
import { mkdir, mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { appOf, appWithin, feedZip } from "../lib/install.mjs";
import { requestOf } from "../lib/requests.mjs";

async function folder() {
  return mkdtemp(join(tmpdir(), "macos-appium-install-"));
}

test("an .app, a folder holding one two levels down, and nothing at all", async () => {
  const root = await folder();
  await mkdir(join(root, "pair", "1", "Symphony.app"), { recursive: true });
  assert.equal(await appOf(join(root, "pair", "1", "Symphony.app")), join(root, "pair", "1", "Symphony.app"));
  assert.equal(await appWithin(join(root, "pair")), join(root, "pair", "1", "Symphony.app"));
  await assert.rejects(appOf(join(root, "missing")), (error) => error.code === "not_found");
  await writeFile(join(root, "notes.txt"), "");
  await assert.rejects(appOf(join(root, "notes.txt")), (error) => error.code === "invalid_params");
});

test("an update feed serves the zip its version.json names; a zip is unzipped with ditto", async () => {
  const feed = await folder();
  await writeFile(join(feed, "version.json"), JSON.stringify({ version: "2.0.1" }));
  await writeFile(join(feed, "Symphony-2.0.0.zip"), "");
  await writeFile(join(feed, "Symphony-2.0.1.zip"), "");
  assert.equal(await feedZip(feed), join(feed, "Symphony-2.0.1.zip"));

  const ran = [];
  const runTool = async (file, args) => {
    ran.push([file, ...args]);
    await mkdir(join(args.at(-1), "Symphony.app"), { recursive: true });
  };
  const app = await appOf(feed, runTool);
  assert.deepEqual(ran[0].slice(0, 4), ["/usr/bin/ditto", "-x", "-k", join(feed, "Symphony-2.0.1.zip")]);
  assert.ok(app.endsWith("/Symphony.app"));
});

test("a logged line is the protocol's request; a line that is not one is skipped", () => {
  assert.deepEqual(requestOf('{"at":"t","method":"GET","path":"/a","status":500,"fault":"x"}'), { path: "/a", request: { method: "GET", url: "/a", status: 500, duration_ms: null, at: "t" } });
  assert.equal(requestOf("{not json"), null);
  assert.equal(requestOf('{"method":"GET"}'), null);
});
