import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtemp, readdir } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const adapter = join(dirname(fileURLToPath(import.meta.url)), "..", "bin", "adapter.mjs");

// A signal ends the adapter at once, whatever its servers' start is doing, and a second signal
// changes nothing: it exits 0 within the close's 3 s.
test("the adapter ends within its close's 3 s of a signal, a second signal changing nothing", { timeout: 30_000 }, async () => {
  const evidence = await mkdtemp(join(tmpdir(), "adapter-evidence-"));
  const child = spawn(process.execPath, [adapter], { env: { ...process.env, UI_EVIDENCE_DIR: evidence }, stdio: ["pipe", "ignore", "pipe"] });
  let stderr = "";
  child.stderr.on("data", (chunk) => (stderr += chunk));
  let ended = false;
  const exited = new Promise((resolve) => child.once("close", (...status) => resolve(status)));
  exited.then(() => (ended = true));
  await new Promise((resolve) => child.once("spawn", resolve));
  // Its logs folder made: it is past its start.
  const logs = join(evidence, "adapter-logs");
  while ((await readdir(logs).catch(() => [])).length === 0) {
    assert.ok(!ended, `the adapter ended before it started: ${stderr}`);
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  const began = Date.now();
  child.kill("SIGTERM");
  await new Promise((resolve) => setTimeout(resolve, 50));
  child.kill("SIGINT");
  const [code, signal] = await exited;
  assert.deepEqual([code, signal], [0, null], "exited on its own, not killed by the second signal");
  assert.ok(Date.now() - began < 5_000, `took ${Date.now() - began} ms`);
});
