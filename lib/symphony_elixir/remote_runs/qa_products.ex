defmodule SymphonyElixir.RemoteRuns.QaProducts do
  @moduledoc """
  The products a QA run on a host drives, as its prompt names them: each product of the repository's
  manifest with an app environment (`products[].app`), the UI adapter that drives it (the one its
  manifest names, `ui.adapter`, else its platform's default, `SymphonyElixir.UiDriver.Registry`), the
  tools that adapter declares `limited` or `unsupported` in its `capabilities.json`
  (`SymphonyElixir.UiDriver.Capabilities.gaps/1`), what the app writes in the QA root it declares
  (`ui.target.qa_root`: its element report for `ui_look`'s `app_report`, its request logs for
  `ui_requests`), and its catalog (`products[].catalog`), where `ui_catalog_list` lists the
  components and `ui_open {component, state}` opens one.

  The adapters' `capabilities.json` are embedded when Symphony is built, as the registry is: the
  gaps a prompt names are the ones of the adapters this build runs.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.UiDriver.{Adapter, Capabilities, Registry}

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
  The prompt's section on the products of `manifest` a QA run drives: one entry per product with an
  app environment, naming its adapter, the adapter's gaps and its catalog. Empty when the manifest has
  no such product.
  """
  @spec prompt_section(RepoManifest.t()) :: String.t()
  def prompt_section(%RepoManifest{products: products}) do
    case Enum.filter(products, &match?(%Product{app: %Product.App{}}, &1)) do
      [] ->
        ""

      app_products ->
        """
        ## The products this pass drives

        A gap listed here is a tool the product's adapter does not offer, or offers only within the
        limit named: plan around it, and report it as a gap, never a finding.

        #{Enum.map_join(app_products, "\n", &product_entry/1)}
        """
    end
  end

  defp product_entry(%Product{name: name} = product) do
    case adapter_name(product) do
      nil -> "- **#{name}**: no UI adapter drives it; start it with `ui_start_app` and use it as its other products do.\n"
      adapter -> "- **#{name}**, driven by `#{adapter}`:\n" <> gap_lines(gaps(adapter)) <> qa_root_line(product.ui) <> catalog_line(product.catalog)
    end
  end

  defp gap_lines([]), do: "  - Gaps: none.\n"
  defp gap_lines(gaps), do: Enum.map_join(gaps, "", &"  - Gap: `#{&1.tool}` #{&1.status}: #{&1.reason}\n")

  # What the app writes in its QA root, which the gaps' limits name: only for a product that declares one.
  defp qa_root_line(%Product.Ui{target: %{qa_root: %{} = qa_root}}) do
    written =
      [{"element_report", "its element report (`ui_look` `app_report`)"}, {"request_logs", "its request logs (`ui_requests`)"}]
      |> Enum.filter(fn {part, _text} -> Map.has_key?(qa_root, part) end)
      |> Enum.map(fn {_part, text} -> text end)

    case written do
      [] -> ""
      parts -> "  - QA root: the app writes #{Enum.join(parts, " and ")}.\n"
    end
  end

  defp qa_root_line(_ui), do: ""

  defp catalog_line(nil), do: "  - Catalog: none.\n"

  defp catalog_line(%Product.Catalog{kind: kind, product: product}) do
    drawn_by = if is_binary(product), do: ", drawn by #{product}", else: ""
    "  - Catalog: a #{kind}#{drawn_by}. List its components and states with `ui_catalog_list`; open one with `ui_open` `{component, state}`.\n"
  end
end
