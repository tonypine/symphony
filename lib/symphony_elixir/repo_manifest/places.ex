defmodule SymphonyElixir.RepoManifest.Places do
  @moduledoc """
  The named places of a product's app (its part's `ui.<platform>.places`): its pages, and what else a
  check is made on (a record's page, a tab, a sheet). Each says what it is, the `params` that name one
  of several alike, the way code opens it (`open`: a `url`, a `deep_link`, a `request` the app reads
  from a file, or recorded `steps`), and the `proof`: what on screen says this place and no other is
  open.

  `resolve/3` fills a place's `{param}`s with what a call or a plan gives, and refuses a place, a param
  or a value the manifest does not declare with the ones it does. `SymphonyElixir.UiDriver.PlaceOpening`
  opens what it answers; `SymphonyElixir.UiDriver.PlaceCheck` opens every one with its params'
  `example`s.

  `launch_settings` are the settings the place cannot open without: the app is started again for them.
  `test_data` are the settings whose data holds the examples: no open place is left for them.

  `problems/1` is what is wrong with a document's places by themselves, and `tree_problems/2` what is
  wrong with them against the repository's files: a glob of `files` that matches none, a `test_data`
  folder it does not have.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{LaunchSettings, Ownership, Product}

  # The one way only these platforms' apps open.
  @way_platforms %{"url" => ["web"], "deep_link" => ["android", "ios", "macos"], "request" => ["macos"]}
  @param ~r/\{([a-z][a-z0-9_]*)\}/
  # A listed param's value as a URL holds it: nothing in it ends the path or begins a query.
  @encoded_ways ["url", "deep_link"]
  @appearance "appearance"

  @typedoc "The fields an element is found by (`role`, `name`, `test_id`, `text`), as `ui_find` takes them."
  @type locator :: %{String.t() => String.t()}

  @typedoc "What shows that a place is open: an element's fields, the app's `report` fields, or both."
  @type proof :: %{String.t() => String.t() | %{String.t() => String.t() | nil}}

  @typedoc "A declared place (`SymphonyElixir.RepoManifest.Product.Ui`'s `places`)."
  @type place :: %{
          name: String.t(),
          description: String.t(),
          params: %{optional(String.t()) => %{String.t() => String.t()}},
          launch_settings: %{optional(String.t()) => String.t()},
          test_data: %{optional(String.t()) => String.t()},
          open: map(),
          over: String.t() | nil,
          proof: proof(),
          files: [String.t()],
          parts: [String.t()]
        }

  @typedoc "One place asked for: the place, its `open` and `proof` filled with the `values` of its params."
  @type destination :: %{
          place: place(),
          name: String.t(),
          values: %{optional(String.t()) => String.t()},
          open: map(),
          proof: proof()
        }

  @doc "The product's places, by name; none for a product that declares none."
  @spec declared(Product.t()) :: %{optional(String.t()) => place()}
  def declared(%Product{ui: %Product.Ui{places: places}}), do: places
  def declared(%Product{}), do: %{}

  @doc "The place a manifest's `document` holds under `name`."
  @spec from_document(String.t(), map()) :: place()
  def from_document(name, %{"description" => description, "open" => open, "proof" => proof} = document) do
    %{
      name: name,
      description: description,
      params: document["params"] || %{},
      launch_settings: document["launch_settings"] || %{},
      test_data: document["test_data"] || %{},
      open: open,
      over: document["over"],
      proof: with_decoded_path(proof),
      files: document["files"] || [],
      parts: document["parts"] || []
    }
  end

  # A page's path is compared decoded, and a param's value is a text of its own: only what the manifest
  # itself writes may be encoded.
  defp with_decoded_path(%{"report" => %{"path" => path} = report} = proof) when is_binary(path), do: %{proof | "report" => %{report | "path" => URI.decode(path)}}
  defp with_decoded_path(proof), do: proof

  @doc """
  The place `name` of `product` with its params filled with `values`, ready to open. Refused in words a
  plan's author or the QA agent can act on, with the places or the params there are.
  """
  @spec resolve(Product.t(), term(), term()) :: {:ok, destination()} | {:error, String.t()}
  def resolve(%Product{} = product, name, values), do: product |> declared() |> resolve_among(product.name, name, values)

  @doc "`resolve/3` among `places`, the ones `owner` (a product's or a part's name) declares."
  @spec resolve_among(%{optional(String.t()) => place()}, String.t(), term(), term()) ::
          {:ok, destination()} | {:error, String.t()}
  def resolve_among(places, owner, name, _values) when places == %{},
    do: {:error, "#{owner} declares no places (ui.places in .symphony/manifest.yml), so #{inspect(name)} is none of them."}

  def resolve_among(places, owner, name, values) do
    case places do
      %{^name => place} ->
        case value_problems(place, values || %{}) do
          [] -> {:ok, fill(place, values || %{})}
          problems -> {:error, "#{Enum.join(problems, " ")} #{takes(place)}"}
        end

      _other ->
        {:error, "#{inspect(name)} is not a place of #{owner}. Its places: #{Enum.join(describe_all(places), "; ")}."}
    end
  end

  @doc "The place with each param's example: what the check opens."
  @spec example(place()) :: destination()
  def example(place), do: fill(place, Map.new(place.params, fn {name, param} -> {name, param["example"]} end))

  @doc "The places as a prompt or a refusal lists them, in their names' order: each its name, what it is and its params."
  @spec describe_all(%{optional(String.t()) => place()}) :: [String.t()]
  def describe_all(places), do: for({_name, place} <- Enum.sort(places), do: describe(place))

  @doc "The places as `ui_places` answers them, in their names' order: name, what it is, its params with an example each, and the launch settings it needs."
  @spec list(Product.t()) :: [map()]
  def list(%Product{} = product) do
    for {name, place} <- product |> declared() |> Enum.sort() do
      params = Map.new(place.params, fn {param, declared} -> {param, Map.take(declared, ["description", "example"])} end)

      needs = for {key, value} <- [{"params", params}, {"launch_settings", place.launch_settings}], value != %{}, do: {key, value}
      Map.new([{"place", name}, {"description", place.description} | needs])
    end
  end

  @doc "The launch settings the check starts the app in for a place: those it needs, and those that hold its examples."
  @spec settings(place()) :: %{optional(String.t()) => String.t()}
  def settings(place), do: Map.merge(place.test_data, place.launch_settings)

  @doc """
  Why a check set on `setting` cannot start from `place`: the place opens only in launch settings that
  are not the check's own: other data (a folder of fixtures on a live check too), another appearance or
  another page. nil when they agree. `settings` are the ones the app declares.
  """
  @spec setting_conflict(place(), map(), LaunchSettings.declared()) :: String.t() | nil
  def setting_conflict(%{name: name, launch_settings: needed}, setting, settings) do
    picked = picked(setting, settings)
    against = for {key, value} <- Enum.sort(needed), other = other_value(key, value, picked, setting, settings), do: {"#{key} #{value}", other}

    if against != [] do
      {needed, set_on} = Enum.unzip(against)
      "`#{name}` opens only in #{Enum.join(needed, " and ")}, and the check is set on #{set_on |> Enum.uniq() |> Enum.join(" and ")}"
    end
  end

  # What the check's setting starts the app in, by the app's own settings' names. A fixture none of them
  # holds is refused where the check is, whatever its place.
  defp picked(setting, settings) do
    data =
      case setting do
        %{source: source} when is_binary(source) -> LaunchSettings.for_data(settings, setting)
        _no_source -> {:ok, %{}}
      end

    data = with {:error, _why} <- data, do: {:ok, %{}}
    start = if is_map(setting[:page]), do: setting.page, else: %{}
    opening = %{"appearance" => Map.get(setting, :appearance), "page" => start[:view], "ticket" => start[:ticket]}
    opening |> Map.reject(fn {_name, value} -> value == nil end) |> Map.merge(elem(data, 1))
  end

  # What the check is set on where the place needs `value`, when it is something else.
  defp other_value(key, value, picked, setting, settings) do
    folder = LaunchSettings.folder_name(settings, key, value)

    cond do
      is_map_key(picked, key) -> if LaunchSettings.folder_name(settings, key, picked[key]) != folder, do: picked[key]
      match?(%{directory: directory} when is_binary(directory), settings[key]) and Map.get(setting, :source) == "live" -> "live"
      true -> nil
    end
  end

  defp describe(%{params: params} = place) when params == %{}, do: "`#{place.name}`: #{place.description}"
  defp describe(place), do: "`#{place.name}`: #{place.description} (params #{describe_params(place)})"

  defp describe_params(place) do
    Enum.map_join(Enum.sort(place.params), ", ", fn {name, param} ->
      what = if param["description"], do: "#{param["description"]}, ", else: ""
      "`#{name}`: #{what}such as `#{param["example"]}`"
    end)
  end

  defp takes(%{params: params} = place) when params == %{}, do: "`#{place.name}` takes no params."
  defp takes(place), do: "`#{place.name}` takes #{describe_params(place)}."

  defp value_problems(place, values) when is_map(values) do
    unknown = for name <- Enum.sort(Map.keys(values)), not is_map_key(place.params, name), do: "#{inspect(name)} is not a param of `#{place.name}`."

    wrong =
      for {name, param} <- Enum.sort(place.params), problem = value_problem(name, param, values[name]), do: problem

    unknown ++ wrong
  end

  defp value_problems(_place, values), do: ["`params` is #{inspect(values)}, not an object of params by name."]

  defp value_problem(name, _param, nil), do: "`#{name}` is missing."

  defp value_problem(name, param, value) when is_binary(value) or is_integer(value),
    do: if(not whole_match?(param["pattern"], to_string(value)), do: "`#{name}` takes a value matching `#{param["pattern"]}`, not `#{value}`.")

  defp value_problem(name, _param, value), do: "`#{name}` is #{inspect(value)}, not a text."

  defp whole_match?(pattern, value), do: Regex.match?(Regex.compile!("\\A(?:" <> pattern <> ")\\z"), value)

  defp fill(place, values) do
    values = Map.new(values, fn {name, value} -> {name, to_string(value)} end)
    encoded = Map.new(values, fn {name, value} -> {name, URI.encode(value, &URI.char_unreserved?/1)} end)
    open = Map.new(place.open, fn {way, how} -> {way, filled(how, if(way in @encoded_ways, do: encoded, else: values))} end)
    %{place: place, name: place.name, values: values, open: open, proof: filled(place.proof, values)}
  end

  defp filled(text, values) when is_binary(text), do: Regex.replace(@param, text, fn whole, name -> Map.get(values, name, whole) end)
  defp filled(list, values) when is_list(list), do: Enum.map(list, &filled(&1, values))
  defp filled(%{} = map, values), do: Map.new(map, fn {key, value} -> {key, filled(value, values)} end)
  defp filled(nil, _values), do: nil

  @doc """
  The places of `product` a change reaches, by name, for the check to open: one the change declares or
  declares otherwise than `base_places` (the base's, nil when they could not be read: every place then),
  and one whose screen is made of a file among `changed_files`: its `files`, the paths of its `parts`,
  else those of the part that declares it. A change to the code that opens them (`ui.places_opened_by`)
  reaches every place.
  """
  @spec reached(RepoManifest.t(), Product.t(), %{optional(String.t()) => place()} | nil, [String.t()]) :: [String.t()]
  def reached(%RepoManifest{parts: parts}, %Product{} = product, base_places, changed_files) do
    paths_by_part = Map.new(parts, &{&1.id, &1.paths})
    changed? = fn paths -> Enum.any?(paths, fn path -> Enum.any?(changed_files, &Ownership.matches?(path, &1)) end) end
    every? = base_places == nil or changed?.(opened_by(product))

    for {name, place} <- Enum.sort(declared(product)),
        every? or base_places[name] != place or changed?.(screen_paths(place, product, paths_by_part)),
        do: name
  end

  defp opened_by(%Product{ui: %Product.Ui{places_opened_by: paths}}), do: paths
  defp opened_by(%Product{}), do: []

  defp screen_paths(%{files: [], parts: []}, product, paths_by_part), do: Map.get(paths_by_part, product.name, [])
  defp screen_paths(place, _product, paths_by_part), do: place.files ++ Enum.flat_map(place.parts, &Map.get(paths_by_part, &1, []))

  ## What is wrong with a manifest's places

  @doc "What is wrong with the places of a manifest's `document`, each with where it is; none when they can be opened as declared."
  @spec problems(map()) :: [String.t()]
  def problems(document) do
    part_ids = for part <- document["parts"] || [], do: part["id"]

    for {at, ui, platform} <- uis(document), {name, place} <- Enum.sort(ui["places"]), problem <- place_problems(name, place, ui, platform, part_ids), do: "#{at}/#{name}/#{problem}"
  end

  # Each `ui` of the map with places: where its places are, and its platform.
  defp uis(document) do
    for {%{} = part, index} <- Enum.with_index(document["parts"] || []),
        {platform, %{"places" => _places} = ui} <- Enum.sort(part["ui"] || %{}),
        do: {"#/parts/#{index}/ui/#{platform}/places", ui, platform}
  end

  defp place_problems(name, place, ui, platform, part_ids) do
    way_problems(place, ui, platform) ++
      param_problems(name, place) ++
      step_problems(name, ui["places"]) ++
      setting_problems(place, ui) ++
      over_problems(name, place, ui["places"]) ++
      proof_problems(place, ui, platform) ++
      for(part <- place["parts"] || [], part not in part_ids, do: "parts: #{part} is no part's id")
  end

  defp way_problems(%{"open" => open}, ui, platform) do
    [{way, _how}] = Map.to_list(open)
    platforms = Map.get(@way_platforms, way, [platform])

    cond do
      platform not in platforms -> ["open: only a #{Enum.join(platforms, ", ")} app is opened by #{way}, not a #{platform} one"]
      way == "request" and get_in(ui, ["target", "qa_root", "open_request"]) == nil -> ["open: a request needs the file the app reads it from, and target.qa_root names no open_request"]
      true -> []
    end
  end

  defp param_problems(name, place) do
    params = place["params"] || %{}
    opened_with = params_in(place["open"])

    undeclared = for name <- Enum.uniq(opened_with ++ params_in(place["proof"])), name not in Map.keys(params), do: "open: {#{name}} is none of its params"
    unused = for name <- Enum.sort(Map.keys(params)), name not in opened_with, do: "params/#{name}: open never uses {#{name}}"
    proved_by = params_in(place["proof"])
    # The check opens the example alone, so it could not tell.
    unproved = for param <- Enum.sort(Map.keys(params)), param not in proved_by, do: "params/#{param}: proof never uses {#{param}}, so another `#{name}` would pass for the one asked"
    wrong = for {name, param} <- Enum.sort(params), problem = example_problem(param), do: "params/#{name}: #{problem}"
    undeclared ++ unused ++ unproved ++ wrong
  end

  defp params_in(term), do: for([_whole, name] <- Regex.scan(@param, term |> texts_in() |> Enum.join("\n")), uniq: true, do: name)

  defp texts_in(text) when is_binary(text), do: [text]
  defp texts_in(list) when is_list(list), do: Enum.flat_map(list, &texts_in/1)
  defp texts_in(%{} = map), do: map |> Map.values() |> texts_in()
  defp texts_in(nil), do: []

  defp example_problem(%{"pattern" => pattern, "example" => example}) do
    case Regex.compile(pattern) do
      {:ok, _regex} -> if not whole_match?(pattern, example), do: "the example #{inspect(example)} does not match #{inspect(pattern)}"
      {:error, {reason, _at}} -> "pattern #{inspect(pattern)} is not a regular expression: #{reason}"
    end
  end

  # The place recorded steps start from opens with no params and in the same settings, and never comes back round.
  defp step_problems(name, places) do
    for start <- starts(places[name]), problem = start_problem(start, name, places), do: "open/steps: #{problem}"
  end

  defp start_problem(start, name, places) do
    cond do
      not is_map_key(places, start) ->
        "#{start} is no place of the app"

      is_map_key(places[start], "params") ->
        "#{start} takes params, and a step opens a place without any"

      (lacked = needed_settings(places[start]) -- needed_settings(places[name])) != [] ->
        "#{start} needs the launch settings #{Enum.join(lacked, ", ")}, and #{name} does not name them"

      name in started_from(start, places, []) ->
        "#{name} starts from #{start}, which comes back to it"

      true ->
        nil
    end
  end

  defp needed_settings(place), do: for({setting, value} <- place["launch_settings"] || %{}, do: "#{setting} #{value}")

  defp starts(%{"open" => %{"steps" => steps}}), do: for(%{"open" => start} <- steps, do: start)
  defp starts(_place), do: []

  defp started_from(name, places, seen) do
    if name in seen or not is_map_key(places, name),
      do: seen,
      else: Enum.reduce(starts(places[name]), [name | seen], &started_from(&1, places, &2))
  end

  defp setting_problems(place, ui) do
    settings = ui["launch_settings"] || %{}

    picked = for key <- ["launch_settings", "test_data"], {name, value} <- Enum.sort(place[key] || %{}), problem = setting_problem(settings, name, value), do: "#{key}/#{name}: #{problem}"

    clashing =
      for {name, value} <- Enum.sort(place["test_data"] || %{}),
          other = (place["launch_settings"] || %{})[name],
          other != value,
          do: "test_data/#{name}: launch_settings has it as #{other}, not #{value}"

    picked ++ clashing
  end

  defp setting_problem(_settings, @appearance, _value), do: "the appearance is whoever opens the place's to choose"

  defp setting_problem(settings, name, value) do
    case settings[name] do
      nil -> "is not a launch setting of the app (#{Enum.join(Enum.sort(Map.keys(settings)), ", ")})"
      %{"values" => values} -> if not is_map_key(values, value), do: "takes #{Enum.join(Enum.sort(Map.keys(values)), ", ")}, not #{value}"
      # A pattern that does not compile is the setting's own problem.
      %{"pattern" => pattern} -> if match?({:ok, _regex}, Regex.compile(pattern)) and not whole_match?(pattern, value), do: "takes a value matching #{pattern}, not #{value}"
      %{"directory" => _directory} -> nil
    end
  end

  defp over_problems(name, %{"over" => name}, _places), do: ["over: a place is not over itself"]
  defp over_problems(_name, %{"over" => under}, places) when not is_map_key(places, under), do: ["over: #{under} is no place of the app"]
  defp over_problems(_name, _place, _places), do: []

  # A page says its path and title by itself; a Mac app what its own report says; a device app nothing.
  defp proof_problems(%{"proof" => %{"report" => fields}}, _ui, "web") do
    for field <- Enum.sort(Map.keys(fields)), field not in ["path", "title"], do: "proof/report/#{field}: a web page reports its path and its title"
  end

  defp proof_problems(%{"proof" => %{"report" => _fields}}, ui, "macos") do
    if get_in(ui, ["target", "qa_root", "element_report"]) == nil, do: ["proof/report: the app writes no report: target.qa_root names no element_report"], else: []
  end

  defp proof_problems(%{"proof" => %{"report" => _fields}}, _ui, platform), do: ["proof/report: a #{platform} app reports nothing of itself: name an element"]
  defp proof_problems(_place, _ui, _platform), do: []

  @doc """
  What is wrong with the places of a manifest's `document` against `files`, the files the repository
  tracks: `files` of a screen that moved, which would silently stop the check, and data that is gone.
  """
  @spec tree_problems(map(), [String.t()]) :: [String.t()]
  def tree_problems(document, files) do
    stale = fn globs, at -> for glob <- globs || [], not Enum.any?(files, &Ownership.matches?(glob, &1)), do: "#{at}: #{glob} matches no file of the repository" end

    for {at, ui, _platform} <- uis(document) do
      stale.(ui["places_opened_by"], "#{at}_opened_by") ++
        for {name, place} <- Enum.sort(ui["places"]) do
          stale.(place["files"], "#{at}/#{name}/files") ++ gone_folders(place, ui, files, "#{at}/#{name}")
        end
    end
    |> List.flatten()
  end

  defp gone_folders(place, ui, files, at) do
    for key <- ["launch_settings", "test_data"],
        {setting, value} <- Enum.sort(place[key] || %{}),
        %{"directory" => directory} <- [(ui["launch_settings"] || %{})[setting]],
        folder = Path.join(directory, value),
        not Enum.any?(files, &String.starts_with?(&1, folder <> "/")),
        do: "#{at}/#{key}/#{setting}: the repository has no #{folder}"
  end
end
