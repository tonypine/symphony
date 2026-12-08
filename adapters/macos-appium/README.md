# macos-appium

The UI driver protocol on macOS, through Appium's Mac2 driver (WebDriverAgentMac). How to write,
prove and ship an adapter is in [../README.md](../README.md).

## Platform gaps

- XCTest's snapshot keeps at most 1,000 children of one element, and every WDA query (predicate,
  class chain, XPath) walks that snapshot: an element after the 1,000th child of one container is
  never found. Structure long content in groups (`.accessibilityElement(children: .contain)`) and
  find within the specific container, as QaFixture's `crowd` does.
- A broad `ui_find` is slow on a large view (declared: `ui_find` `max_ms`). WebDriverAgentMac
  resolves an element again for every attribute read, taking a snapshot of the whole app each
  time, and has no batch read but the page source. On ci-macos one read took about 45 ms on a
  small pad and about 1.7 s on the key pad (about 3,600 elements, the crowd among them). A find
  describes up to 20 elements in about 7 reads each, and WebDriverAgentMac answers one request at
  a time, so a find of the crowd's lines takes about 4 minutes, and `ui_wait_for` on a broad locator
  over such a view never answers before its deadline. Find within a small container, or by text,
  where few elements match.
