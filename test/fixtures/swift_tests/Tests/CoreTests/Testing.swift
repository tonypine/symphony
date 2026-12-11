import Testing
@testable import Core

// @Test func inAComment() {}
let sample = """
@Test func inAString() { class Fake: XCTestCase { func testFake() {} } }
"""
let raw = #"class RawTests { @Test func inARaw\#(sample) "quoted" {"#

@Test func onItsOwn() { #expect(one == 1) }

@Test("says (one { thing", arguments: [1, 2].map { $0 + 1 })
func ofArguments(_ number: Int) { #expect(number > 1) }

@Suite("A suite") struct Adding {
    @Test func adds() { #expect(one + 1 == 2) }
    func helper() {}

    @Suite struct Twice {
        @Test func addsTwice() async throws { if one == 1 { #expect(Bool(true)) } }
    }
}

final class OfAClass {
    @Test func works() {}
}

actor OfAnActor {
    @Test func works() {}
}

enum OfAnEnum {
    @Test static func works() {}
}

#if os(Linux)
struct OnLinux {
    @Test func works() {}
}
#elseif os(macOS)
struct OnAMac {
    @Test func works() {}
}
#endif
