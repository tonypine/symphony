defmodule SymphonyElixir.TestRunner.XcodeOutputTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.XcodeOutput

  # As xcodebuild 26 prints them.
  @output "/path/HomeTests.swift:44: error: -[SymphonyWindowTests.HomeTests testDrag] : message\n" <>
            "/path/HomeTests.swift:45: error: -[SymphonyWindowTests.HomeTests testDrag] : another\n" <>
            "Test Case '-[SymphonyWindowTests.HomeTests testFold]' failed (9.1 seconds).\n" <>
            "\t Executed 2 tests, with 2 failures (0 unexpected) in 13.341 (13.344) seconds\n" <>
            "\t Executed 4 tests, with 1 test skipped and 0 failures (0 unexpected) in 213.341 (213.344) seconds\n" <>
            "Failing tests:\n\tHomeTests.testDrag()\n\tHomeTests.testFold()\n\n** TEST EXECUTE FAILED **\n"

  test "the closing list names the failing tests, as a failure's own line names its test" do
    assert XcodeOutput.failing_tests(@output) == ["HomeTests.testDrag()", "HomeTests.testFold()"]
    assert XcodeOutput.failing_tests("Failing tests:\n\tHomeTests.testX()\n\n** TEST EXECUTE FAILED **") == ["HomeTests.testX()"]
    assert XcodeOutput.messages(@output) == %{"HomeTests.testDrag()" => "message (HomeTests.swift:44)"}
    assert XcodeOutput.messages("/a/B.swift:1: error: -[odd] : why") == %{"odd" => "why (B.swift:1)"}
    assert XcodeOutput.messages("✘ Test odd() recorded an issue at B.swift:1:2: why") == %{"odd()" => "why (B.swift:1)"}
  end

  test "no list, or an empty one, names none" do
    assert XcodeOutput.failing_tests("** TEST EXECUTE FAILED **\n") == nil
    assert XcodeOutput.failing_tests("Failing tests:\n\n** TEST EXECUTE FAILED **\n") == nil
  end

  test "the last count is the whole run's" do
    assert XcodeOutput.counts(@output) == %{executed: 4, skipped: 1}
    assert XcodeOutput.counts("Executed 1 test, with 0 failures (0 unexpected) in 0.1 (0.1) seconds") == %{executed: 1, skipped: 0}
    assert XcodeOutput.counts("nothing") == nil
  end
end
