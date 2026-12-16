// `bin/end-app <target>`: one line, {"closed": true}, or {"closed": false, "detail": <what still runs, or
// is not as the session found it>}. A device that does not answer is an error: exit 1, with why on stderr. The emulator stays as it is.
import { deviceShell, emulatorLeft, endApp } from "../lib/host.mjs";
import { createNightMode } from "../lib/night_mode.mjs";

const WITHIN_MS = 5_000;
const POLL_MS = 200;

async function ended(target) {
  const emulator = await emulatorLeft();
  if (!emulator) return { closed: true };
  const left = [await stillRunning(emulator, target), await createNightMode((args) => deviceShell(emulator, args)).leftChanged()].filter(Boolean);
  return left.length > 0 ? { closed: false, detail: left.join("; ") } : { closed: true };
}

async function stillRunning(emulator, target) {
  if (!target.app_package) return null;
  return endApp(emulator, target.app_package, { withinMs: WITHIN_MS, pollMs: POLL_MS }).then(() => null, (error) => {
    if (error.code !== "adapter_fault") throw error;
    return error.detail;
  });
}

try {
  process.stdout.write(`${JSON.stringify(await ended(JSON.parse(process.argv[2])))}\n`);
} catch (error) {
  process.stderr.write(`android-appium: ${error.detail ?? error.message}\n`);
  process.exit(1);
}
