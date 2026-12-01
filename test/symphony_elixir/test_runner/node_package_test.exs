defmodule SymphonyElixir.TestRunner.NodePackageTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.{Jest, NodePackage, Vitest}

  @vitest_report ~s(<testsuites><testsuite><testcase classname="src/sum.test.ts" name="adds" time="0.002"/></testsuite></testsuites>)

  setup do
    workspace = Path.join(System.tmp_dir!(), "node-#{System.unique_integer([:positive])}")
    write!(workspace, "pnpm-lock.yaml", "")
    write!(workspace, "web/package.json", ~s({"devDependencies": {"vitest": "^2.0.0"}}))
    write!(workspace, "admin/package.json", ~s({"dependencies": {"jest": "^29.0.0"}}))
    %{workspace: workspace}
  end

  defp write!(root, path, text) do
    path = Path.join(root, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    path
  end

  test "a package is a runner's project when it lists the runner, and runs it through the lockfile's package manager", %{workspace: workspace} do
    assert Vitest.project?(Path.join(workspace, "web"))
    refute Vitest.project?(Path.join(workspace, "admin"))
    assert Jest.project?(Path.join(workspace, "admin"))
    refute Jest.project?(workspace)

    assert NodePackage.exec_prefix(Path.join(workspace, "web"), workspace) == ["pnpm", "exec"]
    File.rm!(Path.join(workspace, "pnpm-lock.yaml"))
    assert NodePackage.exec_prefix(Path.join(workspace, "web"), workspace) == ["npx"]

    for path <- ["src/sum.test.ts", "src/App.spec.tsx", "src/__tests__/sum.js"], do: assert(Vitest.test_file?(path) and Jest.test_file?(path))
    refute NodePackage.test_file?("src/sum.ts")
  end

  test "Vitest writes a JUnit report", %{workspace: workspace} do
    web = Path.join(workspace, "web")
    report = Path.join(workspace, "r.xml")
    assert Vitest.name() == "Vitest"

    assert Vitest.command(["src/sum.test.ts"], %{workspace: workspace, project_dir: web, report_path: report}) ==
             ["pnpm", "exec", "vitest", "run", "src/sum.test.ts", "--reporter=junit", "--outputFile=" <> report]

    File.write!(report, @vitest_report)
    assert {:ok, {%{passed: 1}, [], 2}} = Vitest.read_results(%{report_path: report})
  end

  test "Jest writes its own JSON report: failed tests, and a file that failed to run", %{workspace: workspace} do
    admin = Path.join(workspace, "admin")
    report = Path.join(workspace, "r.json")
    assert Jest.name() == "Jest"

    assert Jest.command(["src/sum.test.ts"], %{workspace: workspace, project_dir: admin, report_path: report}) ==
             ["pnpm", "exec", "jest", "src/sum.test.ts", "--json", "--outputFile=" <> report]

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
