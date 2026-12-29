// The scroll area at a target, scrolled to its top or bottom from inside the page, past what it loads there. The
// `inPage…` functions are sent to the page whole (Playwright serializes their source), so they use nothing from
// outside themselves. What waits does so here and not in the page: one that lets no script run (a sandboxed iframe)
// runs no timer either, and prints an error for each it is asked for.
import { setTimeout as pause } from "node:timers/promises";

// The scroll area `held` names (inPageScrollArea) put at the edge, and again each time it is no longer there (a page of
// rows loaded, earlier ones put before it), until it stayed there for `restMs`. A turn takes `turnMs` at most, so the
// caller stops between two when Symphony gave up on the call. `ask` gets a page's answer in time.
export async function scrollToEdgeForATurn(held, { edge, restMs, turnMs, pollMs, ask }) {
  const isMovedToEdge = () => ask(held.evaluate(inPageMoveToEdge, edge));
  const started = Date.now();
  let restedSince = started;
  let rounds = 0;
  let rested = false;
  while (!rested && Date.now() - started < turnMs) {
    if (await isMovedToEdge()) {
      rounds += 1;
      restedSince = Date.now();
    }
    await pause(pollMs);
    rested = Date.now() - restedSince >= restMs && !(await isMovedToEdge());
  }
  return { rested, rounds, ...(await ask(held.evaluate(inPageScrollAreaShown))) };
}

// The nearest element to the target, itself first, that scrolls vertically, else the page, which is also the one of the
// window; and whether it is the page.
export function inPageScrollArea(element, point) {
  const { documentElement: root, body } = document;
  const scrollsByStyle = (node) => /(auto|scroll|overlay)/.test(getComputedStyle(node).overflowY);
  // The body's overflow is the page's, unless the root element has one of its own.
  const page = body && scrollsByStyle(body) && getComputedStyle(root).overflowY !== "visible" ? body : document.scrollingElement;

  let area = element ?? document.elementFromPoint(point.x, point.y);
  while (area && area !== body && area !== root && !(scrollsByStyle(area) && area.scrollHeight > area.clientHeight)) area = area.parentElement;
  const isPage = !area || area === body || area === root;
  return { area: isPage ? page : area, isPage };
}

// Whether the area was not at its edge yet. Past the edge either way: the browser stops at it, also in an area laid out
// from its bottom up.
function inPageMoveToEdge({ area }, edge) {
  const before = area.scrollTop;
  area.scrollTo({ top: edge === "bottom" ? area.scrollHeight : -area.scrollHeight, behavior: "instant" });
  return Math.abs(area.scrollTop - before) >= 1;
}

// Where the area is, and the first and last text it shows.
function inPageScrollAreaShown({ area, isPage }) {
  const box = isPage ? { x: 0, y: 0, width: window.innerWidth, height: window.innerHeight } : area.getBoundingClientRect();
  const frame = { x: box.x, y: box.y, width: box.width, height: box.height };
  const shown = { top: Math.max(frame.y, 0), bottom: Math.min(frame.y + frame.height, window.innerHeight) };

  const isShown = (text) => {
    if (!text.data.trim() || getComputedStyle(text.parentElement).visibility !== "visible") return false;
    const range = document.createRange();
    range.selectNodeContents(text);
    return Array.from(range.getClientRects()).some(({ y, width, height }) => width > 1 && height > 1 && y + height / 2 >= shown.top && y + height / 2 <= shown.bottom);
  };
  // A row's whole text, when part of it is in an inline element (a bold word, a link).
  const lineOf = (text) => {
    let line = text.parentElement;
    while (line !== area && line.parentElement && getComputedStyle(line).display === "inline") line = line.parentElement;
    return line.textContent.replace(/\s+/g, " ").trim().slice(0, 200);
  };
  const texts = [];
  const walker = document.createTreeWalker(area, NodeFilter.SHOW_TEXT);
  while (walker.nextNode()) if (isShown(walker.currentNode)) texts.push(walker.currentNode);
  const visible = { first: texts.length ? lineOf(texts[0]) : null, last: texts.length ? lineOf(texts[texts.length - 1]) : null };

  return { scroll_area: frame, visible };
}

// What a scroll with no target scrolls: the page, or, when the page does not scroll the way asked (an app
// laid out to the window), the scroll area at the middle of the window; null when neither does. Sent to the page
// whole, as above.
export function inPageWindowScrollArea({ sideways }) {
  const { documentElement: root, body } = document;
  const overflowOf = (node) => (sideways ? getComputedStyle(node).overflowX : getComputedStyle(node).overflowY);
  const isLonger = (node) => (sideways ? node.scrollWidth > node.clientWidth : node.scrollHeight > node.clientHeight);
  const scrollsByStyle = (node) => /(auto|scroll|overlay)/.test(overflowOf(node));

  // The body has a scroll of its own only when the root element has one too; else its overflow is the page's.
  if (body && scrollsByStyle(body) && overflowOf(root) !== "visible" && isLonger(body)) return body;
  const page = document.scrollingElement ?? root;
  const isHeld = [root, body].some((node) => node && /(hidden|clip)/.test(overflowOf(node)));
  if (isLonger(page) && !isHeld) return page;

  let area = document.elementFromPoint(window.innerWidth / 2, window.innerHeight / 2);
  while (area && !(scrollsByStyle(area) && isLonger(area))) area = area.parentElement;
  return area;
}

// Scrolls an area by a distance at once, answering how far it moved. Sent to the page whole, as above.
export function inPageScrollBy(area, { x, y }) {
  const before = { x: area.scrollLeft, y: area.scrollTop };
  area.scrollBy({ left: x, top: y, behavior: "instant" });
  return { x: area.scrollLeft - before.x, y: area.scrollTop - before.y };
}

// Whether anything scrolls at a page's point: an element there, or the page. Sent to the page whole, as above.
export function inPageScrollsAt({ x, y }) {
  const page = document.scrollingElement ?? document.documentElement;
  const isLonger = (node) => node.scrollHeight > node.clientHeight || node.scrollWidth > node.clientWidth;
  let node = document.elementFromPoint(x, y);
  while (node && node !== document.body && node !== document.documentElement) {
    const { overflowX, overflowY } = getComputedStyle(node);
    if (/(auto|scroll|overlay)/.test(overflowY + overflowX) && isLonger(node)) return true;
    node = node.parentElement;
  }
  return isLonger(page);
}
