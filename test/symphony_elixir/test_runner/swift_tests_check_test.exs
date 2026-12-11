defmodule SymphonyElixir.TestRunner.SwiftTestsCheckTest do
  use ExUnit.Case, async: true

  # `scripts/ci/swift-tests-check.exs`, which CI runs on what `swift test list` names.
  setup do
    package = Path.join(System.tmp_dir!(), "swift-tests-check-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(package, "Tests/Core"))
    on_exit(fn -> File.rm_rf(package) end)
    %{package: package}
  end

  defp write!(package, file, text), do: File.write!(Path.join([package, "Tests/Core", file]), text)

  defp check(package, listed, options \\ []) do
    tests = Path.join(package, "tests.txt")
    File.write!(tests, Enum.join(listed, "\n"))
    System.cmd("elixir", ["scripts/ci/swift-tests-check.exs"] ++ options ++ [package, tests], stderr_to_stdout: true)
  end

  test "a test no filter picks fails it; one in a file the reader calls unknown does not, but when the check is strict", %{package: package} do
    write!(package, "ATests.swift", "class ATests: XCTestCase { func testA() {} }\n")
    listed = ["Core.ATests/testA"]
    assert {_said, 0} = check(package, listed)
    assert {_said, 0} = check(package, listed, ["--strict"])

    assert {said, 1} = check(package, ["Core.BTests/testB" | listed])
    assert said =~ "no filter picks Core.BTests/testB"

    # A class that inherits its tests, one whose mock has a function named as a test, and one behind a condition.
    write!(package, "ChildTests.swift", "class ChildTests: BaseCase {}\n")
    write!(package, "MockTests.swift", "class MockTests: XCTestCase {\n  class Mock: NSObject { func testHelper() {} }\n  func testMock() {}\n}\n")
    write!(package, "PhoneTests.swift", "#if canImport(UIKit)\nclass PhoneTests: XCTestCase { func testPhone() {} }\n#endif\n")
    listed = ["Core.ChildTests/testBase", "Core.MockTests/testMock" | listed]

    assert {said, 0} = check(package, listed)
    assert said =~ "Run whole, not checked: Tests/Core/ChildTests.swift, Tests/Core/MockTests.swift, Tests/Core/PhoneTests.swift"
    assert {said, 1} = check(package, listed, ["--strict"])
    assert said =~ "no filter picks Core.ChildTests/testBase"
    assert said =~ "the reader cannot read Tests/Core/MockTests.swift"
    assert {said, 1} = check(package, ["Core.ChildTests/testBase"], ["--strict"])
    assert said =~ "Swift has no test Core.ATests/testA"
  end
end
