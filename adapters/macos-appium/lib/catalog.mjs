// A desktop app's component catalog (target.catalog): a gallery lists its entries when its
// executable runs with --entries (JSON: entries[].id, entries[].variations) and opens one when the
// app launches with the catalog's launch_arguments, {component}, {state}, {width}, {height} and
// {appearance} filled, and draws one with no window when its executable runs with draw_arguments, {component}, {state}, {width},
// {appearance} and {out} filled: the pictures it writes into out are the answer.
import { mkdtemp, readdir } from "node:fs/promises";
import { join, relative } from "node:path";
import { AdapterError } from "./errors.mjs";

const ENTRIES_TIMEOUT_MS = 30_000;
const DRAW_TIMEOUT_MS = 120_000;
const PLACEHOLDER = /\{(component|state|width|height|appearance|out)\}/g;

export function catalogOf(target) {
  const catalog = target?.catalog;
  if (!catalog) throw new AdapterError("not_found", `${target?.bundle_id ?? "the app"} has no catalog: its target names none`);
  if (catalog.kind !== "gallery") throw new AdapterError("invalid_params", `a ${catalog.kind} catalog is not opened by a desktop app; this adapter opens a gallery`);
  return catalog;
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

// The catalog's draw arguments for one entry, at the call's width and appearance.
export function drawArguments(catalog, values) {
  if (!catalog.draw_arguments) throw new AdapterError("not_found", "the catalog gives no draw_arguments: its gallery draws no entry without a window");
  return filled("draw_args", catalog.draw_arguments, values, ["width", "appearance"]);
}

// Draws one entry with the gallery at executable into a new folder under evidenceDirectory and
// answers the pictures it wrote, relative to evidenceDirectory. A gallery that fails to draw an
// entry it does not list answers not_found: a gallery exits non-zero on an unknown entry.
export async function drawEntry({ catalog, executable, environment, runTool, evidenceDirectory, entry }) {
  const out = await mkdtemp(join(evidenceDirectory, "catalog-"));
  const args = drawArguments(catalog, { ...entry, out });
  try {
    await runTool(executable, args, { timeout: DRAW_TIMEOUT_MS, env: { ...process.env, ...environment } });
  } catch (error) {
    const reason = String(error?.stderr || error?.message || error).trim();
    if (!(await isListed({ executable, environment, runTool }, entry))) throw new AdapterError("not_found", `${entry.component}/${entry.state} is not one of the gallery's entries (catalog_list): ${reason}`);
    throw new AdapterError("adapter_fault", `the gallery did not draw ${entry.component}/${entry.state}: ${reason}`);
  }
  const pictures = (await readdir(out, { recursive: true })).filter((name) => name.endsWith(".png")).sort();
  if (pictures.length === 0) throw new AdapterError("not_found", `the gallery drew no picture of ${entry.component}/${entry.state}: is it one of its entries (catalog_list)?`);
  return pictures.map((name) => relative(evidenceDirectory, join(out, name)));
}

// Whether the gallery lists the entry; a gallery that cannot list its entries is taken to list it,
// so its draw failure stays the gallery's fault.
async function isListed(gallery, { component, state }) {
  const entries = await listEntries(gallery).catch(() => null);
  if (!entries) return true;
  return entries.some((listed) => listed.component === component && (state === undefined || state === null || listed.states.includes(state)));
}
