defmodule SymphonyElixir.TicketSignalsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Dispatch.Candidates
  alias SymphonyElixir.{Orchestrator, Questions, TicketEvents, TicketSignals, TicketState}

  @repo_key "repo-a"

  setup do
    :ok = RunStore.clear()
  end

  # The sub-tickets of `identifier`, as the records that name it as parent give them.
  defp sub_tickets(identifier), do: TicketState.sub_tickets(RunStore.list_all_ticket_states(), identifier)

  test "records a signal as its event carrying the signal's name and details, and in no field of the record" do
    assert :ok = TicketSignals.record(@repo_key, "issue-1", "handoff", %{to: "Code Review"})

    assert [%{name: "handoff", details: %{to: "Code Review"}}] = ticket_signals("issue-1")
    refute Map.has_key?(RunStore.get_ticket_state("issue-1"), :signals)

    assert [%{type: "note", payload: %{signal: "handoff", signal_details: %{to: "Code Review"}}}] = RunStore.list_ticket_events("issue-1", [])
  end

  test "a signal's details are kept on its event as the JSON an event's payload is served as" do
    pid = self()
    details = %{at: ~U[2026-01-02 03:04:05Z], day: ~D[2026-01-02], pair: {:a, 1}, uri: URI.parse("https://x.test"), pid: pid, list: [{1, 2}]}
    assert :ok = TicketSignals.record(@repo_key, "issue-1", "brand_new", details)

    assert [%{payload: %{signal_details: kept}}] = RunStore.list_ticket_events("issue-1", [])
    assert kept.at == ~U[2026-01-02 03:04:05Z] and kept.day == ~D[2026-01-02]
    assert kept.pair == [:a, 1]
    assert kept.list == [[1, 2]]
    assert %{host: "x.test"} = kept.uri
    refute is_struct(kept.uri)
    assert kept.pid == inspect(pid)
    assert {:ok, _json} = Jason.encode(kept)

    assert [%{details: ^kept}] = ticket_signals("issue-1")
  end

  test "record_kept/4 records the signal as its event, and says whether the store kept it" do
    assert :ok = TicketSignals.record_kept(@repo_key, "issue-1", "ci_rerun", %{sha: "abc123", runs: [%{id: "1"}]})
    assert [%{name: "ci_rerun", details: %{sha: "abc123", runs: [%{id: "1"}]}}] = ticket_signals("issue-1")

    assert [%{type: "note", actor: %{kind: :machine}, payload: payload}] = RunStore.list_ticket_events("issue-1", [])
    assert payload == %{text: "Symphony reran the failed CI · sha abc123 (ci_rerun)", status: true, signal: "ci_rerun", signal_details: %{sha: "abc123", runs: [%{id: "1"}]}}

    # A signal that is a move is only its event here: no phase is written.
    assert :ok = TicketSignals.record_kept(@repo_key, "issue-2", "claim", %{from: "Todo", to: "In Progress"})
    assert [%{type: "phase.entered", payload: %{to: "In Progress", signal: "claim"}}] = RunStore.list_ticket_events("issue-2", [])
    assert RunStore.get_ticket_state("issue-2").phase == nil

    # No ticket to record it on: nothing is written.
    assert {:error, :no_ticket} = TicketSignals.record_kept(nil, "issue-3", "ci_rerun", %{sha: "abc123"})
    assert {:error, :no_ticket} = TicketSignals.record_kept(@repo_key, nil, "ci_rerun", %{sha: "abc123"})
    assert {:error, _reason} = TicketSignals.record_kept("", "issue-3", "ci_rerun", %{sha: "abc123"})
    assert RunStore.list_ticket_events("issue-3", []) == []

    # The event store refused it: not kept, and nothing is written.
    assert {:error, _reason} = TicketSignals.record_kept(@repo_key, "issue-4", "fix verdict", %{to: "Rework"})
    assert RunStore.list_ticket_events("issue-4", []) == []
    assert ticket_signals("issue-4") == []
  end

  test "a pending projection is marked and cleared on a record only; a ticket with no record or no repo key, or a store failure, writes none" do
    repo_key = Config.repo_key!()
    :ok = RunStore.put_ticket_state(TicketState.new(repo_key, "issue-projected"))

    assert :ok = TicketSignals.mark_projection(repo_key, "issue-projected", :phase, :boom)
    assert [%{type: :phase, error: ":boom"} = mark] = RunStore.get_ticket_state("issue-projected").pending_projection
    assert :ok = TicketSignals.clear_projection(repo_key, "issue-projected", mark)
    assert RunStore.get_ticket_state("issue-projected").pending_projection == []

    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = TicketSignals.clear_projection("", "issue-projected", mark) end)
    assert log =~ "Failed to clear a pending projection on issue_id=issue-projected"

    assert :ok = TicketSignals.mark_projection(repo_key, "issue-unknown", :phase, :boom)
    assert RunStore.get_ticket_state("issue-unknown") == nil
    assert :ok = TicketSignals.mark_projection(nil, "issue-projected", :phase, :boom)

    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = TicketSignals.mark_projection("", "issue-projected", :phase, :boom) end)
    assert log =~ "Failed to mark a pending projection on issue_id=issue-projected"
  end

  test "record_event/5 swallows an event the ledger refuses, logging it" do
    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = TicketSignals.record_event(@repo_key, "issue-1", "no.such.type", %{}) end)
    assert log =~ "Failed to record the no.such.type event on issue_id=issue-1"
  end

  test "records a signal with no details" do
    assert :ok = TicketSignals.record(@repo_key, "issue-1", "merge settled", %{})

    assert [%{name: "merge settled", details: %{}}] = ticket_signals("issue-1")

    assert [%{payload: payload}] = RunStore.list_ticket_events("issue-1", [])
    # An empty map, so an event without details is one recorded before signals carried theirs.
    assert payload.signal == "merge settled"
    assert payload.signal_details == %{}
  end

  test "records a verdict bound to the head it judged" do
    assert :ok = TicketSignals.record_verdict(@repo_key, "issue-1", "qa", "abc123", "pass")

    assert [%{kind: "qa", head_sha: "abc123", outcome: "pass"}] = ticket_verdicts("issue-1")
    refute Map.has_key?(RunStore.get_ticket_state("issue-1"), :verdicts)
  end

  test "records the details a verdict carries" do
    assert :ok = TicketSignals.record_verdict(@repo_key, "issue-1", "qa", "abc123", "blocked", %{reason: "no emulator", model: "claude-opus"})

    assert [%{outcome: "blocked", details: %{reason: "no emulator", model: "claude-opus"}}] = ticket_verdicts("issue-1")

    assert [%{type: "verdict.recorded", head_sha: "abc123", payload: %{kind: "qa", outcome: "blocked", head: "abc123", details: %{reason: "no emulator", model: "claude-opus"}}}] =
             RunStore.list_ticket_events("issue-1", [])
  end

  test "no-ops when the ticket carries no repo key" do
    assert :ok = TicketSignals.record(nil, "issue-1", "handoff", %{})
    assert :ok = TicketSignals.record(@repo_key, nil, "handoff", %{})
    assert :ok = TicketSignals.record_verdict(nil, "issue-1", "qa", nil, "pass")
    assert :ok = TicketSignals.record_verdict(@repo_key, nil, "qa", nil, "pass")

    assert RunStore.get_ticket_state("issue-1") == nil
  end

  test "a move asks the orchestrator for a cycle on the ticket's repo at once; a signal that moves nothing does not" do
    stand_in_for_orchestrator()

    assert :ok = TicketSignals.record(@repo_key, "issue-1", "merge settled", %{})
    assert_received {:"$gen_cast", {:request_refresh, @repo_key, :now}}

    assert :ok = TicketSignals.record(@repo_key, "issue-1", "review verdict", %{outcome: "pass", to: "QA"})
    assert_received {:"$gen_cast", {:request_refresh, @repo_key, :now}}

    assert :ok = TicketSignals.record(@repo_key, "issue-1", "ci_wait_started", %{})
    assert :ok = TicketSignals.record(@repo_key, "issue-1", "unblocked", %{})
    assert :ok = TicketSignals.record(@repo_key, "issue-1", "handoff", %{head: "abc123"})
    refute_received {:"$gen_cast", _request}
  end

  test "a merge Symphony settled polls the ticket's repo on the very next cycle, so the ticket it unblocked is a candidate at once" do
    stand_in_for_orchestrator()
    repos = [%{name: @repo_key, team: "ACME", labels: []}, %{name: "repo-b", team: "ACME", labels: []}]
    next = %Issue{id: "issue-b", identifier: "ACME-2", title: "Next in the chain", state: "Todo"}
    test_pid = self()

    fetcher = fn repo ->
      send(test_pid, {:polled, repo.name})
      {:ok, if(repo.name == @repo_key, do: [next], else: [])}
    end

    # Both repos polled once, back to back as at boot; the repo's next timed poll is far off.
    state = %Orchestrator.State{poll_interval_ms: 600_000}
    {:ok, _buckets, state} = Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 0)
    {:ok, _buckets, state} = Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 300_000)
    assert_received {:polled, @repo_key}
    assert_received {:polled, "repo-b"}

    assert :ok = TicketSignals.record(@repo_key, "issue-1", "merge settled", %{})
    assert_received {:"$gen_cast", request}
    assert {:noreply, state} = Orchestrator.handle_cast(request, state)
    assert_receive {:tick, _tick_token}

    assert {:ok, %{dispatchable: [%{identifier: "ACME-2"}]}, _state} =
             Orchestrator.poll_candidate_issue_buckets_for_test(state, repos, fetcher, 300_010)

    assert_received {:polled, @repo_key}
    refute_received {:polled, "repo-b"}
  end

  describe "record_parent/3" do
    test "a sub-ticket Symphony files names its parent on its own record, which makes it one of the parent's sub-tickets" do
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "parent-1", %{issue_identifier: "MT-1", phase: "Waiting on sub-tickets"}))
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

      # No record yet: it is created with the parent, before any read files the ticket.
      assert :ok = TicketSignals.record_parent(@repo_key, %{id: "child-1", identifier: "MT-2"}, %{identifier: "MT-1", title: "The epic"})
      assert %{issue_identifier: "MT-2", parent: parent, observed_at: nil} = RunStore.get_ticket_state("child-1")
      assert %{identifier: "MT-1", title: "The epic"} = parent
      assert [%{id: "child-1", identifier: "MT-2", state: nil}] = sub_tickets("MT-1")
      assert_received {:ticket_record, @repo_key, "parent-1", :changed, [:sub_issues]}

      # A record a read already filed takes the parent and keeps the rest.
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "child-2", %{issue_identifier: "MT-3", phase: "Todo", title: "Part two"}))
      assert :ok = TicketSignals.record_parent(@repo_key, %{id: "child-2", identifier: "MT-3"}, %{identifier: "MT-1"})
      assert %{phase: "Todo", title: "Part two", parent: %{identifier: "MT-1"}} = RunStore.get_ticket_state("child-2")
      assert [%{id: "child-2", state: "Todo"}, %{id: "child-1"}] = Enum.sort_by(sub_tickets("MT-1"), & &1.id, :desc)
      # Nothing is stored on the parent's record.
      assert RunStore.get_ticket_state("parent-1").sub_issues == []

      # The same parent again writes nothing.
      assert_received {:ticket_record, @repo_key, "parent-1", :changed, [:sub_issues]}
      assert :ok = TicketSignals.record_parent(@repo_key, %{id: "child-2", identifier: "MT-3"}, %{identifier: "MT-1"})
      refute_received {:ticket_record, @repo_key, "parent-1", :changed, _fields}
    end

    test "nothing is written without a repo key, an id or a parent, or when the store refuses" do
      assert :ok = TicketSignals.record_parent(nil, %{id: "child-1"}, %{identifier: "MT-1"})
      assert :ok = TicketSignals.record_parent(@repo_key, %{id: nil}, %{identifier: "MT-1"})
      assert :ok = TicketSignals.record_parent(@repo_key, %{id: "child-1"}, %{identifier: nil})
      assert RunStore.get_ticket_state("child-1") == nil

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          ticket_records_unreadable(fn ->
            assert :ok = TicketSignals.record_parent(@repo_key, %{id: "child-1", identifier: "MT-2"}, %{identifier: "MT-1"})
          end)
        end)

      assert log =~ "Failed to write the parent MT-1 on the record of issue_id=child-1"
    end
  end

  describe "backfill_parents/0" do
    test "once, a sub-ticket its parent's history says Symphony filed gets its parent; others are left as they are" do
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "parent-1", %{issue_identifier: "MT-1", title: "The epic", phase: "Waiting on sub-tickets"}))
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "child-1", %{issue_identifier: "MT-2", phase: "Todo"}))
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "child-2", %{issue_identifier: "MT-3", phase: "Todo", parent: %{identifier: "MT-9"}}))
      {:ok, _event} = TicketEvents.record(@repo_key, "parent-1", "ticket.filed", %{identifier: "MT-2", kind: "split_off", title: "Part one"})
      # Already under a parent, a follow-up, a ticket with no record, and a parent with no record.
      {:ok, _event} = TicketEvents.record(@repo_key, "parent-1", "ticket.filed", %{identifier: "MT-3", kind: "split_off", title: "Part two"})
      {:ok, _event} = TicketEvents.record(@repo_key, "parent-1", "ticket.filed", %{identifier: "MT-2", kind: "follow_up", title: "Later"})
      {:ok, _event} = TicketEvents.record(@repo_key, "parent-1", "ticket.filed", %{identifier: "MT-404", kind: "split_off", title: "Gone"})
      {:ok, _event} = TicketEvents.record(@repo_key, "no-record", "ticket.filed", %{identifier: "MT-2", kind: "split_off", title: "Part one"})

      assert TicketSignals.backfill_parents() == 1
      assert %{parent: %{identifier: "MT-1", title: "The epic"}} = RunStore.get_ticket_state("child-1")
      assert %{parent: %{identifier: "MT-9"}} = RunStore.get_ticket_state("child-2")
      assert [%{id: "child-1", identifier: "MT-2", state: "Todo"}] = sub_tickets("MT-1")

      # It ran: a second start does nothing.
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "child-1", %{issue_identifier: "MT-2", phase: "Todo"}))
      assert TicketSignals.backfill_parents() == 0
      assert %{parent: nil} = RunStore.get_ticket_state("child-1")
    end
  end

  describe "backfill_listed_parents/1" do
    @listed [
      %{id: "child-1", identifier: "MT-2", state: "Todo"},
      %{id: "child-2", identifier: "MT-3", state: "Todo"},
      %{id: "child-3", identifier: "MT-4", state: "In Progress"},
      %{id: "child-4", identifier: "MT-5", state: "Done"},
      # Listed by identifier alone, as an older build kept some: one with a record, one with none.
      %{id: nil, identifier: "MT-6", state: "Todo"},
      %{id: nil, identifier: "MT-7", state: "Todo"}
    ]

    test "once, a sub-ticket a parent's record listed gets its parent on its own record; the stored list is read by nothing after" do
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "parent-1", %{issue_identifier: "MT-1", title: "The epic", phase: "Waiting on sub-tickets", sub_issues: @listed}))
      # A person filed it in Linear under the epic: its record names no parent, and it is Done.
      :ok = RunStore.put_ticket_state(TicketState.new("repo-b", "child-1", %{issue_identifier: "MT-2", phase: "Done"}))
      # Already under a parent: it keeps it.
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "child-2", %{issue_identifier: "MT-3", phase: "Todo", parent: %{identifier: "MT-9"}}))
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "child-5", %{issue_identifier: "MT-6", phase: "In Progress"}))
      # A record with no identifier lists nothing anyone could name.
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "nameless", %{sub_issues: [%{id: "child-2", identifier: "MT-3", state: "Todo"}]}))
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

      # The stale list said the Done sub-ticket was Todo: the derived one says what its record holds.
      assert sub_tickets("MT-1") == []

      assert TicketSignals.backfill_listed_parents(terminal_states: ["Done", "Canceled"]) == 4
      assert_received {:ticket_record, @repo_key, "parent-1", :changed, [:sub_issues]}

      # In its own repo, with the parent's identifier and title.
      assert %{repo_key: "repo-b", phase: "Done", parent: %{identifier: "MT-1", title: "The epic"}} = RunStore.get_ticket_state("child-1")
      assert %{parent: %{identifier: "MT-9"}} = RunStore.get_ticket_state("child-2")
      # An open one Symphony held no record of gets one that names its parent, for the reconcile to
      # file.
      filed = RunStore.get_ticket_state("child-3")
      assert %{repo_key: @repo_key, issue_identifier: "MT-4", parent: %{identifier: "MT-1"}} = filed
      assert {filed.phase, filed.observed_at} == {nil, nil}

      # An ended one it never tracked gets one too, in the state the list says: filed, so no read of
      # Linear is made for it, and with no place in the queue.
      ended = RunStore.get_ticket_state("child-4")
      assert %{repo_key: @repo_key, issue_identifier: "MT-5", phase: "Done", parent: %{identifier: "MT-1", title: "The epic"}} = ended
      assert %DateTime{} = ended.observed_at
      assert {ended.sort_key, ended.phase_at, TicketState.queued?(ended)} == {nil, nil, false}
      assert %{candidates: [], excluded: %{unobserved: 0}} = Candidates.from_records(@repo_key, [ended], %Schema{})

      # One listed by its identifier alone is found by it; with no record and no id, it gets none.
      assert %{parent: %{identifier: "MT-1"}} = RunStore.get_ticket_state("child-5")

      assert Enum.sort(sub_tickets("MT-1")) == [
               %{id: "child-1", identifier: "MT-2", state: "Done"},
               %{id: "child-3", identifier: "MT-4", state: nil},
               %{id: "child-4", identifier: "MT-5", state: "Done"},
               %{id: "child-5", identifier: "MT-6", state: "In Progress"}
             ]

      # It ran: a second start does nothing.
      :ok = RunStore.put_ticket_state(TicketState.new("repo-b", "child-1", %{issue_identifier: "MT-2", phase: "Done"}))
      assert TicketSignals.backfill_listed_parents() == 0
      assert %{parent: nil} = RunStore.get_ticket_state("child-1")
    end

    test "the sub-tickets join their parent's in the order they held in the queue, and the settings give the terminal states" do
      listed = [
        %{id: "second", identifier: "MT-3", state: "Todo"},
        %{id: "first", identifier: "MT-2", state: "Todo"},
        %{id: "ended", identifier: "MT-7", state: "Done"},
        # Listed by its id alone.
        %{id: "unnamed", identifier: nil, state: "Done"}
      ]

      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "parent-1", %{issue_identifier: "MT-1", phase: "Waiting on sub-tickets", sub_issues: listed}))
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "first", %{issue_identifier: "MT-2", phase: "Todo"}))
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "second", %{issue_identifier: "MT-3", phase: "Todo"}))

      # The ended one Symphony held no record of is kept: the parent's total is the old list's length.
      assert TicketSignals.backfill_listed_parents() == 4
      assert %{phase: "Done", sort_key: nil} = RunStore.get_ticket_state("ended")
      assert %{phase: "Done", issue_identifier: nil} = RunStore.get_ticket_state("unnamed")
      assert length(sub_tickets("MT-1")) == length(listed)
      assert %{sort_key: first} = RunStore.get_ticket_state("first")
      assert %{sort_key: second} = RunStore.get_ticket_state("second")
      assert first < second
    end
  end

  describe "announce_parent/1" do
    test "a sub-ticket's phase is read from its own record at once, nothing is stored on its parent, and the parent is announced" do
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "parent-1", %{issue_identifier: "MT-1", phase: "Waiting on sub-tickets"}))
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "child-1", %{issue_identifier: "MT-2", phase: "Todo", parent: %{identifier: "MT-1"}}))
      before = RunStore.get_ticket_state("parent-1")
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

      assert :ok = TicketSignals.record_phase(@repo_key, "child-1", "Done")
      assert_received {:ticket_record, @repo_key, "parent-1", :changed, [:sub_issues]}
      assert [%{id: "child-1", identifier: "MT-2", state: "Done"}] = sub_tickets("MT-1")
      assert RunStore.get_ticket_state("parent-1") == before

      # A phase written again changes nothing, so nothing is announced.
      assert :ok = TicketSignals.record_phase(@repo_key, "child-1", "Done")
      refute_received {:ticket_record, @repo_key, "parent-1", :changed, _fields}
    end

    test "a ticket with no parent, or whose parent Symphony holds no record of, announces nothing" do
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "orphan", %{issue_identifier: "MT-4", phase: "Todo", parent: %{identifier: "MT-99"}}))
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

      assert :ok = TicketSignals.announce_parent("orphan")
      assert :ok = TicketSignals.announce_parent("no-record")
      assert :ok = TicketSignals.record_phase(@repo_key, "lone", "Todo")
      assert_received {:ticket_record, @repo_key, "lone", :changed, [:phase]}
      refute_received {:ticket_record, _repo_key, _issue_id, :changed, [:sub_issues]}
    end
  end

  describe "record_phase/3" do
    test "creates the record in the phase when the ticket has none" do
      assert :ok = TicketSignals.record_phase(@repo_key, "issue-1", "In Progress")
      assert %{phase: "In Progress", updated_at: %DateTime{}} = RunStore.get_ticket_state("issue-1")
    end

    test "moves an existing record and leaves what the read that filed it wrote" do
      seen = ~U[2026-10-29 10:00:00Z]
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "issue-1", %{phase: "Todo", issue_identifier: "MT-1", title: "Add checkout", source_updated_at: seen}))

      assert :ok = TicketSignals.record_phase(@repo_key, "issue-1", "In Progress")

      assert %{phase: "In Progress", issue_identifier: "MT-1", title: "Add checkout", source_updated_at: ^seen, phase_at: %DateTime{} = phase_at} =
               RunStore.get_ticket_state("issue-1")

      assert DateTime.compare(phase_at, seen) == :gt
    end

    test "a record already in the phase Symphony wrote is left as it was" do
      record = TicketState.new(@repo_key, "issue-1") |> TicketState.put_phase("QA", ~U[2026-10-29 10:00:00Z])
      :ok = RunStore.put_ticket_state(record)
      before = RunStore.get_ticket_state("issue-1")

      assert :ok = TicketSignals.record_phase(@repo_key, "issue-1", "QA")
      assert RunStore.get_ticket_state("issue-1") == before
    end

    test "a move writes the phase as Symphony's; one into the phase an observation wrote only takes it over, unannounced" do
      at = ~U[2026-10-29 10:00:00Z]
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "issue-1", %{phase: "Todo", phase_at: at, updated_at: at}))
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

      assert :ok = TicketSignals.record_phase(@repo_key, "issue-1", "Todo")
      assert %{phase: "Todo", phase_at: ^at, phase_owner: :symphony} = RunStore.get_ticket_state("issue-1")
      refute_received {:ticket_record, @repo_key, "issue-1", :changed, _fields}

      assert :ok = TicketSignals.record_phase(@repo_key, "issue-2", "In Progress")
      assert %{phase: "In Progress", phase_owner: :symphony} = RunStore.get_ticket_state("issue-2")
    end

    test "a phase written is announced as a change of the record's phase; one already there is not" do
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

      assert :ok = TicketSignals.record_phase(@repo_key, "issue-1", "In Progress")
      assert_received {:ticket_record, @repo_key, "issue-1", :changed, [:phase]}

      assert :ok = TicketSignals.record_phase(@repo_key, "issue-1", "Code Review")
      assert_received {:ticket_record, @repo_key, "issue-1", :changed, [:phase]}

      assert :ok = TicketSignals.record_phase(@repo_key, "issue-1", "Code Review")
      refute_received {:ticket_record, _repo_key, _issue_id, :changed, _fields}
    end

    test "no-ops without a repo key, an issue id or a phase" do
      assert :ok = TicketSignals.record_phase(nil, "issue-1", "QA")
      assert :ok = TicketSignals.record_phase(@repo_key, nil, "QA")
      assert :ok = TicketSignals.record_phase(@repo_key, "issue-1", nil)
      assert RunStore.get_ticket_state("issue-1") == nil
    end

    test "logs and swallows a store failure" do
      log = capture_log(fn -> assert :ok = TicketSignals.record_phase("  ", "issue-1", "QA") end)
      assert log =~ "Failed to write the record's phase QA on issue_id=issue-1"

      write = fn -> TicketSignals.record_phase(@repo_key, "issue-1", "QA") end
      log = capture_log(fn -> assert :ok = ticket_records_unreadable(write) end)
      assert log =~ "Failed to write the record's phase QA on issue_id=issue-1"
    end

    test "the phase read before a move is the one restore_phase/3 puts back" do
      assert TicketSignals.recorded_phase(@repo_key, "issue-1") == {:ok, nil}
      assert TicketSignals.recorded_phase(nil, "issue-1") == :unknown
      assert ticket_records_unreadable(fn -> TicketSignals.recorded_phase(@repo_key, "issue-1") end) == :unknown

      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "issue-1", %{phase: "Backlog", issue_identifier: "MT-1"}))
      before = TicketSignals.recorded_phase(@repo_key, "issue-1")
      assert before == {:ok, "Backlog"}

      :ok = TicketSignals.record_phase(@repo_key, "issue-1", "Canceled")
      assert :ok = TicketSignals.restore_phase(@repo_key, "issue-1", before)
      assert %{phase: "Backlog", issue_identifier: "MT-1"} = RunStore.get_ticket_state("issue-1")

      # A phase nobody could read is left as the move wrote it; a record that had none goes back to none.
      :ok = TicketSignals.record_phase(@repo_key, "issue-1", "Canceled")
      assert :ok = TicketSignals.restore_phase(@repo_key, "issue-1", :unknown)
      assert %{phase: "Canceled"} = RunStore.get_ticket_state("issue-1")
      assert :ok = TicketSignals.restore_phase(@repo_key, "issue-1", {:ok, nil})
      assert %{phase: nil} = RunStore.get_ticket_state("issue-1")
    end

    test "a phase written ahead is marked not settled in the same write; the tracker's answer settles it or puts it back" do
      :ok = RunStore.put_ticket_state(TicketState.new(@repo_key, "issue-1", %{phase: "In Progress", issue_identifier: "MT-1"}))
      before = TicketSignals.recorded_phase(@repo_key, "issue-1")

      # The move stands: the mark goes, the phase stays.
      assert :ok = TicketSignals.record_phase_ahead(@repo_key, "issue-1", "Done")

      assert %{phase: "Done", phase_owner: :symphony, phase_unsettled: %{before: "In Progress"}, issue_identifier: "MT-1"} =
               RunStore.get_ticket_state("issue-1")

      assert :ok = TicketSignals.settle_phase(@repo_key, "issue-1")
      assert %{phase: "Done", phase_unsettled: nil} = RunStore.get_ticket_state("issue-1")
      # A record with no mark, and no record, are left as they are.
      assert :ok = TicketSignals.settle_phase(@repo_key, "issue-1")
      assert :ok = TicketSignals.settle_phase(@repo_key, "never-filed")
      assert RunStore.get_ticket_state("never-filed") == nil

      # The move is not made: the same write puts the phase back and drops the mark.
      :ok = TicketSignals.record_phase(@repo_key, "issue-1", "In Progress")
      :ok = TicketSignals.record_phase_ahead(@repo_key, "issue-1", "Canceled")
      refute TicketState.settled?(RunStore.get_ticket_state("issue-1"))
      assert :ok = TicketSignals.restore_phase(@repo_key, "issue-1", before)
      assert %{phase: "In Progress", phase_unsettled: nil} = RunStore.get_ticket_state("issue-1")

      # A phase nobody could read before the move is left as the move wrote it, settled.
      :ok = TicketSignals.record_phase_ahead(@repo_key, "issue-1", "Canceled")
      assert :ok = TicketSignals.restore_phase(@repo_key, "issue-1", :unknown)
      assert %{phase: "Canceled", phase_unsettled: nil} = RunStore.get_ticket_state("issue-1")

      # A record already in the phase was there before the move: nothing to settle. A ticket with no record is filed
      # in the phase, not settled.
      assert :ok = TicketSignals.record_phase_ahead(@repo_key, "issue-1", "Canceled")
      assert %{phase_unsettled: nil} = RunStore.get_ticket_state("issue-1")
      assert :ok = TicketSignals.record_phase_ahead(@repo_key, "issue-2", "Done")
      assert %{phase: "Done", phase_unsettled: %{before: nil}} = RunStore.get_ticket_state("issue-2")
      # A settled write of the phase it is in says the ticket is there, whatever the move comes to.
      assert :ok = TicketSignals.record_phase(@repo_key, "issue-2", "Done")
      assert %{phase: "Done", phase_unsettled: nil} = RunStore.get_ticket_state("issue-2")

      assert :ok = TicketSignals.record_phase_ahead(nil, "issue-1", "QA")
      assert :ok = TicketSignals.settle_phase(nil, "issue-1")
      settle = fn -> TicketSignals.settle_phase(@repo_key, "issue-1") end
      log = capture_log(fn -> assert :ok = ticket_records_unreadable(settle) end)
      assert log =~ "Failed to settle the record's phase on issue_id=issue-1"
    end

    test "a move's signal writes the phase it entered, with its phase.entered event" do
      assert :ok = TicketSignals.record(@repo_key, "issue-1", "claim", %{from: "Todo", to: "In Progress"})

      assert %{phase: "In Progress"} = RunStore.get_ticket_state("issue-1")
      assert [%{type: "phase.entered", phase: "In Progress"}] = RunStore.list_ticket_events("issue-1", types: ["phase.entered"])
    end
  end

  describe "the event each signal maps to" do
    # Every signal name in use, with the details its writers record, and the event it yields — or
    # `:mirrored` when the `Pauses` or `Questions` event for the same change records it, which is
    # recorded as a note naming it.
    @signals [
      {"claim", %{from: "Todo", to: "In Progress"}, "phase.entered"},
      {"handoff", %{head: "abc123", pr_url: "https://github.com/acme/repo/pull/1", source: "pushed_pr_head"}, "attempt.pushed"},
      {"handoff", %{to: "Code Review", reason: "after the run", head: "abc123", move: true}, "phase.entered"},
      {"ci fix return", %{to: "Code Review", kind: :ci_fix, head: "abc123", move: true}, "phase.entered"},
      {"review verdict", %{outcome: "conflict", to: "Rework", reason: "merge conflict"}, "phase.entered"},
      {"merge settled", %{to: "Waiting on sub-tickets"}, "phase.entered"},
      {"merge settled", %{sub_issues: 2}, "phase.entered"},
      {"restart", %{move: "restart", from: "Rework", to: "In Progress"}, "phase.entered"},
      {"blocked", %{to: "Backlog", reason: "idle_park"}, "phase.entered"},
      {"blocked", %{reason: "no access", held: true}, :mirrored},
      {"code_review", %{target: "QA", signal: "approve", head: "abc123"}, "phase.entered"},
      {"code_review", %{target: "Merging", signal: "merge_confirmation"}, :mirrored},
      {"code_review", %{reason: "stuck", head: "abc123", signal: "code_review_escalate"}, :mirrored},
      {"qa", %{target: "Rework", signal: "fail"}, "phase.entered"},
      {"qa", %{target: "Merging", signal: "merge_confirmation"}, :mirrored},
      {"epic_review", %{target: "Done", signal: "pass"}, "phase.entered"},
      {"fix verdict", %{outcome: "rework", to: "Rework"}, "verdict.recorded"},
      {"decision returned", %{move: "decide", from: "Code Review", to: "Code Review"}, :mirrored},
      {"decision returned", %{move: "decide", from: "Code Review", to: "Rework"}, "phase.entered"},
      {"decision returned", %{move: "confirm", to: "Merging"}, "phase.entered"},
      {"decision returned", %{move: "rework", from: "QA", to: "Rework"}, "phase.entered"},
      {"decision requested", %{to: "Code Review", reason: "dependency"}, :mirrored},
      {"unblocked", %{by: "the Director"}, :mirrored},
      {"dispatch_loop", %{kind: "quiet", count: 3, window_ms: 60_000}, :mirrored},
      {"ci_wait", %{sha: "abc123"}, :mirrored},
      {"handoff_missing", %{head: "abc123", quiet_runs: 2, held: true}, :mirrored},
      {"handoff_missing", %{to: "Code Review", reason: "after the run"}, "note"},
      {"ci_wait_started", %{sha: "abc123"}, "note"},
      {"code_review_carried", %{head: "abc123"}, "note"},
      {"code_review_reviewer_disabled", %{}, "note"},
      {"code_review_head_not_green", %{head: "abc123", status: :red}, "note"},
      {"qa_head_not_green", %{head: "abc123", status: :pending}, "note"},
      {"qa_head_unreadable", %{}, "note"},
      {"ci_rerun", %{sha: "abc123", runs: []}, "note"},
      {"ci_flake", %{sha: "abc123", runs: ["https://ci/1"], workflows: ["ci"], jobs: [], tests: []}, "note"}
    ]

    test "every signal name in use yields one event carrying its name and details; a mirrored one a note naming it" do
      for {{name, details, expected}, index} <- Enum.with_index(@signals) do
        issue_id = "issue-signal-#{index}"
        assert :ok = TicketSignals.record(@repo_key, issue_id, name, details)

        assert [%{name: ^name, details: ^details}] = ticket_signals(issue_id)

        type =
          case expected do
            :mirrored ->
              assert TicketSignals.event(name, details) == :mirrored
              "note"

            type ->
              type
          end

        events = RunStore.list_ticket_events(issue_id, [])
        assert [%{type: ^type, payload: payload, actor: %{kind: :machine}, at: %DateTime{}}] = events, "#{name} #{inspect(details)}"
        if type == "note", do: assert(payload.text =~ "(#{name})")

        # Enough to rebuild the record's entry: the name and the details it was recorded with.
        assert payload.signal == name
        assert payload.signal_details == details, name
      end
    end

    test "signal_event/2 is the mapped event with the signal's name and details, a mirrored one a note" do
      assert {"phase.entered", %{to: "In Progress", signal: "claim", signal_details: %{from: "Todo", to: "In Progress"}}, [phase: "In Progress"]} =
               TicketSignals.signal_event("claim", %{from: "Todo", to: "In Progress"})

      assert {"note", %{text: "unblocked · by the Director (unblocked)", status: true, signal: "unblocked", signal_details: %{by: "the Director"}}, []} =
               TicketSignals.signal_event("unblocked", %{by: "the Director"})

      assert {"note", %{text: "ci_wait (ci_wait)", signal: "ci_wait", signal_details: %{}}, []} = TicketSignals.signal_event("ci_wait", :not_a_map)
    end

    test "a phase move enters the state it names, in that phase" do
      assert {"phase.entered", %{to: "Rework", reason: "conflict", signal: "review verdict"}, [phase: "Rework"]} =
               TicketSignals.event("review verdict", %{outcome: "conflict", to: "Rework", reason: "merge conflict"})

      assert {"phase.entered", %{to: "QA", via: "approve", signal: "code_review"}, [phase: "QA", head_sha: "abc123"]} =
               TicketSignals.event("code_review", %{target: "QA", signal: "approve", head: "abc123"})

      assert {"phase.entered", %{to: "Rework", from: "QA", via: "rework"}, _opts} =
               TicketSignals.event("decision returned", %{"move" => "rework", "from" => "QA", "to" => "Rework"})

      assert {"phase.entered", %{to: "Rework", via: "rework", reason: "conflict"}, _opts} =
               TicketSignals.event("decision returned", %{move: :rework, to: "Rework", reason: :conflict, from: true})

      assert {"phase.entered", %{to: "Done", signal: "merge settled"}, [phase: "Done"]} = TicketSignals.event("merge settled", %{sub_issues: 2})
      assert {"phase.entered", %{to: "Backlog", reason: "idle_park"}, _opts} = TicketSignals.event("blocked", %{to: "Backlog", reason: "idle_park"})
    end

    test "a signal that names no state, and an unknown one, is a note rendered from its name and details" do
      assert {"note", %{text: "claim (claim)", status: true}, []} = TicketSignals.event("claim", %{})
      assert {"note", %{text: "brand_new (brand_new)"}, []} = TicketSignals.event("brand_new", :not_a_map)

      assert {"note", %{text: "Code Review waits on the PR watcher · head abc123 · reason the PR watcher (R24): Checks are running · status running (code_review_head_not_green)"}, []} =
               TicketSignals.event("code_review_head_not_green", %{head: "abc123", status: :running, reason: "the PR watcher (R24): Checks are running", runs: [1], at: nil})

      assert {"note", %{text: text}, []} = TicketSignals.event("ci_wait_started", %{sha: String.duplicate("a", 5_000)})
      assert String.length(text) == 4_000
    end

    test "a handoff with no head is a note, not an attempt" do
      assert {"note", %{text: "handoff · source pushed_pr_head (handoff)"}, []} = TicketSignals.event("handoff", %{source: "pushed_pr_head"})
    end
  end

  test "a handoff records one numbered attempt per head" do
    assert :ok = TicketSignals.record(@repo_key, "issue-1", "handoff", %{head: "aaa111", pr_url: "https://github.com/acme/repo/pull/1"})
    assert :ok = TicketSignals.record(@repo_key, "issue-1", "handoff", %{head: "aaa111"})
    assert :ok = TicketSignals.record(@repo_key, "issue-1", "handoff", %{head: "bbb222"})

    assert [
             {"attempt.pushed", %{head: "aaa111", attempt: 1, pr_url: "https://github.com/acme/repo/pull/1", signal: "handoff"}},
             {"attempt.pushed", %{head: "bbb222", attempt: 2}}
           ] = ticket_events(@repo_key, "issue-1")

    # The second handoff of one head is no second attempt, and no second signal either.
    assert [%{details: %{head: "bbb222"}}, %{details: %{head: "aaa111"}}] = ticket_signals("issue-1")
  end

  test "a QA fail verdict records its event with its head, in QA, and reads back in the verdicts" do
    assert :ok = TicketSignals.record_verdict(@repo_key, "issue-1", "qa", "abc123", "fail", %{reason: "clipped"})

    assert [%{type: "verdict.recorded", phase: "QA", head_sha: "abc123", payload: %{kind: "qa", outcome: "fail", head: "abc123"}}] =
             RunStore.list_ticket_events("issue-1", [])

    assert [%{kind: "qa", head_sha: "abc123", outcome: "fail", details: %{reason: "clipped"}}] = ticket_verdicts("issue-1")
  end

  test "a verdict a run gave names that run; one without a run id names none, and the verdicts are the same" do
    assert :ok = TicketSignals.record_verdict(@repo_key, "issue-1", "qa", "abc123", "pass", %{}, run_id: "run-qa-1")
    assert :ok = TicketSignals.record_verdict(@repo_key, "issue-1", "code_review", "abc123", "approve")
    assert :ok = TicketSignals.record_verdict(@repo_key, "issue-1", "epic_review", "abc123", "pass", %{}, run_id: " ")

    assert [
             %{type: "verdict.recorded", run_id: "run-qa-1", actor: %{kind: :machine}, phase: "QA", payload: qa_payload},
             %{type: "verdict.recorded", run_id: nil, phase: "Code Review"},
             %{type: "verdict.recorded", run_id: nil, phase: "Epic Review"}
           ] = RunStore.list_ticket_events("issue-1", [])

    # A verdict with no details carries none.
    assert qa_payload == %{kind: "qa", outcome: "pass", head: "abc123"}

    assert ticket_verdicts("issue-1") |> Enum.map(&{&1.kind, &1.outcome, &1.details}) |> Enum.sort() == [{"code_review", "approve", %{}}, {"epic_review", "pass", %{}}, {"qa", "pass", %{}}]
  end

  test "verdict_event/4 binds the event to the run it names, and to none without one" do
    assert {"verdict.recorded", %{kind: "qa", outcome: "fail"}, opts} = TicketSignals.verdict_event("qa", "fail", "abc123", run_id: "run-qa-1")
    assert opts[:run_id] == "run-qa-1"
    assert opts[:head_sha] == "abc123"

    assert {"verdict.recorded", _payload, opts} = TicketSignals.verdict_event("qa", "fail", "abc123")
    refute Keyword.has_key?(opts, :run_id)
  end

  test "verdict_event/4 carries the verdict's summary as its reason, and none when it is blank" do
    assert {"verdict.recorded", %{reason: "adds 3, changes 0, removes 0 lines. ok"}, _opts} =
             TicketSignals.verdict_event("code_review", "approve", "abc123", reason: "adds 3, changes 0, removes 0 lines. ok")

    assert {"verdict.recorded", payload, _opts} = TicketSignals.verdict_event("code_review", "approve", "abc123", reason: " ")
    refute Map.has_key?(payload, :reason)
  end

  test "repeated verdicts on one head stay separate events" do
    assert :ok = TicketSignals.record_verdict(@repo_key, "issue-1", "code_review", "abc123", "inconclusive")
    assert :ok = TicketSignals.record_verdict(@repo_key, "issue-1", "code_review", "abc123", "inconclusive")

    assert [{"verdict.recorded", %{outcome: "inconclusive"}}, {"verdict.recorded", %{outcome: "inconclusive"}}] =
             ticket_events(@repo_key, "issue-1")
  end

  test "a refused event is logged and swallowed: the write it sits next to returns as without it" do
    log =
      capture_log(fn ->
        assert :ok = TicketSignals.record_verdict(@repo_key, "issue-1", "pre_push_review", "abc123", "pass")
        assert :ok = TicketSignals.record(@repo_key, "issue-1", "fix verdict", %{to: "Rework"})
      end)

    assert log =~ "Failed to record the verdict.recorded event on issue_id=issue-1: {:invalid_payload, [:kind]}"
    assert log =~ "Failed to record the verdict.recorded event on issue_id=issue-1: {:invalid_payload, [:outcome]}"
    assert ticket_events(@repo_key, "issue-1") == []
  end

  describe "the questions an event ends (TP-1241)" do
    @request %{
      title: "Pick a layout",
      question: "Which of the two layouts should the settings pane use?",
      why: "The run built both. Only you can pick.",
      if_unanswered: "The run waits for your pick.",
      recommendation_reason: "The list fits the laptop screen.",
      options: [%{label: "The list", effect: "The pane shows a list.", recommended: true}, %{label: "The grid", effect: "The pane shows a grid."}]
    }
    @confirmation %{@request | title: "Merge the pull request", question: "Should Symphony merge the pull request now?"}
    @run %{kind: :run, name: "The run"}
    @started ~U[2026-10-30 04:00:00Z]

    defp start_run(repo_key, issue_id, phase) do
      :ok = TicketSignals.record_phase(repo_key, issue_id, phase)
      payload = %{run_id: "run-1", run_kind: "implementation", run_number: 1, state: phase}
      :ok = TicketSignals.record_event(repo_key, issue_id, "run.started", payload, phase: phase, run_id: "run-1", at: @started)
    end

    defp end_run(repo_key, issue_id) do
      payload = %{run_id: "run-1", exit: "success"}
      TicketSignals.record_event(repo_key, issue_id, "run.ended", payload, run_id: "run-1", at: DateTime.utc_now())
    end

    defp ask(ticket, request, asked_by) do
      {:ok, question} = Questions.ask(ticket, request, asked_by: asked_by, at: ~U[2026-10-30 04:10:00Z])
      question
    end

    test "a run ending withdraws the question it asked once the ticket moved on, and never a question about the ticket itself" do
      repo_key = Config.repo_key!()
      ticket = {:ticket, repo_key, "issue-run"}
      start_run(repo_key, "issue-run", "In Progress")
      asked = ask(ticket, @request, @run)
      confirmation = ask(ticket, @confirmation, %{kind: :symphony, name: "Symphony"})

      # The run ends with the ticket where it started: the question still waits.
      assert :ok = end_run(repo_key, "issue-run")
      assert %{state: :open} = Questions.find(ticket, asked.id)

      :ok = TicketSignals.record_phase(repo_key, "issue-run", "Rework")
      assert :ok = end_run(repo_key, "issue-run")
      assert %{state: :withdrawn, withdrawn: %{reason: "The run that asked ended and the ticket moved on to Rework."}} = Questions.find(ticket, asked.id)
      assert %{state: :open} = Questions.find(ticket, confirmation.id)
    end

    test "a protected-path request outlives the run that asked it, which claimed the ticket; a cancel withdraws it (TP-1321)" do
      repo_key = Config.repo_key!()
      ticket = {:ticket, repo_key, "issue-protected"}
      # The run starts in Todo and claims the ticket into In Progress, then asks through the Inbox path.
      start_run(repo_key, "issue-protected", "Todo")
      :ok = TicketSignals.record_phase(repo_key, "issue-protected", "In Progress")
      {:ok, asked} = Questions.ask(ticket, @request, asked_by: @run, request: true, asked_in: "In Progress", at: ~U[2026-10-30 04:10:00Z])

      # The run ends to wait on the answer, and five minutes on nothing has withdrawn it.
      assert :ok = end_run(repo_key, "issue-protected")
      payload = %{run_id: "run-1", exit: "success"}
      assert :ok = TicketSignals.record_event(repo_key, "issue-protected", "run.ended", payload, run_id: "run-1", at: DateTime.add(DateTime.utc_now(), 300))
      assert [%{id: id, state: :open}] = Questions.open(ticket)
      assert id == asked.id

      # Asking it again is the one question.
      assert {:ok, %{id: ^id}} = Questions.ask(ticket, @request, asked_by: @run, request: true, asked_in: "In Progress")

      assert :ok = TicketSignals.record(repo_key, "issue-protected", "decision returned", %{move: "cancel", from: "In Progress", to: "Canceled"})
      assert %{withdrawn: %{reason: "The ticket was cancelled."}} = Questions.find(ticket, id)
      assert [%{payload: %{cause: "ticket_moved"}}] = RunStore.list_ticket_events("issue-protected", types: ["question.withdrawn"])
    end

    test "a run that ended on a cancelled ticket withdraws every question; one with no start withdraws nothing" do
      repo_key = Config.repo_key!()
      ticket = {:ticket, repo_key, "issue-cancel"}
      asked = ask(ticket, @request, @run)

      assert :ok = end_run(repo_key, "issue-cancel")
      assert %{state: :open} = Questions.find(ticket, asked.id)

      :ok = TicketSignals.record_phase(repo_key, "issue-cancel", "Canceled")
      assert :ok = end_run(repo_key, "issue-cancel")
      assert %{withdrawn: %{reason: "The ticket was cancelled."}} = Questions.find(ticket, asked.id)
    end

    test "a merge settled withdraws a merge confirmation nobody answered" do
      ticket = {:ticket, @repo_key, "issue-merge"}
      question = ask(ticket, @confirmation, %{kind: :symphony, name: "Symphony"})

      assert :ok = TicketSignals.record(@repo_key, "issue-merge", "merge settled", %{to: "Done"})
      assert %{state: :withdrawn, withdrawn: %{reason: "The pull request merged before you answered."}} = Questions.find(ticket, question.id)
    end

    test "a move into a terminal state withdraws every open question; a move into an open phase withdraws none" do
      repo_key = Config.repo_key!()
      ticket = {:ticket, repo_key, "issue-done"}
      question = ask(ticket, @confirmation, %{kind: :symphony, name: "Symphony"})

      assert :ok = TicketSignals.record(repo_key, "issue-done", "decision returned", %{move: "rework", from: "QA", to: "Rework"})
      assert %{state: :open} = Questions.find(ticket, question.id)

      assert :ok = TicketSignals.record(repo_key, "issue-done", "decision returned", %{move: "cancel", from: "Rework", to: "Canceled"})
      assert %{withdrawn: %{reason: "The ticket was cancelled."}} = Questions.find(ticket, question.id)
    end
  end

  test "same_text?/2 ignores case and spacing, and a blank text matches nothing" do
    assert TicketSignals.same_text?(" A  or\nb? ", "a or B?")
    refute TicketSignals.same_text?("A or B?", "A, B or C?")
    refute TicketSignals.same_text?(" ", " ")
    refute TicketSignals.same_text?(nil, nil)
  end

  # The test takes the orchestrator's name, so the cast a move sends comes to it; the application's
  # orchestrator, when it runs, is stopped meanwhile and started again after.
  defp stand_in_for_orchestrator do
    if Process.whereis(Orchestrator) do
      :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, Orchestrator)
      on_exit(fn -> Supervisor.restart_child(SymphonyElixir.Supervisor, Orchestrator) end)
    end

    Process.register(self(), Orchestrator)
  end

  test "logs and swallows a store failure" do
    log =
      capture_log(fn ->
        assert :ok = TicketSignals.record("  ", "issue-1", "handoff", %{})
        assert :ok = TicketSignals.record_verdict("  ", "issue-1", "qa", nil, "pass")
      end)

    assert log =~ "Failed to record the note event on issue_id=issue-1"
    assert log =~ "Failed to record the verdict.recorded event on issue_id=issue-1"
  end
end
