// A desktop app's component catalog (target.catalog): a gallery lists its entries when its
// executable runs with --entries (JSON: entries[].id, entries[].variations) and opens one when the
// app launches with the catalog's launch_arguments, {component}, {state}, {width}, {height} and
// {appearance} filled. One whose launch_arguments hold {request} stays open instead: it shows what the
// request file names, each time the file changes (showEntry). It draws entries with no window when its executable runs with draw_arguments,
// {list} filled with a file naming them (drawEntries): all in one run, since starting a gallery can
// take longer than drawing an entry does.
import { mkdtemp, readFile, rename, writeFile } from "node:fs/promises";
import { join, relative } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { AdapterError } from "./errors.mjs";

const ENTRIES_TIMEOUT_MS = 30_000;
// A draw's bound: the gallery's start, and each picture's share (Symphony waits a little longer:
// its ui_tools.ex, catalog_timeout).
const DRAW_START_TIMEOUT_MS = 120_000;
const DRAW_PICTURE_TIMEOUT_MS = 1_000;
// How long a gallery that stays open has to show the entry asked for, the first one its own start included.
const SHOWN_WITHIN_MS = 20_000;
const SHOWN_POLL_MS = 50;
const PLACEHOLDER = /\{(component|state|width|height|appearance)\}/g;

export function catalogOf(target) {
  const catalog = target?.catalog;
  if (!catalog) throw new AdapterError("not_found", `${target?.bundle_id ?? "the app"} has no catalog: its target names none`);
  if (catalog.kind !== "gallery") throw new AdapterError("invalid_params", `a ${catalog.kind} catalog is not opened by a desktop app; this adapter opens a gallery`);
  return catalog;
}

// Whether the gallery stays open, showing what a request file names.
export function staysOpen(catalog) {
  return catalog?.kind === "gallery" && catalog.launch_arguments.some((argument) => argument.includes("{request}"));
}

export function followArguments(catalog, requestFile) {
  return catalog.launch_arguments.map((argument) => argument.replace("{request}", requestFile));
}

// Asks the gallery that reads requestFile for an entry: the file, replaced whole, is {id, component, state,
// width, height, appearance}. It answers in <requestFile>.shown once the entry is laid out and drawn in that
// appearance: {id, shown: true}, or {id, not_found: why} or {id, error: why}. `id` tells an answer from an
// earlier request's. The app starting reads the file too, so a request may come before it runs.
export async function requestEntry(requestFile, id, { component, state, window, appearance }) {
  await writeFile(`${requestFile}.next`, JSON.stringify({ id, component, state, width: window?.width, height: window?.height, appearance }));
  await rename(`${requestFile}.next`, requestFile);
}

export async function shownEntry(requestFile, id, { alive, within = SHOWN_WITHIN_MS }) {
  for (const until = Date.now() + within; ; await pause(SHOWN_POLL_MS)) {
    const answer = await answerOf(requestFile);
    if (answer?.id === id) {
      if (answer.not_found) throw new AdapterError("not_found", answer.not_found);
      if (answer.error) throw new AdapterError("adapter_fault", answer.error);
      return;
    }
    if (!alive()) throw new AdapterError("app_crashed", "the gallery ended before it showed the entry");
    if (Date.now() >= until) throw new AdapterError("timeout", `the gallery did not show the entry within ${within / 1000} s`);
  }
}

// null while the gallery has answered nothing yet; it replaces the file whole.
async function answerOf(requestFile) {
  try {
    return JSON.parse(await readFile(`${requestFile}.shown`, "utf8"));
  } catch (error) {
    if (error?.code === "ENOENT") return null;
    throw new AdapterError("adapter_fault", `the gallery's answer to a request could not be read: ${error.message}`);
  }
}

// The catalog's launch arguments for one entry: its window's size and the appearance it opens in are
// the call's, and a gallery that takes no appearance is refused, never opened in another.
export function entryArguments(catalog, { component, state, window, appearance }) {
  return filled("launch_args", catalog.launch_arguments, { component, state, width: window?.width, height: window?.height, appearance }, ["appearance"]);
}

// `given` with each placeholder filled; one with no value drops its argument and the flag before it.
// Each of `required` must have a placeholder, or the gallery would pick that value itself.
function filled(key, given, values, required) {
  const missing = required.filter((name) => !given.some((argument) => argument.includes(`{${name}}`)));
  if (missing.length > 0) throw new AdapterError("invalid_params", `the catalog's ${key} hold no ${missing.map((name) => `{${name}}`).join(" or ")}, so its gallery would pick it: name it there (.symphony/manifest.yml)`);
  const filledIn = [];
  for (const argument of given) {
    const names = [...argument.matchAll(PLACEHOLDER)].map((match) => match[1]);
    if (names.some((name) => values[name] === undefined || values[name] === null)) {
      if (filledIn.length > 0 && filledIn[filledIn.length - 1].startsWith("-")) filledIn.pop();
      continue;
    }
    filledIn.push(argument.replace(PLACEHOLDER, (_match, name) => String(values[name])));
  }
  return filledIn;
}

// The gallery's --entries answer as the protocol's entries.
export function entriesOf(answer) {
  let listed;
  try {
    listed = JSON.parse(answer);
  } catch {
    throw new AdapterError("adapter_fault", "the gallery's --entries answer is not JSON");
  }
  return (listed?.entries ?? [])
    .filter((entry) => typeof entry?.id === "string" && entry.id !== "")
    .map((entry) => ({ component: entry.id, states: (entry.variations ?? []).filter((state) => typeof state === "string" && state !== "") }));
}

// The entries the gallery at executable lists, run with the target's environment.
export async function listEntries({ executable, environment, runTool }) {
  let answer;
  try {
    answer = await runTool(executable, ["--entries"], { timeout: ENTRIES_TIMEOUT_MS, env: { ...process.env, ...environment } });
  } catch (error) {
    throw new AdapterError("adapter_fault", `the gallery did not list its entries: ${String(error?.stderr || error?.message || error).trim()}`);
  }
  return entriesOf(answer);
}

// Draws the entries ({component, state, appearance}) at width, all in one run of the gallery at
// executable, into a new folder under evidenceDirectory. The gallery reads a JSON list of what to
// draw, each with the folder of its own its pictures go to, and answers one line of JSON per entry, in
// the list's order, as soon as it is done: {pictures: [paths]}, {not_found: why} or {error: why}. Each
// entry's answer is its pictures, relative to evidenceDirectory, or its error; a gallery that ends
// before it answered them all fails the draw, naming the entry it was on.
export async function drawEntries({ catalog, executable, environment, runTool, evidenceDirectory, width, entries }) {
  if (!catalog.draw_arguments) throw new AdapterError("not_found", "the catalog gives no draw_arguments: its gallery draws no entry without a window");
  if (!catalog.draw_arguments.some((argument) => argument.includes("{list}"))) {
    throw new AdapterError("invalid_params", "the catalog's draw_args hold no {list}: it draws one entry a run, and Symphony now draws a list in one. If the base branch's .symphony/manifest.yml has {list}, merge the base branch into this one");
  }
  const folder = await mkdtemp(join(evidenceDirectory, "catalog-"));
  const list = join(folder, "list.json");
  const args = catalog.draw_arguments.map((argument) => argument.replace("{list}", list));
  await writeFile(list, JSON.stringify(entries.map(({ component, state, appearance }, index) => ({ component, state, width, appearance, out: join(folder, String(index + 1)) }))));
  const timeout = DRAW_START_TIMEOUT_MS + DRAW_PICTURE_TIMEOUT_MS * entries.length;
  let answer;
  try {
    answer = await runTool(executable, args, { timeout, env: { ...process.env, ...environment } });
  } catch (error) {
    const ended = error?.killed ? `did not finish within ${timeout / 1000} s` : `ended early (${error?.signal ?? `exit ${error?.code}`})`;
    throw unfinished(ended, linesOf(error?.stdout), entries, String(error?.stderr || error?.message || error).trim());
  }
  const answered = linesOf(answer);
  if (answered.length !== entries.length) throw unfinished("ended", answered, entries, "it exited with no error");
  return answered.map((line) => drawnEntry(line, evidenceDirectory));
}

// The whole lines of a gallery's answer: one cut short by its end is no answer.
function linesOf(output) {
  return String(output ?? "").split("\n").slice(0, -1);
}

function unfinished(ended, answered, entries, reason) {
  const on = entries[answered.length];
  const where = on ? `, on ${on.component}/${on.state} in ${on.appearance}` : "";
  return new AdapterError("adapter_fault", `the gallery ${ended} after ${answered.length} of ${entries.length} entries${where}: ${reason}`);
}

function drawnEntry(line, evidenceDirectory) {
  let answer;
  try {
    answer = JSON.parse(line);
  } catch {
    throw new AdapterError("adapter_fault", `the gallery's answer for an entry is not JSON: ${line}`);
  }
  if (answer.not_found) return { error: { code: "not_found", detail: answer.not_found } };
  if (answer.error) return { error: { code: "adapter_fault", detail: answer.error } };
  if (!answer.pictures?.length) return { error: { code: "adapter_fault", detail: "the gallery drew no picture of it" } };
  return { pictures: answer.pictures.map((path) => relative(evidenceDirectory, path)) };
}
