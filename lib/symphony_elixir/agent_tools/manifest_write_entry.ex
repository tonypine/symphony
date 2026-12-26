defmodule SymphonyElixir.AgentTools.ManifestWriteEntry do
  @moduledoc """
  The `manifest_write_entry` agent tool: adds or replaces one entry of the repository manifest of the
  session's workspace (`.symphony/manifest.yml`), so a coding run gives the entry's fields and never
  looks for its place in the YAML. The agent may edit the file by hand just as well.

  `section` is a test runner's (`toolchain.tests`), a runtime's (`toolchain.runtimes`) or a
  service's (`services`); `name` is the entry's name (a runtime's key) and `entry` its fields as the
  manifest's format has them. An entry of that name is replaced whole, any other is added after the
  last. The text is changed in place (`SymphonyElixir.RepoManifest.YamlText`): the file's comments and
  layout stay. The whole result is read with Symphony's own loader
  (`SymphonyElixir.RepoManifest.parse/2`) before anything is written: one it refuses, an entry whose
  command has a shell operator (`SymphonyElixir.RepoManifest.ShellOperators`), or a file whose
  layout cannot be edited safely, is left as it was, with the problems as `manifest_check` lists them.
  The map is not checked against the workspace's files here, since no such entry changes it:
  `manifest_check` and a push do that.

  The answer has the entry as written, says that the file is part of the ticket's change, and what
  the entry means to this run: `run_tests` reads a new test runner at its next call, `start_service` a
  service, and a runtime is installed with `runtime_add`.

  `run_tests` writes the runner a call gave it with the same code (`check_entry/4`, `write_entry/4`).
  """

  alias SymphonyElixir.AgentTools.{CodeStep, ManifestCheck}
  alias SymphonyElixir.{PathSafety, RepoManifest}
  alias SymphonyElixir.RepoManifest.{ShellOperators, YamlText}

  @manifest_path ".symphony/manifest.yml"
  @sections %{"toolchain.tests" => "test runner", "toolchain.runtimes" => "runtime", "services" => "service"}

  @type error :: {:manifest_write_entry, %{String.t() => String.t() | [map()]}}

  @doc "The tool's input schema, as `SymphonyElixir.Codex.DynamicTool` lists it."
  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => "manifest_write_entry",
      "description" =>
        "Add or replace one entry of the workspace's repository manifest (#{@manifest_path}): a test runner, a runtime or a service. " <>
          "Give the entry's fields; Symphony checks them, writes the YAML in its place, keeps the file's comments, and answers the entry as written. " <>
          "An entry the manifest's format refuses is not written, and the answer lists its problems. You may edit the file by hand instead. " <>
          "The file is part of your change: commit it. `{{tool:manifest_check}}` with `show: \"format\"` and `sections: [\"tests-fields\"]` (or `toolchain-fields`, `service-fields`) gives every field.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["section", "name", "entry"],
        "properties" => %{
          "section" => %{"type" => "string", "enum" => @sections |> Map.keys() |> Enum.sort(), "description" => "The part of the manifest the entry is in."},
          "name" => %{"type" => "string", "description" => "The entry's name: a test runner's or a service's `name`, a runtime's key (node). An entry of that name is replaced whole."},
          "entry" => %{
            "type" => "object",
            "description" =>
              "The entry's fields, as the manifest has them. toolchain.tests: `test_files` (globs), `run` (with {files}), `tool`, `source`, and any of `dir`, `before`, `services`, `env`, `related`, `when`, `hosts`, ... " <>
                "toolchain.runtimes: `version`, and `platforms` when it exists only on some. services: `required_by` ([{stage: tests}]), `source`, and any of `version`, `port`."
          }
        }
      }
    }
  end

  @doc "Writes `args`' `entry` for the session `context` (see the moduledoc)."
  @spec run(map(), map()) :: {:ok, map()} | {:error, error()}
  def run(context, args) do
    with {:ok, section, name, entry} <- asked(args),
         {:ok, workspace} <- local_workspace(context),
         {:ok, answer} <- write_entry(workspace, section, name, entry) do
      {:ok, Map.put(answer, "in_this_run", in_this_run(section, name, entry, Map.get(context, :manifest)))}
    end
  end

  @doc "Whether `write_entry/4` would write the entry: `:ok`, or its refusal. It writes nothing."
  @spec check_entry(Path.t(), String.t(), String.t(), map()) :: :ok | {:error, error()}
  def check_entry(workspace, section, name, entry) do
    with {:ok, _edit} <- edit(workspace, section, name, entry), do: :ok
  end

  @doc """
  Writes `entry` under `name` in the `section` of the manifest in `workspace`: what the tool answers of
  it (`written`, `path`, `entry` as written, `message`), or its refusal, the file left as it was.
  """
  @spec write_entry(Path.t(), String.t(), String.t(), map()) :: {:ok, map()} | {:error, error()}
  def write_entry(workspace, section, name, entry) do
    with {:ok, edit} <- edit(workspace, section, name, entry),
         :ok <- write(workspace, edit) do
      message = message(edit, @sections[section], name)
      {:ok, %{"written" => edit.changed?, "path" => @manifest_path, "entry" => edit.entry_text, "message" => message}}
    end
  end

  defp message(%{changed?: false}, kind, name), do: "#{@manifest_path} has the #{kind} #{name} just so already: nothing was written."

  defp message(edit, kind, name) do
    "Symphony #{if edit.replaced?, do: "replaced", else: "wrote"} the #{kind} #{name} in #{@manifest_path}. " <>
      "The file is now changed in the workspace and is part of this ticket's change: commit it with the change and name it in the pull request."
  end

  defp asked(%{"section" => section, "name" => name, "entry" => %{} = entry}) when is_map_key(@sections, section) and is_binary(name) do
    cond do
      String.trim(name) == "" -> refusal("invalid_entry", "`name` is empty: give the entry's name.")
      Map.get(entry, "name", name) != name -> refusal("invalid_entry", "`entry` names itself #{inspect(entry["name"])}, and `name` is #{inspect(name)}: give one name, in `name`.")
      true -> {:ok, section, name, entry}
    end
  end

  defp asked(_args),
    do: refusal("invalid_entry", "Give `section` (one of #{@sections |> Map.keys() |> Enum.sort() |> Enum.join(", ")}), the entry's `name`, and `entry`, an object with its fields.")

  defp local_workspace(context) do
    case CodeStep.local_workspace(context) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, {:ssh_worker, worker_host}} -> refusal("unsupported_for_ssh_worker", "{{tool:manifest_write_entry}} writes in a local workspace; this run's is on #{worker_host}.")
      {:error, :no_workspace} -> refusal("no_workspace", "This session has no workspace to write #{@manifest_path} in.")
    end
  end

  # The manifest's text with the entry in it, read back as Symphony reads it.
  defp edit(workspace, section, name, entry) do
    with :ok <- in_workspace(workspace),
         {:ok, yaml} <- read(workspace),
         {:ok, document} <- decode(yaml),
         {document, path, replaced?} = with_entry(document, section, name, entry),
         {:ok, changed} <- rewrite(yaml, document),
         {:ok, manifest} <- parse(changed),
         :ok <- refuse_shell_operators(manifest, entry) do
      entry_text = YamlText.text_at(changed, path)
      {:ok, %{yaml: changed, changed?: changed != yaml, replaced?: replaced?, entry_text: entry_text}}
    end
  end

  # A link would have Symphony, outside the agent's sandbox, write another file.
  defp in_workspace(workspace) do
    with {:ok, root} <- PathSafety.canonicalize(workspace),
         {:ok, path} <- PathSafety.canonicalize(Path.join(workspace, @manifest_path)),
         true <- path == Path.join(root, @manifest_path) do
      :ok
    else
      _elsewhere -> refusal("not_written", "#{@manifest_path} is a link to another file: edit that file by hand. Nothing was written.")
    end
  end

  defp read(workspace), do: workspace |> Path.join(@manifest_path) |> File.read() |> file_result()
  defp write(_workspace, %{changed?: false}), do: :ok
  defp write(workspace, edit), do: workspace |> Path.join(@manifest_path) |> File.write(edit.yaml) |> file_result()

  defp file_result({:error, reason}),
    do: refusal("not_written", "#{@manifest_path} cannot be read or written in the workspace (#{:file.format_error(reason)}). Nothing was written.")

  defp file_result(done), do: done

  defp decode(yaml) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, %{} = document} -> {:ok, document}
      _no_document -> parse(yaml)
    end
  end

  defp with_entry(document, "services", name, entry) do
    {services, index, replaced?} = with_item(document["services"], name, entry)
    {Map.put(document, "services", services), ["services", index], replaced?}
  end

  defp with_entry(document, "toolchain." <> box, name, entry) do
    toolchain = map_or_empty(document["toolchain"])

    {value, step, replaced?} =
      if box == "tests",
        do: with_item(toolchain["tests"], name, entry),
        else: with_runtime(map_or_empty(toolchain["runtimes"]), name, entry)

    {Map.put(document, "toolchain", Map.put(toolchain, box, value)), ["toolchain", box, step], replaced?}
  end

  defp with_item(items, name, entry) do
    items = List.wrap(items)
    entry = Map.put(entry, "name", name)

    case Enum.find_index(items, &match?(%{"name" => ^name}, &1)) do
      nil -> {items ++ [entry], length(items), false}
      index -> {List.replace_at(items, index, entry), index, true}
    end
  end

  # A runtime on every platform is its version alone.
  defp with_runtime(runtimes, name, entry) do
    runtime = if Map.keys(entry) == ["version"], do: entry["version"], else: entry
    {Map.put(runtimes, name, runtime), name, Map.has_key?(runtimes, name)}
  end

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_none), do: %{}

  defp rewrite(yaml, document) do
    with {:error, why} <- YamlText.rewrite(yaml, document),
         do: refusal("not_written", "Symphony cannot write the entry in #{@manifest_path} without risking the rest of the file: #{why}. Nothing was written: edit the file by hand.")
  end

  defp parse(yaml) do
    with {:error, {:invalid, problems}} <- RepoManifest.parse(yaml), do: not_accepted(problems)
  end

  # Of the entry given alone: another's was there before.
  defp refuse_shell_operators(manifest, entry) do
    commands = Map.values(entry)

    case for(finding <- ShellOperators.list_findings(manifest.raw), finding.command in commands, do: finding.problem) do
      [] -> :ok
      problems -> not_accepted(problems)
    end
  end

  defp not_accepted(problems) do
    errors = Enum.map(problems, &ManifestCheck.error_json/1)

    {:error,
     {:manifest_write_entry,
      %{
        "reason" => "not_accepted",
        "message" =>
          "Symphony does not take #{@manifest_path} with this entry, so nothing was written: #{Enum.join(problems, "; ")}. " <>
            "Fix the entry (or the file, for a problem elsewhere in it) and call again. The fields: {{tool:manifest_check}} with show: \"format\" and sections: [\"tests-fields\"] (or \"toolchain-fields\", \"service-fields\").",
        "errors" => errors
      }}}
  end

  defp in_this_run("toolchain.tests", name, _entry, %RepoManifest{toolchains: [%{tests: tests} | _rest]}) do
    if Enum.any?(tests, &(&1["name"] == name)),
      do: "This run started with a test runner of this name, and {{tool:run_tests}} keeps running it as it was then. The entry takes effect for the runs that start after it is on the base branch.",
      else: "{{tool:run_tests}} runs its files from the next call, without the secrets the entry names."
  end

  defp in_this_run("toolchain.tests", _name, _entry, _no_toolchain), do: "This run started with no toolchain: the entry takes effect for the runs that start after it is on the base branch."

  defp in_this_run("toolchain.runtimes", name, entry, _manifest),
    do: "The next runs have it from their start. This one does not have it yet: when it needs it, install it with {{tool:runtime_add}} (tool #{name}, version #{entry["version"]})."

  defp in_this_run("services", name, _entry, _manifest), do: "Nothing started it: when this run needs it, start it with {{tool:start_service}} (service #{name}), which reads this entry."

  defp refusal(reason, message), do: {:error, {:manifest_write_entry, %{"reason" => reason, "message" => message}}}
end
