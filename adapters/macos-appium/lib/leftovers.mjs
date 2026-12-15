// What adapter sessions left running or on disk: each session's logs keep what it started and made
// (host.mjs SERVERS_RECORD); a session whose adapter was killed before its stop (a cancelled CI
// job, an agent restart) leaves them. Only what a record names, and still is what it named, is a
// leftover: xcodebuild by its pid and its own test run's path, the Appium server by its pid and
// port, WebDriverAgentMac's runner by its pid, folder and environment's USE_PORT, the Appium home by
// its path. Every other process of the user (another job's, a person's) is never one.
import { readFile, readdir, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { SERVERS_RECORD, run } from "./host.mjs";

// Where WebDriverAgentMac is built, one folder per version (host.mjs WDA_ROOT).
const WDA_ROOTS = "/opt/symphony/wda-mac/";

// The temporary folders an adapter makes its Appium home in: the user's (/var/folders/<a>/<b>/T),
// /tmp, and the TMPDIR and RUNNER_TEMP this command runs with (a CI job sets the adapter's TMPDIR
// to its RUNNER_TEMP).
function isTemporaryFolder(folder) {
  const given = [tmpdir(), process.env.TMPDIR, process.env.RUNNER_TEMP].filter(Boolean).map((each) => resolve(each));
  return ["/tmp", "/private/tmp", ...given].includes(folder) || /^\/(private\/)?var\/folders\/[^/]+\/[^/]+\/T$/.test(folder);
}

const isPid = (value) => value === null || (Number.isInteger(value) && value > 1);
const isPort = (value) => value === null || (Number.isInteger(value) && value > 0 && value < 65536);

// Why record, read from path, is not one to act on; null when it is. Its paths must be its own:
// its test run in its own folder, WebDriverAgentMac's folder under WDA_ROOTS, its Appium home a
// symphony-appium-* folder in a temporary folder; its pids and ports numbers. Every path is
// absolute and already resolved (no "..", ".", doubled or trailing slash): what is checked is what
// is acted on.
export function invalidRecord(record, path) {
  const paths = [record?.xctestrun, record?.wdaRoot, record?.appiumHome].filter((each) => each !== null && each !== undefined);
  if (paths.some((each) => typeof each !== "string" || resolve(each) !== each)) return "a path is not absolute and resolved";
  if (typeof record.xctestrun !== "string" || dirname(record.xctestrun) !== dirname(resolve(path))) return "its test run is not in its own folder";
  if (typeof record.wdaRoot !== "string" || !record.wdaRoot.startsWith(WDA_ROOTS)) return `its WebDriverAgentMac folder is not under ${WDA_ROOTS}`;
  if (record.appiumHome !== null && (typeof record.appiumHome !== "string" || !basename(record.appiumHome).startsWith("symphony-appium-") || !isTemporaryFolder(dirname(record.appiumHome)))) {
    return "its Appium home is not a symphony-appium-* folder in a temporary folder";
  }
  if (![record.xcodebuild, record.wdaRunner ?? null, record.appium].every(isPid)) return "a pid is not a process number";
  if (![record.wdaPort, record.appiumPort].every(isPort) || record.wdaPort === null) return "a port is not a port number";
  return null;
}

// The records under roots, every SERVERS_RECORD in an adapter-logs folder below them: {records,
// skipped}, skipped each record that does not read or is not one to act on, {path, why}.
export async function sessionRecords(roots) {
  const records = [];
  const skipped = [];
  for (const root of roots) {
    const entries = await readdir(root, { recursive: true }).catch((error) => {
      if (error.code === "ENOENT") return [];
      throw error;
    });
    for (const entry of entries) {
      if (basename(entry) !== SERVERS_RECORD || basename(dirname(dirname(entry))) !== "adapter-logs") continue;
      const path = join(root, entry);
      let record;
      try {
        record = JSON.parse(await readFile(path, "utf8"));
      } catch (error) {
        skipped.push({ path, why: `it does not read: ${error?.message ?? error}` });
        continue;
      }
      const why = invalidRecord(record, path);
      if (why) skipped.push({ path, why });
      else records.push({ path, ...record });
    }
  }
  return { records, skipped };
}

// Every process, {pid, command}: its command line and, as ps -E says it, its environment.
async function processes(runTool) {
  const answer = await runTool("/bin/ps", ["-A", "-E", "-ww", "-o", "pid=,command="]);
  return answer
    .split("\n")
    .map((line) => /^\s*(\d+)\s+(.*)$/.exec(line))
    .filter(Boolean)
    .map(([, pid, command]) => ({ pid: Number(pid), command }));
}

// What the records name that is still there: [{kind: "process", pid, what, command} | {kind:
// "folder", path, what}]. The runner is the recorded pid, when it is still a runner in the record's
// WebDriverAgentMac folder with the record's port; with no pid recorded (the adapter was killed
// before it knew it), a runner there with the port, but only while the record's xcodebuild, whose
// runner it would be, still runs.
export async function findLeftovers(records, { runTool = run } = {}) {
  if (records.length === 0) return [];
  const running = await processes(runTool);
  const found = [];
  for (const record of records) {
    const own = (pid, matches, what) => {
      const entry = running.find((each) => each.pid === pid);
      if (pid && entry && matches(entry.command)) {
        found.push({ kind: "process", pid, what, command: entry.command });
        return true;
      }
      return false;
    };
    const xcodebuild = own(record.xcodebuild, (command) => command.includes("xcodebuild") && command.includes(record.xctestrun), "xcodebuild");
    own(record.appium, (command) => command.includes("appium") && command.includes(`--port ${record.appiumPort} `), "the Appium server");
    const port = new RegExp(`(^|\\s)USE_PORT=${record.wdaPort}(\\s|$)`);
    const isRunner = (command) => command.includes(`${record.wdaRoot}/`) && command.includes("WebDriverAgentRunner") && port.test(command);
    if (record.wdaRunner) {
      own(record.wdaRunner, isRunner, "WebDriverAgentMac's runner");
    } else if (xcodebuild) {
      for (const entry of running) {
        if (isRunner(entry.command)) found.push({ kind: "process", pid: entry.pid, what: "WebDriverAgentMac's runner", command: entry.command });
      }
    }
    if (record.appiumHome && (await stat(record.appiumHome).catch(() => null))) found.push({ kind: "folder", path: record.appiumHome, what: "the Appium home" });
  }
  return found;
}

// How a leftover reads in a log line.
export function describe(leftover) {
  return leftover.kind === "process"
    ? `process ${leftover.pid} (${leftover.what}): ${leftover.command.slice(0, 300)}`
    : `folder ${leftover.path} (${leftover.what})`;
}

// Ends a leftover process (KILL) or removes a leftover folder.
export async function removeLeftover(leftover, { end = (pid) => process.kill(pid, "SIGKILL") } = {}) {
  if (leftover.kind === "process") {
    try {
      end(leftover.pid);
    } catch (error) {
      if (error.code !== "ESRCH") throw error;
    }
  } else {
    await rm(leftover.path, { recursive: true, force: true });
  }
}
