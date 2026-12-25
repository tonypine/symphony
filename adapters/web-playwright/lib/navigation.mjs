// Where a tab's page is on its way to and how it got there, from the browser's own events: the request of a
// navigation under way, the failure of the last one, and whether the page's load event has fired. The
// browser shows its own error page for a navigation that failed, at an address of its own
// (chrome-error://), so the page asked for is only in the failed request.
import { setTimeout as pause } from "node:timers/promises";

const ERROR_PAGE = /^chrome-error:/;
// What Chromium says of a navigation given up for another, or that turned out a download: the tab stays.
const GIVEN_UP = "net::ERR_ABORTED";
// How long the browser's error page has to show after the navigation failed.
const ERROR_PAGE_WITHIN_MS = 1_000;
// How long a page has to say its title.
const TITLE_WITHIN_MS = 1_000;

const withoutFragment = (url) => url.split("#")[0];

export function originOf(url) {
  try {
    return new URL(url).origin;
  } catch {
    return null;
  }
}

export function watchNavigation(tab) {
  // The request of a navigation that has not shown its page yet, and what the page on the screen failed with.
  let pending = null;
  let failure = null;
  // The last page the server answered with an HTTP error, by its address.
  let refusal = null;
  let loaded = true;

  const isNavigation = (request) => {
    if (!request.isNavigationRequest()) return false;
    try {
      return request.frame() === tab.mainFrame();
    } catch {
      // The first request of a tab a page opened comes before its frame: it is the tab's own.
      return true;
    }
  };

  tab.on("request", (request) => {
    if (isNavigation(request)) pending = request;
  });
  tab.on("response", (response) => {
    if (response.request() !== pending) return;
    refusal = response.status() >= 400 ? { url: response.url(), status: response.status() } : null;
  });
  tab.on("requestfailed", (request) => {
    if (request !== pending) return;
    pending = null;
    const error = request.failure()?.errorText;
    if (error !== GIVEN_UP) failure = { url: request.url(), error };
  });
  tab.on("framenavigated", (frame) => {
    if (frame !== tab.mainFrame()) return;
    if (ERROR_PAGE.test(frame.url())) return;
    failure = null;
    // A page that only changes its own address (the history API) is still on its way to the other.
    if (pending && withoutFragment(pending.url()) !== withoutFragment(frame.url())) return;
    if (pending) loaded = false;
    pending = null;
  });
  tab.on("load", () => (loaded = true));

  return {
    // The request under way, to tell one an action began from one before it.
    pending: () => pending,

    // After a navigation failed, waits until its error page is on the screen: until then the tab is between
    // two pages, and what is asked of it fails.
    async untilErrorPageShows() {
      if (failure) await tab.waitForURL(ERROR_PAGE, { waitUntil: "commit", timeout: ERROR_PAGE_WITHIN_MS }).catch(() => {});
    },

    // The page the tab shows, or is on its way to (protocol.schema.json, page).
    async describe(baseUrl) {
      const failed = pending ? null : failure;
      const url = pending?.url() ?? failed?.url ?? tab.url();
      const page = { url };
      if (originOf(url) !== originOf(baseUrl)) page.outside_app = true;
      if (failed) return { ...page, error: failed.error };
      if (pending) return { ...page, loading: true };
      if (refusal && withoutFragment(refusal.url) === withoutFragment(url)) page.http_status = refusal.status;
      const title = await Promise.race([tab.title().catch(() => ""), pause(TITLE_WITHIN_MS).then(() => "")]);
      if (title) page.title = title;
      if (!loaded) page.loading = true;
      return page;
    },
  };
}

// Goes back one page in the tab's history, first giving up a navigation under way, as a person's Back does.
// False when there is no earlier page: the blank one a new tab starts on is none.
export async function goBack(tab) {
  const session = await tab.context().newCDPSession(tab);
  try {
    const { currentIndex, entries } = await session.send("Page.getNavigationHistory");
    if (currentIndex === 0 || (currentIndex === 1 && entries[0].url === "about:blank")) return false;
    await session.send("Page.stopLoading");
  } finally {
    await session.detach().catch(() => {});
  }
  await tab.goBack();
  return true;
}
