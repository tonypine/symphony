// The update feed `install {feed}` serves to the installed app's own updater: a port of the old QA
// driver's update feed stand-in (test/support/stubs/update_feed.py). It answers `releases/latest`
// as GitHub's API does and serves the release's assets, on 127.0.0.1, in one of three modes,
// switched while it runs:
//
//   publish    the feed folder's release (N+1) is the latest
//   none       the app's own release (N, from the manifest.json beside the feed folder, as the
//              release pair writes it) is the latest, so the app finds itself up to date
//   forbidden  `releases/latest` answers 403, which the app reads as GitHub's rate limit
//
// Every request it answers is kept, the last 200, as {method, path, status, at}.
import { createReadStream } from "node:fs";
import { readFile, readdir, stat } from "node:fs/promises";
import { createServer } from "node:http";
import { dirname, join } from "node:path";
import { AdapterError } from "./errors.mjs";

export const FEED_MODES = ["publish", "none", "forbidden"];
export const LATEST_ROUTE = "/releases/latest";
const KEPT_REQUESTS = 200;
const FORBIDDEN_BODY = {
  message: "API rate limit exceeded (the update feed stand-in's forbidden mode)",
  documentation_url: "https://docs.github.com/rest/overview/resources-in-the-rest-api#rate-limiting",
};

// The zip of the app's own release (N), named as the feed folder names N+1's: its version.json's
// zip with N+1's version swapped for N's, else app-<N's version>.zip.
export function getOwnReleaseZipName(publishedInfo, version) {
  const published = publishedInfo?.zip;
  if (typeof published === "string" && publishedInfo.version && published.includes(publishedInfo.version)) return published.replace(publishedInfo.version, version);
  return `app-${version}.zip`;
}

// The release the feed folder holds: every file in it, served from disk, under "/".
export async function folderRelease(folder) {
  let info;
  try {
    info = JSON.parse(await readFile(join(folder, "version.json"), "utf8"));
  } catch (error) {
    throw new AdapterError("not_found", `the update feed at ${folder} has no readable version.json (${error.code ?? error.message})`);
  }
  const files = {};
  for (const name of (await readdir(folder)).filter((each) => !each.startsWith(".")).sort()) {
    if ((await stat(join(folder, name))).isFile()) files[name] = join(folder, name);
  }
  const body = await readFile(join(folder, "release_notes.md"), "utf8").catch(() => "");
  return { release: { tag: `v${info.version}`, prefix: "/", body, names: Object.keys(files), files, generated: {} }, info };
}

// The app's own release (N), from the manifest.json beside the feed folder; null when it names none.
export async function currentOf(folder) {
  try {
    const { n } = JSON.parse(await readFile(join(dirname(folder), "manifest.json"), "utf8"));
    const build = Number.parseInt(n.build, 10);
    return typeof n.version === "string" && Number.isInteger(build) ? { version: n.version, build } : null;
  } catch {
    return null;
  }
}

// N as the latest release, under "/n/": its version.json names N's build, and it lists the app's
// names without serving them, so a check never downloads them.
export function currentRelease({ version, build }, publishedInfo) {
  const name = getOwnReleaseZipName(publishedInfo, version);
  const info = { ...(publishedInfo ?? {}), version, build, zip: name };
  info.minisig = info.minisig ? `${name}.minisig` : null;
  const names = ["version.json", name, `${name}.sha256`, ...(info.minisig ? [info.minisig] : [])].sort();
  return { tag: `v${version}`, prefix: "/n/", body: `Release ${version}.\n`, names, files: {}, generated: { "version.json": `${JSON.stringify(info, null, 2)}\n` } };
}

// GitHub's `releases/latest` answer for a release served at base.
export function releasePayload(release, base) {
  return {
    tag_name: release.tag,
    html_url: `${base}${release.prefix}release`,
    body: release.body,
    assets: release.names.map((name) => ({ name, browser_download_url: `${base}${release.prefix}${name}` })),
  };
}

// Starts the feed for the folder; answers {url, latestUrl, mode(), setMode(mode), requests(), stop()}.
export async function startFeed(folder, { mode = "publish" } = {}) {
  const { release: published, info } = await folderRelease(folder);
  const current = await currentOf(folder);
  const ownRelease = current ? currentRelease(current, info) : null;
  let feedMode = null;
  const answered = [];

  function setMode(wanted) {
    if (!FEED_MODES.includes(wanted)) throw new AdapterError("invalid_params", `${wanted} is not a feed mode: the modes are ${FEED_MODES.join(", ")}`);
    if (wanted === "none" && !ownRelease) throw new AdapterError("invalid_params", `the none mode needs the app's own release: no manifest.json beside ${folder} names it (n.version, n.build)`);
    feedMode = wanted;
  }
  setMode(mode);

  function respond(request, response, status, body, contentType = "application/json") {
    answered.push({ method: request.method, path: request.url.split("?")[0], status, at: new Date().toISOString() });
    if (answered.length > KEPT_REQUESTS) answered.splice(0, answered.length - KEPT_REQUESTS);
    if (body instanceof Function) {
      response.writeHead(status, { "content-type": contentType });
      return body(response);
    }
    const bytes = Buffer.from(typeof body === "string" ? body : JSON.stringify(body));
    response.writeHead(status, { "content-type": contentType, "content-length": bytes.length });
    response.end(request.method === "HEAD" ? undefined : bytes);
  }

  const server = createServer((request, response) => {
    const route = request.url.split("?")[0];
    if (request.method !== "GET" && request.method !== "HEAD") return respond(request, response, 405, { message: "Method Not Allowed" });
    if (route === LATEST_ROUTE) {
      if (feedMode === "forbidden") return respond(request, response, 403, FORBIDDEN_BODY);
      return respond(request, response, 200, releasePayload(feedMode === "publish" ? published : ownRelease, base()));
    }
    for (const release of [published, ownRelease].filter(Boolean)) {
      if (!route.startsWith(release.prefix)) continue;
      let name;
      try {
        name = decodeURIComponent(route.slice(release.prefix.length));
      } catch {
        return respond(request, response, 400, { message: "Bad Request: the path is not valid percent-encoding" });
      }
      if (name === "release") return respond(request, response, 200, `<html><body>Release ${release.tag}</body></html>\n`, "text/html");
      if (Object.hasOwn(release.generated, name)) return respond(request, response, 200, release.generated[name]);
      if (Object.hasOwn(release.files, name)) {
        const file = release.files[name];
        return respond(request, response, 200, (out) => (request.method === "HEAD" ? out.end() : createReadStream(file).pipe(out)), "application/octet-stream");
      }
    }
    return respond(request, response, 404, { message: "Not Found" });
  });

  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const base = () => `http://127.0.0.1:${server.address().port}`;

  return {
    url: base(),
    latestUrl: `${base()}${LATEST_ROUTE}`,
    mode: () => feedMode,
    setMode,
    requests: () => answered.map((each) => ({ ...each })),
    stop: () =>
      new Promise((resolve) => {
        server.closeAllConnections();
        server.close(() => resolve());
      }),
  };
}
