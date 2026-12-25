// The adapter as Symphony runs it: its real executable (bin/adapter, which runs bin/adapter.mjs with the
// Chromium installed in the adapter's folder, PLAYWRIGHT_BROWSERS_PATH=0) on stdin and stdout, driving
// headless Chromium on a page served here. One session answers start, open, status, look and stop in a
// row, the process alive after each answer; it exits only once its input closes, and says so on its
// stderr. Its log (adapter.log) has one line per request, and never what a request asked to type.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdtemp, readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const executable = join(dirname(fileURLToPath(import.meta.url)), "..", "bin", "adapter");

const PAGES = {
  "/": `<!doctype html><html><head><title>One</title></head><body><input data-testid="name" aria-label="Name"></body></html>`,
  "/two": `<!doctype html><html><head><title>Two</title></head><body><p>Page two</p></body></html>`,
};

async function served(t) {
  const server = createServer((request, response) => {
    const page = PAGES[new URL(request.url, "http://localhost").pathname];
    if (page) response.writeHead(200, { "content-type": "text/html" }).end(page);
    else response.writeHead(404).end();
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  return `http://127.0.0.1:${server.address().port}`;
}

// The adapter's process, with its stdin held open: `ask` sends one request and answers its answer.
function started(t, evidence) {
  // bin/adapter runs `node` from PATH: this test's own node comes first.
  const PATH = [dirname(process.execPath), process.env.PATH].filter(Boolean).join(delimiter);
  const adapter = spawn(executable, [], { env: { ...process.env, PATH, UI_EVIDENCE_DIR: evidence }, stdio: ["pipe", "pipe", "pipe"] });
  let stderr = "";
  adapter.stderr.on("data", (chunk) => (stderr += chunk));
  const exited = new Promise((resolve) => adapter.on("exit", (code, signal) => resolve({ code, signal })));
  let alive = true;
  exited.then(() => (alive = false));
  t.after(() => alive && adapter.kill("SIGKILL"));
  const waiting = new Map();
  createInterface({ input: adapter.stdout }).on("line", (line) => {
    const frame = JSON.parse(line);
    waiting.get(frame.id)?.(frame);
    waiting.delete(frame.id);
  });
  let next = 1;
  const ask = (method, params = {}) => {
    const id = next++;
    const answered = new Promise((resolve, reject) => {
      waiting.set(id, resolve);
      exited.then(({ code, signal }) => reject(new Error(`the adapter exited (${code ?? signal}) before it answered ${method}: ${stderr}`)));
    });
    adapter.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    return answered;
  };
  return { adapter, ask, exited, alive: () => alive, stderr: () => stderr };
}

const pause = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

test("the adapter serves a whole session's requests in a row and exits only once its input closes", { timeout: 120_000 }, async (t) => {
  const base = await served(t);
  const evidence = await mkdtemp(join(tmpdir(), "web-playwright-process-"));
  const session = started(t, evidence);

  const steps = [
    ["hello", { protocol: 8 }],
    ["start", { target: { base_url: base, test_id_attribute: "data-testid" }, window: { width: 1000, height: 600 } }],
    ["open", { location: "/two" }],
    ["status", {}],
    ["open", { location: "/" }],
    ["type", { target: null, text: "a-typed-secret-value" }],
    ["look", { target: "window", preview: true }],
    ["stop", {}],
  ];
  const answers = {};
  for (const [method, params] of steps) {
    const answer = await session.ask(method, params);
    assert.equal(answer.error, undefined, `${method} answered ${JSON.stringify(answer.error)}`);
    answers[method] = answer.result;
    // Alive after each answer, past the moment a forked launcher's exec would have ended.
    await pause(method === "start" ? 2_500 : 100);
    assert.ok(session.alive(), `the adapter exited after ${method}: ${session.stderr()}`);
  }
  assert.equal(answers.status.state, "running");
  assert.equal(answers.stop.state, "stopped");
  assert.ok(existsSync(join(evidence, answers.look.picture)), "look wrote its picture");
  // The width and height a PNG's header names.
  const sizeOf = async (name) => {
    const png = await readFile(join(evidence, name));
    return [png.readUInt32BE(16), png.readUInt32BE(20)];
  };
  assert.deepEqual([await sizeOf(answers.look.picture), await sizeOf(answers.look.preview)], [[2000, 1200], [1000, 600]]);
  assert.equal((await readFile(join(evidence, answers.look.picture))).subarray(1, 4).toString(), "PNG");

  session.adapter.stdin.end();
  assert.deepEqual(await session.exited, { code: 0, signal: null });
  assert.match(session.stderr(), /input ended/);
  assert.match(session.stderr(), /exiting with status 0/);

  const log = await readFile(join(evidence, "adapter.log"), "utf8");
  for (const [index, [method]] of steps.entries()) {
    assert.match(log, new RegExp(`request ${method} id=${index + 1} ok \\d+ms`), `the log has ${method}'s line`);
  }
  assert.match(log, /browser launched/);
  assert.match(log, /browser exited/);
  assert.match(log, /input ended/);
  assert.match(log, /adapter exiting with status 0/);
  assert.doesNotMatch(log, /a-typed-secret-value/, "the log never holds typed text");
  assert.doesNotMatch(log, /127\.0\.0\.1/, "the log never holds a URL");
});
