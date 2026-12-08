import assert from "node:assert/strict";
import { mkdir, mkdtemp, readFile, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { androidEnvironment, androidSdk, appPid, avdFiles, forceStop, freeConsolePort, keepDeviceLog, onPath, startActivity, startedEarly, systemImage } from "../lib/host.mjs";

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

test("the app's process, stopping it and starting its activity go through adb on the emulator", async () => {
  const calls = [];
  const emulator = { serial: "emulator-5554" };
  const tool = (answer) => async (_emulator, args) => {
    calls.push(args);
    if (answer instanceof Error) throw answer;
    return answer;
  };
  assert.equal(await appPid(emulator, "com.example", tool("4242\n")), 4242);
  assert.equal(await appPid(emulator, "com.example", tool("")), null);
  assert.equal(await appPid(emulator, "com.example", tool(new Error("device offline"))), null);
  await forceStop(emulator, "com.example", tool(new Error("gone")));
  await startActivity(emulator, "com.example", ".Home", tool(""));
  assert.deepEqual(calls.slice(-2), [
    ["shell", "am", "force-stop", "com.example"],
    ["shell", "am", "start", "-W", "-n", "com.example/.Home"],
  ]);
});

test("the device's log of warnings and errors is kept from adb logcat", async () => {
  const calls = [];
  const file = join(await mkdtemp(join(tmpdir(), "android-logs-")), "logcat.log");
  await keepDeviceLog({ serial: "emulator-5554" }, file, async (_emulator, args) => (calls.push(args), "E AndroidRuntime: FATAL EXCEPTION\n"));
  assert.deepEqual(calls, [["logcat", "-d", "-t", "2000", "*:W"]]);
  assert.equal(await readFile(file, "utf8"), "E AndroidRuntime: FATAL EXCEPTION\n");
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
