// The product's component catalog in a browser (protocol.schema.json, app_target.catalog): the page
// of one component in one state is its url_template, filled in. A Storybook (kind storybook) says
// what it holds in the index.json beside that page, and on the page itself whether the story drew.
import { createHash } from "node:crypto";
import { AdapterError } from "./errors.mjs";
import { readStorySources } from "./story_sources.mjs";

// How long a story has to draw once its page loaded.
const STORY_DRAWS_WITHIN_MS = 10_000;
const PLACEHOLDER = /\{(component|state|appearance)\}/g;

function templateOf(catalog) {
  if (!catalog) throw new AdapterError("not_found", "the app declares no catalog");
  const template = catalog.url_template;
  if (!template?.includes("{component}") || !template.includes("{state}")) {
    throw new AdapterError("invalid_params", "the manifest's catalog has no url_template with {component} and {state}: a browser opens a component by its address");
  }
  return template;
}

// The address of one entry. An address without {appearance} shows the appearance the browser is in.
export function entryAddress(catalog, entry) {
  return templateOf(catalog).replace(PLACEHOLDER, (_whole, field) => encodeURIComponent(entry[field]));
}

const escaped = (text) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

// What reads a component and a state back from a story's id: the piece of the address that holds
// both, such as {component}--{state}.
function storyIdPattern(template) {
  const piece = template.split(/[?&=/#]/).find((part) => part.includes("{component}") && part.includes("{state}"));
  if (!piece) throw new AdapterError("invalid_params", `the catalog's url_template (${template}) does not hold a story's id, such as {component}--{state}`);
  const groups = { "{component}": "(?<component>.+?)", "{state}": "(?<state>.+)" };
  return new RegExp(`^${piece.split(/(\{component\}|\{state\})/).map((part) => groups[part] ?? escaped(part)).join("")}$`);
}

// A Storybook's components, each with its states, in the order the Storybook has them.
export async function listEntries(catalog, baseUrl, fetchPage) {
  return (await listComponents(catalog, baseUrl, fetchPage)).map(({ component, states }) => ({ component, states }));
}

// The same, each with the SHA-256 of all its stories are drawn from (story_sources.mjs), of a Storybook that tells it.
export async function listEntriesWithSources(catalog, baseUrl, fetchPage, log) {
  const components = await listComponents(catalog, baseUrl, fetchPage);
  const storyFiles = [...new Set(components.flatMap((each) => each.storyFiles))];
  const sources = await readStorySources(storyFiles, pageAddress(catalog.url_template, baseUrl), fetchPage, log);
  return components.map(({ component, states, storyFiles: its }) => {
    const read = its.map((storyFile) => sources.get(storyFile));
    return { component, states, ...(read.every(Boolean) && { sources_sha256: createHash("sha256").update(read.join()).digest("hex") }) };
  });
}

async function listComponents(catalog, baseUrl, fetchPage) {
  const template = templateOf(catalog);
  if (catalog.kind !== "storybook") throw new AdapterError("gap", `a catalog of kind ${catalog.kind} is a page, which lists no components`);

  const pattern = storyIdPattern(template);
  const components = new Map();
  for (const { id, type, importPath } of await storyIndex(template, baseUrl, fetchPage)) {
    const read = type === "docs" ? null : pattern.exec(id);
    if (!read) continue;
    const { component, state } = read.groups;
    const { states, storyFiles } = components.get(component) ?? { states: [], storyFiles: [] };
    components.set(component, { component, states: [...states, state], storyFiles: [...new Set([...storyFiles, importPath])] });
  }
  return [...components.values()];
}

const pageAddress = (template, baseUrl) => new URL(template.split(/[?#]/)[0], baseUrl).href;

async function storyIndex(template, baseUrl, fetchPage) {
  const address = new URL("index.json", pageAddress(template, baseUrl)).href;
  let index;
  try {
    const response = await fetchPage(address);
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    index = await response.json();
  } catch (error) {
    throw new AdapterError("adapter_fault", `the Storybook's list of stories, ${address}, could not be read: ${error?.message ?? error}`);
  }
  return Object.values(index.entries ?? {});
}

// Refuses an entry the Storybook does not have, naming what it has: its own page would only say so
// in an error of its own. A page that is no Storybook is asked as it is.
export async function known(catalog, baseUrl, fetchPage, asked) {
  if (catalog?.kind !== "storybook") return;
  requireKnown(await listEntries(catalog, baseUrl, fetchPage), asked);
}

export function requireKnown(entries, { component, state }) {
  const states = entries.find((entry) => entry.component === component)?.states;
  if (!states) throw new AdapterError("not_found", `the catalog has no component ${component}. It has: ${entries.map((entry) => entry.component).join(", ")}`);
  if (!states.includes(state)) throw new AdapterError("not_found", `${component} has no state ${state}. It has: ${states.join(", ")}`);
}

// Waits until the story on the page has drawn, its fonts with it; an error Storybook shows in its
// place is the story's, with Storybook's own words.
export async function storyDrawn(page, catalog, { component, state }) {
  if (catalog.kind !== "storybook") return;
  const story = `${component} in ${state}`;
  let outcome;
  try {
    const answer = await page.waitForFunction(storyOutcome, undefined, { timeout: STORY_DRAWS_WITHIN_MS });
    outcome = await answer.jsonValue();
  } catch (error) {
    throw new AdapterError("timeout", `${story} had not drawn after ${STORY_DRAWS_WITHIN_MS} ms: ${String(error?.message ?? error).split("\n")[0]}`);
  }
  if (outcome.error !== undefined) throw new AdapterError("adapter_fault", `${story} did not draw, and Storybook shows its error: ${outcome.error}`);
}

// Runs in the page. Storybook names what its page shows on the body: a story, or an error in its
// place. A story is drawn once its render ended, with what it plays; null while neither is known.
function storyOutcome() {
  const shows = (name) => document.body?.classList.contains(name);
  if (shows("sb-show-errordisplay")) {
    const told = ["error-message", "error-stack"].map((id) => document.getElementById(id)?.textContent?.trim()).filter(Boolean);
    return { error: told.join("\n").slice(0, 2000) || "it gives no message" };
  }
  if (shows("sb-show-nopreview")) return { error: "No Preview" };
  const phase = window.__STORYBOOK_PREVIEW__?.currentRender?.phase;
  const ended = phase === undefined || ["completed", "finished"].includes(phase);
  return shows("sb-show-main") && ended && document.fonts.status === "loaded" ? { drawn: true } : null;
}
