// What adapter sessions under the given folders (evidence folders, whose adapter-logs keep what each
// session started and made) left running or on disk (lib/leftovers.mjs).
//
//   node bin/leftovers.mjs [--wait <seconds>] [--remove] [--expect-records] <folder>...
//
// It names each leftover on stderr, and each record it skips (one that does not read, or names paths
// not its own). --wait checks again each second until nothing is left or the seconds are over (an
// adapter still stopping). --remove ends and removes what is left. --expect-records fails when the
// folders hold no record at all (a session that should have run). It exits 1 when something is
// left (after --remove: when removing failed), a record was skipped, or an expected record is
// missing; 2 on a usage or read error.
import { describe, findLeftovers, removeLeftover, sessionRecords } from "../lib/leftovers.mjs";

const args = process.argv.slice(2);
let waitSeconds = 0;
let remove = false;
let expectRecords = false;
const roots = [];
while (args.length > 0) {
  const arg = args.shift();
  if (arg === "--wait") waitSeconds = Number(args.shift());
  else if (arg === "--remove") remove = true;
  else if (arg === "--expect-records") expectRecords = true;
  else roots.push(arg);
}
if (roots.length === 0 || !Number.isFinite(waitSeconds)) {
  process.stderr.write("usage: node bin/leftovers.mjs [--wait <seconds>] [--remove] [--expect-records] <folder>...\n");
  process.exit(2);
}

const say = (line) => process.stderr.write(`leftovers: ${line}\n`);

try {
  const { records, skipped } = await sessionRecords(roots);
  for (const { path, why } of skipped) say(`skipped the record ${path}: ${why}`);
  let failed = skipped.length > 0;
  if (expectRecords && records.length === 0) {
    say(`no adapter session record under ${roots.join(" ")}`);
    failed = true;
  }
  const deadline = Date.now() + waitSeconds * 1000;
  let left = await findLeftovers(records);
  while (left.length > 0 && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 1000));
    left = await findLeftovers(records);
  }
  if (left.length === 0) {
    say(`nothing left by the ${records.length} adapter session(s) under ${roots.join(" ")}`);
  } else {
    for (const leftover of left) say(`${remove ? "removing " : ""}${describe(leftover)}`);
    if (remove) {
      for (const leftover of left) await removeLeftover(leftover);
      const still = await findLeftovers(records);
      for (const leftover of still) say(`still there after removing: ${describe(leftover)}`);
      failed ||= still.length > 0;
    } else {
      failed = true;
    }
  }
  process.exit(failed ? 1 : 0);
} catch (error) {
  say(error?.stack ?? String(error));
  process.exit(2);
}
