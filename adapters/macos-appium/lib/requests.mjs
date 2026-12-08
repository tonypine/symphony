// The app's network requests to its API, for `requests`: what a QA-mode app logs under its QA root
// (SYMPHONY_BAR_QA_ROOT), as SymphonyBarCore's APIFixtures writes it: the moves (POST, PUT, DELETE)
// to api-requests.jsonl as {at, method, path, body}, the reads to api-reads.jsonl as {at, method,
// path, query, status}. A session answers every request logged since its app started (the logs'
// sizes at start are where it reads from), oldest first, as a browser's session does.
import { readFile, stat } from "node:fs/promises";
import { join } from "node:path";

export const REQUEST_LOGS = ["api-requests.jsonl", "api-reads.jsonl"];

// Where each log ends now: the session reads only what comes after.
export async function logEnds(root) {
  const ends = {};
  for (const log of REQUEST_LOGS) ends[log] = (await stat(join(root, log)).catch(() => null))?.size ?? 0;
  return ends;
}

// One logged line as the protocol's request; null for a line that is not one.
export function requestOf(line) {
  let logged;
  try {
    logged = JSON.parse(line);
  } catch {
    return null;
  }
  if (typeof logged?.method !== "string" || typeof logged?.path !== "string") return null;
  const request = {
    method: logged.method,
    url: logged.query ? `${logged.path}?${logged.query}` : logged.path,
    status: Number.isInteger(logged.status) ? logged.status : null,
    duration_ms: null,
    at: typeof logged.at === "string" ? logged.at : null,
  };
  if ("body" in logged) request.body = logged.body;
  return request;
}

// Every request the logs under root hold after ends, oldest first.
export async function requestsSince(root, ends) {
  const requests = [];
  for (const log of REQUEST_LOGS) {
    const bytes = await readFile(join(root, log)).catch(() => Buffer.alloc(0));
    const lines = bytes.subarray(Math.min(ends[log] ?? 0, bytes.length)).toString("utf8").split("\n");
    for (const line of lines) {
      const request = line.trim() === "" ? null : requestOf(line);
      if (request) requests.push(request);
    }
  }
  return requests.sort((first, second) => (first.at ?? "").localeCompare(second.at ?? ""));
}
