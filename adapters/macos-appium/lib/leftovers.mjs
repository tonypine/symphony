// What adapter sessions left running or on disk: each session's logs keep what it started and made
// (host.mjs SERVERS_RECORD); a session whose adapter was killed before its stop (a cancelled CI
// job, an agent restart) leaves them. Only what a record names, and still is what it named, is a
// leftover: xcodebuild by its pid and its own test run's path, the Appium server by its pid and
// port, WebDriverAgentMac's runner by its environment's USE_PORT, the Appium home by its path. Every
// other process of the user (another job's, a person's) is never one.
import { readFile, readdir, rm, stat } from "node:fs/promises";
import { basename, dirname, join } from "node:path";
import { SERVERS_RECORD, run } from "./host.mjs";

// The records under roots: every SERVERS_RECORD in an adapter-logs folder below them.
export async function sessionRecords(roots) {
  const records = [];
  for (const root of roots) {
    const entries = await readdir(root, { recursive: true }).catch((error) => {
      if (error.code === "ENOENT") return [];
      throw error;
    });
    for (const entry of entries) {
      if (basename(entry) !== SERVERS_RECORD || basename(dirname(dirname(entry))) !== "adapter-logs") continue;
      const path = join(root, entry);
      records.push({ path, ...JSON.parse(await readFile(path, "utf8")) });
    }
  }
  return records;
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
// "folder", path, what}].
export async function findLeftovers(records, { runTool = run } = {}) {
  if (records.length === 0) return [];
  const running = await processes(runTool);
  const found = [];
  for (const record of records) {
    const own = (pid, matches, what) => {
      const entry = running.find((each) => each.pid === pid);
      if (pid && entry && matches(entry.command)) found.push({ kind: "process", pid, what, command: entry.command });
    };
    own(record.xcodebuild, (command) => command.includes("xcodebuild") && command.includes(record.xctestrun), "xcodebuild");
    own(record.appium, (command) => command.includes("appium") && command.includes(`--port ${record.appiumPort} `), "the Appium server");
    const port = new RegExp(`(^|\\s)USE_PORT=${record.wdaPort}(\\s|$)`);
    for (const entry of running) {
      if (entry.command.includes(`${record.wdaRoot}/`) && entry.command.includes("WebDriverAgentRunner") && port.test(entry.command)) {
        found.push({ kind: "process", pid: entry.pid, what: "WebDriverAgentMac's runner", command: entry.command });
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
