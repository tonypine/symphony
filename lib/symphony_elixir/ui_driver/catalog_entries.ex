defmodule SymphonyElixir.UiDriver.CatalogEntries do
  @moduledoc """
  A catalog's entries as its adapter lists them (`catalog_list`), matched to the names an agent writes. A
  catalog may name its entries by its own ids (a Storybook's `pageband`, `with-lead`), and an agent writes
  the names the code has (`PageBand`, `WithLead`): the two are the same name when only case, spaces, dashes
  and underscores set them apart.
  """

  @doc """
  The component and state of `asked` as the catalog lists them, when a listed name fits: the same name, else
  the one that is it but for case, spaces, dashes and underscores. A name that fits none, or several, stays as
  asked, for the adapter to refuse.
  """
  @spec listed_names([%{String.t() => term()}], %{String.t() => String.t()}) :: %{String.t() => String.t()}
  def listed_names(entries, %{"component" => component, "state" => state}) do
    listed = listed_name(Enum.map(entries, & &1["component"]), component)
    states = Enum.find_value(entries, [], &(&1["component"] == listed && &1["states"]))
    %{"component" => listed, "state" => listed_name(states, state)}
  end

  defp listed_name(names, asked) do
    case Enum.filter(names, &(plain(&1) == plain(asked))) do
      [one] -> one
      _none_or_several -> asked
    end
  end

  defp plain(name), do: name |> String.downcase() |> String.replace(~r/[-_\s]+/, "")
end
