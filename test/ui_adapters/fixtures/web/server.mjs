// The web conformance fixture: the app every web adapter's conformance run drives
// (SymphonyElixir.UiAdapterConformance names what it holds). Plain Node, no packages.
//
//   node test/ui_adapters/fixtures/web/server.mjs [port]
//
// It listens on 127.0.0.1 only (port 4173 by default), serves home.html at /, other.html at /other, its logo at /logo.svg,
// its Storybook's two stories and the one that fails at /iframe.html with their list at /index.json, the items the home view fetches at /api/items and takes the draft it posts at /api/drafts, and
// prints its address once it listens.
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const port = Number(process.argv[2] ?? process.env.PORT ?? 4173);
const pages = { "/": "home.html", "/other": "other.html", "/iframe.html": "story.html" };
const story = (id, title, name) => [id, { type: "story", id, title, name }];
const stories = Object.fromEntries([
  ["button--docs", { type: "docs", id: "button--docs", title: "Button", name: "Docs" }],
  story("button--default", "Button", "Default"),
  story("button--pressed", "Button", "Pressed"),
  story("card--broken", "Card", "Broken"),
]);

const server = createServer(async (request, response) => {
  const path = new URL(request.url, "http://fixture").pathname;

  if (path === "/api/items") {
    const items = Array.from({ length: 30 }, (_, index) => ({ id: index + 1, name: `Item ${index + 1}` }));
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({ items }));
  } else if (path === "/index.json") {
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({ v: 5, entries: stories }));
  } else if (path === "/api/drafts" && request.method === "POST") {
    request.resume();
    request.on("end", () => {
      response.writeHead(201, { "content-type": "application/json" });
      response.end(JSON.stringify({ id: 1 }));
    });
  } else if (path === "/logo.svg") {
    response.writeHead(200, { "content-type": "image/svg+xml" });
    response.end('<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="20"/></svg>');
  } else if (pages[path]) {
    response.writeHead(200, { "content-type": "text/html; charset=utf-8" });
    response.end(await readFile(join(here, pages[path])));
  } else {
    response.writeHead(404, { "content-type": "text/plain" });
    response.end(`no page at ${path}`);
  }
});

server.listen(port, "127.0.0.1", () => console.log(`web fixture listening on http://127.0.0.1:${port}`));
