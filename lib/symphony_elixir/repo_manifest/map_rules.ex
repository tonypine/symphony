defmodule SymphonyElixir.RepoManifest.MapRules do
  @moduledoc """
  The rules a v7 repo manifest's architecture map (`parts`, `connections`, `scenarios`, `shared`)
  must keep beyond its JSON schema, each refusal naming the place (`#/parts/3/catalogs`) and the
  part or scenario there.

  `check/1` holds for every load of a manifest written as v7:

    * ids are unique across parts and scenarios, and every reference resolves: `uses`, `runs_in`,
      `ships_with`, `catalogs`, `stand_in`, a connection's ends, a scenario's `covers` (a part, or
      a `from>to` that is a connection), `shared[].reaches`, `ci[].parts` and
      `services[].required_by[].parts`; a service a test runner names (`toolchain.tests[].services`) is one of `services`,
      and a test runner a check names (`ci[].test_runners`) is the `name` of one of `toolchain.tests`;
    * a part's `ui` keys and `build[].platform` are among its `platforms` (when it names any), and
      its UI adapter drives that platform;
    * a `ui` entry's `target.build` is one of the part's `app.builds` and leaves an `artifact`, and
      a part `macos-appium` drives names one: its session starts that app by its path, where a
      bundle id alone finds nothing on a Mac that never opened the app;
    * `uses`, `runs_in` and `ships_with` have no cycle, and every `ships_with` chain ends at a part
      with a `delivery`;
    * a client, service, worker or catalog has exactly one of `ships_with` and `delivery`, any
      other part at most one; `catalogs` only on a catalog (which names some), `stand_in` only on
      an external part, `service` only on a database, cache or queue, `catalog` only on a catalog
      or a client;
    * a catalog shares a platform with each part it shows (no platforms: all of them);
    * a client's or catalog's `app_id` is its own on each platform, unless its `ui.target.executable`
      names the program it runs inside the bundle it shares (a gallery launched through its app);
    * each `from>to` appears once, and has a `protocol`;
    * no two parts claim the same path.

  `check_tree/2` holds at a push and in `manifest_check`, against the files the repository tracks:
  every file has exactly one owner (`SymphonyElixir.RepoManifest.Ownership`); every CI workflow
  (`.github/workflows/*.yml`) is a `ci` entry's `workflow`, a scenario's or an `unmapped` path; in
  a workflow pull requests run whose `ci` entries name jobs, every job is one's `job` (or calls a
  workflow a `ci` entry names), so a check is never left out by being listed beside its workflow;
  every part's and `shared` entry's path, and every scenario's `test_files` and `workflow`, matches
  a file, and so does every glob of a place's `files` (`SymphonyElixir.RepoManifest.Places`); every
  `design_documents` path is a file; a repository
  with a `package.json` names a runtime that runs it (node, bun or deno), so no agent finds the program
  missing in the middle of a run. A gallery's `draw_args` hold `{list}` is checked there too, and not at a load: a branch
  that still has the form before it goes on, and its pass's Gallery step says what to do
  (`SymphonyElixir.Runner.QaStepDriver`).

  A manifest Symphony upgraded from an older version (`upgraded_from`) never said what these rules
  read, so neither applies to it.
  """

  alias SymphonyElixir.RepoManifest.{Ownership, Places}
  alias SymphonyElixir.RepoManifest.Product.Catalog

  @adapter_platforms %{"web-playwright" => "web", "macos-appium" => "macos", "android-appium" => "android"}
  @one_way_out ~w(client service worker catalog)
  @stock_kinds ~w(database cache queue)
  @workflows_dir ".github/workflows/"
  @unowned_shown 20
  @javascript_runtimes ~w(node bun deno)

  @doc "The map rules that need no file of the repository (see the moduledoc)."
  @spec check(map()) :: :ok | {:error, [String.t()]}
  def check(document) do
    parts = indexed(document["parts"])
    by_id = Map.new(parts, fn {part, _index} -> {part["id"], part} end)

    problems =
      unique_ids(parts, indexed(document["scenarios"])) ++
        Enum.flat_map(parts, &part_problems(&1, by_id)) ++
        cycles(parts, by_id) ++
        connection_problems(indexed(document["connections"]), by_id) ++
        scenario_problems(indexed(document["scenarios"]), by_id, connection_names(document)) ++
        reach_problems(document, by_id) ++
        test_service_problems(document) ++
        check_test_runner_problems(document) ++
        app_id_problems(parts) ++
        same_paths(parts)

    if problems == [], do: :ok, else: {:error, problems}
  end

  @doc """
  The map rules that read the files the repository tracks, `files` (paths from its root; see the
  moduledoc). `read_file` reads one of them (`{:ok, text}`), for the jobs of its CI workflows; a
  workflow it cannot read is checked by its file alone.
  """
  @spec check_tree(map(), [String.t()], (String.t() -> {:ok, String.t()} | {:error, term()})) ::
          :ok | {:error, [String.t()]}
  def check_tree(document, files, read_file \\ fn _file -> {:error, :not_read} end) do
    case document |> tree_findings(files, read_file) |> render() do
      [] -> :ok
      problems -> {:error, problems}
    end
  end

  @typedoc """
  One problem `check_tree/3` finds, keyed by what it is about, so two trees' findings compare: a
  file no entry owns (`{:unowned, file}`), a file claims tie over (`{:tie, owners, file}`), or any
  other problem (`{:problem, message}`).
  """
  @type finding :: {:unowned, String.t()} | {:tie, [String.t()], String.t()} | {:problem, String.t()}

  @doc "The problems `check_tree/3` finds, one per file for ownership, unrendered."
  @spec tree_findings(map(), [String.t()], (String.t() -> {:ok, String.t()} | {:error, term()})) :: [finding()]
  def tree_findings(document, files, read_file) do
    workflows = workflow_problems(document, files) ++ job_problems(document, files, read_file)
    of_apps = draw_problems(document) ++ appearance_problems(document) ++ Places.tree_problems(document, files)
    of_paths = stale_claims(document, files) ++ missing_design_documents(document, files)
    others = workflows ++ of_paths ++ runtime_problems(document, files) ++ of_apps
    ownership_findings(claims(document), files, document) ++ Enum.map(others, &{:problem, &1})
  end

  # Named by the part's id alone, so a branch and the tree it forked from say the same finding.
  defp draw_problems(document) do
    for {%{"catalog" => %{"draw_args" => draw_args}} = part, _index} <- indexed(document["parts"]),
        Catalog.draws_one_entry_a_run?(draw_args) do
      "#/parts: the gallery #{part["id"]}'s catalog.draw_args hold no {list}: Symphony draws its entries in one run, from the JSON file {list} names. " <>
        "Give the gallery an argument that takes that file and name it there, as [\"--shot-list\", \"{list}\"]"
    end
  end

  # QA switches light and dark under a running app: the platform's, when the setting's values set nothing,
  # or the one the app keeps in its page's storage, when they say what it holds. A value that sets anything
  # else would pin the app to one.
  defp appearance_problems(document) do
    for {part, _index} <- indexed(document["parts"]),
        {platform, %{"launch_settings" => %{"appearance" => setting}}} <- (is_map(part["ui"]) && part["ui"]) || %{},
        not follows_system?(setting),
        not keeps_in_storage?(setting) do
      "#/parts: #{part["id"]}'s ui.#{platform}.launch_settings.appearance must be `values: {light: {}, dark: {}}`: it says the app follows the system's light and dark, which QA switches while the app runs. " <>
        "A web app that keeps its own light or dark in its page's storage says what each stores instead, as `values: {light: {}, dark: {local_storage: {theme: dark}}}`. " <>
        "Nothing it sets reaches the app any more: remove what it sets (an env, args or a route) and the app's own reading of it, so nothing pins the app to one"
    end
  end

  defp follows_system?(%{"values" => %{"light" => light, "dark" => dark} = values}), do: map_size(values) == 2 and light == %{} and dark == %{}
  defp follows_system?(_setting), do: false

  # Each value sets the page's storage alone, and the two differ: the same in both would switch nothing.
  defp keeps_in_storage?(%{"values" => %{"light" => light, "dark" => dark} = values}) do
    stored = for effect <- [light, dark], do: Map.get(effect, "local_storage", %{})
    map_size(values) == 2 and Enum.all?([light, dark], &(Map.keys(&1) -- ["local_storage"] == [])) and Enum.uniq(stored) == stored
  end

  defp keeps_in_storage?(_setting), do: false

  # A package the map leaves out (`unmapped`) is run by nothing here.
  defp runtime_problems(document, files) do
    runtimes = for %{} = toolchain <- List.wrap(document["toolchain"]), name <- Map.keys(toolchain["runtimes"] || %{}), do: name
    unmapped = for {entry, _index} <- indexed(document["unmapped"]), path <- entry["paths"] || [], do: path
    package = Enum.find(files, &(Path.basename(&1) == "package.json" and not Enum.any?(unmapped, fn path -> Ownership.matches?(path, &1) end)))

    if document["toolchain"] == nil or package == nil or Enum.any?(@javascript_runtimes, &(&1 in runtimes)),
      do: [],
      else: ["#/toolchain/runtimes: the repository has #{package} and names no Node runtime; add `node` with the version it runs on (or `bun` or `deno`)"]
  end

  @doc "The problems `findings` say, as `check_tree/3` words them: a file list per kind of ownership problem."
  @spec render([finding()]) :: [String.t()]
  def render(findings) do
    unowned = for {:unowned, file} <- findings, do: file
    ties = for {:tie, names, file} <- findings, do: {names, file}

    unowned_problem(unowned) ++
      (ties
       |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
       |> Enum.sort()
       |> Enum.map(fn {names, tied} -> "#/parts: #{Enum.join(names, " and ")} claim #{hd(tied)}#{more(tied)} as long as each other; make one claim longer" end)) ++
      for({:problem, message} <- findings, do: message)
  end

  @doc "The paths each owner of the map's `document` claims (`SymphonyElixir.RepoManifest.Ownership`)."
  @spec claims(map()) :: [Ownership.claim()]
  def claims(document) do
    claims_of(document["parts"], "paths", fn part, _index -> {:part, part["id"]} end) ++
      claims_of(document["shared"], "paths", fn _entry, index -> {:shared, index} end) ++
      claims_of(document["scenarios"], "test_files", fn scenario, _index -> {:scenario, scenario["id"]} end) ++
      claims_of(document["unmapped"], "paths", fn _entry, index -> {:unmapped, index} end)
  end

  defp claims_of(entries, field, owner), do: for({entry, index} <- indexed(entries), path <- entry[field] || [], do: {owner.(entry, index), path})

  defp indexed(list) when is_list(list), do: list |> Enum.with_index() |> Enum.filter(&is_map(elem(&1, 0)))
  defp indexed(_none), do: []

  defp unique_ids(parts, scenarios) do
    places = Enum.map(parts, fn {part, index} -> {part["id"], "#/parts/#{index}/id"} end) ++ Enum.map(scenarios, fn {scenario, index} -> {scenario["id"], "#/scenarios/#{index}/id"} end)

    places
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {_id, at} -> length(at) > 1 end)
    |> Enum.sort()
    |> Enum.map(fn {id, [_first | again]} -> "#{hd(again)}: #{id} is already the id of #{length(again)} other part or scenario; ids are unique across parts and scenarios" end)
  end

  defp part_problems({part, index}, by_id) do
    at = "#/parts/#{index}"
    id = part["id"]

    references(part, at, by_id) ++
      platform_fit(part, at) ++
      field_fit(part, at) ++
      delivery_fit(part, at) ++
      catalog_fit(part, at, by_id) ++
      ([] |> with_problem(part["kind"] == "catalog" and Map.get(part, "catalogs", []) == [], "#{at}/catalogs: #{id} is a catalog and shows nothing; name the libraries or clients it shows"))
  end

  defp references(part, at, by_id) do
    singles = for field <- ~w(ships_with stand_in), is_binary(part[field]), do: {field, part[field]}
    lists = for field <- ~w(uses runs_in catalogs), ref <- part[field] || [], do: {field, ref}

    for {field, ref} <- singles ++ lists, not Map.has_key?(by_id, ref) do
      "#{at}/#{field}: #{part["id"]} names #{ref}, which is no part's id"
    end
  end

  defp platform_fit(%{"platforms" => [_ | _] = platforms} = part, at) do
    ui_keys = for key <- Map.keys(part["ui"] || %{}), key not in platforms, do: "#{at}/ui/#{key}: #{part["id"]} runs on #{Enum.join(platforms, ", ")}, not #{key}"

    builds =
      for {%{"platform" => platform}, build_index} <- Enum.with_index(part["build"] || []), platform not in platforms do
        "#{at}/build/#{build_index}/platform: #{part["id"]} runs on #{Enum.join(platforms, ", ")}, not #{platform}"
      end

    ui_keys ++ builds ++ adapter_fit(part, at) ++ session_build_fit(part, at)
  end

  defp platform_fit(part, at), do: adapter_fit(part, at) ++ session_build_fit(part, at)

  defp adapter_fit(part, at) do
    for {platform, %{"adapter" => adapter}} <- Enum.sort(part["ui"] || %{}), Map.get(@adapter_platforms, adapter) not in [nil, platform] do
      "#{at}/ui/#{platform}/adapter: #{adapter} drives #{@adapter_platforms[adapter]}, not #{platform}"
    end
  end

  defp session_build_fit(part, at) do
    builds = get_in(part, ["app", "builds"]) || []

    for {platform, ui} <- Enum.sort(part["ui"] || %{}), platform in Map.get(part, "platforms", [platform]), problem = session_build_problem(platform, ui, builds) do
      "#{at}/ui/#{platform}/target/build: #{part["id"]} #{problem}"
    end
  end

  defp session_build_problem(platform, ui, builds) do
    name = get_in(ui, ["target", "build"])

    case Enum.find(builds, &(&1["name"] == name)) do
      %{"artifact" => _path} -> nil
      %{} -> "starts #{inspect(name)}, a build that names no artifact: the session has no app to start"
      nil when is_binary(name) -> "starts #{inspect(name)}, which is none of its app.builds"
      nil -> if platform == "macos" and Map.get(ui, "adapter", "macos-appium") == "macos-appium", do: "names no build for macos-appium to start; name one of its app.builds"
    end
  end

  defp field_fit(part, at) do
    kind = part["kind"]
    id = part["id"]

    []
    |> with_problem(Map.has_key?(part, "catalogs") and kind != "catalog", "#{at}/catalogs: only a catalog shows other parts, and #{id} is a #{kind}")
    |> with_problem(Map.has_key?(part, "stand_in") and kind != "external", "#{at}/stand_in: only an external part has a stand-in, and #{id} is a #{kind}")
    |> with_problem(Map.has_key?(part, "service") and kind not in @stock_kinds, "#{at}/service: only a database, cache or queue runs a stock image, and #{id} is a #{kind}")
    |> with_problem(Map.has_key?(part, "catalog") and kind not in ["catalog", "client"], "#{at}/catalog: only a catalog, or a client that draws its own, opens a catalog entry, and #{id} is a #{kind}")
  end

  defp delivery_fit(part, at) do
    both? = Map.has_key?(part, "ships_with") and Map.has_key?(part, "delivery")
    neither? = not Map.has_key?(part, "ships_with") and not Map.has_key?(part, "delivery")

    []
    |> with_problem(both?, "#{at}: #{part["id"]} has both ships_with and delivery; a part ships inside another or is delivered itself")
    |> with_problem(
      neither? and part["kind"] in @one_way_out,
      "#{at}: #{part["id"]} is a #{part["kind"]} with neither ships_with nor delivery; say what it ships inside, or how it is delivered (release, deploy, store, publish, none)"
    )
  end

  defp catalog_fit(%{"kind" => "catalog"} = part, at, by_id) do
    for shown <- part["catalogs"] || [], %{} = other <- [by_id[shown]], not platforms_meet?(part["platforms"], other["platforms"]) do
      "#{at}/catalogs: #{part["id"]} runs on #{Enum.join(part["platforms"], ", ")} and #{shown} on #{Enum.join(other["platforms"], ", ")}: a catalog shares a platform with each part it shows"
    end
  end

  defp catalog_fit(_part, _at, _by_id), do: []

  defp platforms_meet?(ours, theirs) when is_list(ours) and is_list(theirs), do: Enum.any?(ours, &(&1 in theirs))
  defp platforms_meet?(_ours, _theirs), do: true

  defp cycles(parts, by_id) do
    in_cycles =
      for field <- ~w(uses runs_in ships_with),
          {part, index} <- parts,
          cycle <- [cycle(part["id"], field, by_id)],
          cycle != nil,
          do: {field, part, index, cycle}

    loops =
      in_cycles
      |> Enum.uniq_by(fn {field, _part, _index, cycle} -> {field, Enum.sort(cycle)} end)
      |> Enum.map(fn {field, part, index, cycle} -> "#/parts/#{index}/#{field}: #{Enum.join(cycle ++ [part["id"]], " > ")} comes back round" end)

    loops ++ undelivered(parts, by_id, MapSet.new(for {_field, part, _index, _cycle} <- in_cycles, do: part["id"]))
  end

  # The path from `id` back to itself through `field`, nil when there is none.
  defp cycle(id, field, by_id), do: walk(id, field, by_id, [id], id)

  defp walk(id, field, by_id, path, start) do
    Enum.find_value(List.wrap(get_in(by_id, [id, field])), fn next ->
      cond do
        next == start -> path
        next in path or not Map.has_key?(by_id, next) -> nil
        true -> walk(next, field, by_id, path ++ [next], start)
      end
    end)
  end

  defp undelivered(parts, by_id, cycling) do
    for {%{"ships_with" => next} = part, index} <- parts, not MapSet.member?(cycling, part["id"]), Map.has_key?(by_id, next), not delivered?(next, by_id, MapSet.new([part["id"]])) do
      "#/parts/#{index}/ships_with: #{part["id"]} ships with #{next}, and nothing up that chain has a delivery"
    end
  end

  defp delivered?(id, by_id, seen) do
    part = by_id[id]

    cond do
      part == nil or MapSet.member?(seen, id) -> false
      Map.has_key?(part, "delivery") -> true
      is_binary(part["ships_with"]) -> delivered?(part["ships_with"], by_id, MapSet.put(seen, id))
      true -> false
    end
  end

  defp connection_problems(connections, by_id) do
    ends =
      for {connection, index} <- connections, field <- ~w(from to), not Map.has_key?(by_id, connection[field]) do
        "#/connections/#{index}/#{field}: #{connection[field]} is no part's id"
      end

    repeated =
      connections
      |> Enum.group_by(fn {connection, _index} -> connection_name(connection) end, &elem(&1, 1))
      |> Enum.filter(fn {_name, indexes} -> length(indexes) > 1 end)
      |> Enum.sort()
      |> Enum.map(fn {name, [_first, second | _rest]} -> "#/connections/#{second}: #{name} is listed again; each from>to appears once, its protocol the dominant contract" end)

    protocols = for {connection, index} <- connections, not Map.has_key?(connection, "protocol"), do: "#/connections/#{index}/protocol: #{connection_name(connection)} names no protocol"
    ends ++ repeated ++ protocols
  end

  defp connection_name(connection), do: "#{connection["from"]}>#{connection["to"]}"
  defp connection_names(document), do: MapSet.new(indexed(document["connections"]), fn {connection, _index} -> connection_name(connection) end)

  defp scenario_problems(scenarios, by_id, connections) do
    for {scenario, index} <- scenarios, covered <- scenario["covers"] || [], not covered?(covered, by_id, connections) do
      what = if String.contains?(covered, ">"), do: "no connection", else: "no part's id"
      "#/scenarios/#{index}/covers: #{scenario["id"]} covers #{covered}, which is #{what}"
    end
  end

  defp covered?(covered, by_id, connections), do: if(String.contains?(covered, ">"), do: MapSet.member?(connections, covered), else: Map.has_key?(by_id, covered))

  defp reach_problems(document, by_id) do
    shared = for {entry, index} <- indexed(document["shared"]), ref <- entry["reaches"] || [], do: {"#/shared/#{index}/reaches", ref}
    ci = for {check, index} <- indexed(document["ci"]), ref <- check["parts"] || [], do: {"#/ci/#{index}/parts", ref}

    services =
      for {service, index} <- indexed(document["services"]),
          {need, need_index} <- indexed(service["required_by"]),
          ref <- need["parts"] || [] do
        {"#/services/#{index}/required_by/#{need_index}/parts", ref}
      end

    for {at, ref} <- shared ++ ci ++ services, not Map.has_key?(by_id, ref), do: "#{at}: #{ref} is no part's id"
  end

  defp test_service_problems(document) do
    declared = for {service, _index} <- indexed(document["services"]), do: service["name"]
    listed = if declared == [], do: "none is declared", else: "the ones declared: #{Enum.join(declared, ", ")}"

    for {runner, index} <- indexed(get_in(document, ["toolchain", "tests"])), name <- runner["services"] || [], name not in declared do
      "#/toolchain/tests/#{index}/services: the test runner #{runner["name"] || runner["tool"]} needs #{name}, which `services` does not declare (#{listed}); declare it there or take it out"
    end
  end

  defp check_test_runner_problems(document) do
    declared = for {%{"name" => name}, _index} <- indexed(get_in(document, ["toolchain", "tests"])), do: name
    listed = if declared == [], do: "none is declared with a name", else: "the ones declared: #{Enum.join(declared, ", ")}"

    for {check, index} <- indexed(document["ci"]), name <- check["test_runners"] || [], name not in declared do
      "#/ci/#{index}/test_runners: the check #{check["name"]} names #{name}, which is no test runner's name in toolchain.tests (#{listed}); name one of them or take it out"
    end
  end

  defp app_id_problems(parts) do
    for(
      {%{"kind" => kind} = part, index} <- parts,
      kind in ["client", "catalog"],
      {platform, %{"app_id" => app_id} = ui} <- Enum.sort(part["ui"] || %{}),
      do: {{platform, app_id, get_in(ui, ["target", "executable"])}, {part["id"], index, platform}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {_key, owners} -> length(owners) > 1 end)
    |> Enum.sort()
    |> Enum.map(fn {{platform, app_id, _executable}, [{first, _first_index, _platform} | [{id, index, _} | _rest]]} ->
      "#/parts/#{index}/ui/#{platform}/app_id: #{id} and #{first} are both #{app_id} on #{platform}; each part's app is its own " <>
        "(one launched through the other's bundle names the program it runs, target.executable)"
    end)
  end

  defp same_paths(parts) do
    for({part, index} <- parts, path <- part["paths"] || [], do: {String.trim_trailing(path, "/"), {part["id"], index}})
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {path, owners} -> {path, Enum.uniq_by(owners, &elem(&1, 0))} end)
    |> Enum.filter(fn {_path, owners} -> length(owners) > 1 end)
    |> Enum.sort()
    |> Enum.map(fn {path, [{first, _} | [{id, index} | _rest]]} -> "#/parts/#{index}/paths: #{id} and #{first} both claim #{path}; a path has one owner" end)
  end

  defp ownership_findings(claims, files, document) do
    owned = Enum.map(files, &{&1, Ownership.find_owners(claims, &1)})

    # A test file several scenarios share (the step that picks which run, say) reaches each of
    # them (`SymphonyElixir.RepoManifest.Reach`): only a tie with a part or entry is one owner too many.
    for({file, []} <- owned, do: {:unowned, file}) ++
      for {file, [_, _ | _] = owners} <- owned, not Enum.all?(owners, &match?({:scenario, _id}, &1)), do: {:tie, Enum.map(owners, &owner_name(&1, document)), file}
  end

  defp unowned_problem([]), do: []

  defp unowned_problem(files) do
    {shown, rest} = Enum.split(files, @unowned_shown)
    hidden = if rest == [], do: "", else: " and #{length(rest)} more"

    [
      "#/parts: no part, shared entry, scenario or unmapped entry owns #{Enum.join(shown, ", ")}#{hidden}; give each an owner: " <>
        "add it to the `paths` of the part it belongs to, or, when it is part of no product (docs, ignore files, agent instructions, this manifest), " <>
        "to a `shared` entry that names the parts a change to it reaches, with `reaches: []` for none"
    ]
  end

  defp more([_file]), do: ""
  defp more([_file | rest]), do: " (and #{length(rest)} more files)"

  defp owner_name({:part, id}, _document), do: id
  defp owner_name({:scenario, id}, _document), do: "scenario #{id}"
  defp owner_name({:shared, index}, _document), do: "shared[#{index}]"
  defp owner_name({:unmapped, index}, document), do: "unmapped[#{index}] (#{get_in(document, ["unmapped", Access.at(index), "what"])})"

  defp workflow_problems(document, files) do
    listed =
      MapSet.new(
        for({check, _index} <- indexed(document["ci"]), is_binary(check["workflow"]), do: check["workflow"]) ++
          for({scenario, _index} <- indexed(document["scenarios"]), is_binary(scenario["workflow"]), do: scenario["workflow"])
      )

    unmapped = for {entry, _index} <- indexed(document["unmapped"]), path <- entry["paths"] || [], do: path

    for file <- files,
        String.starts_with?(file, @workflows_dir),
        Path.extname(file) in [".yml", ".yaml"],
        not MapSet.member?(listed, file),
        not Enum.any?(unmapped, &Ownership.matches?(&1, file)) do
      "#/ci: the workflow #{file} is no ci entry's workflow, no scenario's and not unmapped; list the checks it runs"
    end
  end

  # A workflow a pull request runs whose `ci` entries name its jobs has each job named, or calling
  # a workflow a `ci` entry or a scenario names (a reusable workflow's jobs are that workflow's).
  defp job_problems(document, files, read_file) do
    entries = for {check, _index} <- indexed(document["ci"]), is_binary(check["workflow"]), do: check
    scenario_workflows = for {scenario, _index} <- indexed(document["scenarios"]), is_binary(scenario["workflow"]), do: scenario["workflow"]
    workflows = MapSet.new(Enum.map(entries, & &1["workflow"]) ++ scenario_workflows)
    jobs_named = Enum.group_by(entries, & &1["workflow"], & &1["job"])

    for file <- files,
        jobs = Map.get(jobs_named, file, []),
        jobs != [] and Enum.all?(jobs, &is_binary/1),
        {:ok, workflow} <- [read_workflow(read_file, file)],
        pull_request?(workflow["on"] || workflow[true]),
        {job, definition} <- Enum.sort(workflow["jobs"] || %{}),
        job not in jobs,
        not called_workflow_listed?(definition, workflows) do
      "#/ci: the job #{job} of #{file} runs on pull requests and is no ci entry's job; list the check it runs"
    end
  end

  defp read_workflow(read_file, file) do
    with {:ok, text} <- read_file.(file),
         {:ok, %{} = workflow} <- YamlElixir.read_from_string(text) do
      {:ok, workflow}
    else
      _unreadable -> :error
    end
  end

  defp pull_request?(triggers) when is_binary(triggers), do: triggers in ["pull_request", "pull_request_target"]
  defp pull_request?(triggers) when is_list(triggers), do: Enum.any?(triggers, &pull_request?/1)
  defp pull_request?(%{} = triggers), do: triggers |> Map.keys() |> pull_request?()
  defp pull_request?(_none), do: false

  defp called_workflow_listed?(%{"uses" => "./" <> called}, workflows), do: MapSet.member?(workflows, called)
  defp called_workflow_listed?(_definition, _workflows), do: false

  defp stale_claims(document, files) do
    parts = for {part, index} <- indexed(document["parts"]), path <- part["paths"] || [], do: {"#/parts/#{index}/paths", part["id"], path}
    shared = for {entry, index} <- indexed(document["shared"]), path <- entry["paths"] || [], do: {"#/shared/#{index}/paths", "shared[#{index}]", path}
    tests = for {scenario, index} <- indexed(document["scenarios"]), path <- scenario["test_files"] || [], do: {"#/scenarios/#{index}/test_files", scenario["id"], path}

    workflows =
      for {scenario, index} <- indexed(document["scenarios"]), is_binary(scenario["workflow"]), scenario["workflow"] not in files do
        "#/scenarios/#{index}/workflow: #{scenario["id"]} runs in #{scenario["workflow"]}, which the repository does not have"
      end

    for({at, owner, path} <- parts ++ shared ++ tests, not Enum.any?(files, &Ownership.matches?(path, &1)), do: "#{at}: #{owner} claims #{path}, which matches no file of the repository") ++
      workflows
  end

  defp missing_design_documents(document, files) do
    for {%{"path" => path}, index} <- indexed(document["design_documents"]), path not in files do
      "#/design_documents/#{index}/path: the design document #{path} is no file of the repository"
    end
  end

  defp with_problem(problems, true, problem), do: problems ++ [problem]
  defp with_problem(problems, false, _problem), do: problems
end
