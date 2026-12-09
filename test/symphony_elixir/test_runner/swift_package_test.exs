defmodule SymphonyElixir.TestRunner.SwiftPackageTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.SwiftPackage

  @report ~s(<testsuites><testsuite><testcase classname="Core.ShiftTests" name="testAdds" time="0.2"/></testsuite></testsuites>)

  test "each test file is named as its target's suite, and the command writes an xUnit report" do
    assert SwiftPackage.name() == "swift"
    assert SwiftPackage.test_names(["Tests/Core/Models/ShiftTests.swift", "Tests/App/HomeTests.swift", "Tests/Core/ShiftTests.swift"], "/w") == ["Core.ShiftTests", "App.HomeTests"]
    assert SwiftPackage.report_arguments(%{report_path: "/tmp/r.xml"}) == ~w(--parallel --xunit-output /tmp/r.xml)
  end

  test "it reads the xUnit report and the Swift Testing one beside it" do
    dir = Path.join(System.tmp_dir!(), "swift-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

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
