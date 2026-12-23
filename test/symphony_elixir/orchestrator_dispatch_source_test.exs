defmodule SymphonyElixir.OrchestratorDispatchSourceTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.{QualityGate, TicketObservation, TicketState}
  alias SymphonyElixirWeb.ObservabilityPubSub

  defmodule PassProvider do
    @behaviour SymphonyElixir.QualityGate.Provider

    @impl true
    def score(_issue, _settings), do: {:ok, %{score: 9, reason: "clear"}}
  end

  defmodule NoScoreProvider do
    @behaviour SymphonyElixir.QualityGate.Provider

    @impl true
    def score(issue, _settings), do: raise("scored #{issue.identifier} again")
  end

  defmodule LinearDown do
    def fetch_candidate_issues_for_repo(_repo), do: {:error, :linear_down}
  end

  @linear_at ~U[2026-10-29 09:00:00Z]

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    repo_key = "source-#{System.unique_integer([:positive])}"
    %{repo_key: repo_key, repos: [%{name: repo_key, team: "ACME", labels: []}]}
  end

  defp issue(repo_key, n, attrs \\ []) do
    struct!(
      %Issue{
        id: "#{repo_key}-#{n}",
        identifier: "ACME-#{n}",
        title: "Ticket #{n}",
        state: "Todo",
        priority: 1,
        assignee_id: "user-2",
        url: "https://linear.app/acme/issue/ACME-#{n}",
        updated_at: @linear_at
      },
      attrs
    )
  end

  # A change Symphony writes to a held ticket's record (a move, a run's transition): the record is
  # where a filed ticket's state lives, so a Linear change never makes one.
  defp change_record!(issue_id, attrs), do: :ok = RunStore.update_ticket_state(issue_id, attrs)

  defp fetcher(issues) do
    fn repo ->
      send(self(), {:polled, repo.name})
      {:ok, issues}
    end
  end

  defp cycle(state, repos, issues, now_ms) do
    assert {:ok, buckets, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher(issues), now_ms)

    {buckets, state}
  end

  defp identifiers(issues), do: Enum.map(issues, & &1.identifier)

  defp orchestrator_state do
    %Orchestrator.State{
      poll_interval_ms: 100,
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }
  end

  describe "dispatch from the records" do
    test "a ticket only the record has is dispatched, and one only the poll cache has is not", ctx do
      {_buckets, state} = cycle(orchestrator_state(), ctx.repos, [issue(ctx.repo_key, 1), issue(ctx.repo_key, 2)], 0)
      assert_receive {:polled, _repo}

      # The poll cache keeps ACME-2, whose record is gone; ACME-3 reaches only the record.
      :ok = RunStore.delete_ticket_state("#{ctx.repo_key}-2")
      {:ok, :updated} = observe_existing(ctx.repo_key, issue(ctx.repo_key, 3), source: :watcher)

      {%{dispatchable: dispatchable}, state} = capture_cycle(state, ctx.repos, 50)
      refute_receive {:polled, _repo}
      assert identifiers(dispatchable) == ["ACME-1", "ACME-3"]

      # The gates run unchanged on the rebuilt issue: Todo, assigned, Urgent and unblocked dispatches.
      only_record = Enum.find(dispatchable, &(&1.identifier == "ACME-3"))
      assert %Issue{state: "Todo", priority: 1, assignee_id: "user-2", repo_key: repo_key} = only_record
      assert repo_key == ctx.repo_key
      assert Orchestrator.should_dispatch_issue_for_test(only_record, state)
    end

    test "a dependency stored on the record holds the ticket before its repo's next poll, with no pause", ctx do
      upstream = issue(ctx.repo_key, 9, state: "In Progress")
      {_buckets, state} = cycle(orchestrator_state(), ctx.repos, [issue(ctx.repo_key, 1), upstream], 0)
      :ok = RunStore.add_dependency("#{ctx.repo_key}-1", upstream.id, :done)

      # The next cycle reads the records: the ticket is a candidate, held by the dependency gate
      # from its record alone, and nothing pauses it.
      {%{dispatchable: dispatchable}, state} = capture_cycle(state, ctx.repos, 50)
      rebuilt = Enum.find(dispatchable, &(&1.identifier == "ACME-1"))
      assert %Issue{} = rebuilt
      refute SymphonyElixir.Pauses.paused?({:ticket, ctx.repo_key, rebuilt.id})
      refute Orchestrator.should_dispatch_issue_for_test(rebuilt, state)

      # The ticket it depends on is done: the same record starts.
      :ok = RunStore.update_ticket_state(upstream.id, %{phase: "Done"})
      assert Orchestrator.should_dispatch_issue_for_test(rebuilt, state)
    end

    test "nothing dispatches before every cache is warm, and a repo whose records can't be read gives none", ctx do
      cold_key = "#{ctx.repo_key}-cold"
      {:ok, :updated} = observe_existing(cold_key, issue(cold_key, 4), source: :watcher)
      repos = ctx.repos ++ [%{name: cold_key, team: "ACME", labels: ["api"]}]

      # Only the first repo is due; the second's cache is cold, so after a start nothing dispatches
      # until each repo's first poll has refreshed its records.
      {%{dispatchable: []}, _state} = cycle(orchestrator_state(), repos, [issue(ctx.repo_key, 1)], 0)

      # A blank repo key is one the store refuses: its cache is warm, its records give no candidate.
      blank = [%{name: " ", team: "ACME", labels: []}]
      {{%{dispatchable: []}, state}, _log} = with_log(fn -> cycle(orchestrator_state(), blank, [issue("blank", 5)], 0) end)
      {%{dispatchable: []}, _state} = capture_cycle(state, blank, 50)
    end

    test "a ticket the poll cache also has keeps what only the poll reads, under the record's fields", ctx do
      comments = [%{author: "Tony", body: "Also cover the retry", created_at: @linear_at}]

      polled =
        issue(ctx.repo_key, 1,
          description: "Dispatch from the record",
          comments: comments,
          team: %{key: "ACME", name: "Acme"},
          project: %{id: "project-1", name: "Reads"},
          branch_name: "acme-1-dispatch"
        )

      {_buckets, state} = cycle(orchestrator_state(), ctx.repos, [polled], 0)

      # Symphony raises its priority: the record has the new priority, the cache the text it read.
      change_record!(polled.id, %{priority: 2, source_updated_at: DateTime.add(@linear_at, 60)})

      {%{dispatchable: [rebuilt]}, _state} = capture_cycle(state, ctx.repos, 50)

      assert %Issue{priority: 2, description: "Dispatch from the record", comments: ^comments, branch_name: "acme-1-dispatch"} = rebuilt
      assert {rebuilt.team, rebuilt.project.id} == {polled.team, polled.project.id}
      # The text comes with the `updatedAt` it was read at, which the quality gate keys a verdict on.
      assert rebuilt.updated_at == @linear_at
    end

    test "with the quality gate on, a verdict stays current while the record moves on", ctx do
      # The stub providers never call out; the gate only needs a key to be configured.
      System.put_env("ANTHROPIC_API_KEY", "test-anthropic-key")
      on_exit(fn -> System.delete_env("ANTHROPIC_API_KEY") end)
      config = %Schema.QualityGate{enabled: true, min_score: 6}
      polled = issue(ctx.repo_key, 1, description: "Dispatch from the record", comments: [%{author: "Tony", body: "Also the retry", created_at: @linear_at}])
      {_buckets, state} = cycle(orchestrator_state(), ctx.repos, [polled], 0)

      score = fn -> QualityGate.evaluate([polled], config, %{}, provider_module: PassProvider) end
      {%{passed: [_polled], cache: cache}, _log} = with_log(score)
      assert %{passed?: true} = cache[polled.id]

      # The record moves on after the gate scored the text; the text did not change, so neither does the verdict.
      change_record!(polled.id, %{priority: 2, source_updated_at: DateTime.add(@linear_at, 60)})
      {%{dispatchable: [rebuilt]}, _state} = capture_cycle(state, ctx.repos, 50)

      assert %{passed: [^rebuilt], cache: ^cache} =
               QualityGate.evaluate([rebuilt], config, cache, provider_module: NoScoreProvider)
    end

    test "a ticket only the record has is a candidate with its record's text", ctx do
      {_buckets, state} = cycle(orchestrator_state(), ctx.repos, [issue(ctx.repo_key, 1)], 0)
      only_record = issue(ctx.repo_key, 3, description: "Filed while the poll was away")
      {:ok, :updated} = observe_existing(ctx.repo_key, only_record, source: :watcher)

      {%{dispatchable: dispatchable}, _state} = capture_cycle(state, ctx.repos, 50)
      assert identifiers(dispatchable) == ["ACME-1", "ACME-3"]
      assert %Issue{description: "Filed while the poll was away"} = Enum.find(dispatchable, &(&1.identifier == "ACME-3"))
    end

    test "a record change outside the poll asks for a cycle of its repo at once", ctx do
      :ok = ObservabilityPubSub.subscribe_ticket_records()
      {_buckets, state} = cycle(orchestrator_state(), ctx.repos, [issue(ctx.repo_key, 1)], 0)

      # The poll's own writes are not announced: the cycle that made them dispatches from them.
      issue_id = "#{ctx.repo_key}-1"
      refute_received {:ticket_record, _repo_key, ^issue_id, :changed, _fields}

      # A ticket Symphony had not seen is filed outside the poll: the record announces it.
      changed = issue(ctx.repo_key, 2)
      new_id = changed.id
      {:ok, :updated} = observe_existing(ctx.repo_key, changed, source: :watcher)
      assert_receive {:ticket_record, repo_key, ^new_id, :changed, _fields} = message
      assert repo_key == ctx.repo_key

      state = %{state | poll_check_in_progress: false, next_poll_due_at_ms: nil}
      assert {:noreply, state} = Orchestrator.handle_info(message, state)
      assert MapSet.member?(state.repo_poll_forced, ctx.repo_key)
      assert_receive {:tick, token} when token == state.tick_token

      # The cycle the refresh runs polls the repo and dispatches from the records.
      {%{dispatchable: dispatchable}, _state} = cycle(state, ctx.repos, [issue(ctx.repo_key, 1), changed], 1)
      assert identifiers(dispatchable) == ["ACME-1", "ACME-2"]
      assert_receive {:polled, _repo}
    end
  end

  describe "the tick's reads of known tickets" do
    setup ctx do
      Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
      ctx
    end

    test "running, watched and stopped tickets come from their records, with no by-id read", ctx do
      comments = [%{author: "Tony", body: "Mind the retry", created_at: @linear_at}]
      running = issue(ctx.repo_key, 1, state: "In Progress", description: "What the run read", comments: comments)
      watched = issue(ctx.repo_key, 2, state: "Plan Review")
      stopped = issue(ctx.repo_key, 4)
      gone = issue(ctx.repo_key, 5, state: "In Progress")

      observe!(ctx.repo_key, [running, watched, stopped, gone], :poll)
      # Symphony raised the running ticket's priority; a watched one's record is marked removed.
      later = DateTime.add(@linear_at, 60)
      change_record!(running.id, %{priority: 2, source_updated_at: later})
      change_record!(gone.id, %{removed_at: later})

      state = %{
        orchestrator_state()
        | running: %{running.id => %{issue: running, identifier: running.identifier}},
          watching: %{watched.id => %{}, gone.id => %{}, "#{ctx.repo_key}-unknown" => %{}}
      }

      :ok = SymphonyElixir.Pauses.stop({:ticket, ctx.repo_key, stopped.id}, DateTime.utc_now())

      {result, _state} = Orchestrator.run_repo_poll_task_for_test(state, [], 0)
      refute_received {:memory_tracker_fetch_issue_states_by_ids, _ids}

      # The running ticket takes its record's fields over the text its run holds.
      assert {[running_id], {:ok, [refreshed]}} = {result.running_ids, result.running_result}
      assert running_id == running.id
      assert %Issue{state: "In Progress", priority: 2, description: "What the run read", comments: ^comments} = refreshed

      # A ticket no record observed is not judged this tick, as a failed read judges none; a removed
      # record reads as a ticket that is gone.
      assert Enum.sort(result.watching_ids) == Enum.sort([watched.id, gone.id])
      assert {:ok, [%Issue{identifier: "ACME-2", state: "Plan Review"}]} = result.watching_result
      refute Map.has_key?(result, :forced_ids)

      assert result.stopped_ids == [stopped.id]
      assert {:ok, [%Issue{identifier: "ACME-4", state: "Todo"}]} = result.stopped_result
    end

    test "a stop is honoured from the record: the ticket stays skipped while its record stays a candidate", ctx do
      stopped = issue(ctx.repo_key, 1)
      moved = issue(ctx.repo_key, 2)
      observe!(ctx.repo_key, [stopped, moved], :poll)
      change_record!(moved.id, %{phase: "Backlog", source_updated_at: DateTime.add(@linear_at, 60)})

      for issue <- [stopped, moved], do: :ok = SymphonyElixir.Pauses.stop({:ticket, ctx.repo_key, issue.id}, DateTime.utc_now())

      {result, state} = Orchestrator.run_repo_poll_task_for_test(orchestrator_state(), [], 0)
      refute_received {:memory_tracker_fetch_issue_states_by_ids, _ids}

      state = Orchestrator.apply_operator_stops_result_for_test(state, result.stopped_ids, result.stopped_result)

      # Still in Todo: the stop stays on its pause and keeps the ticket from dispatching.
      assert SymphonyElixir.Pauses.stopped?({:ticket, ctx.repo_key, stopped.id})
      refute Orchestrator.should_dispatch_issue_for_test(%{stopped | repo_key: ctx.repo_key}, state)
      # Moved out of the candidates: the stop has done its job and goes.
      refute SymphonyElixir.Pauses.stopped?({:ticket, ctx.repo_key, moved.id})
    end

    test "records the store can't read keep every ticket as it was", ctx do
      running = issue(ctx.repo_key, 1, state: "In Progress")
      state = %{orchestrator_state() | running: %{running.id => %{issue: running, identifier: running.identifier}}}

      {result, _state} = Orchestrator.run_repo_poll_task_for_test(state, [], 0, fn -> {:error, :store_down} end)
      assert {[_running_id], {:error, :store_down}} = {result.running_ids, result.running_result}
      refute_received {:memory_tracker_fetch_issue_states_by_ids, _ids}
    end

    test "a stopped or watched plan parent under review is taken from its record, with no by-id read", ctx do
      stopped = issue(ctx.repo_key, 2, state: "Plan Review", labels: ["plan"])
      watched = issue(ctx.repo_key, 3, state: "Plan Review", labels: ["plan"])
      observe!(ctx.repo_key, [stopped, watched], :poll)

      state = %{orchestrator_state() | watching: %{watched.id => %{}}}
      :ok = SymphonyElixir.Pauses.stop({:ticket, ctx.repo_key, stopped.id}, DateTime.utc_now())

      {result, _state} = Orchestrator.run_repo_poll_task_for_test(state, [], 0)
      refute_received {:memory_tracker_fetch_issue_states_by_ids, _ids}
      assert {:ok, [%Issue{identifier: "ACME-3", state: "Plan Review"}]} = result.watching_result
      assert {:ok, [%Issue{identifier: "ACME-2", state: "Plan Review"}]} = result.stopped_result
    end
  end

  describe "the holds a poll lifts" do
    # The build of these tests names no repository, so nothing is behind and every hold on a ticket the pass reads goes.
    defp hold!(repo_key, issue_id) do
      behind = %{commit: "d20a8a83123456789abcdef0123456789abcdef0", commits: [], total_commits: 0, files: [], branch: "main"}
      :ok = SymphonyElixir.InstructionsHold.hold(repo_key, %{id: issue_id, identifier: issue_id}, behind)
    end

    defp held?(repo_key, issue_id), do: SymphonyElixir.InstructionsHold.reasons(repo_key, issue_id) != []

    defp poll(ctx, polled, list_records \\ &RunStore.list_all_ticket_states/0) do
      Application.put_env(:symphony_elixir, :memory_tracker_issues, polled)
      with_log(fn -> Orchestrator.run_repo_poll_task_for_test(orchestrator_state(), ctx.repos, 0, list_records) end)
    end

    test "are those of every ticket dispatch reads: one only Symphony has, and one of Linear's no record is for yet", ctx do
      own = TicketState.new(ctx.repo_key, "own-#{ctx.repo_key}", %{issue_identifier: "SY-9", title: "Only here", phase: "Todo", observed_at: @linear_at})
      :ok = RunStore.put_ticket_state(own)
      new = issue(ctx.repo_key, 1, team: %{key: "ACME", name: "Acme"})
      for id <- [own.issue_id, new.id], do: hold!(ctx.repo_key, id)

      poll(ctx, [new])
      refute held?(ctx.repo_key, own.issue_id)
      refute held?(ctx.repo_key, new.id)
    end

    test "are those of the records' tickets while Linear can't be read", ctx do
      own = TicketState.new(ctx.repo_key, "own-#{ctx.repo_key}", %{issue_identifier: "SY-9", title: "Only here", phase: "Todo", observed_at: @linear_at})
      :ok = RunStore.put_ticket_state(own)
      hold!(ctx.repo_key, own.issue_id)

      write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "linear", tracker_assignee: nil)
      Application.put_env(:symphony_elixir, :linear_client_module, LinearDown)
      on_exit(fn -> Application.delete_env(:symphony_elixir, :linear_client_module) end)

      {{result, _state}, _log} = poll(ctx, [])
      assert {_repo_name, {:error, :linear_down}} = result.repo_result
      refute held?(ctx.repo_key, own.issue_id)
    end

    test "are the poll's tickets' alone while the records can't be read", ctx do
      own = TicketState.new(ctx.repo_key, "own-#{ctx.repo_key}", %{issue_identifier: "SY-9", title: "Only here", phase: "Todo", observed_at: @linear_at})
      :ok = RunStore.put_ticket_state(own)
      new = issue(ctx.repo_key, 1, team: %{key: "ACME", name: "Acme"})
      for id <- [own.issue_id, new.id], do: hold!(ctx.repo_key, id)

      poll(ctx, [new], fn -> {:error, :store_down} end)
      assert held?(ctx.repo_key, own.issue_id)
      refute held?(ctx.repo_key, new.id)
    end
  end

  describe "a Symphony ticket's Linear issue" do
    # SY-n, a Symphony ticket in `phase`, whose Linear issue is `linear`.
    defp symphony_ticket!(repo_key, n, linear, phase) do
      record = repo_key |> TicketState.new("sym-#{repo_key}-#{n}", %{issue_identifier: "SY-#{n}", phase: phase}) |> TicketState.observe(linear, @linear_at, :poll)
      :ok = RunStore.put_ticket_state(record)
    end

    test "is never a candidate, whatever its ticket's phase and whether a record was stored for it, and a Linear issue no ticket references still is", ctx do
      in_review = issue(ctx.repo_key, 5)
      done = issue(ctx.repo_key, 6)
      loose = issue(ctx.repo_key, 7)

      # An earlier read stored a record for ACME-6 of its own, before SY-6 held it.
      {:ok, :updated} = observe_existing(ctx.repo_key, done, source: :poll)
      symphony_ticket!(ctx.repo_key, 5, in_review, "Code Review")
      symphony_ticket!(ctx.repo_key, 6, done, "Done")

      {_buckets, state} = cycle(orchestrator_state(), ctx.repos, [in_review, done, loose], 0)
      {%{dispatchable: dispatchable}, state} = capture_cycle(state, ctx.repos, 50)

      # ACME-7, which no Symphony ticket references, is a candidate; SY-5 is one under its own
      # identifier, and neither Linear issue is. The poll filed no record for ACME-5.
      assert identifiers(dispatchable) == ["ACME-7", "SY-5"]
      refute Enum.any?(dispatchable, &(&1.id in [in_review.id, done.id]))
      assert RunStore.get_ticket_state(in_review.id) == nil

      # The dispatch pass walks the candidates alone: neither Linear issue waits for a slot or is skipped.
      dispatched = Orchestrator.dispatch_chosen_issues_for_test(dispatchable, %{state | max_concurrent_agents: 0})
      walked = Map.keys(dispatched.running) ++ Map.keys(dispatched.slot_waiting) ++ Map.keys(dispatched.dispatch_skipped)
      refute Enum.any?(walked, &(&1 in [in_review.id, done.id]))

      # Read from the records, the stored record is no ticket: a tick or a retry that reads it finds nothing.
      {result, _state} = Orchestrator.run_repo_poll_task_for_test(%{state | running: %{done.id => %{issue: done, identifier: done.identifier}}}, [], 0)
      assert {[], {:ok, []}} = {result.running_ids, result.running_result}
    end
  end

  describe "the revalidation before a start" do
    setup ctx do
      Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
      ctx
    end

    test "a candidate whose record still says the same starts with the candidate's text, without a Linear read", ctx do
      polled = issue(ctx.repo_key, 1, description: "Dispatch from the record", comments: [%{author: "Tony", body: "Also the retry", created_at: @linear_at}])
      {_buckets, state} = cycle(orchestrator_state(), ctx.repos, [polled], 0)
      {%{dispatchable: [candidate]}, _state} = capture_cycle(state, ctx.repos, 50)

      # Symphony raised its priority after the cycle: same phase, newer record, so it starts with it.
      change_record!(polled.id, %{priority: 2, source_updated_at: DateTime.add(@linear_at, 60)})

      assert {:ok, started} = Orchestrator.revalidate_issue_from_record_for_test(candidate, ctx.repo_key)
      assert %Issue{priority: 2, description: "Dispatch from the record", comments: comments, repo_key: repo_key} = started
      assert {comments, repo_key} == {polled.comments, ctx.repo_key}
      refute_received {:memory_tracker_fetch_issue_states_by_ids, _ids}
    end

    test "a candidate whose record moved since the cycle began is not started, with the stale-dispatch skip", ctx do
      {_buckets, state} = cycle(orchestrator_state(), ctx.repos, [issue(ctx.repo_key, 1)], 0)
      {%{dispatchable: [candidate]}, state} = capture_cycle(state, ctx.repos, 50)

      # A run moved it on: still an active state, but not the phase it was chosen in.
      change_record!(candidate.id, %{phase: "In Progress", source_updated_at: DateTime.add(@linear_at, 60)})

      assert {:skip, %Issue{state: "In Progress"}} = Orchestrator.revalidate_issue_from_record_for_test(candidate, ctx.repo_key)

      {state, log} = with_log(fn -> Orchestrator.dispatch_chosen_issues_for_test([candidate], state) end)
      assert log =~ "Skipping stale dispatch after issue refresh: issue_id=#{candidate.id}"
      assert state.running == %{}
      refute_received {:memory_tracker_fetch_issue_states_by_ids, _ids}
    end

    test "a record in the candidate's phase starts though Linear's updatedAt is newer than the record's", ctx do
      # Symphony's own move rewrote the ticket in Linear after the record last took Linear's time.
      candidate = issue(ctx.repo_key, 1, updated_at: DateTime.add(@linear_at, 60))
      {:ok, :updated} = observe_existing(ctx.repo_key, issue(ctx.repo_key, 1), source: :poll)
      assert {:ok, %Issue{id: id}} = Orchestrator.revalidate_issue_from_record_for_test(candidate, ctx.repo_key)
      assert id == candidate.id
    end

    test "a record the filter leaves out, or none, starts nothing", ctx do
      # Unassigned now, no record at all, or a store that refuses the read.
      observe!(ctx.repo_key, [issue(ctx.repo_key, 2, assignee_id: nil)], :poll)
      write_workflow_file!(Workflow.workflow_file_path(), tracker_assignee: "user-2")
      revalidate = &Orchestrator.revalidate_issue_from_record_for_test/2
      assert {:skip, :missing} = revalidate.(issue(ctx.repo_key, 2), ctx.repo_key)
      assert {:skip, :missing} = revalidate.(issue(ctx.repo_key, 3), ctx.repo_key)
      assert {:error, _reason} = ticket_records_unreadable(fn -> revalidate.(issue(ctx.repo_key, 4), ctx.repo_key) end)
    end

    test "a retry is judged from its record, with no read of Linear" do
      write_workflow_file!(Workflow.workflow_file_path(), quality_gate: %{enabled: false})
      repo_key = Config.repo_key!()
      pid = start_orchestrator!(:RetryOrchestrator)
      polled = issue(repo_key, "retry", state: "In Progress")
      {:ok, :updated} = observe_existing(repo_key, polled, source: :poll)

      # Linear says the ticket moved on, but the record still holds it In Progress.
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [%{polled | state: "Done", updated_at: DateTime.add(@linear_at, 60)}])

      # The retry fires through the orchestrator; no slot is free, so it waits for one after its read.
      token = make_ref()
      not_due = System.monotonic_time(:millisecond) + 3_600_000

      :sys.replace_state(pid, fn state ->
        retry = %{attempt: 1, retry_token: token, identifier: polled.identifier, repo_key: repo_key}

        %{
          state
          | max_concurrent_agents: 0,
            retry_attempts: %{polled.id => retry},
            claimed: MapSet.new([polled.id]),
            repo_poll_due_at_ms: %{repo_key => not_due}
        }
      end)

      send(pid, {:retry_issue, polled.id, token})
      polled_id = polled.id
      eventually(fn -> Map.has_key?(:sys.get_state(pid).slot_waiting, polled_id) end)
      refute_received {:memory_tracker_fetch_issue_states_by_ids, _ids}
      assert %{phase: "In Progress"} = RunStore.get_ticket_state(polled_id)

      # A run moved it to another active phase: the retry does not start.
      change_record!(polled_id, %{phase: "Rework", source_updated_at: DateTime.add(@linear_at, 120)})
      assert {:skip, %Issue{state: "Rework"}} = Orchestrator.revalidate_issue_from_record_for_test(polled, repo_key, true)
    end
  end

  describe "a start" do
    test "leaves every stored ticket's phase as its record holds it" do
      write_workflow_file!(Workflow.workflow_file_path(), quality_gate: %{enabled: false})
      repo_key = Config.repo_key!()
      held = issue(repo_key, "held", state: "Backlog")
      {:ok, :updated} = observe_existing(repo_key, held, source: :poll)

      # Linear says it moved on while Symphony was down.
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [%{held | state: "Done", updated_at: DateTime.add(@linear_at, 60)}])
      {:ok, pid} = Orchestrator.start_link(name: Module.concat(__MODULE__, :StartOrchestrator))

      on_exit(fn ->
        try do
          if Process.alive?(pid), do: GenServer.stop(pid)
        catch
          :exit, _reason -> :ok
        end
      end)

      eventually(fn ->
        state = :sys.get_state(pid)
        is_nil(state.repo_poll_task_ref) and not state.poll_check_in_progress and state.tracker_tasks == %{}
      end)

      assert %{phase: "Backlog", source_updated_at: @linear_at} = RunStore.get_ticket_state(held.id)
    end
  end

  defp observe!(repo_key, tickets, source) do
    for ticket <- tickets, do: {:ok, :updated} = observe_existing(repo_key, ticket, source: source)
  end

  # A cycle with no repo due.
  defp capture_cycle(state, repos, now_ms) do
    {result, _log} = with_log(fn -> cycle(state, repos, [], now_ms) end)
    result
  end

  # An orchestrator past its startup poll, which finds no ticket.
  defp start_orchestrator!(name) do
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [])
    {:ok, pid} = Orchestrator.start_link(name: Module.concat(__MODULE__, name))

    on_exit(fn ->
      try do
        if Process.alive?(pid), do: GenServer.stop(pid)
      catch
        :exit, _reason -> :ok
      end
    end)

    eventually(fn ->
      state = :sys.get_state(pid)
      is_nil(state.repo_poll_task_ref) and not state.poll_check_in_progress and state.tracker_tasks == %{}
    end)

    pid
  end
end
