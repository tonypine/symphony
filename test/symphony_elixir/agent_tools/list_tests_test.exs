defmodule SymphonyElixir.AgentTools.ListTestsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.{ListTests, TicketLedger}
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Part, Toolchain}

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
      "test/broken_test.exs" => "defmodule (",
      # A helper's base another file declares, the cause SY-46 met: the file's own tests are listed all the same.
      "macos/Tests/Core/CTests.swift" => "final class Fake: Scheduler {}\nclass CTests: XCTestCase { func testC() {} }",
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
    files = [
      "test/a_test.exs",
      "macos/Tests/Core/ATests.swift",
      "macos/Tests/Core/Doubles.swift",
      "test/a.sh",
      "macos/Tests/Core/CTests.swift",
      "test/broken_test.exs",
      "lib/a.ex",
      "test/gone_test.exs",
      "../a_test.exs"
    ]

    assert {true, %{"files" => listed}} = call(%{"files" => files ++ files}, session)

    assert listed == [
             %{
               "file" => "test/a_test.exs",
               "tests" => [%{"name" => "adds", "line" => 1}, %{"name" => ~S(adds #{n}), "line" => 2, "computed" => true}]
             },
             %{"file" => "macos/Tests/Core/ATests.swift", "tests" => [%{"name" => "ATests/testA", "line" => 1}]},
             %{"file" => "macos/Tests/Core/Doubles.swift", "tests" => []},
             %{"file" => "test/a.sh", "whole_file" => "it has no tests by name: its runner runs the whole file, so give it to {{tool:run_tests}} in `files`"},
             %{"file" => "macos/Tests/Core/CTests.swift", "tests" => [%{"name" => "CTests/testC", "line" => 2}], "left_out" => ["any tests Fake inherits from Scheduler"]},
             %{"file" => "test/broken_test.exs", "unknown" => "Symphony could not read its tests: give the file to {{tool:run_tests}} in `files`"},
             %{"file" => "lib/a.ex", "unknown" => "not a test file of any test runner in the repository's manifest"},
             %{"file" => "test/gone_test.exs", "unknown" => "not a file in the workspace"},
             %{"file" => "../a_test.exs", "unknown" => "not a file in the workspace"}
           ]
  end

  test "a file named by its path from its product's folder is listed as that file, and one two products have names them", %{session: session} do
    workspace = session[:workspace]
    runner = %{"name" => "apps", "test_files" => ["apps/**/*_test.exs"], "run" => "mix test {files}", "tool" => "exunit", "source" => "s"}
    parts = [%Part{id: "api", kind: :service, paths: ["apps/api"]}, %Part{id: "site", kind: :client, paths: ["apps/site"]}]
    manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [runner]}], parts: parts}

    for file <- ~w(apps/site/src/map_test.exs apps/api/src/both_test.exs apps/site/src/both_test.exs) do
      File.mkdir_p!(Path.dirname(Path.join(workspace, file)))
      File.write!(Path.join(workspace, file), ~S(test "adds", do: :ok))
    end

    assert {true, %{"files" => listed}} = call(%{"files" => ["src/map_test.exs", "apps/site/src/map_test.exs", "src/both_test.exs"]}, Keyword.put(session, :manifest, manifest))

    assert listed == [
             %{"file" => "apps/site/src/map_test.exs", "tests" => [%{"name" => "adds", "line" => 1}]},
             %{"file" => "src/both_test.exs", "unknown" => "not a file in the workspace. It may be any of these: apps/api/src/both_test.exs, apps/site/src/both_test.exs."}
           ]
  end

  test "a coding run has the tool, and it refuses what it cannot read", %{session: session} do
    assert "list_tests" in Enum.map(DynamicTool.tool_specs(), & &1["name"])
    assert ListTests.tool_spec()["description"] =~ "never work a name out yourself"

    reason = fn args, opts ->
      assert {false, %{"error" => %{"reason" => reason}}} = call(args, opts)
      reason
    end

    assert {false, %{"error" => %{"code" => "argument_shape"}}} = call(%{"files" => "a"}, session)
    for files <- [[], [1], Enum.map(1..51, &"test/#{&1}_test.exs")], do: assert(reason.(%{"files" => files}, session) == "invalid_files")
    assert reason.(%{"files" => ["a"]}, Keyword.delete(session, :workspace)) == "no_workspace"
    assert reason.(%{"files" => ["a"]}, Keyword.delete(session, :manifest)) == "no_manifest"
  end

  # A file of each language, with the names a search of its text does not find.
  @samples %{
    "test/b_test.exs" => ~S"""
    defmodule BTest do
      describe "a shift" do
        test ~s(starts "late"), do: :ok

        for n <- [1] do
          if n, do: :ok
        test "ends #{n}", do: :ok
        end
      end
    end
    """,
    "macos/Tests/Core/BTests.swift" => "@Suite struct Outer { struct Inner { @Test func deep() {} } }\nclass BTests: XCTestCase { func testB() {} }\n",
    "go/b_test.go" => "package b\n\nfunc TestB(t *testing.T) {}\n",
    "jvm/BTest.kt" => "class BTest {\n  @Test fun plain() {}\n  @Test fun `adds two`() {}\n}\n",
    "jvm/CTest.java" => "class CTest {\n  @Test void plain() {}\n}\n",
    "js/b.test.ts" => ~S"""
    it('doesn\'t', () => {})
    test(`spans
      lines`, () => {})
    """
  }
  @sample_runners @runners ++
                    [
                      %{"name" => "go", "test_files" => ["go/**/*_test.go"], "run" => "go test", "dir" => "go", "tool" => "go", "source" => "s"},
                      %{"name" => "gradle", "test_files" => ["jvm/*.kt", "jvm/*.java"], "run" => "gradle test", "tool" => "gradle", "source" => "s"},
                      %{"name" => "vitest", "test_files" => ["js/*.test.ts"], "run" => "vitest", "tool" => "vitest", "source" => "s"}
                    ]

  test "a file of a test runner the change adds to the workspace's manifest is listed", %{session: session} do
    write = fn path, text ->
      File.mkdir_p!(Path.dirname(Path.join(session[:workspace], path)))
      File.write!(Path.join(session[:workspace], path), text)
    end

    write.("js/b.test.ts", "it('adds', () => {})\n")
    assert {true, %{"files" => [%{"unknown" => "not a test file of any test runner" <> _rest}]}} = call(%{"files" => ["js/b.test.ts"]}, session)

    write.(".symphony/manifest.yml", "version: 7\nstatus: empty\ntoolchain:\n  tests:\n    - {name: vitest, test_files: [\"js/*.test.ts\"], run: vitest, tool: vitest, source: package.json}\n")
    assert {true, %{"files" => [%{"tests" => [%{"name" => "adds"}]}]}} = call(%{"files" => ["js/b.test.ts"]}, session)
  end

  test "every name it lists is one a proof may give, in any language, and one it does not list is refused", %{session: session} do
    workspace = session[:workspace]
    {_out, 0} = System.cmd("git", ["init", "-q"], cd: workspace)
    manifest = %{@manifest | toolchains: [%Toolchain{host: :linux, tests: @sample_runners}]}
    context = %{workspace: workspace, manifest: manifest}

    for {file, text} <- @samples do
      File.mkdir_p!(Path.dirname(Path.join(workspace, file)))
      File.write!(Path.join(workspace, file), text)

      assert {true, %{"files" => [%{"tests" => [_ | _] = tests}]}} = call(%{"files" => [file]}, Keyword.put(session, :manifest, manifest))

      for %{"name" => name} <- tests, said <- [name, ~s("#{name}"), String.replace(name, ~r/\s+/, " ")] do
        for proof <- [%{test: "#{file}: #{said}"}, %{tests: [%{file: file, name: said}]}] do
          assert TicketLedger.find_tests(context, "check.proved", [{nil, proof}]) == :ok, inspect(proof)
        end
      end

      for proof <- [%{test: "#{file}: made up"}, %{tests: [%{file: file, name: "made up"}]}] do
        assert {:error, _refused} = TicketLedger.find_tests(context, "check.proved", [{nil, proof}])
      end
    end

    # A file that is gone, or outside the checkout, has no test.
    gone = %{tests: [%{file: "test/gone_test.exs", name: "adds"}]}
    assert {:error, _refused} = TicketLedger.find_tests(context, "check.proved", [{nil, gone}])
  end
end
