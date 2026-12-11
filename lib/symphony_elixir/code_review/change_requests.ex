defmodule SymphonyElixir.CodeReview.ChangeRequests do
  @moduledoc """
  The change requests of a ticket's Code Reviews, read from its events (oldest first).

  A change request stands until a review approves the change, QA judges it, or the Director restarts
  the ticket, which starts a new change. What the standing ones
  asked for is what the next review checks (`SymphonyElixir.ReviewAgent.EarlierReview`) and what the
  rework run's findings step prints (`SymphonyElixir.PhaseSteps.Findings`): their findings and the
  major gaps of their traces, less what a later review marked closed.
  """

  alias SymphonyElixir.{ReviewAgent, RunStore, TraceRecord}
  alias SymphonyElixir.TicketEvents.{Event, VerdictFacts}

  @decision_signal "decision returned"
  @restart_signal "restart"
  @event_types ["verdict.recorded", "phase.entered", "note"]
  @segment_chars 200
  # As long as a trace keeps them (`SymphonyElixir.TraceRecord`).
  @text_chars 5_000

  @typedoc """
  One thing a change request asked for, in the shape of a trace's gap
  (`t:SymphonyElixir.TraceRecord.gap/0`). Its id names the change request, by its place among the
  ticket's events (`seq`), and the finding (`r41f2`), the gap (`r41g1`) or the comment (`r41c1`): a
  finding that could not be placed, or any comment of a request with neither. It stays the same
  whichever of the ticket's events are read.
  """
  @type requested_change :: %{
          required(:id) => String.t(),
          required(:missing) => String.t(),
          optional(atom()) => String.t()
        }

  @doc "The ticket's events the other functions read, from Symphony's store."
  @spec events(String.t() | nil) :: {:ok, [Event.t()]} | {:error, term()}
  def events(issue_id) do
    case RunStore.list_ticket_events(issue_id, types: @event_types) do
      events when is_list(events) -> {:ok, events}
      {:error, _reason} = error -> error
    end
  end

  @doc "The events of the change requests that stand, oldest first."
  @spec standing([Event.t()]) :: [Event.t()]
  def standing(events) do
    events |> Enum.reverse() |> Enum.take_while(&(not settled?(&1))) |> Enum.filter(&change_request?/1) |> Enum.reverse()
  end

  @doc "What the standing change requests asked for that no later one marked closed, oldest first."
  @spec open([Event.t()]) :: [requested_change()]
  def open(events) do
    events
    |> standing()
    |> Enum.reduce([], fn event, open ->
      closed = closed_ids(event)
      Enum.reject(open, &(&1.id in closed)) ++ requested_changes(event)
    end)
  end

  @doc "How many change requests the reviews made since the last approval, decision of the Director or restart."
  @spec unsettled_count([Event.t()]) :: non_neg_integer()
  def unsettled_count(events) do
    events |> Enum.reverse() |> Enum.take_while(&(not (approval?(&1) or decision?(&1) or restart?(&1)))) |> Enum.count(&change_request?/1)
  end

  @doc "The requested changes as a list, one line each."
  @spec render([requested_change()]) :: String.t()
  def render(requested_changes), do: Enum.map_join(requested_changes, "\n", &line/1)

  defp line(%{id: id, missing: missing} = change) do
    where = if change[:segment], do: " (#{change.segment})", else: ""
    fix = if change[:suggested_fix], do: " Suggested fix: #{change.suggested_fix}", else: ""
    "- [#{id}] #{missing}#{where}#{fix}"
  end

  defp settled?(event), do: approval?(event) or verdict_of?(event, "qa") or restart?(event)

  defp approval?(event), do: verdict_of?(event, "code_review") and field(event.payload, :outcome) == "approve"

  defp change_request?(event), do: verdict_of?(event, "code_review") and field(event.payload, :outcome) == "request_changes"

  defp verdict_of?(%Event{type: "verdict.recorded", payload: payload}, kind), do: field(payload, :kind) == kind and is_nil(field(payload, :signal))
  defp verdict_of?(_event, _kind), do: false

  defp decision?(%Event{payload: payload}), do: field(payload, :signal) == @decision_signal

  defp restart?(%Event{payload: payload}), do: field(payload, :signal) == @restart_signal

  defp closed_ids(%Event{payload: payload}) do
    for mark <- field(trace(payload), :earlier) || [], field(mark, :state) == "closed", do: field(mark, :id)
  end

  defp requested_changes(%Event{payload: payload, seq: seq}) do
    findings = payload |> VerdictFacts.findings() |> Enum.map(&finding/1) |> identified("r#{seq}f")
    gaps = payload |> trace() |> TraceRecord.majors() |> Enum.map(&gap/1) |> identified("r#{seq}g")
    comments = payload |> field(:comments) |> List.wrap()

    # The comments say the findings and the open gaps again, but for the findings that could not be placed.
    comments = if findings == [] and TraceRecord.open_majors(trace(payload)) == [], do: comments, else: Enum.filter(comments, &ReviewAgent.unplaced?/1)
    findings ++ gaps ++ (comments |> Enum.map(&requested(&1, nil, nil)) |> identified("r#{seq}c"))
  end

  defp finding(finding), do: requested(finding[:summary], place(finding), finding[:suggested_fix])

  defp gap(gap), do: requested(field(gap, :missing), nil, field(gap, :suggested_fix))

  defp requested(missing, segment, suggested_fix) do
    texts = [
      missing: cut(missing || "", @text_chars),
      segment: cut(segment, @segment_chars),
      suggested_fix: cut(suggested_fix, @text_chars)
    ]

    for {name, text} <- texts, text != nil, into: %{severity: "major"}, do: {name, text}
  end

  defp place(%{file: file, line_range: %{start: first, end: last}}), do: "#{file}:#{first}-#{last}"
  defp place(finding), do: finding[:file]

  defp identified(changes, prefix), do: for({change, number} <- Enum.with_index(changes, 1), do: Map.put(change, :id, "#{prefix}#{number}"))

  defp trace(payload), do: field(payload, :trace) || %{}

  defp cut(nil, _max), do: nil
  defp cut(text, max), do: String.slice(text, 0, max)

  defp field(map, name), do: Map.get(map, name, Map.get(map, Atom.to_string(name)))
end
