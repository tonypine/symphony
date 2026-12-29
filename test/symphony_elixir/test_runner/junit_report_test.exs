defmodule SymphonyElixir.TestRunner.JUnitReportTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.JUnitReport

  @gradle """
  <?xml version="1.0" encoding="UTF-8"?>
  <testsuite name="com.tonypine.cycle.ShiftTest" tests="3" skipped="1" failures="1" errors="0" time="0.05">
    <properties/>
    <testcase name="adds()" classname="com.tonypine.cycle.ShiftTest" time="0.01"/>
    <testcase name="fails()" classname="com.tonypine.cycle.ShiftTest" time="0.02">
      <failure message="org.opentest4j.AssertionFailedError: expected: &lt;1&gt; but was: &lt;2&gt;" type="org.opentest4j.AssertionFailedError">org.opentest4j.AssertionFailedError: expected: &lt;1&gt; but was: &lt;2&gt;
  \tat app//org.junit.jupiter.api.AssertionUtils.fail(AssertionUtils.java:151)
  \tat app//com.tonypine.cycle.ShiftTest.fails(ShiftTest.kt:12)
  </failure>
    </testcase>
    <testcase name="skips()" classname="com.tonypine.cycle.ShiftTest" time="0.0">
      <skipped/>
    </testcase>
    <system-out><![CDATA[log line]]></system-out>
  </testsuite>
  """

  @swift """
  <?xml version="1.0" encoding="UTF-8"?>
  <testsuites>
    <testsuite name="TestResults" errors="0" tests="2" failures="1" time="0.4">
      <testcase classname="SymphonyBarTests.TimelineTests" name="testKeys" time="0.1"></testcase>
      <testcase classname="SymphonyBarTests.TimelineTests" name="testOrder" time="0.3">
        <failure message="XCTAssertEqual failed: (&quot;1&quot;) is not equal to (&quot;2&quot;)"></failure>
      </testcase>
    </testsuite>
  </testsuites>
  """

  @vitest """
  <?xml version="1.0" encoding="UTF-8" ?>
  <testsuites name="vitest tests" tests="2" failures="1" errors="1" time="0.01">
    <testsuite name="src/sum.test.ts" tests="2" failures="1" errors="1" skipped="0" time="0.01">
      <testcase classname="src/sum.test.ts" name="sum &gt; adds" time="0.003">
        <failure message="expected 3 to be 4" type="AssertionError">AssertionError: expected 3 to be 4
   ❯ src/sum.test.ts:6:17</failure>
      </testcase>
      <testcase name="crashes" file="src/sum.test.ts" line="9" time="soon">
        <error message="boom"/>
      </testcase>
    </testsuite>
  </testsuites>
  """

  test "a Gradle report: each test case counts once, without the test libraries' stack frames" do
    assert {:ok, {counts, [failure], 30}} = JUnitReport.parse(@gradle)
    assert counts == %{passed: 1, failed: 1, skipped: 1, excluded: 0}

    assert failure == %{
             test: "com.tonypine.cycle.ShiftTest.fails()",
             location: "ShiftTest.kt:12",
             lines: ["org.opentest4j.AssertionFailedError: expected: <1> but was: <2>", "\tat app//com.tonypine.cycle.ShiftTest.fails(ShiftTest.kt:12)"]
           }
  end

  test "a Swift xUnit report and a Vitest one" do
    assert {:ok, {%{passed: 1, failed: 1}, [%{test: "SymphonyBarTests.TimelineTests.testOrder", location: nil, lines: [message]}], 400}} = JUnitReport.parse(@swift)
    assert message == ~s|XCTAssertEqual failed: ("1") is not equal to ("2")|

    assert {:ok, {%{passed: 0, failed: 2}, [sum, crash], 3}} = JUnitReport.parse(@vitest)
    assert %{test: "src/sum.test.ts.sum > adds", location: "src/sum.test.ts:6", lines: ["AssertionError: expected 3 to be 4", " ❯ src/sum.test.ts:6:17"]} = sum
    assert crash == %{test: "crashes", location: "src/sum.test.ts:9", lines: ["boom"]}
  end

  # MA-154: 11 failures of a component test, each with the page's whole HTML, made an answer of 92,000 characters.
  test "a failure that prints a whole page keeps why it failed and where, in few characters" do
    page = Enum.map_join(1..400, "\n", &~s|  <div class="row row-#{&1}" data-label="#{String.duplicate("x", 200)}">|)
    why = "Invalid Chai property: toBeDisabled\n\nIgnored nodes: comments, script, style\n<html>\n#{page}\n</html>"
    escape = &(&1 |> String.replace("&", "&amp;") |> String.replace("<", "&lt;") |> String.replace(~s|"|, "&quot;"))

    report = """
    <testsuite name="src/Panel.test.tsx" tests="1" failures="1">
      <testcase classname="src/Panel.test.tsx" name="saves the cover" time="0.1">
        <failure message="#{escape.(why)}" type="Error">Error: #{escape.(why)}
     ❯ src/Panel.test.tsx:45:12</failure>
      </testcase>
    </testsuite>
    """

    assert {:ok, {%{failed: 1}, [%{location: "src/Panel.test.tsx:45", lines: lines}], 100}} = JUnitReport.parse(report)
    assert ["Error: Invalid Chai property: toBeDisabled", "Ignored nodes: comments, script, style" | _page] = lines
    assert List.last(lines) == " ❯ src/Panel.test.tsx:45:12"
    assert Enum.any?(lines, &(&1 =~ ~r/^\[\.\.\. \d+ lines left out \.\.\.\]$/))
    assert length(lines) <= 20
    assert lines |> Enum.join("\n") |> byte_size() <= 2_000
  end

  test "reading files merges their reports; none, or one that is not a report, reads as none" do
    dir = Path.join(System.tmp_dir!(), "junit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "a.xml"), @gradle)
    File.write!(Path.join(dir, "b.xml"), @swift)
    File.write!(Path.join(dir, "c.xml"), "not xml <")

    assert {:ok, {%{passed: 2, failed: 2, skipped: 1, excluded: 0}, [_gradle, _swift], 430}} =
             JUnitReport.read_files(Enum.map(~w(a.xml b.xml c.xml missing.xml), &Path.join(dir, &1)))

    assert JUnitReport.read_files([Path.join(dir, "c.xml")]) == :none
    assert JUnitReport.parse(~s(<testsuite><testcase name="t"/></testsuite>)) == {:ok, {%{passed: 1, failed: 0, skipped: 0, excluded: 0}, [], nil}}
  end
end
