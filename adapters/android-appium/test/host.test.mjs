import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdir, mkdtemp, readFile, readdir, readlink, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { fstatSync, readFileSync } from "node:fs";
import { androidEnvironment, androidSdk, appPid, appiumArguments, avdFiles, endApp, forceStop, freeConsolePort, keepDeviceLog, launcherActivity, onPath, prepareAppiumHome, sessionMark, spawnWithLog, startActivity, startedEarly, systemImage } from "../lib/host.mjs";

// An SDK the way the run's image lays it out: platform-tools/adb (linked from a bin folder on
// PATH), emulator/emulator and one system image.
async function sdk({ withEmulator = true, image = "android-35/google_apis/x86_64" } = {}) {
  const root = await mkdtemp(join(tmpdir(), "android-sdk-"));
  await mkdir(join(root, "platform-tools"), { recursive: true });
  await writeFile(join(root, "platform-tools", "adb"), "#!/bin/sh\n", { mode: 0o755 });
  if (withEmulator) {
    await mkdir(join(root, "emulator"), { recursive: true });
    await writeFile(join(root, "emulator", "emulator"), "#!/bin/sh\n", { mode: 0o755 });
  }
  if (image) {
    await mkdir(join(root, "system-images", ...image.split("/")), { recursive: true });
    await writeFile(join(root, "system-images", ...image.split("/"), "system.img"), "");
  }
  const bin = await mkdtemp(join(tmpdir(), "android-bin-"));
  await symlink(join(root, "platform-tools", "adb"), join(bin, "adb"));
  return { root, path: `/nonexistent:${bin}` };
}

test("the SDK is found from adb on PATH, through its link, with the emulator beside it", async () => {
  const { root, path } = await sdk();
  const found = androidSdk(path);
  assert.equal(found.adb, onPath("adb", path));
  assert.match(found.emulator, /emulator\/emulator$/);
  assert.ok(found.emulator.endsWith(join("emulator", "emulator")) && found.root.endsWith(root.split("/").pop()));
  assert.equal(onPath("adb", ""), null);
});

test("no adb, no emulator or no system image is an environment_fault naming android-emulator", async () => {
  assert.throws(() => androidSdk("/nonexistent"), (error) => error.code === "environment_fault" && /^android-emulator: adb is not on PATH/.test(error.detail));
  const { path } = await sdk({ withEmulator: false });
  assert.throws(() => androidSdk(path), (error) => error.code === "environment_fault" && /has no emulator/.test(error.detail));
  const bare = await sdk({ image: null });
  await assert.rejects(systemImage(bare.root), (error) => error.code === "environment_fault" && /^android-emulator: .* has no system image/.test(error.detail));
});

test("the one system image becomes the AVD, written by hand for its ABI", async () => {
  const { root } = await sdk({ image: "android-35/google_apis/arm64-v8a" });
  const image = await systemImage(root);
  assert.deepEqual(image, { path: "system-images/android-35/google_apis/arm64-v8a/", abi: "arm64-v8a" });
  const files = avdFiles("/home/runner/.symphony-android/avd", image);
  assert.match(files["/home/runner/.symphony-android/avd/symphony.ini"], /path=\/home\/runner\/.symphony-android\/avd\/symphony.avd\ntarget=android-35\n/);
  const config = files["/home/runner/.symphony-android/avd/symphony.avd/config.ini"];
  assert.match(config, /^abi.type=arm64-v8a$/m);
  assert.match(config, /^hw.cpu.arch=arm64$/m);
  assert.match(config, /^image.sysdir.1=system-images\/android-35\/google_apis\/arm64-v8a\/$/m);
  assert.match(avdFiles("/a", { path: "system-images/android-35/google_apis/x86_64/", abi: "x86_64" })["/a/symphony.avd/config.ini"], /^hw.cpu.arch=x86_64$/m);
});

test("the emulator takes the first even console port whose adb port is free too", async () => {
  const taken = new Set([5554, 5557]);
  assert.equal(await freeConsolePort(async (port) => !taken.has(port)), 5558);
  await assert.rejects(freeConsolePort(async () => false), (error) => error.code === "environment_fault" && /^android-emulator: no emulator port/.test(error.detail));
});

test("adb, the emulator and Appium share the sandbox's own adb server and AVD folder", () => {
  const env = androidEnvironment({ root: "/opt/android-sdk", javaHome: "/usr/lib/jvm/java-17" }, 41234, "/home/runner");
  assert.equal(env.ANDROID_HOME, "/opt/android-sdk");
  assert.equal(env.ANDROID_ADB_SERVER_PORT, "41234");
  assert.equal(env.ANDROID_AVD_HOME, "/home/runner/.symphony-android/avd");
  assert.equal(env.JAVA_HOME, "/usr/lib/jvm/java-17");
  assert.equal(androidEnvironment({ root: "/s", javaHome: null }, 1, "/h").JAVA_HOME, process.env.JAVA_HOME);
});

test("the emulator and its adb server are no process of the session's, Appium's server is", () => {
  process.env.SYMPHONY_UI_SESSION = "mark-1";
  try {
    assert.equal("SYMPHONY_UI_SESSION" in androidEnvironment({ root: "/s", javaHome: null }, 1, "/h"), false);
    assert.deepEqual(sessionMark(), { SYMPHONY_UI_SESSION: "mark-1" });
  } finally {
    delete process.env.SYMPHONY_UI_SESSION;
  }
  assert.deepEqual(sessionMark(), {});
});

test("the app's process, stopping it and starting its activity go through adb on the emulator", async () => {
  const calls = [];
  const emulator = { serial: "emulator-5554" };
  const tool = (answer) => async (_emulator, args) => {
    calls.push(args);
    if (answer instanceof Error) throw answer;
    return answer;
  };
  assert.equal(await appPid(emulator, "com.example", tool("  PID NAME\n 41 com.example:sync\n 42 com.example.other\n4242 com.example\nasked\n")), 4242);
  assert.equal(await appPid(emulator, "com.example", tool("  PID NAME\n 41 com.example:sync\nasked\n")), null);
  assert.equal(await appPid(emulator, "com.example", tool("  PID NAME\r\nasked\r\n")), null);
  const unanswered = (why) => (error) => error.code === "timeout" && error.detail === `the device did not say whether com.example runs: ${why}`;
  await assert.rejects(appPid(emulator, "com.example", tool(new Error("device offline"))), unanswered("device offline"));
  await assert.rejects(appPid(emulator, "com.example", tool("")), unanswered("it answered nothing"));
  await assert.rejects(forceStop(emulator, "com.example", tool(new Error("device offline"))), /device offline/);
  await startActivity(emulator, "com.example", ".Home", tool(""));
  assert.deepEqual(calls.slice(-2), [
    ["shell", "am", "force-stop", "com.example"],
    ["shell", "am", "start", "-W", "-n", "com.example/.Home"],
  ]);
});

// A device whose app answers each of `pids` in turn (the last from then on), null for none; an Error is no answer.
function device(pids, stopFailure = null) {
  let asked = 0;
  return async (_emulator, args) => {
    if (args.includes("force-stop")) {
      if (stopFailure) throw stopFailure;
      return "";
    }
    const pid = pids[Math.min(asked++, pids.length - 1)];
    if (pid instanceof Error) throw pid;
    return `  PID NAME\n${pid ? `${pid} com.example:sync\n` : ""}asked\n`;
  };
}

test("an app is ended once the device says it has no process; one that stays is named, a device that does not answer is no answer", async () => {
  const end = (adbTool) => endApp({}, "com.example", { withinMs: 20, pollMs: 1, adbTool });
  await end(device([7, 7, null]));
  await end(device([null], new Error("refused")));
  await assert.rejects(end(device([7], new Error("refused"))), (error) => error.code === "adapter_fault" && error.detail === "com.example:sync (pid 7) still running 0.02 s after com.example was stopped (stopping it failed: refused)");
  await assert.rejects(end(device([new Error("device offline")])), (error) => error.code === "timeout");
});

// bin/end-app as the host runs it: a real process, with the sandbox's HOME and PATH, and an adb that answers `adb`.
async function runEndApp(adb, pid) {
  const root = await mkdtemp(join(tmpdir(), "android-end-app-"));
  const sdk = join(root, "sdk");
  await mkdir(join(sdk, "platform-tools"), { recursive: true });
  await mkdir(join(sdk, "emulator"), { recursive: true });
  await writeFile(join(sdk, "platform-tools", "adb"), `#!/bin/sh\n${adb}\n`, { mode: 0o755 });
  await writeFile(join(sdk, "emulator", "emulator"), "#!/bin/sh\n", { mode: 0o755 });
  if (pid) {
    await mkdir(join(root, ".symphony-android"), { recursive: true });
    await writeFile(join(root, ".symphony-android", "emulator.json"), JSON.stringify({ pid, consolePort: 5554, adbServerPort: 41234 }));
  }
  const script = fileURLToPath(new URL("../bin/end-app", import.meta.url));
  const env = { HOME: root, PATH: `${join(sdk, "platform-tools")}:${process.env.PATH}` };
  return new Promise((resolve) => execFile(script, ['{"app_package":"com.example"}'], { env }, (error, stdout, stderr) => resolve({ status: error?.code ?? 0, stdout, stderr })));
}

test("bin/end-app says what the device says: ended, or not answered; with no emulator left nothing runs", async () => {
  const closed = { status: 0, stdout: '{"closed":true}\n', stderr: "" };
  assert.deepEqual(await runEndApp('case "$*" in *"ps -A"*) echo asked ;; esac', process.pid), closed);
  assert.deepEqual(await runEndApp("exit 1", null), closed);
  const dark = 'case "$*" in *"settings get"*) echo no ;; *"uimode night"*) echo "Night mode: yes" ;; *"ps -A"*) echo asked ;; esac';
  assert.equal((await runEndApp(dark, process.pid)).stdout, '{"closed":false,"detail":"the emulator\'s night mode was not put back to no: it is still yes"}\n');
  const offline = await runEndApp('echo "error: device offline" >&2; exit 1', process.pid);
  assert.equal(offline.status, 1);
  assert.equal(offline.stderr, "android-appium: the device did not say whether com.example runs: error: device offline\n");
});

test("a session's Appium home links the adapter's packages, never the manifest its build wrote", async () => {
  const folder = await mkdtemp(join(tmpdir(), "android-adapter-"));
  for (const entry of [".cache", "appium-uiautomator2-driver"]) await mkdir(join(folder, "node_modules", entry), { recursive: true });
  await writeFile(join(folder, "package.json"), '{"name":"android-appium"}');

  const home = await prepareAppiumHome(folder, folder);

  assert.equal(await readFile(join(home, "package.json"), "utf8"), '{"name":"android-appium"}');
  assert.deepEqual(await readdir(join(home, "node_modules")), ["appium-uiautomator2-driver"]);
  assert.equal(await readlink(join(home, "node_modules", "appium-uiautomator2-driver")), join(folder, "node_modules", "appium-uiautomator2-driver"));
});

test("the launcher's activity is read from the installed package; one with none is named", async () => {
  const asked = [];
  const answers = (answer) => async (_emulator, args) => {
    asked.push(args.join(" "));
    return answer;
  };
  const found = "1 activities found:\n  priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=false\n  com.example/.HomeActivity\n";
  assert.equal(await launcherActivity({}, "com.example", answers(found)), ".HomeActivity");
  assert.deepEqual(asked, ["shell cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER com.example"]);
  await assert.rejects(launcherActivity({}, "com.example", answers("No activities found\n")), (error) => error.code === "not_found" && /com\.example is not installed/.test(error.message));
  await assert.rejects(launcherActivity({}, "com.other", answers(found)), (error) => error.code === "not_found");
});

test("an app with several launcher activities is refused, each named for the target to pick one", async () => {
  const details = "  priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=false\n";
  const found = `2 activities found:\n${details}  com.example/.HomeActivity\n${details}  com.example/leakcanary.internal.activity.LeakLauncherActivity\n`;
  await assert.rejects(launcherActivity({}, "com.example", async () => found), (error) => {
    assert.equal(error.code, "invalid_params");
    assert.match(error.message, /com\.example has 2 launcher activities: \.HomeActivity, leakcanary\.internal\.activity\.LeakLauncherActivity/);
    assert.match(error.message, /ui\.android\.target\.app_activity/);
    return true;
  });
});

test("the device's log of warnings and errors is kept from adb logcat", async () => {
  const calls = [];
  const file = join(await mkdtemp(join(tmpdir(), "android-logs-")), "logcat.log");
  await keepDeviceLog({ serial: "emulator-5554" }, file, async (_emulator, args) => (calls.push(args), "E AndroidRuntime: FATAL EXCEPTION\n"));
  assert.deepEqual(calls, [["logcat", "-d", "-t", "2000", "*:W"]]);
  assert.equal(await readFile(file, "utf8"), "E AndroidRuntime: FATAL EXCEPTION\n");
});

test("when adb cannot read the device's log, the file says why", async () => {
  const file = join(await mkdtemp(join(tmpdir(), "android-logs-")), "logcat.log");
  await keepDeviceLog({ serial: "emulator-5554" }, file, async () => {
    throw new Error("device offline");
  });
  assert.equal(await readFile(file, "utf8"), "adb logcat failed: device offline\n");
});

// A log line through the adapter's filters the way Appium applies them (its
// SecureValuesPreprocessor): each rule's pattern as a global RegExp, replaced by its replacer.
const folder = join(dirname(fileURLToPath(import.meta.url)), "..");
const filters = JSON.parse(readFileSync(join(folder, "appium-log-filters.json"), "utf8"));
const filtered = (line) => filters.reduce((text, rule) => text.replace(new RegExp(rule.pattern, "g"), rule.replacer), line);

test("Appium starts on loopback with its log filtered of what is typed and the keys pressed", () => {
  const args = appiumArguments({ folder, appiumPort: 4723 });
  assert.deepEqual(args.slice(0, 6), [join(folder, "node_modules/appium/index.js"), "server", "--address", "127.0.0.1", "--port", "4723"]);
  assert.equal(args[args.indexOf("--log-filters") + 1], join(folder, "appium-log-filters.json"));

  assert.equal(filtered('--> POST /session/s/element/e/value {"text":"fake \\"secret\\"","value":["f","a"]}'), '--> POST /session/s/element/e/value {"text":"**SECURE**","value":["**SECURE**"]}');
  assert.equal(
    filtered('{"actions":[{"type":"key","id":"keyboard","actions":[{"type":"keyDown","value":"f"},{"type":"keyUp","value":"f"}]}]}'),
    '{"actions":[{"type":"key","id":"keyboard","actions":[{"type":"keyDown","value":"**SECURE**"},{"type":"keyUp","value":"**SECURE**"}]}]}',
  );
  assert.equal(filtered('--> POST /session/s/element/e/value {"text":"fake text Appium short'), '--> POST /session/s/element/e/value {"text":"**SECURE**"', "a shortened body is filtered to its end");
  const find = '--> POST /session/s/element {"using":"xpath","value":"//*[@text=\'Save\']"}';
  assert.equal(filtered(find), find, "a find's query stays readable");
});

test("a process's output goes to its log file, appended, or nowhere; this process keeps no descriptor", async () => {
  const file = join(await mkdtemp(join(tmpdir(), "android-logs-")), "appium.log");
  const spawned = [];
  const spawnProcess = (command, args, options) => (spawned.push([command, args, options]), { pid: 1 });
  spawnWithLog("node", ["a"], { env: {} }, null, spawnProcess);
  assert.deepEqual(spawned[0][2], { env: {}, stdio: ["ignore", "ignore", "ignore"] });
  spawnWithLog("node", ["b"], { env: {} }, file, spawnProcess);
  const [, out, err] = spawned[1][2].stdio;
  assert.equal(out, err);
  assert.throws(() => fstatSync(out), { code: "EBADF" }, "the descriptor is closed once the child has it");
  assert.throws(() => spawnWithLog("node", ["c"], {}, file, () => {
    throw new Error("spawn failed");
  }), /spawn failed/);
  assert.throws(() => fstatSync(out), { code: "EBADF" }, "and when the spawn fails");
});

test("the servers start once, early, and again after a start that failed", async () => {
  let starts = 0;
  let stopped = 0;
  const servers = startedEarly(async () => {
    starts += 1;
    if (starts === 1) throw new Error("no emulator");
    return { appiumPort: 4723, stop: () => (stopped += 1) };
  });
  await assert.rejects(servers.get(), /no emulator/);
  assert.equal((await servers.get()).appiumPort, 4723);
  assert.equal((await servers.get()).appiumPort, 4723);
  assert.equal(starts, 2);
  await servers.stop();
  assert.equal(stopped, 1);
});
