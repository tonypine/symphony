// The real adapter, Chromium included, on the web fixture app (test/ui_adapters/fixtures/web/) with a
// page that never yields again: status says not_responding, stop still stops, and the end of input
// ends the process with its browser, whether or not stop came first.
import assert from "node:assert/strict";
import { spawn, execFileSync } from "node:child_process";
import { mkdtemp } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const adapterFolder = join(here, "..");
const fixtureServer = join(here, "../../../test/ui_adapters/fixtures/web/server.mjs");

async function freePort() {
  const server = createServer();
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  return port;
}

async function fixtureApp(t) {
  const port = await freePort();
  const server = spawn(process.execPath, [fixtureServer, String(port)], { stdio: ["ignore", "pipe", "inherit"] });
  t.after(() => server.kill());
  await new Promise((resolve) => server.stdout.once("data", resolve));
  return `http://127.0.0.1:${port}`;
}

async function adapter(t) {
  const evidence = await mkdtemp(join(tmpdir(), "web-playwright-stuck-"));
  const child = spawn(join(adapterFolder, "bin/adapter"), [], {
    cwd: adapterFolder,
    env: { PATH: process.env.PATH, HOME: process.env.HOME, UI_EVIDENCE_DIR: evidence },
    stdio: ["pipe", "pipe", "inherit"],
  });
  t.after(() => child.kill("SIGKILL"));
  const answers = new Map();
  const waiting = new Map();
  createInterface({ input: child.stdout }).on("line", (line) => {
    const frame = JSON.parse(line);
    if (waiting.has(frame.id)) waiting.get(frame.id)(frame);
    else answers.set(frame.id, frame);
  });
  let id = 0;
  const call = (method, params = {}) => {
    id += 1;
    const asked = id;
    child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: asked, method, params }) + "\n");
    return new Promise((resolve) => {
      if (answers.has(asked)) resolve(answers.get(asked));
      else waiting.set(asked, resolve);
    });
  };
  const exited = new Promise((resolve) => child.once("exit", (code) => resolve(code)));
  return { child, call, exited };
}

// The processes the adapter started (its browser), by parent.
function descendants(pid) {
  let children;
  try {
    children = execFileSync("pgrep", ["-P", String(pid)], { encoding: "utf8" }).split("\n").filter(Boolean).map(Number);
  } catch {
    return [];
  }
  return children.flatMap((child) => [child, ...descendants(child)]);
}

function alive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

const within = (milliseconds, promise, what) =>
  Promise.race([promise, new Promise((_resolve, reject) => setTimeout(() => reject(new Error(`${what} took over ${milliseconds} ms`)), milliseconds))]);

async function stuckPage(t) {
  const baseUrl = await fixtureApp(t);
  const session = await adapter(t);
  const started = await session.call("start", { target: { base_url: baseUrl, test_id_attribute: "data-cy" } });
  assert.deepEqual(started.result, { state: "running", appearance: "light" });
  const { result } = await session.call("find", { test_id: "forever" });
  await session.call("click", { target: { handle: result.elements[0].handle } });
  const browser = descendants(session.child.pid);
  assert.ok(browser.length > 0, "the adapter started no browser");
  // A call the stuck page never answers.
  session.call("look");
  return { ...session, browser };
}

test("a page that never yields reads not_responding, and stop still stops it", { timeout: 60_000 }, async (t) => {
  const session = await stuckPage(t);

  const status = await within(5_000, session.call("status"), "status");
  assert.equal(status.result.state, "not_responding");
  const stopped = await within(10_000, session.call("stop"), "stop");
  assert.deepEqual(stopped.result, { state: "stopped" });

  session.child.stdin.end();
  assert.equal(await within(10_000, session.exited, "the adapter's exit"), 0);
  assert.deepEqual(session.browser.filter(alive), [], "the browser outlived the adapter");
});

test("the end of input ends a stuck session, its browser with it", { timeout: 60_000 }, async (t) => {
  const session = await stuckPage(t);

  session.child.stdin.end();
  assert.equal(await within(10_000, session.exited, "the adapter's exit"), 0);
  assert.deepEqual(session.browser.filter(alive), [], "the browser outlived the adapter");
});
