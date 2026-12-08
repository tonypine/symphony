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
  5 reads for a text (rect, test id, label, hittable, value), more for a control. The 200,000 ms
  bound is an estimate until CI measures it (the find_limit case prints its time per element): 20
  texts × 5 reads × an estimated 1.7 s per read on the key pad, whose view holds about 3,600 elements, plus
  a margin. `ui_wait_for` on a broad locator over such a view cannot answer before its deadline.
  Find within a small container, or by text, where few elements match.
