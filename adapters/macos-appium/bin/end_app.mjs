// `bin/end-app`: one line, {"closed": true}, or {"closed": false, "detail": <what is not as it was>}. A
// desktop whose appearance cannot be told is an error: exit 1, with why on stderr. The app itself is the
// host's to end, with every process of the desktop user (host_agent/internal/desktop).
import { run } from "../lib/host.mjs";
import { createSystemAppearance, PREVIOUS_APPEARANCE_FILE } from "../lib/system_appearance.mjs";

try {
  const left = await createSystemAppearance({ runTool: run, previousAppearanceFile: PREVIOUS_APPEARANCE_FILE }).leftChanged();
  process.stdout.write(`${JSON.stringify(left ? { closed: false, detail: left } : { closed: true })}\n`);
} catch (error) {
  process.stderr.write(`macos-appium: ${error.detail ?? error.message}\n`);
  process.exit(1);
}
