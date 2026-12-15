import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { mkdir, mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { describe, findLeftovers, invalidRecord, removeLeftover, sessionRecords } from "../lib/leftovers.mjs";

const wdaRoot = "/opt/symphony/wda-mac/5.3.0";

// An evidence folder whose session kept its record; answers the record and the folder.
async function evidenceWith(record) {
  const evidence = await mkdtemp(join(tmpdir(), "evidence-"));
  const logs = join(evidence, "adapter-logs", "2026-12-15T143242.617Z-guDg6U");
  await mkdir(logs, { recursive: true });
  const full = { wdaRoot, wdaPort: 51234, xctestrun: join(logs, "WebDriverAgentMac.xctestrun"), xcodebuild: 83675, wdaRunner: 83678, appiumPort: 58801, appium: 83685, appiumHome: null, ...record };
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
    // A runner started at the same time on the same port's number by no one this record names.
    `83690 ${runner} USE_HOST=127.0.0.1 USE_PORT=51234 HOME=/Users/admin`,
    // Another job's runner, on its own port, and its Appium server.
    `90001 ${runner} USE_HOST=127.0.0.1 USE_PORT=51235 HOME=/Users/admin`,
    `90002 node /x/node_modules/appium/index.js server --address 127.0.0.1 --port 60000 --log-level info`,
    // The Appium server's pid, since reused by another program.
    "83685 /usr/bin/some-other-program --port 58801 ",
    "  1 /sbin/launchd",
  ].join("\n");
  const { records, skipped } = await sessionRecords([evidence, join(evidence, "not-there")]);
  assert.equal(records.length, 1);
  assert.deepEqual(skipped, []);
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
  assert.deepEqual(ended, [83675, 83678], "the runner is the recorded pid, not another on the port");
  assert.deepEqual(await findLeftovers(records, { runTool: async () => "" }), [], "the home is removed");
  assert.deepEqual(await findLeftovers([], { runTool: async () => { throw new Error("not listed"); } }), [], "no record, no listing");
  await assert.rejects(findLeftovers(records, { runTool: async () => { throw new Error("ps: not permitted"); } }), /ps: not permitted/);
});

test("with no runner pid recorded, a runner on the record's port counts only while the record's xcodebuild runs", async () => {
  const { evidence, logs } = await evidenceWith({ wdaRunner: null, appium: null });
  const { records } = await sessionRecords([evidence]);
  const runner = `90001 ${wdaRoot}/Build/Products/Debug/WebDriverAgentRunner-Runner.app/Contents/MacOS/WebDriverAgentRunner-Runner USE_PORT=51234`;
  const xcodebuild = `83675 /usr/bin/xcodebuild test-without-building -xctestrun ${logs}/WebDriverAgentMac.xctestrun`;
  const withXcodebuild = await findLeftovers(records, { runTool: async () => `${xcodebuild}\n${runner}` });
  assert.deepEqual(withXcodebuild.map((leftover) => leftover.pid), [83675, 90001]);
  assert.deepEqual(await findLeftovers(records, { runTool: async () => runner }), [], "xcodebuild gone: the port proves nothing");
});

test("a record that does not read, or names paths not its own, is skipped and named", async () => {
  const { evidence, logs, record } = await evidenceWith({});
  const other = join(evidence, "adapter-logs", "2026-12-15T150000.000Z-other");
  await mkdir(other, { recursive: true });
  await writeFile(join(other, "servers.json"), '{"wdaRoot":');
  const path = join(logs, "servers.json");
  const invalid = (change) => invalidRecord({ ...record, ...change }, path);
  assert.equal(invalid({}), null);
  assert.equal(invalid({ xctestrun: "/Users/admin/elsewhere/WebDriverAgentMac.xctestrun" }), "its test run is not in its own folder");
  assert.equal(invalid({ wdaRoot: "/Applications" }), "its WebDriverAgentMac folder is not under /opt/symphony/wda-mac/");
  assert.equal(invalid({ wdaRoot: "/opt/symphony/wda-mac/../../Users" }), "a path is not absolute and resolved");
  assert.equal(invalid({ wdaRoot: "/opt/symphony/wda-mac/v1/" }), "a path is not absolute and resolved");
  assert.equal(invalid({ xctestrun: `${logs}/./WebDriverAgentMac.xctestrun` }), "a path is not absolute and resolved");
  assert.equal(invalid({ xctestrun: "WebDriverAgentMac.xctestrun" }), "a path is not absolute and resolved");
  assert.equal(invalid({ appiumHome: "/private/tmp//symphony-appium-x" }), "a path is not absolute and resolved");
  assert.equal(invalid({ appiumHome: "/private/tmp/symphony-appium-x/../../Users" }), "a path is not absolute and resolved");
  assert.equal(invalid({ appiumHome: "/Users/admin" }), "its Appium home is not a symphony-appium-* folder in a temporary folder");
  assert.equal(invalid({ appiumHome: "/Users/admin/symphony-appium-x" }), "its Appium home is not a symphony-appium-* folder in a temporary folder");
  assert.equal(invalid({ appiumHome: "/private/tmp/symphony-appium-x" }), null);
  assert.equal(invalid({ appiumHome: "/private/var/folders/p7/f_99/T/symphony-appium-x" }), null);
  assert.equal(invalid({ appiumHome: join(tmpdir(), "symphony-appium-x") }), null);
  assert.equal(invalid({ xcodebuild: 1 }), "a pid is not a process number");
  assert.equal(invalid({ wdaRunner: "83678" }), "a pid is not a process number");
  assert.equal(invalid({ wdaPort: null }), "a port is not a port number");

  const { records, skipped } = await sessionRecords([evidence]);
  assert.equal(records.length, 1);
  assert.equal(skipped.length, 1);
  assert.equal(skipped[0].path, join(other, "servers.json"));
  assert.match(skipped[0].why, /^it does not read: /);
});

const cli = join(dirname(fileURLToPath(import.meta.url)), "..", "bin", "leftovers.mjs");
const runCli = (args) =>
  new Promise((resolve) => execFile(process.execPath, [cli, ...args], (error, stdout, stderr) => resolve({ status: error?.code ?? 0, stderr })));

test("the leftovers command names what a killed session left, fails on it, and removes it with --remove", async () => {
  const { evidence, logs } = await evidenceWith({ appium: null, appiumHome: null });
  // A process standing for the session's xcodebuild: its command line names the session's test run.
  const xcodebuild = spawn(process.execPath, ["-e", "setTimeout(() => {}, 60000)", "xcodebuild", join(logs, "WebDriverAgentMac.xctestrun")], { stdio: "ignore" });
  await new Promise((resolve) => xcodebuild.once("spawn", resolve));
  await writeFile(join(logs, "servers.json"), JSON.stringify({ wdaRoot, wdaPort: 51234, xctestrun: join(logs, "WebDriverAgentMac.xctestrun"), xcodebuild: xcodebuild.pid, wdaRunner: null, appiumPort: null, appium: null, appiumHome: null }));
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

    // --expect-records: a folder with no record fails, naming it; a skipped record fails too.
    const empty = await mkdtemp(join(tmpdir(), "evidence-"));
    const none = await runCli(["--expect-records", empty]);
    assert.equal(none.status, 1);
    assert.match(none.stderr, /no adapter session record under/);
    assert.equal((await runCli([empty])).status, 0);
    await writeFile(join(logs, "servers.json"), "not json");
    const unread = await runCli([evidence]);
    assert.equal(unread.status, 1);
    assert.match(unread.stderr, /skipped the record .*servers\.json: it does not read/);
  } finally {
    xcodebuild.kill("SIGKILL");
  }
});
