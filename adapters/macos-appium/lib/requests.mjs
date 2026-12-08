// The app's network requests to its API, for `requests`: what a QA-mode app logs under its QA root
// (SYMPHONY_BAR_QA_ROOT), as SymphonyBarCore's APIFixtures writes it: the moves (POST, PUT, DELETE)
// to api-requests.jsonl as {at, method, path, body}, the reads to api-reads.jsonl as {at, method,
// path, query, status}.
//
// As the old QA driver's qa_api_requests did, a call answers only what no earlier call returned:
// each root keeps where its logs were read up to and the requests read but not yet returned. A
// method (any case) and a path (the logged path, without its query) narrow the answer, and the
// requests they leave out are kept for a later call; at most the last 500 that match are returned,
// `dropped` counting the older ones left out, which are gone.
import { readFile, stat } from "node:fs/promises";
import { join } from "node:path";

export const REQUEST_LOGS = ["api-requests.jsonl", "api-reads.jsonl"];
export const MAX_REQUESTS = 500;

// One root's reading: where its logs end now, so only what the app logs later is read.
export async function rootReading(root) {
  const ends = {};
  for (const log of REQUEST_LOGS) ends[log] = (await stat(join(root, log)).catch(() => null))?.size ?? 0;
  return { root, ends, held: [] };
}

// One logged line as {path, request}: the protocol's request and the logged path; null for a line
// that is not one.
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
  return { path: logged.path, request };
}

// Reads what the logs gained since the last read into the reading's held requests, in time order.
async function readNew(reading) {
  const read = [];
  for (const log of REQUEST_LOGS) {
    const bytes = await readFile(join(reading.root, log)).catch(() => Buffer.alloc(0));
    const from = Math.min(reading.ends[log] ?? 0, bytes.length);
    // Only whole lines: a line the app is still writing is read next time.
    const end = bytes.lastIndexOf(0x0a) + 1;
    if (end <= from) continue;
    for (const line of bytes.subarray(from, end).toString("utf8").split("\n")) {
      const logged = line.trim() === "" ? null : requestOf(line);
      if (logged) read.push(logged);
    }
    reading.ends[log] = end;
  }
  // Stable: on a tie in time, an earlier read's requests stay ahead of a newer one's.
  reading.held = [...reading.held, ...read].sort((first, second) => (first.request.at ?? "").localeCompare(second.request.at ?? ""));
}

const matches = (logged, { method, path }) =>
  (method === undefined || logged.request.method.toUpperCase() === method.toUpperCase()) && (path === undefined || logged.path === path);

// The requests no earlier call returned that match the filter, and how many older ones the cap left out.
export async function takeRequests(reading, filter = {}) {
  await readNew(reading);
  const selected = reading.held.filter((each) => matches(each, filter));
  reading.held = reading.held.filter((each) => !matches(each, filter));
  const dropped = Math.max(selected.length - MAX_REQUESTS, 0);
  return { requests: selected.slice(dropped).map((each) => each.request), dropped };
}
