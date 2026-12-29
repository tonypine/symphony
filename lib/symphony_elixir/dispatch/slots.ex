defmodule SymphonyElixir.Dispatch.Slots do
  @moduledoc """
  The dispatch slots: how many tickets Symphony works at once (`execution.max_concurrent_agents`,
  written `execution.concurrency.max_total` in `symphony.yml`), and which ticket holds each.

  - A slot belongs to a ticket, never to one agent turn: a ticket takes a slot when its first run is
    dispatched and holds it until it is done, whatever its phase (coding, review, QA, CI, a build,
    Merging), between its runs, on a machine step, while it waits on the person and while it waits
    on another ticket (its own sub-tickets, a stored dependency, a run's block report, a fix ticket,
    a competing pull request, an app update carrying a dependency's fix). A ticket that holds a slot
    is in progress; that is the only meaning of in progress.
  - A ticket gives up its slot only when it is done (a terminal state), leaves the active states (a
    person moved it to Backlog, or it was removed or unassigned), or when a person stops it without
    a question (`releases?/2`). One more case (TP-1635): a ticket that has not started (still in
    Todo) and gets a stored dependency on a ticket that is not done and not in progress gives back
    the slot it was given, in the cycle the dependency's write asks for, so the dependency starts
    through that slot; it keeps its place in the queue and starts in its order once the dependency
    is done.
  - A ticket's sub-tickets run through its slot, whether or not it has work of its own: a sub-ticket
    whose nearest ancestor in progress holds a slot (`through/3`) starts on that slot, and the
    ticket and its first sub-ticket in progress count as one. Each further sub-ticket in progress at
    the same time takes one extra slot, returned when that sub-ticket is done; the ticket keeps
    exactly one slot between its sub-tickets and through its waits (`used/2`, `cost/3`). A fix ticket
    filed for a ticket in the middle of its work is its sub-ticket, so it runs through that slot too.
    The rule holds at any depth: a sub-ticket of a sub-ticket runs through the slot of the ticket at
    the top of its tree (its top ancestor in progress), and a parent in the middle of the tree that
    waits on its own sub-tickets holds no slot of its own, costs none and holds nothing back. The
    orchestrator's `parents` map names a ticket's parent as its own record does, from the read that
    files it, so a sub-ticket that never ran keeps its chain to the top.
  - A ticket that holds a slot lends it to a ticket it waits on outside its own tree (the ticket
    its pause waits on, an open stored dependency): the orchestrator names the holder as that
    ticket's parent in the map it gives `through/3`, `used/2` and `cost/3`, so with one slot the
    holder never waits on a ticket no slot is free for. A sibling under the same ancestor borrows it
    too: the holder already counts as that ancestor's sub-ticket in progress, so inside one epic one
    sub-ticket waiting on another never blocks it. The holder's own ancestor borrows nothing. The
    loan is stored on the borrower's record as it takes the slot (`slot_lent_by`), and cleared when
    the holder no longer waits on it, when the holder gives its slot up or when the borrower does. A
    borrower stored before loans were is known by its slot: it has the number of the holder that
    waits on it and took it later (`shares_lent_slot?/2`), as only a borrower is given a number
    another ticket holds.
  - Two tickets never work one slot side by side. When the slots in use pass the count and two
    holders that run through neither one have the same number (a loan that ended while its borrower
    still worked, or one a restart lost before loans were stored), no run is stopped: neither starts
    a run while the other has one (`list_side_by_side_holders/3`), and the one that took the number later gives it
    up, with the tickets that work through it, once none of them has a run (`list_late_takers/2`).
  - No agent turn and no machine step runs for a ticket that holds no slot. A ticket without one
    starts only on a free slot or through its ancestor's; one that holds a slot always starts its
    next run.
  - A free slot goes in the stored queue order (`SymphonyElixir.Dispatch.Queue`), where sub-tickets
    sit right after their parent, to the first ticket that can start: for the parent at the top, its
    next sub-ticket whose dependencies are met; when it has none ready, the next ticket down. The
    first ticket of the queue, when it holds no slot and cannot start only because it waits on a
    stored dependency or on its sub-tickets (`waits_in_slot?/1`), takes the free slot with no run and
    waits there; its run starts once the wait is over. A ticket held only until its hosts have room
    (`SymphonyElixir.Dispatch.HostHold.ends_by_itself?/1`) is still the first: one below it that
    waits takes no slot. With no slot free, a ticket that needs one waits for it, not for the hosts. A ticket that has not started does so on a
    dependency only when that dependency runs on a slot of its own or is done and waits for its
    release: one that waits on a dependency that needs a slot takes none, so the dependency, its
    own or a sibling under the same epic, goes first through that slot (TP-1635). With nothing
    running and a ticket that can start in the queue, the free slot always goes to it. Whatever asks
    for a start (a pass, a retry coming due, a pause lifting) gives the free slot this way: a retry
    on a ticket that holds no slot, with a candidate ahead of it in the queue, waits for a slot with
    its attempt and asks for a cycle, whose pass decides (TP-1660).
  - A slot in use is not a free one: while a parent holds it, the parent's next sub-ticket goes before
    any ticket that needs a slot of its own, one at the top of the queue included. `list_in_turn/4`
    gives the tickets in line in that order, and the dispatch order read numbers them by it.
  - Nothing else limits the slots: landing has no allowance of its own, no phase has a limit of its
    own, and no slot is reserved for epics.
  - Each slot has a number, from 1: a ticket that takes a slot gets the lowest number no holder uses
    (`free_number/1`), and a sub-ticket that runs through its ancestor's slot shares that slot's
    number. A holder keeps its number until it gives the slot up, a lowered slot count included.
    Holders stored before slots had numbers get them in the order they took their slots
    (`number_holders/1`).
  - A person's Start takes a slot and never runs one over the count
    (`SymphonyElixir.Orchestrator.start_issue/4`): the slot it names, else a free one, else the one
    taken most recently (`takeover/1`, the least work lost). Taking a slot over stops every run that
    works through it (`working_through/3`) and puts the ticket that held it at the head of the
    queue. A person's Stop frees the ticket's slot at once.
  - A ticket in a slot that is done gives it up in the handling that sees it done, with a live run
    or between its runs, and a cycle runs at once: an epic keeps the slot its sub-ticket worked
    through, and its next sub-ticket that can start takes it; an ordinary ticket's slot is free for
    the queue. The open streams hear of the end and of each slot given then
    (`SymphonyElixirWeb.ObservabilityPubSub.broadcast_queue_change/2`).

  The holders are kept on the ticket records (`slot_held_since`, `slot_number` and `slot_lent_by`,
  `SymphonyElixir.RunStore`), so a restart keeps them, their numbers and their loans; the orchestrator holds its
  copy and decides with it. Everything else asks
  `held?/1` of the record: the pull request upkeep acts only for a ticket that holds a slot
  (`SymphonyElixir.PrWatch.Repo`), and a ticket without one has its upkeep recorded as a wait for
  a slot, which the orchestrator ends by giving it one when one is free.
  """

  @typedoc "A slot holder as the reads show it."
  @type holder :: %{
          issue_id: String.t(),
          identifier: String.t() | nil,
          state: String.t() | nil,
          repo_key: String.t() | nil,
          since: DateTime.t() | nil,
          slot: pos_integer() | nil,
          running: boolean()
        }

  @doc """
  Whether the ticket of `record` holds a slot: its record says since when it holds one
  (`slot_held_since`), as the orchestrator writes it when it gives the slot and when it takes it
  back. The one answer every caller outside the orchestrator reads; no record holds none.
  """
  @spec held?(map() | nil) :: boolean()
  def held?(%{slot_held_since: %DateTime{}}), do: true
  def held?(_record), do: false

  @doc """
  Whether a dispatch gate closed on a ticket that holds a slot gives the slot up: the gate's
  `{reason, rule, gate}` (`nil` when every gate is open) and the reasons of the ticket's pause.

  It does only when the ticket is no longer a candidate (terminal, out of the active states,
  unassigned) or a person stopped it. A stop that comes with a question (the Conductor stops a run
  whose ticket it asked the person about) waits on the person, and keeps the slot. Every wait on
  another ticket keeps it too: its sub-tickets, a stored dependency (`:depends_on`,
  `SymphonyElixir.Dispatch.DependsOn`), an app update carrying a dependency's fix, a pause on
  another ticket (a run's block report, a fix ticket, a competing pull request). So does any other
  gate (a question, a decision, CI, a build, a usage limit, a pause of Symphony or a provider, the
  priority filter). The orchestrator alone takes back the slot of a ticket that has not started and
  waits on a dependency that needs that slot, since that needs the slots in progress.
  """
  @spec releases?({term(), term(), term()} | nil, [map()]) :: boolean()
  def releases?(nil, _pause_reasons), do: false
  def releases?({_reason, _rule, :not_candidate}, _pause_reasons), do: true
  def releases?({_reason, :not_assigned, _gate}, _pause_reasons), do: true

  def releases?({_reason, _rule, :paused}, pause_reasons) when is_list(pause_reasons) do
    Enum.any?(pause_reasons, &SymphonyElixir.Pauses.stop_reason?/1) and not Enum.any?(pause_reasons, &match?(%{kind: :question}, &1))
  end

  def releases?(_gate, _pause_reasons), do: false

  @doc """
  Whether the gate a ticket without a slot is held by lets it take the free slot with no run and
  wait there when it is the first of the queue: it waits on a stored dependency or on its own
  sub-tickets. The orchestrator passes over a ticket that has not started and waits on a dependency
  that needs a slot, as that needs the slots in progress.
  """
  @spec waits_in_slot?({term(), term(), term()} | nil) :: boolean()
  def waits_in_slot?({_reason, nil, gate}) when gate in [:depends_on, :sub_tickets], do: true
  def waits_in_slot?(_gate), do: false

  @doc """
  The ticket `issue_id` runs through: its nearest ancestor that is `in_progress` (holds a slot or
  has a run), from `parents` (issue id to its parent's issue id); nil when none is. A ticket in a
  parent cycle has no ancestors.
  """
  @spec through(String.t(), MapSet.t(), %{String.t() => String.t()}) :: String.t() | nil
  def through(issue_id, %MapSet{} = in_progress, parents) when is_map(parents) do
    issue_id |> ancestors(parents) |> Enum.find(&MapSet.member?(in_progress, &1))
  end

  @doc "The ids from the ticket's parent up to its top-level ancestor, from `parents`; none when the walk meets a cycle."
  @spec ancestors(String.t(), %{String.t() => String.t()}) :: [String.t()]
  def ancestors(issue_id, parents) when is_map(parents), do: ancestors(issue_id, parents, [issue_id], [])

  defp ancestors(issue_id, parents, seen, acc) do
    case Map.get(parents, issue_id) do
      nil -> Enum.reverse(acc)
      parent -> if parent in seen, do: [], else: ancestors(parent, parents, [parent | seen], [parent | acc])
    end
  end

  @doc """
  The slots the tickets `in_progress` use, with `parents` (issue id to its parent's issue id): a
  ticket that runs through an ancestor's slot (`through/3`) adds none for the first of them, so each
  ticket in progress with no other running through it uses one. A parent and its one sub-ticket in
  progress use one slot; two sub-tickets in progress at once use two.
  """
  @spec used(Enumerable.t(), %{String.t() => String.t()}) :: non_neg_integer()
  def used(in_progress, parents) when is_map(parents) do
    set = MapSet.new(in_progress)
    throughs = for id <- set, through = through(id, set, parents), into: MapSet.new(), do: through
    Enum.count(set, &(not MapSet.member?(throughs, &1)))
  end

  @doc """
  The slots `issue_id` would add to the ones the tickets `in_progress` use (`used/2`) if it started
  now: 0 when it is in progress already, or runs through an ancestor's slot no other sub-ticket uses;
  1 otherwise.
  """
  @spec cost(String.t(), Enumerable.t(), %{String.t() => String.t()}) :: non_neg_integer()
  def cost(issue_id, in_progress, parents) when is_map(parents) do
    set = MapSet.new(in_progress)
    if MapSet.member?(set, issue_id), do: 0, else: max(used(MapSet.put(set, issue_id), parents) - used(set, parents), 0)
  end

  @doc """
  The slots the reads report (`slots` of `GET /api/v1/dispatch/order` and `GET /api/v1/home`):
  `total` (the slot count), `used` (`used/2`: a parent and the sub-ticket running through its slot
  use one; one per holder when not given), `free` and the `holders`, the longest held first, each
  with its slot's number (`slot`, nil for a pull request's run, which holds none). It
  keeps the keys the reads had before (`work_used`, `work_free`, `finishing` and `epic_lanes`, the
  last two empty), so a client that reads them still decodes the payload.
  """
  @spec read(non_neg_integer(), [holder()], map(), non_neg_integer() | nil) :: map()
  def read(total, holders, concurrency, used \\ nil) when is_integer(total) and is_list(holders) do
    used = used || length(holders)
    free = max(total - used, 0)

    %{
      total: total,
      used: used,
      free: free,
      holders: Enum.sort_by(holders, &{since_key(&1.since), &1.identifier || &1.issue_id}),
      concurrency: concurrency,
      work_used: used,
      work_free: free,
      finishing: %{slots: 0, used: 0, running: []},
      epic_lanes: %{max_total: nil, lanes: [], queued_epics: [], shared: %{slots: nil, used: used}}
    }
  end

  @doc "The lowest slot number, from 1, that none of the numbers `taken` uses."
  @spec free_number(Enumerable.t()) :: pos_integer()
  def free_number(taken) do
    set = MapSet.new(taken)
    Enum.find(Stream.iterate(1, &(&1 + 1)), &(not MapSet.member?(set, &1)))
  end

  @doc """
  Numbers for the holders that have none (stored before slots had numbers), by issue id: in the
  order they took their slots, each gets the lowest number neither a numbered holder nor an earlier
  one uses. `holders` maps an issue id to a holder with `since` and `slot`.
  """
  @spec number_holders(%{String.t() => map()}) :: %{String.t() => pos_integer()}
  def number_holders(holders) when is_map(holders) do
    taken = for {_id, %{slot: number}} <- holders, is_integer(number), do: number

    holders
    |> Enum.reject(fn {_id, holder} -> is_integer(Map.get(holder, :slot)) end)
    |> Enum.sort_by(fn {id, holder} -> {since_key(Map.get(holder, :since)), id} end)
    |> Enum.reduce({%{}, taken}, fn {id, _holder}, {numbers, taken} ->
      number = free_number(taken)
      {Map.put(numbers, id, number), [number | taken]}
    end)
    |> elem(0)
  end

  @doc """
  The slot a Start takes over when no slot is free and none is named: of `owners` (`{issue_id,
  since}`, the tickets whose own slot it is), the one taken most recently, so the least work is lost;
  nil when there is none. A slot whose time is unknown goes last.
  """
  @spec takeover([{String.t(), DateTime.t() | nil}]) :: String.t() | nil
  def takeover(owners) when is_list(owners) do
    case Enum.max_by(owners, fn {id, since} -> {recent_key(since), id} end, fn -> nil end) do
      {id, _since} -> id
      nil -> nil
    end
  end

  defp recent_key(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp recent_key(_none), do: -1

  @doc """
  The ticket whose own slot `issue_id` works through, of the tickets `in_progress` (`parents` as for
  `through/3`): its top ancestor in progress, through each nearest one in turn; itself when it runs
  through none.
  """
  @spec owner(String.t(), Enumerable.t(), %{String.t() => String.t()}) :: String.t()
  def owner(issue_id, in_progress, parents) when is_map(parents) do
    issue_id |> through_chain(MapSet.new(in_progress), parents) |> List.last() || issue_id
  end

  @doc """
  The number of the slot `issue_id` shares as it takes one: its slot owner's (`owner/3`, of the
  tickets `in_progress`), when the only `holders` (issue id to a holder with `slot`) with that number
  are the tickets it runs through. Nil when it runs through no ticket's slot, when the owner's number
  is not known, or when another ticket works on that number (a sibling: `issue_id` then takes a slot
  of its own). So the sub-ticket that starts after the one sharing its parent's slot is done takes
  the parent's number, whichever of its siblings still work on theirs.
  """
  @spec shared_number(String.t(), %{String.t() => map()}, Enumerable.t(), %{String.t() => String.t()}) ::
          pos_integer() | nil
  def shared_number(issue_id, holders, in_progress, parents) when is_map(holders) and is_map(parents) do
    chain = through_chain(issue_id, MapSet.new(in_progress), parents)
    number = chain != [] && get_slot_number(holders, List.last(chain))
    alone? = is_integer(number) and Enum.all?(holders, fn {id, holder} -> Map.get(holder, :slot) != number or id == issue_id or id in chain end)
    if alone?, do: number
  end

  @doc """
  The tickets in line `issue_ids` (in queue order) in the order the slots go to them, with the tickets
  `in_progress` in `total` slots (`parents` as for `through/3`): the one answer to which ticket is
  next while no slot is free.

  A slot in use stays with the ticket that holds it: the next run on it is its own, then its
  sub-tickets', the ones deepest under it first, and only once it is done does it go down the queue.
  So when every slot in use has a ticket in line that works through it, those tickets come first and
  the ones that need a slot of their own follow, each group in queue order. With a slot free, or one
  in use that goes down the queue when its ticket ends (nothing in line works through it, or it is
  the extra slot of a parent's second sub-ticket), the queue order stands.
  """
  @spec list_in_turn([String.t()], Enumerable.t(), %{String.t() => String.t()}, non_neg_integer()) :: [String.t()]
  def list_in_turn(issue_ids, in_progress, parents, total) when is_list(issue_ids) and is_map(parents) do
    set = MapSet.new(in_progress)
    used = used(set, parents)
    owners = MapSet.new(set, &owner(&1, set, parents))
    kept = issue_ids |> MapSet.new(&owner(&1, set, parents)) |> MapSet.intersection(owners)

    if used >= total and used == MapSet.size(owners) and MapSet.equal?(kept, owners),
      do: Enum.sort_by(issue_ids, &(-depth_in_slot(&1, set, parents))),
      else: issue_ids
  end

  # How deep in a slot in use the ticket works: 0 for one that needs a slot of its own.
  defp depth_in_slot(issue_id, set, parents) do
    own = if MapSet.member?(set, issue_id), do: 1, else: 0
    own + length(through_chain(issue_id, set, parents))
  end

  @doc """
  The tickets in progress that work through `holder`'s slot: it and every ticket in progress that
  runs through it, directly or through another one (`through/3` in turn). A Start that takes the
  slot over stops each of them.
  """
  @spec working_through(String.t(), Enumerable.t(), %{String.t() => String.t()}) :: [String.t()]
  def working_through(holder, in_progress, parents) when is_map(parents) do
    set = in_progress |> MapSet.new() |> MapSet.put(holder)
    set |> Enum.filter(&(&1 == holder or holder in through_chain(&1, set, parents))) |> Enum.sort()
  end

  @doc """
  Whether the holder `borrower` works in the slot `lender` took before it: they have the same number
  and `borrower` took it later. With `lender` waiting on `borrower`, that is a loan, also for a
  borrower stored before its record named the lender.
  """
  @spec shares_lent_slot?(map() | nil, map()) :: boolean()
  def shares_lent_slot?(%{slot: number, since: %DateTime{} = borrowed}, %{slot: number, since: %DateTime{} = taken}) when is_integer(number),
    do: DateTime.after?(borrowed, taken)

  def shares_lent_slot?(_borrower, _lender), do: false

  @doc """
  The other `holders` (issue id to a holder with `slot`) with the number of `issue_id`'s slot that it
  neither runs through nor has running through it (`parents` as for `through/3`): the tickets it would
  work side by side with in one slot.
  """
  @spec list_side_by_side_holders(String.t(), %{String.t() => map()}, %{String.t() => String.t()}) :: [String.t()]
  def list_side_by_side_holders(issue_id, holders, parents) when is_map(holders) and is_map(parents) do
    set = holders |> Map.keys() |> MapSet.new()
    number = get_slot_number(holders, issue_id)

    for {id, %{slot: ^number}} <- holders,
        is_integer(number) and id != issue_id,
        id not in through_chain(issue_id, set, parents),
        issue_id not in through_chain(id, set, parents),
        do: id
  end

  @doc """
  The `holders` that took a slot number while another ticket already worked in that slot: of the
  holders that run through the same ticket (or through none) with the same number, each one but the
  first that took it.
  """
  @spec list_late_takers(%{String.t() => map()}, %{String.t() => String.t()}) :: [String.t()]
  def list_late_takers(holders, parents) when is_map(holders) and is_map(parents) do
    set = holders |> Map.keys() |> MapSet.new()

    holders
    |> Enum.filter(fn {id, _holder} -> get_slot_number(holders, id) end)
    |> Enum.group_by(fn {id, holder} -> {through(id, set, parents), holder.slot} end)
    |> Enum.flat_map(fn {_place, sharing} ->
      sharing |> Enum.sort_by(fn {id, holder} -> {since_key(Map.get(holder, :since)), id} end) |> Enum.drop(1) |> Enum.map(&elem(&1, 0))
    end)
  end

  defp get_slot_number(holders, issue_id) do
    case Map.get(holders, issue_id) do
      %{slot: number} when is_integer(number) -> number
      _none -> nil
    end
  end

  # The tickets `issue_id` runs through, nearest first: its nearest ancestor in progress, that one's, and so on.
  defp through_chain(issue_id, set, parents) do
    case through(issue_id, set, parents) do
      nil -> []
      via -> [via | through_chain(via, set, parents)]
    end
  end

  defp since_key(%DateTime{} = at), do: {0, DateTime.to_unix(at, :microsecond)}
  defp since_key(_none), do: {1, 0}

  @doc "The issue ids of the holders in a `read/3` (nil before the first walk), as a map of id to true: the tickets in progress."
  @spec holder_ids(map() | nil) :: %{optional(term()) => true}
  def holder_ids(%{holders: holders}) when is_list(holders), do: Map.new(holders, &{&1.issue_id, true})
  def holder_ids(_slots), do: %{}
end
