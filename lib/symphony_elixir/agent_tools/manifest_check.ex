defmodule SymphonyElixir.AgentTools.ManifestCheck do
  @moduledoc """
  The `manifest_check` agent tool: reads the repository manifest of the session's workspace
  (`.symphony/manifest.yml`, the file on disk, committed or not) with Symphony's own loader
  (`SymphonyElixir.RepoManifest.parse/2`) and answers what Symphony makes of it, so a run that
  writes or changes a manifest knows before it ends whether Symphony takes it. It also serves the
  manifest's format, which a run in another repository cannot read from Symphony's own.

  `show` picks the answer:

    * `check` (the default): `accepted`, and for a manifest Symphony refuses its `errors`, each the
      place in the document (the map's against the workspace's files too, as a push checks it: every
      file the workspace's git tracks or would add has one owner, every CI workflow is listed) (`at`, a JSON pointer such as `#/toolchain/lint/0`) and the `problem`
      there and the `rule`, what the format says of that place (`SymphonyElixir.RepoManifest.Schema.rule/2`). A command with a
      shell operator that runs without a shell is an error too (`SymphonyElixir.RepoManifest.ShellOperators`), though the loader takes it. For one it takes, `derived`: the `toolchain` (its host, runtimes, what it requires, its
      secrets' names and network), the `steps` of a coding run's step list that the manifest gives
      commands (`SymphonyElixir.StepList`), each with its entries or why it is `empty`, what
      `run_checks` and `run_tests` pick from (`run_checks`: the fast `format`, `lint` and `types`
      entries; `run_tests`: the test runners with their `test_files`), the map (`parts`, each with
      its kind, platforms and paths; `connections`; `scenarios`, each with what it covers, its run
      line or workflow), the `products` (their app environment's commands, services and builds,
      their UI adapter), the `services` and the `design_documents` QA judges by. `in_use` says whether the run's tools and steps already use this manifest: they use
      the one the run started with (the session's `manifest`), so a manifest the run changed takes
      effect for the runs that start after it reaches the base branch, but for the test runners it adds,
      which `run_tests` and `list_tests` read at once, and its services, which `start_service` does.
    * `format`: the manifest's reference (`docs/design/repo-manifest/README.md`,
      `SymphonyElixir.RepoManifest.Reference`): the `sections` asked for, or with none named what the
      manifest is and the names of the sections. Each definition of the JSON schema is one too
      (`tests-fields`). The whole reference is 28,000 characters, and a turn that opens it needs one
      topic.
    * `schema`: its JSON schema (`priv/manifest.schema.json`), which the loader validates against.

  It only reads, so every run kind has it. `check` needs a workspace on Symphony's host (or the
  runner's sandbox); `format` and `schema` need none. Both documents are read when this module is
  compiled, so the runner's release in a sandbox holds them.
  """

  alias SymphonyElixir.AgentTools.CodeStep
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Part, Product, Reference, Scenario, Schema, ShellOperators, Toolchain}
  alias SymphonyElixir.StepList

  @manifest_path ".symphony/manifest.yml"
  @shows ~w(check format schema)
  @entry_keys ~w(name tool run check fix related before services files test_files when paths dir hosts cost secrets)
  @app_keys [:prepare, :start, :ready, :stop, :services, :needs, :builds, :secrets, :requires]

  @type error :: {:manifest_check, %{String.t() => String.t()}}

  @doc "The tool's input schema, as `SymphonyElixir.Codex.DynamicTool` lists it."
  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => "manifest_check",
      "description" =>
        "Check the workspace's repository manifest (#{@manifest_path}) as Symphony reads it, or read the manifest's format. " <>
          "With no argument: whether Symphony accepts the file as it is on disk, the errors with the place of each, and what Symphony derives from it " <>
          "(the toolchain, the commands of each step, what {{tool:run_checks}} and {{tool:run_tests}} pick from, the map's parts, connections and scenarios, the products and their services). " <>
          "`show: \"format\"` returns the sections of the format's reference that `sections` names, or what the manifest is and the sections' names; `show: \"schema\"` its JSON schema. It changes nothing and has no call limit.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "show" => %{"type" => "string", "enum" => @shows, "description" => "`check` (default), `format` or `schema`."},
          "sections" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "With `show: \"format\"`: the sections to read, such as `tests-fields` (a test runner's fields) or `deploy`. Left out, their names are listed."
          }
        }
      }
    }
  end

  @doc "Answers `args`' `show` for the session `context` (see the moduledoc)."
  @spec run(map(), map()) :: {:ok, map()} | {:error, error()}
  def run(context, args) do
    names = args |> Map.get("sections") |> List.wrap()

    case Map.get(args, "show", if(names == [], do: "check", else: "format")) do
      "check" -> check(context)
      "format" -> format(names)
      "schema" -> {:ok, %{"schema" => Schema.document(7)}}
      other -> refusal("invalid_show", "#{inspect(other)} is not one of #{Enum.join(@shows, ", ")}.")
    end
  end

  defp format([]) do
    [overview | _rest] = sections = Reference.sections()

    {:ok,
     %{
       "format" => overview.text,
       "sections" => Enum.map(sections, & &1.name) ++ Enum.sort(Map.keys(fields())),
       "next" =>
         "Read the ones you need: {{tool:manifest_check}} with show: \"format\" and `sections`, their names. One that ends in `-fields` is the schema of that entry, every field with what it means " <>
           "(a `$ref` in it to `#/$defs/step` is the section `step-fields`); the others explain."
     }}
  end

  defp format(names) do
    sections = Reference.sections()
    names = Enum.map(names, &get_section_name(&1, sections))
    texts = for %{name: name, text: text} <- sections, name in names, do: text
    fields = Map.take(fields(), names)

    case names -- (Enum.map(sections, & &1.name) ++ Map.keys(fields)) do
      [] ->
        {:ok, %{"format" => Enum.join(texts, "\n\n"), "fields" => fields} |> Map.reject(fn {_key, value} -> value in ["", %{}] end)}

      unknown ->
        refusal("unknown_section", "The format has no section #{Enum.map_join(unknown, ", ", &inspect/1)}. {{tool:manifest_check}} with show: \"format\" and no `sections` lists them.")
    end
  end

  # An entry's own key in the manifest (`wider`) names its fields' section (`wider-fields`), unless a section
  # has that very name.
  defp get_section_name(name, sections) do
    fields_section = "#{name}-fields"
    if Enum.all?(sections, &(&1.name != name)) and is_map_key(fields(), fields_section), do: fields_section, else: name
  end

  # The schema's definitions, each a section of its own: the reference explains the format, and the
  # fields of an entry (a test runner's, a service's) are written in the schema alone.
  defp fields, do: Map.new(Schema.document(7)["$defs"], fn {name, definition} -> {String.replace(name, "_", "-") <> "-fields", definition} end)

  defp check(context) do
    with {:ok, workspace} <- local_workspace(context) do
      path = Path.join(workspace, @manifest_path)

      case File.read(path) do
        {:ok, yaml} -> {:ok, checked(RepoManifest.parse(yaml, tree: tracked_files(workspace), read_file: &File.read(Path.join(workspace, &1))), context)}
        {:error, :enoent} -> {:ok, rejected([%{"at" => @manifest_path, "problem" => "the workspace has no such file: Symphony reads the manifest from this path at the repository root"}])}
        {:error, reason} -> {:ok, rejected([%{"at" => @manifest_path, "problem" => "the file cannot be read (#{:file.format_error(reason)})"}])}
      end
    end
  end

  # The files the workspace's git tracks or would add (not ignored), as a push of it would carry;
  # nil (no tree check) for a workspace git cannot list.
  defp tracked_files(workspace) do
    case SymphonyElixir.Workspace.safe_git(["-C", workspace, "ls-files", "--cached", "--others", "--exclude-standard"]) do
      {output, 0} -> output |> String.split("\n", trim: true) |> Enum.filter(&File.exists?(Path.join(workspace, &1)))
      {_output, _status} -> nil
    end
  end

  defp local_workspace(context) do
    case CodeStep.local_workspace(context) do
      {:ok, workspace} ->
        {:ok, workspace}

      {:error, {:ssh_worker, worker_host}} ->
        refusal("unsupported_for_ssh_worker", "{{tool:manifest_check}} reads a local workspace; this run's is on #{worker_host}. `show: \"format\"` and `show: \"schema\"` need none.")

      {:error, :no_workspace} ->
        refusal("no_workspace", "This session has no workspace to read #{@manifest_path} from. `show: \"format\"` and `show: \"schema\"` need none.")
    end
  end

  defp checked({:ok, %RepoManifest{} = manifest}, context) do
    case ShellOperators.list_findings(manifest.raw) do
      [] -> accepted(manifest, context)
      findings -> rejected(Enum.map(findings, &error_json(&1.problem)))
    end
  end

  defp checked({:error, {:invalid, problems}}, _context), do: rejected(Enum.map(problems, &error_json/1))

  defp accepted(manifest, context) do
    %{
      "accepted" => true,
      "path" => @manifest_path,
      "version" => manifest.version,
      # An older manifest Symphony upgraded in memory: the map rules wait for it to be written as the current version.
      "upgraded_from" => manifest.raw["upgraded_from"],
      "in_use" => in_use(manifest, Map.get(context, :manifest)),
      "derived" => derived(manifest)
    }
    |> put_next(manifest.raw["upgraded_from"])
  end

  defp put_next(answer, nil), do: answer

  defp put_next(answer, version) do
    Map.put(
      answer,
      "next",
      "The file is version #{version}, which cannot say who owns a file outside its products, so a change to one runs every QA playbook. " <>
        "Written as version #{answer["version"]}, each file has an owner: a part, or a `shared` entry (`reaches: []` for one that reaches no part, such as docs and ignore files). " <>
        "The format: {{tool:manifest_check}} with show: \"format\" and sections: [\"upgrade-from-v6\", \"architecture-map\", \"ownership\"]."
    )
  end

  defp rejected(errors) do
    %{
      "accepted" => false,
      "path" => @manifest_path,
      "errors" => errors,
      "next" => "Fix each error at its place, by its `rule` when it has one, and call {{tool:manifest_check}} again. More on the format: {{tool:manifest_check}} with show: \"format\"."
    }
  end

  # A problem is `<place>: <what is wrong>` (`SymphonyElixir.RepoManifest.Schema`), the place a JSON
  # pointer into the document, or `yaml` for text that does not parse.
  @doc "A problem of `SymphonyElixir.RepoManifest.parse/2` as the answer lists it: its place (`at`), what is wrong there (`problem`) and what the format says of it (`rule`), when it says something."
  @spec error_json(String.t()) :: %{String.t() => String.t()}
  def error_json(problem) do
    [what | at] = problem |> String.split(": ", parts: 2) |> Enum.reverse()
    place = List.first(at, "#")
    error = %{"at" => place, "problem" => what}
    if rule = Schema.rule(place, what), do: Map.put(error, "rule", rule), else: error
  end

  # The run's tools and steps use the manifest the run started with.
  defp in_use(%RepoManifest{raw: raw}, %RepoManifest{raw: raw}), do: %{"by_this_run" => true}

  defp in_use(_manifest, %RepoManifest{}) do
    %{
      "by_this_run" => false,
      "note" =>
        "This run's steps, {{tool:run_checks}} and {{tool:run_tests}} use the manifest the run started with, which differs from the workspace's. " <>
          "The workspace's takes effect for the runs that start after it is on the base branch, but for the test runners it adds, " <>
          "which {{tool:run_tests}} reads at once, and its services, which {{tool:start_service}} does."
    }
  end

  defp in_use(_manifest, _none) do
    %{"by_this_run" => false, "note" => "This session started with no manifest. The workspace's takes effect for the runs that start after it is on the base branch."}
  end

  defp derived(%RepoManifest{toolchains: toolchains, products: products, raw: raw} = manifest) do
    map = %{
      "parts" => Enum.map(manifest.parts, &part_json/1),
      "connections" => Enum.map(manifest.connections, &(&1 |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end) |> Map.reject(fn {_key, value} -> is_nil(value) end))),
      "scenarios" => Enum.map(manifest.scenarios, &scenario_json/1)
    }

    toolchain = List.first(toolchains)

    %{
      "toolchain" => toolchain && toolchain_json(toolchain, raw),
      "steps" => steps_json(manifest),
      "run_checks" => toolchain && run_checks_json(toolchain),
      "run_tests" => toolchain && run_tests_json(toolchain),
      "products" => Enum.map(products, &product_json/1),
      "services" => Map.get(raw, "services", []),
      "design_documents" => Map.get(raw, "design_documents", [])
    }
    |> Map.merge(map)
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp part_json(%Part{} = part) do
    %{
      "id" => part.id,
      "kind" => Atom.to_string(part.kind),
      "platforms" => Enum.map(part.platforms, &Atom.to_string/1),
      "paths" => part.paths
    }
  end

  defp scenario_json(%Scenario{} = scenario) do
    %{
      "id" => scenario.id,
      "covers" => scenario.covers,
      "run" => scenario.run,
      "dir" => scenario.dir,
      "tool" => scenario.tool,
      "workflow" => scenario.workflow,
      "needs" => Enum.map(scenario.needs, &Atom.to_string/1)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # The runtimes as the file writes them: one that names its platforms keeps them.
  defp toolchain_json(%Toolchain{} = toolchain, raw) do
    %{
      "host" => Atom.to_string(toolchain.host),
      "runtimes" => get_in(raw, ["toolchain", "runtimes"]) || toolchain.runtimes,
      "requires" => toolchain.requires,
      "secrets" => toolchain.secrets,
      "network" => toolchain.network,
      "ignore" => toolchain.ignore
    }
  end

  # The steps of an Implementation run the manifest gives commands, in the list's order.
  defp steps_json(manifest) do
    for step <- StepList.steps(:implementation, manifest), StepList.manifest_step?(step) do
      base = %{"step" => step.id, "title" => step.title}

      case StepList.empty_reason(step, manifest) do
        nil -> Map.put(base, "entries", step |> StepList.manifest_entries(manifest) |> Enum.map(&entry_json/1))
        reason -> Map.put(base, "empty", reason)
      end
    end
  end

  defp run_checks_json(toolchain) do
    entries = for box <- [:format, :lint, :types], entry <- Map.fetch!(toolchain, box), entry["cost"] == "fast", do: entry |> entry_json() |> Map.put("box", Atom.to_string(box))

    %{
      "runs" => "the entries below whose `files` (default every file) or `when` globs match a file the run changed, each with its `fix`, else its `check`",
      "entries" => entries
    }
  end

  defp run_tests_json(toolchain) do
    %{
      "runs" =>
        "the runners below on the files given that match their `test_files` globs and sit under their `dir`. Each runner's services start before it: the ones it names in `services` ([] for none), " <>
          "else every service whose `required_by` has the stage tests",
      "entries" => Enum.map(toolchain.tests, &entry_json/1)
    }
  end

  defp entry_json(entry), do: Map.take(entry, @entry_keys)

  defp product_json(%Product{} = product) do
    %{
      "name" => product.name,
      "kind" => Atom.to_string(product.kind),
      "platform" => product.platform && Atom.to_string(product.platform),
      "app" => product.app && app_json(product.app),
      "ui" => product.ui && %{"adapter" => product.ui.adapter, "version" => product.ui.version}
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp app_json(%Product.App{} = app) do
    app
    |> Map.take(@app_keys)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), plain(value)} end)
    |> Map.put("host", app.host && Atom.to_string(app.host))
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
  end

  # A value of the product's app with string keys, as the answer's other maps have.
  defp plain(%{} = value), do: Map.new(value, fn {key, inner} -> {to_string(key), plain(inner)} end)
  defp plain(values) when is_list(values), do: Enum.map(values, &plain/1)
  defp plain(value), do: value

  defp refusal(reason, message), do: {:error, {:manifest_check, %{"reason" => reason, "message" => message}}}
end
