import assert from "node:assert/strict";
import { test } from "node:test";
import { ARIA_ROLES, elementEngine, elementLocator, locatorOf } from "../lib/locators.mjs";

// A Playwright scope that answers each query with the query written out, so a test reads the
// locator the fields became.
function recordingScope(prefix = "page") {
  const locator = (written) => ({
    written,
    or: (other) => locator(`(${written} | ${other.written})`),
    and: (other) => locator(`(${written} & ${other.written})`),
    filter: ({ hasText }) => locator(`${written}[text ${hasText}]`),
  });
  return {
    getByRole: (role, options = {}) => locator(options.name === undefined ? `${prefix}.role(${role})` : `${prefix}.role(${role}, ${options.name}${options.exact ? " exact" : ""})`),
    getByText: (text, options = {}) => locator(`${prefix}.text(${text}${options.exact ? " exact" : ""})`),
    getByTestId: (id) => locator(`${prefix}.testId(${id})`),
    locator: (selector) => locator(`${prefix}.locator(${selector})`),
  };
}

test("a role and a name become getByRole for each ARIA role, matching the name exactly", () => {
  const scope = recordingScope();
  assert.equal(locatorOf(scope, { role: "button", name: "Save" }).written, "page.role(button, Save exact)");
  assert.equal(locatorOf(scope, { role: "textbox" }).written, "(page.role(textbox) | page.role(searchbox))");
  assert.equal(locatorOf(scope, { role: "window" }), null);
});

test("a name alone is any ARIA role with that name; a list item is also named by its whole text", () => {
  const written = locatorOf(recordingScope(), { name: "Item 30" }).written;
  for (const role of Object.values(ARIA_ROLES).flat()) assert.ok(written.includes(`page.role(${role}, Item 30 exact)`), role);
  assert.ok(written.includes("page.role(listitem)[text /^\\s*Item\\s+30\\s*$/]"));
});

test("a test id is getByTestId, a text alone getByText exact, and the fields of one find all hold", () => {
  const scope = recordingScope();
  assert.equal(locatorOf(scope, { test_id: "save" }).written, "page.testId(save)");
  assert.equal(locatorOf(scope, { text: "Ready" }).written, "page.text(Ready exact)");
  assert.equal(locatorOf(scope, { role: "button", name: "Save", test_id: "save" }).written, "(page.role(button, Save exact) & page.testId(save))");
  assert.equal(locatorOf(scope, { role: "button", text: "a.b" }).written, "page.role(button)[text /^\\s*a\\.b\\s*$/]");
  assert.equal(locatorOf(scope, {}).written, "page.locator(*)");
});

test("a text of role text is also a text with no ARIA role of its own, as a span is", () => {
  const written = locatorOf(recordingScope(), { role: "text", text: "Ready" }).written;
  assert.ok(written.includes("page.text(Ready exact)"));
  assert.ok(written.includes("page.role(paragraph)"));
});

test("the element engine resolves a page id to its element while it is in the page, under the root", () => {
  const inside = { isConnected: true };
  const gone = { isConnected: false };
  const root = { contains: (node) => node === inside };
  globalThis.window = { __symphonyElements: { elements: new Map([[1, inside], [2, gone]]) } };
  globalThis.document = {};
  try {
    const engine = elementEngine();
    assert.equal(engine.query(root, "1"), inside);
    assert.deepEqual(engine.queryAll(root, "2"), []);
    assert.deepEqual(engine.queryAll(globalThis.document, "1"), [inside]);
    assert.deepEqual(engine.queryAll({ contains: () => false }, "1"), []);
  } finally {
    delete globalThis.window;
    delete globalThis.document;
  }
  assert.equal(elementLocator(recordingScope(), 7).written, "page.locator(symphony-element=7)");
});
