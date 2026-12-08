defmodule SymphonyElixir.AgentRunnerProgressSupport do
  @moduledoc """
  What the tests of how a coding run's end is decided (`SymphonyElixir.RunEnd`, through
  `SymphonyElixir.RemoteRuns.FinishedRun`) share: the GitHub stand-in the decision is given, and
  `finish_remote_run!/2`, which ends a remote run of the ticket `issue-progress`.
  """

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.Pauses
  alias SymphonyElixir.PrWatchSupport
  alias SymphonyElixir.RemoteRuns.{FinishedRun, Report}
  alias SymphonyElixir.RunStore
  alias SymphonyElixir.TicketPullRequest
  alias SymphonyElixir.Workflow

  import ExUnit.Assertions
  import SymphonyElixir.TestSupport, only: [ticket_signals: 1, write_workflow_file!: 2]

  @pr_url "https://github.com/example/repo/pull/337"

  defmodule ProgressGitHub do
    # Stands in for GitHub.PullRequest.fetch_ci_status/2 and reports the configured PR head.
    def fetch_ci_status(pr_url, _opts) do
      send(Application.fetch_env!(:symphony_elixir, :progress_agent_recipient), {:pr_head_fetched, pr_url})
      Application.fetch_env!(:symphony_elixir, :progress_pr_head_result)
    end
  end

  def designed_repos do
    [[key: "default", workflow: Workflow.workflow_file_path(), team: "Test"]]
  end

  def assert_handoff_recorded(head, source) do
    signals = ticket_signals("issue-progress")
    assert Enum.any?(signals, &match?(%{name: "handoff", details: %{head: ^head, source: ^source}}, &1))
  end

  # The newest signal recorded for the run's issue, asserting its name and details.
  def assert_signal(name, details) do
    assert [%{name: ^name, details: ^details} | _rest] = ticket_signals("issue-progress")
  end

  # Another run on the same ticket: the pause a park set is lifted, as a person's Unblock lifts it.
  def next_run do
    {:ok, _pause} = Pauses.clear_reasons({:ticket, "default", "issue-progress"}, fn _reason -> true end, by: Pauses.director())
  end

  def put_pending_ci_failure(opts) do
    failure = %{
      commit_sha: Keyword.get(opts, :commit_sha, "sha-same"),
      failed_checks: Keyword.get(opts, :failed_checks, [%{name: "backend-ci", status: "COMPLETED", conclusion: "FAILURE"}]),
      log_excerpt: "stub_test.exs:21 failed",
      approved: Keyword.fetch!(opts, :approved)
    }

    PrWatchSupport.put_fix!("default", "issue-progress", :ci_failure, failure, identifier: "TP-337", pr_url: @pr_url)
  end

  def put_pending_conflict(opts \\ []) do
    head = Keyword.get(opts, :head_sha, "sha-dirty")

    conflict = %{
      pr_url: @pr_url,
      head_ref: "auto/TP-337",
      head_sha: head,
      base_ref: "main",
      base_sha: "sha-main",
      conflict_key: "#{head}|sha-main",
      approved: Keyword.get(opts, :approved, false)
    }

    PrWatchSupport.put_fix!("default", "issue-progress", :pr_conflict, conflict, identifier: "TP-337", pr_url: @pr_url)
  end

  @doc """
  A remote run of the ticket `issue-progress` that ended as `opts` say, decided as Symphony decides
  it (`SymphonyElixir.RemoteRuns.FinishedRun`): its `run.finished` report goes through
  `SymphonyElixir.RemoteRuns.Report.apply/2` with the clone's facts, and the decision runs at once
  with this module's GitHub stand-in. Answers what `FinishedRun.decide/2` answers.

  `opts`: `start_head` and `head` (the head the walk started from and ended on, `head` defaulting to
  `start_head`), `pushed_head` (default `head`), `clean`, `unpushed_commits`, `took_base`,
  `handed_off` (the list ends on the `handoff` step, true by default), `outcome` (`passed`), `run_id`
  (a new one by default), `pr_url` (the ticket's PR, recorded), `handoff` (a head the push hooks
  already handed off), `issue`, `repos`, `auto_review`, `runner_opts` (the decision's options) and
  `at_run_end` (decide in the task the run's end starts, as `Report` does).
  """
  def finish_remote_run!(state, opts) do
    start_head = Keyword.get(opts, :start_head)
    head = Keyword.get(opts, :head, start_head)
    run_id = Keyword.get_lazy(opts, :run_id, fn -> "run-remote-#{System.unique_integer([:positive])}" end)

    if handoff = Keyword.get(opts, :handoff),
      do: :ok = SymphonyElixir.Handoff.emit("default", "issue-progress", %{head: handoff, branch: "auto/TP-337"})

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_active_states: ["Todo", "In Progress", "Merging", "Rework"],
      max_turns: 3,
      auto_review: Keyword.get(opts, :auto_review, %{enabled: true}),
      repos: Keyword.get(opts, :repos)
    )

    issue = Keyword.get(opts, :issue, %Issue{id: "issue-progress", identifier: "TP-337", title: "Leave Rework", description: "Fix the PR", state: state, repo_key: "default"})
    pr_url = Keyword.get(opts, :pr_url, @pr_url)
    if pr_url, do: :ok = TicketPullRequest.record_created("default", "issue-progress", pr_url, "auto/TP-337")
    # Filed under its identifier, as a ticket a host runs is: its questions and notes name it.
    SymphonyElixir.TestSupport.file_tickets!([issue])
    SymphonyElixir.TestSupport.put_ticket_phase("default", issue.id, state)

    workspace =
      %{
        start_head: start_head,
        head: head,
        pushed_head: Keyword.get(opts, :pushed_head, head),
        clean: Keyword.get(opts, :clean, true),
        unpushed_commits: Keyword.get(opts, :unpushed_commits, 0),
        took_base: Keyword.get(opts, :took_base, false)
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    :ok =
      RunStore.put_run(%{
        repo_key: "default",
        run_id: run_id,
        issue_id: "issue-progress",
        issue_identifier: issue.identifier,
        started_at: DateTime.utc_now()
      })

    payload = %{"run_id" => run_id, "outcome" => Keyword.get(opts, :outcome, "passed"), "workspace" => workspace} |> then(&if(head, do: Map.put(&1, "head", head), else: &1))
    {:ok, 1} = Report.apply(run_id, [%{"seq" => 1, "type" => "run.finished", "payload" => payload}])
    [%{payload: recorded}] = SymphonyElixir.TicketEvents.query("issue-progress", types: ["run.finished"], limit: :all) |> Enum.filter(&(&1.run_id == run_id))

    handed_off = Keyword.get(opts, :handed_off, true)
    finished = %{run_id: run_id, repo_key: "default", issue_id: "issue-progress", handed_off: handed_off, payload: recorded}
    decide_opts = [github: ProgressGitHub] ++ Keyword.get(opts, :runner_opts, [])

    if Keyword.get(opts, :at_run_end, false),
      do: decide_at_run_end!(run_id, handed_off, recorded, decide_opts),
      else: FinishedRun.decide(finished, decide_opts)
  end

  # As `SymphonyElixir.RemoteRuns.Report` starts it once it applied the run's `run.finished`: in a
  # task, which answers once its decision is on the ticket.
  defp decide_at_run_end!(run_id, handed_off, recorded, decide_opts) do
    steps = if handed_off, do: [%{id: "handoff"}], else: []
    :ok = FinishedRun.start(run_id, %{ticket: %{repo_key: "default", issue_id: "issue-progress"}, steps: steps}, recorded, decide_opts)

    Enum.find_value(1..250, :undecided, fn _try ->
      decided = "issue-progress" |> SymphonyElixir.TicketEvents.query(types: ["run.awaiting", "run.decided"], limit: :all) |> Enum.find(&(&1.run_id == run_id))
      if decided, do: String.to_atom(String.replace_prefix(decided.type, "run.", "")), else: Process.sleep(20) && nil
    end)
  end

  @doc "The decision `finish_remote_run!/2` recorded for the ticket's newest remote run: its type and payload."
  def remote_decision do
    "issue-progress"
    |> SymphonyElixir.TicketEvents.query(types: ["run.awaiting", "run.decided"], limit: :all)
    |> List.last()
    |> then(&{&1.type, &1.payload})
  end
end
