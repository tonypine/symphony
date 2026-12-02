defmodule SymphonyElixir.OrchestratorPollerTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.{Orchestrator, RunStore, TicketObservation}

  # The tickets of this module, apart from the records other tests leave in the shared store: dispatch
  # reads every record of the repos it is given.
  # A repo is polled again `linear.reconcile_interval_ms` after its last poll: five minutes by default.
  @interval 300_000

  @prefix "poller-#{System.unique_integer([:positive])}"

  defp own(dispatchable) do
    for %{id: @prefix <> _rest} = issue <- dispatchable, do: {issue.identifier, issue.repo_key}
  end

  setup do
    Enum.each(~w(1 web api), &RunStore.delete_ticket_state("#{@prefix}-#{&1}"))
  end

  # The records an earlier poll filed for `issues`, each under its repo.
  defp filed!(issues), do: Enum.each(issues, fn {repo_key, issue} -> {:ok, _outcome} = observe(repo_key, issue) end)

  defp observe(repo_key, issue), do: TicketObservation.observe(repo_key, issue, identity: :linear)

  test "a poll result writes each polled ticket's record, and an identical poll writes nothing" do
    repo_key = "observed-#{System.unique_integer([:positive])}"
    repos = [%{name: repo_key, team: "ACME", labels: []}]

    issue = %Issue{
      id: "#{repo_key}-issue",
      identifier: "ACME-71",
      title: "Observed by the poll",
      state: "In Progress",
      labels: ["backend"],
      priority: 1,
      assignee_id: "user-1",
      url: "https://linear.app/acme/issue/ACME-71",
      updated_at: ~U[2026-10-29 09:00:00Z]
    }

    state = %Orchestrator.State{poll_interval_ms: 100}

    assert {:ok, %{dispatchable: [%{identifier: "ACME-71"}]}, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fn _repo -> {:ok, [issue]} end, 0)

    record = RunStore.get_ticket_state(issue.id)

    assert Map.take(record, [:issue_identifier, :phase, :title, :labels, :priority, :assignee, :url, :source_updated_at]) == %{
             issue_identifier: "ACME-71",
             phase: "In Progress",
             title: "Observed by the poll",
             labels: ["backend"],
             priority: 1,
             assignee: "user-1",
             url: "https://linear.app/acme/issue/ACME-71",
             source_updated_at: ~U[2026-10-29 09:00:00Z]
           }

    assert {:ok, _buckets, _state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fn _repo -> {:ok, [issue]} end, 100)

    assert RunStore.get_ticket_state(issue.id) == record
  end

  test "every repo is due at boot, polled in config order; a ticket both repos return belongs to the one that filed it" do
    repos = [
      %{name: "web", team: "ACME", labels: ["web"]},
      %{name: "api", team: "ACME", labels: ["api"]}
    ]

    issue = %Issue{id: "#{@prefix}-1", identifier: "ACME-1", title: "Shared", state: "Todo"}

    fetcher = fn
      %{name: "web"} ->
        send(self(), {:polled, "web"})
        {:ok, [issue]}

      %{name: "api"} ->
        send(self(), {:polled, "api"})
        {:ok, [issue]}
    end

    state = %Orchestrator.State{poll_interval_ms: 100}

    assert {:ok, %{dispatchable: [], conflicts: []}, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 0)

    assert_receive {:polled, "web"}
    refute_receive {:polled, "api"}, 10
    assert state.repo_poll_due_at_ms == %{"web" => @interval, "api" => 0}
    assert Map.has_key?(state.repo_poll_cache, "web")
    refute Map.has_key?(state.repo_poll_cache, "api")

    assert {:ok, %{dispatchable: dispatchable, conflicts: []}, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 0)

    assert_receive {:polled, "api"}
    # api's next poll is on its stagger slot, half an interval after web's.
    assert state.repo_poll_due_at_ms == %{"web" => @interval, "api" => @interval + 50}
    # web's poll filed the ticket, so it dispatches under web; api's poll takes nothing for it.
    assert own(dispatchable) == [{"ACME-1", "web"}]
    assert %{repo_key: "web"} = RunStore.get_ticket_state(issue.id)
    assert state.conflicts == %{}
  end

  test "the boot polls warm every repo cache back to back and dispatch unique issues with repo metadata" do
    repos = [
      %{name: "web", team: "ACME", labels: ["web"]},
      %{name: "api", team: "ACME", labels: ["api"]}
    ]

    web_issue = %Issue{id: "#{@prefix}-web", identifier: "ACME-WEB", title: "Web", state: "Todo"}
    api_issue = %Issue{id: "#{@prefix}-api", identifier: "ACME-API", title: "API", state: "Todo"}

    fetcher = fn
      %{name: "web"} -> {:ok, [web_issue]}
      %{name: "api"} -> {:ok, [api_issue]}
    end

    state = %Orchestrator.State{poll_interval_ms: 100}

    assert {:ok, %{dispatchable: [], conflicts: []}, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 0)

    assert {:ok, %{dispatchable: dispatchable, conflicts: []}, _state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 0)

    assert own(dispatchable) == [
             {"ACME-API", "api"},
             {"ACME-WEB", "web"}
           ]
  end

  test "a failed poll of a warmed repo still dispatches from the records" do
    repos = [
      %{name: "web", team: "ACME", labels: ["web"]},
      %{name: "api", team: "ACME", labels: ["api"]}
    ]

    web_issue = %Issue{id: "#{@prefix}-web", identifier: "ACME-WEB", title: "Web", state: "Todo"}
    api_issue = %Issue{id: "#{@prefix}-api", identifier: "ACME-API", title: "API", state: "Todo"}
    filed!([{"web", web_issue}, {"api", api_issue}])

    fetcher = fn
      %{name: "api"} ->
        send(self(), {:polled, "api"})
        {:error, :linear_unavailable}
    end

    state = %Orchestrator.State{
      poll_interval_ms: 100,
      repo_poll_due_at_ms: %{"web" => 100, "api" => 50},
      repo_poll_cache: %{
        "web" => %{issues: [web_issue], fetched_at_ms: 0},
        "api" => %{issues: [api_issue], fetched_at_ms: 0}
      }
    }

    assert {:ok, %{dispatchable: dispatchable, conflicts: []}, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 50)

    assert_receive {:polled, "api"}

    assert own(dispatchable) == [
             {"ACME-API", "api"},
             {"ACME-WEB", "web"}
           ]

    assert state.repo_poll_due_at_ms["api"] == 150
  end

  test "cold poll failures eventually stop starving warmed repos" do
    repos = [
      %{name: "web", team: "ACME", labels: ["web"]},
      %{name: "api", team: "ACME", labels: ["api"]}
    ]

    web_issue = %Issue{id: "#{@prefix}-web", identifier: "ACME-WEB", title: "Web", state: "Todo"}

    fetcher = fn
      %{name: "web"} ->
        {:ok, [web_issue]}

      %{name: "api"} ->
        {:error, :linear_unavailable}
    end

    state = %Orchestrator.State{poll_interval_ms: 100}

    assert {:ok, %{dispatchable: [], conflicts: []}, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 0)

    assert {:error, :linear_unavailable, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 50)

    assert {:ok, %{dispatchable: [], conflicts: []}, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 100)

    assert {:error, :linear_unavailable, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 150)

    assert {:ok, %{dispatchable: [], conflicts: []}, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 200)

    assert {:ok, %{dispatchable: dispatchable, conflicts: []}, state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 250)

    assert own(dispatchable) == [{"ACME-WEB", "web"}]
    assert state.repo_poll_cache["api"].issues == []
    assert state.repo_poll_due_at_ms["api"] == 350
  end

  test "a poll cycle with no due repo dispatches from the records without fetching" do
    repos = [
      %{name: "web", team: "ACME", labels: ["web"]},
      %{name: "api", team: "ACME", labels: ["api"]}
    ]

    web_issue = %Issue{id: "#{@prefix}-web", identifier: "ACME-WEB", title: "Web", state: "Todo"}
    api_issue = %Issue{id: "#{@prefix}-api", identifier: "ACME-API", title: "API", state: "Todo"}
    filed!([{"web", web_issue}, {"api", api_issue}])

    fetcher = fn repo ->
      send(self(), {:unexpected_poll, repo.name})
      {:error, :polled_too_early}
    end

    state = %Orchestrator.State{
      poll_interval_ms: 100,
      repo_poll_due_at_ms: %{"web" => 100, "api" => 150},
      repo_poll_cache: %{
        "web" => %{issues: [web_issue], fetched_at_ms: 0},
        "api" => %{issues: [api_issue], fetched_at_ms: 0}
      }
    }

    assert {:ok, %{dispatchable: dispatchable, conflicts: []}, returned_state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 75)

    refute_receive {:unexpected_poll, _repo_name}, 10

    assert returned_state.repo_poll_due_at_ms == state.repo_poll_due_at_ms

    assert own(dispatchable) == [
             {"ACME-API", "api"},
             {"ACME-WEB", "web"}
           ]
  end

  describe "a repo Symphony's own move forces due" do
    @repos [%{name: "web", team: "ACME", labels: ["web"]}, %{name: "api", team: "ACME", labels: ["api"]}]

    defp polling_fetcher do
      test_pid = self()

      fn repo ->
        send(test_pid, {:polled, repo.name})
        {:ok, []}
      end
    end

    defp poll(state, now_ms), do: Orchestrator.poll_candidate_issue_buckets_for_test(state, @repos, polling_fetcher(), now_ms)
    defp force(state, repo_key, now_ms), do: Orchestrator.force_repo_due_for_test(state, repo_key, now_ms)
    defp answer(state, repo_result, now_ms), do: Orchestrator.apply_repo_poll_result_for_test(state, @repos, repo_result, now_ms)

    defp warmed_state do
      state = %Orchestrator.State{poll_interval_ms: 10_000}
      {:ok, _buckets, state} = poll(state, 0)
      {:ok, _buckets, state} = poll(state, 0)
      assert_received {:polled, "web"}
      assert_received {:polled, "api"}
      assert state.repo_poll_due_at_ms == %{"web" => @interval, "api" => @interval + 5_000}
      state
    end

    test "is polled on the next tick regardless of its stagger, ahead of a repo already due" do
      state = warmed_state()

      assert {{:poll_at, 6_000}, state} = force(state, "api", 6_000)
      assert state.repo_poll_due_at_ms["api"] == 6_000

      assert {:ok, _buckets, state} = poll(state, 6_010)
      assert_received {:polled, "api"}
      refute_received {:polled, "web"}
      assert state.repo_poll_due_at_ms == %{"web" => @interval, "api" => @interval + 6_010}

      # web is due at its own time and api forced again at once: the forced repo goes first.
      assert {{:poll_at, 300_500}, state} = force(state, "api", 300_500)
      assert {:ok, _buckets, state} = poll(state, 300_500)
      assert_received {:polled, "api"}
      refute_received {:polled, "web"}

      assert {:ok, _buckets, _state} = poll(state, 300_510)
      assert_received {:polled, "web"}
    end

    test "three requests within two seconds poll it once; one after the window polls it again" do
      state = warmed_state()

      assert {{:poll_at, 6_000}, state} = force(state, "web", 6_000)
      assert {:coalesced, state} = force(state, "web", 6_500)
      assert {:coalesced, state} = force(state, "web", 7_999)

      assert {:ok, _buckets, state} = poll(state, 8_000)
      assert_received {:polled, "web"}

      assert {:ok, _buckets, state} = poll(state, 8_010)
      refute_received {:polled, _repo}

      assert {{:poll_at, 8_000}, state} = force(state, "web", 8_000)
      assert {:ok, _buckets, _state} = poll(state, 8_020)
      assert_received {:polled, "web"}
    end

    test "a move after the forced poll started, inside the window, is polled once more at the window's end" do
      state = warmed_state()

      assert {{:poll_at, 6_000}, state} = force(state, "web", 6_000)
      assert {:ok, _buckets, state} = poll(state, 6_010)
      assert_received {:polled, "web"}

      # The poll that took web may have read Linear before this move: it is kept, due at 8_000.
      assert {{:poll_at, 8_000}, state} = force(state, "web", 6_500)
      assert {:ok, _buckets, state} = answer(state, {"web", {:ok, []}}, 6_010)
      assert state.repo_poll_due_at_ms["web"] == 8_000

      # Later moves in the window share that poll, and nothing polls web before it is due.
      assert {:coalesced, state} = force(state, "web", 7_000)
      assert {:ok, _buckets, state} = poll(state, 7_999)
      refute_received {:polled, _repo}

      assert {:ok, _buckets, state} = poll(state, 8_000)
      assert_received {:polled, "web"}
      assert state.repo_poll_due_at_ms["web"] == @interval + 8_000

      assert {:ok, _buckets, _state} = poll(state, 8_010)
      refute_received {:polled, _repo}
    end

    test "a forcing that lands while the repo's poll is in flight keeps it due after that poll" do
      state = warmed_state()

      # The poll task took web when it was due; the move lands before its answer.
      assert {:ok, _buckets, state} = poll(state, @interval)
      assert_received {:polled, "web"}
      assert {{:poll_at, 300_005}, state} = force(state, "web", 300_005)

      assert {:ok, _buckets, state} = answer(state, {"web", {:ok, []}}, @interval)
      assert state.repo_poll_due_at_ms["web"] == 300_005

      assert {:ok, _buckets, state} = poll(state, 300_010)
      assert_received {:polled, "web"}
      assert state.repo_poll_due_at_ms["web"] == @interval + 300_010
    end

    test "the timed cadence is unchanged without a forcing, and a forcing of a repo no longer configured is dropped" do
      state = warmed_state()

      assert {{:poll_at, 6_000}, state} = force(state, "gone", 6_000)
      assert {{:poll_at, 6_000}, ^state} = force(state, nil, 6_000)

      assert {:ok, _buckets, state} = poll(state, @interval - 1)
      refute_received {:polled, _repo}
      assert state.repo_poll_due_at_ms == %{"web" => @interval, "api" => @interval + 5_000}
      assert state.repo_poll_forced == MapSet.new()
      assert state.repo_poll_forced_at_ms == %{}

      assert {:ok, _buckets, _state} = poll(state, @interval)
      assert_received {:polled, "web"}
      refute_received {:polled, "api"}
    end

    test "a refresh request for a repo forces it due and schedules the tick at once; one with no repo asks for a poll" do
      state = %Orchestrator.State{poll_interval_ms: 10_000}

      assert {:noreply, state} = Orchestrator.handle_cast({:request_refresh, "web", :now}, state)
      assert_receive {:tick, tick_token}
      assert state.tick_token == tick_token
      assert MapSet.member?(state.repo_poll_forced, "web")

      # Its poll has not started yet, so it answers this request too: no second tick is scheduled.
      assert {:noreply, ^state} = Orchestrator.handle_cast({:request_refresh, "web", :now}, state)

      fresh = %Orchestrator.State{poll_interval_ms: 10_000}
      assert {:noreply, state} = Orchestrator.handle_cast({:request_refresh, nil, :now}, fresh)
      assert_receive {:tick, tick_token}
      assert state.tick_token == tick_token
      assert state.repo_poll_forced == MapSet.new()
    end

    test "a refresh request after the forced poll started schedules the tick for the window's end" do
      now_ms = System.monotonic_time(:millisecond)

      polled = %Orchestrator.State{
        poll_interval_ms: 10_000,
        repo_poll_due_at_ms: %{"web" => now_ms + 10_000},
        repo_poll_forced_at_ms: %{"web" => now_ms}
      }

      assert {:noreply, state} = Orchestrator.handle_cast({:request_refresh, "web", :now}, polled)
      assert MapSet.member?(state.repo_poll_forced, "web")
      assert state.repo_poll_due_at_ms["web"] == now_ms + 2_000
      assert state.next_poll_due_at_ms in (now_ms + 2_000)..(now_ms + 3_000)
      refute_receive {:tick, _tick_token}, 50

      # A poll in flight schedules the earliest due repo when it finishes: no tick is scheduled now.
      polling = %{polled | poll_check_in_progress: true}
      assert {:noreply, in_flight} = Orchestrator.handle_cast({:request_refresh, "web", :now}, polling)
      assert in_flight.tick_token == nil
      assert in_flight.repo_poll_due_at_ms["web"] == now_ms + 2_000
    end
  end
end

defmodule SymphonyElixir.OrchestratorReconcilePollTest do
  # Writes symphony.yml's `dispatch.source`, which every test reads: not async.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.TicketObservation

  @minute 60_000

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    TicketObservation.reset()
    on_exit(&TicketObservation.reset/0)
    :ok
  end

  defp append_symphony_yml!(yaml) do
    File.write!(Workflow.symphony_file_path(), File.read!(Workflow.symphony_file_path()) <> yaml)
    Cache.clear()
  end

  defp repos, do: [%{name: "web", team: "ACME", labels: ["web"]}, %{name: "api", team: "ACME", labels: ["api"]}]

  # Runs a poll cycle every `issues.poll_interval_ms` from 0 up to (not including) `until_ms`, after
  # the boot's back-to-back first poll of each repo, and returns the repos each cycle read Linear
  # for, in order, with the state left.
  defp cycles(state, until_ms) do
    test_pid = self()

    fetcher = fn %{name: name} ->
      send(test_pid, {:polled, name})
      {:ok, [%Issue{id: "#{name}-1", identifier: "ACME-#{name}", title: name, state: "Todo", updated_at: ~U[2026-10-29 09:00:00Z]}]}
    end

    state =
      Enum.reduce(Enum.concat(List.duplicate(0, length(repos()) - 1), 0..(until_ms - 1)//state.poll_interval_ms), state, fn now_ms, state ->
        {:ok, _buckets, state} = Orchestrator.poll_candidate_issue_buckets_for_test(state, repos(), fetcher, now_ms)
        state
      end)

    {polled_names([]), state}
  end

  defp polled_names(names) do
    receive do
      {:polled, name} -> polled_names([name | names])
    after
      0 -> Enum.reverse(names)
    end
  end

  # Waits for the reconcile's follow-ups started under the app's task supervisor.
  defp settle do
    for pid <- Task.Supervisor.children(SymphonyElixir.TaskSupervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end

    :ok
  end

  test "each repo is polled every linear.reconcile_interval_ms, after the usual stagger: three reads per repo in fifteen minutes" do
    {polled, state} = cycles(%Orchestrator.State{poll_interval_ms: 30_000}, 15 * @minute)
    settle()

    # Each repo's first poll is spread over `issues.poll_interval_ms`; each one after is five minutes on.
    assert polled == ["web", "api", "web", "api", "web", "api"]
    assert state.repo_poll_due_at_ms == %{"web" => 15 * @minute, "api" => 15 * @minute + 30_000}

    # The poll ran, and filed the new tickets it read.
    assert %{last_run_at: %DateTime{}} = TicketObservation.summary().reconcile
  end

  test "the interval follows linear.reconcile_interval_ms" do
    append_symphony_yml!("linear:\n  reconcile_interval_ms: 60000\n")

    {polled, state} = cycles(%Orchestrator.State{poll_interval_ms: 30_000}, 3 * @minute)
    settle()

    assert Enum.frequencies(polled) == %{"web" => 3, "api" => 3}
    assert state.repo_poll_due_at_ms == %{"web" => 3 * @minute, "api" => 3 * @minute + 30_000}
  end

  test "a failed poll is tried again after issues.poll_interval_ms" do
    state = %Orchestrator.State{poll_interval_ms: 30_000}

    failing = fn _repo -> {:error, :linear_unavailable} end
    result = Orchestrator.poll_candidate_issue_buckets_for_test(state, [hd(repos())], failing, 0)
    assert {:error, :linear_unavailable, state} = result

    assert state.repo_poll_due_at_ms == %{"web" => 30_000}
  end
end
