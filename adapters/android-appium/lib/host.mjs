// What the adapter starts in the run's sandbox besides the app: an Android emulator (kept warm for
// the sandbox's life, one per sandbox, its state under $HOME) and the Appium server with the
// UiAutomator2 driver, which drives it.
//
// The SDK is found from adb on PATH (platform-tools), the emulator beside it and the one system
// image the host installed under system-images/: the run's image on Linux, the host's provisioning
// on a Mac. Nothing is downloaded. What is missing is an environment_fault naming android-emulator,
// never a hang. The emulator and its adb server take ports of their own, so they never clash with
// another sandbox's; isolation from another sandbox's emulator is the host's (a container's own
// loopback on Linux, one Android session at a time on a Mac: adapters/README.md).
import { execFile, spawn } from "node:child_process";
import { closeSync, existsSync, openSync, realpathSync, rmSync, statSync } from "node:fs";
import { copyFile, mkdir, mkdtemp, readFile, readdir, rm, stat, symlink, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import { homedir, tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { AdapterError } from "./errors.mjs";

const CAPABILITY = "android-emulator";
const AVD_NAME = "symphony";
const BOOT_TIMEOUT_MS = 300_000;
const STARTUP_TIMEOUT_MS = 90_000;
const POLL_MS = 1_000;
const LOCK_STALE_MS = BOOT_TIMEOUT_MS + 60_000;
// The emulator's console ports adb finds on its own: even ports from 5554 to 5584.
const FIRST_CONSOLE_PORT = 5554;
const LAST_CONSOLE_PORT = 5584;

// What the host marks a session's processes with (adapters/README.md): Appium's server is one of them.
const SESSION_MARK = "SYMPHONY_UI_SESSION";
export const sessionMark = (env = process.env) => (env[SESSION_MARK] ? { [SESSION_MARK]: env[SESSION_MARK] } : {});

export const stateFolder = (home = homedir()) => join(home, ".symphony-android");

export function run(file, args, { timeout = 30_000, env = process.env } = {}) {
  return new Promise((resolve, reject) => {
    execFile(file, args, { timeout, env, maxBuffer: 16 << 20 }, (error, stdout, stderr) => {
      if (error) reject(Object.assign(error, { stdout, stderr }));
      else resolve(String(stdout));
    });
  });
}

// The program's absolute path on PATH, or null.
export function onPath(name, path = process.env.PATH ?? "") {
  for (const folder of path.split(delimiter).filter(Boolean)) {
    const candidate = join(folder, name);
    try {
      if (statSync(candidate).isFile()) return candidate;
    } catch {
      // Not in this folder.
    }
  }
  return null;
}

// The Android SDK: the folder holding the platform-tools that hold adb, and its emulator.
export function androidSdk(path = process.env.PATH ?? "") {
  const adb = onPath("adb", path);
  if (!adb) throw new AdapterError("environment_fault", `${CAPABILITY}: adb is not on PATH, so this host has no Android SDK`);
  const root = dirname(dirname(realpathSync(adb)));
  const emulator = join(root, "emulator", "emulator");
  if (!existsSync(emulator)) throw new AdapterError("environment_fault", `${CAPABILITY}: the Android SDK at ${root} has no emulator`);
  const java = onPath("java", path);
  return { root, adb, emulator, javaHome: java ? dirname(dirname(realpathSync(java))) : null };
}

// The SDK's one system image, as its path under the SDK (system-images;<api>;<tag>;<abi>).
export async function systemImage(sdkRoot) {
  const images = join(sdkRoot, "system-images");
  for (const api of (await readdir(images).catch(() => [])).sort().reverse()) {
    for (const tag of (await readdir(join(images, api)).catch(() => [])).sort()) {
      for (const abi of (await readdir(join(images, api, tag)).catch(() => [])).sort()) {
        if (existsSync(join(images, api, tag, abi, "system.img"))) return { path: `system-images/${api}/${tag}/${abi}/`, abi };
      }
    }
  }
  throw new AdapterError("environment_fault", `${CAPABILITY}: the Android SDK at ${sdkRoot} has no system image`);
}

// The AVD's files, written by hand so no avdmanager (and no Java) is needed: its .ini and its
// config.ini, for a phone-sized screen.
export function avdFiles(avdHome, image) {
  const folder = join(avdHome, `${AVD_NAME}.avd`);
  const pointer = `avd.ini.encoding=UTF-8\npath=${folder}\ntarget=android-${/android-(\d+)/.exec(image.path)?.[1] ?? "35"}\n`;
  const config = [
    "PlayStore.enabled=false",
    `abi.type=${image.abi}`,
    `hw.cpu.arch=${image.abi.startsWith("arm64") ? "arm64" : "x86_64"}`,
    `image.sysdir.1=${image.path}`,
    "hw.lcd.width=1080",
    "hw.lcd.height=2400",
    "hw.lcd.density=420",
    "hw.ramSize=2048",
    "hw.keyboard=yes",
    "hw.gpu.enabled=yes",
    "hw.gpu.mode=swiftshader_indirect",
    "disk.dataPartition.size=2G",
    "showDeviceFrame=no",
    "",
  ].join("\n");
  return { [join(avdHome, `${AVD_NAME}.ini`)]: pointer, [join(folder, "config.ini")]: config };
}

function portIsFree(port) {
  return new Promise((resolve) => {
    const server = createServer();
    server.unref();
    server.once("error", () => resolve(false));
    server.listen(port, "127.0.0.1", () => server.close(() => resolve(true)));
  });
}

export function freePort() {
  return new Promise((resolve, reject) => {
    const server = createServer();
    server.unref();
    server.on("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
  });
}

// A console port whose adb port (the next one) is free too, in the range adb scans.
export async function freeConsolePort(isFree = portIsFree) {
  for (let port = FIRST_CONSOLE_PORT; port <= LAST_CONSOLE_PORT; port += 2) {
    if ((await isFree(port)) && (await isFree(port + 1))) return port;
  }
  throw new AdapterError("environment_fault", `${CAPABILITY}: no emulator port is free from ${FIRST_CONSOLE_PORT} to ${LAST_CONSOLE_PORT}`);
}

export function alive(pid) {
  if (!pid) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error.code === "EPERM";
  }
}

// The environment adb, the emulator and Appium run in: the sandbox's own adb server.
export function androidEnvironment(sdk, adbServerPort, home = homedir()) {
  const env = { ...process.env, ANDROID_HOME: sdk.root, ANDROID_SDK_ROOT: sdk.root, ANDROID_AVD_HOME: join(stateFolder(home), "avd"), ANDROID_ADB_SERVER_PORT: String(adbServerPort) };
  if (sdk.javaHome) env.JAVA_HOME = sdk.javaHome;
  // The emulator and its adb server outlive the session, whose processes the host ends by this mark.
  delete env[SESSION_MARK];
  return env;
}

// adb against the sandbox's emulator.
export function adb(emulator, args, options = {}) {
  return run(emulator.sdk.adb, ["-s", emulator.serial, ...args], { env: emulator.env, ...options });
}

async function booted(emulator) {
  const answer = await adb(emulator, ["shell", "getprop", "sys.boot_completed"], { timeout: 5_000 }).catch(() => "");
  return answer.trim() === "1";
}

// Holds the sandbox's emulator lock while `work` runs: one boot at a time, however many adapters
// start at once. A lock older than a boot is a dead adapter's and is taken over.
async function locked(folder, work) {
  const lock = join(folder, "lock");
  await mkdir(folder, { recursive: true });
  const deadline = Date.now() + LOCK_STALE_MS;
  for (;;) {
    try {
      await mkdir(lock);
      break;
    } catch (error) {
      if (error.code !== "EEXIST") throw error;
      const age = Date.now() - statSync(lock, { throwIfNoEntry: false })?.mtimeMs;
      if (age > LOCK_STALE_MS || Date.now() > deadline) await rm(lock, { recursive: true, force: true });
      else await new Promise((resolve) => setTimeout(resolve, POLL_MS));
    }
  }
  try {
    return await work();
  } finally {
    await rm(lock, { recursive: true, force: true });
  }
}

async function readState(file) {
  try {
    return JSON.parse(await readFile(file, "utf8"));
  } catch {
    return null;
  }
}

// The sandbox's emulator, booted: the one already running when it still answers, or a new one.
// It is started apart from the adapter, so it outlives the session and the next one finds it warm;
// the sandbox's end ends it.
export async function warmEmulator({ home = homedir(), path = process.env.PATH ?? "", timeoutMs = BOOT_TIMEOUT_MS } = {}) {
  const sdk = androidSdk(path);
  const folder = stateFolder(home);
  const file = join(folder, "emulator.json");
  return locked(folder, async () => {
    const known = await readState(file);
    if (known && alive(known.pid)) {
      const emulator = { sdk, serial: `emulator-${known.consolePort}`, env: androidEnvironment(sdk, known.adbServerPort, home), pid: known.pid, adbServerPort: known.adbServerPort };
      if (await booted(emulator)) return emulator;
      process.kill(known.pid, "SIGKILL");
    }
    const image = await systemImage(sdk.root);
    for (const [name, contents] of Object.entries(avdFiles(join(folder, "avd"), image))) {
      await mkdir(dirname(name), { recursive: true });
      await writeFile(name, contents);
    }
    const consolePort = await freeConsolePort();
    const adbServerPort = await freePort();
    const env = androidEnvironment(sdk, adbServerPort, home);
    const child = spawn(
      sdk.emulator,
      ["-avd", AVD_NAME, "-port", String(consolePort), "-no-window", "-no-audio", "-no-boot-anim", "-no-snapshot", "-gpu", "swiftshader_indirect", "-netdelay", "none", "-netspeed", "full"],
      { env, detached: true, stdio: "ignore" },
    );
    child.unref();
    const emulator = { sdk, serial: `emulator-${consolePort}`, env, pid: child.pid, adbServerPort };
    const deadline = Date.now() + timeoutMs;
    while (!(await booted(emulator))) {
      if (!alive(child.pid) || child.exitCode !== null) throw new AdapterError("environment_fault", `${CAPABILITY}: the emulator ended as it booted (status ${child.exitCode})`);
      if (Date.now() > deadline) {
        process.kill(child.pid, "SIGKILL");
        throw new AdapterError("environment_fault", `${CAPABILITY}: the emulator did not boot within ${timeoutMs / 1000} s`);
      }
      await new Promise((resolve) => setTimeout(resolve, POLL_MS));
    }
    await writeFile(file, JSON.stringify({ pid: child.pid, consolePort, adbServerPort }));
    return emulator;
  });
}

async function answers(url) {
  try {
    const response = await fetch(url, { signal: AbortSignal.timeout(2_000) });
    return response.ok;
  } catch {
    return false;
  }
}

// The Appium server's command line: on loopback, its log filtered by the adapter's
// appium-log-filters.json (`--log-filters`, which Appium applies itself). The rules write
// **SECURE** in place of what a request's body types: the text sent to an element
// (`elementSendKeys`'s `text` and `value`) and the keys pressed (`performActions`' keyDown and keyUp
// values); each one stops at the end of the line too, since Appium shortens a long body. Appium
// reads an array argument as comma-separated values, so the rules go by their file, not inline.
export function appiumArguments({ folder, appiumPort }) {
  return [
    join(folder, "node_modules", "appium", "index.js"),
    "server",
    "--address",
    "127.0.0.1",
    "--port",
    String(appiumPort),
    "--log-level",
    "info",
    "--log-timestamp",
    "--log-filters",
    join(folder, "appium-log-filters.json"),
    "--allow-insecure",
    "uiautomator2:adb_shell",
  ];
}

// A session's own Appium home, as macos-appium makes one: a folder linking the adapter's packages, whose
// manifest of drivers Appium writes there. The artifact's own manifest holds the path it was built
// at, where no driver is once the artifact is unpacked, and its folder is read-only on a host.
export async function prepareAppiumHome(folder, parent = tmpdir()) {
  const home = await mkdtemp(join(parent, "symphony-appium-"));
  const packages = join(home, "node_modules");
  await mkdir(packages);
  await copyFile(join(folder, "package.json"), join(home, "package.json"));
  for (const entry of await readdir(join(folder, "node_modules"))) {
    if (entry !== ".cache") await symlink(join(folder, "node_modules", entry), join(packages, entry));
  }
  return home;
}

// Starts the sandbox's emulator (or finds it warm) and the Appium server, and answers where Appium
// listens, the emulator, and how to stop Appium. Appium's own log goes to
// logsDirectory/appium.log when `logsDirectory` names a folder, and nowhere otherwise.
export async function startServers({ folder, logsDirectory = null, timeoutMs = STARTUP_TIMEOUT_MS }) {
  const emulator = await warmEmulator();
  const appiumPort = await freePort();
  const appiumHome = await prepareAppiumHome(folder);
  const appium = spawnWithLog(process.execPath, appiumArguments({ folder, appiumPort }), { env: { ...emulator.env, ...sessionMark(), APPIUM_HOME: appiumHome } }, logsDirectory && join(logsDirectory, "appium.log"));
  const stop = () => {
    if (appium.exitCode === null) appium.kill("SIGKILL");
    rmSync(appiumHome, { recursive: true, force: true });
  };
  const deadline = Date.now() + timeoutMs;
  while (!(await answers(`http://127.0.0.1:${appiumPort}/status`))) {
    if (appium.exitCode !== null || Date.now() > deadline) {
      stop();
      throw new AdapterError("environment_fault", `the Appium server ${appium.exitCode !== null ? `ended as it started (status ${appium.exitCode})` : `did not answer within ${timeoutMs / 1000} s`}`);
    }
    await new Promise((resolve) => setTimeout(resolve, POLL_MS / 2));
  }
  return { appiumPort, emulator, stop };
}

// The app's processes on the emulator, its package's own first: that one, and each it names `<package>:name`
// (a service of its own). A device that is not there and one that runs none look the same in an empty answer:
// the device says it was asked, and one that does not is an error (timeout), never an app that is gone.
export async function appProcesses(emulator, appPackage, adbTool = adb) {
  let failure = "it answered nothing";
  const answer = await adbTool(emulator, ["shell", "ps -A -o PID,NAME && echo asked"], { timeout: 5_000 }).catch((error) => {
    failure = String(error?.stderr || error?.message || error).trim();
    return "";
  });
  const lines = answer.trim().split(/\r?\n/);
  if (lines.at(-1) !== "asked") throw new AdapterError("timeout", `the device did not say whether ${appPackage} runs: ${failure}`);
  return lines
    .map((line) => /^\s*(\d+)\s+(\S+)/.exec(line))
    .filter((line) => line && (line[2] === appPackage || line[2].startsWith(`${appPackage}:`)))
    .map(([, pid, name]) => ({ pid: Number(pid), name }))
    .sort((one, other) => one.name.length - other.name.length);
}

// The pid of the app's own process on the emulator; null when it does not run.
export async function appPid(emulator, appPackage, adbTool = adb) {
  const main = (await appProcesses(emulator, appPackage, adbTool)).find(({ name }) => name === appPackage);
  return main?.pid ?? null;
}

// Stops the app and asks the device until none of its processes is left: an adapter_fault when it still has
// one after `withinMs`, a timeout when the device does not say.
export async function endApp(emulator, appPackage, { withinMs, pollMs, adbTool = adb }) {
  const stopFailure = await forceStop(emulator, appPackage, adbTool).then(() => null, (error) => error);
  const deadline = Date.now() + withinMs;
  for (let left = await appProcesses(emulator, appPackage, adbTool); left.length > 0; left = await appProcesses(emulator, appPackage, adbTool)) {
    if (Date.now() >= deadline) {
      const why = stopFailure ? ` (stopping it failed: ${stopFailure.message ?? stopFailure})` : "";
      throw new AdapterError("adapter_fault", `${left.map(({ pid, name }) => `${name} (pid ${pid})`).join(", ")} still running ${withinMs / 1000} s after ${appPackage} was stopped${why}`);
    }
    await new Promise((resolve) => setTimeout(resolve, pollMs));
  }
}

// The sandbox's emulator as the last session left it, never booted here; null when none runs, and then
// no app does.
export async function emulatorLeft({ home = homedir(), path = process.env.PATH ?? "" } = {}) {
  const known = await readState(join(stateFolder(home), "emulator.json"));
  if (!known || !alive(known.pid)) return null;
  const sdk = androidSdk(path);
  return { sdk, serial: `emulator-${known.consolePort}`, env: androidEnvironment(sdk, known.adbServerPort, home), pid: known.pid, adbServerPort: known.adbServerPort };
}

export async function forceStop(emulator, appPackage, adbTool = adb) {
  await adbTool(emulator, ["shell", "am", "force-stop", appPackage], { timeout: 10_000 });
}

export async function startActivity(emulator, appPackage, appActivity, adbTool = adb) {
  await adbTool(emulator, ["shell", "am", "start", "-W", "-n", `${appPackage}/${appActivity}`], { timeout: 30_000 });
}

// The activity the app's icon opens: the one its installed package declares for the launcher. A
// package may declare several (a debug build that carries LeakCanary): which one is the app is the
// target's to say.
export async function launcherActivity(emulator, appPackage, adbTool = adb) {
  const launcher = ["-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER"];
  const answer = await adbTool(emulator, ["shell", "cmd", "package", "query-activities", "--brief", ...launcher, appPackage], { timeout: 30_000 });
  const prefix = `${appPackage}/`;
  const lines = String(answer).split("\n").map((line) => line.trim());
  const activities = [...new Set(lines.filter((line) => line.startsWith(prefix)).map((line) => line.slice(prefix.length)))];
  if (activities.length === 0) throw new AdapterError("not_found", `${appPackage} is not installed on the emulator, or declares no activity for the launcher`);
  if (activities.length > 1) {
    throw new AdapterError("invalid_params", `${appPackage} has ${activities.length} launcher activities: ${activities.join(", ")}. Name the app's own in the repo manifest, as the part's ui.android.target.app_activity`);
  }
  return activities[0];
}

// The third-party packages installed, each with the APK it was installed from.
export async function installedPackages(emulator, adbTool = adb) {
  const answer = await adbTool(emulator, ["shell", "pm", "list", "packages", "-3", "-f"], { timeout: 30_000 });
  return new Set(
    String(answer)
      .split("\n")
      .map((line) => line.trim())
      .filter((line) => line.startsWith("package:")),
  );
}

// The package a `pm list packages -f` line names: the text after the last "=".
export const packageOfLine = (line) => line.slice(line.lastIndexOf("=") + 1);

// Installs a build's APKs in place of the app: uninstalled first, so it starts without the data an
// earlier build left (a failed uninstall is an app that was not installed), then each APK. Only the
// product's own app may be installed, as the old QA driver allowed only its application ids: a
// package installed or replaced that is not appPackage is uninstalled again and refused.
export async function installApks(emulator, appPackage, apks, adbTool = adb) {
  await adbTool(emulator, ["uninstall", appPackage], { timeout: 60_000 }).catch(() => {});
  const before = await installedPackages(emulator, adbTool);
  for (const apk of apks) {
    try {
      await adbTool(emulator, ["install", "-r", apk], { timeout: 180_000 });
    } catch (error) {
      throw new AdapterError("adapter_fault", `adb did not install ${apk}: ${String(error?.stderr || error?.stdout || error?.message || error).trim()}`);
    }
  }
  const others = [...(await installedPackages(emulator, adbTool))]
    .filter((line) => !before.has(line))
    .map(packageOfLine)
    .filter((name) => name !== appPackage);
  for (const other of others) await adbTool(emulator, ["uninstall", other], { timeout: 60_000 }).catch(() => {});
  if (others.length > 0) throw new AdapterError("invalid_params", `the build installs ${others.join(", ")}, not the product's app ${appPackage}: uninstalled again`);
}

// Uninstalls the packages a session installed.
export async function uninstallPackages(emulator, packages, adbTool = adb) {
  for (const name of packages) await adbTool(emulator, ["uninstall", name], { timeout: 60_000 }).catch(() => {});
}

// The APKs a build's artifact holds: the .apk itself, or the .apk files of its folder.
export async function apksOf(artifact) {
  const found = await stat(artifact).catch(() => null);
  if (!found) throw new AdapterError("not_found", `the build's artifact ${artifact} does not exist: was it built?`);
  if (!found.isDirectory()) {
    if (!artifact.endsWith(".apk")) throw new AdapterError("invalid_params", `${artifact} is not an .apk or a folder of them`);
    return [artifact];
  }
  const apks = (await readdir(artifact)).filter((name) => name.endsWith(".apk")).sort().map((name) => join(artifact, name));
  if (apks.length === 0) throw new AdapterError("not_found", `${artifact} holds no .apk`);
  return apks;
}

// A device setting: rotation, font scale, night mode, through the emulator's shell, answering what it prints.
export async function deviceShell(emulator, args, adbTool = adb) {
  return adbTool(emulator, ["shell", ...args], { timeout: 10_000 });
}

// The screen's pixels per dp, the px an app is laid out in: 160 dots an inch is one to one.
export async function screenDensity(emulator, adbTool = adb) {
  const answer = String(await adbTool(emulator, ["shell", "wm", "density"], { timeout: 10_000 }));
  const dots = (/Override density: (\d+)/.exec(answer) ?? /Physical density: (\d+)/.exec(answer))?.[1];
  if (!dots) throw new AdapterError("adapter_fault", `the emulator did not tell its screen's density: ${answer.trim()}`);
  return Number(dots) / 160;
}

// The emulator's shared Downloads, where the system file picker lists files: the only folder
// upload to downloads writes. A reinstall wipes app data, not Downloads.
export const DOWNLOADS = "/sdcard/Download";

// Puts a file into the emulator's Downloads: pushed from a private temporary folder, handed to the
// media scanner so the picker lists it at once, and its size read back from the device. Answers
// the size on the device.
export async function pushDownload(emulator, name, bytes, adbTool = adb) {
  const folder = await mkdtemp(join(tmpdir(), "symphony-download-"));
  const local = join(folder, name);
  const remote = `${DOWNLOADS}/${name}`;
  try {
    await writeFile(local, bytes);
    await adbTool(emulator, ["push", local, remote], { timeout: 60_000 });
  } catch (error) {
    throw new AdapterError("adapter_fault", `adb did not push ${name} to ${DOWNLOADS}: ${String(error?.stderr || error?.message || error).trim()}`);
  } finally {
    await rm(folder, { recursive: true, force: true });
  }
  await adbTool(emulator, ["shell", "am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE", "-d", `file://${remote}`], { timeout: 10_000 }).catch(() => {});
  const size = Number(String(await adbTool(emulator, ["shell", "stat", "-c", "%s", remote], { timeout: 10_000 })).trim());
  if (size !== bytes.length) throw new AdapterError("adapter_fault", `${remote} holds ${size} bytes on the device, not the ${bytes.length} pushed`);
  return size;
}

// Removes the files a session put into Downloads.
export async function removeDownloads(emulator, names, adbTool = adb) {
  for (const name of names) await adbTool(emulator, ["shell", "rm", "-f", `${DOWNLOADS}/${name}`], { timeout: 10_000 }).catch(() => {});
}

// The device's log of warnings and errors (crashes, ANRs, the UiAutomator2 server's failures), its
// last lines, written to `file`; when adb cannot read it, `file` says why instead.
export async function keepDeviceLog(emulator, file, adbTool = adb) {
  const log = await adbTool(emulator, ["logcat", "-d", "-t", "2000", "*:W"], { timeout: 15_000 }).catch((error) => `adb logcat failed: ${error.message}\n`);
  await writeFile(file, log);
}

// Spawns a process with its stdout and stderr appended to `logFile`, or discarded when there is
// none. The file is the child's: this process closes its own descriptor once the child has it.
export function spawnWithLog(command, args, options, logFile, spawnProcess = spawn) {
  const log = logFile ? openSync(logFile, "a") : "ignore";
  try {
    return spawnProcess(command, args, { ...options, stdio: ["ignore", log, log] });
  } finally {
    if (log !== "ignore") closeSync(log);
  }
}

// Starts the servers at once, so they are up by the first `start`. `get` gives them: the same
// servers each time, or, after a start that failed, a new start. `stop` stops what started.
export function startedEarly(start) {
  let pending = null;
  const get = () => {
    pending ??= start().catch((error) => {
      pending = null;
      throw error;
    });
    return pending;
  };
  get().catch(() => {});
  return {
    get,
    async stop() {
      const started = await pending?.catch(() => null);
      pending = null;
      started?.stop();
    },
  };
}
