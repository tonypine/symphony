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

  The schema holds one `toolchain` object per repository; `toolchains` is a list so
  callers need not change when a repository gains more than one. A toolchain's `host`
  is its default host class; a single check can narrow it with `hosts`.
  """

  alias SymphonyElixir.{GitConfigCommands, RunKind}
  alias SymphonyElixir.RepoManifest.{MapRules, Ownership, Part, Product, Scenario, Schema, Upgrade}

  @manifest_path ".symphony/manifest.yml"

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

  @enforce_keys [:version]
  defstruct version: 7, toolchains: [], parts: [], connections: [], scenarios: [], shared: [], products: [], raw: %{}

  @type t :: %__MODULE__{
          version: 7,
          toolchains: [Toolchain.t()],
          parts: [Part.t()],
          connections: [connection()],
          scenarios: [Scenario.t()],
          shared: [shared()],
          products: [Product.t()],
          raw: map
        }

  @toolchain_keys ~w(requires runtimes install prepare secrets network env ignore format lint types generated tests wider)
  # The fields' atoms, made here: `String.to_existing_atom/1` at parse time fails when nothing has
  # loaded `Toolchain` yet, as in a test run that reads a manifest first.
  @toolchain_fields Map.new(@toolchain_keys, &{&1, String.to_atom(&1)})

  @doc """
  The manifest of `commit` in the clone at `clone_path`. A v5 one is upgraded with the end-to-end tests
  the same commit declares (`macos/Tests/window-tests.json`), read only for a v5 manifest.
  """
  @spec read(Path.t(), String.t()) ::
          {:ok, t} | {:error, :no_manifest | {:invalid, [String.t()]} | {:git, String.t()}}
  def read(clone_path, commit) do
    with {:ok, _sha} <- git(clone_path, ["rev-parse", "--verify", "--quiet", "#{commit}^{commit}"]),
         :ok <- presence(clone_path, commit, @manifest_path),
         {:ok, yaml} <- git(clone_path, ["show", "#{commit}:#{@manifest_path}"]),
         {:ok, document} <- decode(yaml) do
      load(document, fn -> read_v5_e2e_tests(clone_path, commit) end)
    end
  end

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
  (`SymphonyElixir.RepoManifest.MapRules.check_tree/2`), as a push and `manifest_check` check it.
  """
  @spec parse(String.t(), keyword()) :: {:ok, t} | {:error, {:invalid, [String.t()]}}
  def parse(yaml, opts \\ []) when is_binary(yaml) do
    with {:ok, document} <- decode(yaml),
         {:ok, manifest} <- load(document, fn -> {:ok, nil} end),
         :ok <- tree(manifest, Keyword.get(opts, :tree)),
         do: {:ok, manifest}
  end

  @doc """
  The problems of a loaded `manifest`'s map against `files`, the files the repository tracks
  (`SymphonyElixir.RepoManifest.MapRules.check_tree/2`); none for a manifest upgraded from an older
  version, whose map was never written.
  """
  @spec check_tree(t, [String.t()]) :: :ok | {:error, {:invalid, [String.t()]}}
  def check_tree(%__MODULE__{} = manifest, files) when is_list(files), do: tree(manifest, files)

  defp tree(_manifest, nil), do: :ok
  defp tree(%__MODULE__{raw: %{"upgraded_from" => _version}}, _files), do: :ok

  defp tree(%__MODULE__{raw: raw}, files) do
    case MapRules.check_tree(raw, files) do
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
         :ok <- validate(document, 6),
         {:ok, upgraded} <- Upgrade.v6_to_v7(document) do
      load_current(upgraded)
    end
  end

  defp load(document, _read_e2e_tests), do: load_current(document)

  defp load_current(document) do
    with :ok <- test_id_attributes(document),
         :ok <- validate(document, 7),
         :ok <- launch_settings(document),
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
  # macOS, launch arguments on macOS and Android, a route on the web. A pattern must compile.
  @launch_effect_platforms %{"env" => ["macos"], "arguments" => ["macos", "android"], "route" => ["web"]}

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
      {:ok, document} -> {:ok, document}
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
      raw: document
    }
  end

  @doc """
  The scenarios with a `run` line a change to `files` (paths from the repository's root) reaches,
  which the End-to-end tests step runs whole: those that own a changed file (their `test_files`),
  and those that cover a part a changed file reaches or a connection to or from one. A file reaches
  the parts that own it (the longest matching path, `SymphonyElixir.RepoManifest.Ownership`) and
  every part that uses one of them, at any depth (`uses`). A change to the manifest itself reaches
  every scenario.
  """
  @spec reached_scenarios(t, [String.t()]) :: [Scenario.t()]
  def reached_scenarios(%__MODULE__{scenarios: scenarios} = manifest, files) do
    runnable = Enum.filter(scenarios, & &1.run)

    if @manifest_path in files do
      runnable
    else
      claims = claims(manifest)
      owners = files |> Enum.flat_map(&Ownership.find_owners(claims, &1)) |> MapSet.new()
      parts = reached_parts(manifest, for({:part, id} <- owners, do: id))
      Enum.filter(runnable, &(MapSet.member?(owners, {:scenario, &1.id}) or Enum.any?(&1.covers, fn covered -> covered_reached?(covered, parts) end)))
    end
  end

  # The paths each owner of the map claims (`SymphonyElixir.RepoManifest.Ownership`).
  defp claims(%__MODULE__{} = manifest) do
    for(part <- manifest.parts, path <- part.paths, do: {{:part, part.id}, path}) ++
      for({entry, index} <- Enum.with_index(manifest.shared), path <- entry.paths, do: {{:shared, index}, path}) ++
      for(scenario <- manifest.scenarios, path <- scenario.test_files, do: {{:scenario, scenario.id}, path}) ++
      for {%{} = entry, index} <- Enum.with_index(List.wrap(manifest.raw["unmapped"])), path <- entry["paths"] || [], do: {{:unmapped, index}, path}
  end

  defp covered_reached?(covered, parts) do
    case String.split(covered, ">") do
      [from, to] -> MapSet.member?(parts, from) or MapSet.member?(parts, to)
      [part] -> MapSet.member?(parts, part)
    end
  end

  # The parts `ids` and every part that uses one of them, at any depth.
  defp reached_parts(%__MODULE__{parts: parts}, ids) do
    users = for part <- parts, used <- part.uses, reduce: %{}, do: (acc -> Map.update(acc, used, [part.id], &[part.id | &1]))
    reach(ids, users, MapSet.new())
  end

  defp reach([], _users, reached), do: reached

  defp reach([id | rest], users, reached) do
    if MapSet.member?(reached, id), do: reach(rest, users, reached), else: reach(Map.get(users, id, []) ++ rest, users, MapSet.put(reached, id))
  end

  defp build_toolchain(raw) do
    fields = for {key, field} <- @toolchain_fields, Map.has_key?(raw, key), do: {field, raw[key]}
    struct!(Toolchain, [host: host(raw["host"]), raw: raw] ++ fields)
  end

  defp host("macos"), do: :macos
  defp host(_linux_or_missing), do: :linux
end
