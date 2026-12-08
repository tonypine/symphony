// A desktop app's component catalog (target.catalog): a gallery lists its entries when its
// executable runs with --entries (JSON: entries[].id, entries[].variations) and opens one when the
// app launches with the catalog's launch_arguments, {component} and {state} filled.
import { AdapterError } from "./errors.mjs";

const ENTRIES_TIMEOUT_MS = 30_000;

export function catalogOf(target) {
  const catalog = target?.catalog;
  if (!catalog) throw new AdapterError("not_found", `${target?.bundle_id ?? "the app"} has no catalog: its target names none`);
  if (catalog.kind !== "gallery") throw new AdapterError("invalid_params", `a ${catalog.kind} catalog is not opened by a desktop app; this adapter opens a gallery`);
  return catalog;
}

// The catalog's launch arguments for one entry.
export function entryArguments(catalog, { component, state }) {
  return catalog.launch_arguments.map((argument) => argument.replaceAll("{component}", component).replaceAll("{state}", state));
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
