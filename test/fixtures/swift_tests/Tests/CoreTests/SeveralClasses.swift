import XCTest

/* class Commented: XCTestCase { /* nested */ func testNothing() {} } */
final class FirstTests: XCTestCase {
    private func testHelper() {}
    static func testStatic() {}
    func testTakesOne(_ one: Int) {}

    func testFirst() { XCTAssertEqual("}", "\("}")") }
    @MainActor func testOnTheMain() async throws {}
}

class SecondTests: XCTestCase {
    func testSecond() {}
}

final class ThirdTests: XCTestCase {
    func testThird() {}
}
