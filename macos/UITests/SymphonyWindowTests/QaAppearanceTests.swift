import XCTest

// Tests the QA appearance library (priv/qa_driver/symphony-qa-appearance.m) the way `qa_launch_app`
// uses it: built with priv/qa_driver/build-appearance.sh and injected with DYLD_INSERT_LIBRARIES
// into an ordinary AppKit program that knows nothing of Symphony (the fixture app's appearance
// probe, QaFixture/AppearanceProbe.swift). The program finishes launching and prints its effective
// appearance and whether DYLD_INSERT_LIBRARIES is still in its environment.
//
// The probe runs as a plain process, not through XCUIApplication, which gives no access to what
// an app prints.

final class QaAppearanceTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// dark: the library sets the dark appearance and takes itself out of the environment.
    func testDarkSetsTheDarkAppearance() {
        let output = probe("dark")
        XCTAssertTrue(output.contains("appearance=NSAppearanceNameDarkAqua"), "[dark]: \(output)")
        XCTAssertTrue(output.contains("symphony-qa-appearance: dark"), "[dark]: \(output)")
        XCTAssertTrue(output.contains("inserted=unset"), "[dark]: \(output)")
    }

    /// light: the library sets the light appearance and takes itself out of the environment.
    func testLightSetsTheLightAppearance() {
        let output = probe("light")
        XCTAssertTrue(output.contains("appearance=NSAppearanceNameAqua"), "[light]: \(output)")
        XCTAssertTrue(output.contains("symphony-qa-appearance: light"), "[light]: \(output)")
        XCTAssertTrue(output.contains("inserted=unset"), "[light]: \(output)")
    }

    /// no appearance: the library sets none when none is asked for, and still takes itself out of
    /// the environment.
    func testNoAppearanceAskedForSetsNone() {
        let output = probe("")
        XCTAssertTrue(output.contains("inserted=unset"), "[no appearance]: \(output)")
        XCTAssertFalse(output.contains("symphony-qa-appearance:"), "[no appearance]: set an appearance without one asked for: \(output)")
    }

    /// Runs the probe with the library and SYMPHONY_BAR_QA_APPEARANCE=`appearance`: what it printed
    /// and said, together.
    private func probe(_ appearance: String) -> String {
        let executable = Built.fixtureApp.appendingPathComponent("Contents/MacOS/QaFixture")
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
        environment["DYLD_INSERT_LIBRARIES"] = Built.appearanceLibrary.path
        environment["SYMPHONY_BAR_QA_APPEARANCE"] = appearance
        let ran = runProgram(executable, ["--appearance-probe"], environment: environment, timeout: 30)
        return ran.output + ran.errors
    }
}
