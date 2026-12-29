// The pages a page shows inside it, each in an iframe of the one around it. An element of one is read there, and said
// where the window shows it: every frame, point and state an agent is given counts from the window's corner.
//
// A page's `place` is where the window shows it: `x` and `y` the window's point its corner is at, `scale` the window's px
// for one of its own (a preview drawn smaller), `seen` the part of it in view, in its own px (null when none is), and
// `hidden` when its iframe is not shown at all. The window's own page has none. `placeOn(iframe, place)` reads one from
// the iframe and the place of the page the iframe is in (page_model.mjs, "frame_place").

// A page that left meanwhile, or is on its way to another, shows nothing.
export const isGone = (error) => /detached|context was destroyed|has been closed/i.test(String(error?.message ?? error));

async function iframeOf(frame) {
  try {
    return await frame.frameElement();
  } catch (error) {
    if (isGone(error)) return null;
    throw error;
  }
}

// The pages shown inside `frame`, whose own place is `place`, each before the ones inside it. `holds` says which of the
// iframes in `frame` itself count.
export async function shownFrames(frame, place, placeOn, holds = async () => true) {
  const shown = [];
  for (const child of frame.childFrames()) {
    const iframe = await iframeOf(child);
    if (!iframe || !(await holds(iframe))) continue;
    const childPlace = await placeOn(iframe, place);
    if (childPlace.hidden) continue;
    shown.push({ frame: child, place: childPlace, iframe }, ...(await shownFrames(child, childPlace, placeOn)));
  }
  return shown;
}

export async function placeOf(frame, placeOn) {
  const parent = frame.parentFrame();
  return parent ? placeOn(await frame.frameElement(), await placeOf(parent, placeOn)) : null;
}

// A point of the window, as the page at `place` counts it.
export const convertPointToPage = (place, { x, y }) => (place ? { x: (x - place.x) / place.scale, y: (y - place.y) / place.scale } : { x, y });

// A region of the page at `place`, as the window counts it.
export const convertRegionToWindow = (place, { x, y, width, height }) =>
  place ? { x: place.x + x * place.scale, y: place.y + y * place.scale, width: width * place.scale, height: height * place.scale } : { x, y, width, height };
