defmodule SymphonyElixir.PrWatch.SwitchTest do
  @moduledoc """
  The PR and CI watcher deciding and acting on every CI and merge row (TP-941), tick by tick: the
  incidents it replaces the pollers' stopgaps for, replayed as fixtures, and one test per deciding
  branch the switch deleted from `CiPoller`, `PrReviewPoller`, `AutoMerge` and the orchestrator,
  named after the rule that now covers it.
  """

  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{CiFix, FailingTests, Handoff, Inbox, Pauses, PrWatch, PrWatchParity, Questions}
  alias SymphonyElixir.GitHubRunners.{Jobs, Reruns, Runners}
  alias SymphonyElixir.Infrastructure.{Entity, GitHubJob, Runner, Store}
  alias SymphonyElixir.Pauses.Dependencies
  alias SymphonyElixir.PrWatch.{Attempts, Competitors, Ingest, Repo}
  alias SymphonyElixir.RemoteRuns.Control
  alias SymphonyElixir.{TicketEvents, TicketPullRequest, TicketState}
  alias SymphonyElixirWeb.WatchPayload

  @repo_key "default"

  # What the fakes did, in order, and the issues and PRs they serve, kept in one agent.
  defmodule World do
    use Agent

    def start_link(_opts) do
      Agent.start_link(
        fn ->
          %{
            issues: %{},
            prs: %{},
            calls: [],
            checks: [],
            fix_tickets: %{},
            open_pulls: nil,
            now: ~U[2026-10-16 12:00:00Z],
            cancel_result: {:ok, [1]},
            failed_tests: [],
            update_result: :ok,
            log: "setup\nERROR: specs failed at stub_test.exs:21\nstack"
          }
        end,
        name: __MODULE__
      )
    end

    def get(key), do: Agent.get(__MODULE__, &Map.fetch!(&1, key))
    # The issues are Linear's; each change is written into Symphony's records, which the watcher reads.
    def update(:issues, fun) do
      Agent.update(__MODULE__, &Map.update!(&1, :issues, fun))
      SymphonyElixir.PrWatchSupport.mirror_tickets!("default", Map.values(get(:issues)))
    end

    # The fix tickets self-heal files are Linear's too, and read from their records.
    def update(:fix_tickets, fun) do
      Agent.update(__MODULE__, &Map.update!(&1, :fix_tickets, fun))

      fix_tickets =
        for {identifier, state} <- get(:fix_tickets),
            do: %SymphonyElixir.Linear.Issue{id: "fix-#{identifier}", identifier: identifier, title: "Fix #{identifier}", state: state, labels: []}

      SymphonyElixir.PrWatchSupport.mirror_tickets!("default", fix_tickets)
    end

    def update(key, fun), do: Agent.update(__MODULE__, &Map.update!(&1, key, fun))
    def call(name, args), do: update(:calls, &(&1 ++ [{name, args}]))
    def calls(name), do: for({^name, args} <- get(:calls), do: args)
    def all_calls, do: get(:calls)
    def clear_calls, do: Agent.update(__MODULE__, &%{&1 | calls: []})
  end

  defmodule Tracker do
    alias SymphonyElixir.Linear.Issue
    alias SymphonyElixir.PrWatch.SwitchTest.World

    def update_issue_state(issue_id, state) do
      World.call(:move, {issue_id, state})
      World.update(:issues, &Map.update!(&1, issue_id, fn issue -> %{issue | state: state} end))
    end

    def create_comment(issue_id, body), do: World.call(:comment, {issue_id, body})
    def set_machine_label(issue_id, label), do: World.call(:label, {issue_id, label})
    def clear_machine_label(_issue_id, _label), do: :ok

    def fetch_issue_by_identifier(identifier) do
      case Map.fetch(World.get(:fix_tickets), identifier) do
        {:ok, state} -> {:ok, %Issue{id: "fix-#{identifier}", identifier: identifier, state: state}}
        :error -> {:error, :not_found}
      end
    end
  end

  defmodule GitHub do
    alias SymphonyElixir.PrWatch.SwitchTest.World
    alias SymphonyElixir.TestSupport.CiLogAnswer

    def list_open_pull_requests(_pr_url, _opts) do
      case World.get(:open_pulls) do
        nil -> {:ok, []}
        :error -> {:error, :boom}
        pulls -> {:ok, pulls}
      end
    end

    def rerun_failed(run_id, _opts), do: World.call(:rerun, run_id)

    def rerun(run_id, opts) do
      World.call(:rerun_all, {run_id, opts[:repo]})
      if run_id == "41", do: {:error, :gone}, else: :ok
    end

    def read_ci_log(_repo, target, _opts) do
      if World.get(:log) == :unreadable, do: {:error, :boom}, else: answer_log(target)
    end

    defp answer_log(target) do
      {:ok, %{jobs: jobs} = read} = CiLogAnswer.of(target, World.get(:log))
      {:ok, %{read | jobs: Enum.map(jobs, &Map.put(&1, :failed_tests, World.get(:failed_tests)))}}
    end

    def enable_auto_merge(pr_url, request, _opts) do
      World.call(:arm, {pr_url, request.head_sha})
      set_pr(pr_url, auto_merge: :armed)
    end

    def disable_auto_merge(pr_url, _node_id, _opts) do
      World.call(:disarm, pr_url)
      set_pr(pr_url, auto_merge: :off)
    end

    def squash_merge(pr_url, request, _opts), do: World.call(:merge, {pr_url, request.head_sha})

    def update_branch(pr_url, head, _opts) do
      World.call(:update_branch, {pr_url, head})
      World.get(:update_result)
    end

    def cancel_stale_runs(pr_url, head, _opts) do
      World.call(:cancel_stale_runs, {pr_url, head})
      World.get(:cancel_result)
    end

    defp set_pr(pr_url, attrs), do: World.update(:prs, &Map.update!(&1, pr_url, fn pr -> Map.merge(pr, Map.new(attrs)) end))
  end

  defmodule Fetch do
    alias SymphonyElixir.PrWatch.SwitchTest.World

    def read(pr_url, _opts), do: {:ok, Map.fetch!(World.get(:prs), pr_url)}
  end

  defmodule Fixer do
    alias SymphonyElixir.PrWatch.SwitchTest.World

    def create(attrs, _opts) do
      identifier = "TP-90#{length(World.calls(:fix_ticket)) + 1}"
      World.call(:fix_ticket, {identifier, attrs})
      World.update(:fix_tickets, &Map.put(&1, identifier, "Todo"))
      {:ok, %{identifier: identifier, url: "https://linear.app/i/#{identifier}"}}
    end

    def attach(identifier, body, _opts), do: World.call(:evidence, {identifier, body})
  end

  setup do
    start_supervised!(World)
    workflow!()
    :ok
  end

  defp workflow!(ci \\ %{}) do
    write_workflow_file!(Workflow.workflow_file_path(),
      pr_review_mode: "polling",
      ci: Map.merge(%{enabled: true, log_excerpt_lines: 20}, ci)
    )
  end

  # The ticket `issue_id` depends on `on_issue_id` (`:done`), as Symphony stores it; never a Linear link.
  defp depends!(issue_id, on_issue_id) do
    for id <- [issue_id, on_issue_id], RunStore.get_ticket_state(id) == nil, do: :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, id))
    :ok = RunStore.add_dependency(issue_id, on_issue_id, :done)
  end

  # A ticket in `state` with an open PR whose read `attrs` override a green, clean one.
  defp ticket!(id, state, attrs \\ []) do
    pr_url = "https://github.com/acme/app/pull/#{id}"
    issue = %Issue{id: "issue-#{id}", identifier: "TP-#{id}", title: "Ticket #{id}", state: state, url: "https://linear.app/i/TP-#{id}", labels: []}
    World.update(:issues, &Map.put(&1, issue.id, issue))
    :ok = TicketPullRequest.record_created(@repo_key, issue.id, pr_url, "auto/TP-#{id}")
    World.update(:prs, &Map.put(&1, pr_url, Map.merge(read(id), Map.new(attrs))))
    issue.id
  end

  defp read(id) do
    %{
      pr_url: "https://github.com/acme/app/pull/#{id}",
      pr_number: String.to_integer(id),
      pr: :open,
      base: :ok,
      base_ref: "main",
      base_sha: "base-1",
      head_sha: "head-#{id}-1",
      head_ref: "auto/TP-#{id}",
      auto_merge: :off,
      review_comments: :none,
      mergeable: :clean,
      ci: :green,
      missing_checks: [],
      red_kind: :failure,
      past_human_only: nil,
      failing_check: nil,
      failed_checks: [],
      check_names: ["specs"],
      pr_node_id: "PR_#{id}",
      pr_title: "Ticket #{id}",
      pr_description: "Body",
      rate_limit: %{remaining: 4000, reset_at: nil},
      required: nil
    }
  end

  defp red, do: [ci: :red, failing_check: "specs", failed_checks: [%{name: "specs", run_id: "77", job_id: 770, workflow_name: "ci", conclusion: "FAILURE"}]]
  defp dirty, do: [mergeable: :dirty]

  # Red only on `protected-paths-check`, which a person clears; `past` is what the other checks say.
  defp human_only(past) do
    failed = [%{name: "protected-paths-check", run_id: "5"}]
    [ci: :red, red_kind: :human_only, past_human_only: past, failing_check: "protected-paths-check", failed_checks: failed]
  end

  defp pr!(id, attrs), do: World.update(:prs, &Map.update!(&1, "https://github.com/acme/app/pull/#{id}", fn pr -> Map.merge(pr, Map.new(attrs)) end))
  defp pr(id), do: Map.fetch!(World.get(:prs), "https://github.com/acme/app/pull/#{id}")
  defp state(issue_id), do: World.get(:issues) |> Map.fetch!(issue_id) |> Map.fetch!(:state)
  defp move!(issue_id, state), do: World.update(:issues, &Map.update!(&1, issue_id, fn issue -> %{issue | state: state} end))

  defp start!(opts \\ []) do
    defaults = [
      repo_key: @repo_key,
      name: nil,
      auto: false,
      tracker: Tracker,
      github: GitHub,
      fetch: Fetch,
      fixer: Fixer,
      interval_ms: 30_000,
      now: fn -> now() end,
      # Every ticket holds a slot, so the watcher acts on it; the tests of a ticket without one
      # pass `holds_slot: &SymphonyElixir.Dispatch.Slots.held?/1`, the record's answer.
      holds_slot: fn _record -> true end,
      # Each test reads by its own `tick!`: a hold the watcher itself clears would have it read again,
      # racing the test's assertions on the decision.
      follow_records: false
    ]

    start_supervised!({Repo, Keyword.merge(defaults, opts)})
  end

  # The watcher's clock, which the test moves on.
  defp now, do: World.get(:now)
  defp advance!(ms), do: World.update(:now, &DateTime.add(&1, ms, :millisecond))

  defp tick!(pid, times \\ 1) do
    for _n <- 1..times, do: assert({:ok, _summary} = Repo.poll(pid))
    settle!(pid)
  end

  # Waits until the watcher has re-decided every change of a record it was told of: it asks itself to,
  # behind the calls it holds by then, and a decision's own change may have it decide once more.
  defp settle!(pid, quiet \\ 0)
  defp settle!(_pid, 2), do: :ok
  defp settle!(pid, quiet), do: settle!(pid, if(Enum.empty?(:sys.get_state(pid).redecide), do: quiet + 1, else: 0))

  defp watch(issue_id), do: RunStore.get_ticket_state(issue_id) |> TicketState.pr_watch()

  # The workspace of the ticket's run, where the watcher reads the protected paths its PR changes.
  defp workspace!(issue_id) do
    workspace = Path.join(System.tmp_dir!(), "switch-ws-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(workspace) end)
    run = %{repo_key: @repo_key, run_id: "run-#{issue_id}", issue_id: issue_id, status: "success", started_at: now()}
    :ok = RunStore.put_run(Map.put(run, :workspace_path, workspace))
    workspace
  end

  # A git that has every commit and whose PRs change `WORKFLOW.md` only; it tells the test of each diff.
  defp changes_workflow_md do
    test_pid = self()

    fn
      ["diff" | _args], cwd ->
        send(test_pid, {:diff, cwd})
        {"WORKFLOW.md\n", 0}

      _args, _cwd ->
        {"", 0}
    end
  end

  defp diffs(workspace, count \\ 0) do
    receive do
      {:diff, ^workspace} -> diffs(workspace, count + 1)
    after
      0 -> count
    end
  end

  defp decision(issue_id), do: watch(issue_id).decision
  # The upkeep applied on the ticket, newest first, as the record's last actions keep it.
  defp upkept(issue_id), do: for(%{rule: "U" <> _} = action <- watch(issue_id).actions, do: {action.rule, action.kind, action.head_sha})
  defp attempts(issue_id), do: watch(issue_id).attempts

  defp moves(issue_id), do: for({^issue_id, state} <- World.calls(:move), do: state)
  defp comments(issue_id), do: for({^issue_id, body} <- World.calls(:comment), do: body)

  defp run!(issue_id, status) do
    :ok =
      RunStore.put_run(%{
        repo_key: @repo_key,
        run_id: "run-#{issue_id}",
        issue_id: issue_id,
        status: status,
        started_at: now(),
        workspace_path: "/tmp/ws"
      })
  end

  # A Rework run at work: Symphony keeps the spec it was sent to its host with.
  defp working_rework!(issue_id, spec \\ %{}) do
    run!(issue_id, "running")
    :ok = RunStore.put_run_spec("run-#{issue_id}", Map.merge(%{kind: :rework, agent: %{harness: "claude"}}, spec))
  end

  # Every commit is there, and the PR changes `changed` among the protected paths each diff asks about.
  defp protected_git(changed) do
    fn
      ["diff", "--name-only", "--no-renames", _range, "--" | paths], _cwd -> {Enum.join(Enum.filter(changed, &(&1 in paths)), "\n"), 0}
      _args, _cwd -> {"", 0}
    end
  end

  # The CI Fix run pushed `head` and handed the ticket back to `origin`, as `AgentRunner` does.
  defp fix_run_returns!(issue_id, id, origin, head, attrs) do
    assert state(issue_id) == "CI Fix"
    record_fix_run!(issue_id)
    move!(issue_id, origin)
    pr!(id, Keyword.merge([head_sha: head], attrs))
  end

  # A CI Fix run that started and ended now, as the orchestrator records it in the ticket's ledger:
  # its end is what spends the fix attempt (TP-1518).
  defp record_fix_run!(issue_id) do
    run_id = "fix-#{issue_id}-#{System.unique_integer([:positive])}"
    {:ok, _event} = TicketEvents.record(@repo_key, issue_id, "run.started", %{run_id: run_id, run_kind: "ci_fix", state: "CI Fix"}, run_id: run_id, at: now())
    {:ok, _event} = TicketEvents.record(@repo_key, issue_id, "run.ended", %{run_id: run_id, run_kind: "ci_fix", exit: "handoff", counted: true}, run_id: run_id, at: now())
  end

  defp seed_attempts!(issue_id, attempts) do
    SymphonyElixir.PrWatchSupport.update_watch!(@repo_key, issue_id, &%{&1 | attempts: Map.merge(&1.attempts, attempts)})
  end

  defp open_pull(number, files, attrs \\ []) do
    Map.merge(
      %{number: number, url: "https://github.com/acme/app/pull/#{number}", title: "Ticket #{number}", head_sha: "head-#{number}-1", files: files},
      Map.new(attrs)
    )
  end

  defp open_pulls!(pulls), do: World.update(:open_pulls, fn _ -> pulls end)

  # The ticket waits on its competitors: the wait's line, and one landing reason per competitor, by
  # its ticket else its pull request.
  defp assert_waits!(issue_id, reason, keys) do
    record = TicketState.normalize(RunStore.get_ticket_state(issue_id))
    assert %{reason: ^reason} = Competitors.waiting(record)
    assert for(landing <- record.pause.reasons, Competitors.landing_reason?(landing), do: landing_key(landing)) == keys
  end

  defp landing_key(%{waits_on: %{identifier: identifier}}), do: identifier
  defp landing_key(%{waits_on: %{condition: "pull_request:" <> number}}), do: "https://github.com/acme/app/pull/#{number}"

  defp paused?(issue_id), do: Pauses.paused?({:ticket, @repo_key, issue_id})

  # The fix tickets the ticket's pause waits on.
  defp fix_waits(issue_id) do
    case Pauses.get({:ticket, @repo_key, issue_id}) do
      {:ok, %{reasons: reasons}} ->
        for %{waits_on: %{identifier: identifier}} = reason <- reasons,
            Pauses.ticket_source(reason) == :fix_ticket,
            do: identifier

      _none ->
        []
    end
  end

  # A Merging ticket whose conflict exhausted its 3 fix runs, back in Merging on a conflicting head.
  defp exhausted!(id, attrs \\ []) do
    issue_id = ticket!(id, "Merging", dirty() ++ attrs)
    pid = start!()
    tick!(pid)
    fix_run_returns!(issue_id, id, "Merging", "head-#{id}-2", dirty())
    seed_attempts!(issue_id, %{conflict: 3})
    {pid, issue_id}
  end

  defp clear_fix_ticket_hold!(issue_id) do
    issue = %{Map.fetch!(World.get(:issues), issue_id) | repo_key: @repo_key}
    assert {1, _cache} = Dependencies.sweep([issue], Config.settings!().tracker.terminal_states, repo_key: @repo_key, tracker: Tracker, build: %{sha: nil})
  end

  describe "QA beside CI: the merge needs both" do
    test "CI failing while QA runs starts nothing; QA's fail and the CI failure go to one rework run, told both" do
      issue_id = ticket!("1", "QA", ci: :pending)
      run!(issue_id, "running")
      pid = start!()
      tick!(pid)
      assert %{rule: "R9"} = decision(issue_id)

      pr!("1", red())
      tick!(pid, 2)
      assert %{rule: "R9"} = decision(issue_id)
      assert World.calls(:rerun) == []
      assert moves(issue_id) == []
      # A pass still running has no findings: no run is told anything yet.
      assert PrWatch.ci_failure_for_run(issue_id) == nil

      # QA fails and hands the ticket to Rework, whose run may start before the watcher's next read.
      :ok = put_verdict(@repo_key, issue_id, "qa", "head-1-1", "fail")
      move!(issue_id, "Rework")
      assert %{commit_sha: "head-1-1", log_excerpt: "setup\nERROR: specs failed" <> _rest} = PrWatch.ci_failure_for_run(issue_id)

      run!(issue_id, "success")
      tick!(pid, 2)
      assert %{facts: %{review: :changes_requested}, decision: %{rule: "R26", kind: :dispatch}} = watch(issue_id)
      assert World.calls(:rerun) == []
      assert moves(issue_id) == []
      assert %{commit_sha: "head-1-1"} = PrWatch.ci_failure_for_run(issue_id)

      # The rework's push is a new head: the usual rules, and nothing old to tell.
      pr!("1", head_sha: "head-1-2")
      tick!(pid)
      assert %{rule: "R22"} = decision(issue_id)
      assert PrWatch.ci_failure_for_run(issue_id) == nil
    end

    test "CI failing on the head a working rework run started from is told to that run, once" do
      test = self()
      issue_id = ticket!("1", "Rework", ci: :pending)
      :ok = put_verdict(@repo_key, issue_id, "qa", "head-1-1", "fail")
      working_rework!(issue_id)
      pid = start!(steer: fn run, steer -> send(test, {:steered, run, steer}) && :ok end)
      tick!(pid)
      refute_received {:steered, _run, _steer}

      pr!("1", red())
      tick!(pid)
      assert_received {:steered, %{run_id: run_id, run_profile: %{kind: :rework, harness: "claude"}}, steer}
      assert run_id == "run-#{issue_id}"
      assert %{when: "next_turn", trigger: "ci_failed", repo_key: @repo_key, issue_id: ^issue_id, text: text} = steer
      assert text =~ "CI failed on your pull request's commit."
      assert text =~ "Failed checks: specs"
      assert text =~ "ERROR: specs failed"

      # The same failure read again is no news.
      tick!(pid, 2)
      refute_received {:steered, _run, _steer}
    end

    test "a CI failure known before the rework run starts is in its prompt, and a run with no prompt on a host yet is not told" do
      test = self()
      issue_id = ticket!("1", "Rework", red())
      :ok = put_verdict(@repo_key, issue_id, "qa", "head-1-1", "fail")
      pid = start!(steer: fn run, steer -> send(test, {:steered, run, steer}) && :ok end)
      tick!(pid)
      working_rework!(issue_id)
      tick!(pid)
      assert %{commit_sha: "head-1-1"} = PrWatch.ci_failure_for_run(issue_id)
      refute_received {:steered, _run, _steer}

      other = ticket!("2", "Rework", ci: :pending)
      :ok = put_verdict(@repo_key, other, "qa", "head-2-1", "fail")
      run!(other, "running")
      tick!(pid)
      pr!("2", red())
      tick!(pid)
      refute_received {:steered, _run, _steer}
    end

    test "the word to a working run goes to its host, and is on the ticket's record" do
      issue_id = ticket!("1", "Rework", ci: :pending)
      :ok = put_verdict(@repo_key, issue_id, "qa", "head-1-1", "fail")
      working_rework!(issue_id, %{host_id: "hst_ci_failed"})
      pid = start!()
      tick!(pid)
      pr!("1", red())
      tick!(pid)
      run_id = "run-#{issue_id}"
      assert %{^run_id => [%{steer: %{trigger: "ci_failed"}}]} = RunStore.list_pending_steers()

      :ok = Control.drop_pending_steers(run_id)
      events = TicketEvents.query(issue_id, types: ["conductor.steer"])
      assert [%{run_id: ^run_id, payload: %{trigger: "ci_failed", text: "From Symphony: " <> _rest}}] = events
    end

    test "a run that can no longer be told is said in the log" do
      issue_id = ticket!("1", "Rework", ci: :pending)
      :ok = put_verdict(@repo_key, issue_id, "qa", "head-1-1", "fail")
      working_rework!(issue_id)
      pid = start!()
      tick!(pid)
      pr!("1", red())
      assert capture_log(fn -> tick!(pid) end) =~ "PR watch could not tell the working run of CI's failure issue_id=#{issue_id}"
    end

    test "a red head in Merging whose merge the Conductor held goes to Rework once and stays: one rework run is next, told the CI failure" do
      issue_id = ticket!("1", "Merging", red())
      put_dispatch(@repo_key, issue_id, kind: :implementation)
      {:ok, _hold} = TicketEvents.record(@repo_key, issue_id, "conductor.instructions", %{junction: "message", text: "Give each case 60 s.", route: "hold"})

      pid = start!()
      tick!(pid)
      assert moves(issue_id) == ["Rework"]
      assert %{commit_sha: "head-1-1", log_excerpt: "setup\nERROR: specs failed" <> _rest} = PrWatch.ci_failure_for_run(issue_id)

      tick!(pid, 3)
      assert %{rule: "R26", kind: :dispatch} = decision(issue_id)
      assert moves(issue_id) == ["Rework"]
      assert World.calls(:rerun) == []
      assert %{commit_sha: "head-1-1"} = PrWatch.ci_failure_for_run(issue_id)

      # The run that answers the hold started: a red head after it is CI's again.
      put_dispatch(@repo_key, issue_id, kind: :rework)
      tick!(pid)
      assert %{rule: "R22"} = decision(issue_id)
    end

    test "another check failing on the head QA is on is told too, and a log GitHub won't give leaves the checks named" do
      issue_id = ticket!("1", "QA", red())
      run!(issue_id, "running")
      pid = start!()
      tick!(pid)
      assert %{failed_checks: [%{name: "specs"}]} = watch(issue_id).head_failure

      lint = %{name: "lint", run_id: "78", job_id: 780, workflow_name: "lint", conclusion: "FAILURE"}
      World.update(:log, fn _log -> :unreadable end)
      pr!("1", failed_checks: red()[:failed_checks] ++ [lint])
      assert capture_log(fn -> tick!(pid) end) =~ "PR watch could not read the failed log of the head a rework run may answer issue_id=#{issue_id}"
      assert %{failed_checks: [%{name: "specs"}, %{name: "lint"}], log_excerpt: ""} = watch(issue_id).head_failure
    end

    test "CI failing beside a QA pass is one CI Fix from Merging; its new head goes through QA, which decides whether the pass still covers it" do
      issue_id = ticket!("1", "QA", ci: :pending)
      run!(issue_id, "running")
      pid = start!()
      tick!(pid)
      pr!("1", red())
      tick!(pid)
      assert moves(issue_id) == []

      # QA passes: the red head is not merged, and is rerun, then fixed.
      :ok = put_verdict(@repo_key, issue_id, "qa", "head-1-1", "pass")
      run!(issue_id, "success")
      move!(issue_id, "Merging")
      tick!(pid)
      assert %{rule: "R22"} = decision(issue_id)
      tick!(pid)
      assert moves(issue_id) == ["CI Fix"]
      assert CiFix.origin(issue_id) == "Merging"
      assert World.calls(:merge) == []

      # The fix pushed a new head and it is green: back through QA.
      record_fix_run!(issue_id)
      pr!("1", head_sha: "head-1-2", ci: :green, failing_check: nil, failed_checks: [])
      tick!(pid)
      assert moves(issue_id) == ["CI Fix", "QA"]
      assert CiFix.origin(issue_id) == nil
      tick!(pid)
      assert %{rule: "R27", kind: :dispatch} = decision(issue_id)

      # QA's pass on record on the new head, and CI green: it merges.
      :ok = put_verdict(@repo_key, issue_id, "qa", "head-1-2", "pass")
      move!(issue_id, "Merging")
      tick!(pid)
      assert World.calls(:merge) == [{"https://github.com/acme/app/pull/1", "head-1-2"}]
    end
  end

  describe "the red head of a reviewed ticket (TP-920/TP-892, D15 (c))" do
    test "reruns once, goes to CI Fix with its origin, again for each red head, and at 10 red runs files a fix ticket for CI" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()

      for run <- 1..10 do
        head = "head-1-#{run}"
        pr!("1", head_sha: head)
        # Each run fails differently, so no same-failure streak cuts the 10 runs short.
        World.update(:log, fn _log -> "setup\nERROR: specs failed at stub_test.exs:#{run}\nstack" end)

        # The first read of a red head reruns its failed check; the head still red goes to CI Fix.
        tick!(pid)
        assert %{rule: "R22", kind: :rerun_failed} = decision(issue_id)
        tick!(pid)
        assert %{rule: "R21", kind: :ci_fix, reason: reason} = decision(issue_id)
        assert reason == "The `specs` check failed on PR #1: CI Fix run #{run} of 10"
        assert state(issue_id) == "CI Fix"
        assert CiFix.origin(issue_id) == "QA"

        # The run fixed nothing: it pushed a new head, still red, and handed the ticket back.
        fix_run_returns!(issue_id, "1", "QA", "head-1-#{run + 1}", red())
      end

      assert length(World.calls(:rerun)) == 10
      assert moves(issue_id) == List.duplicate("CI Fix", 10)

      # The backstop: one fix ticket for the failing check and a Blocked hold, with no Linear blocker link. The
      # read after the 10th run ended spent its count.
      tick!(pid)
      assert %{red: 10, fix_failures: failures} = attempts(issue_id)
      assert length(failures) == 10
      assert hd(failures) == %{check: "specs", error: "ERROR: specs failed at stub_test.exs:1", head_sha: "head-1-1"}
      assert [{"TP-901", %{component: "ci:specs", scope: @repo_key, title: "Self-heal: CI keeps failing the specs check", description: description}}] = World.calls(:fix_ticket)
      assert description =~ "The failure may be that pull request's own rather than this repo's CI"
      assert description =~ "https://github.com/acme/app/pull/1"
      assert World.calls(:blocked_by) == []
      assert fix_waits(issue_id) == ["TP-901"]
      refute deciding(issue_id)

      assert %{rule: "R20", kind: :file_fix_ticket, reason: "CI keeps failing: waiting on TP-901, a fix ticket for the `specs` check", owner: :symphony} =
               decision(issue_id)

      assert decision(issue_id).waits_on == %{type: "fix_ticket", keys: ["TP-901"]}
      assert state(issue_id) == "QA"
      assert moves(issue_id) == List.duplicate("CI Fix", 10)

      # Held, the ticket waits on its fix ticket, and nothing is filed or moved again.
      tick!(pid, 3)
      assert %{rule: "R4", reason: "CI keeps failing: waiting on TP-901, a fix ticket for the `specs` check"} = decision(issue_id)
      assert decision(issue_id).waits_on == %{type: "fix_ticket", keys: ["TP-901"]}
      assert length(World.calls(:fix_ticket)) == 1
      assert moves(issue_id) == List.duplicate("CI Fix", 10)

      # The R20 wait as the state API shows it.
      assert PrWatch.dispatch_reason(Map.fetch!(World.get(:issues), issue_id), Config.settings!()) =~ "waiting on TP-901"
    end

    test "a second ticket at the backstop on the same check reuses the open fix ticket, with its own evidence" do
      first = ticket!("1", "QA", red())
      second = ticket!("2", "QA", red())
      pid = start!()
      tick!(pid)

      for issue_id <- [first, second], do: seed_attempts!(issue_id, %{red: 10, fix_failures: [%{check: "specs", error: "ERROR in #{issue_id}"}]})
      tick!(pid)

      assert [{"TP-901", _attrs}] = World.calls(:fix_ticket)
      assert World.calls(:blocked_by) == []

      for issue_id <- [first, second] do
        assert fix_waits(issue_id) == ["TP-901"]
      end

      assert [{"TP-901", evidence}] = World.calls(:evidence)
      assert evidence =~ "TP-2"
      assert evidence =~ "ERROR in #{second}"
      assert evidence =~ "https://github.com/acme/app/pull/2"
    end

    test "the fix ticket landing clears the hold and restarts the red count; the same failure after it escalates once" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()
      tick!(pid)
      seed_attempts!(issue_id, %{red: 10})
      tick!(pid)
      assert paused?(issue_id)

      # The fix ticket goes to Done: the hold clears by itself and the red count restarts.
      World.update(:fix_tickets, &Map.put(&1, "TP-901", "Done"))
      clear_fix_ticket_hold!(issue_id)
      refute paused?(issue_id)

      # The red count reads 0 of 10, and the head, still red (and rerun already), goes to CI Fix again.
      tick!(pid)
      assert %{red_attempts: 0, max_red_attempts: 10} = watch(issue_id).facts
      assert %{rule: "R21", reason: "The `specs` check failed on PR #1: CI Fix run 1 of 10"} = decision(issue_id)
      assert %{red: 0, fix_ticket: nil, pending: %{cause: :red}} = attempts(issue_id)
      assert state(issue_id) == "CI Fix"

      # The same failure reaches the backstop again on the next head: the lane asks a person, once.
      fix_run_returns!(issue_id, "1", "QA", "head-1-2", red())
      seed_attempts!(issue_id, %{red: 10})
      tick!(pid, 3)

      assert [{"TP-901", _attrs}] = World.calls(:fix_ticket)
      assert %{title: "Self-heal is stuck on the ci specs block"} = deciding(issue_id)
      assert [_one] = Enum.filter(comments(issue_id), &String.starts_with?(&1, "## Decision needed: Self-heal is stuck"))
      assert %{rule: "R4", owner: :person} = decision(issue_id)
    end

    test "a Merging ticket at the backstop has auto-merge turned off before it is paused on the fix ticket" do
      issue_id = ticket!("1", "Merging", red() ++ [auto_merge: :armed])
      pid = start!()
      tick!(pid)
      World.clear_calls()
      seed_attempts!(issue_id, %{red: 10})
      tick!(pid)

      order = World.all_calls() |> Enum.map(&elem(&1, 0)) |> Enum.filter(&(&1 in [:disarm, :fix_ticket]))
      assert [:disarm, :fix_ticket] = order
      assert pr("1").auto_merge == :off
      assert paused?(issue_id)
      assert state(issue_id) == "Merging"
    end

    test "max_fix_attempts set to 4 files the fix ticket at 4, while a conflict still gets 3 fix runs" do
      workflow!(%{max_retries: 4})
      red_id = ticket!("1", "QA", red())
      conflict_id = ticket!("2", "QA", dirty())
      pid = start!()
      tick!(pid)

      assert %{max_red_attempts: 4} = watch(red_id).facts
      assert %{rule: "R14", reason: "PR #2 conflicts with main: conflict fix run 1 of 3"} = decision(conflict_id)
      seed_attempts!(red_id, %{red: 3})
      tick!(pid)
      assert %{rule: "R21", reason: "The `specs` check failed on PR #1: CI Fix run 4 of 4"} = decision(red_id)

      fix_run_returns!(red_id, "1", "QA", "head-1-2", red())
      tick!(pid)
      assert %{rule: "R20"} = decision(red_id)
      assert [{"TP-901", _attrs}] = World.calls(:fix_ticket)

      # In CI Fix, the conflict fix stays due on the head until its run ends: no attempt spent yet (TP-1518).
      assert %{rule: "R14", reason: "PR #2 conflicts with main: conflict fix run 1 of 3", outcome: :recorded} = decision(conflict_id)
      assert %{conflict: 0, pending: %{cause: :conflict, head_sha: "head-2-1"}} = attempts(conflict_id)
      fix_run_returns!(conflict_id, "2", "QA", "head-2-2", dirty())
      seed_attempts!(conflict_id, %{conflict: 3})
      tick!(pid)
      assert %{rule: "R15a", kind: :to_rework} = decision(conflict_id)
    end

    test "red and conflict keep separate counts: after 2 red and 1 conflict, a red head still goes to CI Fix as run 3 of 10" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()
      tick!(pid)
      seed_attempts!(issue_id, %{red: 2, conflict: 1})
      tick!(pid)

      assert %{red_attempts: 2, conflict_attempts: 1} = watch(issue_id).facts
      assert %{rule: "R21", reason: "The `specs` check failed on PR #1: CI Fix run 3 of 10"} = decision(issue_id)
      assert %{red: 2, conflict: 1, pending: %{cause: :red}} = attempts(issue_id)
    end

    test "a conflicting PR whose checks read green resets neither count; a green, conflict-free head resets both" do
      issue_id = ticket!("1", "Code Review", dirty() ++ [head_sha: "head-1-9"])
      pid = start!()
      tick!(pid)
      assert state(issue_id) == "CI Fix"
      fix_run_returns!(issue_id, "1", "Code Review", "head-1-10", dirty())
      seed_attempts!(issue_id, %{red: 2, conflict: 1})

      # The fix run that ended spends its count; the conflict still there sends conflict fix run 3.
      tick!(pid)
      assert %{red: 2, conflict: 2, pending: %{head_sha: "head-1-10"}} = attempts(issue_id)
      assert %{rule: "R14", reason: "PR #1 conflicts with main: conflict fix run 3 of 3"} = decision(issue_id)

      fix_run_returns!(issue_id, "1", "Code Review", "head-1-11", ci: :green, mergeable: :clean)
      tick!(pid)
      assert %{red: 0, conflict: 0} = attempts(issue_id)
      assert %{rule: "R27", kind: :dispatch} = decision(issue_id)

      # A later conflict starts again at attempt 1.
      pr!("1", dirty())
      tick!(pid)
      assert %{rule: "R14", reason: "PR #1 conflicts with main: conflict fix run 1 of 3"} = decision(issue_id)
    end
  end

  describe "CI cases nothing handled before (TP-943)" do
    defp timeout_ms, do: Config.settings!().ci.merging_wait_timeout_ms

    # A person answers the ticket's open question, as the Inbox records it: the answer in the
    # ticket's decisions, then the hold cleared.
    defp answer!(issue_id, key, title, answer) do
      entry = SymphonyElixir.Decisions.entry(key, ~D[2026-10-16], title, title, answer)
      {:ok, _decisions} = RunStore.record_ticket_decisions(@repo_key, issue_id, [entry])
      withdraw!(issue_id)
    end

    # The Director's pick of an option with their own words, as the control API's Decide answers
    # the open question: the words are the answer, the option is the pick.
    defp pick!(issue_id, title, words, option) do
      ticket = {:ticket, @repo_key, issue_id}
      %{id: id} = Enum.find(Questions.open(ticket), &(&1.title == title))
      {:ok, _question} = Questions.answer(ticket, id, words, option: option)
      :ok
    end

    defp asked(issue_id, title), do: Enum.count(comments(issue_id), &(&1 =~ "## Decision needed: #{title}"))

    test "walkthrough 1: a repo with no workflows gets its reviewer on a head with no checks (G1, D2)" do
      issue_id = ticket!("1", "Code Review", ci: :none, check_names: [])
      pid = start!()
      tick!(pid)

      assert %{rule: "R27", kind: :dispatch, reason: "No CI configured on main: counts as green, so the reviewer runs"} = decision(issue_id)
      assert PrWatch.dispatch_reason(Map.fetch!(World.get(:issues), issue_id), Config.settings!()) == nil
    end

    test "a head with no checks while the base has workflows waits for them, and goes on without them past the wait" do
      issue_id = ticket!("1", "Merging", auto_merge: :armed, ci: :pending, awaiting_checks: true, check_names: [])
      pid = start!()
      tick!(pid)
      assert %{rule: "R32", kind: :wait, owner: :ci} = decision(issue_id)

      advance!(timeout_ms())
      tick!(pid)
      assert %{rule: "R29", kind: :merge_now} = decision(issue_id)
    end

    test "walkthrough 2–3: a required check that never reports asks a person past the wait; proceeding waives it for that head only (G2, D3)" do
      issue_id = ticket!("1", "Merging", auto_merge: :armed, ci: :required_missing, missing_checks: ["build"], run_ids: ["40", "41"])
      title = "Check build never reported on TP-1"
      pid = start!()

      # Within the wait the head reads as running, in any phase.
      tick!(pid)
      assert %{rule: "R32", kind: :wait} = decision(issue_id)
      refute deciding(issue_id)

      advance!(timeout_ms())
      tick!(pid, 3)
      assert %{title: ^title, options: options} = deciding(issue_id)
      assert Enum.map(options, & &1.label) == ["Proceed without it for this PR", "Rerun the checks", "Fix the workflow in Rework"]
      assert asked(issue_id, title) == 1
      assert %{rule: "R4", owner: :person} = decision(issue_id)
      assert state(issue_id) == "Merging"

      # Proceed: the ticket continues on that head.
      answer!(issue_id, "c1", title, "Proceed without it for this PR")
      tick!(pid)
      assert %{rule: "R29", kind: :merge_now} = decision(issue_id)
      assert %{ci: :green} = watch(issue_id).facts

      # A new head waits for the check again, and asks again past the wait.
      move!(issue_id, "Merging")
      seed_attempts!(issue_id, %{trusted_head: "head-1-2"})
      pr!("1", head_sha: "head-1-2", auto_merge: :armed)
      tick!(pid)
      assert %{rule: "R32"} = decision(issue_id)
      advance!(timeout_ms())
      tick!(pid)
      assert asked(issue_id, title) == 2

      # Rerun: the head's runs run again (one GitHub refused is logged), and the wait starts over.
      answer!(issue_id, "c2", title, "2")
      assert capture_log(fn -> tick!(pid) end) =~ "PR watch could not rerun run 41"
      assert World.calls(:rerun_all) == [{"40", "acme/app"}, {"41", "acme/app"}]
      assert %{rule: "R32"} = decision(issue_id)
      advance!(timeout_ms())
      tick!(pid)
      assert asked(issue_id, title) == 3

      # Fix the workflow in Rework: the answer moved it there; the rework run goes ahead and nothing is asked again.
      answer!(issue_id, "c3", title, "Fix the workflow in Rework")
      move!(issue_id, "Rework")
      tick!(pid, 2)
      assert %{rule: "R26", kind: :dispatch} = decision(issue_id)
      assert asked(issue_id, title) == 3
    end

    test "R17: a pick sent with the person's own words acts on the pick, not on the words" do
      issue_id = ticket!("1", "Merging", auto_merge: :armed, ci: :required_missing, missing_checks: ["build"], run_ids: ["40"])
      title = "Check build never reported on TP-1"
      pid = start!()
      tick!(pid)
      advance!(timeout_ms())
      tick!(pid, 3)
      assert asked(issue_id, title) == 1

      # Rerun the checks, with words that name no option: the head's runs run again.
      pick!(issue_id, title, "Probably a lost runner, give it another go.", "Rerun the checks")
      tick!(pid)
      assert World.calls(:rerun_all) == [{"40", "acme/app"}]
      assert %{rule: "R32"} = decision(issue_id)
      advance!(timeout_ms())
      tick!(pid)
      assert asked(issue_id, title) == 2

      # Proceed, with words that open with another option's label: the check is waived for the head.
      pick!(issue_id, title, "Rerun the checks would not help; the check was renamed.", "Proceed without it for this PR")
      tick!(pid)
      assert %{rule: "R29", kind: :merge_now} = decision(issue_id)
      assert %{ci: :green} = watch(issue_id).facts
      assert World.calls(:rerun_all) == [{"40", "acme/app"}]
    end

    test "an answer that picks no option asks again once the wait passes again" do
      issue_id = ticket!("1", "Merging", auto_merge: :armed, ci: :required_missing, missing_checks: ["build"])
      pid = start!()
      tick!(pid)
      advance!(timeout_ms())
      tick!(pid, 2)
      assert asked(issue_id, "Check build never reported on TP-1") == 1
      answer!(issue_id, "c1", "Check build never reported on TP-1", "not sure")
      tick!(pid)
      assert %{rule: "R32"} = decision(issue_id)
      advance!(timeout_ms())
      tick!(pid)
      assert asked(issue_id, "Check build never reported on TP-1") == 2
    end

    test "a check red on the base too waits on CI, spends no CI Fix, is logged once per base and clears once the base is green" do
      first = ticket!("1", "Merging", red() ++ [red_kind: :also_red_on_base])
      second = ticket!("2", "Merging", red() ++ [red_kind: :also_red_on_base])
      pid = start!()

      log = capture_log(fn -> tick!(pid, 3) end)
      assert %{rule: "R23", kind: :wait, owner: :ci, reason: "The `specs` check is red on the base branch too"} = decision(first)
      assert %{rule: "R23"} = decision(second)
      assert [_once] = Regex.scan(~r/the `specs` check is red on main too/, log)
      assert moves(first) == [] and moves(second) == []
      assert World.calls(:rerun) == []
      assert %{red: 0} = attempts(first)
      assert PrWatch.red_bases() == [%{base: "main", check: "specs", issue_identifiers: ["TP-1", "TP-2"]}]

      # The base went green: the head is a plain failure again, and the wait is gone.
      pr!("1", red_kind: :failure)
      pr!("2", red_kind: :failure)
      log = capture_log(fn -> tick!(pid) end)
      assert log =~ "no PR waits on the `specs` check of main any more"
      assert PrWatch.red_bases() == []
      # TP-1587: the held head takes main's fix by a branch update, not a rerun or CI Fix.
      assert %{rule: "R20a", kind: :update_branch} = decision(first)
      assert World.calls(:rerun) == []
      assert moves(first) == []
    end

    test "a workflow whose every run was cancelled is rerun once per cancellation, with no attempt spent (R19)" do
      cancelled = [red_kind: :cancelled, failed_checks: [%{name: "specs", run_id: "77", workflow_name: "ci", conclusion: "CANCELLED"}]]
      issue_id = ticket!("1", "Merging", red() ++ cancelled)
      pid = start!()
      tick!(pid)
      assert %{rule: "R19", kind: :wait, owner: :ci, clears_when: "the rerun reports"} = decision(issue_id)
      assert upkept(issue_id) == [{"U2", :rerun_failed, "head-1-1"}]

      # Reads before GitHub queues the rerun wait on it, and never rerun the same cancellation again.
      tick!(pid, 2)
      assert World.calls(:rerun) == ["77"]
      assert upkept(issue_id) == [{"U2", :rerun_failed, "head-1-1"}]
      assert %{rule: "R19", kind: :wait, owner: :ci, clears_when: "the rerun reports"} = decision(issue_id)
      assert %{red: 0, fix_failures: []} = attempts(issue_id)
      assert moves(issue_id) == []

      # A rerun that never reports is a silent wait past the CI bound, its line naming what is stuck.
      advance!(Config.settings!().ci.merging_wait_timeout_ms + 1)
      log = capture_log(fn -> tick!(pid) end)
      assert log =~ "pr_watch.silent_wait issue_id=#{issue_id} issue_identifier=TP-1"
      assert log =~ "rule=R19 bound=ci.merging_wait_timeout_ms"
      assert log =~ ~s[action=wait decision="Every run of the `specs` check was cancelled: Symphony reruns each new cancellation, up to 2 times on the head, with no attempt spent"]
    end

    # The head red only on `checks`, cancelled by GitHub; `names` are every check the head reports.
    defp cancelled(checks, names) do
      [ci: :red, red_kind: :cancelled, failing_check: hd(checks).name, failed_checks: checks]
      |> Keyword.merge(check_names: names, past_cancelled: nil)
    end

    test "walkthrough 1: two workflows cancelled minutes apart on one head are each rerun as they are cancelled (R19)" do
      e2e = %{name: "update, restart and rollback", run_id: "39571199789", job_id: 1, workflow_name: "macos-e2e", conclusion: "CANCELLED"}
      install = %{name: "install script", run_id: "39571199843", job_id: 2, workflow_name: "macos", conclusion: "CANCELLED"}
      names = ["specs", e2e.name, install.name]
      running = [ci: :pending, red_kind: :failure, failing_check: nil, failed_checks: []]
      issue_id = ticket!("1", "Merging", [auto_merge: :armed] ++ cancelled([e2e], names))
      pid = start!()

      tick!(pid)
      assert World.calls(:rerun) == ["39571199789"]
      assert %{rule: "R19", kind: :wait} = decision(issue_id)
      assert [{"U2", :rerun_failed, _head}] = upkept(issue_id)

      # GitHub queues the rerun: the head reads as running.
      pr!("1", running)
      tick!(pid)
      assert %{rule: "R32", kind: :wait} = decision(issue_id)

      # Minutes later the other workflow's run is cancelled on the same head: rerun at the next read.
      pr!("1", cancelled([install], names))
      tick!(pid)
      assert World.calls(:rerun) == ["39571199789", "39571199843"]
      assert [{"U2", :rerun_failed, _head} | _older] = upkept(issue_id)
      assert length(upkept(issue_id)) == 2

      # The first rerun is cancelled again by GitHub: a new attempt, so new job ids, rerun once more.
      pr!("1", cancelled([%{e2e | job_id: 3}], names))
      tick!(pid)
      assert World.calls(:rerun) == ["39571199789", "39571199843", "39571199789"]

      # Both pass: it merges, and no CI Fix attempt was spent.
      pr!("1", ci: :green, red_kind: :failure, failing_check: nil, failed_checks: [])
      tick!(pid)
      assert %{rule: "R29", kind: :merge_now} = decision(issue_id)
      assert %{red: 0, fix_failures: []} = attempts(issue_id)
      assert moves(issue_id) == ["Done"]
    end

    test "a rerun of a cancelled check that dropped out of the rollup keeps the head running" do
      install = %{name: "install script", run_id: "22", job_id: 2, workflow_name: "macos", conclusion: "CANCELLED"}
      issue_id = ticket!("1", "Merging", [auto_merge: :armed] ++ cancelled([install], ["specs", "install script"]))
      pid = start!()
      tick!(pid)

      pr!("1", ci: :green, red_kind: :failure, failing_check: nil, failed_checks: [], check_names: ["specs"])
      tick!(pid)
      assert %{rule: "R32", kind: :wait} = decision(issue_id)
      refute watch(issue_id).attempts.reruns |> Map.has_key?("head-1-1")
    end

    @image_runner_full "The job's Docker disk was full: 15.8 of 15.8 GB."

    # The runner of the head's failed `images` job, whose end the VM has not said, and the job as
    # GitHub's delivery left it.
    defp failed_on_runner!(github_job_id, run_attempt) do
      place = %{host_id: "hst_1", repository_id: "app", github: "acme/app", labels: ["symphony-linux"]}
      runner = Entity.new(Runner, Map.merge(place, %{state: "busy", state_at: DateTime.to_iso8601(now()), lost: false}), now())
      {:ok, _runner, []} = Store.write(fn -> with(:ok <- Store.insert(Runner, runner), do: {:ok, runner, []}) end)

      said = %{
        "id" => github_job_id,
        "run_id" => 100,
        "run_attempt" => run_attempt,
        "workflow_name" => "ci",
        "name" => "images",
        "html_url" => "https://github.com/acme/app/actions/runs/100/job/#{github_job_id}",
        "labels" => ["symphony-linux"],
        "status" => "completed",
        "conclusion" => "failure",
        "head_sha" => "head-1-1",
        "runner_name" => runner.id
      }

      :ok = said |> Jobs.read() |> Jobs.record("app")
      runner.id
    end

    # The VM's report that its runner ended with its Docker disk full.
    defp ended_full!(runner_id) do
      peak = %{"used_bytes" => 17_000_000_000, "size_bytes" => 17_000_000_000, "used_inodes" => 5, "inodes" => 100}
      disk = %{"name" => "docker", "size_bytes" => 17_179_869_184, "full" => true, "peak" => peak}
      :ok = Runners.after_report("hst_1", Runners.read_report([%{"id" => runner_id, "state" => "ended", "disks" => [disk]}], nil), now())
    end

    defp mark_job!(github_job_id, fields) do
      job = Enum.find(Jobs.list(), &(&1.github_job_id == github_job_id))
      {:ok, _job, []} = Store.write(fn -> with({:ok, job} <- Store.update(GitHubJob, job.id, fields, now()), do: {:ok, job, []}) end)
    end

    defp start_reading_github!(opts \\ []) do
      test = self()
      timer = fn message, delay_ms -> send(test, {:timer, message, delay_ms}) end
      reading = [fetch: SymphonyElixir.PrWatch.Fetch, gh_runner: gh_of_checks(), timer: timer, follow_records: true]
      start!(Keyword.merge(reading, opts))
    end

    # The watcher asked itself to read the head again at once, which the test's timer hands back.
    defp read_again!(pid) do
      settle!(pid)
      assert_received {:timer, :confirm, 0}
      send(pid, :confirm)
      settle!(pid)
    end

    defp rollup_check(name, conclusion, job, run \\ 100) do
      %{
        "__typename" => "CheckRun",
        "name" => name,
        "status" => if(conclusion, do: "COMPLETED", else: "QUEUED"),
        "conclusion" => conclusion,
        "completedAt" => if(conclusion, do: DateTime.to_iso8601(now())),
        "detailsUrl" => "https://github.com/acme/app/actions/runs/#{run}/job/#{job}",
        "checkSuite" => %{"workflowRun" => %{"workflow" => %{"name" => "ci"}}}
      }
    end

    # The job of `check`, as the jobs API lists it: `ci` sums the others up, so it starts after them.
    defp job_of(%{"conclusion" => conclusion, "name" => name, "detailsUrl" => url}, runners) do
      id = url |> String.split("/") |> List.last() |> String.to_integer()
      conclusion = String.downcase(conclusion)

      %{
        "id" => id,
        "name" => name,
        "conclusion" => conclusion,
        "runner_name" => runners[id],
        "started_at" => if(name == "ci", do: "2026-10-16T12:00:10Z", else: "2026-10-16T11:50:00Z"),
        "completed_at" => if(name == "ci", do: "2026-10-16T12:00:20Z", else: "2026-10-16T12:00:00Z"),
        "steps" => [%{"name" => "Summarize", "number" => 1, "conclusion" => conclusion}]
      }
    end

    # GitHub, as the real `Fetch` reads the PR's head and the jobs of its run.
    defp serve_checks!(checks), do: World.update(:checks, fn _checks -> checks end)

    defp gh_of_checks do
      fn
        ["api", "--include" | _query], _opts ->
          pull = %{
            "id" => "PR_1",
            "number" => 1,
            "url" => "https://github.com/acme/app/pull/1",
            "state" => "OPEN",
            "isDraft" => false,
            "merged" => false,
            "baseRefName" => "main",
            "headRefName" => "auto/TP-1",
            "headRefOid" => "head-1-1",
            "mergeable" => "MERGEABLE",
            "mergeStateStatus" => "CLEAN",
            "autoMergeRequest" => if(pr("1").auto_merge == :armed, do: %{"enabledAt" => DateTime.to_iso8601(now())}),
            "headRef" => %{"name" => "auto/TP-1"},
            "commits" => %{"nodes" => [%{"commit" => %{"statusCheckRollup" => %{"contexts" => %{"nodes" => World.get(:checks)}}}}]}
          }

          {"HTTP/2.0 200 OK\r\nX-Ratelimit-Remaining: 4000\r\n\r\n" <>
             Jason.encode!(%{"data" => %{"repository" => %{"defaultBranchRef" => %{"name" => "main"}, "pullRequest" => pull}}}), 0}

        ["api", "repos/acme/app/actions/runs/100/jobs?per_page=100"], _opts ->
          runners = Map.new(Jobs.list(), &{&1.github_job_id, &1.runner_name})
          failed = Enum.filter(World.get(:checks), & &1["conclusion"])
          {Jason.encode!(%{"jobs" => Enum.map(failed, &job_of(&1, runners))}), 0}

        ["api", "repos/acme/app/actions/jobs/" <> _log], _opts ->
          {"2026-10-16T12:00:11.0Z ##[error]Process completed with exit code 1.\n", 0}

        ["run", "list" | _base_runs], _opts ->
          {"[]", 0}

        ["api", "repos/acme/app/actions/runs?" <> _head], _opts ->
          {~s({"workflow_runs":[]}), 0}

        ["api", "repos/acme/app/rules/branches/" <> _branch], _opts ->
          {"[]", 0}

        ["api", _branch], _opts ->
          {"{}", 0}
      end
    end

    test "walkthrough: a check whose runner's disk filled waits for Symphony's rerun, in words, with no rerun or CI Fix of the watcher's; the rerun passes and it merges" do
      issue_id = ticket!("1", "Merging", auto_merge: :armed)
      runner_id = failed_on_runner!(1, 1)
      gate = rollup_check("ci", "FAILURE", 2)
      serve_checks!([rollup_check("specs", "SUCCESS", 3), rollup_check("images", "FAILURE", 1)])
      pid = start_reading_github!()

      # GitHub's delivery came before the VM's word.
      tick!(pid)
      assert %{rule: "R32", owner: :ci, reason: unknown} = decision(issue_id)
      assert unknown =~ "The `images` check"
      assert unknown =~ "the VM has not said yet how the runner ended"

      # The VM's report has the head read again, with no tick.
      ended_full!(runner_id)
      read_again!(pid)
      again = "The `images` check on PR #1 failed for the runner, not for the code, and Symphony has GitHub run it again. #{@image_runner_full}"
      assert %{rule: "R32", owner: :ci, reason: ^again <> _auto_merge} = decision(issue_id)
      assert %{ci: :pending, runner_failure: failure} = watch(issue_id).facts
      assert failure == %{checks: ["images"], reason: @image_runner_full, no_rerun: nil}

      # The gate that sums it up fails too, and is not acted on.
      serve_checks!([rollup_check("specs", "SUCCESS", 3), rollup_check("images", "FAILURE", 1), gate])
      tick!(pid)
      assert %{rule: "R19b", owner: :ci, reason: reason} = decision(issue_id)
      assert reason == "#{again} The `ci` check failed too: Symphony acts on it once its workflow run finishes"

      # GitHub was asked and lists neither until the new attempt is queued.
      mark_job!(1, %{rerun: "asked"})
      serve_checks!([rollup_check("specs", "SUCCESS", 3)])
      tick!(pid)
      assert %{rule: "R32", reason: ^again <> _auto_merge} = decision(issue_id)

      # The rerun runs, then passes.
      serve_checks!([rollup_check("specs", "SUCCESS", 3), rollup_check("images", nil, 5)])
      tick!(pid)
      assert %{rule: "R32", reason: "Checks are running" <> _rest} = decision(issue_id)
      serve_checks!([rollup_check("specs", "SUCCESS", 3), rollup_check("images", "SUCCESS", 5), rollup_check("ci", "SUCCESS", 6)])
      tick!(pid)

      assert World.calls(:rerun) == []
      assert moves(issue_id) == ["Done"]
      assert "CI failed" not in for({^issue_id, label} <- World.calls(:label), do: label)
    end

    # Symphony's runners look, with GitHub answering `answer` to a rerun it is asked for.
    defp look_for_reruns!(answer) do
      test = self()

      gh = fn ["api", "repos/acme/app/actions/jobs/" <> job_and_rerun | _method], _opts ->
        send(test, {:rerun_asked, job_and_rerun})
        answer
      end

      Reruns.look([%{key: "app", github: "acme/app"}], gh_runner: gh)
    end

    test "walkthrough: a rerun that fills its disk again asks a person with no CI Fix, and the answer has it run again or leaves it, while a failure of the code beside it is rerun and repaired as ever" do
      issue_id = ticket!("1", "Merging", auto_merge: :armed)
      runner_id = failed_on_runner!(1, 1)
      ended_full!(runner_id)
      serve_checks!([rollup_check("images", "FAILURE", 1)])
      pid = start_reading_github!()
      tick!(pid)
      assert %{rule: "R32"} = decision(issue_id)

      # What the second attempt's end records has the heads that wait for a rerun read again.
      second = failed_on_runner!(5, 2)
      ended_full!(second)
      mark_job!(1, %{rerun: "asked"})
      mark_job!(5, %{workflow_path: ".github/workflows/ci.yml"})
      serve_checks!([rollup_check("images", "FAILURE", 5), rollup_check("ci", "FAILURE", 6)])
      :ok = look_for_reruns!({"", 0})
      refute_received {:rerun_asked, _path}
      read_again!(pid)

      title = "Check images failed for its runner on TP-1"
      assert %{title: ^title, question: question, options: options} = deciding(issue_id)

      assert question ==
               "The images check on PR #1 of TP-1 failed for Symphony's runner, not for the code. #{@image_runner_full} " <>
                 "Symphony does not run it again by itself: it had been run again already. Should it run again on a fresh runner?"

      assert Enum.map(options, & &1.label) == ["Run it again", "Leave it to me"]
      assert %{ci: :red, red_kind: :runner_failure, failing_check: "images"} = watch(issue_id).facts
      tick!(pid, 2)
      assert %{rule: "R4", owner: :person} = decision(issue_id)
      assert asked(issue_id, title) == 1

      again = "The `images` check on PR #1 failed for the runner, not for the code, and Symphony has GitHub run it again. #{@image_runner_full}"

      # "Run it again": the check waits at once, on the read the watcher holds and on a new one.
      pick!(issue_id, title, "Go for it", "Run it again")
      tick!(pid)
      assert %{owner: :ci, reason: ^again <> _gate} = decision(issue_id)

      # GitHub refuses: the person is asked again, with its words.
      capture_log(fn -> :ok = look_for_reruns!({"gh: Must have admin rights to the repository. (HTTP 403)", 1}) end)
      assert_received {:rerun_asked, "5/rerun"}
      read_again!(pid)
      assert %{title: ^title, question: question} = deciding(issue_id)
      assert question =~ "Symphony does not run it again by itself: GitHub refused: gh: Must have admin rights to the repository. (HTTP 403). Should it"
      assert asked(issue_id, title) == 2

      pick!(issue_id, title, "Run it again", "Run it again")
      tick!(pid)
      :ok = look_for_reruns!({"", 0})
      assert_received {:rerun_asked, "5/rerun"}
      assert %{rerun: "asked", rerun_refusal: nil} = Enum.find(Jobs.list(), &(&1.github_job_id == 5))
      tick!(pid)
      assert %{owner: :ci} = decision(issue_id)

      # It fills the third disk too. "Leave it to me": nothing is run or asked any more.
      third = failed_on_runner!(8, 3)
      ended_full!(third)
      serve_checks!([rollup_check("images", "FAILURE", 8), rollup_check("ci", "FAILURE", 9)])
      tick!(pid)
      assert asked(issue_id, title) == 3
      pick!(issue_id, title, "I give the machine a bigger disk first", "Leave it to me")
      tick!(pid, 2)
      assert %{rule: "R19c", kind: :wait, owner: :person, reason: reason} = decision(issue_id)
      assert reason == "A person takes care of the `images` check on PR #1, which failed for the runner, not for the code: Symphony runs nothing again"
      :ok = look_for_reruns!({"", 0})
      refute_received {:rerun_asked, _path}
      assert asked(issue_id, title) == 3

      # Their own rerun fails for its runner too, and is asked about. They run it again on GitHub:
      # nobody needs to answer.
      fourth = failed_on_runner!(10, 4)
      ended_full!(fourth)
      serve_checks!([rollup_check("images", "FAILURE", 10)])
      tick!(pid)
      assert %{title: ^title} = deciding(issue_id)
      serve_checks!([rollup_check("images", nil, 11)])
      tick!(pid, 2)
      assert deciding(issue_id) == nil
      assert %{rule: "R32", reason: "Checks are running" <> _rest} = decision(issue_id)

      assert World.calls(:rerun) == []
      assert moves(issue_id) == []
      assert %{red: 0} = attempts(issue_id)

      # Another workflow's check failed for the code: the watcher acts on that one.
      serve_checks!([rollup_check("images", "FAILURE", 10), rollup_check("ci", "FAILURE", 6), rollup_check("lint", "FAILURE", 7, 200)])
      tick!(pid)
      assert World.calls(:rerun) == ["200"]
      tick!(pid)
      assert moves(issue_id) == ["CI Fix"]
    end

    test "a refused rerun the watcher reads before it is told of it is asked about at once, and the notice asks nothing more" do
      issue_id = ticket!("1", "Merging", auto_merge: :armed)
      ended_full!(failed_on_runner!(5, 2))
      serve_checks!([rollup_check("images", "FAILURE", 5)])
      # The test tells the watcher of each change itself, so their order is fixed.
      pid = start_reading_github!(follow_records: false)
      tick!(pid)
      title = "Check images failed for its runner on TP-1"
      pick!(issue_id, title, "Go for it", "Run it again")
      tick!(pid)
      assert %{owner: :ci} = decision(issue_id)

      mark_job!(5, %{rerun_refusal: "gh: Must have admin rights to the repository. (HTTP 403)"})
      send(pid, {:ticket_record, @repo_key, issue_id, :changed, [:pause]})
      settle!(pid)
      assert %{title: ^title, question: question} = deciding(issue_id)
      assert question =~ "GitHub refused: gh: Must have admin rights to the repository. (HTTP 403). Should it"

      send(pid, {:ticket_event, %{type: "infrastructure.github_job_not_rerun"}})
      settle!(pid)
      tick!(pid, 2)
      assert asked(issue_id, title) == 2
      assert %{rule: "R4", owner: :person} = decision(issue_id)
    end

    test "walkthrough 2: a check cancelled a third time in a row asks to keep retrying or wait, naming the check and the cause (R19a)" do
      install = %{name: "install script", run_id: "39571199843", job_id: 2, workflow_name: "macos", conclusion: "CANCELLED"}
      names = ["specs", "install script"]
      title = "Check install script keeps being cancelled on TP-1"
      cancel! = fn job -> pr!("1", cancelled([%{install | job_id: job}], names)) end
      issue_id = ticket!("1", "Merging", cancelled([install], names))
      pid = start!()

      # Cancelled twice: rerun twice.
      tick!(pid)
      cancel!.(3)
      tick!(pid)
      assert World.calls(:rerun) == ["39571199843", "39571199843"]

      # A third time: the person is asked, and nothing is rerun or spent.
      cancel!.(4)
      tick!(pid, 2)
      assert World.calls(:rerun) == ["39571199843", "39571199843"]
      assert %{title: ^title, question: question, why: why, options: options} = deciding(issue_id)
      assert question == "GitHub cancelled the install script check on PR #1 of TP-1 3 times in a row without running it. Should Symphony keep retrying it, or wait?"
      assert why =~ "GitHub cancels a check it can't find a machine for, as happens when its macOS machines are busy."
      assert Enum.map(options, & &1.label) == ["Keep retrying", "Wait"]
      assert asked(issue_id, title) == 1
      assert %{rule: "R4", owner: :person} = decision(issue_id)
      assert %{red: 0} = attempts(issue_id)
      assert state(issue_id) == "Merging"

      # Keep retrying: rerun at once, and the bound starts again.
      answer!(issue_id, "c1", title, "Keep retrying")
      tick!(pid)
      assert length(World.calls(:rerun)) == 3
      cancel!.(5)
      tick!(pid)
      assert length(World.calls(:rerun)) == 4
      cancel!.(6)
      tick!(pid)
      assert asked(issue_id, title) == 2
      assert length(World.calls(:rerun)) == 4

      # Wait: nothing more is rerun or asked on the head, even when a person's rerun is cancelled again.
      answer!(issue_id, "c2", title, "Wait")
      tick!(pid)
      cancel!.(7)
      tick!(pid, 2)
      assert length(World.calls(:rerun)) == 4
      assert asked(issue_id, title) == 2
      assert %{rule: "R19a", kind: :wait, owner: :person} = decision(issue_id)

      # A new head starts afresh.
      pr!("1", [head_sha: "head-1-2"] ++ cancelled([%{install | job_id: 8}], names))
      tick!(pid)
      assert length(World.calls(:rerun)) == 5
    end

    test "R19a's question is withdrawn once the check runs again or its pull request has a new commit, and may be asked again" do
      install = %{name: "install script", run_id: "22", job_id: 2, workflow_name: "macos", conclusion: "CANCELLED"}
      names = ["specs", "install script"]
      title = "Check install script keeps being cancelled on TP-1"
      cancel! = fn job -> pr!("1", cancelled([%{install | job_id: job}], names)) end
      issue_id = ticket!("1", "Merging", cancelled([install], names))
      pid = start!()
      tick!(pid)

      for job <- [3, 4] do
        cancel!.(job)
        tick!(pid)
      end

      assert %{title: ^title} = deciding(issue_id)

      # A person ran it again on GitHub: nobody needs to answer.
      pr!("1", ci: :pending, red_kind: :failure, failing_check: nil, failed_checks: [])
      tick!(pid)
      refute deciding(issue_id)
      refute paused?(issue_id)

      # Cancelled once more on the same head: asked again; a new commit takes the question back.
      cancel!.(5)
      tick!(pid)
      assert %{title: ^title} = deciding(issue_id)
      pr!("1", head_sha: "head-1-2", ci: :pending, red_kind: :failure, failing_check: nil, failed_checks: [])
      tick!(pid)
      refute deciding(issue_id)
    end

    test "R19a: a pick sent with the person's own words acts on the pick, not on the words" do
      install = %{name: "install script", run_id: "39571199843", job_id: 2, workflow_name: "macos", conclusion: "CANCELLED"}
      names = ["specs", "install script"]
      title = "Check install script keeps being cancelled on TP-1"
      cancel! = fn job -> pr!("1", cancelled([%{install | job_id: job}], names)) end
      issue_id = ticket!("1", "Merging", cancelled([install], names))
      pid = start!()

      tick!(pid)
      cancel!.(3)
      tick!(pid)
      cancel!.(4)
      tick!(pid, 2)
      assert asked(issue_id, title) == 1
      assert length(World.calls(:rerun)) == 2

      # Keep retrying, with words that name no option: the check is rerun.
      pick!(issue_id, title, "GitHub macOS runner starvation; keep rerunning.", "Keep retrying")
      tick!(pid)
      assert length(World.calls(:rerun)) == 3
      refute match?(%{rule: "R19a", kind: :wait}, decision(issue_id))
      cancel!.(5)
      tick!(pid)
      cancel!.(6)
      tick!(pid)
      assert asked(issue_id, title) == 2
      assert length(World.calls(:rerun)) == 4

      # Wait, with words that read like a rerun: nothing is rerun, and the ticket waits on a person.
      pick!(issue_id, title, "Keep retrying later, once GitHub has machines.", "Wait")
      tick!(pid)
      cancel!.(7)
      tick!(pid, 2)
      assert length(World.calls(:rerun)) == 4
      assert %{rule: "R19a", kind: :wait, owner: :person} = decision(issue_id)
    end

    test "a check the base doesn't require, cancelled again after its reruns, is set aside instead of holding the ticket" do
      install = %{name: "install script", run_id: "22", job_id: 2, workflow_name: "macos", conclusion: "CANCELLED"}
      names = ["specs", "install script"]
      issue_id = ticket!("1", "Merging", cancelled([install], names) ++ [past_cancelled: :green])
      pid = start!()

      for job <- [3, 4] do
        tick!(pid)
        assert %{rule: "R19", kind: :wait} = decision(issue_id)
        pr!("1", cancelled([%{install | job_id: job}], names) ++ [past_cancelled: :green])
      end

      tick!(pid)
      assert %{rule: "R29", kind: :merge_now} = decision(issue_id)
      refute deciding(issue_id)
      assert World.calls(:rerun) == ["22", "22"]
      assert %{ci: :green, set_aside: ["install script"]} = watch(issue_id).facts
    end

    test "walkthrough 4: the same failure 3 CI Fix runs in a row files a fix ticket and holds the ticket, with no question (D15 (c))" do
      heads = ["aaaaaaa1", "bbbbbbb2", "ccccccc3", "ddddddd4"]
      issue_id = ticket!("1", "QA", red() ++ [head_sha: hd(heads)])
      pid = start!()

      for {head, run} <- Enum.with_index(Enum.take(heads, 3), 1) do
        tick!(pid)
        assert %{rule: "R22"} = decision(issue_id)
        # Twice in a row is not enough: another CI Fix run.
        assert %{same_failure_streak: streak} = watch(issue_id).facts
        assert streak == run - 1

        tick!(pid)
        assert %{rule: "R21", reason: reason} = decision(issue_id)
        assert reason == "The `specs` check failed on PR #1: CI Fix run #{run} of 10"
        # The fix run reads what the runs before it failed on.
        assert %{ci_failure: %{earlier_failures: earlier}} = watch(issue_id).fix
        assert length(earlier) == run - 1
        assert attempts(issue_id).failure.head_sha == head

        fix_run_returns!(issue_id, "1", "QA", Enum.at(heads, run), red())
      end

      tick!(pid)
      assert %{same_failure_streak: 3, red_attempts: 3} = watch(issue_id).facts
      assert %{rule: "R20", kind: :file_fix_ticket, reason: "CI keeps failing: waiting on TP-901, a fix ticket for the `specs` check"} = decision(issue_id)

      assert [{"TP-901", %{component: "ci:specs", description: description}}] = World.calls(:fix_ticket)
      assert description =~ "after 3 of 10 CI Fix runs, the last 3 in a row with the same failure"

      for head <- Enum.take(heads, 3) do
        assert description =~ "specs at #{String.slice(head, 0, 7)}: ERROR: specs failed at stub_test.exs:21"
      end

      assert World.calls(:blocked_by) == []
      assert fix_waits(issue_id) == ["TP-901"]
      refute deciding(issue_id)
      assert state(issue_id) == "QA"

      # The lane keeps the same signature the streak compared.
      lane = TicketState.self_heal(RunStore.get_ticket_state(issue_id))
      assert lane.signature == Attempts.signature(attempts(issue_id).failure)

      tick!(pid)
      assert %{rule: "R4", reason: "CI keeps failing: waiting on TP-901, a fix ticket for the `specs` check"} = decision(issue_id)
    end

    test "a different failure in between resets the streak" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()

      for {error, run} <- Enum.with_index(["ERROR: one", "ERROR: two", "ERROR: one"], 1) do
        World.update(:log, fn _log -> "setup\n#{error}\nstack" end)
        tick!(pid, 2)
        assert %{rule: "R21"} = decision(issue_id)
        fix_run_returns!(issue_id, "1", "QA", "head-1-#{run + 1}", red())
      end

      tick!(pid)
      assert %{same_failure_streak: 1, red_attempts: 3} = watch(issue_id).facts
      assert %{rule: "R22"} = decision(issue_id)
    end
  end

  describe "Merging (TP-896, TP-921/TP-891, D4)" do
    test "a red, armed Merging PR has auto-merge turned off and goes to CI Fix; back on a new head, auto-merge is on again" do
      issue_id = ticket!("1", "Merging", red() ++ [auto_merge: :armed])
      pid = start!()

      tick!(pid)
      # A rerun of the same commit keeps auto-merge on.
      assert %{rule: "R22"} = decision(issue_id)
      assert World.calls(:disarm) == []

      tick!(pid)
      assert %{rule: "R21"} = decision(issue_id)
      assert World.calls(:disarm) == ["https://github.com/acme/app/pull/1"]
      assert state(issue_id) == "CI Fix"
      assert CiFix.origin(issue_id) == "Merging"
      assert %{ci_failure: %{approved: true}} = watch(issue_id).fix
      assert Enum.any?(comments(issue_id), &(&1 =~ "because CI failed and a fix run may push new code"))

      fix_run_returns!(issue_id, "1", "Merging", "head-1-2", ci: :pending, mergeable: :blocked, failed_checks: [])
      tick!(pid)
      assert %{rule: "R30", kind: :arm} = decision(issue_id)
      assert World.calls(:arm) == [{"https://github.com/acme/app/pull/1", "head-1-2"}]

      # Auto-merge lands it once the checks pass, and the ticket is Done.
      pr!("1", pr: :merged)
      tick!(pid)
      assert %{rule: "R2", kind: :close_ticket} = decision(issue_id)
      assert List.last(moves(issue_id)) == "Done"
      assert %{state: "merged"} = TicketPullRequest.get(@repo_key, issue_id)
    end

    test "a conflicting Merging PR waits for its run to end, then goes to CI Fix, with no arm/disarm flapping over 10 ticks" do
      issue_id = ticket!("1", "Merging", dirty() ++ [auto_merge: :armed])
      run!(issue_id, "running")
      pid = start!()

      tick!(pid, 3)
      assert %{rule: "R9", kind: :wait} = decision(issue_id)
      assert moves(issue_id) == []

      run!(issue_id, "success")
      tick!(pid, 10)

      assert moves(issue_id) == ["CI Fix"]
      assert World.calls(:disarm) == ["https://github.com/acme/app/pull/1"]
      assert World.calls(:arm) == []
      assert %{conflict: 0, pending: %{cause: :conflict}} = attempts(issue_id)
      assert %{pr_conflict: %{approved: true, retry_count: 1}} = watch(issue_id).fix
    end

    test "a Merging PR that conflicts while a PR sharing its files is ahead waits, auto-merge off, and gets one CI Fix once that one merged" do
      leader = ticket!("1", "Merging", ci: :pending, mergeable: :blocked)
      follower = ticket!("2", "Merging", dirty() ++ [auto_merge: :armed])

      World.update(:open_pulls, fn _ ->
        [%{number: 1, head_sha: "head-1-1", files: ["lib/a.ex"]}, %{number: 2, head_sha: "head-2-1", files: ["lib/a.ex", "lib/b.ex"]}]
      end)

      pid = start!()
      # The leader entered Merging first.
      tick!(pid)

      assert %{rule: "R14a", kind: :wait_for_competitors, reason: "Lands after TP-1: they change the same files (lib/a.ex)", owner: :symphony} =
               decision(follower)

      # The wait is a Blocked hold naming the leader, which reads as the wait on later ticks.
      tick!(pid, 2)
      reason = "Waiting on TP-1 to land: they change the same files (lib/a.ex)"
      assert %{rule: "R4", kind: :wait, reason: ^reason, owner: :symphony} = decision(follower)
      assert decision(follower).waits_on == %{type: "pull_request", keys: ["TP-1"]}
      assert moves(follower) == []
      assert World.calls(:disarm) == ["https://github.com/acme/app/pull/2"]
      assert World.calls(:link) == []
      assert [%{issue_identifier: "TP-2", waits_for: %{issue_identifier: "TP-1"}, reason: ^reason}] = PrWatch.landing_waits()

      # The leader merged and left the open PRs: the follower's conflict gets one fix run.
      pr!("1", pr: :merged)
      World.update(:open_pulls, fn _ -> [%{number: 2, head_sha: "head-2-1", files: ["lib/a.ex", "lib/b.ex"]}] end)
      tick!(pid, 3)

      assert moves(leader) == ["Done"]
      assert moves(follower) == ["CI Fix"]
      assert %{rule: "R14"} = decision(follower)
      assert World.calls(:unlink) == []
    end

    test "a Merging PR that conflicts gets its fix run at once, whatever PR less far along shares its files" do
      in_qa = ticket!("1", "QA", ci: :pending, mergeable: :blocked)
      conflicting = ticket!("2", "Merging", dirty())
      World.update(:open_pulls, fn _ -> [open_pull(1, ["SPEC.md"]), open_pull(2, ["SPEC.md"])] end)
      tick!(start!())

      assert %{rule: "R14", kind: :ci_fix, outcome: :applied} = decision(conflicting)
      assert moves(conflicting) == ["CI Fix"]
      refute paused?(conflicting)
      refute paused?(in_qa)
    end

    test "a Merging PR that conflicts while another Merging PR sharing SPEC.md does not waits on it as a pause, with no Linear link (TP-989)" do
      leader = ticket!("1", "Merging", ci: :pending, mergeable: :blocked)
      follower = ticket!("2", "Merging", dirty() ++ [auto_merge: :armed])
      World.update(:open_pulls, fn _ -> [open_pull(1, ["SPEC.md"]), open_pull(2, ["SPEC.md", "lib/b.ex"])] end)

      pid = start!()
      tick!(pid)

      # The conflicting PR can't land before a fix run, so the conflict-free one, as far along, goes first.
      assert %{rule: "R14a", kind: :wait_for_competitors, outcome: :applied} = decision(follower)
      assert decision(leader).rule != "R14a"
      assert_waits!(follower, "Waiting on TP-1 to land: they change the same files (SPEC.md)", ["TP-1"])
      assert World.calls(:link) == []
      assert RunStore.dependencies(follower) == []
      assert World.calls(:disarm) == ["https://github.com/acme/app/pull/2"]
      assert [%{issue_identifier: "TP-1", linked: false, step_behind: false, files: ["SPEC.md"]}] = watch(follower).links

      tick!(pid, 2)
      assert moves(follower) == []
      assert state(follower) == "Merging"
      assert World.calls(:link) == []

      # The leader lands: on the next tick the hold clears and one CI Fix runs for the conflict.
      pr!("1", pr: :merged)
      World.update(:open_pulls, fn _ -> [open_pull(2, ["SPEC.md", "lib/b.ex"])] end)
      tick!(pid)

      refute paused?(follower)
      assert World.calls(:unlink) == []
      assert RunStore.dependencies(follower) == []
      assert moves(follower) == ["CI Fix"]
      assert %{rule: "R14"} = decision(follower)
      assert CiFix.origin(follower) == "Merging"
      assert watch(follower).links == []

      tick!(pid, 2)
      assert moves(follower) == ["CI Fix"]
    end

    test "a PR keeps its landing place while its ticket sits in CI Fix: the state the stay returns to counts" do
      fixing = ticket!("1", "CI Fix", red())
      :ok = CiFix.record_origin(@repo_key, fixing, "Merging")
      reviewed = ticket!("2", "QA", dirty())

      World.update(:open_pulls, fn _ ->
        [%{number: 1, head_sha: "head-1-1", files: ["lib/a.ex"]}, %{number: 2, head_sha: "head-2-1", files: ["lib/a.ex"]}]
      end)

      pid = start!()
      tick!(pid)

      assert decision(fixing).rule != "R14a"
      assert %{rule: "R14a", reason: "Lands after TP-1: they change the same files (lib/a.ex)"} = decision(reviewed)
      assert moves(reviewed) == []
    end

    test "a third conflict fix run that leaves the PR conflicting, with nobody competing, sends it to Rework (D16), with no question" do
      issue_id = ticket!("1", "Merging", dirty() ++ [auto_merge: :armed])
      pid = start!()

      for run <- 1..3 do
        tick!(pid)
        assert %{rule: "R14", reason: reason} = decision(issue_id)
        assert reason == "PR #1 conflicts with main: conflict fix run #{run} of 3"
        fix_run_returns!(issue_id, "1", "Merging", "head-1-#{run + 1}", dirty())
      end

      tick!(pid)
      reason = "The conflict with main came back after 3 fix runs and no open PR competes"
      assert %{rule: "R15a", kind: :to_rework, reason: ^reason} = decision(issue_id)
      assert List.last(moves(issue_id)) == "Rework"
      assert Enum.any?(comments(issue_id), &(&1 =~ reason))
      assert pr("1").auto_merge == :off
      refute deciding(issue_id)
    end

    test "a person's push in Merging turns auto-merge off and sends the ticket back to Code Review (D4)" do
      issue_id = ticket!("1", "Merging", ci: :pending, mergeable: :clean, auto_merge: :armed)
      pid = start!()
      tick!(pid)
      assert %{rule: "R32"} = decision(issue_id)

      pr!("1", head_sha: "head-1-person")
      tick!(pid)

      assert %{rule: "R11", kind: :to_code_review} = decision(issue_id)
      assert World.calls(:disarm) == ["https://github.com/acme/app/pull/1"]
      assert moves(issue_id) == ["Code Review"]
    end

    test "BEHIND gets one update-branch per head, whose old head's runs are cancelled; BEHIND behind another PR waits" do
      issue_id = ticket!("1", "Merging", mergeable: :behind, ci: :green)
      pid = start!()

      tick!(pid, 3)
      assert %{rule: "R28", kind: :wait, owner: :symphony} = decision(issue_id)
      assert upkept(issue_id) == [{"U1", :update_branch, "head-1-1"}]
      assert World.calls(:update_branch) == [{"https://github.com/acme/app/pull/1", "head-1-1"}]

      # GitHub merged the base in: a new head, behind again once the base moved on.
      pr!("1", head_sha: "head-1-2")
      tick!(pid, 2)
      assert World.calls(:cancel_stale_runs) == [{"https://github.com/acme/app/pull/1", "head-1-1"}]
      assert World.calls(:update_branch) == [{"https://github.com/acme/app/pull/1", "head-1-1"}, {"https://github.com/acme/app/pull/1", "head-1-2"}]
      # An update-branch's head is Symphony's, not a person's.
      assert moves(issue_id) == []

      follower = ticket!("2", "Merging", mergeable: :behind)
      World.update(:open_pulls, fn _ -> [%{number: 1, head_sha: "head-1-2", files: ["x"]}, %{number: 2, head_sha: "head-2-1", files: ["x"]}] end)
      tick!(pid, 2)
      assert %{rule: "R28", kind: :wait, reason: "PR #2 is behind main and lands after TP-1: they change the same files (x)"} = decision(follower)
      refute Enum.any?(World.calls(:update_branch), &match?({"https://github.com/acme/app/pull/2", _head}, &1))
    end

    test "CLEAN and green merges now, once, and closes the ticket out in the same step" do
      issue_id = ticket!("1", "Merging")
      pid = start!()
      tick!(pid)
      assert %{rule: "R29", kind: :merge_now} = decision(issue_id)

      # Done, the ticket leaves the watch: no second merge, no second move.
      tick!(pid, 2)
      assert World.calls(:merge) == [{"https://github.com/acme/app/pull/1", "head-1-1"}]
      assert moves(issue_id) == ["Done"]
    end

    test "BLOCKED on a green head past the merge wait hands the PR to the landing agent" do
      issue_id = ticket!("1", "Merging", mergeable: :blocked, auto_merge: :armed)
      pid = start!()
      tick!(pid)
      assert %{rule: "R33"} = decision(issue_id)
      refute PrWatch.dispatch_reason(Map.fetch!(World.get(:issues), issue_id), Config.settings!()) == nil

      advance!(Config.settings!().ci.merging_wait_timeout_ms)
      tick!(pid, 2)

      assert %{rule: "R31", kind: :land_agent} = decision(issue_id)
      assert [_one] = Enum.filter(comments(issue_id), &(&1 =~ "so a landing agent will merge it instead"))
      assert PrWatch.dispatch_reason(Map.fetch!(World.get(:issues), issue_id), Config.settings!()) == nil
    end
  end

  describe "competing PRs wait as pauses, with no Linear link (TP-989, D14)" do
    # TP-2 conflicts while TP-1, as far along and sharing SPEC.md, does not: it waits on TP-1.
    defp waiting!(attrs \\ []) do
      leader = ticket!("1", "Merging", ci: :pending, mergeable: :blocked)
      follower = ticket!("2", "Merging", dirty())
      if Keyword.get(attrs, :depends_on_leader, false), do: depends!(follower, leader)
      open_pulls!([open_pull(1, ["SPEC.md"]), open_pull(2, ["SPEC.md"])])
      pid = start!()
      tick!(pid)
      assert_waits!(follower, "Waiting on TP-1 to land: they change the same files (SPEC.md)", ["TP-1"])
      {pid, leader, follower}
    end

    defp left_race!(pid, follower) do
      tick!(pid)
      assert World.calls(:unlink) == []
      assert RunStore.dependencies(follower) == []
      refute paused?(follower)
      assert moves(follower) == ["CI Fix"]
      assert watch(follower).links == []
    end

    test "the leader's PR closed without merging: the competitor is dropped and the hold clears" do
      {pid, _leader, follower} = waiting!()
      pr!("1", pr: :closed)
      open_pulls!([open_pull(2, ["SPEC.md"])])
      left_race!(pid, follower)
    end

    test "the leader gains a hold: it leaves the race" do
      {pid, leader, follower} = waiting!()
      ask!(leader)
      left_race!(pid, follower)
    end

    test "the leader idle two hours leaves the race" do
      {pid, _leader, follower} = waiting!()
      advance!(2 * 60 * 60 * 1000)
      left_race!(pid, follower)
    end

    test "the leader no longer sharing a file leaves the race" do
      {pid, _leader, follower} = waiting!()
      open_pulls!([open_pull(1, ["lib/other.ex"]), open_pull(2, ["SPEC.md"])])
      left_race!(pid, follower)
    end

    test "a dependency a person stored is never removed" do
      {pid, _leader, follower} = waiting!(depends_on_leader: true)
      assert World.calls(:link) == []
      assert [%{linked: false}] = watch(follower).links

      pr!("1", pr: :closed)
      open_pulls!([open_pull(2, ["SPEC.md"])])
      tick!(pid)

      assert World.calls(:unlink) == []
      assert [{%{issue_id: "issue-1"}, _record}] = RunStore.dependencies(follower)
      refute paused?(follower)
    end

    test "a restart keeps the hold and the record of the competitors" do
      {_pid, _leader, follower} = waiting!()
      stop_supervised!({Repo, @repo_key})

      assert [%{issue_identifier: "TP-1", linked: false}] = RunStore.get_ticket_state(follower) |> TicketState.pr_watch() |> Map.fetch!(:links)
      assert paused?(follower)

      pid = start!()
      tick!(pid)
      assert %{rule: "R4", reason: "Waiting on TP-1 to land" <> _} = decision(follower)

      pr!("1", pr: :closed)
      open_pulls!([open_pull(2, ["SPEC.md"])])
      left_race!(pid, follower)
    end

    test "open PRs that can't be read keep the wait as it is" do
      {pid, _leader, follower} = waiting!()
      open_pulls!(:error)
      capture_log(fn -> tick!(pid) end)

      assert paused?(follower)
      assert [%{linked: false}] = watch(follower).links
      assert World.calls(:unlink) == []
    end

    test "a ticket that leaves the watched states ends its wait" do
      {pid, _leader, follower} = waiting!()
      move!(follower, "Todo")
      tick!(pid)

      refute paused?(follower)
      assert World.calls(:unlink) == []
    end

    test "a person's Unblock releases the competitors and the ticket no longer waits on those PRs" do
      {pid, _leader, follower} = waiting!()
      assert :ok = Repo.release(pid, follower)
      assert World.calls(:unlink) == []
      assert [%{released: true, linked: false}] = watch(follower).links

      tick!(pid)
      assert moves(follower) == ["CI Fix"]
      assert World.calls(:link) == []
      assert [%{released: true}] = watch(follower).links

      # The released PR merged: nothing is left to remember.
      pr!("1", pr: :merged)
      open_pulls!([open_pull(2, ["SPEC.md"])])
      tick!(pid)
      assert watch(follower).links == []
    end

    test "a conflict back after three fix runs steps behind every competing PR, so the one behind no longer waits for it" do
      {pid, stepping} = exhausted!("2")
      # TP-1's QA PR is in CI Fix with a run; TP-3's PR is In Progress: both conflict too, so both rank behind TP-2.
      ahead = ticket!("1", "CI Fix", dirty())
      :ok = CiFix.record_origin(@repo_key, ahead, "QA")
      run!(ahead, "running")
      behind = ticket!("3", "In Progress", dirty())
      open_pulls!([open_pull(1, ["SPEC.md"]), open_pull(2, ["SPEC.md", "lib/b.ex"]), open_pull(3, ["SPEC.md"])])

      # While TP-2's run works, TP-3 waits for it.
      run!(stepping, "running")
      tick!(pid)
      assert [%{issue_identifier: "TP-2"}] = watch(behind).facts.ahead

      run!(stepping, "completed")
      tick!(pid)

      assert %{rule: "R15", kind: :wait_for_competitors, outcome: :applied} = decision(stepping)
      assert_waits!(stepping, "Waiting on TP-1 and TP-3 to land: they change the same files (SPEC.md)", ["TP-1", "TP-3"])
      assert World.calls(:link) == []
      assert Enum.all?(watch(stepping).links, & &1.step_behind)
      assert moves(stepping) == ["CI Fix"]
      refute Enum.any?(watch(behind).facts.ahead, &(&1.issue_identifier == "TP-2"))

      tick!(pid)
      refute Enum.any?(watch(behind).facts.ahead, &(&1.issue_identifier == "TP-2"))
      refute match?(%{waits_for: %{issue_identifier: "TP-2"}}, watch(behind).landing)
      assert %{waits_for: %{issue_identifier: "TP-1"}} = watch(stepping).landing

      # Both land: the hold clears and the conflict count restarts.
      pr!("1", pr: :merged)
      pr!("3", pr: :merged)
      open_pulls!([open_pull(2, ["SPEC.md", "lib/b.ex"])])
      tick!(pid)

      refute paused?(stepping)
      assert World.calls(:unlink) == []
      assert %{rule: "R14", reason: "PR #2 conflicts with main: conflict fix run 1 of 3"} = decision(stepping)
      assert moves(stepping) == ["CI Fix", "CI Fix"]
    end

    test "a wait that would close a cycle is not made: TP-1 depends on TP-2 (stored), so TP-2 doesn't wait on TP-1" do
      {pid, stepping} = exhausted!("2")
      blocked = ticket!("1", "In Progress", dirty())
      depends!(blocked, stepping)
      open_pulls!([open_pull(1, ["SPEC.md"]), open_pull(2, ["SPEC.md"])])
      tick!(pid)

      assert %{rule: "R15a"} = decision(stepping)
      assert watch(stepping).facts.competing == []
      assert World.calls(:link) == []
      assert List.last(moves(stepping)) == "Rework"
    end

    test "a competing PR without a ticket is named in the hold, with no Linear call, and the hold clears when it merges" do
      open_pulls!([open_pull(2, ["SPEC.md"]), open_pull(50, ["SPEC.md", "docs/a.md"], title: "Person change", head_sha: "p-1")])
      {pid, stepping} = exhausted!("2")
      tick!(pid)

      assert %{rule: "R15"} = decision(stepping)
      assert_waits!(stepping, "Waiting on PR #50 (Person change) to land: they change the same files (SPEC.md)", ["https://github.com/acme/app/pull/50"])
      assert World.calls(:link) == []
      assert [%{pr_number: 50, linked: false}] = watch(stepping).links

      # Its head moved: it is still racing two hours later.
      advance!(60 * 60 * 1000)
      open_pulls!([open_pull(2, ["SPEC.md"]), open_pull(50, ["SPEC.md"], title: "Person change", head_sha: "p-2")])
      tick!(pid)
      advance!(60 * 60 * 1000)
      tick!(pid)
      assert paused?(stepping)

      open_pulls!([open_pull(2, ["SPEC.md"])])
      tick!(pid)
      refute paused?(stepping)
      assert World.calls(:unlink) == []
      assert %{rule: "R14", reason: "PR #2 conflicts with main: conflict fix run 1 of 3"} = decision(stepping)
    end

    test "a competing PR without a ticket idle two hours leaves the race" do
      open_pulls!([open_pull(2, ["SPEC.md"]), open_pull(50, ["SPEC.md"], head_sha: "p-1")])
      {pid, stepping} = exhausted!("2")
      tick!(pid)
      assert paused?(stepping)

      advance!(2 * 60 * 60 * 1000)
      tick!(pid)
      refute paused?(stepping)
    end

    test "a ticket labelled expedite with a conflict and a competitor ahead waits like any other" do
      ticket!("1", "Merging", ci: :pending, mergeable: :blocked)
      labelled = ticket!("2", "Merging", dirty())
      World.update(:issues, &Map.update!(&1, labelled, fn issue -> %{issue | labels: ["expedite"]} end))
      open_pulls!([open_pull(1, ["SPEC.md"]), open_pull(2, ["SPEC.md"])])
      tick!(start!())

      assert_waits!(labelled, "Waiting on TP-1 to land: they change the same files (SPEC.md)", ["TP-1"])
    end
  end

  describe "branch upkeep for every open PR, whatever the flow decides (TP-1160)" do
    @pr_1 "https://github.com/acme/app/pull/1"
    @pr_2 "https://github.com/acme/app/pull/2"

    # A Merging PR whose only red check is `protected-paths-check`, which a person clears (R18).
    defp protected_merging!(attrs \\ []) do
      issue_id = ticket!("1", "Merging", human_only(:green) ++ attrs)
      workspace!(issue_id)
      issue_id
    end

    test "a Merging PR behind main on a Needs Decision hold is updated on the next read, once per head; the hold's wait stands" do
      issue_id = ticket!("1", "Merging", mergeable: :behind)
      ask!(issue_id)
      pid = start!()

      log = capture_log(fn -> tick!(pid) end)
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
      assert %{rule: "R4", owner: :person} = decision(issue_id)
      assert upkept(issue_id) == [{"U1", :update_branch, "head-1-1"}]
      assert log =~ "pr_watch.upkeep issue_id=#{issue_id} issue_identifier=TP-1 repo_key=#{@repo_key} phase=merging rule=U1"
      assert log =~ ~s(rule=U1 action=update_branch head_sha=head-1-1 outcome=applied reason="PR #1 is behind main")

      # The update is recorded for the head: the next reads neither repeat it nor log it again.
      refute capture_log(fn -> tick!(pid, 2) end) =~ "pr_watch.upkeep"
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
    end

    test "a Merging PR behind main whose only red check a person clears is updated; R18 still asks" do
      issue_id = protected_merging!(mergeable: :behind)
      pid = start!(git: protected_git(["WORKFLOW.md"]))

      tick!(pid)
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
      assert %{rule: "R18", kind: :decision} = decision(issue_id)
      assert deciding(issue_id)
    end

    test "a PR behind main while its checks run is updated, and QA waits for the updated head" do
      issue_id = ticket!("1", "QA", mergeable: :behind, ci: :pending)
      pid = start!()

      tick!(pid)
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
      assert %{rule: "R28", kind: :wait, owner: :symphony} = decision(issue_id)
    end

    test "a paused Merging PR behind main, with no PR ahead sharing its files, is updated; the pause's wait stands" do
      issue_id = ticket!("1", "Merging", mergeable: :behind)
      {:ok, _pause} = Pauses.set({:ticket, @repo_key, issue_id}, Pauses.ticket_reason(:dependency, "TP-9"))
      pid = start!()

      tick!(pid)
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
      assert %{rule: "R4", owner: :symphony} = decision(issue_id)
    end

    test "an update-branch GitHub refuses on every read stays on the record, and the ticket is a silent wait after two ticks" do
      World.update(:update_result, fn _ok -> {:error, :forbidden} end)
      issue_id = ticket!("1", "Code Review", mergeable: :behind)
      pid = start!()

      log = capture_log(fn -> tick!(pid) end)
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
      assert %{rule: "R28", kind: :wait, owner: :symphony} = decision(issue_id)
      assert upkept(issue_id) == []

      assert %{rule: "U1", kind: :update_branch, head_sha: "head-1-1", error: "Symphony could not keep the branch up to date. Symphony's GitHub token lacks the permission.", at: %DateTime{}} =
               watch(issue_id).upkeep_failure

      assert log =~ "rule=U1 action=update_branch head_sha=head-1-1 outcome=error"

      assert %{
               ticks: 1,
               reason: "U1 `update_branch` failed on the head, and only the next read retries it. Symphony could not keep the branch up to date. Symphony's GitHub token lacks the permission."
             } =
               watch(issue_id).silent

      # Retried on every read; one poll interval later the ticket is listed, its line naming the failure.
      advance!(30_000)
      log = capture_log(fn -> tick!(pid) end)
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}, {@pr_1, "head-1-1"}]
      assert log =~ "pr_watch.silent_wait issue_id=#{issue_id} issue_identifier=TP-1"
      assert log =~ "rule=R28 bound=none reason=\"U1 `update_branch` failed on the head, and only the next read retries it"
      assert [%{issue_identifier: "TP-1", rule: "R28", reason: "U1 `update_branch` failed" <> _}] = PrWatch.silent_waits()

      # GitHub takes the update: the failure leaves the record, and the ticket the list.
      World.update(:update_result, fn _error -> :ok end)
      tick!(pid)
      assert watch(issue_id).upkeep_failure == nil
      assert upkept(issue_id) == [{"U1", :update_branch, "head-1-1"}]
      assert watch(issue_id).silent == nil
      assert PrWatch.silent_waits() == []
    end

    for {answer, result} <- [{"takes", :ok}, {"answers with a conflict", {:error, :conflict}}] do
      @update_result result

      test "an update-branch GitHub #{answer} that never moves the head is a silent wait two poll intervals later" do
        World.update(:update_result, fn _ok -> @update_result end)
        issue_id = ticket!("1", "QA", mergeable: :behind)
        pid = start!()

        # The read that updates the branch is the watcher acting: no silence.
        tick!(pid)
        assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
        assert upkept(issue_id) == [{"U1", :update_branch, "head-1-1"}]
        assert %{rule: "R28", kind: :wait, owner: :symphony} = decision(issue_id)
        assert watch(issue_id).upkeep_failure == nil
        assert watch(issue_id).silent == nil

        # The head never moves, and U1 never repeats on it: quiet one poll interval later, listed the next.
        advance!(30_000)
        tick!(pid)
        assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
        assert %{rule: "R28", kind: :wait} = decision(issue_id)
        assert %{ticks: 1, reason: "U1 updated the branch on the head on an earlier read, but the head has not moved"} = watch(issue_id).silent
        assert PrWatch.silent_waits() == []

        advance!(30_000)
        log = capture_log(fn -> tick!(pid) end)
        assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
        assert log =~ "pr_watch.silent_wait issue_id=#{issue_id} issue_identifier=TP-1"
        assert log =~ "rule=R28 bound=none reason=\"U1 updated the branch on the head on an earlier read, but the head has not moved\""
        assert [%{issue_identifier: "TP-1", rule: "R28", reason: "U1 updated the branch on the head" <> _}] = PrWatch.silent_waits()

        # The update lands at last: a new head, and the ticket leaves the list.
        pr!("1", head_sha: "head-1-2", mergeable: :clean, ci: :pending)
        run!(issue_id, "running")
        tick!(pid)
        assert watch(issue_id).silent == nil
        assert PrWatch.silent_waits() == []
      end
    end

    test "a QA PR behind main is updated only once its run ends, on the read that sees it end" do
      issue_id = ticket!("1", "QA", mergeable: :behind)
      run!(issue_id, "running")
      pid = start!()

      tick!(pid, 2)
      assert World.calls(:update_branch) == []
      assert %{rule: "R9"} = decision(issue_id)

      run!(issue_id, "success")
      tick!(pid)
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
      # The QA agent waits for the updated head instead of judging the one it replaces.
      assert %{rule: "R28", kind: :wait} = decision(issue_id)
    end

    test "walkthrough: main moves before the first CI run finishes; one update, CI once on the new head, review and QA on it, merged after QA" do
      issue_id = ticket!("1", "QA", ci: :pending)
      pid = start!()
      tick!(pid)
      assert %{rule: "R27", kind: :dispatch} = decision(issue_id)

      # Another PR lands on main seconds after this one opened: updated at once, the first CI run still going.
      pr!("1", mergeable: :behind)
      tick!(pid)
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]

      # GitHub merged main in: one CI run on the new head, and the old head's runs cancelled.
      pr!("1", head_sha: "head-1-2", mergeable: :clean, ci: :pending)
      tick!(pid)
      assert %{rule: "R27", kind: :dispatch, head_sha: "head-1-2"} = decision(issue_id)
      assert World.calls(:cancel_stale_runs) == [{@pr_1, "head-1-1"}]

      pr!("1", ci: :green)
      tick!(pid)
      assert %{rule: "R27", kind: :dispatch, head_sha: "head-1-2"} = decision(issue_id)

      # The reviewer approves, QA passes: both on the updated head, and it merges right after QA.
      move!(issue_id, "QA")
      tick!(pid)
      assert %{rule: "R27", kind: :dispatch, head_sha: "head-1-2"} = decision(issue_id)

      move!(issue_id, "Merging")
      tick!(pid)
      assert World.calls(:merge) == [{@pr_1, "head-1-2"}]
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
    end

    test "user walkthrough 1: a Merging PR waiting on the operator's answer follows main, and lands on the answer with no second CI cycle" do
      issue_id = protected_merging!()
      pid = start!(git: protected_git(["WORKFLOW.md"]))
      tick!(pid)
      assert %{} = request = deciding(issue_id)

      # Another PR lands on main while the operator hasn't answered: updated within one read.
      pr!("1", mergeable: :behind)
      tick!(pid)
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
      assert %{rule: "R4", owner: :person} = decision(issue_id)

      # CI runs on the new head while the question waits.
      pr!("1", head_sha: "head-1-2", mergeable: :clean, past_human_only: :pending)
      tick!(pid)
      pr!("1", past_human_only: :green)
      tick!(pid)
      assert World.calls(:merge) == []

      # The operator allows the change: it lands on the updated head.
      picked = SymphonyElixir.Decisions.entry("request-1", ~D[2026-10-29], request.title, request.question, "Allow the change", ["WORKFLOW.md"])
      {:ok, _decisions} = RunStore.record_ticket_decisions(@repo_key, issue_id, [picked])
      withdraw!(issue_id)
      tick!(pid)

      assert World.calls(:merge) == [{@pr_1, "head-1-2"}]
      assert World.calls(:update_branch) == [{@pr_1, "head-1-1"}]
      assert moves(issue_id) == ["Done"]
    end

    test "user walkthrough 2: of two Merging PRs on the same file, the second is updated right after the first lands, CI runs once, and it lands" do
      first = ticket!("1", "Merging", ci: :pending, mergeable: :blocked, auto_merge: :armed)
      second = ticket!("2", "Merging", mergeable: :behind)
      open_pulls!([open_pull(1, ["SPEC.md"]), open_pull(2, ["SPEC.md"])])
      pid = start!()

      tick!(pid)
      assert %{rule: "R28", kind: :wait, owner: :symphony} = decision(second)
      assert World.calls(:update_branch) == []

      # The first lands.
      pr!("1", pr: :merged)
      open_pulls!([open_pull(2, ["SPEC.md"])])
      tick!(pid)
      assert %{rule: "R2"} = decision(first)
      assert World.calls(:update_branch) == [{@pr_2, "head-2-1"}]

      # One CI run on the updated head, then it lands.
      pr!("2", head_sha: "head-2-2", mergeable: :clean, ci: :pending)
      open_pulls!([open_pull(2, ["SPEC.md"], head_sha: "head-2-2")])
      tick!(pid)
      pr!("2", ci: :green)
      tick!(pid)

      assert World.calls(:merge) == [{@pr_2, "head-2-2"}]
      assert World.calls(:update_branch) == [{@pr_2, "head-2-1"}]
    end
  end

  describe "holds and phases (G7, G8)" do
    test "a ticket on a Needs Decision hold with a red head is not moved" do
      issue_id = ticket!("1", "QA", red())
      ask!(issue_id)
      pid = start!()
      tick!(pid, 3)

      assert %{rule: "R4", owner: :person} = decision(issue_id)
      assert moves(issue_id) == []
      assert World.calls(:rerun) == []
    end

    test "a Rework ticket with a red head and no run goes to CI Fix" do
      issue_id = ticket!("1", "Rework", red())
      pid = start!()
      tick!(pid, 2)

      assert moves(issue_id) == ["CI Fix"]
      assert CiFix.origin(issue_id) == "Rework"
    end

    test "a ticket that left Merging with auto-merge on has it turned off (R3), once" do
      issue_id = ticket!("1", "QA", auto_merge: :armed)
      pid = start!()
      tick!(pid, 3)

      assert World.calls(:disarm) == ["https://github.com/acme/app/pull/1"]
      assert Enum.any?(comments(issue_id), &(&1 =~ "because this ticket left Merging for QA"))
    end

    test "a repeated tick never repeats a move, a rerun, an update-branch or a fix-ticket filing" do
      red_id = ticket!("1", "QA", red())
      behind_id = ticket!("2", "Merging", mergeable: :behind)
      pid = start!()
      tick!(pid)
      seed_attempts!(red_id, %{red: 0})

      tick!(pid, 5)
      assert length(World.calls(:rerun)) == 1
      assert length(World.calls(:update_branch)) == 1
      assert moves(red_id) == ["CI Fix"]

      assert moves(behind_id) == []

      seed_attempts!(red_id, %{red: 10})
      tick!(pid, 4)
      assert length(World.calls(:fix_ticket)) == 1
    end
  end

  describe "each deleted deciding branch, and the rule that covers it now" do
    test "CiPoller.handle_ci_failure's first rerun of a red head → R22 rerun_failed, once per head" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()
      tick!(pid)
      assert %{rule: "R22"} = decision(issue_id)
      assert World.calls(:rerun) == ["77"]
      assert %{reruns: %{"head-1-1" => ["specs"]}} = attempts(issue_id)
    end

    test "CiPoller's rerun-pending mark → Attempts.rerun_pending?: a rerun whose checks left the rollup reads running (R24)" do
      issue_id = ticket!("1", "Merging", [auto_merge: :armed] ++ red())
      pid = start!()
      tick!(pid)

      pr!("1", ci: :green, failed_checks: [], check_names: [])
      tick!(pid)
      assert %{ci: :pending} = watch(issue_id).facts
      assert %{rule: "R32"} = decision(issue_id)
    end

    test "CiPoller.dispatch_ci_failure → R21 ci_fix: CI Fix with its origin, the failure kept for the run's prompt" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()
      tick!(pid, 2)
      assert %{ci_failure: %{commit_sha: "head-1-1", log_excerpt: "setup\nERROR: specs failed at stub_test.exs:21\nstack"}} = watch(issue_id).fix
      assert PrWatch.pending_ci_failure(issue_id)[:commit_sha] == "head-1-1"
    end

    test "CiPoller.escalate_ci_failure (a question after max retries) → R20 file_fix_ticket, no Needs Decision hold" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()
      tick!(pid)
      seed_attempts!(issue_id, %{red: 10})
      tick!(pid)
      assert %{rule: "R20"} = decision(issue_id)
      refute deciding(issue_id)
    end

    test "CiPoller.back_from_ci_fix_on_red_head? → R21: a ticket back from CI Fix on the same red head goes to CI Fix again" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()
      tick!(pid, 2)
      fix_run_returns!(issue_id, "1", "QA", "head-1-1", red())
      tick!(pid)
      assert moves(issue_id) == ["CI Fix", "CI Fix"]
      # The first fix run ended: one attempt spent, the second fix pending on the same head.
      assert %{red: 1, pending: %{cause: :red, head_sha: "head-1-1"}} = attempts(issue_id)
    end

    test "CiPoller.await_waiver: a protected paths check that only a person clears doesn't make the head red before Merging" do
      for {id, state, rule} <- [{"1", "Code Review", "R27"}, {"2", "QA", "R27"}, {"3", "Rework", "R26"}] do
        issue_id = ticket!(id, state, human_only(:green))
        pid = start!()
        tick!(pid, 3)
        assert %{rule: ^rule, kind: :dispatch} = decision(issue_id)
        assert PrWatch.dispatch_reason(Map.fetch!(World.get(:issues), issue_id), Config.settings!()) == nil
        refute deciding(issue_id)
        assert {issue_id, "CI green"} in World.calls(:label)
        assert %{facts: %{ci: :green, failing_check: "protected-paths-check"}} = watch(issue_id)
        assert moves(issue_id) == []
        stop_supervised!({Repo, @repo_key})
      end

      assert World.calls(:rerun) == []
    end

    test "a protected paths check that only a person clears, with another check still running → R27: QA runs beside it" do
      issue_id = ticket!("1", "QA", human_only(:pending))
      pid = start!()
      tick!(pid)
      assert %{rule: "R27", kind: :dispatch} = decision(issue_id)
      assert {issue_id, "CI running"} in World.calls(:label)

      pr!("1", past_human_only: :green)
      tick!(pid)
      assert %{rule: "R27", kind: :dispatch} = decision(issue_id)
    end

    test "a CI Fix head left red only by a protected paths check → R25: back to its origin" do
      issue_id = ticket!("1", "CI Fix", human_only(:green))
      :ok = CiFix.record_origin(@repo_key, issue_id, "Code Review")
      pid = start!()
      tick!(pid)
      assert moves(issue_id) == ["Code Review"]
      refute deciding(issue_id)
    end

    test "R18's evidence: a head red only on protected paths lists the protected files its PR changes, read once per head, in every phase" do
      for {id, state} <- [{"1", "Code Review"}, {"2", "QA"}, {"3", "Rework"}, {"4", "CI Fix"}, {"5", "Merging"}] do
        issue_id = ticket!(id, state, human_only(:green))
        if state == "CI Fix", do: :ok = CiFix.record_origin(@repo_key, issue_id, "Code Review")
        workspace = workspace!(issue_id)
        pid = start!(git: changes_workflow_md())
        tick!(pid, 2)

        assert watch(issue_id).protected_files == %{head_sha: "head-#{id}-1", paths: ["WORKFLOW.md"]}
        assert %{facts: %{protected_files: ["WORKFLOW.md"]}} = RunStore.get_ticket_state(issue_id) |> WatchPayload.watch()
        # In Merging R18 asks too, and reads once the protected-list entries its Allow option unlocks.
        assert diffs(workspace) == if(state == "Merging", do: 2, else: 1)
        stop_supervised!({Repo, @repo_key})
      end
    end

    test "R18's evidence is read again on a new head, and a read that fails lists none and says why, once" do
      issue_id = ticket!("1", "Code Review", human_only(:green))
      workspace = workspace!(issue_id)
      pid = start!(git: changes_workflow_md())
      tick!(pid)
      pr!("1", head_sha: "head-1-2")
      tick!(pid, 2)
      assert watch(issue_id).protected_files == %{head_sha: "head-1-2", paths: ["WORKFLOW.md"]}
      assert diffs(workspace) == 2

      # A green head lists none.
      pr!("1", head_sha: "head-1-3", ci: :green, red_kind: :failure, failing_check: nil, failed_checks: [])
      tick!(pid)
      assert watch(issue_id).protected_files == nil

      # The ticket's runs had no workspace: the read fails.
      stop_supervised!({Repo, @repo_key})
      issue_id = ticket!("2", "QA", human_only(:green))
      pid = start!(git: changes_workflow_md())
      log = capture_log(fn -> tick!(pid) end)
      assert log =~ "PR watch couldn't read the protected files a PR changes issue_id=#{issue_id} issue_identifier=TP-2 head_sha=head-2-1: the ticket has no workspace"
      assert watch(issue_id).protected_files == %{head_sha: "head-2-1", paths: []}
      refute capture_log(fn -> tick!(pid) end) =~ "couldn't read the protected files"
    end

    test "AutoMerge's protected paths gate → R18 in Merging: auto-merge off and a person asked, once" do
      issue_id =
        ticket!("1", "Merging",
          ci: :red,
          red_kind: :human_only,
          past_human_only: :green,
          auto_merge: :armed,
          failing_check: "protected-paths-check",
          failed_checks: [%{name: "protected-paths-check", run_id: "5"}]
        )

      workspace!(issue_id)
      pid = start!(git: protected_git(["WORKFLOW.md"]))
      tick!(pid, 3)
      assert World.calls(:disarm) == ["https://github.com/acme/app/pull/1"]
      assert %{title: "Protected files changed on TP-1", options: options} = deciding(issue_id)
      assert Enum.map(options, & &1.label) == ["Allow the change", "Drop the change in Rework"]
      assert [%{unlocks: ["WORKFLOW.md"]}, drop] = options
      assert drop.unlocks == []
      assert [_one] = Enum.filter(comments(issue_id), &String.starts_with?(&1, "## Decision needed: Protected files"))
      assert moves(issue_id) == []
      # The check holds the merge back, yet the head's other checks passed: the label stays green.
      assert {issue_id, "CI green"} in World.calls(:label)
      refute {issue_id, "CI red"} in World.calls(:label)
    end

    test "R18 in Merging: picking Allow grants the PR's protected paths, and the head then reads as green to land" do
      issue_id =
        ticket!("1", "Merging",
          ci: :red,
          red_kind: :human_only,
          past_human_only: :green,
          failing_check: "protected-paths-check",
          failed_checks: [%{name: "protected-paths-check", run_id: "5"}]
        )

      workspace!(issue_id)
      pid = start!(git: protected_git(["WORKFLOW.md"]))
      tick!(pid)

      assert %{} = decision = deciding(issue_id)
      unlocks = SymphonyElixir.PathUnlock.picked_paths(decision, ["Allow the change"])
      assert unlocks == ["WORKFLOW.md"]

      # The person picks Allow: the answer is recorded with its paths in the ticket's record, and the hold clears.
      picked = SymphonyElixir.Decisions.entry("request-1", ~D[2026-10-20], decision.title, decision.question, "Allow the change", unlocks)
      {:ok, _decisions} = RunStore.record_ticket_decisions(@repo_key, issue_id, [picked])
      withdraw!(issue_id)

      pr!("1", head_sha: "head-1-2")
      tick!(pid)

      assert %{ci: :green} = watch(issue_id).facts
      refute deciding(issue_id)
      assert [_one] = Enum.filter(comments(issue_id), &String.starts_with?(&1, "## Decision needed: Protected files"))
    end

    test "R18 waits to ask until the protected paths the PR changes can be read" do
      issue_id =
        ticket!("1", "Merging",
          ci: :red,
          red_kind: :human_only,
          past_human_only: :green,
          failing_check: "protected-paths-check",
          failed_checks: [%{name: "protected-paths-check", run_id: "5"}]
        )

      pid = start!()
      capture_log(fn -> tick!(pid, 2) end)

      refute deciding(issue_id)
      assert Enum.filter(comments(issue_id), &String.starts_with?(&1, "## Decision needed: Protected files")) == []
    end

    test "CiPoller/PrReviewPoller parked_for_person → R4: a held ticket waits, whatever its PR" do
      issue_id = ticket!("1", "QA", dirty())
      {:ok, _pause} = Pauses.set({:ticket, @repo_key, issue_id}, %{kind: :environment, waits_on: %{condition: "access"}, text: "waiting", releasable: true})
      pid = start!()
      tick!(pid)
      assert %{rule: "R4", owner: :symphony} = decision(issue_id)
      assert moves(issue_id) == []
    end

    test "CiPoller.mark_ci_green → Attempts reset: a green, conflict-free head clears the counts and its failure" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()
      tick!(pid, 2)
      fix_run_returns!(issue_id, "1", "QA", "head-1-2", ci: :green, failed_checks: [])
      tick!(pid)
      assert %{red: 0} = attempts(issue_id)
      assert watch(issue_id).fix == %{ci_failure: nil, pr_conflict: nil}
    end

    test "CiPoller.hold_auto_merge_for_fix → R21 in Merging: auto-merge off before CI Fix" do
      issue_id = ticket!("1", "Merging", red() ++ [auto_merge: :armed])
      pid = start!()
      tick!(pid, 2)
      assert [{:disarm, _url}, {:move, {^issue_id, "CI Fix"}}] = Enum.filter(World.all_calls(), &(elem(&1, 0) in [:disarm, :move]))
    end

    test "CiPoller.track_landing_wait (land past pending checks after 15 minutes) → R30: auto-merge lands it" do
      issue_id = ticket!("1", "Merging", ci: :pending, mergeable: :unstable)
      pid = start!()
      tick!(pid)
      assert %{rule: "R30", kind: :arm} = decision(issue_id)
    end

    test "CiPoller.rework_in_progress? and PrReviewPoller's active-run check → R9: nothing while a run works on the ticket" do
      issue_id = ticket!("1", "QA", red())
      run!(issue_id, "running")
      pid = start!()
      tick!(pid, 2)
      assert %{rule: "R9"} = decision(issue_id)
      assert World.calls(:rerun) == []
    end

    test "PrReviewPoller.maybe_transition_conflict → R14 ci_fix: a conflict goes to CI Fix with its context" do
      issue_id = ticket!("1", "Code Review", dirty())
      pid = start!()
      tick!(pid)
      assert moves(issue_id) == ["CI Fix"]
      assert %{conflict_key: "head-1-1|base-1", retry_count: 1, approved: false} = PrWatch.pending_pr_conflict(issue_id)
    end

    test "PrReviewPoller.back_from_ci_fix_on_conflict? → R14: back from CI Fix on the same conflict, it goes to CI Fix again" do
      issue_id = ticket!("1", "QA", dirty())
      pid = start!()
      tick!(pid)
      fix_run_returns!(issue_id, "1", "QA", "head-1-1", dirty())
      tick!(pid)
      assert moves(issue_id) == ["CI Fix", "CI Fix"]
    end

    test "PrReviewPoller.escalate_conflict and its silent `conflict_escalated` record (G3) → R15a to_rework" do
      issue_id = ticket!("1", "QA", dirty())
      pid = start!()
      tick!(pid)
      fix_run_returns!(issue_id, "1", "QA", "head-1-2", dirty())
      seed_attempts!(issue_id, %{conflict: 3})
      tick!(pid)
      assert List.last(moves(issue_id)) == "Rework"
      refute deciding(issue_id)
    end

    test "PrReviewPoller.wait_to_land and AutoMerge's landing-order check → R14a and R28: wait for the PR ahead" do
      ticket!("1", "Merging", ci: :pending, mergeable: :blocked)
      follower = ticket!("2", "QA", dirty())
      World.update(:open_pulls, fn _ -> [%{number: 1, head_sha: "head-1-1", files: ["x"]}, %{number: 2, head_sha: "head-2-1", files: ["x"]}] end)
      pid = start!()
      tick!(pid)
      assert %{rule: "R14a"} = decision(follower)
      tick!(pid)
      assert %{rule: "R4", reason: "Waiting on TP-1 to land" <> _} = decision(follower)
      assert moves(follower) == []
    end

    test "PrReviewPoller.turn_off_auto_merge_on_exit → R3 disarm" do
      issue_id = ticket!("1", "Rework", auto_merge: :armed, ci: :pending)
      pid = start!()
      tick!(pid)
      assert %{rule: "R3"} = decision(issue_id)
      assert World.calls(:disarm) == ["https://github.com/acme/app/pull/1"]
    end

    test "PrReviewPoller.finish_merged's move to Done → R2 close_ticket" do
      issue_id = ticket!("1", "Merging", pr: :merged)
      pid = start!()
      tick!(pid, 2)
      assert moves(issue_id) == ["Done"]
    end

    test "AutoMerge.step's merge_if_ready and refused-merge path → R29 merge_now" do
      issue_id = ticket!("1", "Merging", mergeable: :unstable)
      pid = start!()
      tick!(pid)
      assert %{rule: "R29"} = decision(issue_id)
    end

    test "AutoMerge.step's enable once per head → R30 arm, once per head and stay" do
      issue_id = ticket!("1", "Merging", ci: :pending, mergeable: :clean)
      pid = start!()
      tick!(pid, 3)
      assert World.calls(:arm) == [{"https://github.com/acme/app/pull/1", "head-1-1"}]
      assert %{rule: "R32"} = decision(issue_id)
    end

    test "AutoMerge's head-moved retries → an error leaves the record re-decidable on the next tick" do
      issue_id = ticket!("1", "Merging", ci: :pending, mergeable: :clean)
      Process.put(:never, :used)

      defmodule MovingGitHub do
        alias SymphonyElixir.PrWatch.SwitchTest.{GitHub, World}
        defdelegate list_open_pull_requests(url, opts), to: GitHub

        def enable_auto_merge(_url, request, _opts) do
          World.call(:arm_attempt, request.head_sha)
          {:error, :head_moved}
        end
      end

      pid = start!(github: MovingGitHub)
      capture_log(fn -> tick!(pid, 2) end)
      assert World.calls(:arm_attempt) == ["head-1-1", "head-1-1"]
      assert %{rule: "R30", outcome: :error, error: "The action failed. The branch moved on meanwhile."} = decision(issue_id)
      assert watch(issue_id).applied == []
    end

    test "AutoMerge.check_stalled and owns_issue? → R31 land_agent and the orchestrator's gate read from the decision" do
      issue_id = ticket!("1", "Merging", mergeable: :blocked)
      pid = start!()
      tick!(pid)
      issue = Map.fetch!(World.get(:issues), issue_id)
      assert PrWatch.dispatch_reason(issue, Config.settings!()) =~ "the PR watcher (R30)"
    end

    test "AutoMerge's held?/conflict? stopgaps (TP-896, TP-921) → R30 needs a conflict-free head: no re-arm while dirty" do
      issue_id = ticket!("1", "Merging", dirty())
      run!(issue_id, "running")
      pid = start!()
      tick!(pid, 5)
      assert World.calls(:arm) == []
    end

    test "TP-1204: a Code Review run starts while checks run, and a red head that turns up is the verdict's to apply" do
      issue_id = ticket!("1", "Code Review", ci: :pending)
      pid = start!()
      tick!(pid)
      issue = Map.fetch!(World.get(:issues), issue_id)
      assert %{rule: "R27", kind: :dispatch} = decision(issue_id)
      assert PrWatch.dispatch_reason(issue, Config.settings!()) == nil

      pr!("1", red())
      tick!(pid)
      assert %{rule: "R27", kind: :dispatch} = decision(issue_id)
      assert moves(issue_id) == []
      assert PrWatch.dispatch_reason(issue, Config.settings!()) == nil
    end

    test "TP-1204: a changes verdict on a red head: no rerun and no CI Fix, the rework run goes, and its push gets the usual rules" do
      issue_id = ticket!("1", "Rework", red())
      :ok = put_verdict(@repo_key, issue_id, "code_review", "head-1-1", "request_changes")
      pid = start!()

      tick!(pid, 2)
      assert %{facts: %{review: :changes_requested}, decision: %{rule: "R26", kind: :dispatch}} = watch(issue_id)
      assert World.calls(:rerun) == []
      assert moves(issue_id) == []

      pr!("1", head_sha: "head-1-2")
      tick!(pid)
      assert %{facts: %{review: :pending}, decision: %{rule: "R22"}} = watch(issue_id)
    end

    test "TP-1204: the upkeep leaves a head a changes verdict stands on, and a Rework head with none it updates" do
      changes = ticket!("1", "Rework", mergeable: :behind)
      :ok = put_verdict(@repo_key, changes, "code_review", "head-1-1", "request_changes")
      failed_qa = ticket!("2", "Rework", mergeable: :behind)
      :ok = put_verdict(@repo_key, failed_qa, "code_review", "head-2-1", "approve")
      pid = start!()

      tick!(pid)
      assert %{rule: "R26", kind: :dispatch} = decision(changes)
      assert World.calls(:update_branch) == [{"https://github.com/acme/app/pull/2", "head-2-1"}]
    end

    defp code_review_verdicts(issue_id) do
      verdicts = issue_id |> RunStore.get_ticket_state() |> TicketState.verdicts()
      for %{kind: "code_review"} = verdict <- verdicts, do: {verdict.outcome, verdict.head_sha}
    end

    test "TP-1204: an approval waiting in Code Review survives the upkeep's update, and is not reviewed again" do
      issue_id = ticket!("1", "Code Review", ci: :pending, mergeable: :behind)
      :ok = put_verdict(@repo_key, issue_id, "code_review", "head-1-1", "approve")
      pid = start!()

      tick!(pid)
      assert %{facts: %{review: :approved}, decision: %{rule: "R28", kind: :wait}} = watch(issue_id)
      assert upkept(issue_id) == [{"U1", :update_branch, "head-1-1"}]

      pr!("1", head_sha: "head-1-2", mergeable: :clean)
      tick!(pid)
      assert {"approve", "head-1-2"} in code_review_verdicts(issue_id)
      assert %{facts: %{review: :approved}, decision: %{rule: "R27", kind: :dispatch, reason: reason}} = watch(issue_id)
      assert reason == "Code Review's approval carries on, with no second review; checks still running"
    end

    test "TP-1204: an approval held through CI Fix survives the update too" do
      issue_id = ticket!("1", "CI Fix", ci: :pending, mergeable: :behind)
      :ok = CiFix.record_origin(@repo_key, issue_id, "Code Review")
      :ok = put_verdict(@repo_key, issue_id, "code_review", "head-1-1", "approve")
      pid = start!()

      tick!(pid)
      pr!("1", head_sha: "head-1-2", mergeable: :clean)
      tick!(pid)

      assert {"approve", "head-1-2"} in code_review_verdicts(issue_id)
    end

    test "TP-1204: the update carries no approval the head it replaced did not have, and none outside Code Review" do
      older = ticket!("1", "Code Review", ci: :pending, mergeable: :behind)
      :ok = put_verdict(@repo_key, older, "code_review", "head-1-0", "approve")
      in_qa = ticket!("2", "QA", ci: :pending, mergeable: :behind)
      :ok = put_verdict(@repo_key, in_qa, "code_review", "head-2-1", "approve")
      pid = start!()

      tick!(pid)
      pr!("1", head_sha: "head-1-2", mergeable: :clean)
      pr!("2", head_sha: "head-2-2", mergeable: :clean)
      tick!(pid)

      assert %{facts: %{review: :pending}, decision: %{rule: "R27"}} = watch(older)
      assert code_review_verdicts(older) == [{"approve", "head-1-0"}]
      assert code_review_verdicts(in_qa) == [{"approve", "head-2-1"}]
    end

    test "the orchestrator's 'waits for its head to go green' gate → R27: a QA run starts beside CI, and waits for the rerun or the CI Fix of a failure" do
      issue_id = ticket!("1", "QA", ci: :pending)
      pid = start!()
      tick!(pid)
      issue = Map.fetch!(World.get(:issues), issue_id)
      assert %{rule: "R27", kind: :dispatch, reason: reason} = decision(issue_id)
      assert reason == "The QA agent tests PR #1 while CI runs beside it; checks still running, and the merge needs it green"
      assert PrWatch.dispatch_reason(issue, Config.settings!()) == nil

      pr!("1", red())
      tick!(pid)
      assert %{rule: "R22", kind: :rerun_failed} = decision(issue_id)
      assert PrWatch.dispatch_reason(issue, Config.settings!()) =~ "the PR watcher (R22)"

      # The rerun is on: QA starts beside it.
      pr!("1", ci: :pending, failing_check: nil, failed_checks: [])
      tick!(pid)
      assert PrWatch.dispatch_reason(issue, Config.settings!()) == nil
    end

    test "a CI Fix ticket left in the lane on a green, conflict-free head → R25 return_to_origin" do
      issue_id = ticket!("1", "CI Fix")
      :ok = CiFix.record_origin(@repo_key, issue_id, "QA")
      pid = start!()
      tick!(pid)
      assert moves(issue_id) == ["QA"]
      assert CiFix.origin(issue_id) == nil
    end

    test "a CI Fix ticket whose checks run waits in the Inbox on CI, asking nothing, and goes back to review on its own when they go green (TP-1175)" do
      issue_id = ticket!("1", "CI Fix", ci: :pending)
      :ok = CiFix.record_origin(@repo_key, issue_id, "QA")

      inbox = [
        records: &RunStore.list_all_ticket_states/0,
        settings_fun: fn _repo_key -> {:ok, Config.settings!()} end,
        subject_questions: fn -> [] end,
        github_repos: %{},
        pull_request: fn _url -> {:error, :not_read} end
      ]

      pid = start!()

      tick!(pid)
      assert %{decision: %{rule: "R24"}} = watch(issue_id)
      assert moves(issue_id) == []
      assert [%{identifier: "TP-1", kind: :waiting, ask: "Checks are running" <> _rest}] = Inbox.listing(%{}, inbox)
      assert Inbox.items(%{}, inbox) == []
      assert Inbox.rows(inbox) == []

      pr!("1", ci: :green)
      tick!(pid)
      assert moves(issue_id) == ["QA"]
      assert Inbox.listing(%{}, inbox) == []
    end

    test "a ticket in CI Fix that entered it for its red head spends no attempt until its fix run ends" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()
      tick!(pid, 2)
      assert state(issue_id) == "CI Fix"
      tick!(pid, 2)
      assert %{red: 0, pending: %{head_sha: "head-1-1", cause: :red}} = attempts(issue_id)

      # The fix run ends, having pushed a new red head while the ticket stayed in the lane: its end
      # spends the attempt, and the new head is another fix run once its rerun failed too.
      record_fix_run!(issue_id)
      pr!("1", head_sha: "head-1-2")
      tick!(pid, 2)
      assert %{red: 1, pending: %{head_sha: "head-1-2", cause: :red}} = attempts(issue_id)
      assert moves(issue_id) == ["CI Fix"]
    end

    test "a cancel of the replaced head's runs that finds none, or fails, is only logged" do
      for {result, logged} <- [{{:ok, []}, nil}, {{:error, :forbidden}, "could not cancel the CI runs on head-1-1"}] do
        World.update(:cancel_result, fn _ -> result end)
        issue_id = ticket!("1", "Merging", mergeable: :behind, head_sha: "head-1-1")
        pid = start!()
        tick!(pid)

        pr!("1", head_sha: "head-1-2")
        log = capture_log(fn -> tick!(pid) end)
        if logged, do: assert(log =~ logged), else: refute(log =~ "cancel")
        assert %{updated_from: "head-1-2"} = attempts(issue_id)
        stop_supervised!({Repo, @repo_key})
      end
    end

    test "AutoMerge's protected paths gate with a decision covering the paths → R29: the head lands as if green" do
      issue_id =
        ticket!("1", "Merging",
          ci: :red,
          red_kind: :human_only,
          past_human_only: :green,
          mergeable: :unstable,
          failing_check: "protected-paths-check",
          failed_checks: [%{name: "protected-paths-check", run_id: "5"}]
        )

      ruling = SymphonyElixir.Decisions.entry("ruling-c1", ~D[2026-10-16], nil, nil, "Unlock WORKFLOW.md for TP-1")
      :ok = SymphonyElixir.Decisions.record(issue_id, [ruling], repo_key: @repo_key)

      # The ticket's newest run with a workspace is where the changed paths are read.
      workspace = Path.join(System.tmp_dir!(), "switch-ws-#{System.unique_integer([:positive])}")
      File.mkdir_p!(workspace)
      on_exit(fn -> File.rm_rf(workspace) end)
      :ok = RunStore.put_run(%{repo_key: @repo_key, run_id: "run-old", issue_id: issue_id, status: "success", workspace_path: "/tmp/old"})

      :ok =
        RunStore.put_run(%{
          repo_key: @repo_key,
          run_id: "run-new",
          issue_id: issue_id,
          status: "success",
          started_at: now(),
          workspace_path: workspace
        })

      test_pid = self()

      # Every commit is there and the PR changes no protected path but the unlocked one.
      git = fn args, cwd ->
        send(test_pid, {:git, args, cwd})
        {"", 0}
      end

      pid = start!(git: git)
      tick!(pid)

      assert %{ci: :green} = watch(issue_id).facts
      assert %{rule: "R29", kind: :merge_now} = decision(issue_id)
      assert_received {:git, _args, ^workspace}
      refute deciding(issue_id)
    end

    test "Attempts is the watcher's own: a ticket that left the watched phases starts again" do
      issue_id = ticket!("1", "QA", red())
      pid = start!()
      tick!(pid)
      move!(issue_id, "Todo")
      tick!(pid)
      assert watch(issue_id) == nil
      assert Attempts.normalize(nil) == Attempts.new()
    end
  end

  describe "a test that fails now and then (R22, R21)" do
    @flaky "src/list.test.ts > adds a listing"

    # A red head whose one failed job names the test; `green_checks` is that job having passed.
    defp red_test(attrs \\ []), do: Keyword.merge(red() ++ [failure_causes: ["770"], passed_checks: []], attrs)
    defp green_checks, do: [ci: :green, failing_check: nil, failed_checks: [], failure_causes: [], passed_checks: ["specs"]]
    defp fails!(names), do: World.update(:failed_tests, fn _ -> for(name <- names, do: %{name: name, file: "src/list.test.ts"}) end)
    defp facts(issue_id), do: FailingTests.facts(@repo_key, RunStore.get_ticket_state(issue_id), now: now())

    # GitHub's answers when `fixing`, the commit after `red`, is the newest that changed the test's file.
    defp commits_gh(red, fixing) do
      fn ["api" | _rest] = args, _opts ->
        commits = if Enum.any?(args, &(&1 =~ "compare/main...")), do: %{commits: [%{sha: red}, %{sha: fixing}]}, else: [%{sha: fixing}]
        {Jason.encode!(commits), 0}
      end
    end

    defp clear_failing_tests!, do: on_exit(fn -> RunStore.put_github_updates({:failing_tests, @repo_key}, %{}) end)

    test "seen before, it is rerun, and red twice goes to CI Fix and gets one ticket, which ends when that fix merges" do
      clear_failing_tests!()
      fails!([@flaky])
      first = ticket!("1", "QA", ci: :pending)
      {test_pid, gh} = {self(), commits_gh("head-2-1", "head-2-2")}
      cancel = fn identifier, reason -> send(test_pid, {:cancel, identifier, reason}) && {:ok, %{}} end
      pid = start!(gh_runner: gh, cancel: cancel)

      # Nothing is known yet: GitHub's word that the job failed starts CI Fix, with no rerun and its run still going.
      tick!(pid)
      pr!("1", red_test(red_kind: :run_in_progress, base_red: nil))
      :ok = Ingest.deliver(PrWatchParity.check_failed("1", "head-1-1"), "https://github.com/acme/app", watchers: [pid])
      send(pid, :confirm)
      _state = :sys.get_state(pid)
      assert %{rule: "R21", kind: :ci_fix, reason: fix_reason} = decision(first)
      assert fix_reason == "The `specs` check failed on PR #1: CI Fix run 1 of 10"
      assert [%{test: @flaky, failing_on: [%{ticket: "TP-1", under_way: "a CI Fix run"}]}] = facts(first)
      assert moves(first) == ["CI Fix"]
      assert World.calls(:rerun) == []

      # The fix run changed nothing: the check is rerun once its workflow run finishes.
      record_fix_run!(first)
      tick!(pid)
      assert %{rule: "R19b"} = decision(first)
      pr!("1", red_kind: :failure)
      tick!(pid)
      assert %{rule: "R22", reason: rerun_reason} = decision(first)
      assert rerun_reason == "The `specs` check failed on PR #1: rerunning it once before CI Fix"
      assert [%{failing_on: [%{under_way: "a rerun of the check"}]}] = facts(first)
      assert %{red: 1, pending: nil} = attempts(first)

      # Green on the same commit: a flake, on the ticket and for the repository, and the ticket goes back.
      pr!("1", green_checks())
      tick!(pid)
      assert moves(first) == ["CI Fix", "QA"]
      assert deciding(first) == nil
      assert [%{details: %{sha: "head-1-1", jobs: ["specs"], tests: [@flaky]}}] = Enum.filter(Handoff.signals(@repo_key, first), &(&1.name == "ci_flake"))
      assert %{red_tests: []} = attempts(first)
      assert facts(first) == []

      # The next pull request it fails on: one rerun, said why, and then a CI Fix run.
      second = ticket!("2", "QA", red_test())
      base_red = %{check: "specs", sha: "base-1", run_id: "9", basis: :tests}
      third = ticket!("3", "QA", red_test(red_kind: :also_red_on_base, base_red: base_red))
      tick!(pid)
      known = "a test known to fail now and then: #{@flaky}, seen once, on 2026-10-16"
      assert %{rule: "R22", reason: reason} = decision(second)
      assert reason == "The `specs` check failed on PR #2 on #{known}: rerunning it once before CI Fix"
      assert %{flake: :known, known_flake: %{tests: [@flaky]}} = watch(second).facts
      # Red on the base for the same reason, it is rerun too rather than held for the base.
      assert %{rule: "R22"} = decision(third)

      tick!(pid)
      assert [{"TP-901", %{scope: @repo_key, title: "Flaky test in CI: " <> @flaky, description: description}}] = World.calls(:fix_ticket)
      assert description =~ "https://github.com/acme/app/pull/2"

      for {issue_id, id} <- [{second, 2}, {third, 3}] do
        assert %{rule: "R21", kind: :ci_fix, reason: reason} = decision(issue_id)
        assert reason == "The `specs` check failed on PR ##{id} on #{known}: CI Fix run 1 of 10"
        assert ["#{@flaky}: known to fail now and then, seen once, on 2026-10-16." | _ticket] = watch(issue_id).fix.ci_failure.known_tests
        assert %{pending: %{cause: :red}} = attempts(issue_id)
        assert moves(issue_id) == ["CI Fix"]
        assert fix_waits(issue_id) == []
      end

      assert [%{ticket: "TP-901", failing_on: [_second, _third]}] = facts("fix-TP-901")

      # The run fixed the test there; once that merges, the ticket nobody started is cancelled.
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "flaky-ticket", %{issue_identifier: "TP-901", phase: "Todo"}))
      on_exit(fn -> RunStore.delete_ticket_state("flaky-ticket") end)
      fix_run_returns!(second, "2", "QA", "head-2-2", green_checks())
      tick!(pid)
      assert [%{fixed_by: %{ticket: "TP-2", commit: "head-2-2"}}] = facts("fix-TP-901")
      refute_received {:cancel, _identifier, _reason}

      pr!("2", pr: :merged)
      tick!(pid)
      assert %{rule: "R2"} = decision(second)
      assert_receive {:cancel, "TP-901", reason}
      assert reason =~ "TP-2 fixed #{@flaky} in commit head-2-2 of https://github.com/acme/app/pull/2, which merged"
      assert length(World.calls(:fix_ticket)) == 1
    end

    # MA-55 and MA-57: the Conductor filed a ticket for the test a CI Fix run of the same pull request then fixed.
    test "a CI Fix run is told of the ticket filed for the test, and that ticket's Conductor of the commit that fixed it" do
      clear_failing_tests!()
      fails!([@flaky])
      issue_id = ticket!("1", "QA", red_test())
      World.update(:fix_tickets, &Map.put(&1, "TP-57", "Todo"))
      pid = start!(gh_runner: commits_gh("head-1-1", "head-1-2"))
      :ok = FailingTests.filed(@repo_key, [%{name: @flaky}], "TP-57", now: now())
      tick!(pid)

      assert %{rule: "R21", kind: :ci_fix} = decision(issue_id)
      assert %{ci_failure: %{known_tests: ["#{@flaky}: TP-57 was filed for this test."]}} = watch(issue_id).fix
      assert [%{failing_on: [%{ticket: "TP-1", under_way: "a CI Fix run"}]}] = facts("fix-TP-57")

      fix_run_returns!(issue_id, "1", "QA", "head-1-2", green_checks())
      tick!(pid)

      assert [%{ticket: "TP-57", fixed_by: %{ticket: "TP-1", commit: "head-1-2", pull_request: "https://github.com/acme/app/pull/1"}} = fact] = facts("fix-TP-57")
      refute Map.has_key?(fact, :failing_on)
      assert Enum.filter(Handoff.signals(@repo_key, issue_id), &(&1.name == "ci_flake")) == []
    end

    test "a fix pushed while the old workflow run still goes starts the new head clean: the old run spends and asks nothing" do
      clear_failing_tests!()
      fails!([@flaky])
      issue_id = ticket!("1", "QA", red_test(red_kind: :run_in_progress, base_red: nil))
      pid = start!()
      tick!(pid)
      assert %{rule: "R21"} = decision(issue_id)

      # The run pushed; the old head's run goes on, then GitHub cancels it for the new one.
      record_fix_run!(issue_id)
      pr!("1", [head_sha: "head-1-2", ci: :pending] ++ Keyword.take(green_checks(), [:failing_check, :failed_checks, :failure_causes]))
      tick!(pid)
      assert %{rule: "R24"} = decision(issue_id)
      {:ci, old_run} = PrWatchParity.check_failed("1", "head-1-1")
      :ok = Ingest.deliver({:ci, %{old_run | conclusion: "cancelled"}}, "https://github.com/acme/app", watchers: [pid])
      send(pid, :confirm)
      _state = :sys.get_state(pid)
      assert %{rule: "R24", head_sha: "head-1-2"} = decision(issue_id)
      assert %{red: 1, pending: nil, reruns: reruns, cancels: nil} = attempts(issue_id)
      assert reruns == %{}

      # The same test on the new head is no first failure: it waits for the run, then one rerun. Another one is.
      pr!("1", red_test(red_kind: :run_in_progress, base_red: nil))
      tick!(pid)
      assert %{rule: "R19b"} = decision(issue_id)
      fails!(["src/other.test.ts > removes"])
      other = %{name: "specs", run_id: "78", job_id: 771, workflow_name: "ci", conclusion: "FAILURE"}
      pr!("1", failed_checks: [other], failure_causes: ["771"])
      tick!(pid)
      assert %{rule: "R21"} = decision(issue_id)
      assert %{red: 1, pending: %{head_sha: "head-1-2"}} = attempts(issue_id)
      assert World.calls(:rerun) == []
      assert deciding(issue_id) == nil
    end
  end

  # The decision request's question the ticket waits on, or nil.
  defp deciding(issue_id), do: Questions.deciding({:ticket, @repo_key, issue_id})

  # A rule asks a person a question on the ticket, which pauses it.
  defp ask!(issue_id) do
    request = %{
      title: "A question",
      question: "A question?",
      why: "A person decides.",
      if_unanswered: "The ticket waits.",
      options: [%{label: "Go on", effect: "It goes on.", recommended: true}, %{label: "Stop", effect: "It stops."}],
      recommendation_reason: "It is ready."
    }

    {:ok, _question} = Questions.ask({:ticket, @repo_key, issue_id}, request, request: true)
    :ok
  end

  # Withdraws every open question on the ticket.
  defp withdraw!(issue_id) do
    ticket = {:ticket, @repo_key, issue_id}
    for question <- Questions.open(ticket), do: {:ok, _withdrawn} = Questions.withdraw(ticket, question.id, "The test answers it.")
    :ok
  end
end
