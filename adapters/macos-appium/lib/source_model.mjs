// The app's accessibility tree as the protocol's element model, from WebDriverAgentMac's page source
// (XML, one node per XCUIElement snapshot, its attributes elementType, identifier, label, title,
// value, placeholderValue, enabled, selected, x, y, width and height). Look, find and read all read
// it: one page source costs WebDriverAgentMac what one attribute read of one element costs, and it
// carries every element, so a find matches its fields against the source's nodes (matchesFind), as
// an NSPredicate over the same attributes would, and an element shows in a find as in a look.
//
// A node has a path, its XPath from the root by position among siblings of its type, narrowed by
// its identifier or label (boundQueryOf), which WebDriverAgentMac's XPath finds the element by the
// first time an action needs its element id.

import { compareTextMatches, matchText } from "./text_match.mjs";

// XCUIElementType names onto the protocol's closed list of roles; any other is "other".
const ROLES = {
  Button: "button",
  ToolbarButton: "button",
  MenuButton: "button",
  PopUpButton: "button",
  DisclosureTriangle: "button",
  Link: "link",
  TextField: "textbox",
  SecureTextField: "textbox",
  SearchField: "textbox",
  TextView: "textbox",
  ComboBox: "textbox",
  CheckBox: "checkbox",
  Switch: "switch",
  Toggle: "switch",
  Menu: "menu",
  MenuBar: "menu",
  MenuItem: "menuitem",
  MenuBarItem: "menuitem",
  StatusItem: "menuitem",
  ScrollView: "list",
  Table: "list",
  Outline: "list",
  CollectionView: "list",
  Grid: "list",
  Browser: "list",
  TableRow: "row",
  OutlineRow: "row",
  Cell: "cell",
  Tab: "tab",
  RadioButton: "tab",
  Dialog: "dialog",
  Sheet: "dialog",
  Alert: "dialog",
  Popover: "dialog",
  Image: "image",
  Icon: "image",
  StaticText: "text",
  Group: "group",
  SplitGroup: "group",
  Toolbar: "group",
  TabGroup: "group",
  RadioGroup: "group",
  LayoutArea: "group",
  Window: "window",
  Application: "window",
};

// The elements whose children are cut to their frame: what is outside a scroll area or a window
// is not shown.
const CLIPPING = new Set(["ScrollView", "Table", "Outline", "CollectionView", "Window"]);
const TEXT_ROLES = new Set(["text", "heading", "listitem", "cell", "button", "link", "menuitem", "tab"]);
const VALUE_ROLES = new Set(["textbox", "checkbox", "switch"]);
// The controls that show which of their items, or what number, is chosen, as the web's select does.
const CHOOSER_TYPES = new Set(["PopUpButton", "SegmentedControl", "RadioGroup", "Slider", "Stepper"]);
const PREFIX = "XCUIElementType";

const ENTITIES = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'" };

function unescape(text) {
  return text.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (whole, entity) => {
    if (entity[0] === "#") {
      const code = entity[1].toLowerCase() === "x" ? parseInt(entity.slice(2), 16) : parseInt(entity.slice(1), 10);
      return Number.isFinite(code) ? String.fromCodePoint(code) : whole;
    }
    return ENTITIES[entity] ?? whole;
  });
}

// The page source as a tree of {type, attributes, path, children}; the root's parent is none.
export function parseSource(xml) {
  const tag = /<(\/?)([A-Za-z_][\w.-]*)((?:\s+[\w:.-]+\s*=\s*"[^"]*")*)\s*(\/?)>|<\?[^>]*\?>|<!--[\s\S]*?-->/g;
  const attribute = /([\w:.-]+)\s*=\s*"([^"]*)"/g;
  const root = { type: "", attributes: {}, path: "", children: [], counts: {} };
  const stack = [root];
  for (const match of xml.matchAll(tag)) {
    const [, closing, name, attributesText, selfClosing] = match;
    if (name === undefined) continue;
    const parent = stack[stack.length - 1];
    if (closing) {
      if (stack.length > 1) stack.pop();
      continue;
    }
    const attributes = {};
    for (const [, key, value] of (attributesText ?? "").matchAll(attribute)) attributes[key] = unescape(value);
    const step = stepOf(name, attributes, parent);
    parent.counts[step] = (parent.counts[step] ?? 0) + 1;
    const node = { type: name.startsWith(PREFIX) ? name.slice(PREFIX.length) : name, attributes, path: `${parent.path}/${step}[${parent.counts[step]}]`, children: [], counts: {} };
    node.parent = parent === root ? null : parent;
    parent.children.push(node);
    if (!selfClosing) stack.push(node);
  }
  if (root.children.length === 0) throw new Error("the page source holds no element");
  return root.children[0];
}

// A node's step in its path. A window of the app is named by its identifier, else its title: the
// source lists windows front to back, so a click that brings another window forward would move a
// window counted by place, and a handle within it would name the other window.
function stepOf(name, attributes, parent) {
  if (name !== `${PREFIX}Window` || parent.type !== "Application") return name;
  const [key, value] = blank(attributes.identifier) !== null ? ["identifier", attributes.identifier] : ["title", attributes.title ?? ""];
  const quoted = xpathLiteral(value);
  return quoted === null ? name : `${name}[@${key}=${quoted}]`;
}

export function roleOf(node) {
  return ROLES[node.type] ?? "other";
}

// Whether a node matches a find's fields, as WebDriverAgentMac's NSPredicate of the same fields
// matched an element: each field given must hold. A role is the element types mapped onto it; a
// name is the label, the title, or a text box's placeholder; a text is a text-bearing element's
// value, label or title, and one of them contains the text asked for (text_match.mjs), or with whole_text_only is
// it. Every other comparison is exact and case-sensitive.
export function matchesFind(node, { role, name, test_id: testId, text, whole_text_only: isWholeTextOnly = false }) {
  const nodeRole = roleOf(node);
  const { identifier } = node.attributes;
  if (role !== undefined && nodeRole !== role) return false;
  if (testId !== undefined && identifier !== testId) return false;
  if (name !== undefined && !namesOf(node).includes(name)) return false;
  if (text !== undefined && !(isWholeTextOnly ? textsOf(node).includes(text) : bestTextMatch(node, text))) return false;
  return true;
}

// The texts a find knows a node by: none for a role that has no text.
function textsOf(node) {
  const nodeRole = roleOf(node);
  if (!TEXT_ROLES.has(nodeRole)) return [];
  const { label, title, value } = node.attributes;
  return [nodeRole === "tab" ? null : value, label, title].filter((text) => text !== null && text !== undefined);
}

function bestTextMatch(node, text) {
  const matches = textsOf(node).map((said) => matchText(said, text)).filter(Boolean);
  return matches.sort(compareTextMatches)[0] ?? null;
}

// The names matchesFind knows a node by.
function namesOf(node) {
  const { label, title, placeholderValue } = node.attributes;
  return [label, title, roleOf(node) === "textbox" ? placeholderValue : null].filter((name) => name !== null && name !== undefined);
}

// A text no element has is a name's, whole, else a part of it: a row, a field and a checkbox have a name and no text.
function nodesNamed(scope, { role, test_id: testId, text }) {
  const whole = nodesMatching(scope, { role, test_id: testId, name: text });
  if (whole.length > 0) return whole;
  return nodesMatching(scope, { role, test_id: testId }).filter((node) => namesOf(node).some((name) => matchText(name, text)));
}

// The nodes under scope (never scope itself) a find's fields match, in the page source's order; by text, the whole
// text first, then the shorter before the longer, and where no text has it, those whose name does.
export function nodesMatching(scope, wanted) {
  const found = flatten(scope).filter((node) => node !== scope && matchesFind(node, wanted));
  if (wanted.text === undefined || wanted.whole_text_only) return found;
  if (found.length === 0) return wanted.name === undefined ? nodesNamed(scope, wanted) : found;
  const matches = new Map(found.map((node) => [node, bestTextMatch(node, wanted.text)]));
  return found.sort((one, other) => compareTextMatches(matches.get(one), matches.get(other)));
}

export function frameOf(node) {
  const number = (key) => Number(node.attributes[key] ?? 0) || 0;
  return { x: number("x"), y: number("y"), width: Math.max(0, number("width")), height: Math.max(0, number("height")) };
}

// "visible" when some of the node is in view: it has a size, and it is inside each scroll area and window
// that holds it. "out_of_view" when a scroll area has it outside its frame, where a scroll brings it in;
// null when it is hidden.
export function viewStateOf(node) {
  let box = frameOf(node);
  let state = "visible";
  if (box.width === 0 || box.height === 0) return null;
  for (let ancestor = node.parent; ancestor; ancestor = ancestor.parent) {
    if (!CLIPPING.has(ancestor.type)) continue;
    const clip = frameOf(ancestor);
    const left = Math.max(box.x, clip.x);
    const top = Math.max(box.y, clip.y);
    const right = Math.min(box.x + box.width, clip.x + clip.width);
    const bottom = Math.min(box.y + box.height, clip.y + clip.height);
    const missed = right <= left || bottom <= top;
    if (missed && ancestor.type === "Window") return null;
    if (missed) state = "out_of_view";
    // Scrolled in, it is seen where the scroll area is.
    box = missed ? clip : { x: left, y: top, width: right - left, height: bottom - top };
  }
  return state;
}

export const isVisible = (node) => viewStateOf(node) === "visible";

// What the app draws over or beside its window, each on its own: it may reach past the window's
// frame, and the page source places it under the window, the menu bar or the app itself.
const FLOATING = new Set(["Sheet", "Popover", "Menu", "Dialog", "Alert"]);

const isShown = (frame) => frame.width > 0 && frame.height > 0;
export const overlaps = (first, second) =>
  first.x <= second.x + second.width && second.x <= first.x + first.width && first.y <= second.y + second.height && second.y <= first.y + first.height;

function unionOf(first, second) {
  const x = Math.min(first.x, second.x);
  const y = Math.min(first.y, second.y);
  return { x, y, width: Math.max(first.x + first.width, second.x + second.width) - x, height: Math.max(first.y + first.height, second.y + second.height) - y };
}

// The window a picture of the app shows: the one that holds node, else the front one (the source
// lists windows front to back), else, for an app with no window, the first thing it has open. Its
// frame grows to hold each sheet, popover, menu or dialog that touches it, or touches one already
// held (a submenu), so none is cut off at the window's edge. What the app shows apart from it, its
// other windows included, is notShown: the picture leaves it out and the answer says so. Null when
// the app shows none of these. A closed menu has no size in the source.
export function windowView(root, node = root) {
  const shown = flatten(root).filter((each) => isShown(frameOf(each)));
  const windows = shown.filter((each) => each.type === "Window");
  const floating = shown.filter((each) => FLOATING.has(each.type));
  let holder = node;
  while (holder && holder.type !== "Window") holder = holder.parent;
  const main = windows.includes(holder) ? holder : (windows[0] ?? floating[0]);
  if (!main) return null;

  let frame = frameOf(main);
  let apart = floating.filter((each) => each !== main);
  for (let grown = true; grown; ) {
    const touching = apart.filter((each) => overlaps(frame, frameOf(each)));
    frame = touching.reduce((held, each) => unionOf(held, frameOf(each)), frame);
    apart = apart.filter((each) => !touching.includes(each));
    grown = touching.length > 0;
  }
  const others = windows.filter((each) => each !== main);
  return { frame, notShown: [...apart, ...others].map((each) => ({ role: roleOf(each), name: describe(each).name, frame: frameOf(each) })) };
}

// The nearest scroll area holding the node, or null.
export function scrollAreaOf(node) {
  for (let ancestor = node.parent; ancestor; ancestor = ancestor.parent) {
    if (CLIPPING.has(ancestor.type) && ancestor.type !== "Window") return ancestor;
  }
  return null;
}

const blank = (text) => (text === undefined || text === "" ? null : text);

// What macOS says of a radio button, a tab, a checkbox or a switch that is on: its value is 1.
const isOn = (value) => value === "1" || value === "true";

// The name of the segment or radio button that is on among a control's own: the group's own value is
// that element, which the source cannot write.
function chosenItemOf(children) {
  const chosen = children.find(({ type, attributes }) => (type === "RadioButton" || type === "Button") && (isOn(attributes.value) || attributes.selected === "true"));
  return chosen ? (blank(chosen.attributes.label) ?? blank(chosen.attributes.title)) : null;
}

// The protocol's element of a node's attributes, frame and how much of it is in view, without its handle or
// children. A source that carries focused (not every WebDriverAgentMac's does) gives the state.
function elementOf({ type, attributes, frame, viewState, children }) {
  const role = ROLES[type] ?? "other";
  const { identifier, label, title, value, placeholderValue, enabled, selected } = attributes;
  const name = blank(label) ?? blank(title) ?? (role === "textbox" ? blank(placeholderValue) : null);
  let text = null;
  if (TEXT_ROLES.has(role)) text = (role === "tab" ? null : blank(value)) ?? blank(label) ?? blank(title);
  let elementValue = CHOOSER_TYPES.has(type) ? (chosenItemOf(children) ?? blank(value)) : null;
  if (VALUE_ROLES.has(role)) {
    if (role === "textbox") elementValue = value ?? "";
    else elementValue = isOn(value);
  }
  const states = [];
  if (enabled !== "false") states.push("enabled");
  if (selected === "true" || (role === "tab" && isOn(value))) states.push("selected");
  if (attributes.focused === "true") states.push("focused");
  if (role === "checkbox" || role === "switch") {
    if (elementValue === true) states.push("checked");
  }
  if (viewState) states.push(viewState);
  const element = { role, name, test_id: blank(identifier), text, value: elementValue, states, frame };
  if (blank(placeholderValue)) element.placeholder = placeholderValue;
  return element;
}

// The protocol's element of one node of a page source, without its handle or children.
export function describe(node) {
  return elementOf({ type: node.type, attributes: node.attributes, frame: frameOf(node), viewState: viewStateOf(node), children: node.children });
}

// Every node under (and with) node, depth first.
export function flatten(node) {
  return [node, ...node.children.flatMap(flatten)];
}

// The node at path in the tree, or null.
export function nodeAt(root, path) {
  return flatten(root).find((node) => node.path === path) ?? null;
}

// The XPath WebDriverAgentMac finds a node by. It evaluates a query against the app's element
// with a leading "/" made "./" (FBXPath's fb_toFixedXPathQuery), so a path that names the app
// itself finds nothing: the query is the path below the app, or "." for the app.
export function queryOf(path) {
  const below = path.replace(/^\/[^/]+/, "");
  return below === "" ? "." : below;
}

// An XPath string literal, or null for a text holding both kinds of quote.
function xpathLiteral(text) {
  if (!text.includes('"')) return `"${text}"`;
  return text.includes("'") ? null : `'${text}'`;
}

// The XPath of a look's node, narrowed by its identifier, else its label: a view that changed since
// the look finds nothing there rather than another element at the same place.
export function boundQueryOf(node) {
  const query = queryOf(node.path);
  const identifier = blank(node.attributes.identifier);
  const label = blank(node.attributes.label);
  const [attribute, value] = identifier !== null ? ["identifier", identifier] : ["label", label];
  const quoted = value === null ? null : xpathLiteral(value);
  return quoted === null || query === "." ? query : `${query}[@${attribute}=${quoted}]`;
}
