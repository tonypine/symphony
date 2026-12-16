// Asking an app that stays open to show something, through a file it reads: a gallery's entry (the
// catalog's {request}) and what any app opens at a request (target.qa_root.open_request). The file is
// replaced whole with {id, ...}; the app answers in <file>.shown once what was asked is drawn:
// {id, shown: true}, or {id, not_found: why} or {id, error: why}. `id` tells an answer from an earlier
// request's. The app starting reads the file too, so a request may come before it runs; none is left for
// an app that starts later (clearRequest).
import { readFile, rename, rm, writeFile } from "node:fs/promises";
import { setTimeout as pause } from "node:timers/promises";
import { AdapterError } from "./errors.mjs";

// How long an app has to show what it is asked for, its own start included. An app gives up before that
// (Symphony's in 10 s: QAWindowPlaces.shownWithin), so its own reason is the one heard.
const SHOWN_WITHIN_MS = 20_000;
const SHOWN_POLL_MS = 50;

export async function writeRequest(file, id, asked) {
  await writeFile(`${file}.next`, JSON.stringify({ ...asked, id }));
  await rename(`${file}.next`, file);
}

// Waits for the answer to request `id`; `app` and `what` say who was asked and for what in an error.
export async function awaitShown(file, id, { alive, within = SHOWN_WITHIN_MS, app = "the app", what = "what it was asked for" }) {
  for (const until = Date.now() + within; ; await pause(SHOWN_POLL_MS)) {
    const answer = await answerOf(file, app);
    if (answer?.id === id) {
      if (answer.not_found) throw new AdapterError("not_found", answer.not_found);
      if (answer.error) throw new AdapterError("adapter_fault", answer.error);
      return;
    }
    if (!alive()) throw new AdapterError("app_crashed", `${app} ended before it showed ${what}`);
    if (Date.now() >= until) throw new AdapterError("timeout", `${app} did not show ${what} within ${within / 1000} s`);
  }
}

// A request of an earlier start, and its answer, are nobody's.
export async function clearRequest(file) {
  await rm(file, { force: true });
  await rm(`${file}.shown`, { force: true });
}

// null while the app has answered nothing yet; it replaces the file whole.
async function answerOf(file, app) {
  try {
    return JSON.parse(await readFile(`${file}.shown`, "utf8"));
  } catch (error) {
    if (error?.code === "ENOENT") return null;
    throw new AdapterError("adapter_fault", `${app}'s answer to a request could not be read: ${error.message}`);
  }
}
