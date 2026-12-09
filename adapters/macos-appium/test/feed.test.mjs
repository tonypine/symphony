import assert from "node:assert/strict";
import { mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { getOwnReleaseZipName, startFeed } from "../lib/feed.mjs";

test("the feed serves the release's own files, never a name every object inherits", async () => {
  const folder = await mkdtemp(join(tmpdir(), "macos-appium-feed-"));
  await writeFile(join(folder, "version.json"), JSON.stringify({ version: "2.0.0" }));
  await writeFile(join(folder, "Symphony-2.0.0.zip"), "zip");
  const feed = await startFeed(folder);
  try {
    assert.equal((await fetch(`${feed.url}/Symphony-2.0.0.zip`)).status, 200);
    for (const inherited of ["toString", "constructor", "__proto__", "hasOwnProperty"]) {
      assert.equal((await fetch(`${feed.url}/${inherited}`)).status, 404, inherited);
    }
    assert.equal((await fetch(`${feed.url}/%E0%A4%A`)).status, 400, "a malformed escape is a bad request");
    assert.equal((await fetch(`${feed.url}/Symphony-2.0.0.zip`)).status, 200, "the feed still answers after it");
  } finally {
    await feed.stop();
  }
});

test("the app's own release's zip is named as the feed names its update's, else by the version alone", () => {
  assert.equal(getOwnReleaseZipName({ version: "2.0", zip: "QaFixture-2.0.zip" }, "1.0"), "QaFixture-1.0.zip");
  assert.equal(getOwnReleaseZipName({ version: "2.0" }, "1.0"), "app-1.0.zip");
  assert.equal(getOwnReleaseZipName({ version: "2.0", zip: "latest.zip" }, "1.0"), "app-1.0.zip");
});
