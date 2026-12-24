// Finding by text: the elements whose whole text, as look gives it (page_model.mjs, textOf), is the one
// asked for. Playwright's own text query joins what an element's blocks and lines say with nothing
// between, so it knows "Ad" over "300 x 250" as "Ad300 x 250", which no reader sees.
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
      const inline = child.tagName !== "BR" && (getComputedStyle(child).display || "inline") === "inline";
      return inline ? textOf(child, known) : ` ${textOf(child, known)} `;
    };
    const button = node.tagName === "INPUT" && ["submit", "button", "reset"].includes(node.type);
    const text = button ? node.value : [...node.childNodes, ...(node.shadowRoot?.childNodes ?? [])].map(said).join("");
    known.set(node, text);
    return text;
  }

  // `selector` is the text and, when only the innermost of the elements that say it is wanted, `innermost`.
  function find(root, selector) {
    const { text, innermost } = JSON.parse(decodeURIComponent(selector));
    const wanted = squeeze(text);
    const known = new Map();
    const says = (node) => !["HTML", "HEAD", "SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "TITLE"].includes(node.tagName) && textOf(node, known).length >= wanted.length && squeeze(textOf(node, known)) === wanted;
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
