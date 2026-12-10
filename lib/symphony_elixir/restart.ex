defmodule SymphonyElixir.Restart do
  @moduledoc """
  The full reset behind the Director app's **Restart** move: the one action that throws a ticket's
  attempt away and starts it again from main.

  `Rework` continues the existing pull request (see `docs/design/state-machine.md`); a person who
  means the old full reset says so with this move instead. It is human-only — the control API
  performs it, and `SymphonyElixir.TransitionGuard` refuses an agent's request that would amount
  to one (asking for `In Progress` from a post-implementation phase).

  `perform/2` runs the reset. A run the ticket had is already ended by the caller
  (`SymphonyElixir.DirectorMoves` stops it as Stop does), so first the reset waits for it to be
  gone: the agent process groups tracked in the ticket's workspace have exited
  (`SymphonyElixir.AgentProcesses.await_exit/2`) and any removal already queued has finished
  (`SymphonyElixir.WorkspaceCleanup.await/2`). The workspace is never removed under a live agent:
  one still running after the wait stops the reset there. Then:

    1. every open pull request of the ticket is closed on GitHub;
    2. the ticket's workspaces are removed (`SymphonyElixir.WorkspaceRemoval`'s `:restart`, a
       person's request), which deletes the worktree and its branch, so the next
       dispatch creates `auto/<identifier>` again from the configured base branch.

  The ticket's record keeps what the attempt left on it (its events); nothing on Linear is
  rewritten. The move to `In Progress` follows, outside this module, through the guard.

  Every step is idempotent: a ticket with no open pull request and no workspace still
  resets, and a second `restart` on the same ticket finds less to do and does it. A failure stops
  the reset where it happened and reports which step it was; the move is then not made, so a
  person can read the message in the Inbox and try again.

  Options: `:github` (the pull request module, default `SymphonyElixir.GitHub.PullRequest`),
  `:workspace` (the workspace module, default `SymphonyElixir.Workspace`), `:agent_processes`
  (the options `SymphonyElixir.AgentProcesses.await_exit/2` waits with) and `:workspace_cleanup`
  (the `SymphonyElixir.WorkspaceCleanup` server awaited).
  """

  require Logger

  alias SymphonyElixir.AgentProcesses
  alias SymphonyElixir.ErrorSentence
  alias SymphonyElixir.GitHub.PullRequest
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.TicketPullRequest
  alias SymphonyElixir.Workspace
  alias SymphonyElixir.WorkspaceCleanup
  alias SymphonyElixir.WorkspaceRemoval

  @typedoc "The reset stopped at `message`, which names the step and what went wrong."
  @type error :: {:error, {:restart, String.t()}}

  @doc "Runs the full reset for `issue`. The caller moves the ticket to `In Progress` afterwards."
  @spec perform(Issue.t(), keyword()) :: :ok | error()
  def perform(%Issue{} = issue, opts) when is_list(opts) do
    with :ok <- await_run_gone(issue, opts),
         :ok <- close_pull_requests(issue, opts) do
      remove_workspaces(issue, opts)
    end
  end

  # A stopped run's agent is signalled after its task ended (the stop keeps the workspace), and a
  # removal may already be queued (the ticket ended, say); both are waited for, so the removal below
  # never runs under the agent or races another.
  defp await_run_gone(%Issue{identifier: identifier}, opts) do
    case AgentProcesses.await_exit(identifier, Keyword.get(opts, :agent_processes, [])) do
      :ok ->
        WorkspaceCleanup.await(identifier, Keyword.get(opts, :workspace_cleanup, WorkspaceCleanup))

      {:error, {:still_running, pgids}} ->
        failed("the agent of its run is still running (process groups #{Enum.map_join(pgids, ", ", &Integer.to_string/1)}), so its workspace was kept")
    end
  end

  # The ticket's own pull request, from Symphony's record of it (`SymphonyElixir.TicketPullRequest`).
  # Only an open one is closed: a reset with no pull request — a ticket restarted before its first
  # handoff, or one whose PR already closed or merged — has nothing here.
  defp close_pull_requests(%Issue{} = issue, opts) do
    github = Keyword.get(opts, :github, PullRequest)

    issue
    |> TicketPullRequest.current_urls()
    |> Enum.reduce_while(:ok, fn pr_url, :ok ->
      case close_pull_request(github, issue, pr_url) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp close_pull_request(github, issue, pr_url) do
    case github.fetch_activity(pr_url, []) do
      {:ok, activity} ->
        if open?(activity[:state]), do: close_pull_request(github, issue, pr_url, activity), else: :ok

      {:error, reason} ->
        failed(ErrorSentence.describe_failure("Symphony could not read the pull request.", reason))
    end
  end

  defp close_pull_request(github, issue, pr_url, _activity) do
    case github.close(pr_url, []) do
      :ok ->
        Logger.info("Restart closed pull request issue_id=#{issue.id} issue_identifier=#{issue.identifier} pr_url=#{pr_url}")
        :ok

      {:error, reason} ->
        failed(ErrorSentence.describe_failure("GitHub refused to close the pull request.", reason))
    end
  end

  defp open?(state) when is_binary(state), do: String.upcase(String.trim(state)) == "OPEN"
  defp open?(_state), do: false

  # Removal deletes the worktree and its branch, so the next dispatch of this ticket creates the
  # branch again from the repo's configured base branch: the fresh branch the reset promises. The
  # checked removal reports a worktree or branch it couldn't delete, so the move is not made then.
  defp remove_workspaces(issue, opts) do
    workspace = Keyword.get(opts, :workspace, Workspace)

    case WorkspaceRemoval.remove_now(issue, :restart, workspace) do
      :ok -> :ok
      other -> failed(ErrorSentence.describe_failure("Symphony could not remove the workspace of #{issue.identifier}.", other))
    end
  rescue
    error -> failed(ErrorSentence.describe_failure("Symphony could not remove the workspace of #{issue.identifier}.", error))
  end

  defp failed(message), do: {:error, {:restart, message}}
end
