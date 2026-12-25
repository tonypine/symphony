defmodule SymphonyElixir.TicketPlan.Opening do
  @moduledoc """
  The place a plan's check starts from (`setting.place`), and the window's size and the appearance it
  opens its client in (`setting.window`, `setting.appearance`).

  A client that declares places on the repository's map (`SymphonyElixir.RepoManifest.Places`) is put on
  one by Symphony before the check is walked: the check names it, with its params, from the ones there
  are (`unknown_starts/4`).

  The size and the appearance are its own words. Neither has a default: a check new to the plan names them, from what the
  client declares on the repository's map (`SymphonyElixir.RepoManifest.WindowSizes`, and the
  `appearance` of its `SymphonyElixir.RepoManifest.LaunchSettings`). A client with no window of its
  own (a phone) takes no size, and one that declares no appearance takes none.
  """

  alias SymphonyElixir.{CheckType, RepoManifest}
  alias SymphonyElixir.RepoManifest.{LaunchSettings, Part, Places, Product, Reach, WindowSizes}

  @type map_read :: RepoManifest.t() | :unreadable | nil
  @typedoc "The app a check opens, or the platform alone when no map says more of it."
  @type client :: Product.t() | {:unknown, String.t() | nil}
  # The platforms whose apps have no window of their own, as a check names them.
  @device_platforms ~w(ios android)

  @doc """
  What `checks` leave unnamed that their app has, in words for who writes the plan, with what the
  app declares: the one rule a plan is written by (`SymphonyElixir.TicketPlan`) and QA opens an app
  by (`SymphonyElixir.Runner.QaTarget`). A check opens its app as its `setting` says; one with no
  `setting`, in what the first check of the same app names. `clients` answers the apps a check is
  judged on, and a check of `kept_ids` is asked for nothing.
  """
  @spec unnamed([map()], [String.t()], (map() -> [client()])) :: [String.t()]
  def unnamed(checks, kept_ids, clients) do
    reasons =
      for check <- checks, check.id not in kept_ids, client <- clients.(check), key <- left_to_app(opening(check, client, checks, clients), client) do
        {{check.id, key}, "check #{check.id} names no `setting.#{key}`#{choices(key, client)}"}
      end

    reasons |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end

  defp opening(%{setting: %{} = setting}, _client, _checks, _clients), do: setting

  defp opening(_check, client, checks, clients) do
    named = for %{setting: %{} = setting} = check <- checks, client in clients.(check), do: setting
    Map.new([:window, :appearance], fn key -> {key, Enum.find_value(named, & &1[key])} end)
  end

  @doc """
  What `checks` start from that their app does not have, in words for who writes the plan, with the
  ones it does: a place or a param the client does not declare, no place at all of a client that
  declares some, and a fixture folder that is not in the repository (`folders` lists a directory's on
  the base branch, nil when it cannot) and that the check does not say the change adds (`walked_on`). A
  check of `kept_ids` may go without a place, as it was written before its client had any, and so may a
  design check.
  """
  @spec unknown_starts([map()], [String.t()], (map() -> [client()]), (String.t() -> [String.t()] | nil)) :: [String.t()]
  def unknown_starts(checks, kept_ids, clients, folders) do
    for %{setting: %{} = setting} = check <- checks,
        %Product{} = product <- clients.(check),
        unknown = unknown_place(check, setting, product, kept_ids),
        reason <- unknown ++ unknown_fixture(check, setting, product, kept_ids, folders),
        uniq: true,
        do: reason
  end

  defp unknown_place(check, %{place: %{name: name} = place}, product, _kept_ids) do
    case Places.resolve(product, name, Map.get(place, :params)) do
      {:ok, %{place: place}} -> conflict(check, place, product)
      {:error, reason} -> ["check #{check.id}'s `setting.place`: #{reason}"]
    end
  end

  # The design check opens each screen it judges by itself: it starts from none.
  defp unknown_place(%{type: "design_match"}, _setting, _product, _kept_ids), do: []

  defp unknown_place(check, _setting, product, kept_ids) do
    places = Places.declared(product)

    if places == %{} or check.id in kept_ids,
      do: [],
      else: ["check #{check.id} names no `setting.place`, where it starts: one of #{Enum.join(Places.describe_all(places), "; ")}"]
  end

  defp unknown_fixture(check, %{fixture: fixture}, product, kept_ids, folders) when is_binary(fixture) do
    directories = LaunchSettings.directories(product)
    fixture = String.trim_trailing(fixture, "/")

    cond do
      # An app that takes no folder at launch has its data another way: its server seeds it.
      check.id in kept_ids or directories == [] or fixture in directories -> []
      directory = Enum.find(directories, &(Path.dirname(fixture) == &1)) -> if added?(check, fixture), do: [], else: missing_folder(check, fixture, folders.(directory))
      true -> ["check #{check.id}'s `setting.fixture` #{fixture} is not a folder #{product.name} can be started on: those are in #{Enum.join(directories, ", ")}"]
    end
  end

  defp unknown_fixture(_check, _setting, _product, _kept_ids, _folders), do: []

  defp missing_folder(_check, _fixture, nil), do: []

  defp missing_folder(check, fixture, folders) do
    if Path.basename(fixture) in folders,
      do: [],
      else: [
        "check #{check.id}'s `setting.fixture` #{fixture} is not in the repository, and its `walked_on` does not say the change adds it: #{Path.dirname(fixture)} holds #{Enum.join(folders, ", ")}"
      ]
  end

  # The change adds the folder, or a file in it.
  defp added?(check, fixture) do
    Enum.any?(Map.get(check, :walked_on) || [], &(&1.holds == "added" and (String.trim_trailing(&1.path, "/") == fixture or String.starts_with?(&1.path, fixture <> "/"))))
  end

  @doc """
  What `opening` (a check's setting, a pass's target) names no value for that the client has. Where
  Symphony itself opens the app with none named, the app decides it, as when a person opens it.
  """
  @spec left_to_app(map(), client() | nil) :: [:window | :appearance]
  def left_to_app(opening, client), do: for(key <- [:window, :appearance], is_nil(opening[key]), has?(key, client), do: key)

  @doc """
  The apps a check of `plan` is judged on, read from the repository's map: the one it drives, on its
  platform, or, for a design's, which names no `part`, every client the plan's parts reach, as each
  one's pass judges it. With no map to read, a check that names where it opens is judged on a
  client nothing is known of, and one that does not is left to QA, which reads the app.
  """
  @spec clients(map(), map_read()) :: (map() -> [client()])
  def clients(plan, map) do
    reached = reached(map, Map.get(plan, :parts) || [])

    fn
      %{part: part} = check when is_binary(part) -> known(client(map, check), check)
      check -> if reached == [] or CheckType.walked?(check), do: known({:unknown, Map.get(check, :platform)}, check), else: reached
    end
  end

  defp known({:unknown, _platform}, check) when not is_map_key(check, :setting), do: []
  defp known(client, _check), do: [client]

  defp reached(%RepoManifest{} = map, [_part | _parts] = ids) do
    reached = map |> Reach.trace_parts(ids) |> Map.fetch!(:parts)

    for %Part{id: id, kind: :client, platforms: platforms} <- map.parts, id in reached, platform <- platforms do
      client(map, %{part: id, platform: Atom.to_string(platform)})
    end
  end

  defp reached(_no_map, _parts), do: []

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

  @doc """
  What the part's app declares to open in and on, by platform: `window_sizes` (in the order its manifest
  lists them), `appearances`, `places`
  and `fixture_folders` (the folders whose fixtures it can be started on), each left out when it
  declares none.
  """
  @spec declared(RepoManifest.t(), Part.t()) ::
          %{optional(:window_sizes | :appearances | :places | :fixture_folders) => map()}
  def declared(%RepoManifest{} = map, %Part{id: id, platforms: platforms}) do
    products =
      for platform <- platforms,
          %Product{} = product <- [client(map, %{part: id, platform: Atom.to_string(platform)})],
          do: {platform, product}

    sizes =
      for {platform, product} <- products, (sizes = WindowSizes.list_declared(product)) != [], into: %{} do
        {platform, for({name, {width, height}} <- sizes, do: %{name: name, width: width, height: height})}
      end

    appearances =
      for {platform, product} <- products, (values = LaunchSettings.values(product, "appearance")) != [], into: %{}, do: {platform, values}

    places = for {platform, product} <- products, (places = Places.list(product)) != [], into: %{}, do: {platform, places}

    folders =
      for {platform, product} <- products, (folders = LaunchSettings.directories(product)) != [], into: %{} do
        {platform, folders}
      end

    declared = %{window_sizes: sizes, appearances: appearances, places: places, fixture_folders: folders}
    Map.reject(declared, fn {_key, value} -> value == %{} end)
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

  defp has?(_key, nil), do: false
  defp has?(_key, {:unknown, platform}), do: platform not in @device_platforms
  defp has?(:window, %Product{} = product), do: WindowSizes.window?(product)
  defp has?(:appearance, %Product{} = product), do: LaunchSettings.appearance?(product)

  defp choices(:window, {:unknown, _platform}), do: ", the size its app opens at: give {width, height} in px"
  defp choices(:window, product), do: ", the size its app opens at: #{WindowSizes.choices(product)}"
  defp choices(:appearance, {:unknown, _platform}), do: ": `light` or `dark`"
  defp choices(:appearance, product), do: ": #{LaunchSettings.appearance_choices(product)}"

  defp conflict(check, place, product) do
    why = Places.setting_conflict(place, check.setting, LaunchSettings.settings(product))
    if why, do: ["check #{check.id}'s `setting`: #{why}"], else: []
  end
end
