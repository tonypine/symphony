defmodule SymphonyElixir.RemoteRuns.HostRunTest do
  # A coding run as the orchestrator's agent task holds it (SymphonyElixir.RemoteRuns.HostRun): sent
  # to a host with the first-turn prompt and the ticket's plan, then waited on until Symphony read its end.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{HostDispatchDouble, Infrastructure, Messages, Questions, TicketEvents, TicketPlan}
  alias SymphonyElixir.RemoteRuns.{HostRun, SetupSteps}

  @issue %Issue{id: "issue-host", identifier: "TP-900", title: "Add the export button", description: "Export the table as CSV", state: "In Progress", repo_key: "default"}

  setup do
    :ok = RunStore.clear()
    HostDispatchDouble.install()
    file_tickets!([@issue])
    :ok
  end

  defp run_opts(run_id, extra \\ []) do
    Keyword.merge([run_id: run_id, repo_key: "default", settings: Config.settings!(), run_profile: %{kind: :implementation}], extra)
  end

  defp read_events, do: @issue.id |> RunStore.list_ticket_events(types: ["message.read"]) |> List.wrap()

  defp start_run(run_id, recipient \\ nil) do
    test = self()

    task =
      Task.async(fn ->
        result = HostRun.run(@issue, recipient, run_opts(run_id))
        send(test, {:host_run_result, run_id, result})
        result
      end)

    assert_receive {:host_dispatched, ^run_id, ticket, kind, opts}
    {task, %{ticket: ticket, kind: kind, opts: opts}}
  end

  describe "a coding run sent to a host" do
    test "carries the first-turn prompt of a run that follows a step list, and the ticket's plan" do
      plan = %{shape: "single", layers: ["engine"], summary: "Export", text: "Add a CSV export", checks: [], size: %{tokens: 1, runs: 1}}
      {:ok, _event} = TicketPlan.write("default", @issue.id, Map.merge(plan, %{reason: "Grooming", by: "grooming"}))

      {task, %{ticket: ticket, kind: :implementation, opts: opts}} = start_run("run-host-1")

      assert ticket == %{repo_key: "default", issue_id: "issue-host", identifier: "TP-900"}
      assert opts[:run_id] == "run-host-1"
      assert opts[:phase] == "In Progress"
      assert opts[:credentials] == ["CLAUDE_CODE_OAUTH_TOKEN"]
      # The first turn's prompt of a run that follows a step list, as every coding run on a host does.
      assert opts[:prompt] == FirstTurnPrompt.build(@issue, run_opts("run-host-1", step_runner: true))
      assert opts[:prompt] =~ "This run follows a step list"
      assert opts[:prompt] =~ "the handoff step pushes"
      assert %{summary: "Export", text: "Add a CSV export"} = opts[:plan]
      assert opts[:plan] == TicketPlan.current(@issue.id)
      refute Keyword.has_key?(opts, :ci_failure)

      :ok = HostRun.notify_end("run-host-1", :decided)
      assert Task.await(task) == :ok
    end

    test "hands the token usage its agent reported to the orchestrator as the Mac's harness updates are, so the run's tokens are recorded" do
      recipient = self()
      task = Task.async(fn -> HostRun.run(@issue, recipient, run_opts("run-host-usage")) end)
      assert_receive {:host_dispatched, "run-host-usage", _ticket, _kind, _opts}
      assert_receive {:host_run, "issue-host", %{run_id: "run-host-usage"}}

      usage = %{input_tokens: 30, uncached_input_tokens: 10, cached_input_tokens: 20, output_tokens: 5, usage_series: 7}
      :ok = HostRun.notify_usage("run-host-usage", :token_count, usage)
      assert_receive {:codex_worker_update, "issue-host", %{event: :token_count, usage_series: 7} = update}
      assert %{uncached_input_tokens: 10, output_tokens: 5} = update.usage

      :ok = HostRun.notify_usage("run-host-usage", :turn_completed, usage)
      assert_receive {:codex_worker_update, "issue-host", %{event: :turn_completed}}

      # What the agent said and did goes the same way, for the run's turns, last message and live lines.
      said = %{event: :agent_text, timestamp: DateTime.utc_now(), payload: %{params: %{msg: %{content: "Writing the change."}}}}
      :ok = HostRun.notify_activity("run-host-usage", said)
      assert_receive {:codex_worker_update, "issue-host", ^said}

      :ok = HostRun.notify_end("run-host-usage", :decided)
      assert Task.await(task) == :ok
      assert HostRun.notify_usage("run-host-usage", :token_count, usage) == :ok
      refute_receive {:codex_worker_update, _issue, _update}, 50
    end

    test "follows the run's setup and tells the orchestrator the step it is on until the runner prepared the workspace" do
      recipient = self()
      task = Task.async(fn -> HostRun.run(@issue, recipient, run_opts("run-host-setup")) end)
      assert_receive {:host_dispatched, "run-host-setup", _ticket, _kind, _opts}
      assert_receive {:host_run, "issue-host", %{run_id: "run-host-setup", host_name: nil}}

      pull = %{"step" => "Pull the run image", "state" => "running", "started_at" => "t1", "bytes_done" => 5, "bytes_total" => 10}
      :ok = HostRun.notify_setup_steps("run-host-setup", [pull])
      assert_receive {:host_run_setup, "issue-host", "run-host-setup", %{phase: "setting_up", step: "Pull the run image", bytes_done: 5}}

      # The same steps again tell nothing.
      :ok = HostRun.notify_setup_steps("run-host-setup", [pull])
      refute_receive {:host_run_setup, _issue, _run, _setup}, 50

      :ok = HostRun.notify_setup("run-host-setup", "run.prepared", %{})
      assert_receive {:host_run_setup, "issue-host", "run-host-setup", %{phase: "running"}}
      :ok = HostRun.notify_runner_heard("run-host-setup")
      refute_receive {:host_run_setup, _issue, _run, _setup}, 50

      assert [%{payload: %{step: "Pull the run image", state: "running"}}] = RunStore.list_ticket_events(@issue.id, types: ["run.setup_step"])

      :ok = HostRun.notify_end("run-host-setup", :decided)
      assert Task.await(task) == :ok
    end

    test "fails its \"Start the runner\" step and ends lost when the runner never calls Symphony within the wait" do
      HostDispatchDouble.place_on("host-7")
      recipient = self()
      opts = run_opts("run-host-unreached", runner_connect_timeout_ms: 50)
      task = Task.async(fn -> HostRun.run(@issue, recipient, opts) end)
      assert_receive {:host_dispatched, "run-host-unreached", _ticket, _kind, _opts}

      start = %{"step" => "Start the runner", "state" => "running", "started_at" => "2026-12-09T10:00:00Z"}
      :ok = HostRun.notify_setup_steps("run-host-unreached", [start])
      assert_receive {:host_run_setup, "issue-host", "run-host-unreached", %{phase: "setting_up", step: "Start the runner"}}

      # Past the wait the step failed and the run is ended lost in it; the same steps again arm no second wait.
      log =
        capture_log(fn ->
          :ok = HostRun.notify_setup_steps("run-host-unreached", [start])
          assert_receive {:host_run_setup, "issue-host", "run-host-unreached", %{phase: "setting_up"} = view}, 1_000
          refute Map.has_key?(view, :step)
        end)

      assert log =~ "Run run-host-unreached on host host-7 is lost: Start the runner failed: The runner could not reach Symphony"

      assert [_running, %{payload: %{state: "failed", error: "The runner could not reach Symphony"}}] =
               RunStore.list_ticket_events(@issue.id, types: ["run.setup_step"])

      :ok = HostRun.notify_end("run-host-unreached", :decided)
      Task.await(task)
    end

    test "keeps its \"Start the runner\" step once the runner called Symphony within the wait" do
      recipient = self()
      task = Task.async(fn -> HostRun.run(@issue, recipient, run_opts("run-host-heard", runner_connect_timeout_ms: 50)) end)
      assert_receive {:host_dispatched, "run-host-heard", _ticket, _kind, _opts}

      :ok = HostRun.notify_setup_steps("run-host-heard", [%{"step" => "Start the runner", "state" => "running", "started_at" => "t1"}])
      :ok = HostRun.notify_runner_heard("run-host-heard")
      assert_receive {:host_run_setup, "issue-host", "run-host-heard", %{phase: "setting_up", step: "Start the runner"}}
      assert_receive {:host_run_setup, "issue-host", "run-host-heard", %{phase: "setting_up"}}
      refute_receive {:host_run_setup, _issue, _run, _setup}, 150

      assert [%{payload: %{state: "running"}}, %{payload: %{state: "done"}}] = RunStore.list_ticket_events(@issue.id, types: ["run.setup_step"])
      :ok = HostRun.notify_end("run-host-heard", :decided)
      assert Task.await(task) == :ok
    end

    test "answering a QA fail on a head whose CI failed too is told the CI failure in its prompt" do
      rework = %{@issue | state: "Rework"}
      :ok = RunStore.update_ticket_state(@issue.id, %{phase: "Rework"})
      :ok = put_verdict("default", @issue.id, "qa", "abc1234", "fail")
      failure = %{commit_sha: "abc1234", failed_checks: [%{name: "specs"}], log_excerpt: "ERROR: specs failed", approved: false}

      SymphonyElixir.PrWatchSupport.update_watch!("default", @issue.id, fn _none ->
        %{facts: %SymphonyElixir.PrDecision.Facts{phase: :rework, ci: :red}, head_sha: "abc1234", qa_head_failure: failure}
      end)

      prompt = FirstTurnPrompt.build(rework, run_opts("run-host-rework", run_profile: %{kind: :rework}))
      assert prompt =~ "CI failure:\n\nFailed checks: specs\nCommit SHA: abc1234"
      assert prompt =~ "ERROR: specs failed"
    end

    test "of red CI carries each failed check's read for the host's failed-check step, which cannot read GitHub" do
      ci_failure = %{commit_sha: "abc1234", failed_checks: [%{name: "tests"}], log_excerpt: "", approved: false}
      task = Task.async(fn -> HostRun.run(@issue, nil, run_opts("run-host-ci", ci_failure: ci_failure, run_profile: %{kind: :ci_fix})) end)

      assert_receive {:host_dispatched, "run-host-ci", _ticket, :ci_fix, opts}

      assert opts[:ci_failure] == %{
               commit_sha: "abc1234",
               pr_url: nil,
               failed_checks: [%{name: "tests", job_id: nil, error: "Symphony could not read the failed job from GitHub. The check has no job to read."}]
             }

      :ok = HostRun.notify_end("run-host-ci", :decided)
      assert Task.await(task) == :ok
    end

    test "sent for a merge conflict carries it, so the host's failed-check step knows no check failed" do
      conflict = %{pr_number: 7, head_sha: "abc1234", base_ref: "main", mergeable: "CONFLICTING"}
      task = Task.async(fn -> HostRun.run(@issue, nil, run_opts("run-host-conflict", pr_conflict: conflict, run_profile: %{kind: :ci_fix})) end)

      assert_receive {:host_dispatched, "run-host-conflict", _ticket, :ci_fix, opts}
      assert opts[:pr_conflict] == %{head_sha: "abc1234", base_ref: "main"}
      refute Keyword.has_key?(opts, :ci_failure)

      :ok = HostRun.notify_end("run-host-conflict", :decided)
      assert Task.await(task) == :ok
    end

    test "carries the harness, model and effort of the kind's runs entry, for the runner to start its agent with" do
      profile = %{kind: :implementation, harness: "claude", provider: "anthropic", model: "claude-test-model", effort: "high"}
      task = Task.async(fn -> HostRun.run(@issue, nil, run_opts("run-host-agent", run_profile: profile)) end)

      assert_receive {:host_dispatched, "run-host-agent", _ticket, :implementation, opts}
      assert opts[:agent] == %{harness: "claude", model: "claude-test-model", effort: "high"}

      :ok = HostRun.notify_end("run-host-agent", :decided)
      assert Task.await(task) == :ok
    end

    test "carries Anthropic's configured endpoint for a run on Anthropic, and none for a run on another provider" do
      providers = %{anthropic: %{base_url: "http://127.0.0.1:8099"}}
      write_workflow_file!(Workflow.workflow_file_path(), execution_providers: providers)

      for {provider, run_id, base_url} <- [{"anthropic", "run-host-endpoint", "http://127.0.0.1:8099"}, {"openrouter", "run-host-or", nil}] do
        profile = %{kind: :implementation, harness: "claude", provider: provider, model: "m", effort: nil}
        task = Task.async(fn -> HostRun.run(@issue, nil, run_opts(run_id, run_profile: profile, settings: Config.settings!())) end)

        assert_receive {:host_dispatched, ^run_id, _ticket, :implementation, opts}
        assert opts[:agent][:base_url] == base_url

        :ok = HostRun.notify_end(run_id, :decided)
        assert Task.await(task) == :ok
      end
    end

    test "of a pull request names the pull request as its subject and works on its head branch, with no plan and no message" do
      pr_context = %{number: 7, url: "https://github.com/acme/web/pull/7", title: "Fix it", body: "", state: "OPEN", head_ref: "fix-it", base_ref: "main", intent: nil}
      issue = %Issue{id: "pr:default:7", identifier: "PR-7", title: "Fix it", state: "In Progress", run_kind: :pr, pr_context: pr_context}
      subject = {:pull_request, %{repository: "acme/web", number: 7, head_sha: nil}}
      opts = run_opts("pr-default-7-1", prompt_mode: :pr, pr_context: pr_context, subject: subject)

      task = Task.async(fn -> HostRun.run(issue, nil, opts) end)

      assert_receive {:host_dispatched, "pr-default-7-1", ticket, :implementation, dispatch_opts}
      assert ticket == %{repo_key: "default", issue_id: "pr:default:7", identifier: "PR-7"}
      assert dispatch_opts[:subject] == subject
      assert dispatch_opts[:branch] == "fix-it"
      refute Keyword.has_key?(dispatch_opts, :plan)
      assert HostRun.pull_request_run?(opts)
      refute HostRun.pull_request_run?(run_opts("run-host-x"))

      :ok = HostRun.notify_end("pr-default-7-1", :decided)
      assert Task.await(task) == :ok
    end

    test "carries no plan for a ticket that was not groomed" do
      {task, %{opts: opts}} = start_run("run-host-2")

      assert opts[:plan] == nil

      :ok = HostRun.notify_end("run-host-2", :skipped)
      assert Task.await(task) == :ok
    end

    test "tells the orchestrator the host it went to" do
      HostDispatchDouble.place_on("host-7")
      {task, _dispatched} = start_run("run-host-3", self())

      assert_receive {:host_run, "issue-host", %{run_id: "run-host-3", host_id: "host-7"}}

      :ok = HostRun.notify_end("run-host-3", :decided)
      assert Task.await(task) == :ok
    end

    test "tells the orchestrator of a run whose spec can't be read, with no host" do
      HostDispatchDouble.place_on(nil)
      {task, _dispatched} = start_run("run-host-4", self())

      assert_receive {:host_run, "issue-host", %{run_id: "run-host-4", host_id: nil}}

      :ok = HostRun.notify_end("run-host-4", :decided)
      assert Task.await(task) == :ok
    end

    test "ends as Symphony read the run's end" do
      ends = [
        {{:awaiting, "sha-head", "CI runs on the run's head"}, :ok},
        {{:awaiting, nil, "The run's head could not be read from its clone"}, :ok},
        {{:failed, "{:linear, :down}"}, {:error, {:host_run_undecided, "{:linear, :down}"}}},
        {{:ended, "failed", "step tests failed"}, {:error, {:host_run_ended, "failed", "step tests failed"}}},
        {{:ended, "stopped", nil}, {:error, {:host_run_ended, "stopped", nil}}},
        # A start declined for good, on a host that does not refuse runs now: lost, and the ticket goes on.
        {{:start_refused, "Host h1 did not start run: no cache"}, {:error, {:host_run_ended, "lost", "Host h1 did not start run: no cache"}}},
        {{:host_restarted, "Host h1 restarted"}, {:error, {:host_restarted, "Host h1 restarted"}}},
        {{:out_of_memory, "Host h1 ran out of memory"}, {:error, {:out_of_memory, "Host h1 ran out of memory"}}},
        {{:symphony_unreachable, "no Symphony"}, {:error, {:symphony_unreachable, "no Symphony"}}},
        {{:held, {:usage_limited, %{}}}, {:error, {:usage_limited, %{}}}},
        {{:pass, %{verdict: "pass"}}, {:ok, %{verdict: "pass"}}}
      ]

      for {{run_end, result}, index} <- Enum.with_index(ends) do
        run_id = "run-host-end-#{index}"
        {task, _dispatched} = start_run(run_id)
        :ok = HostRun.notify_end(run_id, run_end)
        assert Task.await(task) == result
      end
    end

    test "a run lost because its host's agent declined its start holds the ticket while the host still refuses runs" do
      {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
      {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "refusing-vm", agent_version: "0.1.4"})
      :ok = Infrastructure.refuse_run_starts(host.id, "run-1", "2026-12-08T09:30:00Z", "no cache")
      HostDispatchDouble.place_on(host.id)

      {task, _dispatched} = start_run("run-host-refused")
      :ok = HostRun.notify_end("run-host-refused", {:start_refused, "declined"})

      assert {:error, {:host_held, {:start_refused, "refusing-vm", "no cache"}}} = Task.await(task)
    end

    test "is awaited while its task waits and not once the run ended" do
      {task, _dispatched} = start_run("run-host-awaited")
      assert HostRun.awaited?("run-host-awaited")

      :ok = HostRun.notify_end("run-host-awaited", :decided)
      assert Task.await(task) == :ok
      # The registry drops the entry once the task's process is gone.
      assert Enum.any?(1..50, fn _ -> not HostRun.awaited?("run-host-awaited") or (Process.sleep(10) && false) end)
    end

    test "renders the prompt with the settings of a run's own profile" do
      profile = struct!(Config.Runs.Run, kind: :implementation, harness: "claude", command: "claude", provider: "anthropic", model: "m")
      task = Task.async(fn -> HostRun.run(@issue, nil, run_opts("run-host-profile", run_profile: profile)) end)
      assert_receive {:host_dispatched, "run-host-profile", _ticket, _kind, opts}
      assert is_binary(opts[:prompt])

      :ok = HostRun.notify_end("run-host-profile", :decided)
      assert Task.await(task) == :ok
    end

    test "reads a run.finished that did not pass as what its waiting task is told" do
      assert HostRun.convert_run_finished_to_run_end(%{outcome: "failed", error: "step tests failed"}) == {:ended, "failed", "step tests failed"}
      assert HostRun.convert_run_finished_to_run_end(%{"outcome" => "lost", "error" => "gone"}) == {:ended, "lost", "gone"}

      assert HostRun.convert_run_finished_to_run_end(%{outcome: "lost", error: "Host h1 did not start run: no cache", start_refused: true}) ==
               {:start_refused, "Host h1 did not start run: no cache"}

      assert HostRun.convert_run_finished_to_run_end(%{outcome: "lost", error: "Host h1 restarted", ended_because: "host_restarted"}) ==
               {:host_restarted, "Host h1 restarted"}

      assert HostRun.convert_run_finished_to_run_end(%{outcome: "lost", error: "Host h1 ran out of memory", ended_because: "out_of_memory"}) ==
               {:out_of_memory, "Host h1 ran out of memory"}

      assert HostRun.convert_run_finished_to_run_end(%{outcome: "stopped", error: "no Symphony", ended_because: "symphony_unreachable"}) ==
               {:symphony_unreachable, "no Symphony"}

      # The marker is honoured only on a lost run, the only end Symphony gives it.
      assert HostRun.convert_run_finished_to_run_end(%{outcome: "failed", error: "step tests failed", start_refused: true}) ==
               {:ended, "failed", "step tests failed"}
    end

    test "is not told the end of another run" do
      {task, _dispatched} = start_run("run-host-5")

      :ok = HostRun.notify_end("run-host-other", :decided)
      refute_receive {:host_run_result, "run-host-5", _result}, 100

      :ok = HostRun.notify_end("run-host-5", :decided)
      assert Task.await(task) == :ok
    end

    test "ends when the orchestrator it reports to goes down" do
      orchestrator = spawn(fn -> receive do: (:stop -> :ok) end)
      HostDispatchDouble.place_on("host-7")
      {task, _dispatched} = start_run("run-host-6", orchestrator)

      send(orchestrator, :stop)
      assert {:error, {:orchestrator_down, _reason}} = Task.await(task)
    end

    test "ends as undecided once its run ended and nothing decides it, at two checks in a row" do
      # The spec is gone (the run's run.finished was applied) and no decision is under way.
      HostDispatchDouble.place_on(nil)
      task = Task.async(fn -> HostRun.run(@issue, nil, run_opts("run-host-orphan", end_check_ms: 20)) end)

      assert {:error, {:host_run_undecided, "Run run-host-orphan ended, but nothing decided its end"}} = Task.await(task)
    end

    test "keeps waiting while its run is on its host or its end is being decided" do
      task = Task.async(fn -> HostRun.run(@issue, nil, run_opts("run-host-kept", end_check_ms: 20)) end)
      assert_receive {:host_dispatched, "run-host-kept", _ticket, _kind, _opts}
      refute Task.yield(task, 100)

      # The decision starts: the spec goes, and the decider registers.
      test = self()

      decider =
        spawn(fn ->
          :ok = HostRun.register_decision("run-host-kept")
          send(test, :registered)
          receive do: (:decide -> HostRun.notify_end("run-host-kept", :decided))
        end)

      assert_receive :registered
      :ok = RunStore.delete_run_spec("run-host-kept")
      refute Task.yield(task, 100)

      send(decider, :decide)
      assert Task.await(task) == :ok
    end

    test "a held or failed dispatch is the run's error" do
      HostDispatchDouble.answer({:held, :no_free_slot})
      assert HostRun.run(@issue, nil, run_opts("run-host-7")) == {:error, {:host_held, :no_free_slot}}

      HostDispatchDouble.answer({:error, {:no_clone, "default"}})
      assert HostRun.run(@issue, nil, run_opts("run-host-8")) == {:error, {:host_dispatch_failed, {:no_clone, "default"}}}
    end

    test "leaves the Director's messages unread when the dispatch fails, for the next run's prompt" do
      {:ok, message} = Messages.send_message("default", @issue.id, "Keep the export button grey.")

      HostDispatchDouble.answer({:held, :no_free_slot})
      assert {:error, {:host_held, :no_free_slot}} = HostRun.run(@issue, nil, run_opts("run-host-9"))
      assert_receive {:host_dispatched, "run-host-9", _ticket, _kind, held_opts}
      assert held_opts[:prompt] =~ "Keep the export button grey."
      assert read_events() == []

      HostDispatchDouble.answer(:placed)
      {task, %{opts: opts}} = start_run("run-host-10")

      assert opts[:prompt] =~ "Keep the export button grey."
      :ok = HostRun.notify_end("run-host-10", :decided)
      assert Task.await(task) == :ok

      assert [%{payload: %{message_id: message_id, run_id: "run-host-10"}}] = read_events()
      assert message_id == message.id
    end
  end

  describe "a run on a host Symphony kept the spec of through its restart" do
    defp keep_spec(run_id, extra \\ %{}) do
      spec = Map.merge(%{run_id: run_id, host_id: "host-7", kind: "implementation", agent: %{model: "opus"}, ticket: %{repo_key: "default", issue_id: @issue.id, identifier: "TP-900"}}, extra)
      :ok = RunStore.put_run_spec(run_id, spec)
    end

    test "is one of the kept runs, with its ticket, kind, agent, host and setup; a pull request's run and an epic review's pass are not" do
      keep_spec("run-kept")
      keep_spec("run-kept-pr", %{subject: %{type: "pull_request", number: 7}})
      keep_spec("run-kept-epic", %{kind: "qa", qa: %{epic_review: true}})
      :ok = RunStore.put_run_spec("run-kept-bare", %{host_id: "host-7", ticket: %{repo_key: "default", issue_id: @issue.id}})
      {:ok, _event} = TicketEvents.record("default", @issue.id, "run.prepared", %{run_id: "run-kept"}, run_id: "run-kept")

      assert [kept] = HostRun.kept()
      assert %{run_id: "run-kept", kind: "implementation", agent: %{model: "opus"}, host_id: "host-7", host_name: nil} = kept
      assert kept.ticket == %{repo_key: "default", issue_id: "issue-host", identifier: "TP-900"}
      assert SetupSteps.view(kept.setup) == %{phase: "running"}

      assert run_specs_unreadable(fn -> HostRun.kept() end) == []
    end

    test "is waited on again as before the restart: its agent's reports reach the orchestrator and its end ends the wait" do
      keep_spec("run-back")
      [kept] = HostRun.kept()
      recipient = self()
      task = Task.async(fn -> HostRun.resume(kept, recipient) end)

      eventually(fn -> HostRun.awaited?("run-back") end)
      said = %{event: :agent_text, timestamp: DateTime.utc_now(), payload: %{params: %{msg: %{content: "Still writing."}}}}
      :ok = HostRun.notify_activity("run-back", said)
      assert_receive {:codex_worker_update, "issue-host", ^said}

      :ok = HostRun.notify_end("run-back", {:ended, "lost", "The runner is gone"})
      assert Task.await(task) == {:error, {:host_run_ended, "lost", "The runner is gone"}}
    end

    test "that ended while Symphony started, its end decided with no task waiting, ends the wait at once" do
      keep_spec("run-ended")
      [kept] = HostRun.kept()
      :ok = RunStore.delete_run_spec("run-ended")

      assert HostRun.resume(kept, nil) == :ok
    end

    test "takes the wait over from the task of the orchestrator before it, once that task is gone" do
      keep_spec("run-over")
      [kept] = HostRun.kept()
      test = self()

      before =
        spawn(fn ->
          {:ok, _owner} = Registry.register(HostRun, "run-over", nil)
          send(test, :waiting)
          receive do: (:stop -> :ok)
        end)

      assert_receive :waiting
      task = Task.async(fn -> HostRun.resume(kept, nil) end)
      refute Task.yield(task, 50)

      send(before, :stop)
      eventually(fn -> Registry.lookup(HostRun, "run-over") == [{task.pid, nil}] end)
      :ok = HostRun.notify_end("run-over", :decided)
      assert Task.await(task) == :ok
    end

    test "taken back while its runner starts fails that step when the runner never calls Symphony within the wait" do
      keep_spec("run-starting")
      step = %{run_id: "run-starting", step: "Start the runner", state: "running", started_at: "t1"}
      {:ok, _event} = TicketEvents.record("default", @issue.id, "run.setup_step", step, run_id: "run-starting")
      [kept] = HostRun.kept()
      recipient = self()
      task = Task.async(fn -> HostRun.resume(kept, recipient, runner_connect_timeout_ms: 20) end)

      assert_receive {:host_run_setup, "issue-host", "run-starting", %{phase: "setting_up"}}, 1_000
      :ok = HostRun.notify_end("run-starting", {:ended, "lost", "Start the runner failed"})
      assert {:error, {:host_run_ended, "lost", _error}} = Task.await(task)
    end
  end

  describe "the step a run on a host waits at" do
    @request %{
      title: "Pick the export format",
      question: "Should the export write CSV or a spreadsheet file?",
      why: "The ticket names both formats. Only you can say which one it wants.",
      if_unanswered: "The ticket stays paused on its code step.",
      recommendation_reason: "CSV opens everywhere.",
      options: [%{label: "CSV", effect: "The run writes CSV.", recommended: true}, %{label: "Spreadsheet", effect: "The run writes a spreadsheet file."}]
    }

    defp ask!(run_id) do
      {:ok, question} = Questions.ask({:ticket, "default", "issue-host"}, @request, asked_by: %{kind: :run, name: "The run", run_id: run_id}, step: "code")
      question
    end

    test "is the step of the question it asked while the question is open" do
      question = ask!("run-host-q")

      assert HostRun.waiting_step("default", "issue-host", "run-host-q") ==
               %{id: "code", title: "Pick the export format", mode: "delegated", started_at: nil, waiting: "answer", question_id: question.id}

      {:ok, _answered} = Questions.answer({:ticket, "default", "issue-host"}, question.id, "CSV")
      assert HostRun.waiting_step("default", "issue-host", "run-host-q") == nil
    end

    test "is none for a question another run asked, and for a run with no id" do
      ask!("run-host-earlier")

      assert HostRun.waiting_step("default", "issue-host", "run-host-q") == nil
      assert HostRun.waiting_step("default", "issue-host", nil) == nil
    end
  end
end
