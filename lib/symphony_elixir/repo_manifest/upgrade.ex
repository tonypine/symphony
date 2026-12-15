defmodule SymphonyElixir.RepoManifest.Upgrade do
  @moduledoc """
  Makes an older repo manifest a current one, in memory: nothing is written to the repository,
  whose file keeps its version until a person moves it. A v5 manifest becomes a v6 one
  (`v5_to_v6/2`), and a v6 one a v7 one (`v6_to_v7/1`).

  v5 to v6:

  - The top-level `qa` (the whole app running) moves under the product it starts, as its `app`: the
    first `backend` product, else the first `frontend` one. Its `host` stays the app's (`app.host`).
    A `qa` with no such product has nowhere to go, and the manifest is invalid.
  - The v5 end-to-end tests (`macos/Tests/window-tests.json` at the same commit, which v6 drops) become one
    end-to-end suite, `e2e: {tool: xcuitest, run, needs: [desktop]}`, on the first `macos` frontend
    product: `run` is the first test's `xcodebuild test` line with every test's `-only-testing`
    target, so the suite runs them all. A test marked `off` is left out, and each test's `covers`
    is dropped: the suite runs whole when a change touches the product.

  v6 to v7 (the architecture map):

  - Each product becomes a part, its id the product's name in dash-case (`Symphony.app` is
    `symphony-app`; a second product of the same id gets `-2`). frontend is a `client`, backend a
    `service`, cli a `client` with no platform, library a `library`; a product another product's
    `catalog.product` names is a `catalog` that `catalogs` those products, and takes the naming
    product's catalog (its launch and draw arguments). Its `platform` is its `platforms`, its `path`
    its `paths`, its `build` and `artifact` its one `build`; `roles`, `port` and `app_ids` go.
  - A product's `ui` is keyed by its platform (the adapter's platform for a product with none), and
    its target's `bundle_id`, `app_package` or `base_url` is the platform's `app_id`.
  - `app.needs` become connections from the part to each part it needs, with no protocol.
  - A product's `e2e` becomes the scenario `<part id>-e2e`, covering the part, run from the
    product's path (`dir`).
  - `ci[].products` and `services[].required_by[].products` become `parts`, by id; a name no
    product has is dropped, as v6 never read it.

  The result carries `upgraded_from` (5 or 6): the map rules that need what an older manifest never
  said (delivery, protocols, the tree's ownership) are not applied to it
  (`SymphonyElixir.RepoManifest.MapRules`). The caller checks it against the current schema
  (`SymphonyElixir.RepoManifest`).
  """

  @v5_e2e_tests_path "macos/Tests/window-tests.json"
  @only_testing "-only-testing"

  @doc "Where a v5 repository declares its end-to-end tests, which the upgrade reads at the manifest's commit."
  @spec v5_e2e_tests_path() :: String.t()
  def v5_e2e_tests_path, do: @v5_e2e_tests_path

  @doc """
  The v6 manifest a v5 one (`raw`, as YAML decodes it) is, with its end-to-end tests (`e2e_tests`,
  `macos/Tests/window-tests.json` as JSON decodes it, nil when the commit has none) as a product's
  end-to-end suite (see the moduledoc).
  """
  @spec v5_to_v6(map(), map() | nil) :: {:ok, map()} | {:error, {:invalid, [String.t()]}}
  def v5_to_v6(%{} = raw, e2e_tests) do
    with {:ok, document} <- move_qa(Map.put(raw, "version", 6)),
         {:ok, suite} <- suite(e2e_tests) do
      put_suite(document, suite)
    end
  end

  defp move_qa(%{"qa" => qa} = document) do
    {_qa, document} = Map.pop(document, "qa")
    products = Map.get(document, "products", [])

    case index_of(products, "backend") || index_of(products, "frontend") do
      nil ->
        invalid("#/qa: a v6 manifest keeps the app running under the product it starts (products[].app), and this manifest has no backend or frontend product to move it to")

      index ->
        {:ok, Map.put(document, "products", List.update_at(products, index, &Map.put(&1, "app", qa)))}
    end
  end

  defp move_qa(document), do: {:ok, document}

  defp index_of(products, kind), do: Enum.find_index(products, &(is_map(&1) and &1["kind"] == kind))

  # The one `xcodebuild test` line that runs every test that is on; nil when none is.
  defp suite(nil), do: {:ok, nil}

  defp suite(%{"tests" => tests}) when is_list(tests) do
    if Enum.all?(tests, &(is_map(&1) and is_binary(&1["run"]))) do
      case Enum.reject(tests, &is_binary(&1["off"])) do
        [] -> {:ok, nil}
        [first | _rest] = on -> {:ok, run_line(first["run"], on)}
      end
    else
      invalid("#{@v5_e2e_tests_path}: every test needs a `run` line")
    end
  end

  defp suite(_e2e_tests), do: invalid("#{@v5_e2e_tests_path} has no `tests` list")

  defp run_line(first_run, tests) do
    targets = tests |> Enum.flat_map(&only_testing(OptionParser.split(&1["run"]))) |> Enum.uniq()
    Enum.join(without_only_testing(OptionParser.split(first_run)) ++ targets, " ")
  end

  # Every `-only-testing` of a line, as one word each (`-only-testing:Target/Class`).
  defp only_testing([@only_testing, target | rest]), do: ["#{@only_testing}:#{target}" | only_testing(rest)]
  defp only_testing([@only_testing <> ":" <> _target = word | rest]), do: [word | only_testing(rest)]
  defp only_testing([_word | rest]), do: only_testing(rest)
  defp only_testing([]), do: []

  defp without_only_testing([@only_testing, _target | rest]), do: without_only_testing(rest)
  defp without_only_testing([@only_testing <> ":" <> _target | rest]), do: without_only_testing(rest)
  defp without_only_testing([word | rest]), do: [word | without_only_testing(rest)]
  defp without_only_testing([]), do: []

  defp put_suite(document, nil), do: {:ok, document}

  defp put_suite(document, run) do
    products = Map.get(document, "products", [])

    case Enum.find_index(products, &(is_map(&1) and &1["kind"] == "frontend" and &1["platform"] == "macos")) do
      nil ->
        invalid("#{@v5_e2e_tests_path}: a v6 manifest keeps the end-to-end tests as a macOS app's end-to-end suite (products[].e2e), and this manifest has no macos frontend product")

      index ->
        suite = %{"tool" => "xcuitest", "run" => run, "needs" => ["desktop"], "source" => @v5_e2e_tests_path}
        {:ok, Map.put(document, "products", List.update_at(products, index, &Map.put(&1, "e2e", suite)))}
    end
  end

  @doc """
  The v7 manifest a v6 one (`raw`, as YAML decodes it or as `v5_to_v6/2` made it) is (see the
  moduledoc), marked `upgraded_from` the version of the file (`upgraded_from`).
  """
  @spec v6_to_v7(map(), 5 | 6) :: {:ok, map()} | {:error, {:invalid, [String.t()]}}
  def v6_to_v7(%{} = raw, upgraded_from \\ 6) do
    {products, document} = Map.pop(raw, "products", [])
    products = Enum.filter(List.wrap(products), &is_map/1)
    ids = part_ids(products)

    catalog_names =
      for %{"name" => name, "catalog" => %{"product" => drawer}} <- products, drawer not in [nil, name], into: %{}, do: {name, drawer}

    drawn = for %{"name" => name, "catalog" => %{"product" => drawer} = catalog} <- Enum.reverse(products), drawer not in [nil, name], into: %{}, do: {drawer, Map.delete(catalog, "product")}

    with {:ok, parts} <- convert_products(products, ids, {catalog_names, drawn}) do
      document
      |> Map.merge(%{"version" => 7, "upgraded_from" => upgraded_from, "parts" => parts})
      |> put_list("connections", connections(products, ids))
      |> put_list("scenarios", scenarios(products, ids))
      |> Map.update("ci", nil, &convert_ci(&1, ids))
      |> Map.update("services", nil, &convert_services(&1, ids))
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()
      |> then(&{:ok, &1})
    end
  end

  # Each product's id, by its name: the name in dash-case, made unique with `-2`, `-3`, … in order.
  defp part_ids(products) do
    {ids, _taken} =
      Enum.reduce(products, {%{}, MapSet.new()}, fn product, {ids, taken} ->
        base = dash_case(product["name"])
        id = Enum.find([base | Enum.map(2..(length(products) + 1), &"#{base}-#{&1}")], &(not MapSet.member?(taken, &1)))
        {Map.put_new(ids, product["name"], id), MapSet.put(taken, id)}
      end)

    ids
  end

  @doc "A name in dash-case, as a part's id: `Symphony.app` is `symphony-app`, `SymphonyGallery` `symphony-gallery`."
  @spec dash_case(term()) :: String.t()
  def dash_case(name) when is_binary(name) do
    name
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1-\\2")
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "part"
      id -> id
    end
  end

  def dash_case(_name), do: "part"

  defp convert_products(products, ids, catalogs) do
    Enum.reduce_while(products, {:ok, []}, fn product, {:ok, parts} ->
      case convert_product(product, ids, catalogs) do
        {:ok, part} -> {:cont, {:ok, parts ++ [part]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @product_kinds %{"frontend" => "client", "backend" => "service", "cli" => "client", "library" => "library"}

  defp convert_product(product, ids, {catalog_names, drawn}) do
    id = Map.fetch!(ids, product["name"])
    drawn_for = for {named_by, drawer} <- catalog_names, drawer == product["name"], Map.has_key?(ids, named_by), do: Map.fetch!(ids, named_by)

    with {:ok, ui} <- convert_ui(product["ui"], product) do
      %{
        "id" => id,
        "kind" => if(drawn_for == [], do: Map.get(@product_kinds, product["kind"], "library"), else: "catalog"),
        "platforms" => product["platform"] && [product["platform"]],
        "paths" => product["path"] && [product["path"]],
        "build" => product["build"] && [Map.reject(%{"run" => product["build"], "artifact" => product["artifact"], "platform" => product["platform"]}, &is_nil(elem(&1, 1)))],
        "source" => product["source"],
        "app" => product["app"] && Map.delete(product["app"], "needs"),
        "ui" => ui,
        "catalogs" => if(drawn_for != [], do: Enum.sort(drawn_for)),
        "catalog" => catalog_opening(product, catalog_names, drawn)
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> then(&{:ok, &1})
    end
  end

  # A catalog takes the catalog of the product that names it (the first in order); a product whose
  # catalog another product draws gives it up; one that draws its own keeps it.
  defp catalog_opening(product, catalog_names, drawn) do
    cond do
      Map.has_key?(drawn, product["name"]) -> Map.fetch!(drawn, product["name"])
      Map.has_key?(catalog_names, product["name"]) -> nil
      true -> product["catalog"] && Map.delete(product["catalog"], "product")
    end
  end

  @adapter_platforms %{"web-playwright" => "web", "macos-appium" => "macos", "android-appium" => "android"}
  @app_id_keys ~w(bundle_id app_package base_url)

  defp convert_ui(nil, _product), do: {:ok, nil}

  defp convert_ui(%{} = ui, product) do
    case product["platform"] || Map.get(@adapter_platforms, ui["adapter"]) do
      nil ->
        invalid("#/products (#{product["name"]}): a v7 manifest keys a part's ui by platform, and this product names neither a platform nor a UI adapter")

      platform ->
        target = Map.get(ui, "target", %{})
        app_id = Enum.find_value(@app_id_keys, &target[&1])

        entry =
          ui
          |> Map.put("target", Map.drop(target, @app_id_keys))
          |> Map.reject(fn {key, value} -> key == "target" and value == %{} end)
          |> then(&if(app_id, do: Map.put(&1, "app_id", app_id), else: &1))

        {:ok, %{platform => entry}}
    end
  end

  defp connections(products, ids) do
    for %{"name" => name, "app" => %{"needs" => needs}} <- products, is_list(needs), need <- needs, Map.has_key?(ids, need) do
      %{"from" => Map.fetch!(ids, name), "to" => Map.fetch!(ids, need)}
    end
  end

  defp scenarios(products, ids) do
    for %{"name" => name, "e2e" => %{} = e2e} = product <- products do
      id = Map.fetch!(ids, name)

      %{
        "id" => id <> "-e2e",
        "covers" => [id],
        "run" => e2e["run"],
        "tool" => e2e["tool"],
        "dir" => if(product["path"] not in [nil, "."], do: product["path"]),
        "needs" => e2e["needs"],
        "test_files" => e2e["test_files"],
        "source" => e2e["source"] || product["source"]
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
    end
  end

  defp convert_ci(checks, ids) when is_list(checks) do
    Enum.map(checks, fn
      %{"products" => names} = check when is_list(names) -> check |> Map.delete("products") |> Map.put("parts", named_ids(names, ids))
      check -> check
    end)
  end

  defp convert_ci(checks, _ids), do: checks

  defp convert_services(services, ids) when is_list(services) do
    Enum.map(services, fn
      %{"required_by" => needs} = service when is_list(needs) ->
        Map.put(service, "required_by", Enum.map(needs, &convert_need(&1, ids)))

      service ->
        service
    end)
  end

  defp convert_services(services, _ids), do: services

  defp convert_need(%{"products" => names} = need, ids) when is_list(names), do: need |> Map.delete("products") |> Map.put("parts", named_ids(names, ids))
  defp convert_need(need, _ids), do: need

  defp named_ids(names, ids), do: for(name <- names, Map.has_key?(ids, name), do: Map.fetch!(ids, name))

  defp put_list(document, _key, []), do: document
  defp put_list(document, key, list), do: Map.put(document, key, list)

  defp invalid(problem), do: {:error, {:invalid, [problem]}}
end
