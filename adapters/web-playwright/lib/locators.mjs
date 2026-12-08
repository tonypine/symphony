// A find's fields as one Playwright locator, from the page or from the element it is found within:
// the role through getByRole (each ARIA role the protocol's role stands for), the name as the
// accessible name getByRole matches, the test id through getByTestId and the text through
// getByText, or, beside a role, as the element's whole text. Every match is exact: whole string,
// case-sensitive, white space trimmed and collapsed, as Playwright matches with `exact: true`.
//
// A handle names an element by the id the page gave it (page_model.mjs); the selector engine
// ELEMENT_ENGINE resolves that id to the element itself, so a find within a handle starts from
// that element and no other.

// The ARIA roles each of the protocol's roles stands for, as page_model.mjs maps them.
export const ARIA_ROLES = {
  button: ["button"],
  link: ["link"],
  textbox: ["textbox", "searchbox"],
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
  other: ["combobox", "radio", "radiogroup", "slider", "spinbutton", "progressbar", "meter", "scrollbar", "separator", "tree", "treeitem", "treegrid", "tooltip", "figure"],
};

// The ARIA roles whose accessible name ARIA does not take from the content, where the protocol's
// name is the content all the same (page_model.mjs, namedFromContent): an unlabelled list item is
// named by its text.
const NAMED_BY_CONTENT = new Set(["listitem"]);

export const ELEMENT_ENGINE_NAME = "symphony-element";

// The selector engine that resolves an element's page id to the element, when it is still in the
// page under the root searched from. It runs in the page, so it uses nothing from outside itself.
export function elementEngine() {
  const resolve = (root, selector) => {
    const node = window.__symphonyElements?.elements.get(Number(selector));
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

// The locator of the element the page gave `id`.
export function elementLocator(page, id) {
  return page.locator(`${ELEMENT_ENGINE_NAME}=${id}`);
}

const escapedForPattern = (text) => text.trim().replace(/[.*+?^${}()|[\]\\]/g, "\\$&").replace(/\s+/g, "\\s+");

// The whole text, as a pattern hasText matches against an element's text.
function wholeText(text) {
  return new RegExp(`^\\s*${escapedForPattern(text)}\\s*$`);
}

function anyOf(locators) {
  return locators.reduce((either, other) => either.or(other));
}

// The locator of every element under `scope` matching the fields, or null when the role is one no
// ARIA role stands for, which nothing matches.
export function locatorOf(scope, { role, name, test_id: testId, text }) {
  const parts = [];
  if (role !== undefined || name !== undefined) {
    const ariaRoles = role === undefined ? Object.values(ARIA_ROLES).flat() : ARIA_ROLES[role];
    if (!ariaRoles) return null;
    const options = name === undefined ? {} : { name, exact: true };
    const byRole = ariaRoles.map((ariaRole) => scope.getByRole(ariaRole, options));
    for (const ariaRole of ariaRoles.filter((each) => name !== undefined && NAMED_BY_CONTENT.has(each))) {
      byRole.push(scope.getByRole(ariaRole).filter({ hasText: wholeText(name) }));
    }
    // A text of the page's with no ARIA role of its own (a span) is a protocol text all the same.
    if (role === "text" && text !== undefined && name === undefined) byRole.push(scope.getByText(text, { exact: true }));
    parts.push(text === undefined ? anyOf(byRole) : anyOf(byRole).filter({ hasText: wholeText(text) }));
  } else if (text !== undefined) {
    parts.push(scope.getByText(text, { exact: true }));
  }
  if (testId !== undefined) parts.push(scope.getByTestId(testId));
  if (parts.length === 0) return scope.locator("*");
  return parts.reduce((both, other) => both.and(other));
}
