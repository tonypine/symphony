// The app's accessibility tree as the protocol's element model, from UiAutomator2's page source
// (XML under <hierarchy>, one node per AccessibilityNodeInfo, named by its class, with the
// attributes text, resource-id, content-desc, hint, checkable, checked, enabled, focused, selected,
// scrollable, displayed and bounds "[left,top][right,bottom]" in screen pixels).
//
// The source holds every window the user can interact with (UiAutomator2's enableMultiWindows,
// driver.mjs), of which the driver keeps the app's own (appWindowsOf): its activity and a menu or
// dialog it opened over it. A context menu therefore never hides the app's view from find, as on
// macOS and the web.
//
// Each node has a path, its XPath from the root by position among siblings of its class, which is
// how an action finds it on the device, and a key, the same path with its window named by package
// and bounds instead of position: a window that opens over the app moves the app's window down the
// list, so its paths change, never its keys. The driver turns a key into a handle of the view's
// generation (driver.mjs). A resource-id is the test id without its package: com.example:id/save is
// save.

// View classes onto the protocol's closed list of roles; any other is "other".
const ROLES = {
  "android.widget.Button": "button",
  "android.widget.ImageButton": "button",
  "android.widget.EditText": "textbox",
  "android.widget.AutoCompleteTextView": "textbox",
  "android.widget.CheckBox": "checkbox",
  "android.widget.Switch": "switch",
  "android.widget.ToggleButton": "switch",
  "android.widget.RadioButton": "tab",
  "android.widget.TextView": "text",
  "android.widget.ImageView": "image",
  "android.widget.ScrollView": "list",
  "android.widget.HorizontalScrollView": "list",
  "android.widget.ListView": "list",
  "android.widget.GridView": "list",
  "androidx.recyclerview.widget.RecyclerView": "list",
  "android.widget.LinearLayout": "group",
  "android.widget.FrameLayout": "group",
  "android.widget.RelativeLayout": "group",
  "android.view.ViewGroup": "group",
  "android.widget.TabWidget": "group",
  "android.app.Dialog": "dialog",
  hierarchy: "window",
};

// A menu's entries are TextViews titled android:id/title (a context menu's, an options menu's).
const MENU_ITEM_ID = "android:id/title";
const TEXT_ROLES = new Set(["text", "heading", "listitem", "cell", "button", "link", "menuitem", "tab"]);
const VALUE_ROLES = new Set(["textbox", "checkbox", "switch"]);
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

// The page source as a tree of {type, attributes, path, children}, rooted at <hierarchy>.
export function parseSource(xml) {
  const tag = /<(\/?)([A-Za-z_][\w.$-]*)((?:\s+[\w:.-]+\s*=\s*"[^"]*")*)\s*(\/?)>|<\?[^>]*\?>|<!--[\s\S]*?-->/g;
  const attribute = /([\w:.-]+)\s*=\s*"([^"]*)"/g;
  const top = { type: "", attributes: {}, path: "", children: [], counts: {} };
  const stack = [top];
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
    const node = { type: name, attributes, path: `${parent.path}/${name}[${parent.counts[name]}]`, children: [], counts: {} };
    node.parent = parent === top ? null : parent;
    parent.children.push(node);
    if (!selfClosing) stack.push(node);
  }
  if (top.children.length === 0) throw new Error("the page source holds no element");
  const root = top.children[0];
  root.key = root.path;
  const windows = {};
  for (const window of root.children) {
    const name = `${window.attributes.package ?? ""}@${window.attributes.bounds ?? ""}`;
    windows[name] = (windows[name] ?? 0) + 1;
    keyTree(window, `${root.key}/window(${name})[${windows[name]}]`);
  }
  return root;
}

// The source with only the app's own windows (its activity, a menu or dialog it opened): the system
// bars and the keyboard are not the app's, and their ids would answer for its own.
export function appWindowsOf(root, appPackage) {
  root.children = root.children.filter((window) => window.attributes.package === appPackage);
  return root;
}

// The node's key, and its descendants': their path below the window, under the window's key.
function keyTree(node, key) {
  node.key = key;
  for (const child of node.children) keyTree(child, key + child.path.slice(node.path.length));
}

// A resource-id as a test id: the name after the package's ":id/".
export function testIdOf(resourceId) {
  if (!resourceId) return null;
  const at = resourceId.indexOf(":id/");
  return at === -1 ? resourceId : resourceId.slice(at + 4);
}

export function roleOf(node) {
  if (node.attributes["resource-id"] === MENU_ITEM_ID) return "menuitem";
  const role = ROLES[node.type] ?? ROLES[node.attributes.class] ?? "other";
  if (role === "group" && node.attributes.scrollable === "true") return "list";
  return role;
}

const BOUNDS = /^\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]$/;

// The node's frame in screen pixels; the hierarchy's is the union of its windows'.
export function frameOf(node) {
  const match = BOUNDS.exec(node.attributes.bounds ?? "");
  if (match) {
    const [left, top, right, bottom] = match.slice(1).map(Number);
    return { x: left, y: top, width: Math.max(0, right - left), height: Math.max(0, bottom - top) };
  }
  if (node.children.length === 0) return { x: 0, y: 0, width: 0, height: 0 };
  const frames = node.children.map(frameOf);
  const left = Math.min(...frames.map((frame) => frame.x));
  const top = Math.min(...frames.map((frame) => frame.y));
  const right = Math.max(...frames.map((frame) => frame.x + frame.width));
  const bottom = Math.max(...frames.map((frame) => frame.y + frame.height));
  return { x: left, y: top, width: right - left, height: bottom - top };
}

// Whether any of the node shows: Android says it is visible to the user, and it has a size.
export function isVisible(node) {
  if (node.attributes.displayed === "false") return false;
  const frame = frameOf(node);
  return frame.width > 0 && frame.height > 0;
}

// The nearest scrollable node holding the node, or null.
export function scrollAreaOf(node) {
  for (let ancestor = node.parent; ancestor; ancestor = ancestor.parent) {
    if (ancestor.attributes.scrollable === "true") return ancestor;
  }
  return null;
}

const blank = (text) => (text === undefined || text === "" ? null : text);

// The protocol's element of one node, without its handle or children.
export function describe(node) {
  const role = roleOf(node);
  const { text, hint, "content-desc": description, "resource-id": resourceId, enabled, selected, focused, checked } = node.attributes;
  // An empty EditText reports its hint as its text.
  const shown = role === "textbox" && text === hint ? "" : text;
  const name = blank(description) ?? (role === "textbox" ? blank(hint) : blank(shown));
  let elementText = null;
  if (TEXT_ROLES.has(role)) elementText = blank(shown) ?? blank(description);
  let value = null;
  if (role === "textbox") value = shown ?? "";
  else if (VALUE_ROLES.has(role)) value = checked === "true";
  const states = [];
  if (enabled !== "false") states.push("enabled");
  if (selected === "true") states.push("selected");
  if (focused === "true") states.push("focused");
  if ((role === "checkbox" || role === "switch") && value === true) states.push("checked");
  if (isVisible(node)) states.push("visible");
  return { role, name, test_id: testIdOf(resourceId), text: elementText, value, states, frame: frameOf(node) };
}

// Every node under (and with) node, depth first.
export function flatten(node) {
  return [node, ...node.children.flatMap(flatten)];
}

// The node at path in the tree, or null.
export function nodeAt(root, path) {
  return flatten(root).find((node) => node.path === path) ?? null;
}

// The node with key in the tree, or null.
export function nodeWithKey(root, key) {
  return flatten(root).find((node) => node.key === key) ?? null;
}
