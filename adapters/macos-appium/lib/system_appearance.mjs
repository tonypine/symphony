// The desktop user's own appearance, forced for a session. AppKit reads an app's appearance from
// the global defaults only (a launch argument such as -AppleInterfaceStyle Dark leaves it light),
// so dark is AppleInterfaceStyle=Dark in the user's global domain and light is the key deleted.
// This needs no library injected into the app, so it works on hardened-runtime apps too. The
// desktop user is dedicated to one host session, so nothing outside the session sees the change.
//
// The value found before the first change is recorded in a file, so the user's appearance is put
// back at close, at adapter exit, and at the next adapter's start when this one was killed first.
import { readFile, rm, writeFile } from "node:fs/promises";

const DEFAULTS = "/usr/bin/defaults";
const OSASCRIPT = "/usr/bin/osascript";
const STYLE_KEY = "AppleInterfaceStyle";
const STYLE_BY_MODE = { dark: "Dark", light: null };
// The distributed notification AppKit apps re-read their appearance on.
const THEME_CHANGED_SCRIPT = [
  "ObjC.import('Foundation');",
  "$.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately('AppleInterfaceThemeChangedNotification', $(), $(), true);",
].join(" ");

export function createSystemAppearance({ runTool, previousAppearanceFile }) {
  async function readStyle() {
    // `defaults read` fails when the key is absent: the light appearance.
    const style = await runTool(DEFAULTS, ["read", "-g", STYLE_KEY]).catch(() => null);
    return style === null ? null : style.trim();
  }

  async function writeStyle(style) {
    if (style === null) await runTool(DEFAULTS, ["delete", "-g", STYLE_KEY]).catch(() => {});
    else await runTool(DEFAULTS, ["write", "-g", STYLE_KEY, style]);
    await runTool(OSASCRIPT, ["-l", "JavaScript", "-e", THEME_CHANGED_SCRIPT]).catch(() => {});
  }

  async function readRecordedStyle() {
    const recorded = await readFile(previousAppearanceFile, "utf8").catch(() => null);
    if (recorded === null) return undefined;
    try {
      return JSON.parse(recorded).style ?? null;
    } catch {
      return undefined;
    }
  }

  return {
    // Sets the user's appearance to mode (dark or light), recording the value found first.
    async force(mode) {
      if ((await readRecordedStyle()) === undefined) await writeFile(previousAppearanceFile, JSON.stringify({ style: await readStyle() }));
      await writeStyle(STYLE_BY_MODE[mode]);
    },

    // Puts back the recorded appearance, if one was recorded, and forgets it.
    async restore() {
      const previous = await readRecordedStyle();
      if (previous === undefined) return;
      await writeStyle(previous);
      await rm(previousAppearanceFile, { force: true });
    },
  };
}
