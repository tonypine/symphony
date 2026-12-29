import assert from "node:assert/strict";
import { mkdtemp, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createDriver } from "../lib/driver.mjs";
import { FIND_LIMIT } from "../lib/protocol.mjs";

// A picture of one pixel.
const PNG = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==", "base64");

// The context of a page that has the size of the browser's own window.
const unsized = { newPage: async () => ({ evaluate: async () => ({ width: 1256, height: 633 }) }), close: async () => {} };

// The browser's protocol, which answers every command.
const openProtocolSession = async () => ({ send: async () => ({ targetInfo: { browserContextId: "context" } }), detach: async () => {} });

// A page with no page inside it: its one frame answers what the page does.
function withOwnFrameOnly(page) {
  const frame = Object.assign(Object.create(page), { childFrames: () => [], parentFrame: () => null });
  return Object.assign(page, { mainFrame: () => frame, frames: () => [frame] });
}

// A Playwright stand-in that records the calls the driver makes, in order.
function fakePlaywright({ launchError, closing = {}, launched, evaluate = () => new Promise(() => {}) } = {}) {
  const calls = [];
  const listeners = {};
  const page = withOwnFrameOnly({
    on: (event, listener) => (listeners[event] = listener),
    // By default a page whose main thread never yields: no evaluate is ever answered.
    evaluate,
    viewportSize: () => ({ width: 1280, height: 800 }),
    screenshot: async ({ clip, scale }) => {
      calls.push(scale ? ["screenshot", clip ?? null, scale] : ["screenshot", clip ?? null]);
      return PNG;
    },
    goto: async (location) => {
      calls.push(["goto", location]);
      return { status: () => 200 };
    },
    emulateMedia: async (media) => calls.push(["emulateMedia", media]),
    setViewportSize: async () => {},
  });
  const contextListeners = {};
  const context = {
    setDefaultTimeout: () => {},
    on: (event, listener) => (contextListeners[event] = listener),
    newPage: async () => {
      calls.push(["newPage"]);
      contextListeners.page?.(page);
      return page;
    },
    pages: () => [page],
    newCDPSession: openProtocolSession,
    close: async () => {},
  };
  const browser = {
    newBrowserCDPSession: openProtocolSession,
    newContext: async (options) => {
      if (options.viewport === null) return unsized;
      calls.push(["newContext", options.baseURL, options.viewport, options.colorScheme, options.deviceScaleFactor]);
      return context;
    },
    close: async () => {
      calls.push(["close"]);
      if (closing.error) throw closing.error;
    },
    isConnected: () => closing.connected ?? false,
  };
  return {
    calls,
    listeners,
    selectors: { setTestIdAttribute: (attribute) => calls.push(["setTestIdAttribute", attribute]), register: async (name) => calls.push(["register", name]) },
    chromium: {
      launch: async () => {
        if (launchError) throw launchError;
        await launched;
        return browser;
      },
    },
  };
}

async function driverWith(playwright) {
  return createDriver({ playwright, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-")) });
}

test("start sets the target's test id attribute before the first page opens", async () => {
  const playwright = fakePlaywright();
  const driver = await driverWith(playwright);

  assert.deepEqual(await driver.start({ target: { base_url: "http://127.0.0.1:4173", test_id_attribute: "data-cy" } }), { state: "running", appearance: "light" });

  const names = playwright.calls.map(([name]) => name);
  assert.deepEqual(playwright.calls[0], ["setTestIdAttribute", "data-cy"]);
  assert.ok(names.indexOf("setTestIdAttribute") < names.indexOf("newPage"));
});

test("a browser that does not close is an error naming why; one already gone is closed", async () => {
  const target = { base_url: "http://127.0.0.1:4173" };
  const stuck = await driverWith(fakePlaywright({ closing: { error: new Error("the pipe is stuck"), connected: true } }));
  await stuck.start({ target });
  await assert.rejects(stuck.stop(), (error) => error.code === "adapter_fault" && error.detail === "the browser did not close: the pipe is stuck");
  const gone = await driverWith(fakePlaywright({ closing: { error: new Error("it has been closed") } }));
  await gone.start({ target });
  assert.deepEqual(await gone.stop(), { state: "stopped" });
});

test("start opens the route a launch setting picked (start_route), else the app's root", async () => {
  const playwright = fakePlaywright();
  const driver = await driverWith(playwright);

  await driver.start({ target: { base_url: "http://app.test", start_route: "/surveys/new" } });
  await driver.start({ target: { base_url: "http://app.test" } });

  assert.deepEqual(playwright.calls.filter(([name]) => name === "goto").map(([, location]) => location), ["/surveys/new", "/"]);
});

test("start without a test id attribute reads data-testid, not the attribute of an earlier start", async () => {
  const playwright = fakePlaywright();
  const driver = await driverWith(playwright);

  await driver.start({ target: { base_url: "http://127.0.0.1:4173", test_id_attribute: "data-cy" } });
  await driver.start({ target: { base_url: "http://127.0.0.1:4173" } });

  const attributes = playwright.calls.filter(([name]) => name === "setTestIdAttribute").map(([, attribute]) => attribute);
  assert.deepEqual(attributes, ["data-cy", "data-testid"]);
});

test("a Chromium that cannot start is the host's environment fault", async () => {
  const driver = await driverWith(fakePlaywright({ launchError: new Error("Host system is missing dependencies to run browsers.") }));

  await assert.rejects(driver.start({ target: { base_url: "http://127.0.0.1:4173" } }), (error) => {
    assert.equal(error.code, "environment_fault");
    assert.match(error.detail, /missing dependencies/);
    return true;
  });
});

test("a handle the page does not know is stale and a call before start finds no app", async () => {
  const playwright = tabbedPlaywright();
  const driver = await driverWith(playwright);

  await assert.rejects(driver.read({ handle: "1.1" }), (error) => error.code === "app_crashed");
  await driver.start({ target: { base_url: "http://127.0.0.1:4173" } });
  await assert.rejects(driver.read({ handle: "7.1" }), (error) => error.code === "stale");
  await assert.rejects(driver.read({ handle: "not-a-handle" }), (error) => error.code === "not_found");
});

test("an evaluate the page never answers is a bounded timeout naming the page as not responding", async () => {
  const playwright = fakePlaywright();
  const driver = createDriver({ playwright, evidenceDirectory: await mkdtemp(join(tmpdir(), "web-playwright-")), evaluateTimeoutMs: 30 });
  await driver.start({ target: { base_url: "http://127.0.0.1:4173" } });

  await assert.rejects(driver.look({ target: "window" }), (error) => {
    assert.equal(error.code, "timeout");
    assert.match(error.detail, /not responding/);
    return true;
  });
});

test("the logs of a page that never yields are the lines it printed so far", async () => {
  const playwright = fakePlaywright();
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://127.0.0.1:4173" } });
  playwright.listeners.console({ type: () => "log", text: () => "about to hang", args: () => [{}] });

  assert.deepEqual(await driver.logs(), { entries: [{ level: "info", text: "about to hang", source: "console" }] });
});

test("look at the window is the viewport; at a crop, the part of it on the page; each says the region it shows, the screen's density and the file's size", async () => {
  // The page's density when asked for it, where it is in the window, else its tree.
  const evaluate = async (asked) => (String(asked).includes("devicePixelRatio") ? 2 : String(asked).includes("pageTop") ? { x: 0, y: 0, width: 1280, height: 3000 } : { handle: "1.1", role: "window", name: null, test_id: null, text: null, value: null, states: [], frame: { x: 0, y: 0, width: 1280, height: 800 } });
  const playwright = fakePlaywright({ evaluate });
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" }, window: { width: 1280, height: 800 } });

  const whole = await driver.look({ target: "window" });
  assert.deepEqual([whole.picture_size, whole.pixel_density], [{ width: 2560, height: 1600 }, 2]);
  assert.deepEqual(whole.frame, { x: 0, y: 0, width: 1280, height: 800 });
  const cropped = await driver.look({ target: "crop", crop: { x: 1200, y: -10, width: 200, height: 60 } });
  assert.deepEqual(cropped.picture_size, { width: 160, height: 100 });
  assert.deepEqual(cropped.frame, { x: 1200, y: 0, width: 80, height: 50 });
  assert.deepEqual(playwright.calls.filter(([name]) => name === "screenshot").map(([, clip]) => clip), [null, cropped.frame]);
  await assert.rejects(driver.look({ target: "crop", crop: { x: 1300, y: 0, width: 10, height: 10 } }), (error) => error.code === "not_found" && /x 0 to 1280 and y 0 to 3000, in px from the window's top left corner/.test(error.detail));
});

test("a point outside the window is refused with the window's size, and no mouse is moved", async () => {
  const driver = await driverWith(fakePlaywright({ evaluate: async () => null }));
  await driver.start({ target: { base_url: "http://app.test" }, window: { width: 1280, height: 800 } });
  const target = { point: { x: 100, y: 1010 } };
  for (const act of [() => driver.click({ target }), () => driver.hover({ target }), () => driver.context_menu({ target }), () => driver.type({ target, text: "a" }), () => driver.scroll({ target, by: { y: 10 } }), () => driver.drag({ from: target, to: { point: { x: 1, y: 1 } } })]) {
    await assert.rejects(act(), (error) => error.code === "not_shown" && /the point 100, 1010 is outside the window \(1280 by 800 px\), so nothing was done/.test(error.detail));
  }
});

test("a look asked for a preview has one when its picture is over 1568 pixels a side, the same shot at one pixel a CSS px; a smaller one, one at that density already, and one not asked have none", async () => {
  let density = 2;
  const evaluate = async (asked) => (String(asked).includes("devicePixelRatio") ? density : { handle: "1.1", role: "window", states: [], frame: {} });
  const playwright = fakePlaywright({ evaluate });
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "web-playwright-"));
  const driver = createDriver({ playwright, evidenceDirectory });
  const shots = () => playwright.calls.filter(([name]) => name === "screenshot").map(([, ...shot]) => shot);
  await driver.start({ target: { base_url: "http://app.test" }, window: { width: 1440, height: 900 } });

  assert.equal("preview" in (await driver.look({ target: "window" })), false);
  assert.deepEqual(shots(), [[null]]);
  const window = await driver.look({ target: "window", preview: true });
  assert.deepEqual(shots().slice(1), [[null], [null, "css"]]);
  assert.notEqual(window.preview, window.picture);
  // Each file says its own density: 72 pixels an inch, and twice that.
  const perMeter = async (name) => (await readFile(join(evidenceDirectory, name))).readUInt32BE(41);
  assert.deepEqual([await perMeter(window.preview), await perMeter(window.picture)], [2835, 5669]);

  const tall = await driver.look({ target: "crop", crop: { x: 0, y: 0, width: 10, height: 785 }, preview: true });
  assert.deepEqual(shots().slice(3), [[tall.frame], [tall.frame, "css"]]);
  const small = await driver.look({ target: "crop", crop: { x: 0, y: 0, width: 784, height: 100 }, preview: true });
  assert.equal("preview" in small, false);
  density = 1;
  await driver.resize({ width: 2000, height: 900 });
  assert.equal("preview" in (await driver.look({ target: "window", preview: true })), false);
});

test("the page opens at the size the start names, on a relaunch too; with none named, at the browser's own", async () => {
  const evaluate = async (asked) => (String(asked).includes("devicePixelRatio") ? 2 : { handle: "1.1", role: "window", states: [], frame: {} });
  const playwright = fakePlaywright({ evaluate });
  const driver = await driverWith(playwright);
  const sizes = () => playwright.calls.filter(([name]) => name === "newContext").map(([, , viewport]) => viewport);

  await driver.start({ target: { base_url: "http://app.test" }, window: { width: 1440, height: 900 } });
  await driver.relaunch();
  assert.deepEqual(sizes(), [{ width: 1440, height: 900 }, { width: 1440, height: 900 }]);

  await driver.start({ target: { base_url: "http://app.test" } });
  assert.deepEqual(sizes().at(-1), { width: 1256, height: 633 }, "Playwright's own default viewport is not used either");
  assert.deepEqual((await driver.look({ target: "window" })).frame, { x: 0, y: 0, width: 1256, height: 633 });
});

test("a stop that overtakes a start closes the browser the start launched", async () => {
  let launch;
  const playwright = fakePlaywright({ launched: new Promise((resolve) => (launch = resolve)) });
  const driver = await driverWith(playwright);

  const starting = driver.start({ target: { base_url: "http://127.0.0.1:4173" } });
  assert.deepEqual(await driver.stop(), { state: "stopped" });
  launch();

  await assert.rejects(starting, (error) => error.code === "app_crashed");
  assert.deepEqual(playwright.calls.map(([name]) => name), ["close"]);
  assert.deepEqual(await driver.status(), { state: "stopped" });
});

test("appearance emulates the colour scheme, and reduced motion when it is asked", async () => {
  const playwright = fakePlaywright();
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" } });
  assert.deepEqual(await driver.appearance({ mode: "dark" }), { mode: "dark", was: "light" });
  assert.deepEqual(await driver.appearance({ mode: "light", reduced_motion: true }), { mode: "light", was: "dark" });
  assert.deepEqual(await driver.appearance({ mode: "light", reduced_motion: false }), { mode: "light", was: "light" });
  assert.deepEqual(
    playwright.calls.filter(([name]) => name === "emulateMedia").map(([, media]) => media),
    [{ colorScheme: "dark" }, { colorScheme: "light", reducedMotion: "reduce" }, { colorScheme: "light", reducedMotion: "no-preference" }],
  );
});

test("start opens the page in the appearance asked for", async () => {
  const playwright = fakePlaywright();
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" }, appearance: "dark" });
  assert.equal(playwright.calls.find(([name]) => name === "newContext")[3], "dark");
  assert.deepEqual(await driver.appearance({ mode: "dark" }), { mode: "dark", was: "dark" });
});

test("requests answers the API requests no earlier call returned, narrowed by method and path, at most the last 500, with what a move sent", async () => {
  const playwright = fakePlaywright();
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" } });
  const request = (method, url, body = null) => ({
    resourceType: () => "fetch",
    timing: () => ({ responseEnd: 5 }),
    response: async () => ({ status: () => 200 }),
    method: () => method,
    url: () => url,
    postData: () => body,
  });
  await playwright.listeners.requestfinished(request("GET", "http://app.test/api/items?page=1"));
  await playwright.listeners.requestfinished(request("POST", "http://app.test/api/items", '{"name":"Ada"}'));
  await playwright.listeners.requestfinished(request("PUT", "http://app.test/api/items/1", "name=Ada"));
  await playwright.listeners.requestfinished(request("DELETE", "http://app.test/api/items/1"));

  assert.deepEqual(await driver.requests({ method: "post", path: "/api/items" }), {
    requests: [{ method: "POST", url: "http://app.test/api/items", status: 200, duration_ms: 5, body: { name: "Ada" } }],
    dropped: 0,
    root: 1,
  });
  assert.deepEqual((await driver.requests({ method: "put" })).requests[0].body, "name=Ada");
  assert.equal("body" in (await driver.requests({ method: "delete" })).requests[0], false);
  assert.deepEqual((await driver.requests({})).requests.map(({ method }) => method), ["GET"]);
  assert.deepEqual((await driver.requests({})).requests, []);

  for (let index = 0; index < 502; index += 1) await playwright.listeners.requestfinished(request("GET", `http://app.test/n/${index}`));
  const { requests, dropped } = await driver.requests({});
  assert.deepEqual([requests.length, dropped, requests[0].url], [500, 2, "http://app.test/n/2"]);
  await assert.rejects(driver.requests({ root: 2 }), (error) => error.code === "invalid_params");
});

// The page's own DOM classes, enough for the functions the driver evaluates in the page.
globalThis.HTMLInputElement ??= class {};
globalThis.HTMLSelectElement ??= class {};
globalThis.DataTransfer ??= class {
  constructor() {
    this.files = [];
    this.items = { add: (file) => this.files.push(file) };
  }
};
globalThis.DragEvent ??= class {
  constructor(type, init) {
    this.type = type;
    this.dataTransfer = init.dataTransfer;
  }
};

// A browser with tabs whose elements are fakes the driver's in-page functions run on: a file
// input (id 1), a drop zone (2), a select (3), a button that opens a confirm dialog (4), one
// whose confirm opens an alert when it is accepted and finds the page gone when it is dismissed (5), a
// button that opens the file picker (7) and an area that takes no files (8).
function tabbedPlaywright() {
  const calls = [];
  const contextListeners = {};
  const tabs = [];
  const dialog = { type: () => "confirm", message: () => "Delete the draft?", accept: async () => calls.push(["accept"]), dismiss: async () => calls.push(["dismiss"]) };
  const alert = {
    type: () => "alert",
    message: () => "Deleted",
    accept: async () => {
      calls.push(["accept alert"]);
      tabs[0].released?.();
    },
    dismiss: async () => calls.push(["dismiss alert"]),
  };
  // As Chromium does, the confirm's answer resolves before the page's script goes on and opens
  // the alert, and the page answers nothing while the alert is open.
  const chained = {
    type: () => "confirm",
    message: () => "Delete for good?",
    accept: async () => {
      calls.push(["accept chained"]);
      tabs[0].blocked = new Promise((opened) => setTimeout(opened, 20)).then(() => tabs[0].listeners.dialog(alert));
    },
    dismiss: async () => {
      throw new Error("Target page, context or browser has been closed");
    },
  };
  // An area's `takes`: whether it cancels a dragover, as an area that takes dropped files does.
  const area = (takes) => {
    const dom = {
      dispatched: [],
      closest: () => null,
      dispatchEvent: (event) => {
        dom.dispatched.push(event);
        return !(takes && event.type === "dragover");
      },
    };
    return dom;
  };
  const [dropZone, plainArea] = [area(true), area(false)];
  const button = { dispatched: [], closest: () => button, dispatchEvent: (event) => button.dispatched.push(event) };
  const filePicker = { setFiles: async (files) => calls.push(["setFiles", files.map((file) => [file.name, file.mimeType, file.buffer.toString()])]) };
  const select = Object.assign(new HTMLSelectElement(), { options: [{ value: "s", label: "Small" }, { value: "l", label: "Large" }] });
  const disabledButton = { getRootNode: () => ({ elementsFromPoint: () => [disabledButton] }) };
  const handleOf = (dom, extra = {}) => ({ evaluate: async (inPage, argument) => inPage(dom, argument), ...extra });
  const nodes = new Map([
    ["0.1", handleOf(Object.assign(new HTMLInputElement(), { type: "file" }), { setInputFiles: async (files) => calls.push(["setInputFiles", files.map((file) => [file.name, file.mimeType, file.buffer.toString()])]) })],
    ["0.2", handleOf(dropZone)],
    ["0.3", handleOf(select, { selectOption: async (values) => calls.push(["selectOption", values]) })],
    [
      "0.4",
      handleOf(
        {},
        {
          click: async ({ trial } = {}) => {
            calls.push([trial ? "trial click" : "click"]);
            if (trial) return undefined;
            tabs[0].listeners.dialog(dialog);
            return new Promise(() => {});
          },
        },
      ),
    ],
    [
      "0.5",
      handleOf(
        {},
        {
          click: async ({ trial } = {}) => {
            if (trial) return undefined;
            tabs[0].listeners.dialog(chained);
            return new Promise(() => {});
          },
        },
      ),
    ],
    // A disabled button, whose click Playwright waits out.
    [
      "0.6",
      handleOf(
        disabledButton,
        {
          click: async (options) => {
            calls.push(["click", options]);
            throw Object.assign(new Error("Timeout exceeded"), { name: "TimeoutError" });
          },
          boundingBox: async () => ({ x: 0, y: 0, width: 80, height: 20 }),
          isVisible: async () => true,
          isEnabled: async () => false,
        },
      ),
    ],
    [
      "0.7",
      handleOf(button, {
        click: async ({ trial } = {}) => {
          calls.push([trial ? "trial click" : "click"]);
          if (!trial) tabs[0].waiting.filechooser(filePicker);
        },
      }),
    ],
    ["0.8", handleOf(plainArea, { click: async ({ trial } = {}) => calls.push([trial ? "trial click" : "click"]) })],
  ]);

  function openTab(url) {
    const listeners = {};
    const tab = withOwnFrameOnly({
      listeners,
      address: url,
      on: (event, listener) => (listeners[event] = listener),
      waiting: {},
      waitForEvent: (event) => new Promise((answer) => (tab.waiting[event] = answer)),
      url: () => tab.address,
      title: async () => `Title of ${tab.address}`,
      goto: async (location) => {
        tab.address = location;
        return { status: () => 200 };
      },
      screenshot: async () => Buffer.from("the page"),
      evaluate: async () => {
        if (!tab.blocked) return true;
        await tab.blocked;
        tab.blocked = null;
        return new Promise((answer) => (tab.released = () => answer(true)));
      },
      evaluateHandle: async (_inPage, handle) => ({ asElement: () => (tab === tabs[0] ? nodes.get(handle) : null) ?? null }),
      bringToFront: async () => calls.push(["bringToFront", tabs.indexOf(tab)]),
      setViewportSize: async (size) => calls.push(["setViewportSize", tabs.indexOf(tab), size]),
      emulateMedia: async (media) => calls.push(["emulateMedia", tabs.indexOf(tab), media]),
      waitForLoadState: async () => {},
      close: async () => tabs.splice(tabs.indexOf(tab), 1),
    });
    tabs.push(tab);
    contextListeners.page?.(tab);
    return tab;
  }

  const context = { setDefaultTimeout: () => {}, newCDPSession: openProtocolSession, on: (event, listener) => (contextListeners[event] = listener), newPage: async () => openTab("about:blank"), pages: () => [...tabs], close: async () => {} };
  const browser = { newBrowserCDPSession: openProtocolSession, newContext: async ({ viewport }) => (viewport === null ? unsized : context), close: async () => {} };
  return { calls, tabs, dropZone, plainArea, button, openTab, selectors: { setTestIdAttribute: () => {}, register: async () => {} }, chromium: { launch: async () => browser } };
}

async function startedTabbed() {
  const playwright = tabbedPlaywright();
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" } });
  return { playwright, driver };
}

const base64 = (text) => Buffer.from(text).toString("base64");

test("upload gives the files to a file input, or drops them onto a drop zone", async () => {
  const { playwright, driver } = await startedTabbed();

  const files = [{ name: "rows.csv", content_base64: base64("a,b\n"), mime_type: "text/csv" }, { name: "notes.txt", content_base64: base64("hello") }];
  assert.deepEqual(await driver.upload({ target: { handle: "0.1" }, files }), { uploaded: [{ name: "rows.csv", size: 4 }, { name: "notes.txt", size: 5 }] });
  assert.deepEqual(playwright.calls.at(-1), ["setInputFiles", [["rows.csv", "text/csv", "a,b\n"], ["notes.txt", "application/octet-stream", "hello"]]]);

  assert.deepEqual(await driver.upload({ target: { handle: "0.2" }, files: [files[1]] }), { uploaded: [{ name: "notes.txt", size: 5 }] });
  assert.deepEqual(playwright.dropZone.dispatched.map((event) => event.type), ["dragenter", "dragover", "drop"]);
  const [dropped] = playwright.dropZone.dispatched.at(-1).dataTransfer.files;
  assert.equal(dropped.name, "notes.txt");
  assert.equal(await dropped.text(), "hello");
});

test("upload picks the files in the file picker a button opens, and drops nothing onto it", async () => {
  const { playwright, driver } = await startedTabbed();
  const files = [{ name: "photo.jpg", content_base64: base64("jpeg"), mime_type: "image/jpeg" }];

  assert.deepEqual(await driver.upload({ target: { handle: "0.7" }, files }), { uploaded: [{ name: "photo.jpg", size: 4 }] });
  assert.deepEqual(playwright.calls.slice(-2), [["click"], ["setFiles", [["photo.jpg", "image/jpeg", "jpeg"]]]]);
  assert.deepEqual(playwright.button.dispatched, []);
});

test("upload to an element that takes no file and opens no file picker says the app got none", async () => {
  const { playwright, driver } = await startedTabbed();
  const files = [{ name: "photo.jpg", content_base64: base64("jpeg") }];

  await assert.rejects(driver.upload({ target: { handle: "0.8" }, files }), (error) => error.code === "not_shown" && /opened no file picker/.test(error.detail));
  assert.deepEqual(playwright.plainArea.dispatched.map((event) => event.type), ["dragenter", "dragover", "dragleave"]);
  assert.deepEqual(playwright.calls.at(-1), ["click"]);
});

test("upload refuses a point, a name that is not a file's and a file over 1 MB", async () => {
  const { driver } = await startedTabbed();
  const file = { name: "a.txt", content_base64: base64("a") };

  await assert.rejects(driver.upload({ target: { point: { x: 1, y: 1 } }, files: [file] }), (error) => error.code === "invalid_params");
  await assert.rejects(driver.upload({ target: { handle: "0.1" }, files: [{ ...file, name: "../a.txt" }] }), (error) => error.code === "invalid_params");
  const large = Buffer.alloc(1024 * 1024 + 1).toString("base64");
  await assert.rejects(driver.upload({ target: { handle: "0.1" }, files: [{ ...file, content_base64: large }] }), (error) => error.code === "invalid_params" && /1048577 bytes/.test(error.detail));
});

test("select chooses options by value or label, answering their values; an option it lacks is not_found", async () => {
  const { playwright, driver } = await startedTabbed();

  assert.deepEqual(await driver.select({ target: { handle: "0.3" }, values: ["Large"] }), { selected: ["l"] });
  assert.deepEqual(playwright.calls.at(-1), ["selectOption", ["l"]]);
  assert.deepEqual(await driver.select({ target: { handle: "0.3" }, values: ["s"] }), { selected: ["s"] });
  await assert.rejects(driver.select({ target: { handle: "0.3" }, values: ["Huge"] }), (error) => error.code === "not_found" && /Huge/.test(error.detail));
  await assert.rejects(driver.select({ target: { handle: "0.1" }, values: ["s"] }), (error) => error.code === "not_found" && /not a select/.test(error.detail));
});

test("a click Playwright finds impossible is refused from the element's own state, and only tried", async () => {
  const { playwright, driver } = await startedTabbed();
  await assert.rejects(driver.click({ target: { handle: "0.6" } }), (error) => error.code === "not_shown" && /^0\.6 is disabled, so nothing was clicked/.test(error.detail));
  const clicks = playwright.calls.filter(([call]) => call === "click");
  assert.deepEqual(clicks, [["click", { trial: true, timeout: 1000 }]]);
});

test("a click that opens a dialog answers at once; the page is refused until the dialog is answered", async () => {
  const { playwright, driver } = await startedTabbed();
  await assert.rejects(driver.dialog({}), (error) => error.code === "not_found");

  assert.deepEqual(await driver.click({ target: { handle: "0.4" } }), { changed: true });
  await assert.rejects(driver.read({ handle: "0.1" }), (error) => error.code === "invalid_params" && /confirm dialog is open/.test(error.detail));
  assert.deepEqual(await driver.status(), { state: "running" });

  assert.deepEqual(await driver.dialog({}), { type: "confirm", message: "Delete the draft?" });
  assert.deepEqual(await driver.dialog({ accept: true }), { type: "confirm", message: "Delete the draft?", handled: "accepted" });
  assert.deepEqual(playwright.calls.at(-1), ["accept"]);
  await assert.rejects(driver.dialog({ accept: false }), (error) => error.code === "not_found");

  await driver.click({ target: { handle: "0.4" } });
  assert.deepEqual(await driver.dialog({ accept: false }), { type: "confirm", message: "Delete the draft?", handled: "dismissed" });
  assert.deepEqual(playwright.calls.at(-1), ["dismiss"]);
});

test("a dialog the answer to another opens stays open to be answered; a page gone mid-answer leaves no dialog", async () => {
  const { playwright, driver } = await startedTabbed();
  await driver.click({ target: { handle: "0.5" } });
  assert.deepEqual(await driver.dialog({ accept: true }), { type: "confirm", message: "Delete for good?", handled: "accepted" });
  assert.deepEqual(await driver.dialog({}), { type: "alert", message: "Deleted" });
  assert.deepEqual(await driver.dialog({ accept: true }), { type: "alert", message: "Deleted", handled: "accepted" });
  assert.deepEqual(playwright.calls.slice(-2), [["accept chained"], ["accept alert"]]);

  await driver.click({ target: { handle: "0.5" } });
  await assert.rejects(driver.dialog({ accept: false }), /has been closed/);
  await assert.rejects(driver.dialog({}), (error) => error.code === "not_found");
});

test("tabs lists the tab a link opened, selects it as a new view, and closes it back to the last", async () => {
  const { playwright, driver } = await startedTabbed();
  await driver.resize({ width: 1440, height: 900 });
  await driver.appearance({ mode: "dark" });
  playwright.openTab("http://app.test/other");

  const listed = await driver.tabs({});
  assert.deepEqual(listed.tabs.map(({ index, url, current }) => [index, url, current]), [[0, "/", true], [1, "http://app.test/other", false]]);
  assert.equal(listed.tabs[1].title, "Title of http://app.test/other");

  const selected = await driver.tabs({ action: "select", index: 1 });
  assert.deepEqual(selected.tabs.map(({ current }) => current), [false, true]);
  // The tab takes the window's size and appearance.
  assert.deepEqual(playwright.calls.slice(-3), [["bringToFront", 1], ["setViewportSize", 1, { width: 1440, height: 900 }], ["emulateMedia", 1, { colorScheme: "dark" }]]);
  await assert.rejects(driver.read({ handle: "0.1" }), (error) => error.code === "stale");

  const closed = await driver.tabs({ action: "close" });
  assert.deepEqual(closed.tabs.map(({ url, current }) => [url, current]), [["/", true]]);
  await assert.rejects(driver.tabs({ action: "close" }), (error) => error.code === "invalid_params" && /last tab/.test(error.detail));
  await assert.rejects(driver.tabs({ action: "select", index: 4 }), (error) => error.code === "not_found");

  const opened = await driver.tabs({ action: "new", url: "/other" });
  assert.deepEqual(opened.tabs.map(({ url, current }) => [url, current]), [["/", false], ["/other", true]]);
  await assert.rejects(driver.tabs({ action: "new" }), (error) => error.code === "invalid_params");
});

// A tab whose document is its root element alone, read by the page model itself: `shows` puts another document in it.
function documentsPlaywright() {
  const listeners = [];
  let shown;
  const inShown = (read) => {
    const outside = { window: globalThis.window, document: globalThis.document };
    Object.assign(globalThis, { window: shown.window, document: shown.document });
    try {
      return read(shown.root);
    } finally {
      Object.assign(globalThis, outside);
    }
  };
  const nodeOf = (root) => ({ evaluate: async (inPage, args) => inShown(() => inPage(root, args)) });
  const page = withOwnFrameOnly({
    on: (event, listener) => listeners.push([event, listener]),
    url: () => "http://app.test/",
    title: async () => "App",
    goto: async () => ({ status: () => 200 }),
    evaluate: async () => true,
    evaluateHandle: async (inPage, handle) => {
      const node = inShown(() => inPage(handle));
      return { asElement: () => (node ? nodeOf(node) : null) };
    },
    locator: () => ({ evaluateAll: async (inPage, args) => inShown((root) => inPage([root], args)) }),
  });
  const context = { setDefaultTimeout: () => {}, newCDPSession: openProtocolSession, on: (_event, listener) => listener(page), newPage: async () => page, pages: () => [page], close: async () => {} };
  const browser = { newBrowserCDPSession: openProtocolSession, newContext: async ({ viewport }) => (viewport === null ? unsized : context), close: async () => {} };
  const shows = () => {
    const root = { isConnected: true };
    shown = { root, window: { innerWidth: 800, innerHeight: 600 }, document: { title: "App", documentElement: root } };
    return shown;
  };
  shows();
  const navigated = () => listeners.filter(([event]) => event === "framenavigated").forEach(([, listener]) => listener(page.mainFrame()));
  return { shows, navigated, page, selectors: { setTestIdAttribute: () => {}, register: async () => {} }, chromium: { launch: async () => browser } };
}

test("a handle is good while its element is in the page, whatever its address does, and names nothing in another document", async () => {
  const playwright = documentsPlaywright();
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" } });
  const shown = async () => (await driver.find({ role: "window" })).elements[0].handle;
  const isStale = (error) => error.code === "stale" && /is no longer in the view; find the element again/.test(error.detail);

  const first = await shown();
  playwright.navigated();
  assert.equal((await driver.read({ handle: first })).element.handle, first, "the address changed and the document stayed");
  assert.equal(await shown(), first);

  playwright.shows();
  playwright.navigated();
  await assert.rejects(driver.read({ handle: first }), isStale);
  const second = await shown();
  assert.notEqual(second, first, "the new document's first element never takes the old one's handle");
  await assert.rejects(driver.read({ handle: first }), isStale);

  const { root } = playwright.shows();
  const third = await shown();
  root.isConnected = false;
  await assert.rejects(driver.read({ handle: third }), isStale);
});

// A page whose queries are Playwright's own: each getBy call builds a locator answering the
// elements the test gives its query (an or answers either's, an and both's), and a find's locator
// describes them in the page in one call, recorded with the query it was built from.
function queriedPlaywright(answers) {
  const queries = [];
  const evaluated = [];
  const locator = (written, matches = () => answers[written] ?? []) => ({
    written,
    matches,
    or: (other) => locator(`${written} | ${other.written}`, () => [...new Set([...matches(), ...other.matches()])]),
    and: (other) => locator(`${written} & ${other.written}`, () => matches().filter((each) => other.matches().includes(each))),
    filter: () => locator(`${written} filtered`, matches),
    count: async () => matches().length,
    evaluateAll: async (_inPage, args) => {
      queries.push(written);
      evaluated.push(args.mode);
      const found = matches();
      return { elements: args.limit === null ? found : found.slice(0, args.limit), matched: found.length };
    },
  });
  const scoped = (prefix) => ({
    getByTestId: (id) => locator(`${prefix}testId(${id})`),
    getByRole: (role, options = {}) => locator(`${prefix}role(${role}${options.name ? `, ${options.name}${options.exact ? "" : " in part"}` : ""})`),
    getByLabel: (label) => locator(`${prefix}label(${label})`),
    getByTitle: (title) => locator(`${prefix}title(${title})`),
  });
  const page = withOwnFrameOnly({
    on: () => {},
    goto: async () => ({ status: () => 200 }),
    evaluate: async () => {
      throw new Error("a find never reads the page model");
    },
    evaluateHandle: async (_inPage, handle) => ({ asElement: () => (answers[`symphony-element=${handle}`] ? { ownerFrame: async () => page.mainFrame() } : null) }),
    ...scoped(""),
    locator: (selector) => ({ ...locator(selector), ...scoped(`${selector} > `), locator: (inner) => locator(`${selector} > ${inner}`) }),
  });
  const context = { setDefaultTimeout: () => {}, newCDPSession: openProtocolSession, on: (_event, listener) => listener(page), newPage: async () => page, pages: () => [page], close: async () => {} };
  const browser = { newBrowserCDPSession: openProtocolSession, newContext: async ({ viewport }) => (viewport === null ? unsized : context), close: async () => {} };
  return { page, queries, evaluated, selectors: { setTestIdAttribute: () => {}, register: async () => {} }, chromium: { launch: async () => browser } };
}

const save = { role: "button", name: "Save", test_id: "save", text: "Save", value: null, states: ["enabled", "visible"], frame: { x: 0, y: 0, width: 10, height: 10 }, handle: "0.4" };

test("a find describes the first FIND_LIMIT elements its query matched, and says more matched", async () => {
  const lines = Array.from({ length: FIND_LIMIT + 5 }, (_, index) => ({ ...save, role: "text", name: null, text: `Line ${index}`, handle: `0.${100 + index}` }));
  const playwright = queriedPlaywright({ "role(paragraph)": lines, "testId(save)": [save] });
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" } });

  const found = await driver.find({ role: "text" });
  assert.deepEqual([found.elements.length, found.more, found.elements[0].text], [FIND_LIMIT, true, "Line 0"]);
  assert.equal(playwright.queries.length, 1, "one call describes them");
  assert.equal((await driver.find({ test_id: "save" })).more, undefined);
});

test("find is Playwright's own query, from the page or from the element it is found within, and never reads the page", async () => {
  const playwright = queriedPlaywright({
    "testId(save)": [save],
    "role(button, Save)": [save],
    ":root": [{ ...save, role: "window", name: "App", handle: "0.1" }],
    "symphony-element=0.9": [{}],
    "symphony-element=0.9 > role(button, Save)": [save],
  });
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" } });

  assert.deepEqual((await driver.find({ test_id: "save" })).elements.map(({ name, handle }) => [name, handle]), [["Save", "0.4"]]);
  assert.equal((await driver.find({ role: "button", name: "Save" })).elements[0].handle, "0.4");
  assert.equal((await driver.find({ role: "button", name: "Save", within: "0.9" })).elements[0].handle, "0.4");
  assert.deepEqual(playwright.queries.map((query) => query.split(" | ")[0]), ["testId(save)", "role(button, Save)", "symphony-element=0.9 > role(button, Save)"]);
  assert.deepEqual(new Set(playwright.evaluated), new Set(["describe_all"]), "a find's elements are described in one call");

  await assert.rejects(driver.find({ role: "button", name: "save" }), (error) => error.code === "not_found" && /"name":"save"/.test(error.detail));
  assert.equal((await driver.find({ role: "window", name: "App" })).elements[0].handle, "0.1");
  await assert.rejects(driver.find({ role: "window", name: "Other" }), (error) => error.code === "not_found");
  await assert.rejects(driver.find({ name: "Save", within: "0.8" }), (error) => error.code === "stale" && /0.8 is no longer in the view/.test(error.detail));
  await assert.rejects(driver.find({ name: "Save", within: "3.9" }), (error) => error.code === "stale");
});

test("a text no element has is looked for in the names, the whole one before a part, and never beside a name or as a whole text", async () => {
  const row = (name, id) => ({ ...save, role: "row", name, test_id: null, text: null, handle: `0.${id}` });
  const playwright = queriedPlaywright({
    "role(row, Amostra)": [row("Amostra", 1)],
    "role(row, Amostra in part)": [row("Amostra", 1), row("Amostra: obras", 2)],
    "role(row, obras in part)": [row("Amostra: obras", 2)],
  });
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" } });
  const names = async (fields) => (await driver.find({ role: "row", ...fields })).elements.map((each) => each.name);

  assert.deepEqual(await names({ text: "Amostra" }), ["Amostra"]);
  assert.deepEqual(await names({ text: "obras" }), ["Amostra: obras"]);
  for (const fields of [{ text: "licenc" }, { text: "Amostra", whole_text_only: true }, { text: "obras", name: "Amostra" }, { text: " " }]) await assert.rejects(names(fields), (error) => error.code === "not_found");
});

// A Playwright stand-in whose pages are a Storybook's: each story drawn, but for the one that fails.
function storybookPlaywright(calls, onGoto) {
  const newPage = () => withOwnFrameOnly({
    on: () => {},
    evaluate: async () => null,
    viewportSize: () => ({ width: 1440, height: 900 }),
    setViewportSize: async (size) => calls.push(["size", size]),
    screenshot: async (options) => {
      calls.push(["screenshot", options.fullPage ?? false, options.animations]);
      return PNG;
    },
    goto: async function (location) {
      calls.push(["goto", location]);
      this.shows = location;
      await onGoto();
      return { status: () => 200 };
    },
    emulateMedia: async (media) => calls.push(["appearance", media.colorScheme]),
    waitForFunction: async function () {
      return { jsonValue: async () => (this.shows.includes("broken") ? { error: "it threw" } : { drawn: true }) };
    },
  });
  const context = { setDefaultTimeout: () => {}, newCDPSession: openProtocolSession, on: () => {}, newPage: async () => newPage(), close: async () => calls.push(["closed"]) };
  const browser = {
    newBrowserCDPSession: openProtocolSession,
    newContext: async (options) => {
      if (options.viewport === null) return unsized;
      calls.push(["newContext", options.viewport, options.deviceScaleFactor, options.colorScheme]);
      return context;
    },
    close: async () => {},
    isConnected: () => true,
  };
  return { selectors: { setTestIdAttribute: () => {}, register: async () => {} }, chromium: { launch: async () => browser } };
}

async function storybookDriver(calls, { onGoto = async () => {}, ...options } = {}) {
  const index = { "button--default": { id: "button--default", type: "story" }, "button--broken": { id: "button--broken", type: "story" } };
  const evidenceDirectory = await mkdtemp(join(tmpdir(), "web-playwright-"));
  const fetchPage = async () => ({ ok: true, json: async () => ({ entries: index }) });
  let started = false;
  const playwright = storybookPlaywright(calls, async () => started && (await onGoto()));
  const driver = createDriver({ playwright, evidenceDirectory, fetchPage, ...options });
  const catalog = { kind: "storybook", launch_arguments: [], url_template: "http://site.test/iframe.html?id={component}--{state}" };
  await driver.start({ target: { base_url: "http://site.test", catalog } });
  calls.length = 0;
  started = true;
  return { driver, evidenceDirectory };
}

test("a catalog entry opens at the size and in the appearance its call names, once its story drew", async () => {
  const calls = [];
  const { driver } = await storybookDriver(calls);
  assert.deepEqual(await driver.open({ component: "button", state: "default", window: { width: 390, height: 844 }, appearance: "dark" }), {});
  assert.deepEqual(calls, [["size", { width: 390, height: 844 }], ["appearance", "dark"], ["goto", "http://site.test/iframe.html?id=button--default"]]);

  await assert.rejects(driver.open({ component: "button", state: "gone", appearance: "light" }), { code: "not_found" });
  await assert.rejects(driver.open({ component: "button", state: "broken", appearance: "light" }), { code: "adapter_fault" });
});

test("each entry of a list is drawn in a browser window of its own of the width asked, and answered with its picture or why it has none", async () => {
  const calls = [];
  const { driver, evidenceDirectory } = await storybookDriver(calls);
  const entry = (state, appearance) => ({ component: "button", state, appearance });
  const { drawn } = await driver.catalog_draw({ width: 600, entries: [entry("default", "light"), entry("gone", "light"), entry("broken", "light"), entry("default", "dark")] });

  assert.deepEqual(drawn.map(({ pictures, error }) => pictures?.length ?? error.code), [1, "not_found", "adapter_fault", 1]);
  assert.match(drawn[2].error.detail, /it threw/);
  assert.equal((await readFile(join(evidenceDirectory, drawn[0].pictures[0]))).toString("latin1", 37, 41), "pHYs");
  // At twice the pixels, with none of the app's tabs touched; an entry the catalog does not have opens none.
  const window = (appearance) => ["newContext", { width: 600, height: 900 }, 2, appearance];
  assert.deepEqual(calls.filter(([name]) => name === "newContext"), [window("light"), window("light"), window("dark")]);
  assert.equal(calls.filter(([name]) => name === "closed").length, 3);
  assert.deepEqual(calls.filter(([name]) => name === "screenshot"), [["screenshot", true, "disabled"], ["screenshot", true, "disabled"]]);
  assert.equal(calls.some(([name]) => name === "size" || name === "appearance"), false);
});

test("as many entries are drawn at once as the run has cores, and answered in the order asked", async () => {
  let [open, most] = [0, 0];
  const waiting = [];
  // Each page loads once two are loading, the later one first.
  const onGoto = async () => {
    most = Math.max(most, (open += 1));
    await new Promise((loaded) => (waiting.push(loaded), waiting.length === 2 && waiting.splice(0).reverse().forEach((load) => load())));
    open -= 1;
  };
  const { driver } = await storybookDriver([], { drawnAtOnce: 2, onGoto });
  const entries = ["default", "broken", "default", "broken"].map((state) => ({ component: "button", state, appearance: "light" }));
  const { drawn } = await driver.catalog_draw({ width: 600, entries });
  assert.deepEqual(drawn.map((entry) => Object.keys(entry)[0]), ["pictures", "error", "pictures", "error"]);
  assert.equal(most, 2);
});

test("a drawing Symphony gave up on starts no other entry, and its windows are closed", async () => {
  const calls = [];
  const signal = { aborted: false };
  const { driver } = await storybookDriver(calls, { drawnAtOnce: 1, onGoto: async () => (signal.aborted = true) });
  const entries = ["default", "broken"].map((state) => ({ component: "button", state, appearance: "light" }));
  await assert.rejects(driver.catalog_draw({ width: 600, entries }, { signal }), (error) => error.code === "timeout" && /after 1 of 2 entries/.test(error.detail));
  assert.equal(calls.filter(([name]) => name === "goto").length, 1);
  assert.deepEqual(calls.at(-1), ["closed"]);
});

test("an entry whose page does not load is answered with why", async () => {
  const onGoto = async () => {
    throw new Error("net::ERR_CONNECTION_REFUSED");
  };
  const { driver } = await storybookDriver([], { onGoto });
  const { drawn } = await driver.catalog_draw({ width: 600, entries: [{ component: "button", state: "default", appearance: "light" }] });
  assert.equal(drawn[0].error.detail, "http://site.test/iframe.html?id=button--default did not open: net::ERR_CONNECTION_REFUSED");
});

test("a key answers the element that has the focus after it, null when none has, and nothing the page does not say", async () => {
  const answers = { "*:focus": [{ ...save, role: "group", name: null, handle: "0.3" }, save] };
  const playwright = queriedPlaywright(answers);
  const pressed = [];
  Object.assign(playwright.page, { keyboard: { press: async (key) => pressed.push(key) }, screenshot: async () => PNG });
  const driver = await driverWith(playwright);
  await driver.start({ target: { base_url: "http://app.test" } });
  assert.equal((await driver.key({ key: "Tab" })).focused, save, "in a shadow tree the innermost element has it");
  answers["*:focus"] = [];
  assert.equal((await driver.key({ key: "Tab" })).focused, null);
  playwright.page.locator = () => ({ evaluateAll: async () => { throw new Error("Execution context was destroyed"); } });
  assert.ok(!("focused" in (await driver.key({ key: "Enter" }))));
  assert.deepEqual(pressed, ["Tab", "Tab", "Enter"]);
});
