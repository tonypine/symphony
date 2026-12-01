defmodule SymphonyElixir.BreakdownReview do
  @moduledoc """
  Acts on a human's review of a `breakdown` parent's plan.

  A breakdown run leaves its sub-issues in `Backlog` and the parent in the configured `Plan Review`
  state (`SymphonyElixir.PlanReview`). The human approves the plan with one move of the parent from
  there to the waiting state (`Waiting on sub-tickets`), and Symphony then moves every sub-issue still in `Backlog` to
  `Todo` in one batch; their stored dependencies keep the order. Moving the parent to `Rework` rejects
  the plan: Symphony cancels the plan's sub-issues still in `Backlog` and runs the breakdown again.
  The plan's sub-issues are the ones created while the parent was worked into `Plan Review`, so a
  sub-issue a person added under the parent before or after that run is left alone.

  The review reads the parent's history from Symphony's record, never from Linear (`history/2`):
  its moves are its `phase.entered` events, and each sub-issue's creation is the `ticket.filed`
  event the parent's run recorded when it filed it, so a sub-issue no run of Symphony's filed (one a
  person added) has none and is never moved. A sub-issue's latest state change is when its own
  record's phase last changed. Only a person's move approves: Symphony records each time it moves a
  parent itself, and a move within a minute of that is not read as the person's. That record
  separates the two ways a parent reaches `Rework` as well: the machine moves it there to revise the
  plan in place when the Director asks for changes or answers its questions
  (`SymphonyElixir.DirectorMoves`), and only a person's own move to `Rework` rejects the plan and
  cancels its sub-issues. A sub-issue is acted on only when it has sat
  in `Backlog` since before that move, which keeps both actions idempotent across polls and restarts:
  a sub-issue a human moves back to `Backlog` later is left alone, and
  so is one created after the move, such as the sub-issues of the re-planned breakdown.
  """

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PlanReview
  alias SymphonyElixir.SubIssueWait
  alias SymphonyElixir.TicketEvents.Event
  alias SymphonyElixir.TransitionGuard

  @backlog_state "Backlog"
  @todo_state "Todo"
  @rework_state "Rework"
  # How far a Linear history entry's time may sit from Symphony's own record of the move it made.
  @own_move_tolerance_s 60
  # Linear names the canceled state either way; the first one the team has is used.
  @canceled_states ["Canceled", "Cancelled"]

  @typedoc "What the review asks of a parent: promote its plan, or cancel it before a re-plan."
  @type action :: :promote | :replace

  @typedoc "A state change of the parent: when it happened and the states it moved between."
  @type state_change :: %{at: DateTime.t(), from: String.t() | nil, to: String.t()}

  @typedoc """
  What the review acts on: the parent's state changes, and each sub-issue with when Symphony filed
  it (nil for one it did not file) and when its record's phase last changed (nil when unknown).
  """
  @type history :: %{
          state_changes: [state_change()],
          sub_issues: [
            %{
              id: String.t() | nil,
              identifier: String.t() | nil,
              state: String.t() | nil,
              created_at: DateTime.t() | nil,
              state_changed_at: DateTime.t() | nil
            }
          ]
        }

  @doc """
  The action a `breakdown` parent with sub-issues in `Backlog` may need: `:promote` in the
  waiting state, `:replace` in `Rework`, nil otherwise.
  """
  @spec action(Issue.t() | term(), term()) :: action() | nil
  def action(%Issue{} = issue, settings) do
    cond do
      backlog_sub_issue_ids(issue) == [] -> nil
      Issue.replanning?(issue) -> :replace
      Issue.breakdown?(issue) and SubIssueWait.in_state?(issue, settings) -> :promote
      true -> nil
    end
  end

  def action(_issue, _settings), do: nil

  @doc "The ids of the issue's sub-issues in `Backlog`, sorted."
  @spec backlog_sub_issue_ids(Issue.t()) :: [String.t()]
  def backlog_sub_issue_ids(%Issue{sub_issues: sub_issues}) when is_list(sub_issues) do
    for(%{id: id, state: state} when is_binary(id) <- sub_issues, state_matches?(state, @backlog_state), do: id)
    |> Enum.sort()
    |> Enum.dedup()
  end

  def backlog_sub_issue_ids(_issue), do: []

  @doc """
  The parent's history as Symphony's record holds it, read from `store` (`SymphonyElixir.RunStore`):
  its moves (`phase.entered`, a second one naming the phase it is already in being no move), and its
  sub-issues with when the parent's run filed each (`ticket.filed`, by identifier) and when each
  one's record last changed phase. A store that can't be read answers its error.
  """
  @spec history(Issue.t(), module()) :: {:ok, history()} | {:error, term()}
  def history(%Issue{id: issue_id, sub_issues: sub_issues}, store) when is_binary(issue_id) do
    case store.list_ticket_events(issue_id, types: ["phase.entered", "ticket.filed"]) do
      {:error, _reason} = error ->
        error

      events ->
        filed =
          for %Event{type: "ticket.filed", payload: %{identifier: identifier}, at: %DateTime{} = at} <- events,
              into: %{},
              do: {identifier, at}

        sub_issues = for %{} = sub_issue <- List.wrap(sub_issues), do: history_sub_issue(sub_issue, filed, store)
        {:ok, %{state_changes: state_changes(events), sub_issues: sub_issues}}
    end
  end

  defp state_changes(events) do
    for(%Event{type: "phase.entered", payload: %{to: to} = payload, at: %DateTime{} = at} <- events, do: %{at: at, from: Map.get(payload, :from), to: to})
    |> Enum.dedup_by(& &1.to)
  end

  defp history_sub_issue(sub_issue, filed, store) do
    %{
      id: Map.get(sub_issue, :id),
      identifier: Map.get(sub_issue, :identifier),
      state: Map.get(sub_issue, :state),
      created_at: Map.get(filed, Map.get(sub_issue, :identifier)),
      state_changed_at: phase_at(Map.get(sub_issue, :id), store)
    }
  end

  defp phase_at(id, store) when is_binary(id) do
    case store.get_ticket_state(id) do
      %{phase_at: %DateTime{} = at} -> at
      _unknown -> nil
    end
  end

  defp phase_at(_id, _store), do: nil

  @doc """
  The sub-issues `action` applies to: those in `Backlog` since before the move that asked for it,
  and for `:replace` only those created by the rejected plan's run, between the parent's state
  change before its latest move to `Plan Review` and that move. With no such move as the parent's
  latest state change (for example a parent Symphony parked from `In Progress`, which nobody
  approved), or no move to `Plan Review` before a rejection, there are none. `own_move_at` is when
  Symphony itself last moved the parent: an approval at that time is Symphony's, and approves
  nothing, and a rejection there is Symphony's own revise of the plan, which rejects nothing.
  """
  @spec sub_issues_to_move(action(), history(), term(), DateTime.t() | nil) :: [map()]
  def sub_issues_to_move(action, %{state_changes: changes, sub_issues: sub_issues}, settings, own_move_at \\ nil) do
    with %DateTime{} = at <- decided_at(action, latest(changes), settings, own_move_at),
         {from, to} <- plan_window(action, changes, at, settings) do
      Enum.filter(sub_issues, &(backlog_since?(&1, at) and created_in?(&1, from, to)))
    else
      nil -> []
    end
  end

  @doc """
  Moves one sub-issue as `action` asks: to `Todo`, or to the team's canceled state. Answers the state
  it entered, so the move's signal names the spelling the team has.
  """
  @spec move(action(), String.t(), module()) :: {:ok, String.t()} | {:error, term()}
  def move(action, sub_issue_id, tracker), do: move(action, sub_issue_id, tracker, %{})

  @doc false
  @spec move(action(), String.t(), module(), map()) :: {:ok, String.t()} | {:error, term()}
  def move(:promote, sub_issue_id, tracker, ctx) do
    with :ok <- TransitionGuard.perform(sub_issue_id, :breakdown_promote, ctx, tracker: tracker), do: {:ok, @todo_state}
  end

  def move(:replace, sub_issue_id, tracker, ctx) do
    Enum.reduce_while(@canceled_states, {:error, :state_not_found}, fn state, _result ->
      case TransitionGuard.perform(sub_issue_id, :breakdown_cancel, Map.put(ctx, :target, state), tracker: tracker) do
        :ok -> {:halt, {:ok, state}}
        {:error, :state_not_found} = error -> {:cont, error}
        error -> {:halt, error}
      end
    end)
  end

  @doc "The state `action` moves sub-issues to, for logs."
  @spec target(action()) :: String.t()
  def target(:promote), do: @todo_state
  def target(:replace), do: hd(@canceled_states)

  @doc "The comment Symphony posts on the parent after moving a batch of its sub-issues."
  @spec comment(action(), [String.t()]) :: String.t()
  def comment(:promote, identifiers), do: "Promoted to #{@todo_state}: #{Enum.join(identifiers, ", ")}"

  def comment(:replace, identifiers),
    do: "Cancelled for re-plan: #{Enum.join(identifiers, ", ")} (restore from #{target(:replace)} if needed)"

  @doc "How the comments Symphony posts on the parent after moving a batch start, to tell them from a person's."
  @spec comment_openers() :: [String.t()]
  def comment_openers, do: ["Promoted to #{@todo_state}:", "Cancelled for re-plan:"]

  defp decided_at(:promote, %{from: from, to: to, at: at}, settings, own_move_at) do
    if PlanReview.in_state?(from, settings) and state_matches?(to, SubIssueWait.state(settings)) and
         not own_move?(at, own_move_at),
       do: at
  end

  # A person's move of the parent to `Rework` rejects the plan. The machine moves the parent there
  # itself to revise it in place when the Director asks for changes, so its own move
  # (`own_move_at`) rejects nothing: only a move Symphony did not make cancels the plan's sub-issues.
  defp decided_at(:replace, %{to: to, at: at}, _settings, own_move_at) do
    if state_matches?(to, @rework_state) and not own_move?(at, own_move_at), do: at
  end

  defp decided_at(_action, nil, _settings, _own_move_at), do: nil

  defp own_move?(at, %DateTime{} = own_move_at), do: abs(DateTime.diff(at, own_move_at)) <= @own_move_tolerance_s
  defp own_move?(_at, nil), do: false

  # When the plan's sub-issues were created: `:promote` takes every sub-issue from before the
  # approval, `:replace` only the run that moved the parent to `Plan Review` before the rejection.
  defp plan_window(:promote, _changes, at, _settings), do: {nil, at}

  defp plan_window(:replace, changes, at, settings) do
    changes
    |> Enum.filter(&(DateTime.compare(&1.at, at) == :lt))
    |> Enum.sort_by(& &1.at, {:desc, DateTime})
    |> Enum.drop_while(&(not PlanReview.in_state?(&1.to, settings)))
    |> case do
      [review, previous | _] -> {previous.at, review.at}
      [review] -> {nil, review.at}
      [] -> nil
    end
  end

  defp created_in?(%{created_at: created_at}, from, to), do: not after?(created_at, to) and not after?(from, created_at)

  defp latest([]), do: nil
  defp latest(changes), do: Enum.max_by(changes, & &1.at, DateTime)

  defp backlog_since?(%{id: id, state: state, created_at: %DateTime{} = created_at} = sub_issue, at)
       when is_binary(id) do
    state_matches?(state, @backlog_state) and not after?(created_at, at) and
      not after?(sub_issue[:state_changed_at], at)
  end

  defp backlog_since?(_sub_issue, _at), do: false

  defp after?(%DateTime{} = time, at), do: DateTime.compare(time, at) == :gt
  defp after?(nil, _at), do: false

  defp state_matches?(state, expected) when is_binary(state) and is_binary(expected),
    do: normalize(state) == normalize(expected)

  defp state_matches?(_state, _expected), do: false

  defp normalize(state), do: state |> String.trim() |> String.downcase()
end
