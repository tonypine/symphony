import assert from "node:assert/strict";
import { copyFile, mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { appInstances, appPidsUnder, endAppsUnder, appiumArguments, appPid, prepareAppiumHome, appPids, checkAutomationMode, checkScreenCapture, freePort, grants, processName, run, stageLog, startedEarly, testRunOnPort, xctestrun } from "../lib/host.mjs";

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
  await assert.rejects(xctestrun(root), (error) => error.code === "environment_fault" && /symphony-agent provision-desktop.*recreate the host VM.*provision\.sh --appium-mac2/.test(error.detail));
  await mkdir(join(root, "Build", "Products"), { recursive: true });
  await writeFile(join(root, "Build", "Products", "WebDriverAgentRunner_macosx15.0-arm64.xctestrun"), "");
  assert.equal(await xctestrun(root), join(root, "Build", "Products", "WebDriverAgentRunner_macosx15.0-arm64.xctestrun"));
});

test("the app's pid and program name come from Launch Services and ps", async () => {
  assert.equal(await appPid("com.example", answering(' 1) "Fixture" ASN:0x0-0x1:\n    bundleID="com.example"\n    pid = 4242 type="Foreground"\n')), 4242);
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

test("the grants the host recorded are read, and a missing file is none", async () => {
  const folder = await mkdtemp(join(tmpdir(), "grants-"));
  const file = join(folder, "grants.json");
  assert.deepEqual(await grants(file), {});
  await writeFile(file, '{"screen-capture":true,"accessibility":{"unknown":"authorization denied"}}');
  assert.deepEqual(await grants(file), { "screen-capture": true, accessibility: { unknown: "authorization denied" } });
});

test("a grants file that is there but does not read or parse is an environment_fault naming the file and why", async () => {
  const folder = await mkdtemp(join(tmpdir(), "grants-"));
  const broken = join(folder, "grants.json");
  await writeFile(broken, "not json");
  const unreadable = join(folder, "folder.json");
  await mkdir(unreadable);
  for (const [file, why] of [
    [broken, /is not JSON: .*Unexpected token/],
    [unreadable, /could not be read: EISDIR/],
  ]) {
    await assert.rejects(grants(file), (error) => {
      assert.equal(error.code, "environment_fault");
      assert.ok(error.detail.includes(file), error.detail);
      assert.match(error.detail, why);
      return true;
    });
  }
});

test("Screen Recording not granted, or not known, is an environment_fault naming the grant", () => {
  checkScreenCapture({ "screen-capture": true });
  for (const [recorded, hint] of [
    [{}, /symphony-agent provision-desktop.*provision\.sh --appium-mac2/],
    [{ "screen-capture": false }, /symphony-agent provision-desktop/],
    [{ "screen-capture": { unknown: "authorization denied" } }, /authorization denied.*scripts\/qa-vm\/provision\.sh --record-grant screen-capture/],
  ]) {
    assert.throws(() => checkScreenCapture(recorded), (error) => {
      assert.deepEqual([error.code, error.grant], ["environment_fault", "screen-capture-grant"]);
      assert.match(error.detail, /only the desktop/);
      assert.match(error.detail, hint);
      return true;
    });
  }
});

// The prebuilt file's runner environment holds USE_PORT and USE_HOST empty, and xcodebuild hands the
// runner only that environment: the port reaches WebDriverAgentMac through the file or not at all.
test("WebDriverAgentMac's test run listens where the adapter waits, from the prebuilt products", async () => {
  const products = await mkdtemp(join(tmpdir(), "wda-products-"));
  const testRun = join(products, "WebDriverAgentRunner_macosx27.0-arm64.xctestrun");
  await copyFile(new URL("./fixtures/WebDriverAgentRunner_macosx27.0-arm64.xctestrun", import.meta.url), testRun);
  const logs = await mkdtemp(join(tmpdir(), "wda-logs-"));

  const planned = await testRunOnPort({ testRun, host: "127.0.0.1", port: 54321, folder: logs });

  assert.equal(planned, join(logs, "WebDriverAgentRunner_macosx27.0-arm64.xctestrun"));
  const plan = JSON.parse(await run("/usr/bin/plutil", ["-convert", "json", "-o", "-", planned]));
  const runner = plan.WebDriverAgentRunner;
  assert.equal(runner.EnvironmentVariables.USE_PORT, "54321");
  assert.equal(runner.EnvironmentVariables.USE_HOST, "127.0.0.1");
  assert.equal(runner.TestHostPath, join(products, "Debug", "WebDriverAgentRunner-Runner.app"));
  assert.ok(!JSON.stringify(plan).includes("__TESTROOT__"), "every __TESTROOT__ names the prebuilt products");
  assert.equal(runner.TestBundlePath, "__TESTHOST__/Contents/PlugIns/WebDriverAgentRunner.xctest");
  assert.deepEqual(plan.__xctestrun_metadata__, { ContainerInfo: { ContainerName: "WebDriverAgentMac", SchemeName: "WebDriverAgentRunner" }, FormatVersion: 1 });
});

test("the stage log keeps one timestamped line per stage", async () => {
  const folder = await mkdtemp(join(tmpdir(), "stage-"));
  const stage = stageLog(folder);
  await stage("servers: checking Automation Mode");
  await stage("start com.example: waiting for the servers");
  const lines = (await readFile(join(folder, "stage.log"), "utf8")).trim().split("\n");
  assert.equal(lines.length, 2);
  assert.match(lines[1], /^\d{4}-\d\d-\d\dT[\d:.]+Z start com\.example: waiting for the servers$/);
});

test("every running copy of an app is listed by Launch Services' pid, and the apps under a folder alone are ended", async () => {
  const list = [
    'ASN:0x0-0x1-"LaunchServices":',
    ' 1) "QaFixture" ASN:0x0-0x1a01a:',
    '    bundleID="com.tonypine.symphony.qa-fixture"',
    '    bundle path="/Users/admin/runner/_work/_temp/qa-fixture/Debug/QaFixture.app"',
    "    pid = 1464 type=\"Foreground\" flavor=3",
    ' 2) "Finder" ASN:0x0-0x20020:',
    '    bundleID="com.apple.finder"',
    "    pid = 747 type=\"Foreground\"",
    ' 3) "QaFixture" ASN:0x0-0x1b01b:',
    '    bundleID="com.tonypine.symphony.qa-fixture"',
    "    pid = 1467 type=\"Foreground\"",
  ].join("\n");
  assert.deepEqual(await appPids("com.tonypine.symphony.qa-fixture", answering(list)), [1464, 1467]);
  assert.deepEqual(await appPids("com.example.none", answering(list)), []);
  assert.deepEqual(await appPids("com.example.none", failing("")), []);
  const ended = [];
  const wda = "/opt/symphony/wda-mac/5.3.0";
  const withRunner = `${list}\n 4) "WebDriverAgentRunner-Runner" ASN:0x0-0x1c01c:\n    bundleID="com.facebook.wda.runner.xctrunner"\n    bundle path="${wda}/Build/Products/Debug/WebDriverAgentRunner-Runner.app"\n    pid = 1501 type="UIElement"`;
  assert.deepEqual(await endAppsUnder(wda, { runTool: answering(withRunner), end: (pid) => ended.push(pid) }), [1501]);
  assert.deepEqual(ended, [1501], "only the app under the folder is ended, not the desktop user's others");
  assert.deepEqual(await endAppsUnder(wda, { runTool: failing(""), end: (pid) => ended.push(pid) }), []);
  // Another session's runner, running before this session started its own, is spared.
  const twoRunners = `${withRunner}\n 5) "WebDriverAgentRunner-Runner" ASN:0x0-0x1d01d:\n    bundleID="com.facebook.wda.runner.xctrunner"\n    bundle path="${wda}/Build/Products/Debug/WebDriverAgentRunner-Runner.app"\n    pid = 1620 type="UIElement"`;
  const older = await appPidsUnder(wda, answering(withRunner));
  assert.deepEqual(older, [1501]);
  ended.length = 0;
  assert.deepEqual(await endAppsUnder(wda, { sparing: older, runTool: answering(twoRunners), end: (pid) => ended.push(pid) }), [1620]);
  assert.deepEqual(ended, [1620], "the older runner, another session's, is not ended");
  assert.deepEqual((await appInstances("com.tonypine.symphony.qa-fixture", answering(list))).map((instance) => instance.path), [
    "/Users/admin/runner/_work/_temp/qa-fixture/Debug/QaFixture.app",
    null,
  ]);
});

test("Appium starts on loopback with its log filtered of what is typed and the keys pressed", () => {
  const folder = join(dirname(fileURLToPath(import.meta.url)), "..");
  const filters = JSON.parse(readFileSync(join(folder, "appium-log-filters.json"), "utf8"));
  const filtered = (line) => filters.reduce((text, rule) => text.replace(new RegExp(rule.pattern, "g"), rule.replacer), line);
  const args = appiumArguments({ folder, appiumPort: 4723 });
  assert.deepEqual(args.slice(0, 6), [join(folder, "node_modules/appium/index.js"), "server", "--address", "127.0.0.1", "--port", "4723"]);
  assert.equal(args[args.indexOf("--log-filters") + 1], join(folder, "appium-log-filters.json"));

  assert.equal(filtered('--> POST /session/s/element/e/value {"text":"fake secret","value":["f","a"]}'), '--> POST /session/s/element/e/value {"text":"**SECURE**","value":["**SECURE**"]}');
  assert.equal(
    filtered('--> POST /session/s/execute/sync {"script":"macos: keys","args":[{"keys":[{"key":"f","modifierFlags":0},{"key":"a","modifierFlags":0}]}]}'),
    '--> POST /session/s/execute/sync {"script":"macos: keys","args":[{"keys":[{"key":"**SECURE**","modifierFlags":0},{"key":"**SECURE**","modifierFlags":0}]}]}',
  );
  const find = '--> POST /session/s/element {"using":"accessibility id","value":"save"}';
  assert.equal(filtered(find), find, "a find's query stays readable");
});

test("a session's Appium home is writable and links the adapter's packages, never its build-time manifest", async () => {
  const { mkdtempSync, mkdirSync, writeFileSync, readlinkSync, readdirSync, accessSync, constants } = await import("node:fs");
  const { tmpdir } = await import("node:os");
  const folder = mkdtempSync(join(tmpdir(), "adapter-"));
  mkdirSync(join(folder, "node_modules", ".cache", "appium"), { recursive: true });
  mkdirSync(join(folder, "node_modules", "appium-mac2-driver"));
  mkdirSync(join(folder, "node_modules", "@appium"));
  writeFileSync(join(folder, "node_modules", ".cache", "appium", "extensions.yaml"), "installPath: /build/time/path\n");
  writeFileSync(join(folder, "package.json"), '{"name":"macos-appium"}');
  const parent = mkdtempSync(join(tmpdir(), "sessions-"));

  const made = [];
  const home = await prepareAppiumHome(folder, { parent, onMade: (path) => made.push(path) });

  accessSync(home, constants.W_OK);
  assert.equal(readFileSync(join(home, "package.json"), "utf8"), '{"name":"macos-appium"}');
  assert.deepEqual(readdirSync(join(home, "node_modules")).sort(), ["@appium", "appium-mac2-driver"]);
  assert.equal(readlinkSync(join(home, "node_modules", "appium-mac2-driver")), join(folder, "node_modules", "appium-mac2-driver"));
  assert.deepEqual(made, [dirname(home)], "the session's folder is handed over for removal");
});

test("a session's Appium home that fails partway was already handed over for removal", async () => {
  const { mkdtempSync, existsSync } = await import("node:fs");
  const folder = mkdtempSync(join(tmpdir(), "adapter-"));
  const parent = mkdtempSync(join(tmpdir(), "sessions-"));
  const made = [];

  await assert.rejects(prepareAppiumHome(folder, { parent, onMade: (path) => made.push(path) }), /ENOENT/);

  assert.equal(made.length, 1);
  assert.ok(existsSync(made[0]) && dirname(made[0]) === parent);
});
