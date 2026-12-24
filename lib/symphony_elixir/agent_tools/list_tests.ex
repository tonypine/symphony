defmodule SymphonyElixir.AgentTools.ListTests do
  @moduledoc """
  The `list_tests` agent tool: the tests each of the given test files declares, as Symphony itself
  reads them (`SymphonyElixir.TestRunner.tests_in/3`), so no agent works a test's name out of its
  file. It reads the files of the run's workspace and runs nothing, so it has no call limit.

  Each file's answer has its `tests`, in order, each with its `name`, its `line` and `computed` when
  the name is made as the tests run (given then as the file writes it), and, when some of the file's
  tests cannot be told for certain, which ones (`left_out`). A file with no list says why: its runner
  has no tests by name (`whole_file`), or it could not be read (`unknown`). The test runners are the
  ones `run_tests` knows (`SymphonyElixir.AgentTools.RunTests.with_runners_added/2`).
  """

  alias SymphonyElixir.AgentTools.{CodeStep, RunTests}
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
          "Use it when you need a test's name, to run that test alone with `{{tool:run_tests}}` or to record the proof of a check; never work a name out yourself. " <>
          "`left_out` says which tests of a file it cannot list; `whole_file` says a file has no tests by name, such as a shell script. It runs nothing.",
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
            "description" => "Test files, relative to the workspace; a path may also be given from its product's folder."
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
      toolchain = RunTests.with_runners_added(toolchain, workspace)
      manifest = context.manifest
      {:ok, %{"files" => files |> Enum.map(&listed_as(&1, RunTests.files_named(&1, workspace, manifest), toolchain, workspace)) |> Enum.uniq()}}
    end
  end

  # A file is listed by its workspace-relative path, as `run_tests` takes it: one named from its
  # product's folder is that file, and one that may be several files names them.
  defp listed_as(_given, [file], toolchain, workspace), do: Map.put(listed(file, toolchain, workspace), "file", file)
  defp listed_as(given, [], toolchain, workspace), do: Map.put(listed(given, toolchain, workspace), "file", given)

  defp listed_as(given, candidates, _toolchain, _workspace),
    do: %{"file" => given, "unknown" => "not a file in the workspace. It may be any of these: #{Enum.join(candidates, ", ")}."}

  defp listed(file, toolchain, workspace) do
    with true <- Path.type(file) == :relative and ".." not in Path.split(file),
         {:ok, %{tests: tests} = read} <- TestRunner.tests_in(toolchain, file, workspace) do
      listed = %{"tests" => Enum.map(tests, &Map.new(&1, fn {key, value} -> {Atom.to_string(key), value} end))}
      if read[:left_out], do: Map.put(listed, "left_out", read.left_out), else: listed
    else
      :whole_file -> %{"whole_file" => "it has no tests by name: its runner runs the whole file, so give it to {{tool:run_tests}} in `files`"}
      :not_a_test_file -> %{"unknown" => "not a test file of any test runner in the repository's manifest"}
      :unknown -> %{"unknown" => "Symphony could not read its tests: give the file to {{tool:run_tests}} in `files`"}
      _unreadable -> %{"unknown" => "not a file in the workspace"}
    end
  end

  defp files(files) when is_list(files) and files != [] and length(files) <= @max_files do
    if Enum.all?(files, &is_binary/1), do: {:ok, Enum.uniq(files)}, else: files(nil)
  end

  defp files(_files), do: refusal("invalid_files", "`files` must list 1 to #{@max_files} test files, relative to the workspace.")

  defp workspace(context) do
    with {:error, _reason} <- CodeStep.local_workspace(context),
         do: refusal("no_workspace", "{{tool:list_tests}} reads only a workspace on the host Symphony runs the session on, and this session has none there.")
  end

  defp toolchain(%RepoManifest{toolchains: [toolchain | _rest]}), do: {:ok, toolchain}

  defp toolchain(_manifest),
    do: refusal("no_manifest", "This run started with no repository manifest with a toolchain (.symphony/manifest.yml), which names the test files. Call {{tool:manifest_check}} to check it.")

  defp refusal(reason, message), do: {:error, {:list_tests, %{"reason" => reason, "message" => message}}}
end
