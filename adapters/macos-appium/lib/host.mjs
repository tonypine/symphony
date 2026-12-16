// What the adapter starts on the Mac besides the app: WebDriverAgentMac (the XCTest runner that
// drives the app, prebuilt once at a pinned path and signed with the host's own certificate, so the
// Accessibility and Screen Recording grants pinned to its signature hold) and the Appium server
// with the Mac2 driver, which talks to it.
// Both bind the loopback, on ports free at start, and live in this process's group, so they end
// with the adapter. The grants they need are checked first: one missing is an environment_fault
// naming it, never a hang.
import { execFile, spawn } from "node:child_process";
import { closeSync, openSync, rmSync } from "node:fs";
import { appendFile, copyFile, mkdir, mkdtemp, readFile, readdir, rename, rm, symlink, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { AdapterError } from "./errors.mjs";

// Where the host's provisioning builds WebDriverAgentMac (`symphony-agent provision-desktop` on a host
// VM, scripts/qa-vm/provision.sh --appium-mac2 on the CI VM), from the Mac2 driver this folder pins
// (package.json): one build per driver version, never rebuilt.
export const WDA_ROOT = "/opt/symphony/wda-mac/5.3.0";
const STARTUP_TIMEOUT_MS = 90_000;
const POLL_MS = 500;
// What a person does about a host that lacks what the adapter needs: a host VM gets it all from its
// provisioning, the CI VM from the script.
export const PROVISIONING_HINT =
  "a host VM gets it from its provisioning (symphony-agent provision-desktop): recreate the host VM; " +
  "on the CI VM, run scripts/qa-vm/provision.sh --appium-mac2";
// The grants the host's provisioning recorded (symphony-agent provision-desktop, or
// scripts/qa-vm/provision.sh on the CI VM): each true, false, or {"unknown": <why>} when the script
// could not read the system TCC database.
export const GRANTS_FILE = "/var/db/symphony-desktop-grants.json";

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

export function run(file, args, { timeout = 30_000, env = process.env } = {}) {
  return new Promise((resolve, reject) => {
    execFile(file, args, { timeout, env, maxBuffer: 16 << 20 }, (error, stdout, stderr) => {
      if (error) reject(Object.assign(error, { stdout, stderr }));
      else resolve(String(stdout));
    });
  });
}

// Automation Mode lets an XCTest runner drive the desktop; without it, or with it asking for a
// password, WebDriverAgentMac waits on a prompt no one answers.
export async function checkAutomationMode(runTool = run) {
  let answer;
  try {
    answer = await runTool("/usr/bin/automationmodetool", []);
  } catch (error) {
    answer = `${error?.stdout ?? ""}${error?.stderr ?? ""}`;
  }
  if (/automation mode is enabled/i.test(answer) || /does not require user authentication/i.test(answer)) return;
  throw new AdapterError(
    "environment_fault",
    `Automation Mode needs a password on this Mac (automationmodetool: ${answer.trim() || "no answer"}); ` +
      `run automationmodetool enable-automationmode-without-authentication, or ${PROVISIONING_HINT}`,
    "automation-mode-grant",
  );
}

// The grants the host recorded; none when it recorded none (no file). A file that is there but does
// not read or parse is an environment_fault naming the file and why, never taken for "no grant".
export async function grants(file = GRANTS_FILE) {
  let text;
  try {
    text = await readFile(file, "utf8");
  } catch (error) {
    if (error?.code === "ENOENT") return {};
    throw new AdapterError("environment_fault", `the host's grants file ${file} could not be read: ${error?.message ?? error}; ${PROVISIONING_HINT}`);
  }
  try {
    return JSON.parse(text);
  } catch (error) {
    throw new AdapterError("environment_fault", `the host's grants file ${file} is not JSON: ${error?.message ?? error}; ${PROVISIONING_HINT}`);
  }
}

// Without Screen Recording, WebDriverAgentMac's screenshots come back with no error but show only
// the desktop: the app's windows are not drawn. Nothing in the picture says so, so the grant is
// read from what the host's provisioning recorded, and a session never starts without it.
export function checkScreenCapture(recorded) {
  const state = recorded?.["screen-capture"];
  if (state === true) return;
  const why =
    state?.unknown !== undefined
      ? `its provisioning could not read the grant (${state.unknown}); give it by hand in System Settings, then run scripts/qa-vm/provision.sh --record-grant screen-capture`
      : PROVISIONING_HINT;
  throw new AdapterError(
    "environment_fault",
    `WebDriverAgentMac has no Screen Recording grant on this Mac, so its pictures would show only the desktop: ${why}`,
    "screen-capture-grant",
  );
}

// The prebuilt runner's test run file, or an environment_fault when the host has none.
export async function xctestrun(root = WDA_ROOT) {
  const products = join(root, "Build", "Products");
  const files = await readdir(products).catch(() => []);
  const found = files.find((file) => file.endsWith(".xctestrun"));
  if (!found) throw new AdapterError("environment_fault", `WebDriverAgentMac is not built at ${root}: ${PROVISIONING_HINT}`, "webdriveragent-mac");
  return join(products, found);
}

// The prebuilt test run with the runner's environment set to listen on host:port, written to
// folder. The prebuilt file holds USE_PORT and USE_HOST empty (they were expanded from the build's
// environment), and xcodebuild hands the runner only the file's environment, not its own: without
// this, WebDriverAgentMac listens on its default port 10100, never on the port the adapter waits on.
// __TESTROOT__ (the file's own folder) becomes the prebuilt products' folder, so the copy runs from
// anywhere.
export async function testRunOnPort({ testRun, host, port, folder, runTool = run }) {
  const products = dirname(testRun);
  const plan = JSON.parse(await runTool("/usr/bin/plutil", ["-convert", "json", "-o", "-", testRun]));
  const rooted = (value) =>
    typeof value === "string"
      ? value.replaceAll("__TESTROOT__", products)
      : Array.isArray(value)
        ? value.map(rooted)
        : value && typeof value === "object"
          ? Object.fromEntries(Object.entries(value).map(([key, each]) => [key, rooted(each)]))
          : value;
  const planned = rooted(plan);
  for (const [name, target] of Object.entries(planned)) {
    if (name === "__xctestrun_metadata__" || !target || typeof target !== "object") continue;
    target.EnvironmentVariables = { ...target.EnvironmentVariables, USE_PORT: String(port), USE_HOST: host };
  }
  const json = join(folder, `${basename(testRun)}.json`);
  const copy = join(folder, basename(testRun));
  await writeFile(json, JSON.stringify(planned));
  await runTool("/usr/bin/plutil", ["-convert", "xml1", "-o", copy, json]);
  return copy;
}

// A log of where `start` got to, one timestamped line per stage, in folder/stage.log; the
// conformance suite prints its last lines when a start times out.
export function stageLog(folder) {
  const file = join(folder, "stage.log");
  return (line) => appendFile(file, `${new Date().toISOString()} ${line}\n`).catch(() => {});
}

async function answers(url) {
  try {
    const response = await fetch(url, { signal: AbortSignal.timeout(2_000) });
    return response.ok;
  } catch {
    return false;
  }
}

async function waitFor(url, child, what, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (child.exitCode !== null) throw new AdapterError("environment_fault", `${what} ended as it started (status ${child.exitCode})`);
    if (await answers(url)) return;
    await new Promise((resolve) => setTimeout(resolve, POLL_MS));
  }
  throw new AdapterError("environment_fault", `${what} did not answer within ${timeoutMs / 1000} s`);
}

// A child the adapter owns: its output goes to the file log (appended), never to the protocol's
// stream.
function child(file, args, env, log) {
  const output = openSync(log, "a");
  try {
    return spawn(file, args, { env, stdio: ["ignore", output, output] });
  } finally {
    closeSync(output);
  }
}

// Starts WebDriverAgentMac and the Appium server, and answers where Appium listens, where
// WebDriverAgentMac listens, and how to stop both. Their output, the test run they were given and
// xcodebuild's result bundle are kept in logs.
// The Appium server's command line: on loopback, its log filtered by the adapter's
// appium-log-filters.json (`--log-filters`, which Appium applies itself), as android-appium's is.
// The rules write **SECURE** in place of what a request's body types: the text sent to an element
// (`elementSendKeys`'s `text` and `value`), the keys pressed (`performActions`' keyDown and keyUp
// values) and the keys `macos: keys` presses (each one's `key`); each stops at the end of the line
// too, since Appium shortens a long body.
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
    "--log-no-colors",
    "--log-filters",
    join(folder, "appium-log-filters.json"),
  ];
}

// A writable Appium home for one session, in the temporary folder of the user the adapter runs as:
// its package.json and a link to each of the adapter folder's packages. Appium needs its home
// writable (it keeps its extension manifest there, with each driver's absolute path), and the
// adapter folder is the host's cache, root's and read-only, at a path the artifact's build never
// knew; so Appium writes the manifest here, naming the drivers by these links.
// onMade is called with the session's folder as soon as it exists, before anything else can fail, so
// the caller removes it whatever happens next.
export async function prepareAppiumHome(folder, { parent = tmpdir(), onMade = () => {} } = {}) {
  const made = await mkdtemp(join(parent, "symphony-appium-"));
  onMade(made);
  const home = join(made, "home");
  const packages = join(home, "node_modules");
  await mkdir(packages, { recursive: true });
  await copyFile(join(folder, "package.json"), join(home, "package.json"));
  for (const entry of await readdir(join(folder, "node_modules"))) {
    if (entry !== ".cache") await symlink(join(folder, "node_modules", entry), join(packages, entry));
  }
  return home;
}

// The sessions' servers being started or running, each by its killNow (startServers).
const starting = new Set();

// Kills what every session's servers started and removes what they made, at once, without waiting
// for a start in progress: for a signal that ends the adapter (bin/adapter.mjs). A kill or removal
// that fails is said in stage, and left to leftovers.mjs, whose record names it.
export function killServersNow(stage = () => {}) {
  for (const killNow of starting) {
    try {
      killNow();
    } catch (error) {
      stage(`servers: could not end at once what a session started: ${error?.message ?? error}`);
    }
  }
}

// The file in a session's logs that says what it started and made: {wdaRoot, wdaPort, xctestrun,
// xcodebuild, wdaRunner, appiumPort, appium, appiumHome}, pids and paths, null until started or made.
export const SERVERS_RECORD = "servers.json";

// runTool, waitForAnswer and spawnChild are the tools it runs, waits and starts with; tests give
// their own.
export async function startServers({
  folder,
  logs,
  stage = () => {},
  wdaRoot = WDA_ROOT,
  timeoutMs = STARTUP_TIMEOUT_MS,
  runTool = run,
  waitForAnswer = waitFor,
  spawnChild = child,
}) {
  stage("servers: checking Automation Mode");
  await checkAutomationMode(runTool);
  const testRun = await xctestrun(wdaRoot);
  const wdaPort = await freePort();
  const startedAt = Date.now();
  const planned = await testRunOnPort({ testRun, host: "127.0.0.1", port: wdaPort, folder: logs, runTool });
  // The session's own runner: known by its pid once WebDriverAgentMac answers (findOwnRunner), else
  // by the port in its environment (endOwnRunner).
  const runner = { port: wdaPort, own: null };
  const results = join(logs, `wda-${startedAt}.xcresult`);
  stage(`servers: starting WebDriverAgentMac on 127.0.0.1:${wdaPort} (${planned})`);
  const wda = spawnChild(
    "/usr/bin/xcodebuild",
    ["test-without-building", "-xctestrun", planned, "-destination", "platform=macOS", "-resultBundlePath", results],
    process.env,
    join(logs, "xcodebuild.log"),
  );
  const children = [wda];
  // What the session started and made, kept in the session's logs (SERVERS_RECORD) as it goes, so
  // what an adapter killed before its stop left can be found and ended (leftovers.mjs).
  const record = { wdaRoot, wdaPort, xctestrun: planned, xcodebuild: wda.pid ?? null, wdaRunner: null, appiumPort: null, appium: null, appiumHome: null };
  // A signal ends the adapter at once (killServersNow): what started is killed, what was made
  // removed, whether the start is over or not. It is registered as soon as xcodebuild runs, before
  // anything else is awaited.
  const killNow = () => {
    children.forEach((each) => each.exitCode === null && each.kill("SIGKILL"));
    if (runner.own) kill(runner.own);
    if (record.appiumHome) rmSync(record.appiumHome, { recursive: true, force: true });
  };
  starting.add(killNow);
  // Each keep writes the whole record to a file of its own, then renames it over the record, one
  // after another: a reader never sees half a record.
  let kept = Promise.resolve();
  const keep = () => {
    const file = join(logs, SERVERS_RECORD);
    const snapshot = JSON.stringify(record);
    kept = kept
      .then(() => writeFile(`${file}.partial`, snapshot))
      .then(() => rename(`${file}.partial`, file))
      .catch((error) => stage(`servers: could not keep what the session started: ${error?.message ?? error}`));
    return kept;
  };
  await keep();
  // What the session made besides its servers (its Appium home), removed when they stop.
  const removals = [];
  // The test runner app XCTest launched for WebDriverAgentMac is no child of xcodebuild's (launchd
  // starts it), so it is ended by its pid (endOwnRunner): nothing of the session outlives it, and
  // nothing else of the desktop user (another session's runner among them) is touched.
  const stop = async () => {
    starting.delete(killNow);
    children.forEach((each) => each.exitCode === null && each.kill("SIGKILL"));
    await endOwnRunner({ ...runner, wdaRoot, stage, runTool });
    for (const remove of removals.splice(0)) {
      await remove().catch((error) => stage(`servers: could not remove the session's Appium home: ${error?.message ?? error}`));
    }
  };
  try {
    await waitForAnswer(`http://127.0.0.1:${wdaPort}/status`, wda, "WebDriverAgentMac", timeoutMs);
    stage(`servers: WebDriverAgentMac answered after ${Date.now() - startedAt} ms`);
    runner.own = await findOwnRunner({ port: wdaPort, wdaRoot, stage, runTool });
    record.wdaRunner = runner.own;
    await keep();
    const appiumPort = await freePort();
    record.appiumPort = appiumPort;
    const appiumHome = await prepareAppiumHome(folder, {
      onMade: (made) => {
        removals.push(() => rm(made, { recursive: true, force: true }));
        record.appiumHome = made;
        keep();
      },
    });
    const appium = spawnChild(
      process.execPath,
      appiumArguments({ folder, appiumPort }),
      { ...process.env, APPIUM_HOME: appiumHome },
      join(logs, "appium.log"),
    );
    children.push(appium);
    record.appium = appium.pid ?? null;
    await keep();
    await waitForAnswer(`http://127.0.0.1:${appiumPort}/status`, appium, "The Appium server", timeoutMs);
    stage(`servers: the Appium server answered on 127.0.0.1:${appiumPort} after ${Date.now() - startedAt} ms`);
    return { appiumPort, wdaUrl: `http://127.0.0.1:${wdaPort}`, stop };
  } catch (error) {
    stage(`servers: failed: ${error?.detail ?? error?.message ?? error}`);
    await stop();
    throw error;
  }
}

// Every running copy of the app with bundleId, {pid, path}, as Launch Services lists them
// (`lsappinfo list`; `lsappinfo info <bundle id>` answers for another app on some releases): one
// copy per registered build can run at once, and the driver ends them all.
// A listing that fails reads as no copy running, and is said in stage (the driver says each distinct
// failure once a session).
export async function appInstances(bundleId, { runTool = run, stage = () => {} } = {}) {
  const apps = await runningApps(runTool).catch((error) => {
    stage(`Launch Services did not list the running apps (lsappinfo: ${error?.message ?? error}); the app is taken for not running`);
    return [];
  });
  return apps.filter((app) => app.bundleId === bundleId).map(({ pid, path }) => ({ pid, path }));
}

// Every app Launch Services lists running: {pid, path, bundleId}.
async function runningApps(runTool) {
  const answer = await runTool("/usr/bin/lsappinfo", ["list"]);
  return answer
    .split(/^\s*\d+\) /m)
    .map((block) => ({
      pid: /\bpid = (\d+)/.exec(block)?.[1],
      path: /bundle path="([^"]*)"/.exec(block)?.[1] ?? null,
      bundleId: /bundleID="([^"]*)"/.exec(block)?.[1] ?? null,
    }))
    .filter((app) => app.pid)
    .map((app) => ({ ...app, pid: Number(app.pid) }));
}

// The pids of the running apps whose bundle is under folder. A listing that fails rejects.
export async function appPidsUnder(folder, runTool = run) {
  return (await runningApps(runTool)).filter((app) => app.path?.startsWith(`${folder}/`)).map((app) => app.pid);
}

// The pid of the process listening on the loopback port, the adapter's user's own (lsof lists no
// other user's sockets to it). It rejects when lsof fails or names no one.
export async function listeningPid(port, runTool = run) {
  const answer = await runTool("/usr/sbin/lsof", ["-nP", "-t", `-iTCP:${port}`, "-sTCP:LISTEN"]);
  const pid = Number(answer.split("\n")[0]);
  if (!Number.isInteger(pid) || pid <= 0) throw new Error(`lsof named no process listening on ${port}: ${JSON.stringify(answer)}`);
  return pid;
}

// The session's runner, the process listening on its port (listeningPid), taken for it only when it
// is a runner under wdaRoot; otherwise, or when it cannot be found, none, said in stage.
export async function findOwnRunner({ port, wdaRoot, stage = () => {}, runTool = run }) {
  try {
    const pid = await listeningPid(port, runTool);
    if ((await appPidsUnder(wdaRoot, runTool)).includes(pid)) return pid;
    stage(`servers: the process listening on ${port} (pid ${pid}) is no WebDriverAgentMac runner under ${wdaRoot}, so it is not taken for the session's`);
  } catch (error) {
    stage(`servers: could not find WebDriverAgentMac's runner listening on ${port}: ${error?.message ?? error}`);
  }
  return null;
}

// Ends the session's own WebDriverAgentMac runner, and nothing it cannot prove is its own: the pid
// that listened on the session's port (own), when it is still a runner under wdaRoot (a pid since
// reused is not), or, with no such pid, each runner under wdaRoot whose environment says
// USE_PORT=<port>, the port the session's test run gave it (testRunOnPort): a sibling session's,
// started at the same time, has its own port. A runner whose environment does not read, or a
// listing that fails, ends nothing, said in stage. It answers the pids ended.
export async function endOwnRunner({ own, port, wdaRoot, stage = () => {}, runTool = run, end = kill }) {
  let runners;
  try {
    runners = await appPidsUnder(wdaRoot, runTool);
  } catch (error) {
    stage(`servers: could not list WebDriverAgentMac's runners, so none is ended: ${error?.message ?? error}`);
    return [];
  }
  if (own) {
    if (runners.includes(own)) {
      end(own);
      return [own];
    }
    stage(`servers: WebDriverAgentMac's runner, pid ${own}, is no longer a runner under ${wdaRoot}, so it is not ended`);
    return [];
  }
  const ended = [];
  for (const pid of runners) {
    try {
      const environment = await runTool("/bin/ps", ["-E", "-ww", "-o", "command=", "-p", String(pid)]);
      if (new RegExp(`(^|\\s)USE_PORT=${port}(\\s|$)`).test(environment)) {
        end(pid);
        ended.push(pid);
      }
    } catch (error) {
      stage(`servers: could not read runner ${pid}'s environment, so it is not ended: ${error?.message ?? error}`);
    }
  }
  return ended;
}

export async function appPids(bundleId, options = {}) {
  return (await appInstances(bundleId, options)).map((instance) => instance.pid);
}

// The pid of the app with bundleId, the copy launched last; null when it does not run. A listing
// that fails is an environment_fault: the app's pid is not known, which is not the app gone.
export async function appPid(bundleId, { runTool = run } = {}) {
  const apps = await runningApps(runTool).catch((error) => {
    throw new AdapterError("environment_fault", `Launch Services did not list the running apps, so ${bundleId}'s pid is not known (lsappinfo: ${error?.message ?? error})`);
  });
  return apps.filter((app) => app.bundleId === bundleId).at(-1)?.pid ?? null;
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

// The name of pid's program, as its crash reports are named.
export async function processName(pid, runTool = run) {
  const answer = await runTool("/bin/ps", ["-o", "comm=", "-p", String(pid)]).catch(() => "");
  const path = answer.trim();
  return path ? path.split("/").pop() : null;
}

// The path of pid's executable; null when it does not run.
export async function executablePath(pid, runTool = run) {
  const answer = await runTool("/bin/ps", ["-o", "comm=", "-p", String(pid)]).catch(() => "");
  return answer.trim() || null;
}

// The main screen's width in points: a screenshot's pixels over it is the screen's scale.
export async function screenWidthPoints(runTool = run) {
  const answer = await runTool("/usr/bin/osascript", ["-l", "JavaScript", "-e", "ObjC.import('AppKit'); $.NSScreen.mainScreen.frame.size.width"]).catch((error) => {
    throw new AdapterError("environment_fault", `the screen's width could not be read (osascript, NSScreen.mainScreen): ${String(error?.message ?? error).trim()}`);
  });
  const width = Number(answer.trim());
  if (!(width > 0)) throw new AdapterError("environment_fault", `the screen's width could not be read: osascript answered ${JSON.stringify(answer.trim())} for NSScreen.mainScreen's width`);
  return width;
}

export function kill(pid) {
  try {
    process.kill(pid, "SIGKILL");
  } catch {
    // Already gone.
  }
}

// Starts the servers at once, so they are up by the first `start` (the suite and QA give a call
// 30 s, about what WebDriverAgentMac takes to start). `get` gives them: the same servers each time,
// or, after a start that failed, a new start. `stop` stops what started, if anything did.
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
      await started?.stop();
    },
  };
}
