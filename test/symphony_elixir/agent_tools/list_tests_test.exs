defmodule SymphonyElixir.AgentTools.ListTestsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.ListTests
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Toolchain

  @runners [
    %{"name" => "exunit", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "tool" => "exunit", "source" => "s"},
    %{"name" => "shell", "test_files" => ["test/*.sh"], "run" => "sh {files}", "tool" => "shell", "source" => "s"},
    %{"name" => "swift", "test_files" => ["macos/Tests/**/*.swift"], "run" => "swift test {test_names:--filter %}", "dir" => "macos", "hosts" => ["macos"], "tool" => "swift", "source" => "s"}
  ]
  @manifest %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: @runners}]}

  setup do
    workspace = Path.join(System.tmp_dir!(), "list-tests-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(workspace) end)

    files = %{
      "test/a_test.exs" => ~S(test "adds", do: :ok) <> "\n" <> ~S(test "adds #{n}", do: :ok),
      "test/a.sh" => "exit 0",
      "lib/a.ex" => "",
      "macos/Tests/Core/Doubles.swift" => "struct FakeClock {}",
      "macos/Tests/Core/ATests.swift" => "class ATests: XCTestCase { func testA() {} }"
    }

    for {file, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(workspace, file)))
      File.write!(Path.join(workspace, file), text)
    end

    %{session: [workspace: workspace, manifest: @manifest, run_kind: "implementation"]}
  end

  defp call(args, opts) do
    response = DynamicTool.execute("list_tests", args, opts)
    {response["success"], Jason.decode!(response["output"])}
  end

  test "it lists each file's tests, whatever its language and the hosts its runner runs on", %{session: session} do
    files = ["test/a_test.exs", "macos/Tests/Core/ATests.swift", "macos/Tests/Core/Doubles.swift", "test/a.sh", "lib/a.ex", "test/gone_test.exs", "../a_test.exs"]

    assert {true, %{"files" => listed}} = call(%{"files" => files ++ files}, session)

    assert listed == [
             %{
               "file" => "test/a_test.exs",
               "select" => ["test/a_test.exs"],
               "tests" => [%{"name" => "adds", "line" => 1}, %{"name" => ~S(adds #{n}), "line" => 2, "computed" => true}]
             },
             %{"file" => "macos/Tests/Core/ATests.swift", "select" => ["^Core\\.ATests/"], "tests" => [%{"name" => "ATests/testA", "line" => 1}]},
             %{"file" => "macos/Tests/Core/Doubles.swift", "select" => [], "tests" => []},
             %{"file" => "test/a.sh", "unknown" => "its tests cannot all be read without running them"},
             %{"file" => "lib/a.ex", "unknown" => "not a test file of any test runner in the repository's manifest"},
             %{"file" => "test/gone_test.exs", "unknown" => "not a file in the workspace"},
             %{"file" => "../a_test.exs", "unknown" => "not a file in the workspace"}
           ]
  end

  test "a coding run has the tool, and it refuses what it cannot read", %{session: session} do
    assert "list_tests" in Enum.map(DynamicTool.tool_specs(), & &1["name"])
    assert ListTests.tool_spec()["description"] =~ "never work a name out yourself"

    reason = fn args, opts ->
      assert {false, %{"error" => %{"reason" => reason}}} = call(args, opts)
      reason
    end

    for files <- [[], "a", [1], Enum.map(1..51, &"test/#{&1}_test.exs")], do: assert(reason.(%{"files" => files}, session) == "invalid_files")
    assert reason.(%{"files" => ["a"]}, Keyword.delete(session, :workspace)) == "no_workspace"
    assert reason.(%{"files" => ["a"]}, Keyword.delete(session, :manifest)) == "no_manifest"
  end
end
