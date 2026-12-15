import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { mkdir, mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { describe, findLeftovers, removeLeftover, sessionRecords } from "../lib/leftovers.mjs";

const wdaRoot = "/opt/symphony/wda-mac/5.3.0";

// An evidence folder whose session kept its record; answers the record and the folder.
async function evidenceWith(record) {
  const evidence = await mkdtemp(join(tmpdir(), "evidence-"));
  const logs = join(evidence, "adapter-logs", "2026-12-15T143242.617Z-guDg6U");
  await mkdir(logs, { recursive: true });
  const full = { wdaRoot, wdaPort: 51234, xctestrun: join(logs, "WebDriverAgentMac.xctestrun"), xcodebuild: 83675, appiumPort: 58801, appium: 83685, appiumHome: null, ...record };
  await writeFile(join(logs, "servers.json"), JSON.stringify(full));
  return { evidence, logs, record: full };
}

test("only what a session's record names, and still is what it named, is a leftover", async () => {
  const home = await mkdtemp(join(tmpdir(), "symphony-appium-"));
  const { evidence, logs } = await evidenceWith({ appiumHome: home });
  const runner = `${wdaRoot}/Build/Products/Debug/WebDriverAgentRunner-Runner.app/Contents/MacOS/WebDriverAgentRunner-Runner -NSTreatUnknownArgumentsAsOpen NO`;
  const ps = [
    `83675 /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild test-without-building -xctestrun ${logs}/WebDriverAgentMac.xctestrun -destination platform=macOS`,
    `83678 ${runner} USE_HOST=127.0.0.1 USE_PORT=51234 HOME=/Users/admin`,
    // Another job's runner, on its own port, and its Appium server.
    `90001 ${runner} USE_HOST=127.0.0.1 USE_PORT=51235 HOME=/Users/admin`,
    `90002 node /x/node_modules/appium/index.js server --address 127.0.0.1 --port 60000 --log-level info`,
    // The Appium server's pid, since reused by another program.
    "83685 /usr/bin/some-other-program --port 58801 ",
    "  1 /sbin/launchd",
  ].join("\n");
  const records = await sessionRecords([evidence, join(evidence, "not-there")]);
  assert.equal(records.length, 1);
  const found = await findLeftovers(records, { runTool: async () => ps });
  assert.deepEqual(
    found.map((leftover) => [leftover.kind, leftover.pid ?? leftover.path, leftover.what]),
    [
      ["process", 83675, "xcodebuild"],
      ["process", 83678, "WebDriverAgentMac's runner"],
      ["folder", home, "the Appium home"],
    ],
  );
  assert.match(describe(found[0]), /^process 83675 \(xcodebuild\): .*xcodebuild test-without-building/);
  assert.equal(describe(found[2]), `folder ${home} (the Appium home)`);

  const ended = [];
  for (const leftover of found) await removeLeftover(leftover, { end: (pid) => ended.push(pid) });
  assert.deepEqual(ended, [83675, 83678]);
  assert.deepEqual(await findLeftovers(records, { runTool: async () => "" }), [], "the home is removed");
  assert.deepEqual(await findLeftovers([], { runTool: async () => { throw new Error("not listed"); } }), [], "no record, no listing");
  await assert.rejects(findLeftovers(records, { runTool: async () => { throw new Error("ps: not permitted"); } }), /ps: not permitted/);
});

const cli = join(dirname(fileURLToPath(import.meta.url)), "..", "bin", "leftovers.mjs");
const runCli = (args) =>
  new Promise((resolve) => execFile(process.execPath, [cli, ...args], (error, stdout, stderr) => resolve({ status: error?.code ?? 0, stderr })));

test("the leftovers command names what a killed session left, fails on it, and removes it with --remove", async () => {
  const { evidence, logs } = await evidenceWith({ appium: null, appiumHome: null });
  // A process standing for the session's xcodebuild: its command line names the session's test run.
  const xcodebuild = spawn(process.execPath, ["-e", "setTimeout(() => {}, 60000)", "xcodebuild", join(logs, "WebDriverAgentMac.xctestrun")], { stdio: "ignore" });
  await new Promise((resolve) => xcodebuild.once("spawn", resolve));
  await writeFile(join(logs, "servers.json"), JSON.stringify({ wdaRoot, wdaPort: 51234, xctestrun: join(logs, "WebDriverAgentMac.xctestrun"), xcodebuild: xcodebuild.pid, appiumPort: null, appium: null, appiumHome: null }));
  try {
    const found = await runCli([evidence]);
    assert.equal(found.status, 1, found.stderr);
    assert.match(found.stderr, new RegExp(`leftovers: process ${xcodebuild.pid} \\(xcodebuild\\)`));

    const removed = await runCli(["--remove", evidence]);
    assert.equal(removed.status, 0, removed.stderr);
    assert.match(removed.stderr, new RegExp(`leftovers: removing process ${xcodebuild.pid}`));
    await new Promise((resolve) => (xcodebuild.exitCode !== null || xcodebuild.signalCode ? resolve() : xcodebuild.once("exit", resolve)));
    const after = await runCli(["--wait", "1", evidence]);
    assert.equal(after.status, 0, after.stderr);
    assert.match(after.stderr, /nothing left by the 1 adapter session\(s\)/);
    assert.equal((await runCli([])).status, 2);
  } finally {
    xcodebuild.kill("SIGKILL");
  }
});
