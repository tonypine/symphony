import assert from "node:assert/strict";
import { mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { startFeed } from "../lib/feed.mjs";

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
  } finally {
    await feed.stop();
  }
});
