// How a text an element has says the text asked for: compared as a person reads it, white space collapsed and
// case ignored. The order of a find by text, the same file in the native adapters; a web page's is text_engine.mjs's,
// which runs in the page.
export const squeezed = (text) => text.replace(/\s+/g, " ").trim();

// Null when `said` does not contain `wanted`, or that is blank; else its rank (0 the whole text, 1 the whole in another case, 2 a part
// of it) and its length, for compareTextMatches.
export function matchText(said, wanted) {
  const [whole, asked] = [squeezed(said ?? ""), squeezed(wanted)];
  if (asked === "" || !whole.toLowerCase().includes(asked.toLowerCase())) return null;
  const rank = whole === asked ? 0 : whole.toLowerCase() === asked.toLowerCase() ? 1 : 2;
  return { rank, length: whole.length };
}

// Orders matches: the whole text first, then the shorter text before the longer.
export const compareTextMatches = (one, other) => one.rank - other.rank || one.length - other.length;
