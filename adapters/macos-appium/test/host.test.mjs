import assert from "node:assert/strict";
import { mkdir, mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { appPid, checkAutomationMode, checkScreenCapture, freePort, grants, processName, startedEarly, xctestrun } from "../lib/host.mjs";

const answering = (text) => async () => text;
const failing = (stdout) => async () => {
  throw Object.assign(new Error("status 1"), { stdout, stderr: "" });
};

test("Automation Mode passes when it is on or needs no password, in either case", async () => {
  await checkAutomationMode(answering("Automation Mode is enabled.\n"));
  await checkAutomationMode(answering("Automation Mode is disabled.\nThis device does not require user authentication to enable Automation Mode.\n"));
  await checkAutomationMode(answering("Automation Mode is disabled.\nThis device DOES NOT REQUIRE user authentication to enable Automation Mode.\n"));
});

test("Automation Mode that needs a password is an environment_fault naming the grant, at once", async () => {
  const answer = "Automation Mode is disabled.\nThis device requires user authentication to enable Automation Mode.\n";
  for (const tool of [answering(answer), failing(answer)]) {
    await assert.rejects(checkAutomationMode(tool), (error) => {
      assert.deepEqual([error.code, error.grant], ["environment_fault", "automation-mode-grant"]);
      assert.match(error.detail, /enable-automationmode-without-authentication/);
      return true;
    });
  }
});

test("the prebuilt WebDriverAgentMac's test run is found, and its absence is an environment_fault", async () => {
  const root = await mkdtemp(join(tmpdir(), "wda-"));
  await assert.rejects(xctestrun(root), (error) => error.code === "environment_fault" && /provision\.sh/.test(error.detail));
  await mkdir(join(root, "Build", "Products"), { recursive: true });
  await writeFile(join(root, "Build", "Products", "WebDriverAgentRunner_macosx15.0-arm64.xctestrun"), "");
  assert.equal(await xctestrun(root), join(root, "Build", "Products", "WebDriverAgentRunner_macosx15.0-arm64.xctestrun"));
});

test("the app's pid and program name come from Launch Services and ps", async () => {
  assert.equal(await appPid("com.example", answering('"pid"=4242\n')), 4242);
  assert.equal(await appPid("com.example", answering("")), null);
  assert.equal(await processName(4242, answering("/Applications/Fixture.app/Contents/MacOS/QaFixture\n")), "QaFixture");
});

test("a free port is on the loopback", async () => {
  const port = await freePort();
  assert.ok(port > 0 && port < 65536);
});

test("the servers start at once, once, again only after a start that failed, and stop once started", async () => {
  let starts = 0;
  let stops = 0;
  let fail = true;
  const servers = startedEarly(async () => {
    starts += 1;
    if (fail) throw new Error("WebDriverAgentMac did not answer");
    return { appiumPort: 1, stop: () => (stops += 1) };
  });
  assert.equal(starts, 1, "started before anyone asked");
  await assert.rejects(servers.get());
  fail = false;
  assert.equal((await servers.get()).appiumPort, 1);
  assert.equal((await servers.get()).appiumPort, 1);
  assert.equal(starts, 2);
  await servers.stop();
  await servers.stop();
  assert.equal(stops, 1);
});

test("the grants the host recorded are read, and a missing or unreadable file is none", async () => {
  const folder = await mkdtemp(join(tmpdir(), "grants-"));
  const file = join(folder, "grants.json");
  assert.deepEqual(await grants(file), {});
  await writeFile(file, '{"screen-capture":true,"accessibility":{"unknown":"authorization denied"}}');
  assert.deepEqual(await grants(file), { "screen-capture": true, accessibility: { unknown: "authorization denied" } });
  await writeFile(file, "not json");
  assert.deepEqual(await grants(file), {});
});

test("Screen Recording not granted, or not known, is an environment_fault naming the grant", () => {
  checkScreenCapture({ "screen-capture": true });
  for (const [recorded, hint] of [
    [{}, /provision\.sh/],
    [{ "screen-capture": false }, /provision\.sh/],
    [{ "screen-capture": { unknown: "authorization denied" } }, /authorization denied.*--record-grant screen-capture/],
  ]) {
    assert.throws(() => checkScreenCapture(recorded), (error) => {
      assert.deepEqual([error.code, error.grant], ["environment_fault", "screen-capture-grant"]);
      assert.match(error.detail, /only the desktop/);
      assert.match(error.detail, hint);
      return true;
    });
  }
});
