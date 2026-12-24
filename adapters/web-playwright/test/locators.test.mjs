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
    filter: ({ hasText, visible }) => locator(visible === undefined ? `${written}[text ${hasText}]` : `${written}[${visible ? "visible" : "not visible"}]`),
  });
  const exact = (options) => (options.exact ? " exact" : "");
  return {
    getByRole: (role, options = {}) => locator(`${prefix}.role(${role}${options.name === undefined ? "" : `, ${options.name}${exact(options)}`}${options.includeHidden ? ", hidden" : ""})`),
    getByText: (text, options = {}) => locator(`${prefix}.text(${text}${exact(options)})`),
    getByLabel: (text, options = {}) => locator(`${prefix}.label(${text}${exact(options)})`),
    getByTitle: (text, options = {}) => locator(`${prefix}.title(${text}${exact(options)})`),
    getByTestId: (id) => locator(`${prefix}.testId(${id})`),
    locator: (selector) => locator(`${prefix}.locator(${selector})`),
  };
}

const HOME = '(page.role(link, Home exact) | (page.role(link, Home exact, hidden)[not visible] | (page.role(link, Home exact, hidden) & page.locator(:is([aria-hidden="true"], [aria-hidden="true"] *)))))';

test("a role and a name become getByRole for each ARIA role, hidden elements included, matching the name exactly", () => {
  const scope = recordingScope();
  assert.equal(locatorOf(scope, { role: "link", name: "Home" }).written, HOME, "a shown element named without includeHidden, a hidden one with it");
  const textbox = locatorOf(scope, { role: "textbox" }).written;
  for (const role of ["textbox", "searchbox", "spinbutton"]) assert.ok(textbox.includes(`page.role(${role}, hidden)`), role);
  assert.equal(locatorOf(scope, { role: "window" }).written, "page.locator(:root)");
});

test("a role look gives elements no ARIA role stands for is also their XPath, named by label or title", () => {
  const scope = recordingScope();
  const button = locatorOf(scope, { role: "button", name: "Save" }).written;
  assert.ok(button.includes("page.role(button, Save exact)"));
  assert.ok(button.includes("(page.locator(xpath=.//summary[not(@role)]) & (page.label(Save exact) | page.title(Save exact)))"));
  assert.ok(locatorOf(scope, { role: "textbox" }).written.includes("page.locator(xpath=.//*[@contenteditable"));
  assert.ok(!locatorOf(scope, { role: "group" }).written.includes("[@data-testid]"), "with no test id attribute, no test id group");
  assert.ok(locatorOf(scope, { role: "group" }, { testIdAttribute: "data-testid" }).written.includes("[@data-testid][not(text()[normalize-space()])]"));
  assert.ok(locatorOf(scope, { role: "text", text: "Ready" }).written.includes("][text()[normalize-space()]])"));
});

test("a name alone is any ARIA role with that name; a list item is also named by its whole text", () => {
  const written = locatorOf(recordingScope(), { name: "Item 30" }).written;
  for (const role of Object.values(ARIA_ROLES).flat()) assert.ok(written.includes(`page.role(${role}, Item 30 exact)`) && written.includes(`page.role(${role}, Item 30 exact, hidden)[not visible]`), role);
  assert.ok(written.includes("page.role(listitem, hidden)[text /^\\s*Item\\s+30\\s*$/]"));
});

test("a test id is getByTestId, a text alone getByText exact, and the fields of one find all hold", () => {
  const scope = recordingScope();
  assert.equal(locatorOf(scope, { test_id: "save" }).written, "page.testId(save)");
  assert.equal(locatorOf(scope, { text: "Ready" }).written, "page.text(Ready exact)");
  assert.equal(locatorOf(scope, { role: "link", name: "Home", test_id: "home" }).written, `(${HOME} & page.testId(home))`);
  assert.ok(locatorOf(scope, { role: "link", text: "a.b" }).written.endsWith("[text /^\\s*a\\.b\\s*$/]"));
  assert.equal(locatorOf(scope, {}).written, "page.locator(*)");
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
