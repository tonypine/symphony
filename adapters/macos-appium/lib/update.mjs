// The app's own updater, when QA drives it (target.update): `install {feed}` points the app's
// update feed variable at the feed it serves (feed.mjs) and its relaunch variable at a stand-in for
// `open`. The app's update helper, once it has installed the update (or rolled back), runs the
// stand-in with the app to start again; the stand-in leaves that path in a folder of the adapter's
// own, written into the stand-in, and `relaunch {follow_update}` takes the oldest such request and
// starts that app, as the old QA driver's qa_relaunched_app did. Nothing of the app's own is read:
// the stand-in needs no variable the app sets.
import { chmod, mkdir, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { AdapterError } from "./errors.mjs";

const PLUTIL = "/usr/bin/plutil";
const POLL_MS = 500;

// A path as one shell word, inside single quotes.
const shellWord = (text) => `'${text.replaceAll("'", "'\\''")}'`;

// The stand-in for `open` the update helper runs with the app to start again, leaving its path in
// requestsFolder.
export function relaunchStandIn(requestsFolder) {
  return `#!/bin/sh
# The macOS adapter's stand-in for \`open\`: the app's update helper runs it with the app to start
# again; it leaves that path in the adapter's relaunch requests folder, and the adapter starts the
# app (relaunch with follow_update).
dir=${shellWord(requestsFolder)}
mkdir -p "$dir" || exit 1
part="$dir/.request.$$"
printf '%s\\n' "$1" > "$part" && mv -f "$part" "$dir/$(date +%s)-$$"
`;
}

const pause = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

// Writes the stand-in into folder, leaving its requests in requestsFolder, and answers its path.
export async function writeRelaunchStandIn(folder, requestsFolder) {
  await mkdir(folder, { recursive: true });
  const path = join(folder, "relaunch");
  await writeFile(path, relaunchStandIn(requestsFolder));
  await chmod(path, 0o700);
  return path;
}

// Takes the oldest relaunch request in folder: the app's path, or null when none is waiting.
export async function takeRelaunch(folder) {
  const requests = (await readdir(folder).catch(() => [])).filter((name) => /^\d+-\d+$/.test(name));
  requests.sort((first, second) => Number(first.split("-")[0]) - Number(second.split("-")[0]) || first.localeCompare(second));
  if (requests.length === 0) return null;
  const file = join(folder, requests[0]);
  const app = (await readFile(file, "utf8")).split("\n")[0].trim();
  await rm(file, { force: true });
  return app;
}

// Waits up to waitSeconds for a relaunch request in folder.
export async function awaitRelaunch(folder, waitSeconds, pollMs = POLL_MS) {
  const until = Date.now() + waitSeconds * 1000;
  for (;;) {
    const app = await takeRelaunch(folder);
    if (app) return app;
    if (Date.now() >= until) {
      throw new AdapterError(
        "timeout",
        `the app's update helper asked to start no app within ${waitSeconds} s: the update may still be downloading or waiting for the app to quit; read the feed's requests (update_feed) and call this again`,
      );
    }
    await pause(pollMs);
  }
}

// One key of an app's Info.plist; null when it has none.
export async function infoValue(app, key, runTool) {
  try {
    return (await runTool(PLUTIL, ["-extract", key, "raw", "-o", "-", join(app, "Contents", "Info.plist")])).trim() || null;
  } catch {
    return null;
  }
}

// An app bundle's identifier, version and build.
export async function bundleInfo(app, runTool) {
  return {
    bundleId: await infoValue(app, "CFBundleIdentifier", runTool),
    version: await infoValue(app, "CFBundleShortVersionString", runTool),
    build: await infoValue(app, "CFBundleVersion", runTool),
  };
}
