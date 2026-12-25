defmodule SymphonyElixir.RepoManifest.Product do
  @moduledoc """
  What the QA tools and the app environments take of one part of a repo manifest's map
  (`SymphonyElixir.RepoManifest.Part`): how its app environment starts (`app`), how the QA tools
  drive it (`ui`) and where one component opens in one state (`catalog`). Its `name` is the part's
  id. Every client, catalog, service, worker and library part is one; a database, queue, cache,
  runtime or external part is none.

  `from_part/3` reads it from the part, the map's other parts and its connections:

    * `kind`: a client with platforms is `frontend`, one with none `cli`; a catalog is `catalog`
      (never a QA pass's subject); a service or worker `backend`; a library `library`.
    * `platform`: the part's one platform; a part on several, or none, has none, and its `ui` is
      then none: a QA pass drives it on one platform (`get_on_platform/2`).
    * `ui_by_platform`: the part's `ui` on each platform it names one for, read as `ui` is.
    * `app.needs`: the parts it connects to (`connections`, `from` this part) that have an app
      environment of their own, in the order the connections are listed.
    * `ui`: the part's `ui` for its platform, its `app_id` back as the target's `bundle_id` (macOS,
      iOS), `app_package` (Android) or `base_url` (web).
    * `catalogs`: the part's own (a client that draws its own catalog), else those of every
      catalog part that shows the part or a library it uses (through `uses`, at any depth) and
      shares a platform with it, in map order, each drawn by its catalog part (`catalog.product`).
      None is picked by its order: a pass with several names the one it opens.

  A web product's
  `ui.target.test_id_attribute` is `data-testid` when the manifest leaves it out (a web product
  with no `ui` at all gets one with that alone); macOS reads
  `accessibilityIdentifier` and Android `resource-id`, so no other platform has one. A `ui.adapter`
  left out stays nil: the platform's default is resolved where it is used.
  """

  alias __MODULE__.{App, Catalog, Ui}
  alias SymphonyElixir.RepoManifest.{Part, Places}

  defmodule App do
    @moduledoc """
    A product's app environment (its part's `app`): how it is prepared, started and known to be up,
    the variables and services it gets, the products whose environment starts first (`needs`) and
    the other builds a QA pass may ask for by name (`builds`).
    """

    defstruct host: nil,
              prepare: [],
              start: nil,
              foreground: false,
              ready: nil,
              stop: nil,
              env: %{},
              secrets: [],
              services: [],
              needs: [],
              builds: [],
              requires: []

    @typedoc """
    One other build of the app: its name, the line that makes it, what it leaves, and what the build store reads of it
    (`SymphonyElixir.Runner.BuildStore`: its `artifact`, `inputs`, `input_env` and `keep`, as the manifest has them).
    """
    @type build :: %{
            required(:name) => String.t(),
            required(:run) => String.t(),
            required(:artifact) => String.t() | nil,
            optional(:store) => map()
          }

    @type t :: %__MODULE__{
            host: :linux | :macos | nil,
            prepare: [map()],
            start: map() | nil,
            foreground: boolean(),
            ready: String.t() | nil,
            stop: map() | nil,
            env: %{optional(String.t()) => String.t()},
            secrets: [String.t()],
            services: [String.t()],
            needs: [String.t()],
            builds: [build()],
            requires: [String.t()]
          }
  end

  defmodule Ui do
    @moduledoc """
    How the QA tools drive a product (its part's `ui` for its platform): its UI adapter (nil: the platform's
    default), the adapter's pinned version, what it opens (`target`) and the settings a QA pass may
    start the app in (`launch_settings`, by name; `SymphonyElixir.RepoManifest.LaunchSettings`)
    and the sizes its window is made for (`window_sizes`, `{width, height}` in px by name, and
    `window_sizes_order`, their names as the manifest lists them;
    `SymphonyElixir.RepoManifest.WindowSizes`) and its named `places` (`SymphonyElixir.RepoManifest.Places`), with the files of the code that opens them (`places_opened_by`).
    """

    alias SymphonyElixir.RepoManifest.Places

    defstruct adapter: nil,
              version: nil,
              target: %{},
              launch_settings: %{},
              window_sizes: %{},
              window_sizes_order: [],
              places: %{},
              places_opened_by: []

    @typedoc """
    What the adapter opens: a web app's URL, an app's bundle id or package, the Android activity
    it starts (`app_activity`), a web app's test id attribute, the app.builds entry the session starts (`build`), the program inside that build the
    session runs when it is not the bundle's own (`executable`, a catalog launched through its app's
    bundle, say), how QA drives the app's own
    updater (`update`: `feed_url_env` and `relaunch_env`) and the folder a QA-mode launch of the
    app writes its own reports in (`qa_root`: the variable it reads the folder from, `env`, and its
    `element_report`, `request_logs` and `open_request` in it).
    """
    @type target :: %{
            optional(:base_url) => String.t(),
            optional(:bundle_id) => String.t(),
            optional(:app_package) => String.t(),
            optional(:app_activity) => String.t(),
            optional(:test_id_attribute) => String.t(),
            optional(:build) => String.t(),
            optional(:executable) => String.t(),
            optional(:update) => %{String.t() => String.t()},
            optional(:qa_root) => %{String.t() => String.t() | [String.t()]}
          }

    @typedoc """
    What a launch setting's value sets when the app starts: variables (`env`, macOS), launch
    arguments (`arguments`, macOS and Android), the path the first page opens (`route`, web) and what
    the page's local storage holds before it loads (`local_storage`, web).
    """
    @type launch_effect :: %{
            env: %{optional(String.t()) => String.t()},
            arguments: [String.t()],
            route: String.t() | nil,
            local_storage: %{optional(String.t()) => String.t()}
          }

    @typedoc """
    One launch setting: what it chooses (`description`), and either its closed `values`, each with
    its effect, or an open value (matching `pattern`, or naming a folder under `directory`) with one
    `effect`, whose `{value}` is the value picked.
    """
    @type launch_setting :: %{
            description: String.t(),
            values: %{optional(String.t()) => launch_effect()} | nil,
            pattern: String.t() | nil,
            directory: String.t() | nil,
            effect: launch_effect() | nil
          }

    @type t :: %__MODULE__{
            adapter: String.t() | nil,
            version: String.t() | nil,
            target: target(),
            launch_settings: %{optional(String.t()) => launch_setting()},
            window_sizes: %{optional(String.t()) => {pos_integer(), pos_integer()}},
            window_sizes_order: [String.t()],
            places: %{optional(String.t()) => Places.place()},
            places_opened_by: [String.t()]
          }
  end

  defmodule Catalog do
    @moduledoc """
    Where QA opens one component in one state: a Storybook, a gallery app or a URL, drawn by this
    product (`product` nil) or by a catalog part (`product`, its id). A gallery opens an entry with
    `launch_args` and draws a list of entries in one run, with no window, with `draw_args`, `{list}`
    in them the list's file.
    """

    @enforce_keys [:kind]
    defstruct kind: nil, product: nil, url_template: nil, launch_args: [], draw_args: []

    @type t :: %__MODULE__{
            kind: :storybook | :gallery | :url,
            product: String.t() | nil,
            url_template: String.t() | nil,
            launch_args: [String.t()],
            draw_args: [String.t()]
          }

    @doc """
    Whether `draw_args` draw one entry a run, the form before `{list}`: a gallery Symphony can no
    longer draw. One with none declares that it draws nothing.
    """
    @spec draws_one_entry_a_run?([String.t()]) :: boolean()
    def draws_one_entry_a_run?([]), do: false
    def draws_one_entry_a_run?(draw_args), do: not Enum.any?(draw_args, &String.contains?(&1, "{list}"))
  end

  @enforce_keys [:name, :kind]
  defstruct name: nil, kind: nil, platform: nil, app: nil, ui: nil, ui_by_platform: %{}, catalogs: []

  @type t :: %__MODULE__{
          name: String.t(),
          kind: :frontend | :backend | :cli | :library | :catalog,
          platform: Part.platform() | nil,
          app: App.t() | nil,
          ui: Ui.t() | nil,
          ui_by_platform: %{optional(Part.platform()) => Ui.t()},
          catalogs: [Catalog.t()]
        }

  @default_test_id_attribute "data-testid"
  @catalog_kinds Map.new(~w(storybook gallery url)a, &{Atom.to_string(&1), &1})
  @targets Map.new(~w(base_url bundle_id app_package app_activity test_id_attribute build executable update qa_root)a, &{Atom.to_string(&1), &1})
  @app_id_targets %{web: "base_url", android: "app_package"}
  @product_kinds %{service: :backend, worker: :backend, library: :library, catalog: :catalog}

  @doc "The test id attribute a web product's markup uses when its manifest names none."
  @spec default_test_id_attribute() :: String.t()
  def default_test_id_attribute, do: @default_test_id_attribute

  @doc """
  The product `part` is to the QA tools and app environments, among the map's `parts` and
  `connections` (`%{from, to}` by id), see the moduledoc; nil for a part that is none.
  """
  @typep connection :: %{required(:from) => String.t(), required(:to) => String.t(), optional(atom()) => term()}
  @spec from_part(Part.t(), [Part.t()], [connection()]) :: t() | nil
  def from_part(%Part{kind: kind} = part, parts, connections) when kind in [:client, :catalog, :service, :worker, :library] do
    platform = sole_platform(part)
    ui_by_platform = for platform <- part.platforms, into: %{}, do: {platform, ui(part.ui[platform] && with_app_id(part.ui[platform], platform), platform)}

    %__MODULE__{
      name: part.id,
      kind: product_kind(part),
      platform: platform,
      app: app(part.app, needs(part, parts, connections)),
      ui: platform && ui_by_platform[platform],
      ui_by_platform: ui_by_platform |> Enum.reject(fn {_platform, ui} -> is_nil(ui) end) |> Map.new(),
      catalogs: catalogs_of(part, parts)
    }
  end

  def from_part(%Part{}, _parts, _connections), do: nil

  @doc """
  `product` as a QA pass drives it on `platform`: that platform, and its `ui` there. A product on
  one platform is itself on it; on a platform it does not run on it has no `ui`.
  """
  @spec get_on_platform(t(), Part.platform() | nil) :: t()
  def get_on_platform(%__MODULE__{} = product, nil), do: product
  def get_on_platform(%__MODULE__{platform: platform} = product, platform), do: product
  def get_on_platform(%__MODULE__{} = product, platform), do: %{product | platform: platform, ui: Map.get(product.ui_by_platform, platform)}

  defp sole_platform(%Part{platforms: [platform]}), do: platform
  defp sole_platform(%Part{}), do: nil

  defp product_kind(%Part{kind: :client, platforms: []}), do: :cli
  defp product_kind(%Part{kind: :client}), do: :frontend
  defp product_kind(%Part{kind: kind}), do: Map.fetch!(@product_kinds, kind)

  defp needs(%Part{id: id}, parts, connections) do
    with_app = for %Part{app: %{}, id: app_id} <- parts, into: MapSet.new(), do: app_id
    for %{from: ^id, to: to} <- connections, MapSet.member?(with_app, to), uniq: true, do: to
  end

  # The part's `app_id` back as the target key its platform's adapter reads.
  defp with_app_id(%{"app_id" => app_id} = ui, platform) do
    key = Map.get(@app_id_targets, platform, "bundle_id")
    ui |> Map.delete("app_id") |> Map.update("target", %{key => app_id}, &Map.put(&1, key, app_id))
  end

  defp with_app_id(ui, _platform), do: ui

  defp catalogs_of(%Part{kind: :catalog}, _parts), do: []
  defp catalogs_of(%Part{catalog: %{} = own}, _parts), do: [catalog(own, nil)]

  defp catalogs_of(%Part{} = part, parts) do
    shown = MapSet.new([part.id | used(part, Map.new(parts, &{&1.id, &1}), [])])

    for %Part{kind: :catalog, catalog: %{} = opening} = catalog <- parts,
        Enum.any?(catalog.catalogs, &MapSet.member?(shown, &1)),
        platforms_meet?(catalog, part),
        do: catalog(opening, catalog.id)
  end

  # Every part `part` uses, at any depth; `seen` are the parts on the way to it.
  defp used(%Part{uses: uses}, by_id, seen) do
    for id <- uses, id not in seen, %Part{} = used_part <- [Map.get(by_id, id)], reached <- [id | used(used_part, by_id, [id | seen])], do: reached
  end

  defp platforms_meet?(%Part{platforms: []}, _part), do: true
  defp platforms_meet?(_catalog, %Part{platforms: []}), do: true
  defp platforms_meet?(%Part{platforms: ours}, %Part{platforms: theirs}), do: Enum.any?(ours, &(&1 in theirs))

  defp app(nil, _needs), do: nil

  defp app(%{} = app, needs) do
    %App{
      host: host(app["host"]),
      prepare: app["prepare"] || [],
      start: app["start"],
      foreground: app["foreground"] == true,
      ready: app["ready"],
      stop: app["stop"],
      env: app["env"] || %{},
      secrets: app["secrets"] || [],
      services: app["services"] || [],
      needs: needs,
      builds: Enum.map(app["builds"] || [], &%{name: &1["name"], run: &1["run"], artifact: &1["artifact"], store: Map.take(&1, ~w(artifact inputs input_env keep))}),
      requires: app["requires"] || []
    }
  end

  defp host("macos"), do: :macos
  defp host("linux"), do: :linux
  defp host(nil), do: nil

  # A web product reads `data-testid` unless it names another; only web has the key at all.
  defp ui(nil, :web), do: ui(%{}, :web)
  defp ui(nil, _platform), do: nil

  defp ui(%{} = ui, platform) do
    target = for {key, value} <- ui["target"] || %{}, into: %{}, do: {Map.fetch!(@targets, key), value}

    %Ui{
      adapter: ui["adapter"],
      version: ui["version"],
      target: with_test_id_attribute(target, platform),
      launch_settings: Map.new(ui["launch_settings"] || %{}, fn {name, setting} -> {name, launch_setting(setting)} end),
      window_sizes: Map.new(ui["window_sizes"] || %{}, fn {name, %{"width" => width, "height" => height}} -> {name, {width, height}} end),
      window_sizes_order: ui["window_sizes_order"] || [],
      places: Map.new(ui["places"] || %{}, fn {name, place} -> {name, Places.from_document(name, place)} end),
      places_opened_by: ui["places_opened_by"] || []
    }
  end

  defp launch_setting(setting) do
    %{
      description: setting["description"],
      values: setting["values"] && Map.new(setting["values"], fn {value, effect} -> {value, launch_effect(effect)} end),
      pattern: setting["pattern"],
      directory: setting["directory"],
      effect: setting["effect"] && launch_effect(setting["effect"])
    }
  end

  defp launch_effect(effect),
    do: %{env: effect["env"] || %{}, arguments: effect["arguments"] || [], route: effect["route"], local_storage: effect["local_storage"] || %{}}

  defp with_test_id_attribute(target, :web), do: Map.put_new(target, :test_id_attribute, @default_test_id_attribute)
  defp with_test_id_attribute(target, _platform), do: target

  defp catalog(%{"kind" => kind} = catalog, drawn_by) do
    %Catalog{
      kind: Map.fetch!(@catalog_kinds, kind),
      product: drawn_by,
      url_template: catalog["url_template"],
      launch_args: catalog["launch_args"] || [],
      draw_args: catalog["draw_args"] || []
    }
  end
end
