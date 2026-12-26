import assert from "node:assert/strict";
import { test } from "node:test";
import { ARIA_ROLES, elementEngine, elementLocator, locatorOf } from "../lib/locators.mjs";
import { TEXT_ENGINE_NAME, textLocator } from "../lib/text_engine.mjs";

// A Playwright scope that answers each query with the query written out, so a test reads the
// locator the fields became.
function recordingScope(prefix = "page") {
  const locator = (written) => ({
    written,
    or: (other) => locator(`(${written} | ${other.written})`),
    and: (other) => locator(`(${written} & ${other.written})`),
    filter: ({ visible }) => locator(`${written}[${visible ? "visible" : "not visible"}]`),
  });
  const exact = (options) => (options.exact ? " exact" : "");
  return {
    getByRole: (role, options = {}) => locator(`${prefix}.role(${role}${options.name === undefined ? "" : `, ${options.name}${exact(options)}`}${options.includeHidden ? ", hidden" : ""})`),
    getByLabel: (text, options = {}) => locator(`${prefix}.label(${text}${exact(options)})`),
    getByTitle: (text, options = {}) => locator(`${prefix}.title(${text}${exact(options)})`),
    getByTestId: (id) => locator(`${prefix}.testId(${id})`),
    locator: (selector) => locator(selector.startsWith(`${TEXT_ENGINE_NAME}=`) ? `${prefix}.${said(selector)}` : `${prefix}.locator(${selector})`),
  };
}

// A text engine's selector, as the text it asks for.
function said(selector) {
  const { text, innermost, containing } = JSON.parse(decodeURIComponent(selector.slice(TEXT_ENGINE_NAME.length + 1)));
  return `text(${text}${innermost ? " innermost" : ""}${containing ? " containing" : ""})`;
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
  assert.ok(written.includes("(page.role(listitem, hidden) & page.text(Item 30))"));
});

test("a part of a name is one the element's own contains, in any case, wherever a whole name is asked", () => {
  const written = locatorOf(recordingScope(), { name: "Item" }, { testIdAttribute: "data-testid", partOfName: true }).written;
  for (const role of Object.values(ARIA_ROLES).flat()) assert.ok(written.includes(`page.role(${role}, Item)`) && written.includes(`page.role(${role}, Item, hidden)[not visible]`), role);
  assert.ok(written.includes("(page.role(listitem, hidden) & page.text(Item containing))"));
  assert.ok(written.includes("(page.label(Item) | page.title(Item))"));
  assert.ok(written.includes("(page.locator(xpath=.//summary[not(@role)]) & page.text(Item containing))"));
  assert.ok(!written.includes("exact"));
});

test("a test id is getByTestId, a text alone the innermost elements that contain it, and the fields of one find all hold", () => {
  const scope = recordingScope();
  assert.equal(locatorOf(scope, { test_id: "save" }).written, "page.testId(save)");
  assert.equal(locatorOf(scope, { text: "Ready" }).written, "page.text(Ready innermost containing)");
  assert.equal(locatorOf(scope, { text: "Ready", whole_text_only: true }).written, "page.text(Ready innermost)");
  assert.equal(locatorOf(scope, { test_id: "status", text: "Ready" }).written, "(page.testId(status) & page.text(Ready containing))", "the text last, whose order the find's is");
  assert.ok(locatorOf(scope, { role: "group", text: "Ready" }).written.endsWith(" & page.text(Ready))"), "a role with no text contains none");
  assert.equal(locatorOf(scope, { role: "link", name: "Home", test_id: "home" }).written, `(${HOME} & page.testId(home))`);
  assert.ok(locatorOf(scope, { role: "link", text: "a.b" }).written.endsWith(" & page.text(a.b containing))"));
  assert.ok(!textLocator({ locator: (selector) => selector }, `it's "a" >> b`).slice(TEXT_ENGINE_NAME.length + 1).match(/['"> ]/), "nothing in it splits the selector");
  assert.equal(locatorOf(scope, {}).written, "page.locator(*)");
});

test("the element engine resolves a handle to its element while it is in the page, under the root", () => {
  const inside = { isConnected: true };
  const gone = { isConnected: false };
  const root = { contains: (node) => node === inside };
  globalThis.window = { __symphonyElements: { elements: new Map([["3.1", inside], ["3.2", gone]]) } };
  globalThis.document = {};
  try {
    const engine = elementEngine();
    assert.equal(engine.query(root, "3.1"), inside);
    assert.deepEqual(engine.queryAll(root, "3.2"), []);
    assert.deepEqual(engine.queryAll(globalThis.document, "3.1"), [inside]);
    assert.deepEqual(engine.queryAll({ contains: () => false }, "3.1"), []);
  } finally {
    delete globalThis.window;
    delete globalThis.document;
  }
  assert.equal(elementLocator(recordingScope(), "3.7").written, "page.locator(symphony-element=3.7)");
});
