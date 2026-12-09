// The sandbox's emulator outside a session, for CI and a host's provisioning: `boot` boots it (or
// finds it warm) the way the adapter does, so the first session's `start` answers within the suite's
// 30 s; `install <apk>` installs an app on it. Prints the emulator's serial.
//
//   node bin/emulator.mjs boot
//   node bin/emulator.mjs install <apk>
import { adb, warmEmulator } from "../lib/host.mjs";

const [command, apk] = process.argv.slice(2);
if (!["boot", "install"].includes(command) || (command === "install" && !apk)) {
  process.stderr.write("usage: node bin/emulator.mjs boot | install <apk>\n");
  process.exit(2);
}

try {
  const emulator = await warmEmulator();
  if (command === "install") await adb(emulator, ["install", "-r", "-g", apk], { timeout: 180_000 });
  process.stdout.write(`${emulator.serial}\n`);
} catch (error) {
  process.stderr.write(`android-appium: ${error.message}\n`);
  process.exit(1);
}
