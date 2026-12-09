// The app's accessibility tree as the protocol's element model: from WebDriverAgentMac's page source
// for look (XML, one node per XCUIElement snapshot, its attributes elementType, identifier, label,
// title, value, placeholderValue, enabled, selected, x, y, width and height), and from one element's
// own attributes for everything else (describeNative).
//
// A find is WebDriverAgentMac's own: an NSPredicate over the same attributes (predicateOf), which
// XCTest matches against the app's elements. A node of a look has a path, its XPath from the root
// by position among siblings of its type, narrowed by its identifier or label (boundQueryOf), which
// WebDriverAgentMac's XPath finds the element by the first time the look's handle is used.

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
const PREFIX = "XCUIElementType";

// XCUIElementType's values (XCUIElementTypes.h), the elementType a predicate matches and an
// element's elementType attribute answers.
const TYPE_NAMES = [
  "Any", "Other", "Application", "Group", "Window", "Sheet", "Drawer", "Alert", "Dialog", "Button", "RadioButton", "RadioGroup", "CheckBox",
  "DisclosureTriangle", "PopUpButton", "ComboBox", "MenuButton", "ToolbarButton", "Popover", "Keyboard", "Key", "NavigationBar", "TabBar",
  "TabGroup", "Toolbar", "StatusBar", "Table", "TableRow", "TableColumn", "Outline", "OutlineRow", "Browser", "CollectionView", "Slider",
  "PageIndicator", "ProgressIndicator", "ActivityIndicator", "SegmentedControl", "Picker", "PickerWheel", "Switch", "Toggle", "Link", "Image",
  "Icon", "SearchField", "ScrollView", "ScrollBar", "StaticText", "TextField", "SecureTextField", "DatePicker", "TextView", "Menu", "MenuItem",
  "MenuBar", "MenuBarItem", "Map", "WebView", "IncrementArrow", "DecrementArrow", "Timeline", "RatingIndicator", "ValueIndicator", "SplitGroup",
  "Splitter", "RelevanceIndicator", "ColorWell", "HelpTag", "Matte", "DockItem", "Ruler", "RulerMarker", "Grid", "LevelIndicator", "Cell",
  "LayoutArea", "LayoutItem", "Handle", "Stepper", "Tab", "TouchBar", "StatusItem",
];

// The XCUIElementType name of an elementType value.
export function typeNameOf(code) {
  return TYPE_NAMES[Number(code)] ?? "Other";
}

// The elementType values of the type names given.
export function typeCodesOf(names) {
  return names.map((name) => TYPE_NAMES.indexOf(name)).filter((code) => code >= 0);
}

const typesWithRole = (wanted) => Object.keys(ROLES).filter((type) => ROLES[type] === wanted);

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
    parent.counts[name] = (parent.counts[name] ?? 0) + 1;
    const attributes = {};
    for (const [, key, value] of (attributesText ?? "").matchAll(attribute)) attributes[key] = unescape(value);
    const node = { type: name.startsWith(PREFIX) ? name.slice(PREFIX.length) : name, attributes, path: `${parent.path}/${name}[${parent.counts[name]}]`, children: [], counts: {} };
    node.parent = parent === root ? null : parent;
    parent.children.push(node);
    if (!selfClosing) stack.push(node);
  }
  if (root.children.length === 0) throw new Error("the page source holds no element");
  return root.children[0];
}

export function roleOf(node) {
  return ROLES[node.type] ?? "other";
}

// A string as an NSPredicate literal.
const literal = (text) => `"${String(text).replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`;
const typeIn = (names) => `elementType IN {${typeCodesOf(names).join(", ")}}`;

// A find's fields as the NSPredicate WebDriverAgentMac matches elements with (its "predicate
// string" strategy): each field given is one clause, all of them must hold. A role is the element
// types mapped onto it; a name is the label, the title, or a text box's placeholder; a text is a
// text-bearing element's value, label or title. Every comparison is exact and case-sensitive.
export function predicateOf({ role, name, test_id: testId, text }) {
  const clauses = [];
  if (role === "other") clauses.push(`NOT (${typeIn(Object.keys(ROLES))})`);
  else if (role !== undefined) clauses.push(typesWithRole(role).length > 0 ? typeIn(typesWithRole(role)) : "FALSEPREDICATE");
  if (testId !== undefined) clauses.push(`identifier == ${literal(testId)}`);
  if (name !== undefined) clauses.push(`(label == ${literal(name)} OR title == ${literal(name)} OR (${typeIn(typesWithRole("textbox"))} AND placeholderValue == ${literal(name)}))`);
  if (text !== undefined) {
    const textTypes = Object.keys(ROLES).filter((type) => TEXT_ROLES.has(ROLES[type]));
    clauses.push(`(${typeIn(textTypes)} AND (value == ${literal(text)} OR label == ${literal(text)} OR title == ${literal(text)}))`);
  }
  return clauses.length > 0 ? clauses.join(" AND ") : "TRUEPREDICATE";
}

export function frameOf(node) {
  const number = (key) => Number(node.attributes[key] ?? 0) || 0;
  return { x: number("x"), y: number("y"), width: Math.max(0, number("width")), height: Math.max(0, number("height")) };
}

// Whether any of the node shows: it has a size, and it is inside each scroll area and window that
// holds it.
export function isVisible(node) {
  let box = frameOf(node);
  if (box.width === 0 || box.height === 0) return false;
  for (let ancestor = node.parent; ancestor; ancestor = ancestor.parent) {
    if (!CLIPPING.has(ancestor.type)) continue;
    const clip = frameOf(ancestor);
    const left = Math.max(box.x, clip.x);
    const top = Math.max(box.y, clip.y);
    const right = Math.min(box.x + box.width, clip.x + clip.width);
    const bottom = Math.min(box.y + box.height, clip.y + clip.height);
    if (right <= left || bottom <= top) return false;
    box = { x: left, y: top, width: right - left, height: bottom - top };
  }
  return true;
}

// The nearest scroll area holding the node, or null.
export function scrollAreaOf(node) {
  for (let ancestor = node.parent; ancestor; ancestor = ancestor.parent) {
    if (CLIPPING.has(ancestor.type) && ancestor.type !== "Window") return ancestor;
  }
  return null;
}

const blank = (text) => (text === undefined || text === "" ? null : text);

// The protocol's element of an element's attributes (as the page source names them), frame and
// whether it shows, without its handle or children.
function elementOf({ type, attributes, frame, visible, focused }) {
  const role = ROLES[type] ?? "other";
  const { identifier, label, title, value, placeholderValue, enabled, selected } = attributes;
  const name = blank(label) ?? blank(title) ?? (role === "textbox" ? blank(placeholderValue) : null);
  let text = null;
  if (TEXT_ROLES.has(role)) text = blank(value) ?? blank(label) ?? blank(title);
  let elementValue = null;
  if (VALUE_ROLES.has(role)) {
    if (role === "textbox") elementValue = value ?? "";
    else elementValue = value === "1" || value === "true";
  }
  const states = [];
  if (enabled !== "false") states.push("enabled");
  if (selected === "true") states.push("selected");
  if (focused) states.push("focused");
  if (role === "checkbox" || role === "switch") {
    if (elementValue === true) states.push("checked");
  }
  if (visible) states.push("visible");
  return { role, name, test_id: blank(identifier), text, value: elementValue, states, frame };
}

// The protocol's element of one node of a page source, without its handle or children.
export function describe(node) {
  return elementOf({ type: node.type, attributes: node.attributes, frame: frameOf(node), visible: isVisible(node), focused: false });
}

// The attributes describeNative reads of one element through WebDriverAgentMac, besides its rect.
export const NATIVE_ATTRIBUTES = ["elementType", "identifier", "label", "title", "value", "placeholderValue", "enabled", "selected", "hittable", "focused"];

// The attributes every element's description needs, read first: its type, test id, label, and
// whether it shows (hittable: XCTest's own answer, which no other read gives).
export const FIRST_ATTRIBUTES = ["elementType", "identifier", "label", "hittable"];
// The roles XCTest never answers disabled for: their enabled is not read.
const ALWAYS_ENABLED_ROLES = new Set(["text", "image"]);

// What a find's fields already fix of every element WebDriverAgentMac's predicate matches, so it
// is not read again: its type, when the role is one element type, and its test id.
export function attributesFixedBy({ role, test_id: testId }) {
  const fixed = {};
  const types = role === undefined || role === "other" ? [] : typesWithRole(role);
  if (types.length === 1) fixed.elementType = String(typeCodesOf(types)[0]);
  if (testId !== undefined) fixed.identifier = testId;
  return fixed;
}
// The roles an element can be selected or focused in; a text, an image or a group never is.
const STATEFUL_ROLES = new Set(["button", "link", "textbox", "checkbox", "switch", "menu", "menuitem", "list", "listitem", "row", "cell", "tab", "other"]);

// The attributes the description of an element still needs once FIRST_ATTRIBUTES are read: its
// value where its role has a text or value, its title and placeholder where it has no label, and
// the states its role can be in (enabled, unless XCTest never disables it). The rest are left unread (null), as describeNative reads them.
export function remainingAttributes(first) {
  const role = ROLES[typeNameOf(first.elementType)] ?? "other";
  const labelled = first.label !== null && first.label !== undefined && first.label !== "";
  const remaining = [];
  if (TEXT_ROLES.has(role) || VALUE_ROLES.has(role)) remaining.push("value");
  if (!labelled) remaining.push("title");
  if (!labelled && role === "textbox") remaining.push("placeholderValue");
  if (!ALWAYS_ENABLED_ROLES.has(role)) remaining.push("enabled");
  if (STATEFUL_ROLES.has(role)) remaining.push("selected", "focused");
  return remaining;
}

// The protocol's element of one element's own attributes (NATIVE_ATTRIBUTES, by name) and rect, as
// WebDriverAgentMac answers them: it shows when XCTest can hit it.
export function describeNative(attributes, rect) {
  const strings = Object.fromEntries(Object.entries(attributes).map(([key, value]) => [key, value === null || value === undefined ? undefined : String(value)]));
  const frame = { x: Number(rect?.x) || 0, y: Number(rect?.y) || 0, width: Math.max(0, Number(rect?.width) || 0), height: Math.max(0, Number(rect?.height) || 0) };
  return elementOf({ type: typeNameOf(strings.elementType), attributes: strings, frame, visible: strings.hittable === "true", focused: strings.focused === "true" });
}

// Every node under (and with) node, depth first.
export function flatten(node) {
  return [node, ...node.children.flatMap(flatten)];
}

// The node at path in the tree, or null.
export function nodeAt(root, path) {
  return flatten(root).find((node) => node.path === path) ?? null;
}

const sameFrame = (one, other) => ["x", "y", "width", "height"].every((key) => Math.round(one[key]) === Math.round(other[key]));

// The node of a page source that stands for an element described natively (describeNative): of
// its role, test id and name, at its frame. A page source names no element's WebDriver id, so this
// is how look within an element and the scroll answers, which read a page source, find the element
// in it.
export function nodeMatching(root, element) {
  return flatten(root).find((node) => {
    const described = describe(node);
    return described.role === element.role && described.test_id === element.test_id && described.name === element.name && sameFrame(described.frame, element.frame);
  }) ?? null;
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
