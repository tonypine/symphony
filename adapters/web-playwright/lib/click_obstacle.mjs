// Why Playwright could not act on an element, in words. Whether it can is Playwright's alone to say
// (driver.mjs, withinReach); this only tells an agent what is in the way.

// The element the mouse at `point` hits instead of the one asked for, and whether it holds that one; null when
// nothing but the element itself is there. With `label`, the element's own label, when a click there acts on the
// element through it, and `position`, the point in it as Playwright counts one. By HTML's own rule: a click in a label
// goes on to its control, unless what is clicked is interactive content in the label, such as a link, which keeps it.
// Any other element around or over the one asked for keeps its click too.
// Sent to the page whole, so it uses nothing from outside itself.
export function inPageElementHit(node, point) {
  const INTERACTIVE_CONTENT = "a[href], audio[controls], button, details, embed, iframe, img[usemap], input:not([type=hidden]), label, select, textarea, video[controls]";
  let element = document.elementFromPoint(point.x, point.y);
  for (let inner = element?.shadowRoot?.elementFromPoint(point.x, point.y); inner && inner !== element; inner = element.shadowRoot?.elementFromPoint(point.x, point.y)) element = inner;
  const closest = (inner, isWanted) => {
    let each = inner;
    while (each && !isWanted(each)) each = each.assignedSlot ?? each.parentElement ?? each.getRootNode().host;
    return each ?? null;
  };
  const holds = (outer, inner) => closest(inner, (each) => each === outer) !== null;
  if (element && holds(node, element)) return null;
  const hit = { element, holdsAsked: element !== null && holds(element, node), label: null, position: null };
  const clicked = closest(element, (each) => each.matches(INTERACTIVE_CONTENT));
  if (!(clicked instanceof HTMLLabelElement) || clicked.control !== node) return hit;
  const { left, top } = clicked.getBoundingClientRect();
  const { borderLeftWidth, borderTopWidth } = getComputedStyle(clicked);
  return { ...hit, label: clicked, position: { x: point.x - left - parseFloat(borderLeftWidth), y: point.y - top - parseFloat(borderTopWidth) } };
}

// Whether the element is drawn where the mouse at `point` would be, under whatever else is there: one a page
// clips away, to draw its label in its place, is not.
export function inPageIsDrawnAt(node, point) {
  return node.getRootNode().elementsFromPoint(point.x, point.y).includes(node);
}

// The first of a control's labels that is shown, brought into the window; null when none is.
export function inPageRevealLabel(node) {
  const shown = Array.from(node.labels ?? []).find((label) => label.checkVisibility({ visibilityProperty: true }) && label.getBoundingClientRect().width > 0);
  shown?.scrollIntoView({ block: "nearest", inline: "nearest", behavior: "instant" });
  return shown ?? null;
}

// Brings a control that has a label into the window, and answers whether the element is one.
export function inPageRevealLabelled(node) {
  if (!node.labels?.length) return false;
  node.scrollIntoView({ block: "nearest", inline: "nearest", behavior: "instant" });
  return true;
}

// `undone` is what the refused action did not do ("clicked"); `hit` the protocol's element the mouse hits
// instead, for `covered` and `passed_through`, with its `tag` when it has no role.
export function describeObstacle(handle, reason, undone, hit) {
  const { role, tag, name, test_id: testId, text } = hit ?? {};
  const told = Object.fromEntries(Object.entries({ ...(tag ? { tag } : { role }), name, test_id: testId, text: text?.slice(0, 80) }).filter(([, value]) => value));
  const other = `${hit?.handle}, ${JSON.stringify(told)}`;
  return {
    hidden: `${handle} is hidden, so nothing was ${undone}: open what shows it first, or find the element that is shown in its place`,
    no_size: `${handle} has no size on the screen, so nothing was ${undone}: use the element that shows it, in it or around it`,
    disabled: `${handle} is disabled, so nothing was ${undone}: do first what enables it`,
    read_only: `${handle} is read-only, so nothing was ${undone}: do first what lets it be edited`,
    off_screen: `${handle} is outside the window and scrolling does not bring it in, so nothing was ${undone}: open what brings it in first`,
    covered: `${handle} is covered by ${other}, so nothing was ${undone}: close or scroll away what covers it, or name that one when it is what a person would act on`,
    passed_through: `the mouse on ${handle} reaches ${other}, which holds it, so nothing was ${undone}: the element does not take the mouse there or is cut off; scroll it into view in its area, or name the one that holds it`,
  }[reason];
}
