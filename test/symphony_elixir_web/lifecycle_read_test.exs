defmodule SymphonyElixirWeb.LifecycleReadTest do
  # The ticket read's `lifecycle` and `phase_path`, through the control API.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, json_response: 2]

  alias SymphonyElixir.Pauses
  alias SymphonyElixir.PrDecision.Facts
  alias SymphonyElixir.TicketEvents

  @endpoint SymphonyElixirWeb.Endpoint
  @repo "default"

  defmodule IdleOrchestrator do
    use GenServer

    def start_link(name), do: GenServer.start_link(__MODULE__, nil, name: name)

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call(:snapshot, _from, state), do: {:reply, %{running: [], retrying: [], rate_limits: nil}, state}
  end

  defmodule RunningOrchestrator do
    use GenServer

    def start_link(snapshot), do: GenServer.start_link(__MODULE__, snapshot)

    @impl true
    def init(snapshot), do: {:ok, snapshot}

    @impl true
    def handle_call(:snapshot, _from, snapshot), do: {:reply, snapshot, snapshot}
  end

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    write_workflow_file!(Workflow.workflow_file_path())
    orchestrator = Module.concat(__MODULE__, "Orchestrator#{System.unique_integer([:positive])}")
    start_supervised!(%{id: IdleOrchestrator, start: {IdleOrchestrator, :start_link, [orchestrator]}})

    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64), orchestrator: orchestrator, snapshot_timeout_ms: 1_000)

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
    :ok
  end

  defp moved(issue_id, time, from, to), do: {:ok, _event} = TicketEvents.record(@repo, issue_id, "phase.entered", %{to: to, from: from}, at: time)

  defp ran(issue_id, run_id, run_kind, started_at, ended_at, tokens) do
    {:ok, _event} = TicketEvents.record(@repo, issue_id, "run.started", %{run_id: run_id, run_kind: run_kind}, at: started_at, run_id: run_id)
    {:ok, _event} = TicketEvents.record(@repo, issue_id, "run.ended", %{run_id: run_id, exit: "success", tokens: tokens}, at: ended_at, run_id: run_id)
  end

  defp merged_ticket do
    :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: "merged", issue_identifier: "MT-1", phase: "Done"})

    moved("merged", ~U[2026-10-30 10:00:00Z], "Todo", "In Progress")
    ran("merged", "r1", "implementation", ~U[2026-10-30 10:01:00Z], ~U[2026-10-30 10:30:00Z], 2_000)
    moved("merged", ~U[2026-10-30 10:30:00Z], "In Progress", "Code Review")
    ran("merged", "r2", "code_review", ~U[2026-10-30 10:31:00Z], ~U[2026-10-30 10:40:00Z], 500)
    moved("merged", ~U[2026-10-30 10:40:00Z], "Code Review", "Rework")
    ran("merged", "r3", "rework", ~U[2026-10-30 10:41:00Z], ~U[2026-10-30 10:50:00Z], 700)
    moved("merged", ~U[2026-10-30 10:50:00Z], "Rework", "Code Review")
    moved("merged", ~U[2026-10-30 11:00:00Z], "Code Review", "QA")
    ran("merged", "r4", "qa", ~U[2026-10-30 11:01:00Z], ~U[2026-10-30 11:20:00Z], 300)
    moved("merged", ~U[2026-10-30 11:20:00Z], "QA", "Merging")
    moved("merged", ~U[2026-10-30 12:20:00Z], "Merging", "Done")
  end

  defp read(identifier), do: build_conn() |> get("/api/v1/#{identifier}") |> json_response(200)

  test "a merged ticket's lifecycle lists five stages, and its tokens add up to the run tokens on its timeline" do
    merged_ticket()

    assert %{"lifecycle" => lifecycle, "phase_path" => phase_path} = read("MT-1")

    assert [
             %{"id" => "coding", "state" => "passed", "visits" => 2, "time_ms" => 2_400_000, "tokens" => 2_700, "runs" => 2},
             %{"id" => "code_review", "state" => "passed", "visits" => 2, "time_ms" => 1_200_000, "tokens" => 500, "runs" => 1},
             %{"id" => "qa", "state" => "passed", "visits" => 1, "time_ms" => 1_200_000, "tokens" => 300, "runs" => 1},
             %{"id" => "merging", "state" => "passed", "visits" => 1, "time_ms" => 3_600_000, "tokens" => 0, "runs" => 0},
             %{"id" => "done", "state" => "passed", "visits" => 1, "time_ms" => 0, "tokens" => 0, "runs" => 0}
           ] = lifecycle["stages"]

    on_timeline = "merged" |> TicketEvents.query(types: ["run.ended"], limit: :all) |> Enum.map(& &1.payload.tokens) |> Enum.sum()
    split = lifecycle["stages"] |> Enum.map(& &1["tokens"]) |> Enum.sum()

    assert on_timeline == 3_500
    assert split == on_timeline
    assert lifecycle["tokens"] == %{"total" => on_timeline, "conductor_tokens" => 0, "cap" => Config.settings!().execution.max_tokens_per_issue}

    assert phase_path["current"] == "Done"
    assert Enum.map(phase_path["phases"], &{&1["phase"], &1["count"]}) == [{"In Progress", 1}, {"Code Review", 2}, {"Rework", 1}, {"QA", 1}, {"Merging", 1}, {"Done", 1}]
    assert %{"from" => "Todo", "to" => "In Progress", "at" => "2026-10-30T10:00:00Z"} = List.first(phase_path["moves"])
  end

  test "the read goes by the phase names the repository configures" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_phase_names: %{code_review: "In Review", qa: "Testing", ci_fix: "Repair"})
    :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: "renamed", issue_identifier: "MT-3", phase: "Repair"})

    moved("renamed", ~U[2026-10-30 10:00:00Z], "Todo", "In Progress")
    moved("renamed", ~U[2026-10-30 10:30:00Z], "In Progress", "In Review")
    ran("renamed", "r1", "code_review", ~U[2026-10-30 10:31:00Z], ~U[2026-10-30 10:40:00Z], 500)
    moved("renamed", ~U[2026-10-30 10:40:00Z], "In Review", "Testing")
    ran("renamed", "r2", "qa", ~U[2026-10-30 10:41:00Z], ~U[2026-10-30 10:50:00Z], 300)
    moved("renamed", ~U[2026-10-30 10:50:00Z], "Testing", "Repair")

    assert %{"lifecycle" => %{"current" => "qa"} = lifecycle, "phase_path" => %{"current" => "Repair"}} = read("MT-3")

    assert [
             %{"id" => "coding", "visits" => 1, "tokens" => 0},
             %{"id" => "code_review", "state" => "passed", "visits" => 1, "time_ms" => 600_000, "tokens" => 500},
             %{"id" => "qa", "state" => "current", "visits" => 2, "tokens" => 300},
             %{"id" => "merging", "visits" => 0},
             %{"id" => "done", "visits" => 0}
           ] = lifecycle["stages"]
  end

  test "a run still working counts its tokens so far in its stage and in the total" do
    :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: "working", issue_identifier: "MT-4", phase: "In Progress"})
    started_at = DateTime.add(DateTime.utc_now(), -600, :second) |> DateTime.truncate(:second)
    moved("working", DateTime.add(started_at, -60, :second), "Todo", "In Progress")
    {:ok, _event} = TicketEvents.record(@repo, "working", "run.started", %{run_id: "r1", run_kind: "implementation"}, at: started_at, run_id: "r1")

    running = %{
      issue_id: "working",
      run_id: "r1",
      identifier: "MT-4",
      repo_key: @repo,
      state: "In Progress",
      session_id: "session-1",
      started_at: started_at,
      total_tokens: 65_000_000,
      last_codex_event: nil,
      last_codex_message: nil,
      last_codex_timestamp: nil
    }

    snapshot = %{
      running: [running],
      retrying: [],
      rate_limits: nil,
      repositories: [],
      dispatch_skipped: [],
      watching: []
    }

    orchestrator = start_supervised!(%{id: RunningOrchestrator, start: {RunningOrchestrator, :start_link, [snapshot]}})

    assert {:ok, %{lifecycle: lifecycle}} = SymphonyElixirWeb.Presenter.issue_payload("MT-4", orchestrator, 1_000)
    assert lifecycle.tokens.total == 65_000_000
    assert %{tokens: 65_000_000, agent_time_ms: agent_time_ms} = Enum.find(lifecycle.stages, &(&1.id == "coding"))
    assert agent_time_ms >= 600_000
  end

  test "each of the state's issues carries the same lifecycle and phase path" do
    :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: "watched", issue_identifier: "MT-2", phase: "Rework"})
    facts = %Facts{phase: :rework, ci: :pending, pr: :open, pr_number: 741}
    :ok = RunStore.put_ticket_pr_watch(@repo, "watched", "MT-2", %{facts: facts, head_sha: "abc1234"})
    moved("watched", ~U[2026-10-30 09:00:00Z], "Todo", "In Progress")
    moved("watched", ~U[2026-10-30 10:00:00Z], "In Progress", "Code Review")
    moved("watched", ~U[2026-10-30 10:30:00Z], "Code Review", "Rework")

    assert %{"issues" => [issue]} = build_conn() |> get("/api/v1/state") |> json_response(200)

    assert %{"identifier" => "MT-2", "lifecycle" => %{"current" => "coding"} = lifecycle, "phase_path" => %{"current" => "Rework"}} = issue
    assert %{"state" => "current", "visits" => 2} = Enum.find(lifecycle["stages"], &(&1["id"] == "coding"))
    assert %{"state" => "sent_back", "visits" => 1} = Enum.find(lifecycle["stages"], &(&1["id"] == "code_review"))
  end

  test "a ticket held in Rework reads Coding paused and QA, which sent it back, sent back" do
    :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: "held", issue_identifier: "MT-5", phase: "Rework"})
    {:ok, _pause} = Pauses.set({:ticket, @repo, "held"}, Pauses.ticket_reason(:dependency, "MT-2"))
    moved("held", ~U[2026-10-30 10:00:00Z], "In Progress", "QA")
    moved("held", ~U[2026-10-30 10:30:00Z], "QA", "Rework")

    assert %{"lifecycle" => %{"current" => "coding", "stages" => stages}} = read("MT-5")
    assert ["paused", "not_yet", "sent_back", "not_yet", "not_yet"] = Enum.map(stages, & &1["state"])
  end

  test "a ticket its repository's pause keeps off every run reads its stage paused" do
    :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: "repo-held", issue_identifier: "MT-6", phase: "In Progress"})
    moved("repo-held", ~U[2026-10-30 10:00:00Z], "Todo", "In Progress")

    skipped = %{
      issue_id: "repo-held",
      identifier: "MT-6",
      repo_key: @repo,
      state: "In Progress",
      rule: :repository_pause,
      reason: "the repository is paused by you since 2026-10-30 12:00 UTC: host runs die at runner start",
      since: ~U[2026-10-30 12:00:00Z]
    }

    snapshot = %{running: [], retrying: [], rate_limits: nil, repositories: [], dispatch_skipped: [skipped]}
    orchestrator = start_supervised!(%{id: RunningOrchestrator, start: {RunningOrchestrator, :start_link, [snapshot]}})

    assert {:ok, %{situation: %{kind: "paused_by_rule", run: nil}, lifecycle: lifecycle}} =
             SymphonyElixirWeb.Presenter.issue_payload("MT-6", orchestrator, 1_000)

    assert lifecycle.current == "coding"
    assert ["paused", "not_yet", "not_yet", "not_yet", "not_yet"] = Enum.map(lifecycle.stages, & &1.state)
  end
end
