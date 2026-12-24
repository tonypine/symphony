// Why Playwright could not act on an element, in words. Whether it can is Playwright's alone to say
// (driver.mjs, withinReach); this only tells an agent what is in the way.

// The element a click at `point` hits instead of the one asked for, and whether it holds that one; null when
// nothing but the element itself is there. Sent to the page whole, so it uses nothing from outside itself.
export function inPageElementHit(node, point) {
  let element = document.elementFromPoint(point.x, point.y);
  for (let inner = element?.shadowRoot?.elementFromPoint(point.x, point.y); inner && inner !== element; inner = element.shadowRoot?.elementFromPoint(point.x, point.y)) element = inner;
  const holds = (outer, inner) => {
    for (let each = inner; each; each = each.assignedSlot ?? each.parentElement ?? each.getRootNode().host) if (each === outer) return true;
    return false;
  };
  return element && holds(node, element) ? null : { element, holdsAsked: element !== null && holds(element, node) };
}

// `undone` is what the refused action did not do ("clicked"); `hit` the protocol's element a click hits
// instead, for `covered` and `passed_through`.
export function describeObstacle(handle, reason, undone, hit) {
  const { role, name, test_id: testId, text } = hit ?? {};
  const told = Object.fromEntries(Object.entries({ role, name, test_id: testId, text: text?.slice(0, 80) }).filter(([, value]) => value));
  const other = `${hit?.handle}, ${JSON.stringify(told)}`;
  return {
    hidden: `${handle} is hidden, so nothing was ${undone}: open what shows it first, or find the element that is shown in its place`,
    no_size: `${handle} has no size on the screen, so nothing was ${undone}: use the element that shows it, in it or around it`,
    disabled: `${handle} is disabled, so nothing was ${undone}: do first what enables it`,
    read_only: `${handle} is read-only, so nothing was ${undone}: do first what lets it be edited`,
    off_screen: `${handle} is outside the window and scrolling does not bring it in, so nothing was ${undone}: open what brings it in first`,
    covered: `${handle} is covered by ${other}, so nothing was ${undone}: close or scroll away what covers it, or click that when it is what a person would click`,
    passed_through: `a click on ${handle} reaches ${other}, which holds it, so nothing was ${undone}: the element takes no clicks there or is cut off; scroll it into view in its area, or click the one that holds it`,
  }[reason];
}
