// `bin/end-app <target>`: one line, {"closed": true}, or {"closed": false, "detail": <what still runs>}. A
// device that does not answer is an error: exit 1, with why on stderr. The emulator stays as it is.
import { emulatorLeft, endApp } from "../lib/host.mjs";

const WITHIN_MS = 5_000;
const POLL_MS = 200;

async function ended(target) {
  const emulator = await emulatorLeft();
  if (!emulator || !target.app_package) return { closed: true };
  try {
    await endApp(emulator, target.app_package, { withinMs: WITHIN_MS, pollMs: POLL_MS });
    return { closed: true };
  } catch (error) {
    if (error.code !== "adapter_fault") throw error;
    return { closed: false, detail: error.detail };
  }
}

try {
  process.stdout.write(`${JSON.stringify(await ended(JSON.parse(process.argv[2])))}\n`);
} catch (error) {
  process.stderr.write(`android-appium: ${error.detail ?? error.message}\n`);
  process.exit(1);
}
