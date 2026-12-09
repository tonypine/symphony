import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdtemp } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { takeRelaunch, writeRelaunchStandIn } from "../lib/update.mjs";

test("the relaunch stand-in leaves the app's path in the folder written into it, with no variable of the app's", async () => {
  const folder = await mkdtemp(join(tmpdir(), "macos-appium-update-"));
  const requests = join(folder, "it's relaunch requests");
  const standIn = await writeRelaunchStandIn(join(folder, "bin"), requests);
  await new Promise((resolve, reject) => execFile(standIn, ["/Applications/Some App.app"], { env: {} }, (error) => (error ? reject(error) : resolve())));
  assert.equal(await takeRelaunch(requests), "/Applications/Some App.app");
  assert.equal(await takeRelaunch(requests), null, "a request is taken once");
});
