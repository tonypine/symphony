defmodule SymphonyElixir.TestRunner.SwiftPackageTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.SwiftPackage

  @report ~s(<testsuites><testsuite><testcase classname="Core.ShiftTests" name="testAdds" time="0.2"/></testsuite></testsuites>)

  test "it runs each test file as its target's suite, writing an xUnit report, with the sandbox-safe flags" do
    assert SwiftPackage.name() == "Swift package"
    assert SwiftPackage.test_file?("Tests/Core/Models/ShiftTests.swift")
    refute SwiftPackage.test_file?("Tests/ShiftTests.swift")
    refute SwiftPackage.test_file?("Sources/Core/Shift.swift")

    assert SwiftPackage.command(["Tests/Core/Models/ShiftTests.swift", "Tests/App/HomeTests.swift"], %{report_path: "/tmp/r.xml"}) ==
             ~w(swift test --disable-sandbox --build-system native --parallel --xunit-output /tmp/r.xml --filter Core.ShiftTests --filter App.HomeTests)
  end

  test "it reads the xUnit report and the Swift Testing one beside it" do
    dir = Path.join(System.tmp_dir!(), "swift-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    refute SwiftPackage.project?(dir)
    File.write!(Path.join(dir, "Package.swift"), "")
    assert SwiftPackage.project?(dir)

    report = Path.join(dir, "r.xml")
    File.write!(report, @report)
    File.write!(Path.join(dir, "r-swift-testing.xml"), @report)

    assert {:ok, {%{passed: 2}, [], 400}} = SwiftPackage.read_results(%{report_path: report})
  end

  test "it reads the failed tests from what swift test prints as it goes, each once with where and why" do
    output = """
    Test Case '-[CoreTests.ShiftTests testAdds]' started.
    /w/macos/Tests/CoreTests/ShiftTests.swift:41: error: -[CoreTests.ShiftTests testAdds] : XCTAssertEqual failed: ("1") is not equal to ("2")
    /w/macos/Tests/CoreTests/ShiftTests.swift:44: error: -[CoreTests.ShiftTests testAdds] : XCTAssertTrue failed
    Test Case '-[CoreTests.ShiftTests testAdds]' failed (0.003 seconds).
    Test Case '-[CoreTests.ShiftTests testSubtracts]' passed (0.001 seconds).
    Test Case '-[CoreTests.HomeTests testCrashes]' failed (0.010 seconds).
    \u{2718} Test "a row is one line" recorded an issue at RowTests.swift:12:5: Expectation failed: (height \u{2192} 40) == 20
    \u{2718} Test "a row is one line" failed after 0.001 seconds with 1 issue.
    \u{2714} Test "a row has a title" passed after 0.001 seconds.
    Executed 3 tests, with 2 failures (0 unexpected) in 0.014 (0.015) seconds
    """

    assert SwiftPackage.failures_in_output(output) == [
             %{
               test: "CoreTests.ShiftTests testAdds",
               location: "/w/macos/Tests/CoreTests/ShiftTests.swift:41",
               lines: [~s|XCTAssertEqual failed: ("1") is not equal to ("2")|, "XCTAssertTrue failed"]
             },
             %{test: "CoreTests.HomeTests testCrashes", location: nil, lines: []},
             %{test: ~s|"a row is one line"|, location: "RowTests.swift:12", lines: ["Expectation failed: (height \u{2192} 40) == 20"]}
           ]

    assert SwiftPackage.failures_in_output("Compiling Core\nerror: build failed\n") == []
  end
end
