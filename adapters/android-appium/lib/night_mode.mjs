// Light or dark on Android is the device's night mode, one setting for the emulator, which outlives the
// session. The mode it had before a session's first change is kept on the device itself, so it is put
// back, and checked, when the app stops or the adapter closes, and by bin/end-app when the adapter was
// killed first.
import { AdapterError } from "./errors.mjs";

const FOUND_SETTING = ["global", "symphony_night_mode_found"];

class NotPutBack extends AdapterError {
  constructor(detail) {
    super("environment_fault", detail);
  }
}

// shell runs a command on the device and answers what it printed.
export function createNightMode(shell) {
  async function nightMode() {
    const answer = String(await shell(["cmd", "uimode", "night"]));
    const night = /Night mode: (\w+)/.exec(answer)?.[1];
    if (!night) throw new AdapterError("environment_fault", `the emulator did not tell its night mode: ${answer.trim()}`);
    return night;
  }

  // The mode kept, null when the device is in its own.
  async function found() {
    const kept = String(await shell(["settings", "get", ...FOUND_SETTING])).trim();
    return kept === "" || kept === "null" ? null : kept;
  }

  async function restore() {
    const own = await found();
    if (own === null) return;
    if ((await nightMode()) !== own) {
      await shell(["cmd", "uimode", "night", own]);
      const now = await nightMode();
      if (now !== own) throw new NotPutBack(`the emulator's night mode was not put back to ${own}: it is still ${now}`);
    }
    await shell(["settings", "delete", ...FOUND_SETTING]);
  }

  return {
    // Switches the device to mode (dark or light), and answers the one it was in.
    async switchTo(mode) {
      const now = await nightMode();
      if ((await found()) === null) await shell(["settings", "put", ...FOUND_SETTING, now]);
      const was = now === "yes" ? "dark" : "light";
      if (was !== mode) await shell(["cmd", "uimode", "night", mode === "dark" ? "yes" : "no"]);
      return was;
    },

    restore,

    // The same once no adapter drives the device (bin/end-app): null when the night mode is the device's
    // own, else what it still is. One that cannot be told is thrown.
    leftChanged: () =>
      restore().then(() => null, (error) => {
        if (error instanceof NotPutBack) return error.detail;
        throw error;
      }),
  };
}
