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
// the user's appearance is put back when the session's app stops, and, when this one was killed first,
// by bin/end-app, which the host runs at the pass's end and at its agent's start, or at the next
// adapter's start. The file is in the user's home, which a restart of the Mac does not clear. Two
// adapters of one QA pass (the app's and its gallery's) share the desktop, its appearance and the record.
import { mkdir, readFile, rename, rm, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { AdapterError } from "./errors.mjs";

export const PREVIOUS_APPEARANCE_FILE = join(homedir(), "Library", "Application Support", "symphony-macos-appium", "previous-appearance.json");

const DEFAULTS = "/usr/bin/defaults";
const OSASCRIPT = "/usr/bin/osascript";
const STYLE_KEY = "AppleInterfaceStyle";
const STYLE_BY_MODE = { dark: "Dark", light: null };
const modeOf = (style) => (style === STYLE_BY_MODE.dark ? "dark" : "light");
const loadSkyLight = [
  "ObjC.import('Foundation');",
  "if (!$.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/SkyLight.framework').load) throw new Error('SkyLight cannot be loaded');",
];
// Whether the window server's theme is dark, the one apps draw: true or false.
const READ_THEME_SCRIPT = [...loadSkyLight, "ObjC.bindFunction('SLSGetAppearanceThemeLegacy', ['bool', []]);", "$.SLSGetAppearanceThemeLegacy();"].join(" ");
// Sets the window server's theme (dark or not), then posts the distributed notification AppKit
// apps re-read their appearance on.
const setThemeScript = (dark) =>
  [
    ...loadSkyLight,
    "ObjC.bindFunction('SLSSetAppearanceThemeLegacy', ['void', ['bool']]);",
    `$.SLSSetAppearanceThemeLegacy(${dark});`,
    "$.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately('AppleInterfaceThemeChangedNotification', $(), $(), true);",
  ].join(" ");

class NotPutBack extends AdapterError {
  constructor(detail) {
    super("environment_fault", detail);
  }
}

export function createSystemAppearance({ runTool, previousAppearanceFile, alive }) {
  async function readStyle() {
    // `defaults read` exits 1 when the key is absent: the light appearance.
    const style = await runTool(DEFAULTS, ["read", "-g", STYLE_KEY]).catch((error) => {
      if (error?.code === 1) return null;
      throw new AdapterError("environment_fault", `the desktop's appearance could not be read: ${error.message}`);
    });
    return style === null ? null : style.trim();
  }

  async function writeStyle(style) {
    if (style === null) await runTool(DEFAULTS, ["delete", "-g", STYLE_KEY]).catch(() => {});
    else await runTool(DEFAULTS, ["write", "-g", STYLE_KEY, style]);
    await runTool(OSASCRIPT, ["-l", "JavaScript", "-e", setThemeScript(style === STYLE_BY_MODE.dark)]).catch((error) => {
      throw new AdapterError("environment_fault", `the desktop's appearance theme could not be set: ${error.message}`);
    });
  }

  // The mode apps draw now.
  async function readTheme() {
    const dark = await runTool(OSASCRIPT, ["-l", "JavaScript", "-e", READ_THEME_SCRIPT]).catch((error) => {
      throw new AdapterError("environment_fault", `the desktop's appearance theme could not be read: ${error.message}`);
    });
    return dark.trim() === "true" ? "dark" : "light";
  }

  async function readRecord() {
    const recorded = await readFile(previousAppearanceFile, "utf8").catch((error) => {
      if (error.code === "ENOENT") return null;
      throw error;
    });
    if (recorded === null) return null;
    try {
      const { style = null, adapter = null } = JSON.parse(recorded);
      return { style, adapter };
    } catch (error) {
      throw new AdapterError("environment_fault", `the desktop's appearance from before the pass is not known: ${previousAppearanceFile} does not read: ${error.message}`);
    }
  }

  // Whole or not at all: an adapter killed as it writes leaves the record there was.
  async function writeRecord(record) {
    await mkdir(dirname(previousAppearanceFile), { recursive: true });
    const written = `${previousAppearanceFile}.${process.pid}`;
    await writeFile(written, JSON.stringify(record));
    await rename(written, previousAppearanceFile);
  }

  async function restore() {
    const record = await readRecord();
    if (!record) return;
    await writeStyle(record.style).catch((error) => {
      throw new NotPutBack(`the desktop's appearance was not put back to ${modeOf(record.style)}: ${error.detail ?? error.message}`);
    });
    const [wanted, preference, theme] = [modeOf(record.style), modeOf(await readStyle()), await readTheme()];
    if (preference !== wanted || theme !== wanted) throw new NotPutBack(`the desktop's appearance was not put back to ${wanted}: it is still ${wanted === "light" ? "dark" : "light"}`);
    await rm(previousAppearanceFile, { force: true });
  }

  return {
    // The mode the desktop is in.
    mode: async () => modeOf(await readStyle()),

    // Switches the user's appearance to mode (dark or light), recording the one found first, and
    // answers the mode it was in.
    async switchTo(mode) {
      const was = modeOf(await readStyle());
      const record = await readRecord();
      // A record an adapter killed first left holds the user's own appearance: it is kept, as this one's.
      await writeRecord({ style: record ? record.style : STYLE_BY_MODE[was], adapter: process.pid });
      if (was !== mode) await writeStyle(STYLE_BY_MODE[mode]);
      return was;
    },

    // Puts back the recorded appearance, if one was recorded, checks that it is, and forgets it.
    restore,

    // The same once no adapter of the desktop runs (bin/end-app): null when the appearance is the user's
    // own, else what it still is. One that cannot be told is thrown.
    async leftChanged() {
      return restore().then(() => null, (error) => {
        if (error instanceof NotPutBack) return error.detail;
        throw error;
      });
    },

    // Puts back the appearance an adapter that was killed left changed. One still running has the
    // desktop in the appearance it needs.
    async restoreAfterKilled() {
      const record = await readRecord();
      if (record && !(record.adapter && alive(record.adapter))) await restore();
    },
  };
}
