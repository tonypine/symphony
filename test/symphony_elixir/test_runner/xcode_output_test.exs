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

  test "each test of every bundle and launch counts once, a crashed one from the closing list" do
    ended = fn module, test, result -> "Test Case '-[#{module} #{test}]' #{result} (0.1 seconds).\n" end

    # Two bundles, the second one's runner crashing in testCrash, so that it starts again.
    output =
      ended.("ATests.OneTests", "testA", "passed") <>
        ended.("ATests.OneTests", "testB", "failed") <>
        "\t Executed 2 tests, with 1 failure (0 unexpected) in 0.1 (0.1) seconds\n" <>
        ended.("BTests.TwoTests", "testC", "passed") <>
        "Test Case '-[BTests.TwoTests testCrash]' started.\nRestarting after unexpected exit, crash, or test timeout\n" <>
        ended.("BTests.TwoTests", "testC", "passed") <>
        ended.("BTests.TwoTests", "testD", "skipped") <>
        "\t Executed 2 tests, with 1 test skipped and 0 failures (0 unexpected) in 0.1 (0.1) seconds\n" <>
        "Failing tests:\n\tOneTests.testB()\n\tTwoTests.testCrash()\n\n** TEST FAILED **\n"

    assert XcodeOutput.results(output) == %{
             passed: ["OneTests.testA()", "TwoTests.testC()"],
             failed: ["OneTests.testB()", "TwoTests.testCrash()"],
             skipped: ["TwoTests.testD()"]
           }

    refute XcodeOutput.all_failed?(output)
    assert XcodeOutput.results("Test case 'OneTests.testA()' passed on 'My Mac' (0.1 seconds)\n").passed == ["OneTests.testA()"]
  end

  test "every test failed when none passed and one failed, in output that prints each test" do
    assert XcodeOutput.all_failed?(@output)
    refute XcodeOutput.all_failed?("Failing tests:\n\tHomeTests.testDrag()\n")
    refute XcodeOutput.all_failed?("Test Case '-[W.HomeTests testDrag]' skipped (0.1 seconds).\n")
  end

  test "a run says it ran no test when it counts them and none passed or failed" do
    assert XcodeOutput.ran_none?("Test Case '-[W.HomeTests testDrag]' skipped (0.1 seconds).\n\t Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.1 (0.1) seconds\n")
    refute XcodeOutput.ran_none?("** TEST EXECUTE SUCCEEDED **\n")
    refute XcodeOutput.ran_none?(@output)
  end
end
