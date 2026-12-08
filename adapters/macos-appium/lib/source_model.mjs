// The app's accessibility tree as the protocol's element model, from WebDriverAgentMac's page source
// (XML, one node per XCUIElement snapshot, its attributes elementType, identifier, label, title,
// value, placeholderValue, enabled, selected, x, y, width and height).
//
// Each node has a path, its XPath from the root by position among siblings of its type, which is
// how an action finds it on the app (queryOf; `//` would find another of the same kind). A handle
// keeps the node's signature (signatureOf), so a later source finds the same element wherever it
// now is (nodeWithSignature); the driver turns it into a handle of the view's generation
// (driver.mjs).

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

// The protocol's element of one node, without its handle or children.
export function describe(node, focusedPath = null) {
  const role = roleOf(node);
  const { identifier, label, title, value, placeholderValue, enabled, selected } = node.attributes;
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
  if (focusedPath !== null && node.path === focusedPath) states.push("focused");
  if (role === "checkbox" || role === "switch") {
    if (elementValue === true) states.push("checked");
  }
  if (isVisible(node)) states.push("visible");
  return { role, name, test_id: blank(identifier), text, value: elementValue, states, frame: frameOf(node) };
}

// Every node under (and with) node, depth first.
export function flatten(node) {
  return [node, ...node.children.flatMap(flatten)];
}

// The node at path in the tree, or null.
export function nodeAt(root, path) {
  return flatten(root).find((node) => node.path === path) ?? null;
}

// What a handle keeps of the node it stands for, to find it again in a later page source.
export function signatureOf(node) {
  return { path: node.path, type: node.type, identifier: blank(node.attributes.identifier), name: describe(node).name, frame: frameOf(node) };
}

const sameFrame = (one, other) => ["x", "y", "width", "height"].every((key) => one[key] === other[key]);

// The node a signature stands for in root, or null. An element is the same by its type and
// identifier, or, with no identifier, by its type and name; its place only tells apart several
// such nodes, so elements added, removed or reordered before it never move a handle onto another.
// Among several, the one at the signature's path, else the one at its frame.
export function nodeWithSignature(root, signature) {
  const candidates = flatten(root).filter((node) => {
    if (node.type !== signature.type || blank(node.attributes.identifier) !== signature.identifier) return false;
    return signature.identifier !== null || describe(node).name === signature.name;
  });
  if (candidates.length <= 1) return candidates[0] ?? null;
  return candidates.find((node) => node.path === signature.path) ?? candidates.find((node) => sameFrame(frameOf(node), signature.frame)) ?? null;
}

// The XPath WebDriverAgentMac finds a node by. It evaluates a query against the app's element
// with a leading "/" made "./" (FBXPath's fb_toFixedXPathQuery), so a path that names the app
// itself finds nothing: the query is the path below the app, or "." for the app.
export function queryOf(path) {
  const below = path.replace(/^\/[^/]+/, "");
  return below === "" ? "." : below;
}
