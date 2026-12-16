defmodule SymphonyElixir.TicketPlan.Opening do
  @moduledoc """
  The window's size and the appearance a plan's check opens its client in (`setting.window`,
  `setting.appearance`). Neither has a default: a check new to the plan names them, from what the
  client declares on the repository's map (`SymphonyElixir.RepoManifest.WindowSizes`, and the
  `appearance` of its `SymphonyElixir.RepoManifest.LaunchSettings`). A client with no window of its
  own (a phone) takes no size, and one that declares no appearance takes none.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{LaunchSettings, Part, Product, WindowSizes}

  @type map_read :: RepoManifest.t() | :unreadable | nil
  # The platforms whose apps have no window of their own, as a check names them.
  @device_platforms ~w(ios android)

  @doc """
  What the checks of `plan` that are not among `kept_ids` leave unnamed, in words for who wrote the
  plan, with what the client declares. A client the map does not hold (or no map) is asked for
  both, except on a phone.
  """
  @spec unnamed(map(), [String.t()], map_read()) :: [String.t()]
  def unnamed(plan, kept_ids, map) do
    for %{id: id, setting: %{} = setting} = check <- plan.checks,
        id not in kept_ids,
        client = client(map, check),
        reason <- [no_window(id, setting, client), no_appearance(id, setting, client)],
        reason,
        do: reason
  end

  @doc "`plan` with each check's window given the name its client declares that size by, when it declares it."
  @spec with_window_names(map(), map_read()) :: map()
  def with_window_names(plan, map), do: %{plan | checks: Enum.map(plan.checks, &with_window_name(&1, map))}

  defp with_window_name(%{setting: %{window: %{width: width, height: height} = window}} = check, map) do
    window = Map.delete(window, :name)

    named =
      with %Product{} = product <- client(map, check), name when is_binary(name) <- WindowSizes.name(product, {width, height}) do
        Map.put(window, :name, name)
      else
        _undeclared -> window
      end

    put_in(check.setting.window, named)
  end

  defp with_window_name(check, _map), do: check

  @doc "What the part's app declares to open in, by platform: `window_sizes` and `appearances`, each left out when it declares none."
  @spec declared(RepoManifest.t(), Part.t()) :: %{optional(:window_sizes) => map(), optional(:appearances) => map()}
  def declared(%RepoManifest{} = map, %Part{id: id, platforms: platforms}) do
    products =
      for platform <- platforms,
          %Product{} = product <- [client(map, %{part: id, platform: Atom.to_string(platform)})],
          do: {platform, product}

    sizes =
      for {platform, product} <- products, (sizes = WindowSizes.declared(product)) != %{}, into: %{} do
        {platform, Map.new(sizes, fn {name, {width, height}} -> {name, %{width: width, height: height}} end)}
      end

    appearances =
      for {platform, product} <- products, (values = appearances(product)) != [], into: %{}, do: {platform, values}

    Map.reject(%{window_sizes: sizes, appearances: appearances}, fn {_key, value} -> value == %{} end)
  end

  # The product the check drives, on its platform; the platform alone when the map does not hold it.
  defp client(%RepoManifest{products: products, parts: parts}, %{part: part} = check) when is_binary(part) do
    platform = with %Part{platforms: platforms} <- Enum.find(parts, &(&1.id == part)), do: Enum.find(platforms, &(Atom.to_string(&1) == Map.get(check, :platform)))

    case Enum.find(products, &(&1.name == part)) do
      %Product{} = product -> Product.get_on_platform(product, platform)
      nil -> {:unknown, Map.get(check, :platform)}
    end
  end

  defp client(_no_map, check), do: {:unknown, Map.get(check, :platform)}

  defp no_window(_id, %{window: %{}}, _client), do: nil
  defp no_window(_id, _setting, {:unknown, platform}) when platform in @device_platforms, do: nil
  defp no_window(id, _setting, {:unknown, _platform}), do: "check #{id} names no `setting.window`, the size its app opens at: give {width, height} in px"

  defp no_window(id, _setting, %Product{} = product) do
    if WindowSizes.window?(product), do: "check #{id} names no `setting.window`, the size its app opens at: #{WindowSizes.choices(product)}"
  end

  defp no_appearance(_id, %{appearance: appearance}, _client) when is_binary(appearance), do: nil
  defp no_appearance(_id, _setting, {:unknown, platform}) when platform in @device_platforms, do: nil
  defp no_appearance(id, _setting, {:unknown, _platform}), do: "check #{id} names no `setting.appearance`: `light` or `dark`"

  defp no_appearance(id, _setting, %Product{name: name} = product) do
    case appearances(product) do
      [] -> nil
      values -> "check #{id} names no `setting.appearance`: #{name} declares #{Enum.map_join(values, ", ", &"`#{&1}`")}"
    end
  end

  defp appearances(product) do
    if Map.has_key?(LaunchSettings.settings(product), "appearance"), do: LaunchSettings.values(product, "appearance"), else: []
  end
end
