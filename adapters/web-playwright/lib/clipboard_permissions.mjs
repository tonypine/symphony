// Lets every page of a browser context use the clipboard unasked: headless, the browser refuses what it would ask
// a person, so no page's copy button would work. The clipboard is the browser's own, never the host's.
//
// Through the browser's protocol and not Playwright's `permissions`, which refuses every permission it does not
// name: a page that asks what it may do would find the others blocked, where a fresh browser says it would ask.
const CLIPBOARD_PERMISSIONS = ["clipboard-read", "clipboard-write"];

// Each browser's own protocol session, opened once: a permission lasts only as long as the session that set it.
const browserSessions = new WeakMap();

function getOrOpenBrowserSession(browser) {
  if (!browserSessions.has(browser)) browserSessions.set(browser, browser.newBrowserCDPSession());
  return browserSessions.get(browser);
}

// The page is any of the context's: the protocol tells a context's id only through one of its pages.
export async function grantClipboardPermissions(browser, context, page) {
  const pageSession = await context.newCDPSession(page);
  const { targetInfo } = await pageSession.send("Target.getTargetInfo");
  await pageSession.detach();
  const browserSession = await getOrOpenBrowserSession(browser);
  for (const name of CLIPBOARD_PERMISSIONS) {
    await browserSession.send("Browser.setPermission", { permission: { name }, setting: "granted", browserContextId: targetInfo.browserContextId });
  }
}
