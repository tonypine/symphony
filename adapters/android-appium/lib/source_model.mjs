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
// The page source is read for look only (and the gaps driver.mjs names). A find is UiAutomator2's
// own: one XPath (xpathOf) it evaluates on the device, each element found read from the attributes
// its answer carries (describeNative). Each node of a look has a path, its XPath from the root by position
// among siblings of its class, narrowed by its resource-id or text (boundQueryOf), which
// UiAutomator2's XPath finds the element by the first time the look's handle is used, and a key, the
// same path with its window named by package and bounds instead of position. A resource-id is the
// test id without its package: com.example:id/save is save.

import { squeezed } from "./text_match.mjs";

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
  "android.widget.RadioGroup": "group",
  "android.app.Dialog": "dialog",
  hierarchy: "window",
};

// A menu's entries are TextViews titled android:id/title (a context menu's, an options menu's).
const MENU_ITEM_ID = "android:id/title";
const TEXT_ROLES = new Set(["text", "heading", "listitem", "cell", "button", "link", "menuitem", "tab"]);
const VALUE_ROLES = new Set(["textbox", "checkbox", "switch"]);
// The controls that show which of their items is chosen, as the web's select does, each with what
// tells that item's element within it: a spinner holds only the one chosen.
const CHOOSERS = {
  "android.widget.Spinner": { isChosen: (attributes) => Boolean(attributes.text), xpath: './/*[@text != ""]' },
  "android.widget.RadioGroup": { isChosen: (attributes) => attributes.checked === "true", xpath: './/*[@checked="true"]' },
};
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

const blank = (text) => (text === undefined || text === "" ? null : text);

// The XPath, from a control of CHOOSERS itself, of the item chosen in it; null for any other class.
export function chosenItemXpathOf(attributes) {
  return CHOOSERS[attributes.class ?? ""]?.xpath ?? null;
}

// The text of the item chosen in a control of CHOOSERS, from the page source's nodes.
function chosenItemOf(node) {
  const chooser = CHOOSERS[node.type];
  if (!chooser) return null;
  const [, ...within] = flatten(node);
  return blank(within.find(({ attributes }) => chooser.isChosen(attributes))?.attributes.text);
}

// The protocol's element of one node, without its handle or children.
export function describe(node) {
  const role = roleOf(node);
  const { text, hint, "content-desc": description, "resource-id": resourceId, enabled, selected, focused, checked } = node.attributes;
  // An empty EditText reports its hint as its text.
  const shown = role === "textbox" && text === hint ? "" : text;
  const name = blank(description) ?? (role === "textbox" ? blank(hint) : blank(shown));
  let elementText = null;
  if (TEXT_ROLES.has(role)) elementText = blank(shown) ?? blank(description);
  let value = chosenItemOf(node);
  if (role === "textbox") value = shown ?? "";
  else if (VALUE_ROLES.has(role)) value = checked === "true";
  const states = [];
  if (enabled !== "false") states.push("enabled");
  if (selected === "true") states.push("selected");
  if (focused === "true") states.push("focused");
  if ((role === "checkbox" || role === "switch") && value === true) states.push("checked");
  if (isVisible(node)) states.push("visible");
  const element = { role, name, test_id: testIdOf(resourceId), text: elementText, value, states, frame: frameOf(node) };
  if (blank(hint)) element.placeholder = hint;
  return element;
}

// The attributes describeNative reads of one element through UiAutomator2, besides its rect.
export const NATIVE_ATTRIBUTES = ["class", "resource-id", "content-desc", "text", "hint", "checked", "enabled", "selected", "focused", "displayed", "scrollable"];

// The protocol's element of one element's own attributes (NATIVE_ATTRIBUTES, by name) and rect, as
// UiAutomator2 answers them.
export function describeNative(attributes, rect) {
  const strings = Object.fromEntries(Object.entries(attributes).filter(([, value]) => value !== null && value !== undefined).map(([key, value]) => [key, String(value)]));
  const right = (Number(rect?.x) || 0) + Math.max(0, Number(rect?.width) || 0);
  const bottom = (Number(rect?.y) || 0) + Math.max(0, Number(rect?.height) || 0);
  strings.bounds = `[${Number(rect?.x) || 0},${Number(rect?.y) || 0}][${right},${bottom}]`;
  return describe({ type: strings.class ?? "", attributes: strings, children: [] });
}

// A string as an XPath 1.0 literal: quoted by the kind of quote it does not hold, or joined with
// concat() when it holds both.
export function xpathString(text) {
  const value = String(text);
  if (!value.includes('"')) return `"${value}"`;
  if (!value.includes("'")) return `'${value}'`;
  return `concat(${value.split('"').map((part) => `"${part}"`).join(`, '"', `)})`;
}

const classesWithRole = (wanted) => Object.keys(ROLES).filter((type) => ROLES[type] === wanted && type.includes("."));
const anyClassOf = (classes) => classes.map((type) => `@class=${xpathString(type)}`).join(" or ");
const both = (...conditions) => conditions.map((condition) => `(${condition})`).join(" and ");
const either = (...conditions) => conditions.map((condition) => `(${condition})`).join(" or ");
const MENU_ITEM = `@resource-id=${xpathString(MENU_ITEM_ID)}`;
const isBlank = (attribute) => `not(@${attribute}) or @${attribute}=""`;

// The XPath condition of the nodes roleOf gives role, or null for a role it gives no node.
function roleCondition(role) {
  if (role === "menuitem") return MENU_ITEM;
  if (!["list", "group", "other"].includes(role) && classesWithRole(role).length === 0) return null;
  const groups = anyClassOf(classesWithRole("group"));
  const scrollable = '@scrollable="true"';
  const classes = {
    list: either(anyClassOf(classesWithRole("list")), both(groups, scrollable)),
    group: both(groups, `not(${scrollable})`),
    other: `not(${anyClassOf(Object.keys(ROLES).filter((type) => type.includes(".")))})`,
  }[role] ?? anyClassOf(classesWithRole(role));
  return both(`not(${MENU_ITEM})`, classes);
}

const TEXTBOX = roleCondition("textbox");
const WITH_TEXT = either(...[...TEXT_ROLES].map(roleCondition).filter(Boolean));

// A node's text is its text, else its content description.
const textCondition = (compare) => either(compare("text"), both(isBlank("text"), compare("content-desc")));

// Whether an attribute contains the text, white space collapsed and case ignored. XPath 1.0 has no lower-case(): the
// letters the text has are translated to their lower case, and no others.
function containsInAnyCase(attribute, text) {
  const wanted = squeezed(text).toLowerCase();
  const letters = [...new Set(wanted)].filter((letter) => letter.toUpperCase() !== letter && letter.toUpperCase().length === letter.length);
  const [from, to] = [`\u00a0${letters.map((letter) => letter.toUpperCase()).join("")}`, ` ${letters.join("")}`];
  return `contains(normalize-space(translate(@${attribute}, ${xpathString(from)}, ${xpathString(to)})), ${xpathString(wanted)})`;
}

// A find's fields as one XPath UiAutomator2 evaluates on the device over the app's hierarchy, from
// the root or from the `within` element: each field as describe reads it, so a find agrees with
// look. A role is the view classes mapped onto it (a scrollable group is a list, a menu's title a
// menuitem); a test id is the resource-id after its package's ":id/"; a name is the content
// description, else a text box's hint or another element's text (a text box's text is what was
// typed into it, its value); a text is the text, else the content description, of the roles with
// a text. Every node is the app's package's: the system bars and the keyboard are not the app's.
// Every comparison is exact and case-sensitive, but with `partOfText` the text is one the node's own contains and is not
// (text_match.mjs): a find by text asks for the whole ones first, then for these. With `partOfName` a name is one the
// node's own contains, in any case. With a limit, the XPath keeps the first `limit`
// nodes in document order, so the device sends no more. A role no node has finds nothing: null.
export function xpathOf({ role, name, test_id: testId, text }, appPackage, { within = false, limit = null, partOfText = false, partOfName = false } = {}) {
  const conditions = [`@package=${xpathString(appPackage)}`];
  if (role !== undefined) {
    const ofRole = roleCondition(role);
    if (ofRole === null) return null;
    conditions.push(ofRole);
  }
  // A resource id has no space, so the id followed by one ends it.
  if (testId !== undefined) conditions.push(either(`@resource-id=${xpathString(testId)} and not(contains(@resource-id, ":id/"))`, `contains(concat(@resource-id, " "), ${xpathString(`:id/${testId} `)})`));
  if (name !== undefined) {
    const says = (attribute) => (partOfName ? containsInAnyCase(attribute, name) : `@${attribute}=${xpathString(name)}`);
    const named = either(both(TEXTBOX, says("hint")), both(`not(${TEXTBOX})`, says("text")));
    conditions.push(either(says("content-desc"), both(isBlank("content-desc"), named)));
  }
  if (text !== undefined) {
    const isWhole = textCondition((attribute) => `@${attribute}=${xpathString(text)}`);
    conditions.push(WITH_TEXT);
    if (partOfText) conditions.push(textCondition((attribute) => containsInAnyCase(attribute, text)), `not(${isWhole})`);
    else conditions.push(isWhole);
  }
  const all = `${within ? "." : ""}//*[${both(...conditions)}]`;
  return limit === null ? all : `(${all})[position() <= ${limit}]`;
}

// What makes an element alike the one described natively, as XPath conditions: its class,
// resource-id and text or content description.
function alikeConditions(attributes) {
  const alike = [`@class=${xpathString(attributes.class ?? "")}`];
  if (attributes["resource-id"]) alike.push(`@resource-id=${xpathString(attributes["resource-id"])}`);
  if (attributes.text) alike.push(`@text=${xpathString(attributes.text)}`);
  else if (attributes["content-desc"]) alike.push(`@content-desc=${xpathString(attributes["content-desc"])}`);
  return alike.join(" and ");
}

// The XPath of the app's elements alike one described natively, in document order.
export function xpathOfElementsAlike(attributes, appPackage) {
  return `//*[@package=${xpathString(appPackage)} and ${alikeConditions(attributes)}]`;
}

// The app's nodes of a page source (appWindowsOf) alike one described natively, in document order:
// UiAutomator2 dumps the page source and evaluates xpathOfElementsAlike from the same tree, so the
// n-th of these is the n-th element that XPath finds.
export function nodesAlike(root, attributes) {
  const same = (node, name) => (node.attributes[name] ?? "") === (attributes[name] ?? "");
  return flatten(root).filter((node) => {
    if ((node.attributes.class ?? node.type) !== (attributes.class ?? "")) return false;
    if (attributes["resource-id"] && !same(node, "resource-id")) return false;
    if (attributes.text) return same(node, "text");
    return !attributes["content-desc"] || same(node, "content-desc");
  });
}

// The XPath of the scroll areas an element lies in, from the element itself: its app's scrollable
// ancestors, outermost first, so the last is its own scroll area. UiAutomator2 evaluates it on the
// device from the element's own node in the whole hierarchy (while limitXPathContextScope is false),
// so the area is the element's by identity, not an area holding an element alike it.
export function xpathOfScrollAreasAround(appPackage) {
  return `ancestor::*[@package=${xpathString(appPackage)} and @scrollable="true"]`;
}

// An XPath string literal, or null for a text holding both kinds of quote.
function xpathLiteral(text) {
  if (!text.includes('"')) return `"${text}"`;
  return text.includes("'") ? null : `'${text}'`;
}

// The XPath of a look's node, narrowed by its resource-id, else its text: a view that changed since
// the look finds nothing there rather than another element at the same place.
export function boundQueryOf(node) {
  const resourceId = blank(node.attributes["resource-id"]);
  const shown = blank(node.attributes.text);
  const [attribute, value] = resourceId !== null ? ["resource-id", resourceId] : ["text", shown];
  const quoted = value === null ? null : xpathLiteral(value);
  return quoted === null ? node.path : `${node.path}[@${attribute}=${quoted}]`;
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
