defmodule SymphonyElixir.RunClaim do
  @moduledoc """
  The claim a run makes before its first agent turn: a ticket still in `Todo` moves to
  `In Progress` (`SymphonyElixir.TransitionGuard`'s `:claim`), so the run works on a ticket already
  in progress. A ticket in any other state, and a pull request run (`prompt_mode: :pr`), are left as
  they are.

  The move waits out a rate limit or a dropped connection
  (`SymphonyElixir.Linear.TransientRetry`, with the run's `:linear_retry_opts`) instead of failing
  the run.
  """

  alias SymphonyElixir.{Linear.Issue, Linear.TransientRetry, TicketSignals, TransitionGuard}

  @in_progress_state "In Progress"
  @todo_state "todo"

  @type result :: {:ok, Issue.t()} | {:error, {:run_claim_failed, term()}}

  @doc """
  Moves `issue` to `In Progress` when it is in `Todo`, and returns it in the state it now has.
  `opts`: `:prompt_mode` (`:pr` claims nothing), `:linear_retry_opts`, and `:repo_key` for a ticket
  that names no repository of its own.
  """
  @spec ensure_in_progress(Issue.t(), keyword()) :: result()
  def ensure_in_progress(%Issue{id: issue_id, state: state} = issue, opts) when is_list(opts) do
    if is_binary(issue_id) and todo_state?(state) and not pr_mode?(opts),
      do: claim(issue, opts),
      else: {:ok, issue}
  end

  defp claim(%Issue{id: issue_id, identifier: identifier} = issue, opts) do
    move = fn -> TransitionGuard.perform(issue_id, :claim, %{repo_key: Map.get(issue, :repo_key)}) end
    label = "moving issue_id=#{issue_id} issue_identifier=#{identifier} to #{@in_progress_state}"

    case TransientRetry.run(move, opts |> Keyword.get(:linear_retry_opts, []) |> Keyword.put(:label, label)) do
      :ok ->
        record_claim_signal(issue, opts)
        {:ok, %{issue | state: @in_progress_state}}

      {:error, reason} ->
        {:error, {:run_claim_failed, reason}}
    end
  end

  # Best-effort recording of the Todo -> In Progress claim into the ticket's signals ledger (inert;
  # a store failure never changes the move). Runs only after the move has succeeded.
  defp record_claim_signal(%Issue{id: issue_id} = issue, opts) do
    repo_key = issue.repo_key
    repo_key = if is_binary(repo_key) and repo_key != "", do: repo_key, else: Keyword.get(opts, :repo_key)

    TicketSignals.record(repo_key, issue_id, "claim", %{from: issue.state, to: @in_progress_state})
  end

  defp pr_mode?(opts), do: Keyword.get(opts, :prompt_mode) in [:pr, "pr"]

  defp todo_state?(state) when is_binary(state), do: state |> String.trim() |> String.downcase() == @todo_state
  defp todo_state?(_state), do: false
end
