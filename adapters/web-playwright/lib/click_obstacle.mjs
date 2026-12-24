// What keeps a click from reaching an element, told in the page before Playwright is asked to click: it
// waits out its whole bound for an element that is hidden or covered, and says so only in its log.
//
// The rule is Playwright's own: the click lands in the middle of the part of the element that is in the
// window, scrolled there when it is not, and must hit the element, something in it, or the button or link
// it is in.

// Sent to the page whole, so it uses nothing from outside itself. Answers null when a click reaches the
// element, else `{ reason }`: `hidden`, `no_size`, `off_screen`, `covered` by an element beside it, or
// `passed_through` to one that holds it. With `covering`, answers the element hit in its place, or null.
export function inPageClickObstacle(node, { covering = false } = {}) {
  const answer = (reason, hit = null) => (covering ? hit : { reason });
  // Gone from the page is Playwright's to say; an element drawn by its children alone has no box to judge.
  if (!node.isConnected || getComputedStyle(node).display === "contents") return null;
  if (node.getClientRects().length === 0 || getComputedStyle(node).visibility !== "visible") return answer("hidden");
  const box = node.getBoundingClientRect();
  if (box.width === 0 || box.height === 0) return answer("no_size");

  const parentOf = (element) => element.assignedSlot ?? element.parentElement ?? element.getRootNode().host ?? null;
  const holds = (outer, inner) => {
    for (let element = inner; element; element = parentOf(element)) if (element === outer) return true;
    return false;
  };
  const isField = node.matches("input, textarea, select") || node.isContentEditable;
  const target = (isField ? null : node.closest("button, [role=button], a, [role=link]")) ?? node;

  function pointInWindow() {
    for (const rect of node.getClientRects()) {
      const [left, right] = [Math.max(rect.left, 0), Math.min(rect.right, innerWidth)];
      const [top, bottom] = [Math.max(rect.top, 0), Math.min(rect.bottom, innerHeight)];
      if (right > left && bottom > top && (right - left) * (bottom - top) > 0.99) return { x: (left + right) / 2, y: (top + bottom) / 2 };
    }
    return null;
  }

  function hitAt({ x, y }) {
    let hit = document.elementFromPoint(x, y);
    for (let inner = hit?.shadowRoot?.elementFromPoint(x, y); inner && inner !== hit; inner = hit.shadowRoot?.elementFromPoint(x, y)) hit = inner;
    return hit;
  }

  // As it is first, then scrolled to where a fixed header or footer may not cover it.
  let hit = null;
  for (const place of [null, "end", "center", "start"]) {
    if (place) node.scrollIntoView({ block: place, inline: place, behavior: "instant" });
    const point = pointInWindow();
    if (!point) continue;
    hit = hitAt(point);
    if (hit && holds(target, hit)) return null;
  }
  if (!hit) return answer("off_screen");
  return answer(holds(hit, target) ? "passed_through" : "covered", hit);
}

// The obstacle in words, with what to do about it. `covering` is the protocol's element a click hits
// instead, for `covered` and `passed_through`.
export function describeObstacle(handle, reason, covering) {
  const { role, name, test_id: testId, text } = covering ?? {};
  const told = Object.fromEntries(Object.entries({ role, name, test_id: testId, text: text?.slice(0, 80) }).filter(([, value]) => value));
  const other = `${covering?.handle}, ${JSON.stringify(told)}`;
  return {
    hidden: `${handle} is hidden, so nothing was clicked: open what shows it first, or find the element that is shown in its place`,
    no_size: `${handle} has no size on the screen, so nothing was clicked: click the element that shows it, in it or around it`,
    off_screen: `${handle} is outside the window and scrolling does not bring it in, so nothing was clicked: open what brings it in first`,
    covered: `${handle} is covered by ${other}, so nothing was clicked: close or scroll away what covers it, or click that when it is what a person would click`,
    passed_through: `a click on ${handle} reaches ${other}, which holds it, so nothing was clicked: the element takes no clicks there or is cut off; scroll it into view in its area, or click the one that holds it`,
  }[reason];
}
