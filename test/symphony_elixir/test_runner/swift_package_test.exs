defmodule SymphonyElixir.TestRunner.SwiftPackageTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.SwiftPackage

  @report ~s(<testsuites><testsuite><testcase classname="Core.ShiftTests" name="testAdds" time="0.2"/></testsuite></testsuites>)

  defp read(source, file \\ "Tests/Core/Shifts.swift"), do: SwiftPackage.tests_in(file, source)

  test "each suite of a file is a filter, with the tests it holds, and the command writes an xUnit report" do
    assert SwiftPackage.name() == "swift"
    assert SwiftPackage.report_arguments(%{report_path: "/tmp/r.xml"}) == ~w(--parallel --xunit-output /tmp/r.xml)
  end

  defp read_on(machine, source, file), do: file |> SwiftPackage.built_source(source, machine) |> read(file)

  # The package CI compares with Swift's own list (`scripts/ci/swift-tests-check.exs`).
  @package "test/fixtures/swift_tests"

  test "it lists XCTest's classes and Swift Testing's suites and tests, whatever the file is named, and none in a comment or a string" do
    file = "Tests/CoreTests/SeveralClasses.swift"
    assert {:ok, %{select: select, tests: tests}} = read(File.read!(Path.join(@package, file)), file)
    assert select == ["^\\w+\\.FirstTests/", "^\\w+\\.SecondTests/", "^\\w+\\.ThirdTests/"]
    assert [%{name: "FirstTests/testFirst", line: 9}, %{name: "FirstTests/testOnTheMain", line: 10}, %{name: "SecondTests/testSecond"}, %{name: "ThirdTests/testThird"}] = tests

    file = "Tests/CoreTests/Testing.swift"
    source = file |> Path.expand(@package) |> File.read!()
    assert {:ok, %{select: select, tests: tests}} = read_on(%{os: "darwin", architecture: "arm64"}, source, file)
    assert select == ["^\\w+\\.onItsOwn\\(", "^\\w+\\.ofArguments\\("] ++ Enum.map(~w(Adding OfAClass OfAnActor OfAnEnum OnAMac), &"^\\w+\\.#{&1}/")
    assert "Adding/Twice/addsTwice" in Enum.map(tests, & &1.name)
    assert %{line: 10} = Enum.find(tests, &(&1.name == "onItsOwn"))

    # On Linux the other branch is built, its lines where they were.
    assert {:ok, %{select: select, tests: tests}} = read_on(%{os: "linux", architecture: "amd64"}, source, file)
    assert "^\\w+\\.OnLinux/" in select and "^\\w+\\.OnAMac/" not in select
    assert %{line: 38} = Enum.find(tests, &(&1.name == "OnLinux/works"))
  end

  test "what cannot be told for certain is left out and said, the rest listed, and the file still runs whole" do
    one_test = "class ATests: XCTestCase { func testA() {} }\n"

    for {source, names, left_out, select} <- [
          {one_test <> "class Fake: Scheduler {}\n", ["ATests/testA"], "any tests Fake inherits from Scheduler", ["^\\w+\\.ATests/", "^\\w+\\.(?:.+[./])?Fake/"]},
          {one_test <> "class More: ATests {}\n", ["ATests/testA"], "any tests More inherits from ATests", ["^\\w+\\.ATests/", "^\\w+\\.(?:.+[./])?More/"]},
          {"class Shifts: Base { func testB() {} }\n", [], "any tests Shifts inherits from Base", ["^\\w+\\.(?:.+[./])?Shifts/"]},
          {"extension ATests { func testB() {} }\n", [], "the tests of the extension of ATests", ["^\\w+\\.(?:.+[./])?ATests/"]},
          {"extension A.B { @Test func a() {} }\n", [], "the tests of the extension of A.B", ["^\\w+\\.(?:.+[./])?A\\.B/"]},
          {"struct Outer { class ATests: XCTestCase { func testA() {} } }\n", [], "the tests of ATests, a class inside another type", ["^\\w+\\.(?:.+[./])?ATests/"]},
          # No type's name finds these, or helpers alone look the same: the command runs without a filter.
          {one_test <> "func a() { if true { @Test func b() {} } }\n", ["ATests/testA"], "a test whose name is in backticks, or which is inside a function", :unknown},
          {"@Test func `adds two`() {}\n", [], "a test whose name is in backticks, or which is inside a function", :unknown},
          {"class Fake: Scheduler {}\n", [], "any tests Fake inherits from Scheduler", :unknown}
        ] do
      assert {:ok, %{select: ^select, tests: tests, left_out: [^left_out | _more]}} = read(source)
      assert Enum.map(tests, & &1.name) == names
    end
  end

  test "some tests of a file are a filter each, in the command's own place for them or after it, and a failure is one of them" do
    tests = [%{name: "ATests/testA", line: 1}, %{name: "Outer/Inner/adds", line: 2}]
    filters = ["^\\w+\\.ATests/testA(?:\\(|$)", "^\\w+\\.Outer/Inner/adds(?:\\(|$)"]
    picked = %{select: [], tests: tests}
    assert {:ok, %{names: ^filters, arguments: []}} = SwiftPackage.pick(%{"run" => "swift test {test_names:--filter %}"}, "Tests/Core/A.swift", picked)
    [first, second] = filters
    assert {:ok, %{names: :none, arguments: ["--filter", ^first, "--filter", ^second]}} = SwiftPackage.pick(%{"run" => "swift test"}, "Tests/Core/A.swift", picked)

    failed = fn name -> SwiftPackage.failed_test(%{test: name, location: nil, lines: []}, "Tests/Core/A.swift", tests) end
    assert %{name: "ATests/testA"} = failed.("Core.ATests.testA")
    assert %{name: "Outer/Inner/adds"} = failed.("Core.Outer.Inner.adds(n:)")
    assert failed.("Core.ATests.testAB") == nil
  end

  test "a file of helpers holds no test; one that cannot be read is unknown" do
    assert read(File.read!(Path.join(@package, "Tests/CoreTests/Doubles.swift"))) == {:ok, %{select: [], tests: []}}
    # A function named as a test, in a type XCTest runs no test of.
    assert read("struct Clock { func testTick() {} }\n") == {:ok, %{select: [], tests: []}}

    for {why, source} <- [
          no_test_of_its_own: "class ATests: XCTestCase {}\n",
          empty_suite: "@Suite struct A {}\n",
          unclosed: "class ATests: XCTestCase { func testA() {}\n",
          unopened: "class ATests: XCTestCase { func testA() {} } }\n",
          unclosed_comment: "/* class ATests: XCTestCase { func testA() {} }\n"
        ],
        do: assert(read(source) == :unknown, to_string(why))

    # Named as a file of tests, yet none is read in it; and outside the package's test targets.
    assert read("let one = 1\n", "Tests/Core/ShiftTests.swift") == :unknown
    assert read("@Test func a() {}\n", "Sources/Core/A.swift") == :unknown
  end

  test "an import of one type hides no class after it, and a class of no base or NSObject's takes no doubt" do
    for imported <- ["import struct Foundation.URL", "@testable import  class Core.Clock", "import enum Core.Day"] do
      source = "#{imported}\n\nclass ATests: XCTestCase { func testA() {} }\nclass BTests: XCTestCase { func testB() {} }\nclass Spy: NSObject {}\nclass Box {}\n"
      assert {:ok, %{select: ["^\\w+\\.ATests/", "^\\w+\\.BTests/"]}} = read(source), imported
    end
  end

  test "a file wholly inside an #if for another system has no source on the machine" do
    linux = %{os: "linux", architecture: "amd64"}
    built = &SwiftPackage.built_source("Tests/Core/A.swift", &1, linux)

    for source <- [
          "import XCTest\n#if os(macOS)\nclass ATests: XCTestCase {}\n#endif\n",
          "// A comment\n#if !os(Linux) && canImport(AppKit) // why\n@testable import Core\nlet a = 1\n#endif\n",
          "#if os(Linux)\n#else\nlet a = 1\n#endif\n",
          "#if os(Linux)\n#elseif os(macOS)\nlet a = 1\n#else\nlet b = 1\n#endif\n",
          "#if os(macOS)\n#if DEBUG\nlet a = 1\n#endif\n#endif\n"
        ],
        do: assert(built.(source) == nil, source)

    for source <- [
          "#if os(Linux) || os(macOS)\nlet a = 1\n#endif\n",
          "#if canImport(AppKit)\nlet a = 1\n#endif\n",
          "#if os(Windows)\n#else\nlet a = 1\n#endif\n",
          "#if os(macOS)\nlet a = 1\n#endif\nlet b = \"\n",
          "#endif\nlet a = 1\n",
          "import XCTest\n"
        ],
        do: assert(is_binary(built.(source)), source)

    # Tests behind a condition Symphony cannot tell, or in the `#else` of one.
    a_test = "class ATests: XCTestCase { func testA() {} }"

    for source <- [
          "#if canImport(UIKit)\n#{a_test}\n#endif\n",
          "#if DEBUG\nlet a = 1\n#else\n#{a_test}\n#endif\n",
          "#if DEBUG\nlet a = 1\n#elseif os(Linux)\n#{a_test}\n#endif\n"
        ],
        do: assert(built.(source) == :unknown, source)

    for source <- [
          "#if canImport(AppKit)\nimport AppKit\n#endif\n#{a_test}\n",
          "#if DEBUG\nlet a = 1\n#elseif os(macOS)\nlet b = 1\n#endif\n#{a_test}\n",
          "#if os(Linux)\n#{a_test}\n#elseif DEBUG\nlet a = 1\n#else\nlet b = 1\n#endif\n"
        ],
        do: assert(built.(source) =~ a_test, source)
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
