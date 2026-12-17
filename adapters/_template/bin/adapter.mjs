// The template adapter: it speaks the protocol (priv/ui_driver/protocol.schema.json), one JSON-RPC
// object per line on stdin and stdout, and answers hello. Every tool it declares unsupported in
// capabilities.json answers gap with the reason; the core tools it must support are not written yet,
// so they answer adapter_fault and the conformance suite fails on them. Write them, prove each
// group you declare with `mix ui_adapters.conformance <platform>-<tool>`, and declare the rest.
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

const folder = join(dirname(fileURLToPath(import.meta.url)), "..");
const capabilities = JSON.parse(readFileSync(join(folder, "capabilities.json"), "utf8"));
const version = JSON.parse(readFileSync(join(folder, "package.json"), "utf8")).version;

const TOOLS = {
  start: "ui_start_app", stop: "ui_stop_app", status: "ui_app_status", open: "ui_open", look: "ui_look",
  find: "ui_find", click: "ui_click", type: "ui_type", key: "ui_key", scroll: "ui_scroll", read: "ui_read",
  drag: "ui_drag", hover: "ui_hover", context_menu: "ui_context_menu", resize: "ui_resize",
  appearance: "ui_appearance", device: "ui_device", catalog_list: "ui_catalog_list", catalog_draw: "ui_catalog_draw",
  requests: "ui_requests", logs: "ui_logs", relaunch: "ui_relaunch", install: "ui_install", update_feed: "ui_update_feed",
  menu_bar: "ui_menu_bar", sample: "ui_sample", upload: "ui_upload", dialog: "ui_dialog",
  select: "ui_select", tabs: "ui_tabs",
};
const ERRORS = { gap: -32004, invalid_params: -32602, adapter_fault: -32603 };

// The tools a request asks for: its method's and each variant its params name.
function toolsOf(method, params) {
  const tools = [TOOLS[method]];
  if (method === "look") tools.push(`ui_look.${params.target}`);
  if (method === "look" && "app_report" in params) tools.push("ui_look.app_report");
  if (method === "open" && "component" in params) tools.push("ui_open.catalog");
  if (method === "open" && "request" in params) tools.push("ui_open.request");
  if (method === "open" && "back" in params) tools.push("ui_open.back");
  if (method === "appearance" && "reduced_motion" in params) tools.push("ui_appearance.reduced_motion");
  if (method === "scroll" && "to" in params) tools.push("ui_scroll.edge");
  if (method === "scroll" && "lines" in params) tools.push("ui_scroll.lines");
  if (method === "install" && "feed" in params) tools.push("ui_install.feed");
  if (method === "relaunch" && "follow_update" in params) tools.push("ui_relaunch.follow_update");
  return tools;
}

// What the adapter answers: a result, or an error [code, detail].
function answer(method, params) {
  if (method === "hello") return { result: { protocol: 7, adapter: capabilities.adapter, version, capabilities } };
  if (!(method in TOOLS)) return { error: ["invalid_params", `${method} is not a method of the protocol`] };

  const gap = toolsOf(method, params).map((tool) => capabilities.tools[tool]).find((each) => each?.status === "unsupported");
  if (gap) return { error: ["gap", gap.reason] };
  return { error: ["adapter_fault", `${method} is not written yet`] };
}

const send = (frame) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...frame }) + "\n");

createInterface({ input: process.stdin, crlfDelay: Infinity }).on("line", (line) => {
  let request;
  try {
    request = JSON.parse(line);
  } catch {
    return;
  }
  if (!Number.isInteger(request?.id)) return;

  const { result, error } = answer(request.method, request.params ?? {});
  if (error) send({ id: request.id, error: { code: ERRORS[error[0]], message: error[0], data: { detail: error[1] } } });
  else send({ id: request.id, result });
});
