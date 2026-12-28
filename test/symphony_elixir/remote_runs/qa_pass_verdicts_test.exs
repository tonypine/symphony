defmodule SymphonyElixir.RemoteRuns.QaPassVerdictsTest do
  # The Mac QA verdict suite's twins on a pass that runs on a host: each test is named after its
  # twin in qa_verification_test.exs ("blocked runs", "steps QA cannot prove here", "the app's
  # environments in the report's header"), and drives the whole host path: the guards on
  # Symphony's clone at the pull request's head (`QaVerification.run_on_host/2`), the dispatch, and
  # the run's end as the runner reports it in `run.finished` (`QaPass.apply_end/4`). The Mac's own
  # QA tools' failures (its dev server, a missing QA tool, the QA host) are a host's faults here,
  # as its runner reports them (`HostFaults`): the twins of those cases name the host's cause. Twins
  # whose input has no host counterpart at all (a QA-host tunnel, an SSH worker, a step Symphony
  # marked before a stepped session) are not here.
  use SymphonyElixir.TestSupport
  import SymphonyElixir.QaVerificationSupport

  alias SymphonyElixir.{Handoff, HostDispatchDouble, QaVerification, TicketPullRequest, UsageLimit}
  alias SymphonyElixir.Pauses.Dependencies
  alias SymphonyElixir.QaVerificationSupport.{AppPolicy, FakeFixer, LivePolicy, NoPlaybookPolicy, RunPolicy}
  alias SymphonyElixir.RemoteRuns.QaPass

  @repo_key "repo-qa-verification"
  @issue_id "issue-qa-verification"
  @other_issue_id "issue-qa-verification-other"
  @symphony_repo_key "repo-symphony"
  @fix_ticket "TP-900"
  @pr_url "https://github.com/acme/repo/pull/816"
  @profile %{kind: :qa, harness: "claude", model: "claude-test", effort: nil}

  setup do
    :ok = RunStore.clear()
    write_workflow_file!(Workflow.workflow_file_path())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    HostDispatchDouble.install()
    :ok = put_ticket_record(@issue_id, @repo_key)
    :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url, branch: "auto/TP-816"})
    :ok = TicketPullRequest.put(@repo_key, @other_issue_id, %{pr_url: "https://github.com/acme/repo/pull/817", branch: "auto/TP-817"})

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
      Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_result)
      RunStore.clear()
    end)

    :ok
  end

  # Symphony's clone at the pull request's head, which the guards read.
  defp clone! do
    {clone, head} = git_workspace!()
    HostDispatchDouble.qa_head_at({:ok, %{clone: clone, head: head}})
    head
  end

  # One QA run of the ticket on a host, as `run/2` of the Mac suite is one on the Mac: the guards,
  # then, when they dispatch it, the run's end `payload` as the runner reports it, applied as
  # `FinishedRun` applies it. Answers what the run's task ends with. `opts`: `issue`, `model` (the
  # one the run's spec names) and the guards' own (`settings`, `qa_policy`, ...). The dispatch's
  # options are sent back as `{:dispatched, opts}`.
  defp host_run(payload, opts \\ []) do
    {issue, opts} = Keyword.pop(opts, :issue, issue())
    {model, opts} = Keyword.pop(opts, :model, @profile.model)
    settings = Keyword.get(opts, :settings, settings!())
    stand_ins = [fixer: FakeFixer, start_task: &publish_at_once/1]
    shared = [settings: settings, symphony_repo_key: @symphony_repo_key] ++ stand_ins
    guard_opts = opts ++ shared ++ [repo_key: @repo_key, qa_policy: RunPolicy, run_profile: @profile, qa_steps: []]

    # The live playbook `LivePolicy` reads, in the guards' process.
    live_playbook = Process.get(:qa_live_playbook)

    %Task{ref: ref} =
      task =
      Task.async(fn ->
        Process.put(:qa_live_playbook, live_playbook)
        QaVerification.run_on_host(issue, guard_opts)
      end)

    receive do
      {:host_dispatched, run_id, ticket, :qa, dispatched} ->
        send(self(), {:dispatched, dispatched})
        spec = %{kind: "qa", ticket: ticket, qa: dispatched[:qa], agent: %{model: model}}
        QaPass.apply_end(run_id, spec, payload, [fetch_issue: fn _id -> {:ok, issue} end] ++ shared)
        Task.await(task)

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        result
    after
      10_000 -> flunk("the QA run neither dispatched nor ended")
    end
  end

  # A run whose agent recorded `verdict` (atom keys, as the Mac suite writes it), reported as the
  # runner reports it: string keys.
  defp ended(verdict, extra \\ %{}) do
    qa = Map.merge(%{"verdict" => verdict |> Jason.encode!() |> Jason.decode!(), "gaps" => [], "app_started" => true}, extra)
    %{"outcome" => if(verdict[:verdict] == :pass, do: "passed", else: "failed"), "qa" => qa}
  end

  # A run that ended without a verdict, on `error` when given.
  defp ended_without_verdict(error \\ nil), do: %{"outcome" => "failed", "error" => error, "qa" => %{"verdict" => nil, "app_started" => false}}

  defp blocked_verdict(blocked_steps, reason) do
    steps = for name <- blocked_steps, do: %{name: name, status: "blocked", details: reason, evidence: []}
    %{verdict: :blocked, summary: "Blocked.", steps: steps, reason: reason}
  end

  # A run that ended without a verdict on what its host could not give it, as the runner reports it.
  defp faulted(faults), do: %{"outcome" => "failed", "qa" => %{"verdict" => nil, "app_started" => false, "faults" => faults}}

  defp app_fault(log), do: %{"kind" => "app", "product" => "Web", "detail" => "Web: build `make app` exited with status 3: " <> log}
  defp adapter_fault(detail), do: %{"kind" => "adapter", "product" => "Web", "detail" => detail}

  # The lines the ticket's pause shows.
  defp pause_lines do
    {:ok, %{reasons: reasons}} = SymphonyElixir.Pauses.get({:ticket, @repo_key, @issue_id})
    Enum.map(reasons, & &1.text)
  end

  defp lift_fix_ticket_hold do
    fix_ticket_record!("Done")
    assert {1, _cache} = Dependencies.sweep([issue()], ["Done", "Canceled"], repo_key: @repo_key, build: %{sha: nil})
  end

  defp dev_server_block, do: needs_dev_server([%{name: "Open the Pipeline board", status: "blocked", details: "no hub", evidence: []}])

  defp limit_ended(info), do: %{"outcome" => "failed", "usage_limit" => info |> UsageLimit.to_report() |> Jason.encode!() |> Jason.decode!()}

  # A fix ticket or a covering ticket is filed: Symphony holds its record.
  defp ticket_record!(id, identifier, phase) do
    record = %{repo_key: @repo_key, issue_id: id, issue_identifier: identifier, title: identifier, phase: phase}
    :ok = RunStore.put_ticket_state(record)
  end

  defp fix_ticket_record!(phase), do: ticket_record!("fix-ticket-id", @fix_ticket, phase)

  describe "blocked runs" do
    test "retry boundedly on the same change, then file the fix ticket and hold the ticket on it" do
      head = clone!()

      # The first attempt retries in place, so the next tick picks it up again.
      assert :ok = host_run(ended(dev_server_block()))

      refute_received {:memory_tracker_state_update, _, _}
      refute blocked?(@issue_id)
      refute_received {:fixer_create, _}

      # The second attempt has used its attempts up: the self-heal lane files the fix ticket for the
      # broken component and pauses the ticket on it.
      log = capture_log(fn -> assert :ok = host_run(ended(dev_server_block())) end)

      assert fix_waits(@issue_id) == [@fix_ticket]
      assert log =~ "Self-heal holds TP-816 on TP-900 for its dev_server block"

      assert_received {:fixer_create, attrs}
      assert attrs.scope == @repo_key
      assert attrs.component == "dev_server"
      refute_received {:fixer_block, _identifier}
      refute_received {:memory_tracker_state_update, _, _}

      assert Enum.map(verdicts(), & &1.outcome) == ["blocked", "blocked"]
      assert Enum.all?(verdicts(), &(&1.head_sha == head))

      assert_received {:memory_tracker_comment, @issue_id, retrying}
      assert retrying =~ "**Verdict:** blocked → QA (blocked, retrying)"

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** blocked → QA (blocked)"
    end

    test "a block logs and records its reason, the model and the playbooks it ran" do
      head = clone!()
      blocked = blocked_verdict(["Open the window"], "the model could not drive the QA tools")

      log = capture_log(fn -> assert :ok = host_run(ended(blocked)) end)

      assert log =~
               "QA blocked for TP-816 head=#{head} model=claude-test needs_person=false playbooks=cli (attempt 1/2); " <>
                 "retrying: the model could not drive the QA tools"

      assert [%{outcome: "blocked", details: details}] = verdicts()
      assert details == %{reason: "the model could not drive the QA tools", needs_person: false, model: "claude-test", playbooks: ["cli"]}

      log = capture_log(fn -> assert :ok = host_run(ended(blocked), model: "~deepseek/deepseek-flash-latest") end)

      assert log =~
               "QA blocked for TP-816 head=#{head} model=~deepseek/deepseek-flash-latest needs_person=false playbooks=cli (attempt 2/2); " <>
                 "asking a person: the model could not drive the QA tools"

      assert [%{details: %{model: "~deepseek/deepseek-flash-latest"}}, %{details: %{model: "claude-test"}}] = verdicts()
    end

    test "a block that needs a person logs it" do
      clone!()
      blocked = %{verdict: :blocked, summary: "No key.", steps: [], needs_person: true, reason: "the QA host has no signing key"}

      log = capture_log(fn -> assert :ok = host_run(ended(blocked)) end)

      assert log =~ "needs_person=true playbooks=cli (attempt 1/2); self-healing: the QA host has no signing key"
      assert [%{details: %{needs_person: true, reason: "the QA host has no signing key"}}] = verdicts()
    end

    test "a usage limit holds the run instead of recording a blocked verdict" do
      clone!()

      info = %{
        provider: "anthropic",
        scope: :all,
        source: :rate_limit_event,
        window: "seven_day",
        resets_at: ~U[2026-10-19 16:00:00Z],
        utilization: nil,
        overage: "rejected"
      }

      # SPEC §8.4.1: no verdict, no report, no self-heal — the orchestrator holds the run and starts
      # it again once the limit resets.
      assert {:error, {:usage_limited, ^info}} = host_run(limit_ended(info))

      assert verdicts() == []
      refute_received {:memory_tracker_comment, _issue_id, _body}
      refute_received {:memory_tracker_state_update, _issue_id, _state}
      refute blocked?(@issue_id)
      refute_received {:fixer_create, _}
    end

    test "an unreachable model API holds the run instead of self-healing a QA environment block" do
      clone!()
      info = %{provider: "anthropic", scope: :all, source: :api_unreachable, error: "ENOTFOUND", window: nil, resets_at: nil}
      info = Map.put(info, :utilization, nil)

      assert {:error, {:usage_limited, ^info}} = host_run(limit_ended(info))

      assert verdicts() == []
      refute blocked?(@issue_id)
      refute_received {:fixer_create, _}
    end

    test "an agent that could not sign in holds the run: no verdict, no question, no attempt" do
      clone!()

      info = %{
        provider: "anthropic",
        scope: :all,
        source: :api_unreachable,
        cause: :sign_in,
        error: "Failed to authenticate. API Error: 403 Attention Required! | Cloudflare",
        window: nil,
        resets_at: nil,
        utilization: nil
      }

      capture_log(fn ->
        assert {:error, {:usage_limited, ^info}} = host_run(limit_ended(info))
        assert {:error, {:usage_limited, ^info}} = host_run(limit_ended(info))
        assert {:error, {:usage_limited, ^info}} = host_run(limit_ended(info))
      end)

      assert verdicts() == []
      refute deciding()
      refute blocked?(@issue_id)
    end

    test "a real answer without a verdict still asks, and says why in words" do
      clone!()

      capture_log(fn ->
        assert :ok = host_run(ended_without_verdict())
        assert :ok = host_run(ended_without_verdict())
      end)

      assert %{title: "QA could not finish its check of TP-816", why: why} = deciding()
      assert why =~ "its agent recorded no result"
      refute why =~ "{:"
    end

    test "an answer whose verdict cannot be read asks, and says why in words" do
      clone!()
      unreadable = %{"outcome" => "failed", "qa" => %{"verdict" => %{"verdict" => "maybe"}, "app_started" => true}}

      capture_log(fn ->
        assert :ok = host_run(unreadable)
        assert :ok = host_run(unreadable)
      end)

      assert %{why: why} = deciding()
      assert why =~ "the recorded result is not one"
      refute why =~ "{:"
    end

    test "a block a QA answer says an open ticket already covers holds on that ticket and files nothing" do
      clone!()
      ticket_record!("covering-id", "TP-716", "Merging")
      blocked = %{verdict: :blocked, summary: "", steps: [], reason: "the QA host has no fake gh", covered_by: "TP-716"}

      assert :ok = host_run(ended(blocked))
      assert :ok = host_run(ended(blocked))

      refute_received {:fixer_create, _}
      refute_received {:fixer_block, _identifier}
      assert_received {:fixer_attach, "TP-716", evidence}
      assert evidence =~ "the QA host has no fake gh"

      assert fix_waits(@issue_id) == ["TP-716"]
    end

    test "a block on the project's own missing server files its fix ticket in the project's repo" do
      clone!()

      assert :ok = host_run(ended(dev_server_block()))
      assert :ok = host_run(ended(dev_server_block()))

      assert_received {:fixer_create, %{scope: @repo_key, component: "dev_server", description: description}}
      assert description =~ "connect the app to it (`connections`, from the app to the server)"
    end

    test "a second ticket hitting the same break reuses the one fix ticket" do
      clone!()

      # Self-heal reuses a fix ticket only while it is open, read from its record.
      fix_ticket_record!("Todo")

      # Two attempts on the first ticket file the fix ticket and hold it.
      assert :ok = host_run(ended(dev_server_block()))
      assert :ok = host_run(ended(dev_server_block()))
      assert_received {:fixer_create, _}

      # The same break on another ticket reuses it rather than filing a second one.
      :ok = put_ticket_record(@other_issue_id, @repo_key)
      other = issue("QA", %{id: @other_issue_id, identifier: "TP-817"})
      assert :ok = host_run(ended(dev_server_block()), issue: other)
      assert :ok = host_run(ended(dev_server_block()), issue: other)

      refute_received {:fixer_create, _}
      assert fix_waits(@other_issue_id) == [@fix_ticket]

      assert_received {:fixer_attach, @fix_ticket, evidence}
      assert evidence =~ "no Postgres or hub dev server was running"
    end

    test "a QA agent's own account of a block files no fix ticket: it retries once, then asks a person" do
      head = clone!()
      blocked = blocked_verdict(["Watch the update banner"], "qa_launch_app cannot set the update feed")

      assert :ok = host_run(ended(blocked))
      refute deciding()

      log = capture_log(fn -> assert :ok = host_run(ended(blocked)) end)

      assert log =~ "QA for TP-816 could not reach a verdict after 2 run(s); asking a person: qa_launch_app cannot set the update feed"
      refute_received {:fixer_create, _attrs}
      refute_received {:fixer_block, _identifier}
      refute blocked?(@issue_id)

      assert %{} = decision = deciding()
      assert decision.title == "QA could not finish its check of TP-816"
      assert decision.question == "QA ran TP-816 (Land the QA state) 2 times on the same change without a pass or a fail. How should it continue?"
      assert [again, %{label: "Send it back to Rework", move: %{to: "Rework"}}, %{label: "Merge without a QA result", move: merge_move}] = decision.options
      assert %{label: "Run QA again", recommended?: true} = again
      assert merge_move == %{to: "Merging", verdict: %{kind: "qa", outcome: "skip", head_sha: head, reason: "skipped by decision"}}
      assert decision.asked_in == "QA"

      assert Enum.map(verdicts(), & &1.outcome) == ["blocked", "blocked"]
      assert Enum.all?(verdicts(), &(&1.head_sha == head))
    end

    test "a QA-host dev server that fails is reported with its log and files its fix ticket in the project's repo" do
      clone!()

      assert :ok = host_run(faulted([app_fault("FATAL: could not create shared memory")]))
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "Reason: the app Web did not build or start on the QA host: Web: build `make app` exited with status 3: FATAL: could not create shared memory"

      # The log differs from run to run; the second attempt is the same failure, and files the fix.
      assert :ok = host_run(faulted([app_fault("FATAL: shared memory again")]))
      assert_received {:fixer_create, %{scope: @repo_key, component: "dev_server", description: description}}
      assert description =~ "FATAL: shared memory again"
      assert fix_waits(@issue_id) == [@fix_ticket]
    end

    test "a QA host block that keeps changing retries, until the change runs out of attempts" do
      clone!()

      assert :ok = host_run(faulted([adapter_fault("the adapter web-playwright is not installed")]))
      assert :ok = host_run(faulted([adapter_fault("the adapter web-playwright is not installed")]))
      assert_received {:fixer_create, %{component: "qa_environment", scope: @symphony_repo_key}}
      lift_fix_ticket_hold()

      # Each run meets another fault: real progress, so each earns a retry while the change has
      # attempts left.
      for detail <- ["the browser did not start", "the display server is gone"] do
        assert :ok = host_run(faulted([adapter_fault(detail)]))
        refute deciding()
      end

      # The fifth blocked run on the same change escalates however the failure changed.
      assert :ok = host_run(faulted([adapter_fault("the browser crashed")]))

      assert %{} = decision = deciding()
      assert decision.question =~ "over 5 blocked runs of the same change"
      assert Enum.count(verdicts(), &(&1.outcome == "blocked")) == 5
    end

    test "an injected failing dev-server command retries, files one fix ticket, holds the ticket, and resumes when the fix lands" do
      clone!()

      # The app's build fails on the host, so the run is blocked by its environment: the first
      # attempt retries, the second files the fix ticket and holds the ticket on it.
      assert :ok = host_run(faulted([app_fault("make: *** [app] Error 3")]))
      refute blocked?(@issue_id)

      assert :ok = host_run(faulted([app_fault("make: *** [app] Error 3")]))
      assert_received {:fixer_create, attrs}
      assert attrs.component == "dev_server"

      # The app's own build belongs to the repo that hit the block, not to Symphony.
      assert attrs.scope == @repo_key
      assert attrs.description =~ "exited with status 3"
      assert fix_waits(@issue_id) == [@fix_ticket]
      assert Enum.map(verdicts(), & &1.outcome) == ["blocked", "blocked"]

      # The fix lands: the hold lifts and the ticket resumes with nothing asked of a person. The
      # failure signature stays, so the same break coming back is compared against it.
      lift_fix_ticket_hold()
      refute blocked?(@issue_id)

      assert %{component: "dev_server", fix_ticket: nil, signature: signature} =
               RunStore.get_ticket_state(@issue_id) |> SymphonyElixir.TicketState.self_heal()

      assert signature == "Web: build `make app` exited with status 3"

      # The break comes back unchanged: no new information means no next step to try, so the machine
      # asks a person instead of filing another fix ticket.
      assert :ok = host_run(faulted([app_fault("make: *** [app] Error 3 again")]))

      refute_received {:fixer_create, _}
      assert %{question: stuck} = deciding()
      assert stuck =~ "The dev server block on"
    end

    test "a grant the host lacks takes the hold at once, naming the grant, and files nothing" do
      clone!()
      grant = %{"kind" => "grant", "product" => "Desk", "detail" => "the desktop session cannot record the screen", "grant" => "Screen Recording"}

      log = capture_log(fn -> assert :ok = host_run(faulted([adapter_fault("the browser did not start"), grant])) end)

      assert blocked?(@issue_id)
      assert log =~ "the QA host lacks the Screen Recording grant Desk needs"
      assert pause_lines() == ["The QA machine lacks the Screen Recording grant"]
      refute_received {:fixer_create, _}
      assert Enum.map(verdicts(), & &1.outcome) == ["blocked"]
    end

    test "secrets the run holds no value for ask a person at once, naming them, and file nothing" do
      clone!()
      detail = "Web: the run holds no value for the secrets API_KEY, DB_URL"
      secret = %{"kind" => "secret", "product" => "Web", "detail" => detail, "secrets" => ["API_KEY", "DB_URL"]}

      log = capture_log(fn -> assert :ok = host_run(faulted([app_fault("make: *** [app] Error 3"), secret])) end)

      assert blocked?(@issue_id)
      assert log =~ "the QA run holds no value for the secrets API_KEY, DB_URL that Web needs"
      assert pause_lines() == ["The QA run holds no value for the secrets API_KEY, DB_URL"]
      refute_received {:fixer_create, _}
      assert Enum.map(verdicts(), & &1.outcome) == ["blocked"]
    end

    test "the hold on many missing secrets keeps its condition short" do
      clone!()
      names = for n <- 1..50, do: "A_SECRET_THE_APP_NEEDS_#{n}"
      secret = %{"kind" => "secret", "product" => "Web", "detail" => "Web: missing", "secrets" => names}

      capture_log(fn -> assert :ok = host_run(faulted([secret])) end)

      {:ok, %{reasons: [%{waits_on: %{condition: "self_heal:qa_secrets:" <> named}}]}} = SymphonyElixir.Pauses.get({:ticket, @repo_key, @issue_id})
      assert String.length(named) == 200
      assert String.starts_with?(named, "A_SECRET_THE_APP_NEEDS_1, A_SECRET_THE_APP_NEEDS_2, ")
    end

    test "a host fault behind an agent's block keeps the agent's words beside its own" do
      clone!()
      blocked = blocked_verdict(["Open the board"], "the page never loaded")

      assert :ok = host_run(ended(blocked, %{"faults" => [adapter_fault("the browser did not start")]}))

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "the QA host could not give Web what it needs (adapter): the browser did not start (the QA agent: the page never loaded)"
    end

    test "a block only a person can clear takes the hold immediately" do
      clone!()
      blocked = %{verdict: :blocked, summary: "No emulator.", steps: [], needs_person: true, reason: "the Android emulator is not set up"}

      log = capture_log(fn -> assert :ok = host_run(ended(blocked)) end)

      assert blocked?(@issue_id)
      assert log =~ "the Android emulator is not set up"

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** blocked → QA (blocked)"
    end

    test "a change no playbook applies to is blocked until it runs out of attempts" do
      clone!()

      # The guards block it on the clone: nothing goes to a host.
      assert :ok = host_run(ended_without_verdict(), qa_policy: NoPlaybookPolicy)
      refute_received {:dispatched, _opts}

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "QA (blocked, retrying)"
    end

    test "a QA agent that fails with its own reason records that reason" do
      clone!()

      assert :ok = host_run(ended_without_verdict("the sandbox could not start"))

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "the sandbox could not start"
    end

    test "a fix ticket that cannot be filed is reported" do
      clone!()

      # The first attempt retries; the second, its attempts used up, goes to the self-heal lane.
      assert :ok = host_run(ended(dev_server_block()))

      Process.put(:fix_ticket_create, {:error, :linear_down})
      {result, _log} = with_log(fn -> host_run(ended(dev_server_block())) end)
      assert {:error, {:host_run_undecided, failed}} = result
      assert failed =~ "Symphony could not file the fix ticket."
      Process.delete(:fix_ticket_create)

      # A block that goes to a person reports a decision request it could not post the same way.
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :disk_full})
      {result, _log} = with_log(fn -> host_run(ended(blocked_verdict([], "nope"))) end)
      assert {:error, {:host_run_undecided, failed}} = result
      assert failed == "Symphony could not apply the QA verdict. The disk is full."
    end
  end

  describe "steps QA cannot prove here" do
    defp run_hub(result, settings \\ hub_settings()), do: host_run(ended(result), settings: settings)

    defp step(name, status, details \\ "what QA saw"), do: %{name: name, status: status, details: details, evidence: []}

    test "a server-only fix with an app step on a repo whose dev server is off by design passes on its server steps, naming the app step unprovable here" do
      head = clone!()

      result = needs_dev_server([step("Start a run with the stand-in model route", "pass"), step("Watch the run in the Mac app", "blocked", "no hub dev server")])
      assert :ok = run_hub(result)

      refute_received {:fixer_create, _attrs}
      refute_received {:fixer_block, _identifier}
      refute blocked?(@issue_id)
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert [%{outcome: "pass", head_sha: ^head}] = verdicts()

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** pass → Merging"
      assert report =~ "- **unprovable** Watch the run in the Mac app"
      assert report =~ "Unprovable here: Watch the run in the Mac app (this repo sets up a dev server but keeps it switched off on the Symphony host"

      # The agent was told which steps fall there, and why.
      assert_received {:dispatched, dispatched}
      assert dispatched[:qa].unprovable.unselected == ["macos_app"]
      assert dispatched[:qa].unprovable.dev_server_ruled_out =~ "keeps it switched off on the Symphony host"
      assert dispatched[:prompt] =~ "Some steps cannot be proved in this pass:"
      assert dispatched[:prompt] =~ ~s("status": "pass" | "fail" | "blocked" | "skipped" | "unprovable")
    end

    test "a failing step on such a repo fails the pass to Rework, the failing step its finding" do
      clone!()

      result = needs_dev_server([step("Start a run", "fail", "the run never started"), step("Watch the run in the Mac app", "blocked")])
      assert :ok = run_hub(result)

      refute_received {:fixer_create, _attrs}
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "- Start a run: the run never started"
    end

    test "a failing step's own finding is kept when the agent wrote one" do
      clone!()

      result = Map.put(needs_dev_server([step("Start a run", "fail"), step("Watch the run in the Mac app", "blocked")]), :findings, ["Start a run: the button is gone"])
      assert :ok = run_hub(result)

      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "- Start a run: the button is gone"
      refute report =~ "- Start a run: what QA saw"
    end

    test "with nothing provable left the ticket asks a person at once, recommending a merge without a QA result" do
      head = clone!()

      # A block that named no step: what the server would have shown is the one unprovable step.
      assert :ok = run_hub(needs_dev_server([]))

      refute_received {:fixer_create, _attrs}
      refute blocked?(@issue_id)
      assert [%{outcome: "blocked", head_sha: ^head}] = verdicts()

      assert %{} = decision = deciding()
      assert decision.title == "QA could not finish its check of TP-816"
      assert decision.question =~ "QA could not prove any step of TP-816 (Land the QA state) here"
      assert decision.why =~ "The steps that need the project's own server"

      assert [%{label: "Run QA again"} = again, %{label: "Send it back to Rework"}, %{label: "Merge without a QA result", recommended?: true}] = decision.options
      refute again.recommended?

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** blocked → QA (blocked)"
    end

    test "the Mac app's pass, which runs the server, is never told it is ruled out, and its server block takes the repair as before" do
      clone!()

      result = needs_dev_server([step("Start a run", "pass"), step("Watch the run in the Mac app", "blocked", "no hub dev server")])
      assert :ok = host_run(ended(result), settings: hub_settings(), qa_policy: AppPolicy)
      assert :ok = host_run(ended(result), settings: hub_settings(), qa_policy: AppPolicy)

      assert_received {:fixer_create, %{scope: @repo_key, component: "dev_server"}}
      refute_received {:memory_tracker_state_update, @issue_id, "Merging"}

      assert_received {:dispatched, dispatched}
      assert dispatched[:qa].playbooks == ["macos_app"]
      assert dispatched[:qa].unprovable.dev_server_ruled_out == nil
      refute dispatched[:prompt] =~ "The project's own server and its database"
    end

    test "a block that names its own cause stays blocked, whatever its unprovable steps" do
      steps = [step("Start a run", "pass"), step("Watch the run on Android", "unprovable", "the Android playbook is not in this pass")]

      # A pass a small QA screen limited, the ticket that already covers the gap, the host's own
      # fault (the Mac's QA tool failure), and the project's server on a repo that has not ruled it
      # out.
      causes = [
        {%{needs_person: true, reason: "the QA screen is too small for the QA target window"}, %{}},
        {%{covered_by: "TP-716"}, %{"faults" => [adapter_fault("the browser did not start")]}},
        {%{}, %{"faults" => [adapter_fault("the adapter web-playwright is not installed")]}},
        {%{needs_dev_server: true}, %{}}
      ]

      for {cause, reported} <- causes do
        RunStore.delete_ticket_state(@issue_id)
        clone!()
        result = Map.merge(%{verdict: :blocked, summary: "The run started.", steps: steps, reason: "blocked"}, cause)

        capture_log(fn -> assert :ok = host_run(ended(result, reported), settings: app_repo_settings()) end)

        refute_received {:memory_tracker_state_update, @issue_id, "Merging"}
        assert [%{outcome: "blocked"} | _] = verdicts()
      end
    end

    test "a repo without the opt-out keeps the dev-server repair, whatever playbooks it has" do
      clone!()
      settings = app_repo_settings()

      result = needs_dev_server([step("Start a run", "pass"), step("Watch the run in the Mac app", "blocked")])
      assert :ok = run_hub(result, settings)
      assert :ok = run_hub(result, settings)

      assert_received {:fixer_create, %{scope: @repo_key, component: "dev_server"}}
    end

    test "a step the agent marks unprovable is decided by the rest, unless another step is still blocked" do
      clone!()

      blocked = %{verdict: :blocked, summary: "", steps: [step("Run it", "blocked"), step("Open the Mac app", "unprovable", "no app playbook")], reason: "the app is not in this pass"}
      assert :ok = run_hub(blocked, app_repo_settings())
      refute_received {:memory_tracker_state_update, @issue_id, _state}
      refute deciding()

      assert :ok = run_hub(%{blocked | steps: [step("Run it", "pass"), step("Open the Mac app", "unprovable", "no app playbook")]}, app_repo_settings())
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
    end

    test "an unprovable step on a pass that offered no such case is the agent's own block, retried as before" do
      head = clone!()

      steps = [step("Run it", "pass"), step("Open the Mac app", "unprovable", "no app playbook")]
      blocked = %{verdict: :blocked, summary: "", steps: steps, reason: "the app is not in this pass"}
      assert :ok = run_hub(blocked, settings!())

      assert_received {:dispatched, dispatched}
      assert dispatched[:qa].unprovable == %{unselected: [], dev_server_ruled_out: nil}
      refute dispatched[:prompt] =~ "unprovable"

      refute_received {:memory_tracker_state_update, @issue_id, _state}
      refute deciding()
      assert [%{outcome: "blocked", head_sha: ^head}] = verdicts()

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** blocked → QA (blocked, retrying)"
      assert report =~ "- **blocked** Open the Mac app"
      refute report =~ "**unprovable**"
    end

    test "a pass the agent gave with an unprovable step passes, naming that step" do
      clone!()

      passed = %{verdict: :pass, summary: "It ran.", steps: [step("Run it", "pass"), step("Open the Mac app", "unprovable", "no app playbook")]}
      assert :ok = run_hub(passed, app_repo_settings())

      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "It ran. Unprovable here: Open the Mac app (no app playbook)."
    end

    test "a pass with no unprovable step, and a fail, are left as the agent gave them" do
      clone!()

      fail = %{verdict: :fail, summary: "", steps: [step("Run it", "fail"), step("Open the Mac app", "unprovable")], findings: ["Run it: broke"]}
      assert :ok = run_hub(fail)
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}

      assert :ok = run_hub(%{verdict: :pass, summary: "Fine.", steps: [step("Run it", "pass")]})
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
    end
  end

  describe "the items a QA run must answer" do
    test "a pass verdict a host's runner let through with a QA item open does not pass the ticket" do
      clone!()
      {:ok, _items} = SymphonyElixir.TicketItems.record(@repo_key, @issue_id, [%{run_kind: "qa", text: "Walk the empty list."}], "after_coding")

      passed = %{verdict: :pass, summary: "Fine.", steps: [%{name: "Run it", status: "pass", details: "ran", evidence: []}]}
      host_run(ended(passed), settings: hub_settings())

      refute_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert [%{outcome: "blocked", details: %{reason: reason}}] = verdicts()
      assert reason == "the QA run on its host gave its verdict with its items i1 unanswered"
    end
  end

  describe "the app's environments in the report's header" do
    test "names the live server and the label that forced it, or fixtures only and the label that kept it off" do
      for {playbook, line} <- [
            {%{live: true, live_reason: "the issue has the `qa:live` label"}, "**App environments:** fixtures and a live server (the issue has the `qa:live` label)"},
            {%{live_reason: "the issue has the `qa:fixture` label"}, "**App environments:** fixtures only (the issue has the `qa:fixture` label)"}
          ] do
        RunStore.delete_ticket_state(@issue_id)
        clone!()
        Process.put(:qa_live_playbook, Map.merge(%{kind: "macos_app", paths: ["macos/**"], prompt: "Use the app."}, playbook))

        assert :ok = host_run(ended(%{verdict: :pass, summary: "Every journey worked.", steps: []}), qa_policy: LivePolicy)

        assert_received {:memory_tracker_comment, @issue_id, report}
        assert report =~ line
      end
    end

    test "a pass with no live server says nothing about environments, and a blocked live pass still does" do
      clone!()
      assert :ok = host_run(ended(%{verdict: :pass, summary: "Every journey worked.", steps: []}))
      assert_received {:memory_tracker_comment, @issue_id, report}
      refute report =~ "App environments"

      RunStore.delete_ticket_state(@issue_id)
      Process.put(:qa_live_playbook, %{kind: "macos_app", paths: ["macos/**"], prompt: "Use the app.", live: true, live_reason: "the issue has the `qa:live` label"})

      capture_log(fn -> assert :ok = host_run(ended_without_verdict("the sandbox lost its tunnel"), qa_policy: LivePolicy) end)
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**App environments:** fixtures and a live server (the issue has the `qa:live` label)"
    end
  end

  # On a host the
  # change's own code builds in the run's sandbox (a `prepare` step or an `app.builds` entry), and a
  # build that exits non-zero is a `build` fault the runner reports, which goes to Rework.
  describe "a change that does not build on the host" do
    defp build_fault(output) do
      detail = "Web: prepare `make app` exited with status 65: " <> output
      %{"kind" => "build", "product" => "Web", "detail" => detail, "command" => "make app", "exit_status" => 65, "output" => output}
    end

    test "a pre-build that failed carries the build command and its output to Rework, with no agent run" do
      head = clone!()

      assert :ok = host_run(faulted([build_fault("error: no such module 'Foo'\n")]))

      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** fail → Rework"
      assert report =~ "The change did not build on the QA host (Web), so QA judged nothing on it."
      assert report =~ "Symphony ran the build command `make app` on the QA host and it exited with status 65."
      assert report =~ "```\nerror: no such module 'Foo'\n```"
      assert report =~ "- The app does not build on this commit: `make app` exits with status 65."

      assert [%{head_sha: ^head, outcome: "fail"}] = verdicts()
      assert [%{name: "qa", details: %{signal: "qa_fail", reason: "The app does not build on this commit" <> _rest}}] = Handoff.signals(@repo_key, @issue_id)
      refute_received {:fixer_create, _}
      refute blocked?(@issue_id)
    end

    test "a build that failed beside an agent's block or pass still goes to Rework, never to a fix ticket" do
      for verdict <- [blocked_verdict(["Open the board"], "the app never started"), %{verdict: :pass, summary: "Fine.", steps: []}] do
        RunStore.delete_ticket_state(@issue_id)
        clone!()

        assert :ok = host_run(ended(verdict, %{"faults" => [build_fault("ld: symbol not found\n"), app_fault("never ready")]}))

        assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
        assert_received {:memory_tracker_comment, @issue_id, report}
        assert report =~ "**Verdict:** fail → Rework"
        assert report =~ "```\nld: symbol not found\n```"
        refute_received {:fixer_create, _}
      end
    end

    test "a fail verdict keeps its own findings beside the build's" do
      clone!()
      failed = %{verdict: :fail, summary: "The board is empty.", steps: [], findings: ["The board shows no tickets."]}

      assert :ok = host_run(ended(failed, %{"faults" => [build_fault("warning only\n")]}))

      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "The board is empty."
      assert report =~ "- The board shows no tickets."
      assert report =~ "- The app does not build on this commit: `make app` exits with status 65."
    end

    test "an app that builds but does not start stays the app's fault: a dev_server fix ticket, not Rework" do
      clone!()

      assert :ok = host_run(faulted([app_fault("never ready")]))
      assert :ok = host_run(faulted([app_fault("never ready")]))

      assert_received {:fixer_create, %{component: "dev_server"}}
      refute_received {:memory_tracker_state_update, @issue_id, "Rework"}
    end
  end
end
