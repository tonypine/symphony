defmodule SymphonyElixir.RepoManifest do
  @moduledoc """
  A repository's `.symphony/manifest.yml` (format v6): what Symphony runs a change
  to the repository with.

  `read/2` takes the file from a git commit, `parse/1` takes YAML text and `from_document/1` a
  decoded document. Each validates against `priv/manifest.schema.json` and returns the manifest
  or the list of problems. A v5 manifest is still read: it is validated against the v5 schema
  (`priv/manifest.v5.schema.json`), made a v6 one in memory (`SymphonyElixir.RepoManifest.Upgrade`,
  with `read/2` reading the commit's `macos/Tests/window-tests.json` for it), then validated as
  v6. The manifest's `raw` is always the v6 document. The manifest carries commands only; the step
  list is Symphony's.

  The schema holds one `toolchain` object per repository; `toolchains` is a list so
  callers need not change when a repository gains more than one. A toolchain's `host`
  is its default host class; a single check can narrow it with `hosts`. `products` are the
  products it ships (`SymphonyElixir.RepoManifest.Product`), with their app environments,
  UI adapters, catalogs and end-to-end suites.
  """

  alias SymphonyElixir.{GitConfigCommands, RunKind}
  alias SymphonyElixir.RepoManifest.{Product, Schema, Upgrade}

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

  @enforce_keys [:version]
  defstruct version: 6, toolchains: [], products: [], raw: %{}

  @type t :: %__MODULE__{version: 6, toolchains: [Toolchain.t()], products: [Product.t()], raw: map}

  @toolchain_keys ~w(requires runtimes install prepare secrets network env ignore format lint types generated tests wider)
  # The fields' atoms, made here: `String.to_existing_atom/1` at parse time fails when nothing has
  # loaded `Toolchain` yet, as in a test run that reads a manifest first.
  @toolchain_fields Map.new(@toolchain_keys, &{&1, String.to_atom(&1)})

  @doc """
  The manifest of `commit` in the clone at `clone_path`. A v5 one is upgraded with the window tests
  the same commit declares (`macos/Tests/window-tests.json`), read only for a v5 manifest.
  """
  @spec read(Path.t(), String.t()) ::
          {:ok, t} | {:error, :no_manifest | {:invalid, [String.t()]} | {:git, String.t()}}
  def read(clone_path, commit) do
    with {:ok, _sha} <- git(clone_path, ["rev-parse", "--verify", "--quiet", "#{commit}^{commit}"]),
         :ok <- presence(clone_path, commit, @manifest_path),
         {:ok, yaml} <- git(clone_path, ["show", "#{commit}:#{@manifest_path}"]),
         {:ok, document} <- decode(yaml) do
      load(document, fn -> window_tests(clone_path, commit) end)
    end
  end

  # The commit resolved, so a path missing there is a file the repository does not have.
  defp presence(clone_path, commit, path) do
    case git(clone_path, ["cat-file", "-e", "#{commit}:#{path}"]) do
      {:ok, _output} -> :ok
      {:error, {:git, _output}} -> {:error, :no_manifest}
    end
  end

  # The commit resolved, so a window tests file it cannot show is one the commit does not have.
  defp window_tests(clone_path, commit) do
    path = Upgrade.window_tests_path()

    case git(clone_path, ["show", "#{commit}:#{path}"]) do
      {:ok, text} -> decode_window_tests(text, path)
      {:error, {:git, _output}} -> {:ok, nil}
    end
  end

  defp decode_window_tests(text, path) do
    case Jason.decode(text) do
      {:ok, window_tests} -> {:ok, window_tests}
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

  @spec parse(String.t()) :: {:ok, t} | {:error, {:invalid, [String.t()]}}
  def parse(yaml) when is_binary(yaml) do
    with {:ok, document} <- decode(yaml), do: load(document, fn -> {:ok, nil} end)
  end

  @doc """
  The manifest a decoded document holds (a run spec's `manifest`), validated as `parse/1` validates
  YAML; a v5 one is upgraded with no window tests.
  """
  @spec from_document(map()) :: {:ok, t} | {:error, {:invalid, [String.t()]}}
  def from_document(document) when is_map(document), do: load(document, fn -> {:ok, nil} end)

  # A v5 document is checked as v5, upgraded with its window tests (read only then), and checked as
  # v6; any other is checked as v6, which names a version it does not know.
  defp load(%{"version" => 5} = document, window_tests) do
    with :ok <- validate(document, 5),
         {:ok, window_tests} <- window_tests.(),
         {:ok, upgraded} <- Upgrade.v5_to_v6(document, window_tests) do
      load(upgraded, window_tests)
    end
  end

  defp load(document, _window_tests) do
    with :ok <- test_id_attributes(document),
         :ok <- validate(document, 6),
         :ok <- launch_settings(document),
         do: {:ok, build(document)}
  end

  # What a launch setting sets must be what its product's platform takes at launch: variables on
  # macOS, launch arguments on macOS and Android, a route on the web. A pattern must compile.
  @launch_effect_platforms %{"env" => ["macos"], "arguments" => ["macos", "android"], "route" => ["web"]}

  defp launch_settings(%{"products" => products}) do
    problems =
      for {%{"ui" => %{"launch_settings" => %{} = settings}} = product, index} <- Enum.with_index(products),
          {name, setting} <- Enum.sort(settings),
          problem <- launch_setting_problems(setting, product["platform"]),
          do: "#/products/#{index}/ui/launch_settings/#{name}: #{problem}"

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
        "#{key} is taken at launch only by a #{Enum.join(platforms, " or ")} product, not a #{platform || "platform-less"} one"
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

  # The schema refuses a test id attribute off the web too, but through a failed if/then, which
  # names no key: this names it first.
  defp test_id_attributes(%{"products" => products}) when is_list(products) do
    problems =
      for {%{"ui" => %{"target" => %{"test_id_attribute" => _attribute}}} = product, index} <- Enum.with_index(products),
          product["platform"] != "web" do
        "#/products/#{index}/ui/target/test_id_attribute: only a web product names its test id attribute; " <>
          "macOS reads accessibilityIdentifier and Android resource-id"
      end

    if problems == [], do: :ok, else: {:error, {:invalid, problems}}
  end

  defp test_id_attributes(_document), do: :ok

  @doc """
  The products whose app environment starts for `product_name`'s, in the order they start: each
  product's `app.needs` before it, the product itself last. A product named by no product of the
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
  (`app.needs`): the project's own server, which a QA pass the plan marks live reaches.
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
  Hypervisor.framework. A coding run of one whose end-to-end suite needs the desktop
  (`needs: [desktop]`) goes to a macOS host while its desktop user is at the desktop (`desktop`),
  and, when the suite names grants (`e2e.grants`), to one that can give them (`tcc-grants`). A QA
  run of a manifest with a macOS product that has an app environment drives that app in the host's
  desktop session, so it goes to a macOS host with the desktop too. Any
  other run needs nothing beyond its host kind (`host_kind/1`): no emulator, desktop or grant ever
  holds work that does not drive one.
  """
  @spec placement(t, RunKind.t()) :: [placement_entry()]
  def placement(%__MODULE__{} = manifest, kind) do
    desktop = desktop_requirements(manifest)

    cond do
      drives_android_emulator?(manifest, kind) -> @android_emulator_order
      kind in RunKind.coding_kinds() and desktop != %{} -> [{:macos, desktop}]
      kind == :qa and drives_desktop_app?(manifest) -> [{:macos, %{"desktop" => true}}]
      true -> [{host_kind(manifest), %{}}]
    end
  end

  # What a host gives the manifest's desktop suites: the desktop, and grants when a suite names any.
  defp desktop_requirements(%__MODULE__{products: products}) do
    suites = for %Product{e2e: %Product.E2e{needs: needs} = e2e} <- products, :desktop in needs, do: e2e

    cond do
      suites == [] -> %{}
      Enum.any?(suites, &(&1.grants != [])) -> %{"desktop" => true, "tcc-grants" => true}
      true -> %{"desktop" => true}
    end
  end

  # A QA pass drives a macOS product with an app environment through the host's desktop session
  # (`SymphonyElixir.Runner.UiSessions`, relayed), under the host's desktop lock.
  defp drives_desktop_app?(%__MODULE__{products: products}),
    do: Enum.any?(products, &match?(%Product{platform: :macos, app: %Product.App{}}, &1))

  defp drives_android_emulator?(%__MODULE__{products: products}, :qa), do: Enum.any?(products, &(&1.platform == :android))

  defp drives_android_emulator?(%__MODULE__{products: products}, kind) do
    kind in RunKind.coding_kinds() and Enum.any?(products, &(&1.platform == :android and emulator_suite?(&1.e2e)))
  end

  defp emulator_suite?(%Product.E2e{needs: needs}), do: :emulator in needs
  defp emulator_suite?(nil), do: false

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

    products = Enum.map(document["products"] || [], &Product.from_document/1)
    %__MODULE__{version: version, toolchains: toolchains, products: products, raw: document}
  end

  defp build_toolchain(raw) do
    fields = for {key, field} <- @toolchain_fields, Map.has_key?(raw, key), do: {field, raw[key]}
    struct!(Toolchain, [host: host(raw["host"]), raw: raw] ++ fields)
  end

  defp host("macos"), do: :macos
  defp host(_linux_or_missing), do: :linux
end
