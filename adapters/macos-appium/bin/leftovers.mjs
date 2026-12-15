// What adapter sessions under the given folders (evidence folders, whose adapter-logs keep what each
// session started and made) left running or on disk (lib/leftovers.mjs).
//
//   node bin/leftovers.mjs [--wait <seconds>] [--remove] <folder>...
//
// It names each leftover on stderr. --wait checks again each second until nothing is left or the
// seconds are over (an adapter still stopping). --remove ends and removes what is left. It exits 1
// when something is left (after --remove: when removing failed), 2 on a usage or read error.
import { describe, findLeftovers, removeLeftover, sessionRecords } from "../lib/leftovers.mjs";

const args = process.argv.slice(2);
let waitSeconds = 0;
let remove = false;
const roots = [];
while (args.length > 0) {
  const arg = args.shift();
  if (arg === "--wait") waitSeconds = Number(args.shift());
  else if (arg === "--remove") remove = true;
  else roots.push(arg);
}
if (roots.length === 0 || !Number.isFinite(waitSeconds)) {
  process.stderr.write("usage: node bin/leftovers.mjs [--wait <seconds>] [--remove] <folder>...\n");
  process.exit(2);
}

try {
  const records = await sessionRecords(roots);
  const deadline = Date.now() + waitSeconds * 1000;
  let left = await findLeftovers(records);
  while (left.length > 0 && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 1000));
    left = await findLeftovers(records);
  }
  if (left.length === 0) {
    process.stderr.write(`leftovers: nothing left by the ${records.length} adapter session(s) under ${roots.join(" ")}\n`);
    process.exit(0);
  }
  for (const leftover of left) process.stderr.write(`leftovers: ${remove ? "removing " : ""}${describe(leftover)}\n`);
  if (!remove) process.exit(1);
  for (const leftover of left) await removeLeftover(leftover);
  const still = await findLeftovers(records);
  for (const leftover of still) process.stderr.write(`leftovers: still there after removing: ${describe(leftover)}\n`);
  process.exit(still.length === 0 ? 0 : 1);
} catch (error) {
  process.stderr.write(`leftovers: ${error?.stack ?? error}\n`);
  process.exit(2);
}
