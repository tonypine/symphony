# macos-appium

The UI driver protocol on macOS, through Appium's Mac2 driver (WebDriverAgentMac). How to write,
prove and ship an adapter is in [../README.md](../README.md).

## Platform gaps

- XCTest's snapshot keeps at most 1,000 children of one element, and every WDA query (predicate,
  class chain, XPath) walks that snapshot: an element after the 1,000th child of one container is
  never found. Structure long content in groups (`.accessibilityElement(children: .contain)`) and
  find within the specific container, as QaFixture's `crowd` does.
