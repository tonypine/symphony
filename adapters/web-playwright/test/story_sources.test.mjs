// What a Storybook's components are drawn from, read from what it was built into. Vite names each file by a hash of
// what is in it, so a change renames every file that leads to the one it is in.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";
import { listEntriesWithSources } from "../lib/catalog.mjs";

const PAGE = "http://gallery.test/iframe.html";
const CATALOG = { kind: "storybook", url_template: `${PAGE}?id={component}--{state}` };

// The sources of a gallery of two components. `{name}` is where a file names another.
const SOURCES = {
  "index.css": "body { margin: 0 }",
  "react.js": "export const draw = 1;",
  "Label.js": 'import "./{react.js}"; import "./{list.js}"; export const label = "a";',
  "Label.css": '.label { src: url("./{serif.woff2}") }',
  "serif.woff2": "serif",
  "Button.stories.js": 'import "./{Label.js}"; const photo = `/cities/map.webp`;',
  "Card.stories.js": 'import "./{react.js}"; import "./{list.js}"; export const card = 1;',
};
const STORIES = { "./src/Button.stories.tsx": ["Button.stories.js", "Label.css"], "./src/Card.stories.tsx": ["Card.stories.js"] };
const IDS = { "./src/Button.stories.tsx": ["button--default", "button--hover"], "./src/Card.stories.tsx": ["card--default"] };

// As Vite builds it: the names first, each hashed with what the file leads to, then what each holds.
function build(sources, stories) {
  const besides = [...new Set(Object.values(stories).flat())];
  const lines = Object.entries(stories).map(
    ([path, [own, ...beside]]) => `"${path}":()=>s(()=>import(\`./{${own}}\`),__vite__mapDeps([${beside.map((name) => besides.indexOf(name))}]),import.meta.url)`,
  );
  const list = `const __vite__mapDeps=(i,m=__vite__mapDeps,d=(m.f||(m.f=[${besides.map((name) => `"./{${name}}"`)}])))=>i.map(i=>d[i]);import"./{react.js}";const l={${lines}};run(l)`;
  const all = { ...sources, "list.js": list, "iframe.js": 'import "./{list.js}";' };
  const leadsTo = (name, seen = new Set()) => {
    if (!seen.has(name)) [...all[seen.add(name) && name].matchAll(/\{([\w.]+)\}/g)].forEach(([, next]) => leadsTo(next, seen));
    return seen;
  };
  const built = (name) => {
    const held = [...leadsTo(name)].sort().map((each) => all[each]);
    return name.replace(/(\.\w+)$/, `-${createHash("sha256").update(held.join()).digest("hex").slice(0, 8)}$1`);
  };
  const filled = (text) => text.replace(/\{([\w.]+)\}/g, (_whole, name) => built(name));
  const files = Object.fromEntries(Object.entries(all).map(([name, text]) => [`/assets/${built(name)}`, filled(text)]));
  const entries = Object.fromEntries(Object.keys(stories).flatMap((path) => IDS[path].map((id) => [id, { id, type: "story", importPath: path }])));
  return {
    ...files,
    "/iframe.html": filled('<script type="module" src="./assets/{iframe.js}"></script><link rel="stylesheet" href="./assets/{index.css}">'),
    "/index.json": JSON.stringify({ entries }),
    "/cities/map.webp": "map",
  };
}

async function listed(files, log = () => {}) {
  const fetchPage = async (address) => {
    const held = files[new URL(address).pathname];
    return new Response(held ?? "", { status: held === undefined ? 404 : 200 });
  };
  return listEntriesWithSources(CATALOG, "http://gallery.test", fetchPage, log);
}

const sourcesOf = async (files) => Object.fromEntries((await listed(files)).map(({ component, sources_sha256 }) => [component, sources_sha256]));
const differing = (one, other) => Object.keys(other).filter((component) => one[component] !== other[component]);

test("a component's sources are another when a file that draws it changed, and only then, whatever the files are named", async () => {
  const before = await listed(build(SOURCES, STORIES));
  assert.deepEqual(before.map(({ component, states }) => ({ component, states })), [
    { component: "button", states: ["default", "hover"] },
    { component: "card", states: ["default"] },
  ]);
  for (const { sources_sha256 } of before) assert.match(sources_sha256, /^[0-9a-f]{64}$/);

  const base = await sourcesOf(build(SOURCES, STORIES));
  const changedBy = async (sources, files = {}) => differing(base, await sourcesOf({ ...build({ ...SOURCES, ...sources }, STORIES), ...files }));

  assert.deepEqual(await changedBy({}), []);
  assert.deepEqual(await changedBy({ "Card.stories.js": SOURCES["Card.stories.js"].replace("card = 1", "card = 2") }), ["card"]);
  assert.deepEqual(await changedBy({ "Label.js": SOURCES["Label.js"].replace('"a"', '"b"') }), ["button"], "one a story's own file imports");
  assert.deepEqual(await changedBy({ "Label.css": `${SOURCES["Label.css"]} .label { color: red }` }), ["button"], "a style loaded beside it");
  assert.deepEqual(await changedBy({ "serif.woff2": "sans" }), ["button"], "a font its style names");
  assert.deepEqual(await changedBy({}, { "/cities/map.webp": "another map" }), ["button"], "a file of the app it gives by a whole path");
  assert.deepEqual(await changedBy({ "react.js": "export const draw = 2;" }), ["button", "card"]);
  assert.deepEqual(await changedBy({ "index.css": "body { margin: 1px }" }), ["button", "card"], "a style every page loads");
});

test("a component added or removed leaves the others' sources as they were", async () => {
  const both = await sourcesOf(build(SOURCES, STORIES));
  const { "./src/Button.stories.tsx": _button, ...cardAlone } = STORIES;
  const { "./src/Card.stories.tsx": _card, ...buttonAlone } = STORIES;
  assert.deepEqual(await sourcesOf(build(SOURCES, cardAlone)), { card: both.card });
  assert.deepEqual(await sourcesOf(build(SOURCES, buttonAlone)), { button: both.button });
});

test("a Storybook Vite did not build, or whose list of stories is not found, tells no sources, and says why", async () => {
  const components = [{ component: "button", states: ["default", "hover"] }, { component: "card", states: ["default"] }];
  const told = [];
  const files = build(SOURCES, STORIES);

  assert.deepEqual(await listed({ ...files, "/iframe.html": '<script type="module" src="/virtual:/app.js"></script>' }, (line) => told.push(line)), components);
  const { "/iframe.html": page, "/index.json": index } = files;
  assert.deepEqual(await listed({ "/iframe.html": page, "/index.json": index }, (line) => told.push(line)), components);
  const [list] = Object.keys(files).filter((name) => name.startsWith("/assets/list-"));
  assert.deepEqual(await listed({ ...files, [list]: files[list].replace("m.f=[", "m.f=[].concat([") }, (line) => told.push(line)), components);
  const { "/iframe.html": _page, ...noPage } = files;
  assert.deepEqual(await listed(noPage, (line) => told.push(line)), components);
  assert.deepEqual(told.map((line) => line.replace(/.*so each is drawn: /, "")), [
    `${PAGE} loads no file that Vite built.`,
    `no file of ${PAGE} lists its stories.`,
    `no file of ${PAGE} lists its stories.`,
    `${PAGE} loads no file that Vite built.`,
  ]);
});
