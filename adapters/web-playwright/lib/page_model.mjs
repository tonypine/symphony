// The page's elements as the protocol's element model, built inside the page: look's tree of the
// page, the description of one element, and of the first `limit` of the elements a find's locator
// matched, in one call (Locator.evaluateAll hands them all over at once). Finding is Playwright's own query
// (locators.mjs), never a filter over this model. `inPage` is sent to the page whole (Playwright
// serializes its source), so it uses nothing from outside itself.
//
// Roles come from ARIA: an explicit role first, else the element's implicit one as Playwright
// computes it (so find's getByRole agrees with look, locators.mjs), mapped onto the protocol's
// closed list. Elements with no role of their own (a plain div or span) are left out
// and their children lifted, unless they carry the target's test id attribute or text of their
// own. Each element gets a handle the page keeps for as long as its document lives: the number the
// document got from the driver the first time it was read (`document`), and the element's own.
// An element of a page inside the page is said where the window shows it: `place` is that page's (frames.mjs).
export function inPage(element, { mode, attribute, document: number, within = null, depth = null, limit = null, place = null }) {
  const state = (window.__symphonyElements ??= { document: number, handles: new WeakMap(), elements: new Map(), next: 1 });

  const explicitRoles = {
    button: "button", link: "link", textbox: "textbox", searchbox: "textbox", combobox: "other",
    checkbox: "checkbox", radio: "other", spinbutton: "textbox", switch: "switch", menu: "menu", menubar: "menu",
    menuitem: "menuitem", menuitemcheckbox: "menuitem", menuitemradio: "menuitem",
    list: "list", listbox: "list", listitem: "listitem", option: "listitem", row: "row",
    cell: "cell", gridcell: "cell", columnheader: "cell", rowheader: "cell", tab: "tab",
    dialog: "dialog", alertdialog: "dialog", img: "image", image: "image", heading: "heading",
    paragraph: "text", status: "text", alert: "text", note: "text", group: "group", region: "group",
    form: "group", navigation: "group", main: "group", banner: "group", contentinfo: "group",
    complementary: "group", search: "group", toolbar: "group", tablist: "group", tabpanel: "group",
    grid: "group", table: "group", article: "group", document: "group", application: "group",
  };
  const transparentRoles = new Set(["generic", "none", "presentation"]);
  const namedFromContent = new Set(["button", "link", "listitem", "menuitem", "tab", "heading", "cell", "checkbox", "switch", "row"]);
  const withText = new Set(["text", "heading", "listitem", "cell", "button", "link", "menuitem", "tab"]);

  const squeeze = (text) => (text ?? "").replace(/\s+/g, " ").trim();

  function handleOf(node) {
    let handle = state.handles.get(node);
    if (!handle) {
      handle = `${state.document}.${state.next++}`;
      state.handles.set(node, handle);
      state.elements.set(handle, node);
    }
    return handle;
  }

  function implicitRole(node) {
    const tag = node.tagName.toLowerCase();
    if (tag === "a" && node.hasAttribute("href")) return "link";
    if (tag === "button" || tag === "summary") return "button";
    if (tag === "input") {
      const type = (node.getAttribute("type") ?? "").toLowerCase();
      if (type === "checkbox") return "checkbox";
      if (["button", "submit", "reset", "image", "file"].includes(type)) return "button";
      if (type === "hidden") return null;
      return ["radio", "range"].includes(type) ? "other" : "textbox";
    }
    if (tag === "textarea") return "textbox";
    if (tag === "select") return node.multiple || node.size > 1 ? "list" : "other";
    if (tag === "details") return "group";
    if (tag === "img") return "image";
    if (/^h[1-6]$/.test(tag)) return "heading";
    if (tag === "ul" || tag === "ol") return "list";
    if (tag === "li" || tag === "option") return "listitem";
    if (tag === "tr") return "row";
    if (tag === "td" || tag === "th") return "cell";
    if (tag === "dialog") return "dialog";
    if (tag === "p" || tag === "output") return "text";
    // A separator, a progress bar, a meter and a figure, which find's "other" holds (locators.mjs).
    if (["hr", "progress", "meter", "figure"].includes(tag)) return "other";
    if (["nav", "main", "fieldset", "article", "aside", "table"].includes(tag)) return "group";
    // A section or form is a landmark only when it is named; a header or footer only outside a
    // sectioning element.
    if (["section", "form"].includes(tag)) return squeeze(node.getAttribute("aria-label")) || squeeze(node.getAttribute("aria-labelledby")) ? "group" : null;
    if (["header", "footer"].includes(tag)) return node.parentElement?.closest("article, aside, main, nav, section") ? null : "group";
    if (node.isContentEditable && node.parentElement && !node.parentElement.isContentEditable) return "textbox";
    return null;
  }

  function ownText(node) {
    return squeeze(Array.from(node.childNodes, (child) => (child.nodeType === Node.TEXT_NODE ? child.textContent : "")).join(" "));
  }

  const isNeverShown = (node) => ["script", "style", "template", "noscript", "head", "meta", "link"].includes(node.tagName.toLowerCase());

  // The role the element has of its own, explicit or implicit, in the protocol's list; null for one with none. An
  // iframe is a group whatever hides its role: it holds the elements of the page it shows (driver.mjs, treeOf).
  function ownRoleOf(node) {
    if (node === document.documentElement) return "window";
    if (isNeverShown(node)) return null;
    const explicit = (node.getAttribute("role") ?? "").trim().split(/\s+/)[0];
    if (explicit && !transparentRoles.has(explicit)) return explicitRoles[explicit] ?? "other";
    if (node.tagName === "IFRAME") return "group";
    return transparentRoles.has(explicit) ? null : implicitRole(node);
  }

  // The element's role in the protocol's list; null for an element left out of the tree.
  function roleOf(node) {
    const role = ownRoleOf(node);
    if (role || isNeverShown(node)) return role;
    if (attribute && node.hasAttribute(attribute)) return ownText(node) ? "text" : "group";
    return ownText(node) ? "text" : null;
  }

  function isRendered(node) {
    const style = getComputedStyle(node);
    return style.display !== "none" && style.visibility !== "hidden";
  }

  // A name from content as Playwright's getByRole computes it (accname): the text as written, so
  // CSS text-transform never shows; an element not displayed inline set apart by spaces, as a cell
  // or a block is; a child's own label or alt in place of its content; hidden children left out,
  // unless the element itself is hidden.
  function contentName(node, rendered) {
    return Array.from(node.childNodes, (child) => {
      if (child.nodeType === Node.TEXT_NODE) return child.textContent;
      if (child.nodeType !== Node.ELEMENT_NODE) return "";
      if (child.getAttribute("aria-hidden") === "true" || (rendered && !isRendered(child))) return "";
      const label = child.getAttribute("aria-label")?.trim() || (child.tagName === "IMG" ? child.getAttribute("alt") : null) || contentName(child, rendered);
      const inline = child.tagName !== "BR" && (getComputedStyle(child).display || "inline") === "inline";
      return inline ? label : ` ${label} `;
    }).join("");
  }

  // An element's whole text, which find compares (text_engine.mjs): what a block, a line or a cell says is apart
  // from what is beside it, as a reader sees it, and what the page leaves out of its layout is not in it.
  function textOf(node) {
    return [...node.childNodes, ...(node.shadowRoot?.childNodes ?? [])].map((child) => {
      if (child.nodeType === Node.TEXT_NODE) return child.textContent;
      if (child.nodeType !== Node.ELEMENT_NODE || ["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE"].includes(child.tagName)) return "";
      const display = getComputedStyle(child).display || "inline";
      if (display === "none") return "";
      return child.tagName !== "BR" && display === "inline" ? textOf(child) : ` ${textOf(child)} `;
    }).join("");
  }

  function nameOf(node, role) {
    const label = node.getAttribute("aria-label");
    if (label) return squeeze(label);
    const labelledBy = node.getAttribute("aria-labelledby");
    if (labelledBy) {
      const text = squeeze(labelledBy.split(/\s+/).map((id) => document.getElementById(id)?.textContent ?? "").join(" "));
      if (text) return text;
    }
    if (node.labels?.length) return squeeze(Array.from(node.labels, (each) => each.textContent).join(" "));
    if (role === "image") return node.getAttribute("alt") || null;
    if (namedFromContent.has(role)) return squeeze(contentName(node, isRendered(node))).slice(0, 200) || null;
    return node.getAttribute("title") || null;
  }

  function valueOf(node) {
    const tag = node.tagName.toLowerCase();
    if (tag === "input" && ["checkbox", "radio"].includes((node.type ?? "").toLowerCase())) return null;
    if (tag === "input" || tag === "textarea") return node.value;
    if (tag === "select") return node.selectedOptions[0]?.textContent ?? null;
    if (node.isContentEditable) return node.textContent;
    return null;
  }

  const MAX_URL_LENGTH = 2048;

  function resolved(address) {
    try {
      return new URL(address, document.baseURI).href;
    } catch {
      return address;
    }
  }

  // Where a link goes, or the file an image shows: none for a picture whose data is in the page.
  function urlOf(node) {
    const tag = node.tagName.toLowerCase();
    const link = ["a", "area"].includes(tag) ? node.getAttribute("href") : null;
    const url = link === null ? (tag === "img" ? node.currentSrc || node.src : "") : resolved(link);
    return /^(data|blob):/.test(url) ? "" : url.slice(0, MAX_URL_LENGTH);
  }

  // The element model's optional fields: each only on an element that has it.
  function optionalFieldsOf(node) {
    const said = {};
    const url = urlOf(node);
    if (url) said.url = url;
    if (url && node.getAttribute("target")?.toLowerCase() === "_blank" && node.tagName.toLowerCase() !== "img") said.opens_new_tab = true;
    if (node.placeholder) said.placeholder = node.placeholder;
    return said;
  }

  // The node's state, "visible" when some of it is in view and "out_of_view" when a scroll would bring it there, and
  // the `box` that is seen of it; null when it is hidden: not laid out, or cut off by what does not scroll.
  function viewOf(node) {
    if (!node.isConnected || place?.hidden) return null;
    const style = getComputedStyle(node);
    if (style.visibility === "hidden" || style.display === "none") return null;
    const rect = node.getBoundingClientRect();
    if (rect.width === 0 && rect.height === 0) return null;
    let box = { left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom };
    let state = "visible";
    let isFixed = style.position === "fixed";
    // Cuts the box to the clip. One wholly outside it is hidden, unless a scroll brings it in: then what is
    // seen of it from further out is seen where the clip is.
    const cutTo = (clip, reachable) => {
      const cut = { left: Math.max(box.left, clip.left), top: Math.max(box.top, clip.top), right: Math.min(box.right, clip.right), bottom: Math.min(box.bottom, clip.bottom) };
      const [missedAcross, missedDown] = [cut.right <= cut.left, cut.bottom <= cut.top];
      const missed = missedAcross || missedDown;
      if (missed && !reachable({ missedAcross, missedDown })) return false;
      if (missed) state = "out_of_view";
      box = missed ? clip : cut;
      return true;
    };
    const scrolls = (overflow) => /(auto|scroll)/.test(overflow);
    for (let ancestor = node.parentElement; ancestor; ancestor = ancestor.parentElement) {
      const { display, overflowX, overflowY, position } = getComputedStyle(ancestor);
      if (display === "none") return null;
      isFixed ||= position === "fixed";
      if (!/(auto|scroll|hidden|clip)/.test(overflowX + overflowY)) continue;
      const { left, top, right, bottom } = ancestor.getBoundingClientRect();
      if (!cutTo({ left, top, right, bottom }, ({ missedAcross, missedDown }) => (!missedAcross || scrolls(overflowX)) && (!missedDown || scrolls(overflowY)))) return null;
    }
    // The page scrolls to what is on it, never to what is fixed to the window or before its corner.
    const root = document.documentElement;
    const locked = [root, document.body].some((each) => each && /(hidden|clip)/.test(getComputedStyle(each).overflowY));
    const onPage = () =>
      !isFixed && !locked && box.right + window.scrollX > 0 && box.bottom + window.scrollY > 0 && box.left + window.scrollX < root.scrollWidth && box.top + window.scrollY < root.scrollHeight;
    if (!cutTo({ left: 0, top: 0, right: window.innerWidth, bottom: window.innerHeight }, onPage)) return null;
    // What this page has in its own window and the window around it does not show, a scroll there brings into view.
    if (place && !(place.seen && cutTo(place.seen, () => false))) state = "out_of_view";
    return { state, box };
  }

  const viewStateOf = (node) => viewOf(node)?.state ?? null;

  const inWindow = ({ x, y, width, height }) =>
    place ? { x: place.x + x * place.scale, y: place.y + y * place.scale, width: width * place.scale, height: height * place.scale } : { x, y, width, height };

  // Where the window shows the page an iframe holds (frames.mjs).
  function framePlaceOf(iframe) {
    const view = viewOf(iframe);
    if (!view || iframe.offsetWidth === 0) return { hidden: true };
    const rect = iframe.getBoundingClientRect();
    const { paddingLeft, paddingTop } = getComputedStyle(iframe);
    const scale = rect.width / iframe.offsetWidth;
    const corner = { x: rect.left + (iframe.clientLeft + parseFloat(paddingLeft)) * scale, y: rect.top + (iframe.clientTop + parseFloat(paddingTop)) * scale };
    const across = (value) => (value - corner.x) / scale;
    const down = (value) => (value - corner.y) / scale;
    const { left, top, right, bottom } = view.box;
    const { x, y } = inWindow({ ...corner, width: 0, height: 0 });
    return { x, y, scale: scale * (place?.scale ?? 1), seen: view.state === "visible" ? { left: across(left), top: down(top), right: across(right), bottom: down(bottom) } : null, hidden: false };
  }

  // A control the page draws nowhere is in view where its label is, as a click on it goes to the label: a radio
  // or a checkbox kept for the keyboard and drawn as the label around it.
  function viewStateOfLabels(node) {
    const states = Array.from(node.labels ?? [], viewStateOf);
    return states.includes("visible") ? "visible" : (states.find(Boolean) ?? null);
  }

  function statesOf(node) {
    const states = [];
    if (!node.disabled && node.getAttribute("aria-disabled") !== "true") states.push("enabled");
    if (node.getAttribute("aria-selected") === "true" || node.selected === true) states.push("selected");
    if (!["", "false"].includes(node.getAttribute("aria-current")?.trim() ?? "")) states.push("current");
    if (document.activeElement === node) states.push("focused");
    if (node.getAttribute("aria-expanded") === "true" || (node.tagName === "DETAILS" && node.open)) states.push("expanded");
    if (node.checked === true || node.getAttribute("aria-checked") === "true") states.push("checked");
    const viewState = viewStateOf(node) ?? viewStateOfLabels(node);
    if (viewState) states.push(viewState);
    return states;
  }

  // The page as its visitor sees it: the root element stands for it, and gives it its handle.
  function describeWindow() {
    const frame = { x: 0, y: 0, width: window.innerWidth, height: window.innerHeight };
    return { role: "window", name: document.title || null, test_id: null, text: null, value: null, states: ["enabled", "visible"], frame, handle: handleOf(document.documentElement) };
  }

  function describe(node, role = roleOf(node) ?? "group") {
    if (role === "window") return describeWindow();
    const rect = node.getBoundingClientRect();
    const testId = attribute ? node.getAttribute(attribute) : null;
    return {
      role,
      name: nameOf(node, role),
      test_id: testId || null,
      text: withText.has(role) ? squeeze(textOf(node)).slice(0, 2000) || null : null,
      value: valueOf(node),
      ...optionalFieldsOf(node),
      states: statesOf(node),
      frame: inWindow(rect),
      handle: handleOf(node),
    };
  }

  // The described children of node: its children with a role, and the children of those without.
  function childrenOf(node, levels) {
    const found = [];
    for (const child of node.children) {
      const role = roleOf(child);
      if (role) found.push(tree(child, role, levels));
      else found.push(...childrenOf(child, levels));
    }
    return found;
  }

  function tree(node, role, levels) {
    const described = describe(node, role);
    if (levels === null || levels > 1) described.children = childrenOf(role === "window" ? document.body : node, levels === null ? null : levels - 1);
    return described;
  }

  const resolve = (handle) => {
    const node = state.elements.get(handle);
    return node?.isConnected ? node : null;
  };

  switch (mode) {
    case "describe":
      return describe(element);
    // What a refusal says is in the way: one with no role of its own is said by its `tag`.
    case "describe_obstacle":
      return { ...describe(element), tag: ownRoleOf(element) ? null : element.tagName.toLowerCase() };
    case "frame_place":
      return framePlaceOf(element);
    case "describe_all":
      return { elements: (limit === null ? element : element.slice(0, limit)).map((node) => describe(node)), matched: element.length };
    case "tree": {
      const root = within === null ? document.documentElement : resolve(within);
      return root && tree(root, roleOf(root) ?? "group", depth);
    }
    default:
      throw new Error(`unknown page model mode ${mode}`);
  }
}
