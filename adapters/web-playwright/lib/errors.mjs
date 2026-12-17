// The protocol's closed list of errors (priv/ui_driver/protocol.schema.json, errors). A Playwright
// error never crosses as itself: its text rides in data.detail only, and the error's message is the
// protocol's code.
export const ERROR_NUMBERS = {
  stale: -32001,
  not_found: -32002,
  timeout: -32003,
  gap: -32004,
  environment_fault: -32005,
  app_crashed: -32006,
  not_shown: -32007,
  invalid_params: -32602,
  adapter_fault: -32603,
};

export class AdapterError extends Error {
  constructor(code, detail, grant) {
    super(detail);
    this.code = code;
    this.detail = detail;
    this.grant = grant;
  }
}

// The JSON-RPC error object of any error the adapter met.
export function errorObject(error) {
  const known = error instanceof AdapterError ? error : fromPlaywright(error);
  const data = { detail: known.detail };
  if (known.grant) data.grant = known.grant;
  return { code: ERROR_NUMBERS[known.code], message: known.code, data };
}

// A Playwright (or any other) error as one of the protocol's: a wait that ran out is a timeout, an
// element that left the page is stale, a page or browser that went away is app_crashed, a key Playwright does not know is invalid_params,
// anything else the adapter's own fault. The text is kept whole, as the detail.
export function fromPlaywright(error) {
  const detail = String(error?.message ?? error).trim() || "the adapter failed without a message";

  if (error?.name === "TimeoutError") return new AdapterError("timeout", detail);
  if (/not attached to the DOM|Element is not attached|detached from the DOM/i.test(detail)) return new AdapterError("stale", detail);
  if (/Target (page, context or browser )?(has been )?closed|Page crashed|Browser has been closed/i.test(detail))
    return new AdapterError("app_crashed", detail);
  if (/Unknown key/i.test(detail)) return new AdapterError("invalid_params", detail);
  return new AdapterError("adapter_fault", detail);
}
