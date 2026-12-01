defmodule SymphonyElixir.PlanComments do
  @moduledoc """
  Whether a person's feedback on a `breakdown` parent's plan revises it.

  A plan under review (the parent in `Plan Review`, none of its open sub-issues promoted out of
  `Backlog`) is revised in place: the Director's answers or changes (`SymphonyElixir.DirectorMoves`)
  send the parent to `Rework`, where the breakdown run edits the plan and returns the parent to
  `Plan Review`, keeping its sub-tickets (see `SymphonyElixir.Linear.Issue.unapproved_plan?/2`). An
  approved plan (the parent in the waiting state, or in `Plan Review` with sub-issues already
  promoted) is not changed that way: a change to it goes through `Rework`. A comment written in
  Linear changes nothing: feedback reaches a ticket through Symphony only.
  """

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.{PlanReview, SubIssueWait}

  @typedoc "`:revise` the plan under review, or `:answer` feedback on an approved plan, which revises nothing."
  @type action :: :revise | :answer

  @doc """
  What feedback on `issue` asks of Symphony: `:revise` for a `breakdown` parent in `Plan Review`
  (`SymphonyElixir.PlanReview`) whose plan was not approved, `:answer` for one whose plan was (in
  the waiting state, or back in `Plan Review` with sub-issues under way), nil otherwise. One ready
  for its close (its sub-issues all terminal, or none left while it waits) is left to its epic
  review.
  """
  @spec action(Issue.t() | term(), Enumerable.t(String.t()), term()) :: action() | nil
  def action(%Issue{state: state} = issue, terminal_states, settings) when is_binary(state) do
    cond do
      not Issue.breakdown?(issue) or SubIssueWait.close_out_ready?(issue, terminal_states, settings) -> nil
      SubIssueWait.in_state?(issue, settings) -> :answer
      not PlanReview.in_state?(state, settings) -> nil
      Issue.waiting_on_sub_issues?(issue, terminal_states) -> :answer
      true -> :revise
    end
  end

  def action(_issue, _terminal_states, _settings), do: nil
end
