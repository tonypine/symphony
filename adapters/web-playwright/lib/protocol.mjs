// The UI driver protocol on a byte stream: JSON-RPC 2.0, one object per line. Requests are answered
// one at a time, in the order they came, so an answer never overtakes the one before it.
// A tool the adapter declares unsupported (capabilities.json) answers gap with its reason and never
// reaches the driver.
import { createInterface } from "node:readline";
import { AdapterError, errorObject } from "./errors.mjs";

export const PROTOCOL = 1;

// Each method's QA tool (protocol.schema.json, methods).
export const TOOLS = {
  start: "ui_start_app",
  stop: "ui_stop_app",
  status: "ui_app_status",
  open: "ui_open",
  look: "ui_look",
  find: "ui_find",
  click: "ui_click",
  type: "ui_type",
  key: "ui_key",
  scroll: "ui_scroll",
  read: "ui_read",
  drag: "ui_drag",
  hover: "ui_hover",
  context_menu: "ui_context_menu",
  resize: "ui_resize",
  appearance: "ui_appearance",
  device: "ui_device",
  catalog_list: "ui_catalog_list",
  requests: "ui_requests",
  logs: "ui_logs",
  relaunch: "ui_relaunch",
  install: "ui_install",
  menu_bar: "ui_menu_bar",
  sample: "ui_sample",
};

// The tools a request asks for: its method's, and each variant its params name.
export function toolsOf(method, params = {}) {
  const tools = [TOOLS[method]];
  if (method === "look" && "crop" in params) tools.push("ui_look.crop");
  if (method === "look" && "app_report" in params) tools.push("ui_look.app_report");
  if (method === "open" && "component" in params) tools.push("ui_open.catalog");
  return tools;
}

// The reason the first unsupported tool of a request gives, or null.
export function gapReason(capabilities, method, params) {
  for (const tool of toolsOf(method, params)) {
    const declaration = capabilities.tools[tool];
    if (declaration?.status === "unsupported") return declaration.reason;
  }
  return null;
}

// Answers one request: hello from the adapter's identity, every other method from the driver.
export async function answer({ identity, driver }, request) {
  const { method, params = {} } = request;

  if (method === "hello") return { protocol: PROTOCOL, ...identity };
  if (!(method in TOOLS)) throw new AdapterError("invalid_params", `${method} is not a method of the protocol`);

  const reason = gapReason(identity.capabilities, method, params);
  if (reason !== null) throw new AdapterError("gap", reason);
  return driver[method](params);
}

// Serves the protocol on input and output until input ends; then stops the driver.
export function serve({ input, output, identity, driver }) {
  const lines = createInterface({ input, crlfDelay: Infinity });
  let queue = Promise.resolve();

  const send = (frame) => output.write(JSON.stringify({ jsonrpc: "2.0", ...frame }) + "\n");

  lines.on("line", (line) => {
    if (line.trim() === "") return;
    queue = queue.then(() => handle(line));
  });

  async function handle(line) {
    let request;
    try {
      request = JSON.parse(line);
    } catch {
      return;
    }
    if (!Number.isInteger(request?.id)) return;

    try {
      send({ id: request.id, result: await answer({ identity, driver }, request) });
    } catch (error) {
      send({ id: request.id, error: errorObject(error) });
    }
  }

  return new Promise((resolve) => {
    lines.on("close", () => {
      queue.then(() => driver.close?.()).finally(resolve);
    });
  });
}
