defmodule SymphonyElixir.FailingTests.FixTicket do
  @moduledoc """
  The ticket Symphony files for a test that fails now and then, and how it ends one that is no longer needed. The PR and CI watcher
  calls both (`SymphonyElixir.PrWatch.TestResults.act/5`).

  `file/4`: a test known to fail now and then was red again after its rerun, which costs a CI Fix run. When no open ticket owns the test,
  one is filed for it, whichever pull request it failed on. The tests that failed together and no ticket owns share one. The pull request's
  ticket does not wait for it: its CI Fix run may fix the test itself.

  `cancel_fixed/2`: a pull request merged. A ticket filed here is cancelled once every test it was filed for was fixed by a pull request that
  merged, if it has not started. That is read from the records alone (`SymphonyElixir.FailingTests`,
  `SymphonyElixir.TicketPullRequest`), so one that could not be cancelled is tried again at the next merge. A ticket that started, and one a
  person, a Conductor or a red `main` filed, is left to its Conductor, whose facts say who fixed the test.

  Neither stops the watcher: a ticket that could not be filed, or cancelled, is said on the ticket concerned with why.
  """

  require Logger

  alias SymphonyElixir.{DirectorMoves, FailingTests, FailureCause, RuleActions, RunStore, SelfHeal}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PrWatch.Fetch
  alias SymphonyElixir.{TicketPullRequest, TicketState}

  @rule "Flaky tests"
  @unstarted_phases ["backlog", "todo", "triage"]

  @doc """
  Files the ticket of the tests known to fail now and then that `read` names (`known_flake`), red again on the pull request of `issue`,
  unless open tickets own them all. `opts`: `:now`, `:run_store`, `:terminal_states` and `:fixer`.
  """
  @spec file(String.t(), Issue.t(), Fetch.read(), keyword()) :: :ok
  def file(repo_key, %Issue{} = issue, %{known_flake: %{tests: names}} = read, opts) do
    owned = for %{ticket: ticket, test: test} <- FailingTests.list(repo_key, store_opts(opts)), ticket != nil, do: test

    case names -- owned do
      [] -> :ok
      unowned -> file_for(unowned, repo_key, issue, read, opts)
    end
  end

  defp file_for(tests, repo_key, issue, read, opts) do
    ticket = %{scope: repo_key, relation: "follow_up", title: title(tests), description: describe(tests, issue, read)}

    case SelfHeal.file_ticket(issue, ticket, [repo_key: repo_key] ++ Keyword.take(opts, [:fixer])) do
      {:ok, %{identifier: identifier}} ->
        :ok = FailingTests.filed(repo_key, Enum.map(tests, &%{name: &1}), identifier, [flake_ticket: true] ++ store_opts(opts))
        RuleActions.record(repo_key, issue.id, @rule, "filed_ticket", "Filed #{identifier} to fix a test that fails now and then: #{Enum.join(tests, ", ")}", filed: identifier)

      {:error, reason} ->
        Logger.warning("Could not file the ticket of a flaky test issue_id=#{issue.id} issue_identifier=#{issue.identifier} tests=#{inspect(tests)}: #{inspect(reason)}")
        RuleActions.record(repo_key, issue.id, @rule, "other", "Could not file a ticket for a test that fails now and then: #{FailureCause.describe(reason)}")
    end
  end

  defp title([test]), do: String.slice("Flaky test in CI: #{test}", 0, 200)
  defp title([test | more]), do: String.slice("Flaky tests in CI: #{test}", 0, 180) <> " and #{length(more)} more"

  defp describe(tests, issue, read) do
    """
    #{Enum.map_join(tests, "\n", &"- `#{&1}`")}

    #{if match?([_one], tests), do: "This test fails", else: "These tests fail"} now and then in this repo's CI: the same commit failed and then passed, on other work than the pull request below. This time the rerun failed too.

    - Pull request: #{read.pr_url} at `#{String.slice(read.head_sha, 0, 7)}`, of #{issue.identifier}
    - Check: `#{read.failure.check}`
    - Error: #{read.failure.error}

    Find why the result changes from run to run (a wait, an order, a shared state, the clock) and fix that, in the test or in the code it tests. Do not skip the test or run it again until it passes. No other ticket waits on this one. If a pull request of another ticket fixes the test first, Symphony cancels this one, unless it has started.
    """
  end

  @doc """
  Cancels the tickets `file/4` filed in the repository that have not started and whose tests a merged pull request fixed. The cancels run in a
  task of their own, as each writes to Linear. `opts`: as `file/4`'s, and `:cancel` (`(identifier, reason -> {:ok, term} | {:error, term})`,
  default `SymphonyElixir.DirectorMoves.move/4`'s `:cancel`, made by Symphony).
  """
  @spec cancel_fixed(String.t(), keyword()) :: :ok
  def cancel_fixed(repo_key, opts) do
    tickets = for(%{flake_ticket?: true, ticket: ticket} = test when ticket != nil <- FailingTests.list(repo_key, store_opts(opts)), do: test) |> Enum.group_by(& &1.ticket)

    if tickets != %{} do
      merged = for %{state: "merged", pr_url: url} <- List.wrap(TicketPullRequest.list(repo_key)), into: MapSet.new(), do: url
      fixed = Map.filter(tickets, fn {_ticket, tests} -> Enum.all?(tests, &(&1.fixed_by != nil and MapSet.member?(merged, &1.fixed_by.pr_url))) end)
      cancel_unstarted(fixed, repo_key, Keyword.get(opts, :cancel, &cancel/2))
    end

    :ok
  end

  defp cancel_unstarted(fixed, repo_key, cancel) do
    for %{} = stored <- List.wrap(RunStore.list_all_ticket_states()),
        record = TicketState.normalize(stored),
        tests = fixed[record.issue_identifier],
        unstarted?(record, repo_key) do
      Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn -> cancel_one(record, tests, repo_key, cancel) end)
    end
  end

  # A ticket leaves these phases when its first run starts; one put back with a pull request open has work to keep.
  defp unstarted?(record, repo_key),
    do: String.downcase(record.phase || "") in @unstarted_phases and TicketPullRequest.get(repo_key, record.issue_id) == nil

  defp cancel_one(%{issue_identifier: identifier, issue_id: issue_id}, tests, repo_key, cancel) do
    case answer(cancel, identifier, reason(tests)) do
      {:ok, _moved} ->
        Logger.info("Cancelled the ticket of a flaky test another pull request fixed issue_id=#{issue_id} issue_identifier=#{identifier}")

      {:error, reason} ->
        why = FailureCause.describe(reason)
        Logger.warning("Could not cancel the ticket of a flaky test another pull request fixed issue_id=#{issue_id} issue_identifier=#{identifier}: #{why}")
        RuleActions.record(repo_key, issue_id, @rule, "other", "Its test is fixed, but Symphony could not cancel this ticket: #{why}")
    end
  end

  defp reason(tests) do
    fixes = Enum.map_join(tests, "; ", &"#{&1.fixed_by.identifier} fixed #{&1.test} in commit #{&1.fixed_by.commit} of #{&1.fixed_by.pr_url}")
    "Symphony filed this ticket for a test that failed now and then, and the test is fixed: #{fixes}, which merged."
  end

  # An orchestrator too busy to answer the cancel's stop ends the call, not the reason it is said with.
  defp answer(cancel, identifier, reason) do
    cancel.(identifier, reason)
  catch
    :exit, why -> {:error, why}
  end

  defp cancel(identifier, reason), do: DirectorMoves.move(:cancel, identifier, %{note: String.slice(reason, 0, 4_000)}, by: :symphony)

  defp store_opts(opts), do: Keyword.take(opts, [:run_store, :now, :terminal_states])
end
