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
  time, and has no batch read but the page source. A find reads what its fields leave open: about
  5 reads for a text (rect, test id, label, hittable, value), more for a control. A read's cost
  grows with the whole app's tree, not the found element's: CI measured about 0.2 s on a small
  pad and 1.4 to 2 s on the key pad when its second window held both 1,800-line panes (about
  3,600 elements). The 200,000 ms bound covers 20 texts × 5 reads × 2 s on such an app, with a
  margin; the conformance suite runs the crowd on a pad of its own (about 1,800 elements) and the
  key checks on a pad without the long panes, so the suite's own reads stay cheap. `ui_wait_for`
  on a broad locator over a large view cannot answer before its deadline. Find within a small
  container, or by text, where few elements match.
