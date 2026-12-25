// A picture of a small region with more pixels a CSS px than the screen has, drawn by Chromium at that scale
// and never stretched: a hairline or a glyph a few px wide shows its real edges. Playwright's own screenshot
// knows no scale above the screen's, so this is the browser's Page.captureScreenshot.
//
// The capture sets the page's size and density to what its session knows, and a session that knows neither, or
// ends, leaves the page at density 1. So a page keeps one session for as long as it lives, told the size the
// window has before each capture and whenever the window changes.
const sessions = new WeakMap();

const setMetrics = (session, { width, height, deviceScaleFactor }) =>
  session.send("Emulation.setDeviceMetricsOverride", {
    width,
    height,
    deviceScaleFactor,
    mobile: false,
    screenWidth: width,
    screenHeight: height,
    screenOrientation: { angle: 0, type: "landscapePrimary" },
  });

export async function captureMagnified(page, frame, density, metrics, beyondWindow) {
  if (!sessions.has(page)) sessions.set(page, await page.context().newCDPSession(page));
  const session = sessions.get(page);
  await setMetrics(session, metrics);
  // The clip is on the page, and the frame in the window.
  const scrolled = await page.evaluate(() => ({ x: window.visualViewport.pageLeft, y: window.visualViewport.pageTop }));
  const clip = { x: frame.x + scrolled.x, y: frame.y + scrolled.y, width: frame.width, height: frame.height, scale: density / metrics.deviceScaleFactor };
  const { data } = await session.send("Page.captureScreenshot", { format: "png", clip, captureBeyondViewport: beyondWindow });
  const png = Buffer.from(data, "base64");
  // A PNG's header gives its width and height at bytes 16 and 20.
  return { png, size: { width: png.readUInt32BE(16), height: png.readUInt32BE(20) } };
}

// The window's new size, for a page a magnified picture was taken of: its session would set the old one again.
export async function keepMagnifierSized(page, metrics) {
  if (sessions.has(page)) await setMetrics(sessions.get(page), metrics);
}
