// Finding by text: the elements whose whole text, as look gives it (page_model.mjs, textOf), is the one
// asked for, and those with a line of their own that says it: "Ad" written over a box that says its size is
// a word a reader sees alone. Playwright's own text query joins what an element's blocks and lines say with
// nothing between, so it knows "Ad" over "300 x 250" as "Ad300 x 250", which no reader sees.
export const TEXT_ENGINE_NAME = "symphony-text";

// The selector engine. It runs in the page, so it uses nothing from outside itself.
export function textEngine() {
  const squeeze = (text) => text.replace(/\s+/g, " ").trim();
  const childrenOf = (node) => [...node.children, ...(node.shadowRoot?.children ?? [])];

  // An element's text: apart from what is beside it, unless it is laid out inline, a line break too.
  function textOf(node, known) {
    if (known.has(node)) return known.get(node);
    const said = (child) => {
      if (child.nodeType === Node.TEXT_NODE) return child.textContent;
      if (child.nodeType !== Node.ELEMENT_NODE || ["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE"].includes(child.tagName)) return "";
      // What the page leaves out of its layout is in nobody's text.
      const display = getComputedStyle(child).display || "inline";
      if (display === "none") return "";
      return child.tagName !== "BR" && display === "inline" ? textOf(child, known) : ` ${textOf(child, known)} `;
    };
    const button = node.tagName === "INPUT" && ["submit", "button", "reset"].includes(node.type);
    const text = button ? node.value : [...node.childNodes, ...(node.shadowRoot?.childNodes ?? [])].map(said).join("");
    known.set(node, text);
    return text;
  }

  // The lines of its own an element says beside what its children say: each run of text written in it with
  // a block or a line break, or nothing, on each side.
  function ownLines(node) {
    const displayOf = (each) => getComputedStyle(each).display || "inline";
    // What a reader sees beside a text: a comment, and what the page leaves out of its layout, is passed over.
    const beside = (text, side) => {
      for (let each = text[side]; each; each = each[side]) {
        if (each.nodeType === Node.TEXT_NODE || (each.nodeType === Node.ELEMENT_NODE && displayOf(each) !== "none")) return each;
      }
      return null;
    };
    const apart = (each) => !each || (each.nodeType === Node.ELEMENT_NODE && (each.tagName === "BR" || displayOf(each) !== "inline"));
    const alone = (child) => child.nodeType === Node.TEXT_NODE && apart(beside(child, "previousSibling")) && apart(beside(child, "nextSibling"));
    return [...node.childNodes].filter(alone).map((child) => squeeze(child.textContent)).filter(Boolean);
  }

  // `selector` is the text and, when only the innermost of the elements that say it is wanted, `innermost`.
  function find(root, selector) {
    const { text, innermost } = JSON.parse(decodeURIComponent(selector));
    const wanted = squeeze(text);
    const known = new Map();
    const says = (node) => !["HTML", "HEAD", "SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "TITLE"].includes(node.tagName) && textOf(node, known).length >= wanted.length && (ownLines(node).includes(wanted) || squeeze(textOf(node, known)) === wanted);
    const under = (node) => childrenOf(node).flatMap((child) => [child, ...under(child)]);
    const saying = under(root).filter(says);
    if (!innermost) return saying;
    const all = new Set(saying);
    return saying.filter((node) => !childrenOf(node).some((child) => all.has(child)));
  }

  return { query: (root, selector) => find(root, selector)[0] ?? null, queryAll: find };
}

// The locator, under scope, of the elements whose whole text is `text`.
export function textLocator(scope, text, { innermost = false } = {}) {
  // Percent-encoded, a quote too: Playwright splits a selector at a ">>" outside quotes.
  return scope.locator(`${TEXT_ENGINE_NAME}=${encodeURIComponent(JSON.stringify({ text, innermost })).replaceAll("'", "%27")}`);
}
