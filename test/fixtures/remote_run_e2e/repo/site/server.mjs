// The site a QA pass opens: its home page shows the greeting the database holds, its about page none.
import { createServer } from "node:http";
import { query } from "./database.mjs";

const page = (title, body) => `<!doctype html><html lang="en"><head><meta charset="utf-8"><title>${title}</title>
<link rel="icon" href="data:,"></head><body><nav><a href="/">Home</a> <a href="/about">About</a></nav>${body}</body></html>`;

async function answer(path) {
  if (path === "/health") return [200, "ok"];
  if (path === "/about") return [200, page("About", "<h1>About the greeting</h1><p>The greeting is kept in a database.</p>")];
  if (path !== "/") return [404, page("Not found", "<h1>Not found</h1>")];
  const [greeting] = await query("select greeting from greetings where id = 1");
  return [200, page("Greeting", `<h1>${greeting}</h1>`)];
}

const server = createServer(async (request, response) => {
  const [status, body] = await answer(new URL(request.url, "http://site").pathname).catch((error) => [500, page("Error", `<h1>${error.message}</h1>`)]);
  response.writeHead(status, { "content-type": "text/html; charset=utf-8" });
  response.end(body);
});

server.listen(Number(process.env.PORT), "127.0.0.1", () => console.log(`the site listens on ${process.env.PORT}`));
