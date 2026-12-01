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
end
