defmodule SymphonyElixir.UiDriver.NearestNames do
  @moduledoc """
  What the QA tools say when nothing matches a name: the names on the screen most like it, else what
  the screen has of the role asked for, and whether the name is a place's
  (`SymphonyElixir.RepoManifest.Places`), which `ui_open` opens. It reads the element tree an
  adapter's `look` answers, so every platform says the same. Only what is shown is told, in view or
  scrolled out of it: an element an adapter says is hidden (a web page's parts left out of its layout) is on no screen.
  """

  alias SymphonyElixir.RepoManifest.Places
  alias SymphonyElixir.UiDriver.Element

  @named_fields ~w(name test_id text)
  @most 5
  # How alike two texts must be to be worth naming (`String.jaro_distance/2`, 1.0 the same text).
  @least_likeness 0.7
  # A text that holds the other one whole ("Save" in "Save a copy") is at least this alike.
  @containing_likeness 0.85
  @least_contained_length 3
  # The most of an element's text an answer repeats; a whole one can be asked for as it is.
  @most_text_told 300
  # The most elements of the role asked for an answer names.
  @most_of_role 8
  # The most of what an element found by a part of its text says.
  @most_found_text_told 60

  @type element :: %{String.t() => term()}

  @doc "The at most five elements of `tree` named most like `locator`'s name, test id or text, nearest first, each its role, name and test id, and its text when it has no name, the text says more or the locator asks for a text."
  @spec nearest(Places.locator(), element()) :: [element()]
  def nearest(locator, tree) do
    asked = for field <- @named_fields, is_binary(locator[field]), do: plain(locator[field])

    tree
    |> elements()
    |> Enum.map(&{likeness(&1, asked), told(&1, locator)})
    |> Enum.filter(fn {likeness, _element} -> likeness >= @least_likeness end)
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.map(fn {_likeness, element} -> said_fields(element) end)
    |> Enum.uniq()
    |> Enum.take(@most)
  end

  defp said_fields(element), do: Map.reject(element, fn {_field, value} -> value in [nil, ""] end)

  @doc "One `element` that `locator` found, as a tool's error names it: its role, name and test id, and its text as `nearest/2` tells it."
  @spec describe_element(element(), Places.locator()) :: String.t()
  def describe_element(element, locator), do: element |> told(locator) |> said_fields() |> Jason.encode!()

  @doc "What an `element` found by `asked`, a part of it, says, shortened as an answer names it: its text, or its name when that is what has it."
  @spec text_told(element(), String.t()) :: String.t() | nil
  def text_told(element, asked) do
    said = if contains?(element["text"], asked), do: element["text"], else: element["name"] || element["text"]
    if is_binary(said), do: shortened(said, @most_found_text_told)
  end

  # A heading asked for as a plain text is told with its text, so that its role is seen to be all that differs.
  defp told(%{"text" => text, "name" => name} = element, locator) when is_binary(text) and (text != name or is_map_key(locator, "text")),
    do: element |> Map.take(~w(role name test_id)) |> Map.put("text", shortened(text))

  defp told(element, _locator), do: Map.take(element, ~w(role name test_id))

  defp shortened(text, most \\ @most_text_told), do: if(String.length(text) > most, do: String.slice(text, 0, most) <> "…", else: text)

  defp elements(element), do: Enum.filter(every_element(element), &Element.shown?/1)

  @doc "`element` of a look's tree and every one in it, in the tree's order."
  @spec every_element(map()) :: [map()]
  def every_element(element), do: [element | Enum.flat_map(element["children"] || [], &every_element/1)]

  @doc "What the screen names of `locator`'s role, at most eight, in the screen's order: each one's whole name, else its text, shortened."
  @spec of_role(Places.locator(), element()) :: [String.t()]
  def of_role(%{"role" => role}, tree) when is_binary(role) do
    tree
    |> elements()
    |> Enum.filter(&(&1["role"] == role))
    |> Enum.map(&(&1["name"] || shortened(&1["text"] || "")))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.take(@most_of_role)
  end

  def of_role(_locator, _tree), do: []

  @doc """
  The names on the screen that `locator`'s name can stand for when no element has it whole, each once: the one
  that is it but for case, spaces, dashes and underscores, else every one that holds it as whole words. An
  element of another role or test id than the locator's is none of them, nor is `tree`'s own.
  """
  @spec names_with(Places.locator(), element()) :: [String.t()]
  def names_with(%{"name" => asked} = locator, tree) do
    names =
      for child <- tree["children"] || [],
          %{"name" => name} = element when is_binary(name) <- elements(child),
          Enum.all?(~w(role test_id), &(locator[&1] in [nil, element[&1]])),
          uniq: true,
          do: name

    case Enum.filter(names, &(plain(&1) == plain(asked))) do
      [name] -> [name]
      _none_or_several -> Enum.filter(names, &holds_words?(plain(&1), plain(asked)))
    end
  end

  def names_with(_locator, _tree), do: []

  # A short name is only ever itself.
  defp holds_words?(name, words),
    do: name == words or (String.length(words) >= @least_contained_length and name =~ Regex.compile!("(?<![\\p{L}\\p{N}])#{Regex.escape(words)}(?![\\p{L}\\p{N}])", "u"))

  @doc "That several `names` hold the one asked, as a tool's error says it: at most eight of them, whole, since one cut short names no element."
  @spec describe_several(String.t(), [String.t()]) :: String.t()
  def describe_several(asked, names) do
    "No element is named #{Jason.encode!(asked)}, and #{length(names)} names hold it: #{told_names(names)}. Give one of them whole."
  end

  @doc "That `names` still on the screen can be the one asked to be gone, as a tool's error says it."
  @spec describe_left(String.t(), [String.t()]) :: String.t()
  def describe_left(asked, names),
    do:
      "Still on the screen, and #{Jason.encode!(asked)} can stand for it: #{told_names(names)}. Give the whole name of the one to be gone, " <>
        "or its role, test_id or within when it is none of these."

  defp told_names(names) do
    told = names |> Enum.take(@most_of_role) |> Enum.map_join(", ", &Jason.encode!/1)
    if length(names) > @most_of_role, do: told <> " and others", else: told
  end

  @doc "The at most five of `names` most like `asked`, nearest first; none when none is like it."
  @spec nearest_names(String.t(), [String.t()]) :: [String.t()]
  def nearest_names(asked, names) do
    names
    |> Enum.map(&{alike(plain(asked), plain(&1)), &1})
    |> Enum.filter(fn {likeness, _name} -> likeness >= @least_likeness end)
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.take(@most)
    |> Enum.map(&elem(&1, 1))
  end

  defp likeness(element, asked) do
    for(wanted <- asked, field <- @named_fields, is_binary(element[field]), do: alike(wanted, plain(element[field]))) |> Enum.max(fn -> 0.0 end)
  end

  defp alike(one, other) do
    {shorter, longer} = if String.length(one) <= String.length(other), do: {one, other}, else: {other, one}
    likeness = String.jaro_distance(one, other)
    if String.length(shorter) >= @least_contained_length and String.contains?(longer, shorter), do: max(likeness, @containing_likeness), else: likeness
  end

  # A test id's words are told apart by dashes or underscores, a title's by spaces.
  defp plain(text), do: text |> String.downcase() |> String.replace(~r/[-_\s]+/, " ") |> String.trim()

  @doc "The names of the `places` that `locator`'s name, test id or text names: by the place's own name, or by an element of its proof."
  @spec places_named(Places.locator(), %{optional(String.t()) => Places.place()}) :: [String.t()]
  def places_named(locator, places) do
    asked = for field <- @named_fields, is_binary(locator[field]), do: plain(locator[field])

    for {name, place} <- Enum.sort(places), texts = [name | for(field <- @named_fields, is_binary(place.proof[field]), do: place.proof[field])], Enum.any?(texts, &(plain(&1) in asked)), do: name
  end

  @doc "Which `element` a search `within` its `handle` was kept to, as the sentence an answer that found nothing in it ends with."
  @spec describe_searched(String.t(), element()) :: String.t()
  def describe_searched(handle, element) do
    said = element |> Map.take(~w(role name test_id)) |> Enum.reject(fn {_field, value} -> value in [nil, ""] end) |> Map.new()
    "Only #{handle} was searched, which is #{Jason.encode!(said)}: leave `within` out to search the whole screen."
  end

  @doc """
  Both, as the sentences a tool's error ends with, and that the very element is there under another role than
  the locator's. `tree` is what was searched: the screen, or the element the locator's `within` names, which is
  then said; nil when it could not be read.
  """
  @spec describe(Places.locator(), element() | nil, %{optional(String.t()) => Places.place()}) :: String.t()
  def describe(locator, tree, places) do
    named = for name <- places_named(locator, places), do: "It names the place `#{name}`: open it with {{tool:ui_open}} #{Jason.encode!(call(places[name]))}."
    Enum.join(told_of_searched(locator, tree) ++ named, " ")
  end

  defp told_of_searched(_locator, nil), do: ["What is on the screen could not be read."]

  defp told_of_searched(%{"within" => handle} = locator, element),
    do: told_of_names(locator, %{"children" => element["children"]}, "in #{handle}", "Its") ++ [describe_searched(handle, element)]

  defp told_of_searched(locator, tree), do: told_of_names(locator, tree, "on the screen", "The screen's")

  defp told_of_names(locator, tree, where, whose) do
    case nearest(locator, tree) do
      [] -> ["No name #{where} is like it." | told_of_role(locator, tree, whose)]
      near -> ["Nearest #{where}: #{Enum.map_join(near, ", ", &Jason.encode!/1)}." | told_of_likeliest(locator, tree)]
    end
  end

  # The one element of the role asked for whose name holds the one asked is likelier meant than the same words
  # under another role, which can be a part of it: a button "Search" and its shortcut, shown as "Search" and "Ctrl K".
  defp told_of_likeliest(%{"role" => role} = locator, tree) when is_binary(role) do
    case names_with(locator, tree) do
      [name] -> ["The one #{role} whose name holds #{Jason.encode!(locator["name"])} is #{Jason.encode!(shortened(name))}: ask for it by that name."]
      _none_or_several -> told_of_other_roles(other_roles(locator, tree))
    end
  end

  defp told_of_likeliest(_locator, _tree), do: []

  defp told_of_other_roles([]), do: []
  defp told_of_other_roles(roles), do: ["It is there as role #{Enum.join(roles, ", ")}: ask for it with that role, or with none."]

  # The roles of the elements that are the one asked for in all but the role, as a find matches them: a text no
  # element has is a name's, in part.
  defp other_roles(%{"role" => role} = locator, tree) do
    asked = Map.take(locator, @named_fields)

    case {roles_of(asked, role, tree), asked} do
      {[], %{"text" => text}} when not is_map_key(asked, "name") -> asked |> Map.delete("text") |> Map.put(:name_with, text) |> roles_of(role, tree)
      {roles, _asked} -> roles
    end
  end

  defp roles_of(asked, role, tree) do
    same? = fn element -> Enum.all?(asked, &has_field?(element, &1)) end
    for element <- elements(tree), asked != %{}, same?.(element), element["role"] != role, uniq: true, do: element["role"]
  end

  defp has_field?(element, {"text", text}), do: contains?(element["text"], text)
  defp has_field?(element, {:name_with, words}), do: contains?(element["name"], words)
  defp has_field?(element, {"name", name}), do: name in [element["name"], element["text"]]
  defp has_field?(element, {field, value}), do: element[field] == value

  defp contains?(said, asked), do: is_binary(said) and String.contains?(as_read(said), as_read(asked))

  defp as_read(text), do: text |> String.downcase() |> String.split() |> Enum.join(" ")

  defp told_of_role(locator, tree, whose) do
    case of_role(locator, tree) do
      [] -> []
      said -> ["#{whose} #{locator["role"]} elements: #{Enum.map_join(said, ", ", &Jason.encode!/1)}."]
    end
  end

  defp call(%{params: params} = place) when params == %{}, do: %{"place" => place.name}
  defp call(place), do: %{"place" => place.name, "params" => Map.new(place.params, fn {name, param} -> {name, param["example"]} end)}
end
