// The protocol's closed list of errors (priv/ui_driver/protocol.schema.json, errors). A WebDriver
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
  const known = error instanceof AdapterError ? error : fromWebDriver(error);
  const data = { detail: known.detail };
  if (known.grant) data.grant = known.grant;
  return { code: ERROR_NUMBERS[known.code], message: known.code, data };
}

// A WebDriver (WebdriverIO, Appium, WebDriverAgentMac) error as one of the protocol's: a wait that
// ran out is a timeout, an element reference the platform calls stale is stale (WebdriverIO drops
// WebDriverAgentMac's "stale element reference" and leaves its text, "not present on the current
// view" or "expired" from its cache), an element it does not find is not_found, an app that went away is app_crashed, anything else the adapter's own
// fault. The text is kept whole, as the detail.
export function fromWebDriver(error) {
  const detail = String(error?.message ?? error).trim() || "the adapter failed without a message";
  const name = String(error?.name ?? "");

  if (/timeout/i.test(name) || /timed? ?out/i.test(detail)) return new AdapterError("timeout", detail);
  if (/stale element|not present on the current view|has expired from it/i.test(`${name} ${detail}`)) return new AdapterError("stale", detail);
  if (/no such element|could not be located/i.test(`${name} ${detail}`)) return new AdapterError("not_found", detail);
  if (/is not running|has terminated|application .* (crashed|quit)/i.test(detail)) return new AdapterError("app_crashed", detail);
  return new AdapterError("adapter_fault", detail);
}
