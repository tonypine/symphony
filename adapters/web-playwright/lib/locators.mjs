// A find's fields as one Playwright locator, from the page or from the element it is found within:
// the role through getByRole (each ARIA role the protocol's role stands for, hidden elements
// included, as getByTestId and the text engine include them), the name as the accessible name getByRole
// matches (named: a shown element's without includeHidden, as look names it), the test id through getByTestId and the text through
// the text engine (text_engine.mjs), the innermost elements that contain it, or, beside another field, any that does. A name
// and a test id match exactly: whole string, case-sensitive, white space trimmed and collapsed, as Playwright matches with
// `exact: true`; so does a text with whole_text_only. With partOfName a name is contained in the element's, in any case:
// where the driver looks for a text no element has.
//
// look's roles (page_model.mjs) follow the ARIA roles Playwright computes. Where an element has no
// ARIA role, look still gives it one: a plain element with text of its own is a text, one with the
// target's test id and no text of its own a group, a contenteditable editor a textbox and a summary
// a button. Those are found by an XPath of the same rule (ROLE_OF_NO_ARIA_ROLE), named by their
// label or title.
//
// The page gives each element its handle (page_model.mjs); the selector engine
// ELEMENT_ENGINE resolves it to the element itself, so a find within a handle starts from
// that element and no other.

import { textLocator } from "./text_engine.mjs";

// The ARIA roles each of the protocol's roles stands for, as page_model.mjs maps them.
export const ARIA_ROLES = {
  button: ["button"],
  link: ["link"],
  textbox: ["textbox", "searchbox", "spinbutton"],
  checkbox: ["checkbox"],
  switch: ["switch"],
  menu: ["menu", "menubar"],
  menuitem: ["menuitem", "menuitemcheckbox", "menuitemradio"],
  list: ["list", "listbox"],
  listitem: ["listitem", "option"],
  row: ["row"],
  cell: ["cell", "gridcell", "columnheader", "rowheader"],
  tab: ["tab"],
  dialog: ["dialog", "alertdialog"],
  image: ["img"],
  heading: ["heading"],
  text: ["paragraph", "status", "alert", "note"],
  group: [
    "group", "region", "form", "navigation", "main", "banner", "contentinfo", "complementary", "search", "toolbar",
    "tablist", "tabpanel", "grid", "table", "article", "document", "application",
  ],
  other: ["combobox", "radio", "radiogroup", "slider", "progressbar", "meter", "scrollbar", "separator", "tree", "treeitem", "treegrid", "tooltip", "figure"],
};

// The ARIA roles whose accessible name ARIA does not take from the content, where the protocol's
// name is the content all the same (page_model.mjs, namedFromContent): an unlabelled list item is
// named by its text.
const NAMED_BY_CONTENT = new Set(["listitem"]);

// The elements with an implicit ARIA role, as page_model.mjs's implicitRole gives them one.
const IMPLICIT_ROLE = [
  "self::a[@href]", "self::button", "self::summary", "self::input[not(@type='hidden')]", "self::textarea", "self::select",
  "self::img", "self::h1", "self::h2", "self::h3", "self::h4", "self::h5", "self::h6", "self::ul", "self::ol", "self::li", "self::option",
  "self::tr", "self::td", "self::th", "self::dialog", "self::p", "self::nav", "self::main", "self::fieldset",
  "self::article", "self::aside", "self::table", "self::details", "self::hr", "self::progress", "self::meter", "self::figure", "self::output",
  "self::section[normalize-space(@aria-label) or normalize-space(@aria-labelledby)]",
  "self::form[normalize-space(@aria-label) or normalize-space(@aria-labelledby)]",
  "self::header[not(ancestor::article or ancestor::aside or ancestor::main or ancestor::nav or ancestor::section)]",
  "self::footer[not(ancestor::article or ancestor::aside or ancestor::main or ancestor::nav or ancestor::section)]",
  "self::*[@contenteditable and @contenteditable != 'false' and not(ancestor::*[@contenteditable and @contenteditable != 'false'])]",
].join(" or ");
const NEVER_DESCRIBED = "self::script or self::style or self::template or self::noscript or self::head or self::meta or self::link or self::html or self::body";
// An element with no role of its own: no explicit one, or one that hides its implicit role.
const ROLELESS = `not(${NEVER_DESCRIBED}) and (@role = 'none' or @role = 'presentation' or @role = 'generic' or ((not(@role) or normalize-space(@role) = '') and not(${IMPLICIT_ROLE})))`;
const OWN_TEXT = "text()[normalize-space()]";
// An iframe with no role of its own, or a hidden one, is the group of what its page shows.
const IFRAME_GROUP = "not(@role) or normalize-space(@role) = '' or @role = 'none' or @role = 'presentation' or @role = 'generic'";

// The XPath of the elements look gives a role that no ARIA role stands for, by protocol role.
function roleOfNoAriaRole(role, testIdAttribute) {
  const xpaths = {
    text: `.//*[${ROLELESS}][${OWN_TEXT}]`,
    group: [`.//iframe[${IFRAME_GROUP}]`, ...(testIdAttribute ? [`.//*[${ROLELESS}][@${testIdAttribute}][not(${OWN_TEXT})]`] : [])].join(" | "),
    textbox: ".//*[@contenteditable and @contenteditable != 'false' and not(@role) and not(ancestor::*[@contenteditable and @contenteditable != 'false'])]",
    button: ".//summary[not(@role)]",
  };
  return xpaths[role] ?? null;
}

export const ELEMENT_ENGINE_NAME = "symphony-element";

// The selector engine that resolves an element's handle to the element, when it is still in the
// page under the root searched from. It runs in the page, so it uses nothing from outside itself.
export function elementEngine() {
  const resolve = (root, selector) => {
    const node = window.__symphonyElements?.elements.get(selector);
    return node?.isConnected && (root === document || root.contains(node)) ? node : null;
  };
  return {
    query: (root, selector) => resolve(root, selector),
    queryAll: (root, selector) => {
      const node = resolve(root, selector);
      return node ? [node] : [];
    },
  };
}

// The locator of the element the page gave `handle`.
export function elementLocator(page, handle) {
  return page.locator(`${ELEMENT_ENGINE_NAME}=${handle}`);
}

function anyOf(locators) {
  return locators.reduce((either, other) => either.or(other));
}

// The elements under scope look gives role and no ARIA role stands for, named name when it is given:
// by their label or title, and a summary, a button, also by its whole text.
function withNoAriaRole(scope, role, name, testIdAttribute, partOfName) {
  const roles = role === undefined ? Object.keys(ARIA_ROLES) : [role];
  const found = roles.map((each) => roleOfNoAriaRole(each, testIdAttribute)).filter(Boolean).map((xpath) => scope.locator(`xpath=${xpath}`));
  if (found.length === 0) return [];
  const all = anyOf(found);
  if (name === undefined) return [all];
  const named = all.and(scope.getByLabel(name, { exact: !partOfName }).or(scope.getByTitle(name, { exact: !partOfName })));
  const buttons = roles.includes("button") ? [scope.locator(`xpath=${roleOfNoAriaRole("button")}`).and(textLocator(scope, name, { containing: partOfName }))] : [];
  return [named, ...buttons];
}

// An element hidden from assistive technology: not shown, or under aria-hidden.
const HIDDEN_FOR_ARIA = ':is([aria-hidden="true"], [aria-hidden="true"] *)';

// The elements of an ARIA role named `name`. A shown element is named as Playwright's getByRole
// names it, as look names it (accname: its aria-hidden and hidden children left out), so the
// decorative icon of `<span aria-hidden="true">delete</span>Delete` is not in its name. A hidden
// element, which getByRole only finds with includeHidden, is named the way includeHidden names it.
function named(scope, ariaRole, name, partOfName) {
  const hidden = scope.getByRole(ariaRole, { name, exact: !partOfName, includeHidden: true });
  return scope.getByRole(ariaRole, { name, exact: !partOfName }).or(hidden.filter({ visible: false }).or(hidden.and(scope.locator(HIDDEN_FOR_ARIA))));
}

// The roles that have a text (page_model.mjs, withText). Another role's element never has a text to contain the one asked for.
const TEXT_ROLES = new Set(["text", "heading", "listitem", "cell", "button", "link", "menuitem", "tab"]);

// The locator of every element under `scope` matching the fields. No ARIA role stands for the window, which
// is the root element: its name is the page's title, for the caller to compare. testIdAttribute is the target's.
export function locatorOf(scope, { role, name, test_id: testId, text, whole_text_only: isWholeTextOnly = false }, { testIdAttribute = null, partOfName = false } = {}) {
  const parts = [];
  if (role === "window") {
    parts.push(scope.locator(":root"));
  } else if (role !== undefined || name !== undefined) {
    const ariaRoles = role === undefined ? Object.values(ARIA_ROLES).flat() : ARIA_ROLES[role];
    const byRole = ariaRoles.map((ariaRole) => {
      const found = name === undefined ? scope.getByRole(ariaRole, { includeHidden: true }) : named(scope, ariaRole, name, partOfName);
      // Playwright gives the root element the document role; look gives it the window's.
      return ariaRole === "document" ? found.and(scope.locator(":not(:root)")) : found;
    });
    for (const ariaRole of ariaRoles.filter((each) => name !== undefined && NAMED_BY_CONTENT.has(each))) {
      byRole.push(scope.getByRole(ariaRole, { includeHidden: true }).and(textLocator(scope, name, { containing: partOfName })));
    }
    byRole.push(...withNoAriaRole(scope, role, name, testIdAttribute, partOfName));
    parts.push(anyOf(byRole));
  }
  if (testId !== undefined) parts.push(scope.getByTestId(testId));
  // Last, for its order to be the find's.
  if (text !== undefined && role !== "window") {
    const containing = !isWholeTextOnly && (role === undefined || TEXT_ROLES.has(role));
    parts.push(textLocator(scope, text, { innermost: parts.length === 0, containing }));
  }
  if (parts.length === 0) return scope.locator("*");
  return parts.reduce((both, other) => both.and(other));
}
