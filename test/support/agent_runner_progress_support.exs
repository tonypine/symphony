defmodule SymphonyElixir.AgentRunnerProgressSupport do
  @moduledoc """
  What the tests of how an agent run ends (`SymphonyElixir.AgentRunner`'s progress checks) share:
  the coding-agent and GitHub stand-ins a run is given, and `run_issue!/2`, which runs the ticket
  `issue-progress` through `AgentRunner.run/3` with them.
  """

  alias SymphonyElixir.AgentRunner
  alias SymphonyElixir.Config
  alias SymphonyElixir.Config.Cache
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.Pauses
  alias SymphonyElixir.PrWatchSupport
  alias SymphonyElixir.RemoteRuns.{FinishedRun, Report}
  alias SymphonyElixir.RunStore
  alias SymphonyElixir.TicketPullRequest
  alias SymphonyElixir.Workflow

  import ExUnit.Assertions
  import SymphonyElixir.TestSupport, only: [on_ticket_record: 1, ticket_signals: 1, write_workflow_file!: 2]

  @pr_url "https://github.com/example/repo/pull/337"

  defmodule ProgressAgent do
    # Coding-agent stand-in: every turn completes and is reported to the test, or, with
    # `:progress_api_unreachable` set, ends as Claude's turn does when it can't reach the model API.
    # `:progress_turn_hook` runs with the turn's options and the turn's ticket as `:turn_issue`, as a
    # tool the agent calls would. A turn on
    # a delegated step of the run's step list records the step passed, as the prompt asks
    # (`SymphonyElixir.PhaseSteps`). `:progress_turn_extra` adds its fields to every turn's result,
    # as the harness's `background_wait` (TP-1570).
    def start_session(_workspace, opts) do
      send(Application.fetch_env!(:symphony_elixir, :progress_agent_recipient), {:progress_session_started, opts})
      {:ok, %{}}
    end

    def run_turn(_session, prompt, issue, opts) do
      count = Application.get_env(:symphony_elixir, :progress_agent_turns, 0) + 1
      Application.put_env(:symphony_elixir, :progress_agent_turns, count)
      put_turn_phase(issue, count)
      send(Application.fetch_env!(:symphony_elixir, :progress_agent_recipient), {:progress_turn, count})
      if hook = Application.get_env(:symphony_elixir, :progress_turn_hook), do: hook.(Keyword.put(opts, :turn_issue, issue))
      record_step(prompt, issue, opts)

      case Application.get_env(:symphony_elixir, :progress_api_unreachable) do
        %{} = info -> {:error, {:model_api_unreachable, info}}
        nil -> {:ok, Map.merge(%{session_id: "sess-#{count}"}, Application.get_env(:symphony_elixir, :progress_turn_extra, %{}))}
      end
    end

    def stop_session(_session), do: :ok

    # The ticket's phase on its record once this turn ends: what the run reads after it.
    defp put_turn_phase(issue, count) do
      if states = Application.get_env(:symphony_elixir, :progress_states) do
        SymphonyElixir.TestSupport.put_ticket_phase("default", issue.id, Enum.at(states, count - 1) || List.last(states))
      end
    end

    defp record_step(prompt, issue, opts) do
      with [_match, id] <- Regex.run(~r/This turn is the `(\w+)` step/, prompt),
           true <- prompt =~ "End this step by recording `step.completed`" do
        run_id = Keyword.get(opts, :run_id) || "run-progress"
        payload = %{step_id: id, title: id, mode: "delegated", outcome: "passed"}
        SymphonyElixir.TicketEvents.record("default", issue.id, "step.completed", payload, actor: {:agent, run_id, "implementation"}, run_id: run_id)
      end
    end
  end

  defmodule ProgressGitHub do
    # Stands in for GitHub.PullRequest.fetch_ci_status/2 and reports the configured PR head;
    # `{:by_turn, results}` gives the result read after each turn (the last one repeats).
    def fetch_ci_status(pr_url, _opts) do
      send(Application.fetch_env!(:symphony_elixir, :progress_agent_recipient), {:pr_head_fetched, pr_url})

      case Application.fetch_env!(:symphony_elixir, :progress_pr_head_result) do
        {:by_turn, results} -> Enum.at(results, Application.get_env(:symphony_elixir, :progress_agent_turns, 1) - 1) || List.last(results)
        result -> result
      end
    end
  end

  # `heads` is the workspace HEAD at run start and after each turn (the last one repeats);
  # `states` is the phase the ticket's record holds after each turn (the last one repeats); the record
  # starts in `state`. `handoff` is a head the
  # push and PR tool hooks already emitted the handoff signal for, as a run that pushed it would.
  # `run_kind` runs the ticket as a run of that kind, as the orchestrator's `:run_profile` would, so a
  # list under `phases` (`symphony_steps`) applies to a ticket in a coding state; with none, the run
  # is a `review_feedback` run (`SymphonyElixir.TestSupport.local_run_profile/0`), which ends on this
  # Mac as every run here does.
  def run_issue!(state, opts) do
    heads = Keyword.fetch!(opts, :heads)

    if handoff = Keyword.get(opts, :handoff),
      do: :ok = SymphonyElixir.Handoff.emit("default", "issue-progress", %{head: handoff, branch: "auto/TP-337"})

    states = Keyword.get(opts, :states, [state])
    pr_url = Keyword.get(opts, :pr_url, @pr_url)
    test_root = Path.join(System.tmp_dir!(), "symphony-agent-runner-progress-#{System.unique_integer([:positive])}")
    workspace = Path.join(test_root, "TP-337")
    File.mkdir_p!(workspace)
    if setup_workspace = Keyword.get(opts, :workspace_setup), do: setup_workspace.(workspace)
    reviewer? = Keyword.get(opts, :reviewer, false)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_active_states: ["Todo", "In Progress", "Merging", "Rework"],
      workspace_root: test_root,
      max_turns: Keyword.get(opts, :max_turns, 3),
      auto_review: Keyword.get(opts, :auto_review, %{enabled: true}),
      repos: Keyword.get(opts, :repos),
      review_agent: if(reviewer?, do: %{enabled: true, kind: "codex", command: "reviewer app-server"})
    )

    # These tests follow how a run ends: a coding run's workspace holds no repository manifest, so the
    # run is one agent session unless a test gives a kind `phases` takes a list.
    if steps = Keyword.get(opts, :symphony_steps), do: append_symphony_steps!(steps)

    issue =
      Keyword.get(opts, :issue, %Issue{
        id: "issue-progress",
        identifier: "TP-337",
        title: "Leave Rework",
        description: "Fix the PR",
        state: state,
        repo_key: "default"
      })

    if pr_url, do: :ok = TicketPullRequest.record_created("default", "issue-progress", pr_url, "auto/TP-337")
    SymphonyElixir.TestSupport.put_ticket_phase("default", issue.id, state)
    Application.put_env(:symphony_elixir, :progress_states, states)

    try do
      AgentRunner.run(
        on_ticket_record(issue),
        Keyword.get(opts, :recipient),
        [
          workspace_path: workspace,
          agent_module: ProgressAgent,
          github: ProgressGitHub,
          workspace_head_reader: fn ^workspace, nil -> at_turn(heads) end
        ] ++ run_kind_opts(Keyword.get(opts, :run_kind)) ++ Keyword.get(opts, :runner_opts, [])
      )
    after
      Application.delete_env(:symphony_elixir, :progress_states)
      File.rm_rf(test_root)
    end
  end

  # A coding kind goes to a host's sandbox, so a run given no kind runs as a kind that ends here.
  defp run_kind_opts(nil), do: [run_profile: SymphonyElixir.TestSupport.local_run_profile()]
  defp run_kind_opts(kind), do: [run_profile: hd(Config.runs(Config.settings!(), kind))]

  def at_turn(values, offset \\ 0) do
    Enum.at(values, turns() + offset) || List.last(values)
  end

  def turns, do: Application.get_env(:symphony_elixir, :progress_agent_turns, 0)

  def append_symphony_steps!(yaml) do
    path = Workflow.symphony_file_path()
    tmp = "#{path}.tmp-#{System.unique_integer([:positive])}"
    File.write!(tmp, File.read!(path) <> "\n" <> yaml)
    File.touch!(tmp, System.os_time(:second) + 2)
    File.rename!(tmp, path)
    Cache.clear()
    SymphonyElixir.TestSupport.settle_config_cache!([path])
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

  # Another run on the same ticket: its turns count from zero, and the pause a park set is lifted, as
  # a person's Unblock lifts it.
  def next_run do
    Application.delete_env(:symphony_elixir, :progress_agent_turns)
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
  with the stand-ins `run_issue!/2` gives an in-app run. Answers what `FinishedRun.decide/2` answers.

  `opts`: `start_head` and `head` (the head the walk started from and ended on, `head` defaulting to
  `start_head`), `pushed_head` (default `head`), `clean`, `unpushed_commits`, `took_base`,
  `handed_off` (the list ends on the `handoff` step, true by default), `outcome` (`passed`), `run_id`
  (a new one by default), and
  `run_issue!/2`'s `pr_url`, `handoff`, `issue`, `repos`, `auto_review` and `runner_opts`.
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
