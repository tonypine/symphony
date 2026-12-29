// What each story file of a built Storybook is drawn from, as one SHA-256: the files its page loads for it, whatever
// their names, and what every story's page loads. Two builds whose SHA-256 of a story file is the same draw its
// stories the same, so the QA gallery step draws only the others (docs/configuration.md, `symphony:qa_gallery`).
//
// Vite names each built file by a hash of what is in it, and a file that names another holds that hash: one changed
// story renames the list of stories, and with it every file that imports the list. So a file counts as what it holds,
// the hash of every name in it left out, and the list as what it holds beside the stories' own lines.
//
// Read: the files a story's own names, those these name in turn, and those of the app they give by a whole path
// ("/cities/map.webp"). Not seen: a file of the app whose path the code puts together as it runs.
import { createHash } from "node:crypto";

// A name Vite gave: the file's own, a hyphen, eight characters of its hash, its extension.
const BUILT_NAME = /[^\s"'`()<>,;:=?#/\\{}|&]+-[\w-]{8}\.[a-z][a-z0-9]{1,4}(?![\w.])/g;
const WHOLE_PATH = /(?<=["'`(])\/[\w./@-]+\.[a-z][a-z0-9]{1,4}(?=["'`)?#])/g;
const HOLDS_NAMES = /\.(js|css)$/;
const AT_ONCE = 16;
// The files a line of the list loads beside the story's own, by their places in the list's `m.f`.
const LOADED_BESIDE = /__vite__mapDeps\(\[([\d,\s]*)\]\)/;
const FILES_BESIDE = /m\.f=(\[[^\]]*\])/;
// What follows a story file's path in the list: the import of its built file.
const STORY_IMPORT = /^["'`]\s*:[^"'`]*?import\(\s*["'`]([^"'`]+)["'`]\s*\)(?:\s*,\s*__vite__mapDeps\(\[[\d,\s]*\]\))?/;

const sha256 = (...parts) => parts.reduce((hash, part) => hash.update(part), createHash("sha256")).digest("hex");
const withoutHash = (name) => name.replace(/-[\w-]{8}(\.\w+)$/, "$1");
const fileName = (path) => path.split("/").at(-1);

// The SHA-256 of each of `storyFiles` (paths as the Storybook's index gives them) by its path. None when the page at
// `address` is not one Vite built, as a Storybook that serves its sources: `log` is told what was not found.
export async function readStorySources(storyFiles, address, fetchPage, log = () => {}) {
  const page = await read(address, fetchPage);
  const firstBuilt = page?.toString("utf8").match(/["'(]([^"'()]*\/)[^"'()/]+-[\w-]{8}\.js["')]/)?.[1];
  if (!firstBuilt) return unread(log, `${address} loads no file that Vite built`);

  const built = builtFiles(new URL(firstBuilt, address), address, fetchPage);
  const shell = await built.holding(page.toString("utf8"));
  const entry = await built.reachedFrom(shell.names);
  const list = await listOfStories(storyFiles, entry, built);
  if (!list) return unread(log, `no file of ${address} lists its stories`);

  const everyStorys = await built.reachedFrom([...shell.names, ...list.shared.names], list.name);
  const shared = sha256(shell.text, list.shared.text, ...digests(everyStorys));
  const sources = new Map();
  for (const [storyFile, names] of list.loadedBy) sources.set(storyFile, sha256(shared, ...digests(await built.reachedFrom(names, list.name))));
  return sources;
}

function unread(log, why) {
  log(`What the stories are drawn from is not known, so each is drawn: ${why}.`);
  return new Map();
}

async function read(address, fetchPage) {
  const response = await fetchPage(address);
  return response.ok ? Buffer.from(await response.arrayBuffer()) : null;
}

const digests = (files) => [...files.values()].map(({ digest }) => digest).sort();

// Runs what it is given, at most `AT_ONCE` at a time: a file server drops the connections past what it holds.
function turns() {
  const last = Array.from({ length: AT_ONCE }, () => Promise.resolve());
  let next = 0;
  return (work) => {
    const place = next++ % AT_ONCE;
    const done = last[place].then(work);
    last[place] = done.catch(() => {});
    return done;
  };
}

// The files of a build by their names, each read once: what it holds with no hash in it, and the names of those it needs.
function builtFiles(folder, address, fetchPage) {
  const inTurn = turns();
  const files = new Map();
  const file = (name) => {
    if (!files.has(name)) files.set(name, readBuilt(name));
    return files.get(name);
  };

  // Read apart from what the file names, since two files may name each other.
  const contents = new Map();
  const content = (name) => {
    if (!contents.has(name)) contents.set(name, inTurn(() => read(new URL(name, name.startsWith("/") ? address : folder), fetchPage)));
    return contents.get(name);
  };

  async function readBuilt(name) {
    const bytes = await content(name);
    if (!bytes) return null;
    const own = name.startsWith("/") ? name : withoutHash(name);
    if (!HOLDS_NAMES.test(name)) return { digest: sha256(own, bytes), names: [] };
    const raw = bytes.toString("utf8");
    const { text, names } = await holding(raw);
    return { digest: sha256(own, text), names, raw };
  }

  // `raw` with the hash of each built file it names left out, and the names. What only looks like one stays as it is.
  async function holding(raw) {
    const asked = [...new Set([...(raw.match(BUILT_NAME) ?? []), ...(raw.match(WHOLE_PATH) ?? [])])];
    const found = await Promise.all(asked.map(content));
    const names = asked.filter((_name, position) => found[position]);
    const known = new Set(names);
    return { names, text: raw.replace(BUILT_NAME, (name) => (known.has(name) ? withoutHash(name) : name)) };
  }

  // Every file `names` need, themselves and `list` left out: that one names every story's.
  async function reachedFrom(names, list) {
    const reached = new Map();
    let next = names;
    while (next.length > 0) {
      const asked = [...new Set(next)].filter((name) => name !== list && !reached.has(name));
      const read = await Promise.all(asked.map(file));
      asked.forEach((name, position) => read[position] && reached.set(name, read[position]));
      next = read.flatMap((each) => each?.names ?? []);
    }
    return reached;
  }

  return { holding, reachedFrom };
}

// The file that lists the stories: what each story file's line loads, and what it holds beside those lines. Null when
// no file has a line of every story file.
async function listOfStories(storyFiles, files, built) {
  for (const [name, { raw = "" }] of files) {
    const lines = storyFiles.map((storyFile) => storyLine(raw, storyFile));
    if (lines.length === 0 || lines.some((line) => !line)) continue;
    const beside = JSON.parse(raw.match(FILES_BESIDE)?.[1] ?? "[]").map(fileName);
    const loadedBy = lines.map(({ storyFile, loads, places }) => [storyFile, [loads, ...places.map((place) => beside[place])]]);
    if (loadedBy.some(([, names]) => names.includes(undefined))) return null;

    // The lines follow one another: what is around them is every story's.
    const around = raw.slice(0, Math.min(...lines.map(({ start }) => start))) + raw.slice(Math.max(...lines.map(({ end }) => end)));
    const shared = around.replace(FILES_BESIDE, "").replace(new RegExp(LOADED_BESIDE, "g"), "");
    return { name, loadedBy, shared: await built.holding(shared) };
  }
  return null;
}

function storyLine(raw, storyFile) {
  const start = raw.indexOf(storyFile);
  const found = start < 0 ? null : raw.slice(start + storyFile.length).match(STORY_IMPORT);
  if (!found) return null;
  const places = (found[0].match(LOADED_BESIDE)?.[1] ?? "").split(",").filter((place) => place.trim() !== "").map(Number);
  return { storyFile, start, end: start + storyFile.length + found[0].length, loads: fileName(found[1]), places };
}
