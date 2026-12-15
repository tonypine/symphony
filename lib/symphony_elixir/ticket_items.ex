defmodule SymphonyElixir.TicketItems do
  @moduledoc """
  The points a later run of a ticket must answer, recorded on the ticket's record so they reach
  that run as data it fetches, never as text in its prompt.

  The Conductor records them (`SymphonyElixir.Conductor`, its answer's `items`): each one an
  `item.recorded` event with the item's `item_id` (`i1`, `i2`, ... in the ticket's order), the run
  kind that must answer it (`run_kind`: `implementation`, `rework`, `code_review` or `qa`), its
  `text` and the `junction` of the turn that asked. A run of that kind fetches its items with the
  `ticket_items` tool (`SymphonyElixir.AgentTools.TicketLedger`) and answers each with
  `ticket_record`'s `item.answered` (`item_id`, the `answer` and its `evidence`: file and line, test
  or command). An item is `:open` until a run of its kind answers it, then `:answered`, once.

  A Code Review or QA verdict is refused while one of the run kind's items is open
  (`SymphonyElixir.ReviewAgent.Verdict`, `SymphonyElixir.QaAgent.Verdict`), and so is an
  implementation or rework run's hand-off: its `code` or `handoff` step ending `passed` or
  `skipped` (`SymphonyElixir.AgentTools.TicketLedger`). A QA run on a host is held the same way by
  its runner, and its verdict, let through with an item open, is taken as blocked
  (`SymphonyElixir.QaVerification`).

  Every read takes the ticket's issue id or the events a caller already holds.
  """

  alias SymphonyElixir.{RunStore, TicketEvents}
  alias SymphonyElixir.TicketEvents.Event

  @types ["item.recorded", "item.answered"]
  @run_kinds ~w(implementation rework code_review qa)

  @typedoc """
  An item with where it stands: its `id`, the `run_kind` that must answer it, its `text`, the
  `junction` of the Conductor's turn that asked, its event (`event_id`, `at`), its `state` and, once
  answered, the `answered` answer (`answer`, `evidence`, the answer's event, time and run).
  """
  @type item :: %{
          id: String.t(),
          run_kind: String.t(),
          text: String.t(),
          junction: String.t() | nil,
          event_id: String.t() | nil,
          at: DateTime.t() | nil,
          state: :open | :answered,
          answered: map() | nil
        }

  @typedoc "The ticket's issue id, or its events."
  @type ticket :: String.t() | [Event.t()]

  @doc "The run kinds an item may be for."
  @spec run_kinds() :: [String.t()]
  def run_kinds, do: @run_kinds

  @doc "The ticket's items, oldest first, each with where it stands."
  @spec list(ticket()) :: [item()]
  def list(ticket) do
    events = events(ticket)

    answers =
      events
      |> Enum.filter(&(&1.type == "item.answered"))
      |> Enum.reduce(%{}, &Map.put_new(&2, field(&1.payload, :item_id), &1))

    for %Event{type: "item.recorded"} = event <- events do
      id = field(event.payload, :item_id)

      %{
        id: id,
        run_kind: field(event.payload, :run_kind),
        text: field(event.payload, :text),
        junction: field(event.payload, :junction),
        event_id: event.id,
        at: event.at
      }
      |> with_answer(answers[id])
    end
  end

  @doc "The items `run_kind` must answer."
  @spec for_run_kind(ticket(), String.t() | atom() | nil) :: [item()]
  def for_run_kind(ticket, run_kind), do: ticket |> list() |> Enum.filter(&(&1.run_kind == to_string(run_kind)))

  @doc "The ids of the items `run_kind` must answer and has not."
  @spec open_ids(ticket() | nil, String.t() | atom() | nil) :: [String.t()]
  def open_ids(nil, _run_kind), do: []
  def open_ids(ticket, run_kind), do: for(%{state: :open, id: id} <- for_run_kind(ticket, run_kind), do: id)

  @doc """
  Records `items` (each `%{run_kind: ..., text: ...}`) on `repo_key`'s ticket `issue_id`, each as an
  `item.recorded` with the next free id, asked at `junction`. `opts` are
  `SymphonyElixir.TicketEvents.record/5`'s. One recording of a ticket's items runs at a time
  (`locked/2`), so two turns recording at once never take the same id. An item is recorded once per
  run and place in the run's list (its idempotency key is `opts[:run_id]` and its index): a turn
  that records its items again (a retry) records nothing new, and its items keep their ids. Answers
  the events recorded, or those a retry found.
  """
  @type new_item :: %{run_kind: String.t(), text: String.t()}

  @spec record(String.t() | nil, String.t(), [new_item()], String.t() | nil, keyword()) ::
          {:ok, [Event.t()]} | {:error, term()}
  def record(repo_key, issue_id, items, junction, opts \\ []) when is_binary(issue_id) and is_list(items) do
    locked(issue_id, fn -> record_all(repo_key, issue_id, items, junction, opts) end)
  end

  defp record_all(repo_key, issue_id, items, junction, opts) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, index}, {:ok, recorded} ->
      case record_one(repo_key, issue_id, item, junction, Keyword.put(opts, :index, index)) do
        {:ok, event} -> {:cont, {:ok, recorded ++ [event]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # The item under the next free id, read again for each item: one a retry found takes none.
  defp record_one(repo_key, issue_id, item, junction, opts) do
    {index, opts} = Keyword.pop!(opts, :index)
    id = "i#{length(list(issue_id)) + 1}"
    payload = %{item_id: id, run_kind: item.run_kind, text: item.text} |> put_present(:junction, junction)
    TicketEvents.record(repo_key, issue_id, "item.recorded", payload, Keyword.put(opts, :idempotency, idempotency(opts, index, id)))
  end

  # A run's items are keyed by the run and their place in its list; items no run records keep the
  # id's key.
  defp idempotency(opts, index, id) do
    case Keyword.get(opts, :run_id) do
      run_id when is_binary(run_id) -> "item.recorded:#{run_id}:#{index}"
      _none -> "item.recorded:#{id}"
    end
  end

  # One reader-and-writer of a ticket's items at a time, on this node (`SymphonyElixir.DescriptionLock`'s way).
  defp locked(issue_id, record), do: :global.trans({{__MODULE__, issue_id}, self()}, record, [node()], :infinity)

  @doc """
  Whether a run of `run_kind` may answer the item `item_id` of `ticket`: `:ok`, or why not: no such
  item (`:unknown_item`), another run kind's (`{:not_for_run_kind, its run kind}`), or answered
  already (`{:already_answered, the answer's event id}`).
  """
  @spec answerable(ticket(), String.t(), String.t() | atom() | nil) ::
          :ok | {:error, :unknown_item | {:not_for_run_kind, String.t()} | {:already_answered, String.t() | nil}}
  def answerable(ticket, item_id, run_kind) do
    run_kind = to_string(run_kind)

    case Enum.find(list(ticket), &(&1.id == item_id)) do
      nil -> {:error, :unknown_item}
      %{run_kind: kind} when kind != run_kind -> {:error, {:not_for_run_kind, kind}}
      %{state: :answered, answered: answered} -> {:error, {:already_answered, answered.event_id}}
      %{state: :open} -> :ok
    end
  end

  defp with_answer(item, nil), do: Map.merge(item, %{state: :open, answered: nil})

  defp with_answer(item, %Event{payload: payload} = event) do
    answered = %{answer: field(payload, :answer), evidence: field(payload, :evidence), event_id: event.id, at: event.at, run_id: event.run_id}
    Map.merge(item, %{state: :answered, answered: answered})
  end

  defp events(issue_id) when is_binary(issue_id), do: issue_id |> RunStore.list_ticket_events(types: @types) |> List.wrap() |> events()
  defp events(events) when is_list(events), do: Enum.filter(events, &(match?(%Event{}, &1) and &1.type in @types))

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # A payload validated on write has atom keys; a stored record may have kept strings.
  defp field(payload, key), do: Map.get(payload, key, Map.get(payload, Atom.to_string(key)))
end
