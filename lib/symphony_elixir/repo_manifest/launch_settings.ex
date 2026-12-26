defmodule SymphonyElixir.RepoManifest.LaunchSettings do
  @moduledoc """
  The settings a QA pass may start a product's app in (its part's `ui.<platform>.launch_settings`): an
  allow-list, so a pass picks only what the manifest declares, never a variable, an argument or a
  route of its own.

  `resolve/3` turns a pass's picks (`%{setting => value}`) into what they set when the app starts:
  variables (`env`, macOS), launch arguments (`arguments`, macOS and Android), the path the first
  page opens (`route`, web) and what the page's local storage holds before it loads (`local_storage`,
  web). Settings are applied in their names' order; two that set one variable, or store one key, to
  different values, or two routes, are refused. A closed setting takes one of its `values`; an
  open one a value matching its `pattern` whole, or the name of a folder under its `directory` in the
  repository (`{value}` is then the folder's path from the repository root, which the QA tools make
  absolute, as they do `app.env`'s).

  `appearance` says how the app takes light and dark, and QA switches it as the app runs
  (`ui_appearance`). With values that set nothing the app follows the system's, and QA sets the
  system's, never the app's. With values that hold a `local_storage` (web) it is a setting the app
  keeps in its page's storage: QA stores the value's own, removes a key only the other value stores
  (`get_appearance_storage/2`) and leaves the system's as it is. Anything else an older manifest has
  them set is not passed to the app.

  `describe/1` lists a product's settings for an agent's prompt, and `list/1` for `ui_places`'s answer.
  """

  alias SymphonyElixir.RepoManifest.Product

  @typedoc "What a pass's picks set when the app starts."
  @type effect :: Product.Ui.launch_effect()

  @typedoc "A product's launch settings, by name."
  @type declared :: %{optional(String.t()) => Product.Ui.launch_setting()}

  @appearance "appearance"
  @environment "environment"
  @nothing %{env: %{}, arguments: [], route: nil, local_storage: %{}}
  @value_segment ~r/^[A-Za-z0-9][A-Za-z0-9_.-]*$/

  @doc "A product's launch settings, by name; none for a product with no `ui`."
  @spec settings(Product.t()) :: declared()
  def settings(%Product{ui: %Product.Ui{launch_settings: settings}}), do: settings
  def settings(%Product{}), do: %{}

  @doc """
  What `picks` set when `product`'s app starts, read against the repository at `repo_root` (an open
  directory setting's folders). An empty `picks` sets nothing. Refused with why, in words the QA
  agent can act on.
  """
  @spec resolve(Product.t(), map(), Path.t()) :: {:ok, effect()} | {:error, String.t()}
  def resolve(%Product{} = product, picks, repo_root) when is_map(picks) do
    settings = settings(product)

    picks
    |> Enum.sort()
    |> Enum.reduce_while({:ok, empty()}, fn {name, value}, {:ok, effect} ->
      with {:ok, setting} <- setting(product, settings, name),
           {:ok, picked} <- pick(setting, name, value, repo_root),
           {:ok, effect} <- merge(effect, set_at_launch(name, picked), name) do
        {:cont, {:ok, effect}}
      else
        {:error, _reason} = refused -> {:halt, refused}
      end
    end)
  end

  @doc """
  `picks` with each directory setting's value as its folder's name: a plan and a brief name a fixture
  folder by its path in the repository. The directory itself names no folder, so it is left to the app.
  """
  @spec with_folder_names(Product.t(), map()) :: map()
  def with_folder_names(%Product{} = product, picks) do
    settings = settings(product)

    for {name, value} <- picks, reduce: %{} do
      named ->
        put_named(named, name, folder_name(settings, name, value), value)
    end
  end

  defp put_named(named, _name, "", value) when value != "", do: named
  defp put_named(named, name, as_named, _value), do: Map.put(named, name, as_named)

  defp folder_in(directory, value) do
    value = String.trim_trailing(value, "/")
    if value == directory, do: "", else: String.replace_prefix(value, directory <> "/", "")
  end

  @doc "The directories whose folders an app can be started on, each once: those of its directory settings (a product's, or `settings/1`'s)."
  @spec directories(Product.t() | declared()) :: [String.t()]
  def directories(%Product{} = product), do: product |> settings() |> directories()
  def directories(%{} = settings), do: settings |> directory_settings() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

  @doc "The settings that take a folder of a directory, as `{name, directory}`, in their names' order."
  @spec directory_settings(declared()) :: [{String.t(), String.t()}]
  def directory_settings(settings), do: for({name, %{directory: directory}} <- Enum.sort(settings), is_binary(directory), do: {name, directory})

  @doc """
  The launch settings that put an app on the data a check's `setting` names (`source`, `fixture`), by
  the names the app declares them by: `environment` when it has one, and the directory setting that
  holds the fixture's folder, whatever its name. Refused with why when the app has such settings and no
  one of them holds it: started without it, it would show its default data in the fixture's place. An app
  that has none is started as it is, its data held another way (its server seeds it).
  """
  @spec for_data(declared(), map()) :: {:ok, %{optional(String.t()) => String.t()}} | {:error, String.t()}
  def for_data(settings, %{source: source} = setting) do
    environment = if is_map_key(settings, @environment), do: %{@environment => source}, else: %{}

    case Map.get(setting, :fixture) do
      fixture when is_binary(fixture) and source == "fixture" -> with {:ok, named} <- fixture_setting(directory_settings(settings), fixture), do: {:ok, Map.merge(environment, named)}
      _live_or_none -> {:ok, environment}
    end
  end

  # The directory setting of `all` that holds the folder `fixture`, given by its path or, when the app
  # has one such setting, by its name; none for an app with no such setting.
  defp fixture_setting([], _fixture), do: {:ok, %{}}

  defp fixture_setting(all, fixture) do
    folder = String.trim_trailing(fixture, "/")
    holding = for {name, directory} <- all, folder == directory or Path.dirname(folder) == directory, do: name

    by_name? = Path.basename(folder) == folder

    case {holding, all} do
      {[name], _all} -> {:ok, %{name => fixture}}
      {[], [{name, _directory}]} when by_name? -> {:ok, %{name => fixture}}
      {_none_or_several, _all} -> {:error, not_held(folder, all)}
    end
  end

  defp not_held(folder, all),
    do: "no one launch setting of the app holds the fixture `#{folder}`: " <> Enum.map_join(all, ", ", fn {name, directory} -> "`#{name}` takes a folder of `#{directory}`" end)

  @doc "`value` as the setting `name` of `settings` takes it: for a directory setting, its folder's name, empty for the directory itself."
  @spec folder_name(declared(), String.t(), term()) :: term()
  def folder_name(settings, name, value) do
    case settings[name] do
      %{directory: directory} when is_binary(directory) and is_binary(value) -> folder_in(directory, value)
      _closed_or_unknown -> value
    end
  end

  @doc """
  The lines naming an app's launch settings for a prompt (a product's, or `settings/1`'s), one per
  setting: its name, what it chooses and the values it takes. Empty for an app with none.
  """
  @spec describe(Product.t() | declared()) :: [String.t()]
  def describe(%Product{} = product), do: product |> settings() |> describe()

  def describe(%{} = settings) do
    for {name, setting} <- Enum.sort(settings), do: "`#{name}`: #{setting.description} (#{takes(setting)})"
  end

  @doc """
  A product's launch settings as `ui_places` answers them, in their names' order: each its name, what it chooses,
  the values it takes in words, and whether a start must name it. Only `appearance` must: it has no
  default, and the app is left to its own for the others.
  """
  @spec list(Product.t()) :: [%{String.t() => String.t() | boolean()}]
  def list(%Product{} = product) do
    for {name, setting} <- Enum.sort(settings(product)),
        do: %{"name" => name, "description" => setting.description, "takes" => takes(setting), "required" => name == @appearance}
  end

  @doc "Whether an app that declares `settings` is started on data a pass picks: it declares `environment`, or a setting that takes a folder."
  @spec chooses_data?(declared()) :: boolean()
  def chooses_data?(settings), do: is_map_key(settings, @environment) or directory_settings(settings) != []

  @doc "The closed values a product's setting takes, in order; empty for an open setting or one it lacks."
  @spec values(Product.t(), String.t()) :: [String.t()]
  def values(%Product{} = product, name) do
    case settings(product)[name] do
      %{values: %{} = values} -> values |> Map.keys() |> Enum.sort()
      _open_or_none -> []
    end
  end

  @doc """
  What the page's local storage holds when the product's app is in the appearance `mode`, by key, nil
  for a key it does not hold: one another appearance stores and this one does not. Nil for an app
  whose appearance is not kept there, and for a `mode` it does not declare.
  """
  @spec get_appearance_storage(Product.t(), term()) :: %{optional(String.t()) => String.t() | nil} | nil
  def get_appearance_storage(%Product{} = product, mode) do
    with %{values: %{^mode => effect} = values} <- settings(product)[@appearance],
         [_ | _] = keys <- Enum.flat_map(values, fn {_mode, %{local_storage: stored}} -> Map.keys(stored) end) do
      Map.new(keys, &{&1, effect.local_storage[&1]})
    else
      _not_stored -> nil
    end
  end

  @doc "Whether the product's app keeps its appearance in its page's local storage."
  @spec stores_appearance?(Product.t()) :: boolean()
  def stores_appearance?(%Product{} = product), do: product |> values(@appearance) |> Enum.any?(&get_appearance_storage(product, &1))

  @doc "The appearance a page is in when its local storage holds `stored`, for an app that keeps its appearance there; nil when it is none it declares."
  @spec find_stored_appearance(Product.t(), %{optional(String.t()) => String.t() | nil}) :: String.t() | nil
  def find_stored_appearance(%Product{} = product, stored) do
    product
    |> values(@appearance)
    |> Enum.find(fn mode -> product |> get_appearance_storage(mode) |> Enum.all?(fn {key, value} -> stored[key] == value end) end)
  end

  @doc "Whether the product declares an appearance: the system's its app follows, or one it keeps in its page's storage."
  @spec appearance?(Product.t()) :: boolean()
  def appearance?(%Product{} = product), do: Map.has_key?(settings(product), @appearance)

  @doc "What the product declares its appearance to be, in words: the values it takes."
  @spec appearance_choices(Product.t()) :: String.t()
  def appearance_choices(%Product{} = product), do: "#{product.name} takes #{takes(settings(product)[@appearance])}"

  defp takes(%{values: %{} = values}), do: "one of " <> Enum.map_join(Enum.sort(Map.keys(values)), ", ", &"`#{&1}`")
  defp takes(%{pattern: pattern}) when is_binary(pattern), do: "a value matching `#{pattern}`"
  defp takes(%{directory: directory}), do: "the name of a folder under `#{directory}`"

  defp empty, do: @nothing

  defp set_at_launch(@appearance, picked), do: %{@nothing | local_storage: picked.local_storage}
  defp set_at_launch(_name, picked), do: picked

  defp setting(product, settings, name) do
    case settings do
      %{^name => setting} -> {:ok, setting}
      none when none == %{} -> {:error, "#{product.name} declares no launch settings (ui.launch_settings in .symphony/manifest.yml): start it without settings"}
      _other -> {:error, "#{name} is not a launch setting of #{product.name}: it takes #{Enum.map_join(Enum.sort(Map.keys(settings)), ", ", &"`#{&1}`")}"}
    end
  end

  defp pick(_setting, name, value, _repo_root) when not is_binary(value), do: {:error, "#{name}'s value must be a string"}

  defp pick(%{values: %{} = values}, name, value, _repo_root) do
    case values do
      %{^value => effect} -> {:ok, effect}
      _other -> {:error, "#{name} takes " <> Enum.map_join(Enum.sort(Map.keys(values)), ", ", &"`#{&1}`") <> ", not `#{value}`"}
    end
  end

  defp pick(%{pattern: pattern, effect: effect}, name, value, _repo_root) when is_binary(pattern) do
    if Regex.match?(Regex.compile!("^(?:" <> pattern <> ")$"), value),
      do: {:ok, fill(effect, value)},
      else: {:error, "#{name} takes a value matching `#{pattern}`, not `#{value}`"}
  end

  defp pick(%{directory: directory, effect: effect}, name, value, repo_root) do
    folder = Path.join(directory, value)

    if Regex.match?(@value_segment, value) and File.dir?(Path.join(repo_root, folder)),
      do: {:ok, fill(effect, folder)},
      else: {:error, "#{name} takes the name of a folder under `#{directory}`, and `#{value}` is not one"}
  end

  defp fill(effect, value) do
    put = &String.replace(&1, "{value}", value)
    put_in_values = &Map.new(&1, fn {key, text} -> {key, put.(text)} end)

    %{
      env: put_in_values.(effect.env),
      arguments: Enum.map(effect.arguments, put),
      route: effect.route && put.(effect.route),
      local_storage: put_in_values.(effect.local_storage)
    }
  end

  defp merge(effect, picked, name) do
    clash = find_clash(effect.env, picked.env)
    storage_clash = find_clash(effect.local_storage, picked.local_storage)

    cond do
      clash -> {:error, "#{name} sets #{clash}, which another setting picked sets to another value"}
      storage_clash -> {:error, "#{name} stores #{storage_clash}, which another setting picked stores with another value"}
      effect.route && picked.route -> {:error, "#{name} sets the start route, which another setting picked sets already"}
      true -> {:ok, merged(effect, picked)}
    end
  end

  defp merged(effect, picked) do
    %{
      env: Map.merge(effect.env, picked.env),
      arguments: effect.arguments ++ picked.arguments,
      route: effect.route || picked.route,
      local_storage: Map.merge(effect.local_storage, picked.local_storage)
    }
  end

  # The first key both set, to different values.
  defp find_clash(set, picked), do: Enum.find_value(picked, fn {key, value} -> if Map.has_key?(set, key) and set[key] != value, do: key end)
end
