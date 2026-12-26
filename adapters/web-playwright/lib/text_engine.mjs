// Finding by text: the elements whose text, as look gives it (page_model.mjs, textOf), contains the one asked
// for, case ignored, or, for a whole text, is it, case-sensitive. The whole ones come first, then the shorter text
// before the longer. A line of an element's own that says it is as good as its whole text: "Ad" written over a box that says its size is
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

  // `selector` is the text; `containing`, when a part of an element's text is enough; and `innermost`, when only
  // the innermost of the elements that say it are wanted: one whose child says it as well or better is left out.
  function find(root, selector) {
    const { text, innermost, containing } = JSON.parse(decodeURIComponent(selector));
    const wanted = squeeze(text);
    if (wanted === "") return [];
    const known = new Map();
    const wantedInAnyCase = wanted.toLowerCase();
    // How a node says the text: 0 whole, 1 whole in another case, 2 as a part; null when it does not.
    const rankOf = (node, said) => {
      const saidInAnyCase = said.toLowerCase();
      if (!saidInAnyCase.includes(wantedInAnyCase)) return null;
      if (said === wanted || ownLines(node).includes(wanted)) return 0;
      if (!containing) return null;
      return saidInAnyCase === wantedInAnyCase ? 1 : 2;
    };
    const under = (node) => childrenOf(node).flatMap((child) => [child, ...under(child)]);
    const found = new Map();
    for (const node of under(root)) {
      if (["HTML", "HEAD", "SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "TITLE"].includes(node.tagName)) continue;
      const said = squeeze(textOf(node, known));
      const rank = rankOf(node, said);
      if (rank !== null) found.set(node, { rank, length: said.length });
    }
    const isInnermost = ([node, { rank }]) => !childrenOf(node).some((child) => found.has(child) && found.get(child).rank <= rank);
    return [...found]
      .filter((each) => !innermost || isInnermost(each))
      .sort(([, one], [, other]) => one.rank - other.rank || one.length - other.length)
      .map(([node]) => node);
  }

  return { query: (root, selector) => find(root, selector)[0] ?? null, queryAll: find };
}

// The locator, under scope, of the elements whose whole text is `text`, or, `containing`, that have it in their text.
// Playwright keeps the engine's order when this is the last locator of an `and`.
export function textLocator(scope, text, { innermost = false, containing = false } = {}) {
  // Percent-encoded, a quote too: Playwright splits a selector at a ">>" outside quotes.
  return scope.locator(`${TEXT_ENGINE_NAME}=${encodeURIComponent(JSON.stringify({ text, innermost, containing })).replaceAll("'", "%27")}`);
}
