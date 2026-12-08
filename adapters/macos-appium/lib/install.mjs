// `install`: puts one of the product's builds in place of the app the session launches. The build's
// artifact (target.builds, an absolute path the runner gives) is an .app bundle, a folder holding
// one (a release pair: N/Symphony.app beside its feed), a .zip of one, or an update feed folder
// (version.json beside the update's Symphony-<version>.zip, so installing it is installing the
// update N+1). The app is copied into a folder of the adapter's own, registered with Launch
// Services, and every later launch of the session opens that copy by its path.
import { mkdir, mkdtemp, readFile, readdir, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { AdapterError } from "./errors.mjs";

export const LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister";
const DITTO = "/usr/bin/ditto";
// How deep a folder is searched for the app it holds: the release pair keeps it at N/Symphony.app.
const APP_SEARCH_DEPTH = 2;

async function kindOf(path) {
  const found = await stat(path).catch(() => null);
  if (!found) return null;
  return found.isDirectory() ? "folder" : "file";
}

// The first .app bundle under folder, breadth first, at most depth levels down; null when none.
export async function appWithin(folder, depth = APP_SEARCH_DEPTH) {
  let level = [folder];
  for (let down = 0; down < depth && level.length > 0; down += 1) {
    const next = [];
    for (const each of level) {
      const names = (await readdir(each, { withFileTypes: true }).catch(() => [])).filter((entry) => entry.isDirectory()).map((entry) => entry.name).sort();
      const app = names.find((name) => name.endsWith(".app"));
      if (app) return join(each, app);
      next.push(...names.map((name) => join(each, name)));
    }
    level = next;
  }
  return null;
}

// The update zip an update feed folder serves: the one its version.json names, or its only zip.
export async function feedZip(folder) {
  const manifest = JSON.parse(await readFile(join(folder, "version.json"), "utf8").catch(() => "{}"));
  const zips = (await readdir(folder)).filter((name) => name.endsWith(".zip"));
  const named = manifest.version ? zips.find((name) => name.endsWith(`-${manifest.version}.zip`)) : null;
  const zip = named ?? (zips.length === 1 ? zips[0] : null);
  if (!zip) throw new AdapterError("not_found", `the update feed at ${folder} holds no update zip for version ${manifest.version ?? "(none)"}`);
  return join(folder, zip);
}

async function unzipped(zip, runTool) {
  const into = await mkdtemp(join(tmpdir(), "macos-appium-unzip-"));
  await runTool(DITTO, ["-x", "-k", zip, into], { timeout: 120_000 });
  const app = await appWithin(into);
  if (!app) throw new AdapterError("not_found", `${basename(zip)} holds no .app`);
  return app;
}

// The .app bundle an artifact stands for, unzipped when it is zipped.
export async function appOf(artifact, runTool) {
  const kind = await kindOf(artifact);
  if (kind === null) throw new AdapterError("not_found", `the build's artifact ${artifact} does not exist: was it built?`);
  if (kind === "file") {
    if (!artifact.endsWith(".zip")) throw new AdapterError("invalid_params", `${artifact} is not an .app, a folder or a .zip`);
    return unzipped(artifact, runTool);
  }
  if (artifact.endsWith(".app")) return artifact;
  if ((await kindOf(join(artifact, "version.json"))) === "file") return unzipped(await feedZip(artifact), runTool);
  const app = await appWithin(artifact);
  if (!app) throw new AdapterError("not_found", `${artifact} holds no .app`);
  return app;
}

// Installs the build's app under installs and answers the installed copy's path.
export async function installBuild({ builds, build, installs, runTool }) {
  const artifact = builds?.[build];
  if (!artifact) throw new AdapterError("invalid_params", `the target gives no artifact for the build ${build}: its builds are ${Object.keys(builds ?? {}).join(", ") || "none"}`);
  const app = await appOf(artifact, runTool);
  const folder = join(installs, build.replace(/[^A-Za-z0-9._-]/g, "-"));
  await mkdir(folder, { recursive: true });
  const installed = join(folder, basename(app));
  await runTool("/bin/rm", ["-rf", installed]);
  await runTool(DITTO, [app, installed], { timeout: 120_000 });
  await runTool(LSREGISTER, ["-f", installed]).catch(() => {});
  return installed;
}
