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
// The value found before the first change is recorded in a file, with the adapter that changed it, so
// the user's appearance is put back when the session's app stops, and at the next adapter's start when
// this one was killed first. Two adapters of one QA pass (the app's and its gallery's) share the
// desktop, its appearance and the record.
import { readFile, rm, writeFile } from "node:fs/promises";
import { AdapterError } from "./errors.mjs";

const DEFAULTS = "/usr/bin/defaults";
const OSASCRIPT = "/usr/bin/osascript";
const STYLE_KEY = "AppleInterfaceStyle";
const STYLE_BY_MODE = { dark: "Dark", light: null };
const modeOf = (style) => (style === STYLE_BY_MODE.dark ? "dark" : "light");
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

export function createSystemAppearance({ runTool, previousAppearanceFile, alive }) {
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

  async function readRecord() {
    const recorded = await readFile(previousAppearanceFile, "utf8").catch(() => null);
    if (recorded === null) return null;
    try {
      const { style = null, adapter = null } = JSON.parse(recorded);
      return { style, adapter };
    } catch {
      return null;
    }
  }

  async function restore() {
    const record = await readRecord();
    if (!record) return;
    await writeStyle(record.style);
    const now = await readStyle();
    if (now !== record.style) throw new AdapterError("environment_fault", `the desktop's appearance was not put back to ${modeOf(record.style)}: it is still ${modeOf(now)}`);
    await rm(previousAppearanceFile, { force: true });
  }

  return {
    // Switches the user's appearance to mode (dark or light), recording the one found first, and
    // answers the mode it was in.
    async switchTo(mode) {
      const was = modeOf(await readStyle());
      const record = await readRecord();
      // A record an adapter killed first left holds the user's own appearance: it is kept, as this one's.
      await writeFile(previousAppearanceFile, JSON.stringify({ style: record ? record.style : STYLE_BY_MODE[was], adapter: process.pid }));
      if (was !== mode) await writeStyle(STYLE_BY_MODE[mode]);
      return was;
    },

    // Puts back the recorded appearance, if one was recorded, checks that it is, and forgets it.
    restore,

    // Puts back the appearance an adapter that was killed left changed. One still running has the
    // desktop in the appearance it needs.
    async restoreAfterKilled() {
      const record = await readRecord();
      if (record && !(record.adapter && alive(record.adapter))) await restore();
    },
  };
}
