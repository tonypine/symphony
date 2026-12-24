defmodule SymphonyElixir.UiDriver.NearestNames do
  @moduledoc """
  What the QA tools say when nothing matches a name: the names on the screen most like it, and whether
  the name is a place's (`SymphonyElixir.RepoManifest.Places`), which `ui_open` opens. It reads the
  element tree an adapter's `look` answers, so every platform says the same.
  """

  alias SymphonyElixir.RepoManifest.Places

  @named_fields ~w(name test_id text)
  @most 5
  # How alike two texts must be to be worth naming (`String.jaro_distance/2`, 1.0 the same text).
  @least_likeness 0.7
  # A text that holds the other one whole ("Save" in "Save a copy") is at least this alike.
  @containing_likeness 0.85
  @least_contained_length 3
  # The most of an element's text an answer repeats; a whole one can be asked for as it is.
  @most_text_told 300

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
    |> Enum.map(fn {_likeness, element} -> element |> Enum.reject(fn {_field, value} -> value in [nil, ""] end) |> Map.new() end)
    |> Enum.uniq()
    |> Enum.take(@most)
  end

  # A heading asked for as a plain text is told with its text, so that its role is seen to be all that differs.
  defp told(%{"text" => text, "name" => name} = element, locator) when is_binary(text) and (text != name or is_map_key(locator, "text")),
    do: element |> Map.take(~w(role name test_id)) |> Map.put("text", shortened(text))

  defp told(element, _locator), do: Map.take(element, ~w(role name test_id))

  defp shortened(text), do: if(String.length(text) > @most_text_told, do: String.slice(text, 0, @most_text_told) <> "…", else: text)

  defp elements(element), do: [element | Enum.flat_map(element["children"] || [], &elements/1)]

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

  @doc "Both, as the sentences a tool's error ends with; empty when there is nothing to say."
  @spec describe(Places.locator(), element() | nil, %{optional(String.t()) => Places.place()}) :: String.t()
  def describe(locator, tree, places) do
    near = if tree, do: nearest(locator, tree), else: []

    on_screen =
      cond do
        tree == nil -> []
        near == [] -> ["No name on the screen is like it."]
        true -> ["Nearest on the screen: #{Enum.map_join(near, ", ", &Jason.encode!/1)}."]
      end

    named = for name <- places_named(locator, places), do: "It names the place `#{name}`: open it with {{tool:ui_open}} #{Jason.encode!(call(places[name]))}."
    Enum.join(on_screen ++ named, " ")
  end

  defp call(%{params: params} = place) when params == %{}, do: %{"place" => place.name}
  defp call(place), do: %{"place" => place.name, "params" => Map.new(place.params, fn {name, param} -> {name, param["example"]} end)}
end
