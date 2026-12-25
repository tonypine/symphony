defmodule SymphonyElixirWeb.TicketPlanReadTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{TicketChecks, TicketEvents, TicketPlan}
  alias SymphonyElixirWeb.Presenter

  @repo "default"
  @id "plan-read-ticket"
  @identifier "PLR-1"
  @at ~U[2026-11-20 04:00:00.000000Z]

  @plan %{
    reason: "Grooming",
    by: "grooming",
    shape: "single",
    layers: ["screen", "api"],
    summary: "The ticket page shows the plan.",
    text: "Read the plan from the ledger and draw it.",
    checks: [
      %{id: "c1", kind: "outcome", statement: "The page shows the plan.", proof: "test"},
      %{id: "c2", kind: "qa", statement: "The panel folds.", proof: "qa", state: "A groomed ticket", action: "Fold it", expect: "One line"},
      %{id: "c3", kind: "evidence", statement: "The design was compared.", proof: "test"}
    ],
    size: %{tokens: 200_000, runs: 2}
  }

  defmodule SnapshotOrchestrator do
    use GenServer

    def start_link(snapshot), do: GenServer.start_link(__MODULE__, snapshot)

    @impl true
    def init(snapshot), do: {:ok, snapshot}

    @impl true
    def handle_call(:snapshot, _from, snapshot), do: {:reply, snapshot, snapshot}
  end

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: @id, issue_identifier: @identifier, phase: "In Progress"})
    :ok
  end

  defp orchestrator do
    snapshot = %{running: [], retrying: [], rate_limits: nil, repositories: [], dispatch_skipped: [], watching: []}
    start_supervised!({SnapshotOrchestrator, snapshot}, id: make_ref())
  end

  defp read, do: Presenter.issue_payload(@identifier, orchestrator(), 1_000) |> elem(1)
  defp at(minutes), do: DateTime.add(@at, minutes * 60)

  test "the trace is null before the first draft, then the draft as a plan, its rounds, its segments and its open gaps" do
    assert %{trace: nil} = read()

    {:ok, draft} = TicketPlan.draft(@repo, @id, Map.merge(@plan, %{began_at: DateTime.to_iso8601(at(0)), update: "One change."}), at: at(1))
    assert %{trace: %{state: "tracing", round: 1, majors_by_round: [], segments: [], gaps: []}, plan: nil, checks: []} = read()

    segment = %{id: "p1", name: "The list", where: "app", exists: "yes", evidence: "read", owner: nil, tested_by: "a test"}
    gap = %{id: "g1", segment: "p1", missing: "The store.", would_cause: "It is lost.", suggested_fix: "Add it.", severity: "major", needs_director: false}
    {:ok, _traced} = TicketEvents.record(@repo, @id, "plan.traced", %{draft_id: draft.id, segments: [segment], gaps: [gap], earlier: []}, at: at(2))

    assert %{"plan" => nil, "trace" => trace} = read() |> Jason.encode!() |> Jason.decode!()

    # A draft's checks read as a plan's, each open, with what a check of QA's starts from as its `needs`.
    assert [%{"id" => "c1", "kind" => "outcome", "statement" => "The page shows the plan.", "type" => "test", "state" => "open", "proved_by" => nil}, qa, %{"id" => "c3"}] = trace["draft"]["checks"]
    assert %{"id" => "c2", "state" => "open", "needs" => "A groomed ticket"} = qa

    assert Map.drop(trace, ["draft"]) == %{
             "state" => "drafting",
             "round" => 2,
             "majors_by_round" => [1],
             "segments" => [%{"id" => "p1", "name" => "The list", "where" => "app", "exists" => "yes", "owner" => nil, "tested_by" => "a test"}],
             "gaps" => [%{"id" => "g1", "segment" => "p1", "missing" => "The store.", "severity" => "major"}]
           }

    {:ok, _plan} = TicketPlan.write(@repo, @id, @plan, at: at(3))
    assert %{"plan" => plan, "trace" => %{"state" => "published", "draft" => drafted}} = read() |> Jason.encode!() |> Jason.decode!()
    assert drafted |> Map.keys() |> Enum.sort() == ["checks" | Map.keys(plan)] |> Enum.sort()
    assert drafted["at"] == DateTime.to_iso8601(at(1))
  end

  test "a ticket with no plan reads a null plan, no checks and no asks" do
    assert %{plan: nil, checks: [], asks: []} = read()
    assert %{"plan" => nil, "checks" => [], "asks" => []} = read() |> Jason.encode!() |> Jason.decode!()
  end

  test "a groomed ticket reads its plan without the checks, each check with its state, and every ask" do
    {:ok, ask} = TicketPlan.record_ask(@repo, @id, "Show the plan on the ticket page.", at: at(0))
    {:ok, plan} = TicketPlan.write(@repo, @id, @plan, at: at(1))
    {:ok, proof} = TicketChecks.prove(@repo, @id, %{check_id: "c1", by: "test", test: "plan_test.exs › shows it"}, actor: {:agent, "run-1", "implementation"}, head_sha: "abc1234", at: at(2))
    {:ok, waiver} = TicketChecks.waive(@repo, @id, "c3", "Nothing can be attached.")

    payload = read()

    assert payload.asks == [%{text: "Show the plan on the ticket page.", source: "linear", from: nil, at: DateTime.to_iso8601(at(0)), event_id: ask.id}]

    assert payload.plan == %{
             version: 1,
             reason: "Grooming",
             by: "grooming",
             shape: "single",
             layers: ["screen", "api"],
             summary: "The ticket page shows the plan.",
             text: "Read the plan from the ledger and draw it.",
             size: %{tokens: 200_000, runs: 2},
             event_id: plan.id,
             at: DateTime.to_iso8601(at(1))
           }

    assert [first, second, third] = payload.checks

    assert first == %{
             id: "c1",
             kind: "outcome",
             statement: "The page shows the plan.",
             type: "test",
             proof: "test",
             state: "proved",
             proved_by: %{
               by: "test",
               test: "plan_test.exs › shows it",
               evidence: nil,
               tests: nil,
               details: nil,
               event_id: proof.id,
               at: DateTime.to_iso8601(at(2)),
               head: "abc1234",
               run_id: "run-1"
             },
             waived: nil,
             reopened: nil
           }

    assert %{id: "c2", kind: "qa", state: "open", needs: "A groomed ticket", action: "Fold it", expect: "One line", proved_by: nil, waived: nil} = second
    assert %{id: "c3", state: "waived", proved_by: nil, waived: %{reason: "Nothing can be attached.", event_id: waiver_id, at: waived_at}} = third
    assert waiver_id == waiver.id and waived_at == DateTime.to_iso8601(waiver.at)

    assert %{"plan" => %{"version" => 1, "at" => _at}, "checks" => [%{"state" => "proved"}, %{"state" => "open"}, %{"state" => "waived"}], "asks" => [%{"source" => "linear"}]} =
             payload |> Jason.encode!() |> Jason.decode!()
  end
end
