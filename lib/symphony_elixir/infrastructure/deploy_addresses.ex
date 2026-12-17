defmodule SymphonyElixir.Infrastructure.DeployAddresses do
  @moduledoc """
  A deploy as each of its addresses sees it. A version has one address for each web app that has one: the first is in the
  deploy's `address`, its web app in its plan's `public`, and the others are in `more_addresses`, each with its `public`
  and, once it was looked at, its `address_check`.

  Switching an address, putting it back and keeping it are work on one address. `each/1` gives the deploy once for each,
  every time with that one in the first place and `address_slot` saying which it is, and `changes/2` puts what was done to
  it back where it is kept.
  """

  @address_fields [:address, :address_check]

  @typedoc "A deploy with one of its addresses in the first place; `address_slot` is nil for its own first, else its place in `more_addresses`."
  @type seen :: map()

  @doc "`deploy` as each of its addresses sees it; as it is when it has none."
  @spec each(map()) :: [seen()]
  def each(deploy) do
    more = for {address, slot} <- Enum.with_index(Map.get(deploy, :more_addresses) || []), do: seen(deploy, address, slot)
    [Map.put(deploy, :address_slot, nil) | more]
  end

  defp seen(deploy, address, slot) do
    {check, address} = Map.pop(address, "address_check")
    {public, address} = Map.pop(address, "public")
    Map.merge(deploy, %{address: address, address_check: check, address_slot: slot, plan: Map.put(deploy.plan, "public", public)})
  end

  @doc "`changes` of `seen` as changes of its deploy's `row`, which may have moved on since."
  @spec changes(map(), seen(), map()) :: map()
  def changes(row, seen, changes) do
    case Map.get(seen, :address_slot) do
      nil -> changes
      slot -> changes |> Map.drop(@address_fields) |> Map.merge(slot_changes(row, slot, Map.take(changes, @address_fields)))
    end
  end

  defp slot_changes(_row, _slot, changes) when changes == %{}, do: %{}

  defp slot_changes(row, slot, changes) do
    kept = Enum.at(row.more_addresses, slot)

    address =
      Map.merge(Map.get(changes, :address) || Map.drop(kept, ["address_check", "public"]), %{"public" => kept["public"], "address_check" => Map.get(changes, :address_check, kept["address_check"])})

    %{more_addresses: List.replace_at(row.more_addresses, slot, address)}
  end

  @doc "The deploy's addresses as its plan has them, for its row: the first, and the others each with its web app."
  @spec planned(map()) :: %{address: map() | nil, more_addresses: [map()]}
  def planned(plan) do
    %{address: plan["address"], more_addresses: for(%{"address" => address, "public" => public} <- plan["more_addresses"] || [], do: Map.put(address, "public", public))}
  end

  @doc "The names the addresses of `deploy` have."
  @spec hostnames(map()) :: [String.t()]
  def hostnames(deploy), do: for(%{address: %{"hostname" => hostname}} <- each(deploy), do: hostname)
end
