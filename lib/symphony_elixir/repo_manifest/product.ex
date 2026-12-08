defmodule SymphonyElixir.RepoManifest.Product do
  @moduledoc """
  One product of a repo manifest (`products[]`, format v6): what the repository ships, and for QA
  and the End-to-end tests step how its app environment starts (`app`), how the QA tools drive it
  (`ui`), where one component opens in one state (`catalog`) and its end-to-end suite (`e2e`).

  `from_document/1` builds it from the product's validated document. A web product's
  `ui.target.test_id_attribute` is `data-testid` when the manifest leaves it out (a web product
  with no `ui` at all gets one with that alone); macOS reads
  `accessibilityIdentifier` and Android `resource-id`, so no other platform has one. A `ui.adapter`
  left out stays nil: the platform's default is resolved where it is used.
  """

  alias __MODULE__.{App, Catalog, E2e, Ui}

  defmodule App do
    @moduledoc """
    A product's app environment (`products[].app`): how it is prepared, started and known to be up,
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

    @typedoc "One other build of the app: its name, the line that makes it and what it leaves."
    @type build :: %{name: String.t(), run: String.t(), artifact: String.t() | nil}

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
    How the QA tools drive a product (`products[].ui`): its UI adapter (nil: the platform's
    default), the adapter's pinned version and what it opens (`target`).
    """

    defstruct adapter: nil, version: nil, target: %{}

    @typedoc """
    What the adapter opens: a web app's URL, an app's bundle id or package, a web app's test id
    attribute, the app.builds entry the session starts (`build`) and how QA drives the app's own
    updater (`update`: `feed_url_env` and `relaunch_env`).
    """
    @type target :: %{
            optional(:base_url) => String.t(),
            optional(:bundle_id) => String.t(),
            optional(:app_package) => String.t(),
            optional(:test_id_attribute) => String.t(),
            optional(:build) => String.t(),
            optional(:update) => %{String.t() => String.t()}
          }

    @type t :: %__MODULE__{adapter: String.t() | nil, version: String.t() | nil, target: target()}
  end

  defmodule Catalog do
    @moduledoc """
    Where QA opens one component in one state (`products[].catalog`): a Storybook, a gallery app or a
    URL, drawn by this product or another (`product`). A gallery opens an entry with `launch_args`
    and draws one with no window with `draw_args`.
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
  end

  defmodule E2e do
    @moduledoc """
    A product's end-to-end suite (`products[].e2e`): one suite, run whole by the End-to-end tests
    step when a change touches the product. Which of its tests run is the tool's own business,
    never the manifest's. `needs`: `:desktop` runs it as a desktop job of the macOS host,
    `:emulator` on an Android emulator.
    """

    @enforce_keys [:tool, :run]
    defstruct tool: nil, run: nil, needs: []

    @type t :: %__MODULE__{tool: String.t(), run: String.t(), needs: [:desktop | :emulator]}
  end

  @enforce_keys [:name, :kind, :path]
  defstruct name: nil, kind: nil, platform: nil, path: ".", app: nil, ui: nil, catalog: nil, e2e: nil

  @type t :: %__MODULE__{
          name: String.t(),
          kind: :frontend | :backend | :cli | :library,
          platform: :web | :android | :ios | :macos | :windows | :linux | nil,
          path: String.t(),
          app: App.t() | nil,
          ui: Ui.t() | nil,
          catalog: Catalog.t() | nil,
          e2e: E2e.t() | nil
        }

  @default_test_id_attribute "data-testid"
  @kinds Map.new(~w(frontend backend cli library)a, &{Atom.to_string(&1), &1})
  @platforms Map.new(~w(web android ios macos windows linux)a, &{Atom.to_string(&1), &1})
  @catalog_kinds Map.new(~w(storybook gallery url)a, &{Atom.to_string(&1), &1})
  @needs %{"desktop" => :desktop, "emulator" => :emulator}
  @targets Map.new(~w(base_url bundle_id app_package test_id_attribute build update)a, &{Atom.to_string(&1), &1})

  @doc "The test id attribute a web product's markup uses when its manifest names none."
  @spec default_test_id_attribute() :: String.t()
  def default_test_id_attribute, do: @default_test_id_attribute

  @doc "The product a validated `products[]` entry declares."
  @spec from_document(map()) :: t()
  def from_document(%{"name" => name, "kind" => kind} = document) do
    platform = Map.get(@platforms, document["platform"])

    %__MODULE__{
      name: name,
      kind: Map.fetch!(@kinds, kind),
      platform: platform,
      path: document["path"] || ".",
      app: app(document["app"]),
      ui: ui(document["ui"], platform),
      catalog: catalog(document["catalog"]),
      e2e: e2e(document["e2e"])
    }
  end

  defp app(nil), do: nil

  defp app(%{} = app) do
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
      needs: app["needs"] || [],
      builds: Enum.map(app["builds"] || [], &%{name: &1["name"], run: &1["run"], artifact: &1["artifact"]}),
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
    %Ui{adapter: ui["adapter"], version: ui["version"], target: with_test_id_attribute(target, platform)}
  end

  defp with_test_id_attribute(target, :web), do: Map.put_new(target, :test_id_attribute, @default_test_id_attribute)
  defp with_test_id_attribute(target, _platform), do: target

  defp catalog(nil), do: nil

  defp catalog(%{"kind" => kind} = catalog) do
    %Catalog{
      kind: Map.fetch!(@catalog_kinds, kind),
      product: catalog["product"],
      url_template: catalog["url_template"],
      launch_args: catalog["launch_args"] || [],
      draw_args: catalog["draw_args"] || []
    }
  end

  defp e2e(nil), do: nil
  defp e2e(%{"tool" => tool, "run" => run} = e2e), do: %E2e{tool: tool, run: run, needs: Enum.map(e2e["needs"] || [], &Map.fetch!(@needs, &1))}
end
