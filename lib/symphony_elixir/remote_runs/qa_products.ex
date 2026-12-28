defmodule SymphonyElixir.RemoteRuns.QaProducts do
  @moduledoc """
  The products a QA run on a host drives, as its prompt names them: each product of the repository's
  manifest with an app environment (its part's `app`), the UI adapter that drives it (the one its
  manifest names, `ui.adapter`, else its platform's default, `SymphonyElixir.UiDriver.Registry`), the
  tools that adapter declares `limited` or `unsupported` in its `capabilities.json`
  (`SymphonyElixir.UiDriver.Capabilities.gaps/1`) less those the product's own QA root lifts, and
  its catalog (a catalog part's `catalog`, or its own), where `ui_catalog_list` lists the components and
  `ui_open {component, state}` opens one.

  An adapter declares `ui_look.app_report` and `ui_requests` `limited` when they read what the app
  writes in its QA root: that is the case of a product that declares none. A product whose
  `ui.target.qa_root` names its `element_report` has `ui_look.app_report`, and one that names its
  `request_logs` has `ui_requests`, so neither is a gap of that product's. A tool the adapter
  declares `unsupported` stays a gap whatever the product declares.

  The adapters' `capabilities.json` are embedded when Symphony is built, as the registry is: the
  gaps a prompt names are the ones of the adapters this build runs.
  """

  alias SymphonyElixir.QaAgent.PlanFacts
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{LaunchSettings, Product, WindowSizes}
  alias SymphonyElixir.Runner.UiTools
  alias SymphonyElixir.ToolNames
  alias SymphonyElixir.UiDriver.{Adapter, Capabilities, Registry}

  # The tool each part of a product's QA root serves (priv/ui_driver/protocol.schema.json, app_target.qa_root).
  @qa_root_tools %{"element_report" => "ui_look.app_report", "request_logs" => "ui_requests"}

  @adapters_root Path.expand("../../../adapters", __DIR__)
  @capability_documents (for name <- Map.keys(Registry.parse!(File.read!(Path.join(@adapters_root, "registry.yml")))), into: %{} do
                           path = Adapter.capabilities_path(Path.join(@adapters_root, name))
                           @external_resource path
                           {name, path |> File.read!() |> Jason.decode!()}
                         end)

  @doc "The UI adapter that drives `product`: its manifest's `ui.adapter`, else its platform's default; nil for none."
  @spec adapter_name(Product.t()) :: String.t() | nil
  def adapter_name(%Product{ui: %Product.Ui{adapter: adapter}}) when is_binary(adapter), do: adapter

  def adapter_name(%Product{platform: platform}) when is_atom(platform) and not is_nil(platform) do
    case Registry.default_for(Atom.to_string(platform)) do
      {:ok, %{name: adapter}} -> adapter
      _none -> nil
    end
  end

  def adapter_name(_product), do: nil

  @web_adapter "web-playwright"

  @doc "The UI adapter that drives a web product, the one a coding run may use to look at its pages."
  @spec web_adapter() :: String.t()
  def web_adapter, do: @web_adapter

  @doc """
  The products of `manifest` a coding run may look at: those with an app environment that the web
  adapter drives (`adapter_name/1` is `#{@web_adapter}`). A desktop or Android app is never one.
  """
  @spec web_products(RepoManifest.t()) :: [Product.t()]
  def web_products(%RepoManifest{products: products}),
    do: Enum.filter(products, &(match?(%Product{app: %Product.App{}}, &1) and adapter_name(&1) == @web_adapter))

  @doc "The gaps of the adapter `name` as this build embeds it; none for an adapter it does not know."
  @spec gaps(String.t()) :: [Capabilities.gap()]
  def gaps(name) do
    with %{} = document <- Map.get(@capability_documents, name),
         {:ok, capabilities} <- Capabilities.parse(document) do
      Capabilities.gaps(capabilities)
    else
      _unknown -> []
    end
  end

  @doc """
  The UI tools a QA session has on `platform`: the runner's, less those the platform's own adapter declares
  `unsupported`. Empty for a platform no adapter drives.
  """
  @spec tools_on(atom()) :: [String.t()]
  def tools_on(platform) do
    case Registry.default_for(Atom.to_string(platform)) do
      {:ok, %{name: adapter}} ->
        unsupported = for %{tool: tool, status: :unsupported} <- gaps(adapter), do: tool
        UiTools.tool_names() -- unsupported

      {:error, :unknown_adapter} ->
        []
    end
  end

  @doc """
  The prompt's section on the products of `manifest` a QA run drives: one entry per product with an
  app environment that is no catalog (a catalog is reached through the app that shows its
  components, never driven itself), naming its adapter, the adapter's gaps and its catalog. Empty
  when the manifest has no such product.
  """
  @spec prompt_section(RepoManifest.t()) :: String.t()
  def prompt_section(%RepoManifest{products: products} = manifest) do
    case Enum.filter(products, &match?(%Product{app: %Product.App{}, kind: kind} when kind != :catalog, &1)) do
      [] ->
        ""

      app_products ->
        """
        ## The products this pass drives

        A gap listed here is a tool the product's adapter does not offer, or offers only within the
        limit named: plan around it, and report it as a gap, never a finding.

        #{Enum.map_join(app_products, "\n", &product_entry(&1, UiTools.catalog_needs_no_app?(manifest, &1.name)))}
        """
    end
  end

  @doc """
  What `ui_start_app` takes for each web product of `manifest` that is no catalog, for a coding run's prompt: the
  sizes of its window, its launch settings and an example call. A QA run's prompt says it in `prompt_section/1`.
  Empty when there is none.
  """
  @spec opening_section(RepoManifest.t()) :: String.t()
  def opening_section(%RepoManifest{} = manifest) do
    case Enum.reject(web_products(manifest), &(&1.kind == :catalog)) do
      [] ->
        ""

      products ->
        """
        What `{{tool:ui_start_app}}` takes for each product (`{{tool:ui_places}}` says it too, as your workspace's manifest has it now):

        #{Enum.map_join(products, "\n", &("- **#{&1.name}**:\n" <> opening_lines(&1) <> example_line(&1)))}
        """
    end
  end

  defp example_line(product), do: "  - For example `{{tool:ui_start_app}}` `#{product |> UiTools.opening_example() |> Jason.encode!()}`.\n"

  defp product_entry(%Product{name: name} = product, catalog_alone?) do
    case adapter_name(product) do
      nil -> "- **#{name}**: no UI adapter drives it; start it with `{{tool:ui_start_app}}` and use it as its other products do.\n"
      adapter -> "- **#{name}**, driven by `#{adapter}`:\n" <> driven_lines(product, product_gaps(gaps(adapter), product), catalog_alone?)
    end
  end

  defp driven_lines(product, gaps, catalog_alone?) do
    alone = if catalog_alone?, do: "    The tools start the catalog themselves: list and draw it, or open an entry, with no app started.\n", else: ""
    opening_lines(product) <> environment_line(product) <> gap_lines(gaps) <> catalog_lines(product.catalogs) <> alone
  end

  defp opening_lines(product), do: window_line(product) <> settings_lines(product)

  # What `ui_start_app`'s `window` may be, for a product with a window of its own.
  defp window_line(product) do
    if WindowSizes.window?(product), do: "  - `window`, the size it opens at, always named: #{WindowSizes.choices(product)}\n", else: ""
  end

  # What `ui_start_app`'s `settings` may name: what the product declares, and nothing else.
  defp settings_lines(product) do
    case LaunchSettings.describe(product) do
      [] -> "  - Launch settings: none. Start it without `settings`.\n"
      lines -> "  - Launch settings, the only ones `settings` takes#{appearance_named(product)}:\n" <> Enum.map_join(lines, "", &"    - #{&1}\n")
    end
  end

  defp appearance_named(product), do: if(LaunchSettings.appearance?(product), do: ", with `appearance` always named", else: "")

  # What a verdict's step walked on the product names as its `environment`.
  defp environment_line(product), do: "  - `environment` of a verdict's step walked on it: #{product |> LaunchSettings.settings() |> PlanFacts.environment()}.\n"

  defp gap_lines([]), do: "  - Gaps: none.\n"
  defp gap_lines(gaps), do: Enum.map_join(gaps, "", &"  - Gap: `#{gap_tool_marker(&1.tool)}` #{&1.status}: #{&1.reason}\n")

  # A gap's tool as the prompt names a tool (its marker, which the run's harness spells:
  # `SymphonyElixir.ToolNames.fill_markers/2`), with its variant (`ui_look.app_report`) after it.
  defp gap_tool_marker(tool) do
    [name | variant] = String.split(tool, ".", parts: 2)
    Enum.join([ToolNames.marker(name) | variant], ".")
  end

  # The adapter's gaps less the limited ones the product's QA root lifts.
  defp product_gaps(gaps, %Product{ui: %Product.Ui{target: %{qa_root: %{} = qa_root}}}) do
    lifted = for {part, tool} <- @qa_root_tools, Map.has_key?(qa_root, part), do: tool
    Enum.reject(gaps, &(&1.status == :limited and &1.tool in lifted))
  end

  defp product_gaps(gaps, _product), do: gaps

  defp catalog_lines([]), do: "  - Catalog: none.\n"

  defp catalog_lines([%Product.Catalog{kind: kind, product: product}]) do
    drawn_by = if is_binary(product), do: ", drawn by #{product}", else: ""

    "  - Catalog: a #{kind}#{drawn_by}. List its components and states with `{{tool:ui_catalog_list}}`; open one with `{{tool:ui_open}}` `{component, state, window, appearance}` to use it, or have them all drawn in one `{{tool:ui_catalog_draw}}` `{width, entries: [{component, state, appearance}, ...]}` to judge how they look: none has a default. A component is always asked for by its name, never by the catalog's address or its sidebar, and each answer says whether it drew.\n"
  end

  defp catalog_lines(catalogs) do
    "  - Catalogs: " <>
      Enum.map_join(catalogs, ", ", &"a #{&1.kind} drawn by #{&1.product}") <>
      ". Name the one to use (`catalog`) in `{{tool:ui_catalog_list}}`, `{{tool:ui_catalog_draw}}` and `{{tool:ui_open}}` `{component, state, window, appearance}`.\n"
  end
end
