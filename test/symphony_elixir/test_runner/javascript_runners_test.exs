defmodule SymphonyElixir.TestRunner.JavaScriptRunnersTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.{Jest, Vitest}

  @vitest_report ~s(<testsuites><testsuite><testcase classname="src/sum.test.ts" name="adds" time="0.002"/></testsuite></testsuites>)

  setup do
    workspace = Path.join(System.tmp_dir!(), "node-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(workspace, "admin"))
    on_exit(fn -> File.rm_rf(workspace) end)
    %{workspace: workspace}
  end

  test "Vitest writes a JUnit report", %{workspace: workspace} do
    report = Path.join(workspace, "r.xml")
    assert Vitest.name() == "vitest"
    assert Vitest.report_arguments(%{report_path: report}) == ["--reporter=junit", "--outputFile=" <> report]

    File.write!(report, @vitest_report)
    assert {:ok, {%{passed: 1}, [], 2}} = Vitest.read_results(%{report_path: report})
  end

  test "Jest writes its own JSON report: failed tests, and a file that failed to run", %{workspace: workspace} do
    admin = Path.join(workspace, "admin")
    report = Path.join(workspace, "r.json")
    assert Jest.name() == "jest"
    assert Jest.report_arguments(%{report_path: report}) == ["--json", "--outputFile=" <> report]

    assert Jest.read_results(%{report_path: report, project_dir: admin}) == :none

    File.write!(
      report,
      Jason.encode!(%{
        "numPassedTests" => 1,
        "numFailedTests" => 2,
        "numPendingTests" => 1,
        "testResults" => [
          %{
            "name" => Path.join(admin, "src/sum.test.ts"),
            "status" => "failed",
            "startTime" => 1000,
            "endTime" => 1250,
            "assertionResults" => [
              %{"fullName" => "sum adds", "status" => "passed", "failureMessages" => []},
              %{"fullName" => "sum fails", "status" => "failed", "failureMessages" => ["Error: expect(received).toBe(expected)\n\nExpected: 4\nReceived: 3"], "location" => %{"line" => 5}},
              %{"fullName" => "sum other", "status" => "failed", "failureMessages" => ["Error: x\n    at src/other.test.ts:9:1"], "location" => nil}
            ]
          },
          %{"name" => Path.join(admin, "src/broken.test.ts"), "status" => "failed", "message" => "SyntaxError: Unexpected token", "assertionResults" => []}
        ]
      })
    )

    assert {:ok, {counts, [fails, other, broken], 250}} = Jest.read_results(%{report_path: report, project_dir: admin})
    assert counts == %{passed: 1, failed: 3, skipped: 1, excluded: 0}
    assert fails == %{test: "sum fails", location: "src/sum.test.ts:5", lines: ["Error: expect(received).toBe(expected)", "Expected: 4", "Received: 3"]}
    assert other.location == "src/other.test.ts:9"
    assert broken == %{test: "src/broken.test.ts", location: nil, lines: ["SyntaxError: Unexpected token"]}

    assert Jest.parse(%{"testResults" => []}, admin) == {%{passed: 0, failed: 0, skipped: 0, excluded: 0}, [], nil}
  end
end
