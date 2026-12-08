// The desktop user's own appearance, forced for a session. A launch argument such as
// -AppleInterfaceStyle Dark leaves an app light, so the user's appearance is what changes: dark is
// AppleInterfaceStyle=Dark in the user's global domain and light is the key deleted. That key alone
// is only the preference: on ci-macos an app relaunched after it was written still drew Aqua, its
// effectiveAppearance following the window server's theme, which the key does not change. So the
// theme is set too, with SkyLight's SLSSetAppearanceThemeLegacy, the call System Settings' own
// Appearance switch makes, before AppKit apps are told the theme changed.
// This needs no library injected into the app, so it works on hardened-runtime apps too. The
// desktop user is dedicated to one host session, so nothing outside the session sees the change.
//
// The value found before the first change is recorded in a file, so the user's appearance is put
// back at close, at adapter exit, and at the next adapter's start when this one was killed first.
import { readFile, rm, writeFile } from "node:fs/promises";
import { AdapterError } from "./errors.mjs";

const DEFAULTS = "/usr/bin/defaults";
const OSASCRIPT = "/usr/bin/osascript";
const STYLE_KEY = "AppleInterfaceStyle";
const STYLE_BY_MODE = { dark: "Dark", light: null };
// Sets the window server's theme (dark or not), then posts the distributed notification AppKit
// apps re-read their appearance on.
const setThemeScript = (dark) =>
  [
    "ObjC.import('Foundation');",
    "if (!$.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/SkyLight.framework').load) throw new Error('SkyLight cannot be loaded');",
    "ObjC.bindFunction('SLSSetAppearanceThemeLegacy', ['void', ['bool']]);",
    `$.SLSSetAppearanceThemeLegacy(${dark});`,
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
    await runTool(OSASCRIPT, ["-l", "JavaScript", "-e", setThemeScript(style === STYLE_BY_MODE.dark)]).catch((error) => {
      throw new AdapterError("environment_fault", `the desktop's appearance theme could not be set: ${error.message}`);
    });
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
      // Best effort: a theme that cannot be put back must not keep the session from closing.
      await writeStyle(previous).catch(() => {});
      await rm(previousAppearanceFile, { force: true });
    },
  };
}
