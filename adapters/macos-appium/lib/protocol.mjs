// The UI driver protocol on a byte stream: JSON-RPC 2.0, one object per line. Requests are answered
// one at a time, in the order they came, so an answer never overtakes the one before it; only
// hello, status and stop are answered at once, beside the call in progress (AT_ONCE). When
// Symphony gives up waiting for a request it says so ($/cancel, a notification): a request not
// yet started answers timeout without running, and one in progress has its signal aborted, which
// the driver reads to send no more of its native calls.
// A tool the adapter declares unsupported (capabilities.json) answers gap with its reason and never
// reaches the driver.
import { createInterface } from "node:readline";
import { AdapterError, errorObject } from "./errors.mjs";

export const PROTOCOL = 4;

// The notification Symphony cancels a request with (protocol.schema.json, cancel): params {id}.
export const CANCEL = "$/cancel";

// The most elements a find describes (protocol.schema.json, find_result): the first ones the
// platform's query matched.
export const FIND_LIMIT = 20;

// How long a call that loops (an edge scroll, a reveal, a wait for a menu) goes on starting native
// calls (protocol.schema.json, call_budget_ms): Symphony bounds every call at 30 s, and the rest is
// for the last native call and the answer. Past it the call answers what it reached.
export const CALL_BUDGET_MS = 20_000;

// A find's answer: the elements described, and more when the query matched others too.
export function findResult(elements, matched) {
  return matched > elements.length ? { elements, more: true } : { elements };
}

// Every coordinate, frame, size and distance on the wire is in pixels of the adapter's own
// screenshot (protocol.schema.json, units), whatever unit the platform works in: Mac points, CSS
// pixels. inPixels gives a driver that works in its platform's unit (one pixel is `scale` of them
// apart) the protocol's: what comes in is divided by the scale, what goes out multiplied. The
// scale is asked for only by a call that carries a coordinate.
export function inPixels(driver, pixelsPerUnit) {
  const wrapped = Object.create(driver);
  for (const method of Object.keys(TOOLS)) {
    if (typeof driver[method] !== "function") continue;
    wrapped[method] = async (params = {}, ...rest) => {
      const scale = carriesCoordinates(method, params) ? await pixelsPerUnit() : null;
      const result = await driver[method](scale ? scaledParams(method, params, 1 / scale) : params, ...rest);
      if (!answersCoordinates(method, result)) return result;
      return scaledResult(method, result, scale ?? (await pixelsPerUnit()));
    };
  }
  return wrapped;
}

const FRAME_KEYS = new Set(["frame", "scroll_area", "crop"]);
const PARAM_DISTANCES = { scroll: ["x", "y"], resize: ["width", "height"], catalog_draw: ["width"] };
// The distances the platform takes as whole units.
const WHOLE_DISTANCES = new Set(["resize", "catalog_draw"]);
const RESULT_SIZES = { resize: ["width", "height"] };

function carriesCoordinates(method, params) {
  return JSON.stringify(params).match(/"(point|crop)"/) !== null || (PARAM_DISTANCES[method] ?? []).some((key) => key in params);
}

function answersCoordinates(method, result) {
  return typeof result === "object" && result !== null && (method in RESULT_SIZES || JSON.stringify(result).match(/"(frame|scroll_area|moved)"/) !== null);
}

const times = (value, scale) => (typeof value === "number" ? value * scale : value);

function scaledFrame(frame, scale) {
  const scaled = { ...frame };
  for (const key of ["x", "y", "width", "height"]) scaled[key] = times(frame[key], scale);
  return scaled;
}

// Every frame, point and distance below value, scaled.
function scaledTree(value, scale) {
  if (Array.isArray(value)) return value.map((each) => scaledTree(each, scale));
  if (value === null || typeof value !== "object") return value;
  const scaled = {};
  for (const [key, inner] of Object.entries(value)) {
    if (FRAME_KEYS.has(key) && inner && typeof inner === "object") scaled[key] = scaledFrame(inner, scale);
    else if ((key === "point" || key === "moved") && inner && typeof inner === "object") scaled[key] = { ...inner, x: times(inner.x, scale), y: times(inner.y, scale) };
    else scaled[key] = scaledTree(inner, scale);
  }
  return scaled;
}

function scaledParams(method, params, scale) {
  const scaled = scaledTree(params, scale);
  for (const key of PARAM_DISTANCES[method] ?? []) if (key in params) scaled[key] = WHOLE_DISTANCES.has(method) ? Math.round(params[key] * scale) : params[key] * scale;
  return scaled;
}

function scaledResult(method, result, scale) {
  const scaled = scaledTree(result, scale);
  for (const key of RESULT_SIZES[method] ?? []) if (key in result) scaled[key] = Math.round(result[key] * scale);
  return scaled;
}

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
  catalog_draw: "ui_catalog_draw",
  requests: "ui_requests",
  logs: "ui_logs",
  relaunch: "ui_relaunch",
  install: "ui_install",
  update_feed: "ui_update_feed",
  menu_bar: "ui_menu_bar",
  sample: "ui_sample",
  upload: "ui_upload",
  dialog: "ui_dialog",
  select: "ui_select",
  tabs: "ui_tabs",
};

// Each variant tool, with the method and the param that ask for it, and the value it has when only
// that value does (protocol.schema.json, variants).
export const VARIANTS = {
  "ui_look.window": { method: "look", param: "target", value: "window" },
  "ui_look.screen": { method: "look", param: "target", value: "screen" },
  "ui_look.crop": { method: "look", param: "target", value: "crop" },
  "ui_look.app_report": { method: "look", param: "app_report" },
  "ui_open.catalog": { method: "open", param: "component" },
  "ui_open.back": { method: "open", param: "back" },
  "ui_appearance.reduced_motion": { method: "appearance", param: "reduced_motion" },
  "ui_upload.downloads": { method: "upload", param: "to" },
  "ui_scroll.edge": { method: "scroll", param: "to" },
  "ui_scroll.lines": { method: "scroll", param: "lines" },
  "ui_install.feed": { method: "install", param: "feed" },
  "ui_relaunch.follow_update": { method: "relaunch", param: "follow_update" },
};

// Whether a param's value asks for its variant: the variant's own value, else any given that is
// neither null nor false. Symphony reads a
// call's params by the same rule (ui_tools.ex, variants_of), so both gate a request alike.
const asks = (value, wanted) => (wanted === undefined ? value !== undefined && value !== null && value !== false : value === wanted);

// The tools a request asks for: its method's, and each variant its params ask for.
export function toolsOf(method, params = {}) {
  const variants = Object.entries(VARIANTS).filter(([, variant]) => variant.method === method && asks(params[variant.param], variant.value));
  return [TOOLS[method], ...variants.map(([tool]) => tool)];
}

// The reason the first unsupported tool of a request gives, or null.
export function gapReason(capabilities, method, params) {
  for (const tool of toolsOf(method, params)) {
    const declaration = capabilities.tools[tool];
    if (declaration?.status === "unsupported") return declaration.reason;
  }
  return null;
}

// Answers one request: hello from the adapter's identity, every other method from the driver,
// which is handed the request's signal (aborted when Symphony cancels it).
export async function answer({ identity, driver }, request, signal = new AbortController().signal) {
  const { method, params = {} } = request;

  if (method === "hello") return { protocol: PROTOCOL, ...identity };
  if (!(method in TOOLS)) throw new AdapterError("invalid_params", `${method} is not a method of the protocol`);

  const reason = gapReason(identity.capabilities, method, params);
  if (reason !== null) throw new AdapterError("gap", reason);
  return driver[method](params, { signal });
}

// The methods answered as soon as they come, beside the call in progress: whether the app answers
// and stopping it must work while a call waits on a page that never yields.
const AT_ONCE = new Set(["hello", "status", "stop"]);
// How long the calls in progress have to answer once input ends and the driver is closed.
const CLOSE_GRACE_MS = 5_000;

// Serves the protocol on input and output until input ends; then stops the driver at once, so a
// stuck call never keeps the browser (or this process) alive after the session.
export function serve({ input, output, identity, driver, closeGraceMs = CLOSE_GRACE_MS }) {
  const lines = createInterface({ input, crlfDelay: Infinity });
  let queue = Promise.resolve();
  const atOnce = new Set();
  // The abort controller of each request not yet answered, by its id.
  const cancels = new Map();

  const send = (frame) => output.write(JSON.stringify({ jsonrpc: "2.0", ...frame }) + "\n");

  lines.on("line", (line) => {
    const request = parse(line);
    if (request === null) return;
    if (request.method === CANCEL) {
      cancels.get(request.params?.id)?.abort();
      return;
    }
    cancels.set(request.id, new AbortController());
    if (AT_ONCE.has(request.method)) {
      const handled = handle(request).finally(() => atOnce.delete(handled));
      atOnce.add(handled);
    } else {
      queue = queue.then(() => handle(request));
    }
  });

  function parse(line) {
    if (line.trim() === "") return null;
    try {
      const request = JSON.parse(line);
      if (request?.method === CANCEL && request.id === undefined) return request;
      return Number.isInteger(request?.id) ? request : null;
    } catch {
      return null;
    }
  }

  async function handle(request) {
    const { signal } = cancels.get(request.id);
    try {
      if (signal.aborted) throw new AdapterError("timeout", "Symphony gave up on this call before it started");
      send({ id: request.id, result: await answer({ identity, driver }, request, signal) });
    } catch (error) {
      send({ id: request.id, error: errorObject(error) });
    } finally {
      cancels.delete(request.id);
    }
  }

  return new Promise((resolve) => {
    lines.on("close", async () => {
      await Promise.resolve(driver.close?.()).catch(() => {});
      let timer;
      const grace = new Promise((graceOver) => (timer = setTimeout(graceOver, closeGraceMs)));
      await Promise.race([Promise.allSettled([queue, ...atOnce]), grace]);
      clearTimeout(timer);
      resolve();
    });
  });
}
