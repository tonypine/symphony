defmodule SymphonyElixir.AgentTools.ListTests do
  @moduledoc """
  The `list_tests` agent tool: the tests each of the given test files declares, as Symphony itself
  reads them (`SymphonyElixir.TestRunner.tests_in/3`), so no agent works a test's name out of its
  file. It reads the files of the run's workspace and runs nothing, so it has no call limit.

  Each file's answer has its `tests`, in order, each with its `name`, its `line` and `computed` when
  the name is made as the tests run (given then as the file writes it), and `select`, what its test
  tool runs the file by (its path, or the names it filters by). A file that cannot be listed says why
  (`unknown`).
  """

  alias SymphonyElixir.AgentTools.CodeStep
  alias SymphonyElixir.{RepoManifest, TestRunner}

  @max_files 50

  @type error :: {:list_tests, %{String.t() => String.t()}}

  @doc "The tool's input schema, as `SymphonyElixir.Codex.DynamicTool` lists it."
  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => "list_tests",
      "description" =>
        "List the tests in the given test files: each test's name and line, the same for every language. " <>
          "Use it when you need a test's name, such as to record the proof of a check; never work a name out yourself. It runs nothing: `run_tests` runs files.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["files"],
        "properties" => %{
          "files" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => @max_files,
            "items" => %{"type" => "string"},
            "description" => "Test files, relative to the workspace."
          }
        }
      }
    }
  end

  @doc "The tests of `args`' `files` in the session `context`'s workspace (see the moduledoc)."
  @spec run(map(), map()) :: {:ok, map()} | {:error, error()}
  def run(context, args) do
    with {:ok, files} <- files(Map.get(args, "files")),
         {:ok, workspace} <- workspace(context),
         {:ok, toolchain} <- toolchain(Map.get(context, :manifest)) do
      {:ok, %{"files" => Enum.map(files, &Map.put(listed(&1, toolchain, workspace), "file", &1))}}
    end
  end

  defp listed(file, toolchain, workspace) do
    with true <- Path.type(file) == :relative and ".." not in Path.split(file),
         {:ok, %{select: select, tests: tests}} <- TestRunner.tests_in(toolchain, file, workspace) do
      %{"select" => select, "tests" => Enum.map(tests, &Map.new(&1, fn {key, value} -> {Atom.to_string(key), value} end))}
    else
      :not_a_test_file -> %{"unknown" => "not a test file of any test runner in the repository's manifest"}
      :unknown -> %{"unknown" => "its tests cannot all be read without running them"}
      _unreadable -> %{"unknown" => "not a file in the workspace"}
    end
  end

  defp files(files) when is_list(files) and files != [] and length(files) <= @max_files do
    if Enum.all?(files, &is_binary/1), do: {:ok, Enum.uniq(files)}, else: files(nil)
  end

  defp files(_files), do: refusal("invalid_files", "`files` must list 1 to #{@max_files} test files, relative to the workspace.")

  defp workspace(context) do
    with {:error, _reason} <- CodeStep.local_workspace(context),
         do: refusal("no_workspace", "list_tests reads only a workspace on the host Symphony runs the session on, and this session has none there.")
  end

  defp toolchain(%RepoManifest{toolchains: [toolchain | _rest]}), do: {:ok, toolchain}

  defp toolchain(_manifest),
    do: refusal("no_manifest", "This run started with no repository manifest with a toolchain (.symphony/manifest.yml), which names the test files. Call manifest_check to check it.")

  defp refusal(reason, message), do: {:error, {:list_tests, %{"reason" => reason, "message" => message}}}
end
