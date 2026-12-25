defmodule SymphonyElixir.Conductor.PlanChange do
  @moduledoc """
  A redraft of Grooming's given as a change of the last draft (`plan_change`), so a turn that closes
  two gaps writes the passages it changes and not the whole plan again.

  `apply_to/2` makes the whole plan of it, in the form an answer's `plan` has, which
  `SymphonyElixir.Conductor.Answer` then reads as any plan: the same limits and the same refusals,
  and a draft stored whole (`plan.drafted`), whichever way it was written. What the change does not
  name stands, a check's `id` with it.

  A change may hold:

    * `text_edits`: `{"find": ..., "replace": ...}`, made in order, each on what the ones before it
      left. `find` stands in the plan's `text` exactly once. With `through`, what is replaced goes from
      `find` to the first `through` after it, both included, so a long passage goes without being copied;
    * `checks`: a check of the last draft by its `id`, with only the fields that change, or a new one
      whole, with no `id`; and `removed_checks`, the ids of the ones that go;
    * `sub_tickets`: a sub-ticket of the last draft by its `key`, with only the fields that change (its
      `ask` whole, or `ask_edits` as the text's; its `plan` whole, or a `plan_change` of its own in this same
      form), or a new one whole; and `removed_sub_tickets`, keys;
    * `shape`, `layers`, `parts`, `summary`, `text`, `limits` and `size`, each given whole.

  Anything it cannot do as given refuses the whole change, with every reason.
  """

  @given_whole ~w(shape layers parts summary text limits size)
  @fields @given_whole ++ ~w(text_edits checks removed_checks sub_tickets removed_sub_tickets)
  # What a kept check must hold for Grooming's reader; `SymphonyElixir.TicketPlan.draft/4` carries the rest.
  @read_of_a_check ~w(type setting walked_on)
  @shown_of_a_find 80

  @doc """
  The plan `change` makes of `last_draft`, both as decoded JSON, `last_draft` as Grooming's facts show it
  (`SymphonyElixir.Conductor.Facts.last_draft/1`). Nil when there is none to change.
  """
  @spec apply_to(map(), map() | nil) :: {:ok, map()} | {:error, String.t()}
  def apply_to(_change, nil), do: {:error, "there is no `last_draft` to change: give the whole `plan`"}

  def apply_to(change, last_draft) do
    plan = Map.merge(last_draft, change |> Map.take(@given_whole) |> Map.reject(fn {_field, value} -> is_nil(value) end))

    {text, text_faults} = edited(plan["text"], change["text_edits"], "text_edits")
    {checks, check_faults} = changed_checks(entries(last_draft["checks"]), change)
    {sub_tickets, sub_ticket_faults} = changed_sub_tickets(entries(last_draft["sub_tickets"]), change)

    case unknown_fields(change) ++ text_faults ++ check_faults ++ sub_ticket_faults do
      [] -> {:ok, plan |> Map.merge(%{"text" => text, "checks" => checks}) |> with_sub_tickets(sub_tickets)}
      faults -> {:error, Enum.join(faults, "; ")}
    end
  end

  # A field it does not take is said: left out in silence, a gap would read as closed and stand open.
  defp unknown_fields(change), do: for(field <- Map.keys(change) -- @fields, do: "`plan_change` takes no `#{field}`")

  # The checks in their order, each as it stands or as the change gives it, then the new ones.
  defp changed_checks(checks, change) do
    {given, listed} = list(change, "checks")
    {removed, unremoved} = list(change, "removed_checks")
    {by_id, new} = Enum.split_with(given, &named?(&1, "id"))
    changes = Map.new(by_id, &{&1["id"], &1})
    ids = Enum.map(checks, & &1["id"])

    left = for %{"id" => id} = check <- checks, id not in removed, do: changed_check(check, changes[id])
    {left ++ new, listed ++ unremoved ++ unheld(Map.keys(changes) ++ removed, ids, "check")}
  end

  defp changed_check(check, nil), do: check
  defp changed_check(check, change), do: check |> Map.take(@read_of_a_check) |> Map.merge(change)

  defp changed_sub_tickets(sub_tickets, change) do
    {given, listed} = list(change, "sub_tickets")
    {removed, unremoved} = list(change, "removed_sub_tickets")
    keys = Enum.map(sub_tickets, & &1["key"])
    {by_key, new} = Enum.split_with(given, &(is_map(&1) and &1["key"] in keys))
    changes = Map.new(by_key, &{&1["key"], &1})

    kept = Enum.reject(sub_tickets, &(&1["key"] in removed))
    {left, faults} = kept |> Enum.map(&changed_sub_ticket(&1, changes[&1["key"]])) |> Enum.unzip()
    faults = listed ++ unremoved ++ unheld(removed, keys, "sub-ticket") ++ List.flatten(faults)
    {left ++ keyed(new, keys), faults}
  end

  defp changed_sub_ticket(sub_ticket, nil), do: {sub_ticket, []}

  defp changed_sub_ticket(sub_ticket, change) do
    changed = Map.merge(sub_ticket, Map.drop(change, ["ask_edits", "plan_change"]))
    where = "sub_tickets.#{sub_ticket["key"]}"
    {ask, faults} = edited(changed["ask"], change["ask_edits"], where <> ".ask_edits")
    {changed, plan_faults} = with_plan_change(%{changed | "ask" => ask}, change["plan_change"], where)
    {changed, faults ++ plan_faults}
  end

  defp with_plan_change(sub_ticket, nil, _where), do: {sub_ticket, []}

  defp with_plan_change(%{"plan" => %{} = plan} = sub_ticket, %{} = change, where) do
    # The services a sub-ticket's runs start with are named in its plan; the ticket's own are the answer's.
    {services, change} = Map.split(change, ["services"])

    case apply_to(change, Map.merge(plan, services)) do
      {:ok, plan} -> {%{sub_ticket | "plan" => plan}, []}
      {:error, why} -> {sub_ticket, ["in `plan_change.#{where}`, #{why}"]}
    end
  end

  defp with_plan_change(sub_ticket, _change, where), do: {sub_ticket, ["`plan_change.#{where}.plan_change` must be an object, and that sub-ticket must have a `plan` to change: give its `plan` whole"]}

  # A new sub-ticket takes the first key after the ones the last draft gave: its place may be another's key.
  defp keyed(new, keys) do
    first = keys |> Enum.map(&number/1) |> Enum.max(fn -> 0 end) |> Kernel.+(1)
    for {entry, number} <- Enum.with_index(new, first), do: if(named?(entry, "key") or not is_map(entry), do: entry, else: Map.put(entry, "key", "s#{number}"))
  end

  defp number("s" <> digits) do
    case Integer.parse(digits) do
      {number, ""} -> number
      _other -> 0
    end
  end

  defp number(_key), do: 0

  # A plan of one ticket holds no sub-tickets.
  defp with_sub_tickets(%{"shape" => "split"} = plan, sub_tickets), do: Map.put(plan, "sub_tickets", sub_tickets)
  defp with_sub_tickets(plan, _sub_tickets), do: Map.delete(plan, "sub_tickets")

  # `text` with each edit made on what the ones before it left, and why any was not.
  defp edited(text, nil, _where), do: {text, []}

  defp edited(text, edits, where) when is_list(edits) do
    {text, faults} =
      edits
      |> Enum.with_index(1)
      |> Enum.reduce({text, []}, fn {edit, place}, {text, faults} ->
        case edit(text, edit) do
          {:ok, edited} -> {edited, faults}
          {:error, why} -> {text, ["`plan_change.#{where}[#{place}]` #{why}" | faults]}
        end
      end)

    {text, Enum.reverse(faults)}
  end

  defp edited(text, _edits, where), do: {text, ["`plan_change.#{where}` must be a list"]}

  defp edit(text, %{"find" => find, "replace" => replace} = edit) when is_binary(text) and is_binary(find) and find != "" and is_binary(replace) do
    case String.split(text, find) do
      [before, rest] -> with {:ok, rest} <- after_passage(rest, edit["through"]), do: {:ok, before <> replace <> rest}
      [_whole] -> {:error, ~s(finds "#{shown(find)}" nowhere: copy the words as they stand)}
      parts -> {:error, ~s(finds "#{shown(find)}" #{length(parts) - 1} times: give more of the words around it)}
    end
  end

  defp edit(_text, _edit), do: {:error, "must hold the words to `find` and the ones that `replace` them, both strings"}

  # What stands after the passage that opened just before `rest`: all of it when the passage is `find` alone.
  defp after_passage(rest, nil), do: {:ok, rest}

  defp after_passage(rest, through) when is_binary(through) and through != "" do
    case String.split(rest, through, parts: 2) do
      [_passage, rest] -> {:ok, rest}
      [_whole] -> {:error, ~s(finds no "#{shown(through)}" after its `find`: copy the passage's last words as they stand)}
    end
  end

  defp after_passage(_rest, _through), do: {:error, "must hold the passage's last words in `through`, or leave it out"}

  defp shown(find), do: if(String.length(find) > @shown_of_a_find, do: String.slice(find, 0, @shown_of_a_find) <> "...", else: find)

  defp list(change, field) do
    case change[field] do
      nil -> {[], []}
      entries when is_list(entries) -> {entries, []}
      _other -> {[], ["`plan_change.#{field}` must be a list"]}
    end
  end

  defp unheld(named, held, what), do: for(name <- Enum.uniq(named), name not in held, do: "the last draft holds no #{what} #{inspect(name)}")

  defp named?(entry, field), do: is_map(entry) and is_binary(entry[field]) and entry[field] != ""

  defp entries(nil), do: []
  defp entries(entries), do: entries
end
