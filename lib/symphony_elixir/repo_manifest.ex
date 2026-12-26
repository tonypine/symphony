defmodule SymphonyElixir.RepoManifest do
  @moduledoc """
  A repository's `.symphony/manifest.yml` (format v7): its architecture map, and what Symphony runs
  a change to the repository with.

  `read/2` takes the file from a git commit, `parse/2` takes YAML text and `from_document/1` a
  decoded document. Each validates against `priv/manifest.schema.json` and the map's rules
  (`SymphonyElixir.RepoManifest.MapRules`), and returns the manifest or the list of problems.
  `parse/2` given the files the repository tracks (`tree:`) also checks the map against them: every
  file has one owner, every CI workflow is listed. An older manifest is still read: a v5 one is
  validated against the v5 schema and made a v6 one (`SymphonyElixir.RepoManifest.Upgrade`, with
  `read/2` reading the commit's `macos/Tests/window-tests.json` for it); a v6 one is validated
  against the v6 schema and made a v7 one, which carries `upgraded_from` and is spared the map's
  rules (it never said what they read). The manifest's `raw` is always the v7 document. The
  manifest carries commands only; the step list is Symphony's.

  The map: `parts` (`SymphonyElixir.RepoManifest.Part`), the `connections` between them,
  `scenarios` (`SymphonyElixir.RepoManifest.Scenario`, the end-to-end tests) and `shared` (paths no
  part owns, and the parts a change to them reaches). `products` is what the QA tools and app
  environments take of the parts (`SymphonyElixir.RepoManifest.Product.from_part/3`).

  `deploy` is what Symphony runs the repository on a host with (`SymphonyElixir.RepoManifest.Deploy`),
  nil when the manifest has no such block.

  `design_documents` are the documents that say how the repository's interface must look, which QA
  judges it by after the designs attached to a ticket; none when the manifest lists none.

  The schema holds one `toolchain` object per repository; `toolchains` is a list so
  callers need not change when a repository gains more than one. A toolchain's `host`
  is its default host class; a single check can narrow it with `hosts`. A runtime, or an `install` or
  `prepare` command, that exists only on some platforms names them in `platforms`; a run is given
  the manifest without those of the other platforms (`for_platform/2`). A test runner and a `wider`
  entry take `before` steps, run each time before their `run`.
  """

  alias SymphonyElixir.{Config, GitConfigCommands, RunKind}
  alias SymphonyElixir.RemoteRuns.RepoClone
  alias SymphonyElixir.RepoManifest.{Deploy, MapRules, Ownership, Part, Places, Product, Reach, Scenario}
  alias SymphonyElixir.RepoManifest.{Schema, Upgrade, WindowSizes}

  @manifest_path ".symphony/manifest.yml"
  @coding_kinds RunKind.coding_kinds()

  # Where an Android emulator runs, best first: KVM in a Linux host VM on the Windows machine's
  # Hyper-V, then KVM in OrbStack's Linux VM on a Mac, then the Mac's own Hypervisor.framework.
  @android_emulator_order [
    {:linux, %{"android-emulator" => "kvm", "vm_platform" => "hyperv"}},
    {:linux, %{"android-emulator" => "kvm", "vm_platform" => "orbstack"}},
    {:macos, %{"android-emulator" => "hvf"}}
  ]

  defmodule Toolchain do
    @moduledoc "The `toolchain` of a repo manifest: how a workspace is set up and how a change is checked."

    @enforce_keys [:host]
    defstruct host: :linux,
              requires: [],
              runtimes: %{},
              install: [],
              prepare: [],
              secrets: [],
              network: [],
              env: %{},
              ignore: [],
              format: [],
              lint: [],
              types: [],
              generated: [],
              tests: [],
              wider: [],
              raw: %{}

    @type t :: %__MODULE__{
            host: :linux | :macos,
            requires: [String.t()],
            runtimes: %{optional(String.t()) => String.t()},
            install: [map],
            prepare: [map],
            secrets: [String.t()],
            network: [String.t()],
            env: %{optional(String.t()) => String.t()},
            ignore: [String.t()],
            format: [map],
            lint: [map],
            types: [map],
            generated: [map],
            tests: [map],
            wider: [map],
            raw: map
          }
  end

  @typedoc "A connection of the map: which part calls which, over what (nil in an upgraded manifest)."
  @type connection :: %{from: String.t(), to: String.t(), protocol: String.t() | nil}

  @typedoc "A `shared` entry of the map: paths no part owns, and the parts a change to them reaches."
  @type shared :: %{paths: [String.t()], reaches: [String.t()]}

  @typedoc "A document that says how the repository's interface must look: its path from the root, and what it covers in one line."
  @type design_document :: %{path: String.t(), covers: String.t()}

  @enforce_keys [:version]
  defstruct version: 7,
            toolchains: [],
            parts: [],
            connections: [],
            scenarios: [],
            shared: [],
            products: [],
            deploy: nil,
            design_documents: [],
            raw: %{}

  @type t :: %__MODULE__{
          version: 7,
          toolchains: [Toolchain.t()],
          parts: [Part.t()],
          connections: [connection()],
          scenarios: [Scenario.t()],
          shared: [shared()],
          products: [Product.t()],
          deploy: Deploy.t() | nil,
          design_documents: [design_document()],
          raw: map
        }

  @toolchain_keys ~w(requires runtimes install prepare secrets network env ignore format lint types generated tests wider)
  # The fields' atoms, made here: `String.to_existing_atom/1` at parse time fails when nothing has
  # loaded `Toolchain` yet, as in a test run that reads a manifest first.
  @toolchain_fields Map.new(@toolchain_keys, &{&1, String.to_atom(&1)})

  @doc "Where a repository keeps its manifest."
  @spec manifest_path() :: String.t()
  def manifest_path, do: @manifest_path

  @doc """
  The manifest of `commit` (a commit, or a tree git wrote) in the clone at `clone_path`. A v5 one is
  upgraded with the end-to-end tests the same commit declares (`macos/Tests/window-tests.json`), read
  only for a v5 manifest.
  """
  @spec read(Path.t(), String.t()) ::
          {:ok, t} | {:error, :no_manifest | {:invalid, [String.t()]} | {:git, String.t()}}
  def read(clone_path, commit) do
    with {:ok, _sha} <- git(clone_path, ["rev-parse", "--verify", "--quiet", "#{commit}^{tree}"]),
         :ok <- presence(clone_path, commit, @manifest_path),
         {:ok, yaml} <- git(clone_path, ["show", "#{commit}:#{@manifest_path}"]),
         {:ok, document} <- decode(yaml) do
      load(document, fn -> read_v5_e2e_tests(clone_path, commit) end)
    end
  end

  # What a manifest says of the software itself: the branch's to say. The rest is what the branch is
  # held to (its checks, its secrets, how it deploys).
  @software_sections ~w(parts connections shared services design_documents)

  @doc """
  The manifest a run on a branch goes by: what the software is made of and how it starts (`parts` with
  their `app`, `ui` and `catalog`, `connections`, `shared`, `services` and `design_documents`) as `branch`, the manifest
  of the tree the run works on, says it, and everything the branch is held to (the toolchain and its
  checks, the scenarios, `ci`, `deploy`) as `rules`, its base's, says it. So an app the branch adds or
  changes is the one that starts, and no branch turns its own checks off. Two things of the
  branch's are taken only as far as the base goes: an app's `secrets`, those the base's manifest
  lists somewhere, and a service whose image is on a registry other than Docker Hub, one the base
  declares. A scenario of the base's covers the parts the branch says it does when a part it covered
  is gone from the branch, and goes with the last of them. A test runner of the base's that names its
  `services` needs those and the ones the branch's own entry of it adds (what a test needs to run weakens
  no check), and none the branch no longer declares.
  """
  @spec with_software_of(t, t) :: {:ok, t} | {:error, {:invalid, [String.t()]}}
  def with_software_of(%__MODULE__{raw: rules}, %__MODULE__{raw: branch}) do
    part_ids = MapSet.new(branch["parts"] || [], & &1["id"])

    rules
    |> Map.drop(@software_sections)
    |> Map.merge(Map.take(branch, @software_sections ++ ["upgraded_from"]))
    |> update_list("parts", &allowed_secrets(&1, secret_names(rules)))
    |> update_list("services", &Enum.filter(&1, fn service -> allowed_service?(service, rules) end))
    |> add_test_services(branch)
    |> drop_undeclared_test_services()
    |> update_list("scenarios", &covering_parts(&1, branch["scenarios"] || [], part_ids))
    |> update_list("ci", &ci_of_parts(&1, part_ids))
    |> from_document()
  end

  defp add_test_services(%{"toolchain" => %{} = toolchain} = document, branch) do
    runners = update_list(toolchain, "tests", fn runners -> Enum.map(runners, &update_list(&1, "services", fn names -> Enum.uniq(names ++ test_services(branch, &1)) end)) end)
    %{document | "toolchain" => runners}
  end

  defp add_test_services(document, _branch), do: document

  @doc """
  The services the test runner `runner` (an entry of `toolchain.tests`) names in `document`, a manifest's
  own (`raw`): those of its entry of the same name, or of the same tool when it has none; none when no entry
  there names any.
  """
  @spec test_services(map, map) :: [String.t()]
  def test_services(document, runner) do
    (get_in(document, ["toolchain", "tests"]) || [])
    |> Enum.filter(&(runner_name(&1) == runner_name(runner)))
    |> Enum.flat_map(&(&1["services"] || []))
    |> Enum.uniq()
  end

  defp runner_name(runner), do: runner["name"] || runner["tool"]

  defp drop_undeclared_test_services(%{"toolchain" => %{} = toolchain} = document) do
    declared = Enum.map(document["services"] || [], & &1["name"])
    runners = update_list(toolchain, "tests", fn runners -> Enum.map(runners, &keep_services(&1, declared)) end)
    %{document | "toolchain" => runners}
  end

  defp drop_undeclared_test_services(document), do: document

  defp keep_services(runner, declared), do: update_list(runner, "services", &Enum.filter(&1, fn name -> name in declared end))

  defp update_list(document, key, update), do: if(is_list(document[key]), do: Map.update!(document, key, update), else: document)

  defp allowed_secrets(parts, allowed) do
    Enum.map(parts, fn
      %{"app" => %{"secrets" => names} = app} = part -> %{part | "app" => %{app | "secrets" => Enum.filter(names, &(&1 in allowed))}}
      part -> part
    end)
  end

  defp allowed_service?(%{"name" => name}, rules),
    do: not other_registry?(name) or Enum.any?(rules["services"] || [], &(&1["name"] == name))

  # An image's first segment names its registry when it looks like a host: ghcr.io/acme/queue.
  defp other_registry?(image) do
    case String.split(image, "/", parts: 2) do
      [registry, _path] -> registry == "localhost" or String.contains?(registry, [".", ":"])
      [_docker_hub] -> false
    end
  end

  defp covering_parts(scenarios, branch_scenarios, part_ids) do
    for scenario <- scenarios, covers = covers(scenario, branch_scenarios, part_ids), covers != [] do
      %{scenario | "covers" => covers}
    end
  end

  defp covers(%{"id" => id, "covers" => covers}, branch_scenarios, part_ids) do
    held = Enum.filter(covers, fn covered -> covered |> String.split(">") |> Enum.all?(&MapSet.member?(part_ids, &1)) end)
    said = Enum.find_value(branch_scenarios, [], &(&1["id"] == id && &1["covers"]))
    if held != covers and said != [], do: said, else: held
  end

  defp ci_of_parts(entries, part_ids) do
    Enum.map(entries, fn
      %{"parts" => parts} = entry -> %{entry | "parts" => Enum.filter(parts, &MapSet.member?(part_ids, &1))}
      entry -> entry
    end)
  end

  @doc """
  The manifest of `repo_key` as its base branch holds it, in Symphony's clone of the repository
  (`SymphonyElixir.RemoteRuns.RepoClone`, read only: no clone is made): the map a plan's parts are
  checked against and its slice is cut from. A base branch the clone does not hold yet is fetched
  (`RepoClone.fetch_base/2`) and read again. Nil when the repository has no clone or no manifest;
  `:unreadable` when the manifest there is one Symphony refuses, or the base cannot be read even
  after the fetch. A refused manifest holds every run of the repository at the dispatch gate
  ("Invalid manifest", `SymphonyElixir.Dispatch.HostHold`), where a person sees it; a plan is not
  held on it (`SymphonyElixir.TicketPlan`).
  """
  @spec read_at_base(String.t() | nil) :: t | nil | :unreadable
  def read_at_base(repo_key) when is_binary(repo_key) do
    case RepoClone.path(repo_key) do
      {:ok, clone} -> read_base(clone, Config.base_branch(repo_key), :fetch)
      {:error, _no_clone} -> nil
    end
  end

  def read_at_base(_repo_key), do: nil

  @doc "The folders in `directory` of `repo_key`'s base branch, by name; nil when they cannot be read."
  @spec folders_at_base(String.t() | nil, String.t()) :: [String.t()] | nil
  def folders_at_base(repo_key, directory) when is_binary(repo_key) do
    with {:ok, clone} <- RepoClone.path(repo_key),
         {:ok, listed} <- git(clone, ["ls-tree", "-d", "--name-only", "origin/" <> Config.base_branch(repo_key), directory <> "/"]) do
      listed |> String.split("\n", trim: true) |> Enum.map(&Path.basename/1)
    else
      _not_read -> nil
    end
  end

  def folders_at_base(_repo_key, _directory), do: nil

  defp fetched_base(clone, base) do
    :ok = RepoClone.fetch_base(clone, base)
    read_base(clone, base, :fetched)
  end

  defp read_base(clone, base, fetch?) do
    case {read(clone, "origin/" <> base), fetch?} do
      {{:ok, %__MODULE__{} = manifest}, _fetch} -> manifest
      {{:error, :no_manifest}, _fetch} -> nil
      {{:error, {:git, _not_fetched}}, :fetch} -> fetched_base(clone, base)
      {{:error, _refused_or_unreadable}, _fetch} -> :unreadable
    end
  end

  @doc """
  Whether `manifest`'s map places a change: says which parts a changed file belongs to. A manifest
  upgraded from an older version (`upgraded_from`) was never written as a map, so its files are
  owned by chance and no plan is asked to name its parts against it.
  """
  @spec places_changes?(t) :: boolean()
  def places_changes?(%__MODULE__{raw: %{"upgraded_from" => _version}}), do: false
  def places_changes?(%__MODULE__{}), do: true

  # The commit resolved, so a path missing there is a file the repository does not have.
  defp presence(clone_path, commit, path) do
    case git(clone_path, ["cat-file", "-e", "#{commit}:#{path}"]) do
      {:ok, _output} -> :ok
      {:error, {:git, _output}} -> {:error, :no_manifest}
    end
  end

  # The commit resolved, so a v5 end-to-end tests file it cannot show is one the commit does not have.
  defp read_v5_e2e_tests(clone_path, commit) do
    path = Upgrade.v5_e2e_tests_path()

    case git(clone_path, ["show", "#{commit}:#{path}"]) do
      {:ok, text} -> decode_v5_e2e_tests(text, path)
      {:error, {:git, _output}} -> {:ok, nil}
    end
  end

  defp decode_v5_e2e_tests(text, path) do
    case Jason.decode(text) do
      {:ok, e2e_tests} -> {:ok, e2e_tests}
      {:error, _reason} -> {:error, {:invalid, ["#{path} is not JSON"]}}
    end
  end

  defp git(clone_path, args) do
    case System.cmd("git", ["-C", clone_path | GitConfigCommands.subcommand_args(args)], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, {:git, String.trim(output)}}
    end
  rescue
    error in ErlangError -> {:error, {:git, Exception.message(error)}}
  end

  @doc "The commands that prepare a checkout before its commands run: the first toolchain's `prepare`."
  @spec prepare_commands(t) :: [String.t()]
  def prepare_commands(%__MODULE__{toolchains: [toolchain | _rest]}), do: Enum.map(toolchain.prepare, & &1["run"])
  def prepare_commands(%__MODULE__{}), do: []

  @doc """
  The manifest YAML text holds (see the moduledoc). `opts`: `tree:`, the files the repository
  tracks (paths from its root), against which a manifest written as v7 is also checked
  (`SymphonyElixir.RepoManifest.MapRules.check_tree/3`), as a push and `manifest_check` check it;
  `read_file:` reads one of them (`{:ok, text}`), for the jobs of its CI workflows.
  """
  @spec parse(String.t(), keyword()) :: {:ok, t} | {:error, {:invalid, [String.t()]}}
  def parse(yaml, opts \\ []) when is_binary(yaml) do
    with {:ok, document} <- decode(yaml),
         {:ok, manifest} <- load(document, fn -> {:ok, nil} end),
         :ok <- tree(manifest, Keyword.get(opts, :tree), Keyword.get(opts, :read_file)),
         do: {:ok, manifest}
  end

  @doc """
  The problems of a loaded `manifest`'s map against `files`, the files the repository tracks
  (`SymphonyElixir.RepoManifest.MapRules.check_tree/3`, `read_file` reading one of them); none for a manifest upgraded from an older
  version, whose map was never written.
  """
  @spec check_tree(t, [String.t()], (String.t() -> {:ok, String.t()} | {:error, term()}) | nil) ::
          :ok | {:error, {:invalid, [String.t()]}}
  def check_tree(%__MODULE__{} = manifest, files, read_file \\ nil) when is_list(files), do: tree(manifest, files, read_file)

  @doc """
  The problems of a loaded `manifest`'s map against `files`, one per file for ownership
  (`SymphonyElixir.RepoManifest.MapRules.tree_findings/3`), so a tree's can be compared with
  another's; none for a manifest upgraded from an older version.
  """
  @spec tree_findings(t, [String.t()], (String.t() -> {:ok, String.t()} | {:error, term()})) :: [MapRules.finding()]
  def tree_findings(%__MODULE__{raw: %{"upgraded_from" => _version}}, _files, _read_file), do: []
  def tree_findings(%__MODULE__{raw: raw}, files, read_file), do: MapRules.tree_findings(raw, files, read_file)

  defp tree(_manifest, nil, _read_file), do: :ok
  defp tree(%__MODULE__{raw: %{"upgraded_from" => _version}}, _files, _read_file), do: :ok

  defp tree(%__MODULE__{raw: raw}, files, read_file) do
    case MapRules.check_tree(raw, files, read_file || fn _file -> {:error, :not_read} end) do
      :ok -> :ok
      {:error, problems} -> {:error, {:invalid, problems}}
    end
  end

  @doc """
  The manifest a decoded document holds (a run spec's `manifest`), validated as `parse/1` validates
  YAML; a v5 one is upgraded with no end-to-end tests.
  """
  @spec from_document(map()) :: {:ok, t} | {:error, {:invalid, [String.t()]}}
  def from_document(document) when is_map(document), do: load(document, fn -> {:ok, nil} end)

  # An older document is checked against its own schema and upgraded (a v5 one with its end-to-end
  # tests, read only then); any other is checked as v7, which names a version it does not know.
  defp load(%{"version" => 5} = document, read_e2e_tests) do
    with :ok <- validate(document, 5),
         {:ok, e2e_tests} <- read_e2e_tests.(),
         {:ok, v6} <- Upgrade.v5_to_v6(document, e2e_tests),
         :ok <- v6_test_id_attributes(v6),
         :ok <- validate(v6, 6),
         {:ok, upgraded} <- Upgrade.v6_to_v7(v6, 5) do
      load_current(upgraded)
    end
  end

  defp load(%{"version" => 6} = document, _read_e2e_tests) do
    with :ok <- v6_test_id_attributes(document),
         :ok <- v6_data_services(document),
         :ok <- validate(document, 6),
         {:ok, upgraded} <- Upgrade.v6_to_v7(document) do
      load_current(upgraded)
    end
  end

  defp load(document, _read_e2e_tests), do: load_current(document)

  # The v6 schema lists what a service may need, which file-storage came after.
  defp v6_data_services(%{"deploy" => %{"services" => %{} = services}}) do
    problems =
      for {name, %{"needs" => needs}} <- Enum.sort(services), is_list(needs) and "file-storage" in needs do
        "#/deploy/services/#{name}/needs: file-storage needs a version 7 manifest: upgrade it"
      end

    if problems == [], do: :ok, else: {:error, {:invalid, problems}}
  end

  defp v6_data_services(_document), do: :ok

  defp load_current(document) do
    with :ok <- test_id_attributes(document),
         :ok <- validate(document, 7),
         :ok <- launch_settings(document),
         :ok <- window_sizes(document),
         :ok <- places(document),
         :ok <- deploy(document),
         :ok <- map_rules(document),
         do: {:ok, build(document)}
  end

  defp map_rules(%{"upgraded_from" => _version}), do: :ok

  defp map_rules(document) do
    case MapRules.check(document) do
      :ok -> :ok
      {:error, problems} -> {:error, {:invalid, problems}}
    end
  end

  # What a launch setting sets must be what its product's platform takes at launch: variables on
  # macOS, launch arguments on macOS and Android, a route and a page's local storage on the web. A
  # pattern must compile.
  @launch_effect_platforms %{"env" => ["macos"], "arguments" => ["macos", "android"], "route" => ["web"], "local_storage" => ["web"]}

  defp launch_settings(%{"parts" => parts}) when is_list(parts) do
    problems =
      for {%{} = part, index} <- Enum.with_index(parts),
          {platform, %{"launch_settings" => %{} = settings}} <- Enum.sort(part["ui"] || %{}),
          {name, setting} <- Enum.sort(settings),
          problem <- launch_setting_problems(setting, platform),
          do: "#/parts/#{index}/ui/#{platform}/launch_settings/#{name}: #{problem}"

    if problems == [], do: :ok, else: {:error, {:invalid, problems}}
  end

  defp launch_settings(_document), do: :ok

  defp window_sizes(document) do
    windowed = Enum.map(WindowSizes.platforms(), &Atom.to_string/1)

    problems =
      for {part, index} <- Enum.with_index(document["parts"] || []),
          {platform, %{"window_sizes" => _sizes}} <- Enum.sort(part["ui"] || %{}),
          platform not in windowed,
          do: "#/parts/#{index}/ui/#{platform}/window_sizes: only a #{Enum.join(windowed, " or ")} app has a window of its own to size"

    if problems == [], do: :ok, else: {:error, {:invalid, problems}}
  end

  defp deploy(document) do
    case Deploy.problems(document) do
      [] -> :ok
      problems -> {:error, {:invalid, problems}}
    end
  end

  defp places(document) do
    case Places.problems(document) do
      [] -> :ok
      problems -> {:error, {:invalid, problems}}
    end
  end

  defp launch_setting_problems(setting, platform) do
    effects = [setting["effect"] | Map.values(setting["values"] || %{})]

    misplaced =
      for %{} = effect <- effects,
          {key, platforms} <- @launch_effect_platforms,
          Map.has_key?(effect, key),
          platform not in platforms,
          uniq: true do
        "#{key} is taken at launch only by a #{Enum.join(platforms, " or ")} app, not a #{platform} one"
      end

    case setting["pattern"] do
      pattern when is_binary(pattern) -> misplaced ++ pattern_problems(pattern)
      nil -> misplaced
    end
  end

  defp pattern_problems(pattern) do
    case Regex.compile(pattern) do
      {:ok, _regex} -> []
      {:error, {reason, _at}} -> ["pattern #{inspect(pattern)} is not a regular expression: #{reason}"]
    end
  end

  # Only a web app names its test id attribute: macOS reads accessibilityIdentifier and Android
  # resource-id. (The v6 schema refused one off the web too, but through a failed if/then, which
  # names no key: this names it first.)
  @test_id_problem "only a web product names its test id attribute; macOS reads accessibilityIdentifier and Android resource-id"

  defp test_id_attributes(%{"parts" => parts}) when is_list(parts) do
    problems =
      for {%{} = part, index} <- Enum.with_index(parts),
          {platform, %{"target" => %{"test_id_attribute" => _attribute}}} <- Enum.sort(part["ui"] || %{}),
          platform != "web",
          do: "#/parts/#{index}/ui/#{platform}/target/test_id_attribute: #{@test_id_problem}"

    if problems == [], do: :ok, else: {:error, {:invalid, problems}}
  end

  defp test_id_attributes(_document), do: :ok

  defp v6_test_id_attributes(%{"products" => products}) when is_list(products) do
    problems =
      for {%{"ui" => %{"target" => %{"test_id_attribute" => _attribute}}} = product, index} <- Enum.with_index(products),
          product["platform"] != "web",
          do: "#/products/#{index}/ui/target/test_id_attribute: #{@test_id_problem}"

    if problems == [], do: :ok, else: {:error, {:invalid, problems}}
  end

  defp v6_test_id_attributes(_document), do: :ok

  @doc """
  The products whose app environment starts for `product_name`'s, in the order they start: each
  product's `app.needs` (the parts it connects to that have an app environment) before it, the
  product itself last. A product named by no product of the
  manifest is left out; `needs` that come back round are refused, naming the products in the cycle.
  """
  @spec app_order(t, String.t()) :: {:ok, [Product.t()]} | {:error, {:cycle, [String.t()]}}
  def app_order(%__MODULE__{products: products}, product_name) do
    by_name = Map.new(products, &{&1.name, &1})

    case visit(product_name, by_name, [], []) do
      {:ok, order} -> {:ok, order |> Enum.reverse() |> Enum.map(&Map.fetch!(by_name, &1))}
      {:cycle, _names} = cycle -> {:error, cycle}
    end
  end

  # A depth-first walk: `path` holds the products being started, `order` those already placed.
  defp visit(name, by_name, path, order) do
    cond do
      name in order -> {:ok, order}
      name in path -> {:cycle, path |> Enum.reverse() |> Enum.drop_while(&(&1 != name)) |> Kernel.++([name])}
      not Map.has_key?(by_name, name) -> {:ok, order}
      true -> visit_needs(needs(by_name[name]), name, by_name, [name | path], order)
    end
  end

  defp visit_needs([], name, _by_name, _path, order), do: {:ok, [name | order]}

  defp visit_needs([need | rest], name, by_name, path, order) do
    case visit(need, by_name, path, order) do
      {:ok, order} -> visit_needs(rest, name, by_name, path, order)
      cycle -> cycle
    end
  end

  defp needs(%Product{app: %Product.App{needs: needs}}), do: needs
  defp needs(%Product{}), do: []

  @doc """
  Whether a macOS product's app needs another product's app environment started first
  (`app.needs`, from its connections): the project's own server, which a QA pass the plan marks
  live reaches.
  """
  @spec macos_app_needs_server?(t) :: boolean()
  def macos_app_needs_server?(%__MODULE__{products: products}) do
    Enum.any?(products, &(&1.platform == :macos and needs(&1) != []))
  end

  @doc """
  Every secret name a manifest document (a run spec's `manifest`) lists, in any `secrets` list at
  any depth: its toolchains' and their checks'. Anything that is not a document lists none.
  """
  @spec secret_names(term()) :: [String.t()]
  def secret_names(%{} = document), do: Enum.flat_map(document, fn {key, value} -> secret_names(key, value) end)
  def secret_names(list) when is_list(list), do: Enum.flat_map(list, &secret_names/1)
  def secret_names(_value), do: []

  defp secret_names("secrets", names) when is_list(names), do: Enum.filter(names, &is_binary/1)
  defp secret_names(_key, value), do: secret_names(value)

  @doc "The host class a run for this manifest needs: macos when any toolchain, or any check in one, targets macos."
  @spec host_kind(t) :: :linux | :macos
  def host_kind(%__MODULE__{toolchains: toolchains}) do
    if Enum.any?(toolchains, &macos?/1), do: :macos, else: :linux
  end

  @doc """
  The manifest as a run on `platform` reads it: without the runtimes and the `install` and `prepare`
  commands whose `platforms` leave it out, the rest as plain ones (a version, a command with no
  `platforms`), so nothing on the host or in the sandbox meets a tool of another platform.
  """
  @spec for_platform(t, :linux | :macos) :: t
  def for_platform(%__MODULE__{raw: %{"toolchain" => %{} = toolchain} = document} = manifest, platform) when platform in [:linux, :macos] do
    toolchain = toolchain_for_platform(toolchain, Atom.to_string(platform))
    %{manifest | toolchains: [build_toolchain(toolchain)], raw: %{document | "toolchain" => toolchain}}
  end

  def for_platform(%__MODULE__{} = manifest, platform) when platform in [:linux, :macos], do: manifest

  defp toolchain_for_platform(toolchain, platform) do
    Map.new(toolchain, fn
      {"runtimes", runtimes} -> {"runtimes", runtimes_on(runtimes, platform)}
      {box, commands} when box in ["install", "prepare"] -> {box, commands_on(commands, platform)}
      other -> other
    end)
  end

  defp runtimes_on(runtimes, platform) do
    for {name, runtime} <- runtimes, on_platform?(runtime, platform), into: %{}, do: {name, runtime_version(runtime)}
  end

  defp commands_on(commands, platform),
    do: for(command <- commands, on_platform?(command, platform), do: Map.delete(command, "platforms"))

  defp on_platform?(%{"platforms" => platforms}, platform), do: platform in platforms
  defp on_platform?(_on_every_platform, _platform), do: true

  defp runtime_version(%{"version" => version}), do: version
  defp runtime_version(version), do: version

  @typedoc "One place a run may go: a host kind and the host capabilities it needs there."
  @type placement_entry :: {:linux | :macos, %{String.t() => String.t() | true}}

  @doc """
  Where a run of `kind` for this manifest may go, in the order to try
  (`SymphonyElixir.RemoteRuns.Placement.pick_in_order/3`). A run that drives an Android emulator
  (a QA run of a manifest with an Android product, or a coding run of one whose end-to-end suite
  needs the emulator) goes to KVM on the Windows host VM, then on OrbStack, then to a Mac's
  Hypervisor.framework. A coding run of one with a scenario the step list runs that needs the
  desktop (`needs: [desktop]`) goes to a macOS host while its desktop user is at the desktop (`desktop`).
  A QA run of a manifest with a macOS product that has an app environment drives that app in the
  host's desktop session, so it goes to a macOS host with the desktop too. Any other run needs
  nothing beyond its host kind (`host_kind/1`): no emulator or desktop ever holds work that does not
  drive one.
  """
  @spec placement(t, RunKind.t()) :: [placement_entry()]
  def placement(%__MODULE__{} = manifest, kind) do
    cond do
      drives_android_emulator?(manifest, kind) -> @android_emulator_order
      kind in RunKind.coding_kinds() and desktop_suite?(manifest) -> [{:macos, %{"desktop" => true}}]
      kind == :qa and drives_desktop_app?(manifest) -> [{:macos, %{"desktop" => true}}]
      true -> [{host_kind(manifest), %{}}]
    end
  end

  @doc """
  Where a run of `kind` goes for the change it works on, read from the map rather than the whole
  repository (`placement/2` is the fallback when the change is not known yet).

  `files:` the files the run's tree changes against its base. A coding run goes where every check
  of the change can run and every end-to-end scenario it reaches can run: an emulator for a
  reached scenario that needs one, a macOS host with its desktop for one that needs the desktop,
  else a macOS host when a check that runs only on macOS takes a changed file, or a part the change
  reaches through code runs on macOS and not on Linux; else a Linux host. A backend-only change goes
  to Linux. The manifest is Symphony's own file and needs nothing: a change to it places nothing.

  A coding run is placed for what it will work on too, not only what its branch changed so far:
  `parts:` the parts of the map its plan names, reached as the files they own would reach, and
  `qa_passes:` the QA passes that failed on its change, which its fix must drive again (each needs
  what a QA run of that pass needs). With no file, no part and no pass (a first run of an unplanned
  ticket), it falls back to `placement/2`.

  `qa_passes:` for a QA run, its passes (`SymphonyElixir.RepoManifest.Reach`'s, each a client and
  its platform): an Android pass drives the emulator, a macOS pass of a client with an app
  environment the host's desktop; a pass on no platform, or on the web, needs nothing beyond a
  Linux host. No pass falls back to `placement/2`.
  """
  @spec placement(t, RunKind.t(), keyword()) :: [placement_entry()]
  def placement(%__MODULE__{} = manifest, kind, change) do
    files = Keyword.get(change, :files, [])
    parts = Keyword.get(change, :parts, [])
    passes = Keyword.get(change, :qa_passes, [])

    changed? = files != [] or parts != [] or passes != []

    cond do
      kind == :qa and passes != [] -> passes_placement(manifest, passes)
      kind in @coding_kinds and changed? -> change_placement(manifest, {files, parts, passes})
      true -> placement(manifest, kind)
    end
  end

  defp passes_placement(manifest, passes) do
    app_parts = for %Product{app: %Product.App{}, name: name} <- manifest.products, into: MapSet.new(), do: name
    passes = Enum.map(passes, &{pass_field(&1, :part), platform_atom(pass_field(&1, :platform))})
    platforms = Enum.map(passes, &elem(&1, 1))

    cond do
      :android in platforms -> @android_emulator_order
      Enum.any?(passes, fn {part, platform} -> platform == :macos and MapSet.member?(app_parts, part) end) -> [{:macos, %{"desktop" => true}}]
      Enum.any?(platforms, &(&1 in [:macos, :ios])) -> [{:macos, %{}}]
      true -> [{:linux, %{}}]
    end
  end

  # A pass as `Reach` gives it, or as a run spec carries it (string keys).
  defp pass_field(pass, field), do: Map.get(pass, field) || Map.get(pass, Atom.to_string(field))

  defp platform_atom(platform) when is_atom(platform), do: platform
  defp platform_atom(platform) when is_binary(platform), do: String.to_existing_atom(platform)

  defp change_placement(manifest, {files, parts, passes}) do
    code_parts = Enum.uniq(Reach.trace(manifest, files).code_parts ++ Reach.trace_parts(manifest, parts).code_parts)
    reached = MapSet.new(code_parts)
    covering = Enum.filter(manifest.scenarios, &Enum.any?(&1.covers, fn covered -> covered_reached?(covered, reached) end))
    needs = for scenario <- reached_scenarios(manifest, files) ++ covering, scenario.run, need <- scenario.needs, uniq: true, do: need
    for_passes = if passes == [], do: nil, else: passes_placement(manifest, passes)
    by_needs(needs, for_passes, macos_change?(manifest, files, code_parts))
  end

  # The most a coding run's change needs: an emulator, then a desktop, then macOS, else Linux; its
  # failed QA passes need the hosts QA placed them on.
  defp by_needs(needs, for_passes, macos?) do
    cond do
      :emulator in needs or for_passes == @android_emulator_order -> @android_emulator_order
      :desktop in needs or for_passes == [{:macos, %{"desktop" => true}}] -> [{:macos, %{"desktop" => true}}]
      macos? or for_passes == [{:macos, %{}}] -> [{:macos, %{}}]
      true -> [{:linux, %{}}]
    end
  end

  # A change needs macOS when a check that runs only there takes one of its files, or a part it
  # reaches through code runs on macOS and not on Linux.
  defp macos_change?(manifest, files, code_parts) do
    macos_parts = for %Part{platforms: platforms, id: id} <- manifest.parts, :macos in platforms, :linux not in platforms, into: MapSet.new(), do: id

    Enum.any?(code_parts, &MapSet.member?(macos_parts, &1)) or
      Enum.any?(macos_only_entries(manifest), fn entry -> Enum.any?(files, &takes?(entry, &1)) end)
  end

  defp macos_only_entries(%__MODULE__{toolchains: toolchains}) do
    for %Toolchain{raw: raw} <- toolchains,
        {_box, entries} <- Map.take(raw, ~w(format lint types generated tests wider)),
        %{} = entry <- List.wrap(entries),
        List.wrap(entry["hosts"]) == ["macos"],
        do: entry
  end

  defp takes?(entry, file), do: Enum.any?((entry["files"] || []) ++ (entry["test_files"] || []), &Ownership.matches?(&1, file))

  defp desktop_suite?(%__MODULE__{scenarios: scenarios}),
    do: Enum.any?(scenarios, &(&1.run != nil and :desktop in &1.needs))

  # A QA pass drives a macOS product with an app environment through the host's desktop session
  # (`SymphonyElixir.Runner.UiSessions`, relayed), under the host's desktop lock.
  defp drives_desktop_app?(%__MODULE__{products: products}),
    do: Enum.any?(products, &match?(%Product{platform: :macos, app: %Product.App{}}, &1))

  defp drives_android_emulator?(%__MODULE__{products: products}, :qa), do: Enum.any?(products, &(&1.platform == :android))

  defp drives_android_emulator?(%__MODULE__{products: products, scenarios: scenarios}, kind) do
    android = for %Product{platform: :android, name: name} <- products, into: MapSet.new(), do: name

    kind in RunKind.coding_kinds() and
      Enum.any?(scenarios, fn scenario -> scenario.run != nil and :emulator in scenario.needs and Enum.any?(scenario.covers, &MapSet.member?(android, &1)) end)
  end

  defp macos?(%Toolchain{host: :macos}), do: true

  defp macos?(%Toolchain{raw: raw}) do
    raw
    |> Map.take(~w(format lint types generated tests wider))
    |> Map.values()
    |> List.flatten()
    |> Enum.any?(fn check -> is_map(check) and "macos" in List.wrap(check["hosts"]) end)
  end

  defp decode(yaml) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, document} -> {:ok, WindowSizes.put_declared_order(document, yaml)}
      {:error, error} -> {:error, {:invalid, ["yaml: " <> Exception.message(error)]}}
    end
  end

  defp validate(document, version) do
    case Schema.validate(document, version) do
      :ok -> :ok
      {:error, problems} -> {:error, {:invalid, problems}}
    end
  end

  defp build(%{"version" => version} = document) do
    toolchains =
      case document["toolchain"] do
        %{} = toolchain -> [build_toolchain(toolchain)]
        nil -> []
      end

    parts = Enum.map(document["parts"] || [], &Part.from_document/1)
    connections = Enum.map(document["connections"] || [], &%{from: &1["from"], to: &1["to"], protocol: &1["protocol"]})
    products = parts |> Enum.map(&Product.from_part(&1, parts, connections)) |> Enum.reject(&is_nil/1)

    %__MODULE__{
      version: version,
      toolchains: toolchains,
      parts: parts,
      connections: connections,
      scenarios: Enum.map(document["scenarios"] || [], &Scenario.from_document/1),
      shared: Enum.map(document["shared"] || [], &%{paths: &1["paths"], reaches: &1["reaches"]}),
      products: products,
      deploy: Deploy.from_document(document),
      design_documents: Enum.map(document["design_documents"] || [], &%{path: &1["path"], covers: &1["covers"]}),
      raw: document
    }
  end

  @doc """
  The scenarios a change to `files` (paths from the repository's root) reaches, of either kind: one
  with a `run` line, which the End-to-end tests step runs whole (`SymphonyElixir.StepList.e2e_scenarios/2`),
  and one with only a `workflow`, which CI runs and skips when the change reaches none of it
  (`mix manifest.reached_scenarios`). A scenario is reached when its own test files changed, when
  its `workflow` file changed, or when it covers a part the change reaches through code
  (`SymphonyElixir.RepoManifest.Reach`'s `code_parts`: the parts that own a changed file, not a
  test, and every part that uses one or runs in one) or a connection to or from one. The manifest is
  Symphony's own file and reaches nothing: a change to it reaches no scenario. `opts[:called_by]` is `Reach.trace/3`'s: the parts
  whose code calls a changed file directly are reached as by their own files.
  """
  @spec reached_scenarios(t, [String.t()], keyword()) :: [Scenario.t()]
  def reached_scenarios(%__MODULE__{scenarios: scenarios} = manifest, files, opts \\ []) do
    reach = Reach.trace(manifest, files, opts)
    parts = MapSet.new(reach.code_parts)

    Enum.filter(scenarios, fn scenario ->
      scenario.id in reach.scenarios or scenario.workflow in files or Enum.any?(scenario.covers, &covered_reached?(&1, parts))
    end)
  end

  defp covered_reached?(covered, parts) do
    case String.split(covered, ">") do
      [from, to] -> MapSet.member?(parts, from) or MapSet.member?(parts, to)
      [part] -> MapSet.member?(parts, part)
    end
  end

  defp build_toolchain(raw) do
    fields = for {key, field} <- @toolchain_fields, Map.has_key?(raw, key), do: {field, raw[key]}
    toolchain = struct!(Toolchain, [host: host(raw["host"]), raw: raw] ++ fields)
    %{toolchain | runtimes: Map.new(toolchain.runtimes, fn {name, runtime} -> {name, runtime_version(runtime)} end)}
  end

  defp host("macos"), do: :macos
  defp host(_linux_or_missing), do: :linux
end
