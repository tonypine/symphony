defmodule SymphonyElixir.RemoteRuns.SetupStepsTest do
  # A remote run's setup steps (SymphonyElixir.RemoteRuns.SetupSteps): what its host's agent and its
  # runner report, recorded on the ticket as each step begins and ends, and the step the run is on.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.{Infrastructure, TicketEvents}
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, Host, Store}
  alias SymphonyElixir.RemoteRuns.{Control, HostRun, RunToken, SetupSteps}

  @repo_key "web"
  @issue_id "issue-setup"
  @ticket %{repo_key: @repo_key, issue_id: @issue_id}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  defp events(run_id) do
    for event <- TicketEvents.query(@issue_id, types: ["run.setup_step"], run_id: run_id, limit: :all),
        do: {event.payload.step, event.payload.state}
  end

  defp step(name, state, started_at, extra \\ %{}),
    do: Map.merge(%{"step" => name, "state" => state, "started_at" => started_at}, extra)

  test "read keeps the steps that are one and drops the rest" do
    reported = [
      %{"step" => "Pull the run image", "state" => "running", "started_at" => "t1", "bytes_done" => 120, "bytes_total" => 100},
      %{step: "Create the sandbox", state: "failed", started_at: "t2", ended_at: "t3", error: String.duplicate("e", 3_000)},
      %{"step" => "Odd", "state" => "sleeping", "started_at" => "t4"},
      %{"step" => " ", "state" => "done", "started_at" => "t5"},
      %{"step" => "No start", "state" => "done"},
      %{"step" => "Bytes unknown", "state" => "running", "started_at" => "t6", "bytes_done" => 1, "bytes_total" => 0},
      "not a step"
    ]

    assert [pull, create, unknown] = SetupSteps.read(reported)
    assert pull == %{"step" => "Pull the run image", "state" => "running", "started_at" => "t1", "bytes_done" => 100, "bytes_total" => 100}
    assert %{"state" => "failed", "ended_at" => "t3", "error" => error} = create
    assert String.length(error) == 2_000
    refute Map.has_key?(unknown, "bytes_total")
    assert SetupSteps.read(nil) == nil
  end

  test "the host's steps are recorded as they begin and end, once each, and the step the run is on is the last running" do
    setup = SetupSteps.new(@ticket, "run-1", "hst_1")
    assert SetupSteps.view(setup) == %{phase: "setting_up"}

    {setup, true} = SetupSteps.from_host(setup, [step("Download the runner", "cached", "t0", %{"ended_at" => "t0"}), step("Pull the run image", "running", "t1")])
    assert SetupSteps.view(setup) == %{phase: "setting_up", step: "Pull the run image", started_at: "t1"}

    # A pull's bytes move the view, and write no event.
    {setup, true} = SetupSteps.from_host(setup, [step("Download the runner", "cached", "t0"), step("Pull the run image", "running", "t1", %{"bytes_done" => 40, "bytes_total" => 100})])
    assert %{bytes_done: 40, bytes_total: 100} = SetupSteps.view(setup)

    # The same report again says nothing new.
    {setup, false} = SetupSteps.from_host(setup, [step("Download the runner", "cached", "t0"), step("Pull the run image", "running", "t1", %{"bytes_done" => 40, "bytes_total" => 100})])

    {setup, true} =
      SetupSteps.from_host(setup, [
        step("Pull the run image", "done", "t1", %{"ended_at" => "t2"}),
        step("Create the sandbox", "done", "t2", %{"ended_at" => "t3"}),
        step("Start the runner", "running", "t3")
      ])

    assert %{step: "Start the runner"} = SetupSteps.view(setup)

    # The runner reaches Symphony: the agent's late report of the step running changes nothing back.
    {setup, true} = SetupSteps.runner_heard(setup)
    {setup, false} = SetupSteps.runner_heard(setup)
    {setup, _changed} = SetupSteps.from_host(setup, [step("Start the runner", "running", "t3")])

    # The runner's own steps, recorded by its report, are followed; its workspace prepared, the run runs.
    {setup, true} = SetupSteps.from_runner(setup, "run.setup_step", %{step: "Clone the repository", state: "running", started_at: "t4"})
    assert %{step: "Clone the repository"} = SetupSteps.view(setup)
    {setup, false} = SetupSteps.from_runner(setup, "agent.event", %{})
    {setup, true} = SetupSteps.from_runner(setup, "run.prepared", %{})
    {_setup, false} = SetupSteps.from_runner(setup, "run.prepared", %{})

    assert events("run-1") == [
             {"Download the runner", "cached"},
             {"Pull the run image", "running"},
             {"Pull the run image", "done"},
             {"Create the sandbox", "done"},
             {"Start the runner", "running"},
             {"Start the runner", "done"}
           ]
  end

  test "a run taken back after a restart has its setup as the ticket's record holds it" do
    assert SetupSteps.resume(@ticket, "run-none", "hst_1") == SetupSteps.new(@ticket, "run-none", "hst_1")

    setup = SetupSteps.new(@ticket, "run-back", "hst_1")
    {setup, true} = SetupSteps.from_host(setup, [step("Pull the run image", "done", "t1", %{"ended_at" => "t2"}), step("Start the runner", "running", "t3")])

    # The run is where its last recorded step left it: its runner starting, which the wait goes on with.
    resumed = SetupSteps.resume(@ticket, "run-back", "hst_1")
    assert resumed.steps == setup.steps
    assert SetupSteps.view(resumed) == %{phase: "setting_up", step: "Start the runner", started_at: "t3"}
    assert SetupSteps.awaiting_runner?(resumed)

    # A step that ended leaves the run on none, and a prepared workspace has it running.
    {_setup, true} = SetupSteps.runner_heard(setup)
    assert SetupSteps.view(SetupSteps.resume(@ticket, "run-back", "hst_1")) == %{phase: "setting_up"}

    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "run.setup_step", %{run_id: "run-back", step: "Clone the repository", state: "running", started_at: "t4"}, run_id: "run-back")
    assert %{step: "Clone the repository"} = SetupSteps.view(SetupSteps.resume(@ticket, "run-back", "hst_1"))
    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "run.prepared", %{run_id: "run-back"}, run_id: "run-back")
    assert SetupSteps.view(SetupSteps.resume(@ticket, "run-back", "hst_1")) == %{phase: "running"}

    # A record that cannot be read gives the setup of a run nothing was reported of.
    unread = run_store_table_unreadable(:symphony_run_store_ticket_events, fn -> SetupSteps.resume(@ticket, "run-back", "hst_1") end)
    assert unread == SetupSteps.new(@ticket, "run-back", "hst_1")
  end

  test "a runner that never reached Symphony fails its start step once; with none starting, nothing fails" do
    setup = SetupSteps.new(@ticket, "run-5", "hst_1")
    refute SetupSteps.awaiting_runner?(setup)
    assert {^setup, false} = SetupSteps.runner_unreached(setup)

    {setup, true} = SetupSteps.from_host(setup, [%{"step" => "Start the runner", "state" => "running", "started_at" => "t1"}])
    assert SetupSteps.awaiting_runner?(setup)

    {setup, true} = SetupSteps.runner_unreached(setup)
    refute SetupSteps.awaiting_runner?(setup)
    assert {_setup, false} = SetupSteps.runner_unreached(setup)

    assert [%{payload: %{state: "running"}}, %{payload: %{state: "failed", error: "The runner could not reach Symphony", started_at: "t1"}}] =
             RunStore.list_ticket_events(@issue_id, types: ["run.setup_step"], run_id: "run-5")
  end

  test "a step the ticket cannot record is logged" do
    setup = SetupSteps.new(%{repo_key: @repo_key, issue_id: @issue_id}, "run-2", nil)
    log = capture_log(fn -> SetupSteps.from_host(setup, [step("Pull the run image", "sleeping", "t1")]) end)
    assert log =~ "setup step Pull the run image (sleeping) was not recorded"
  end

  test "a start declined in a step records the step failed from its start, and the run's end names it" do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "setup-host", agent_version: "0.1.4"})
    :ok = RunStore.put_run_spec("run-3", %{run_id: "run-3", host_id: host.id, kind: "implementation", ticket: Map.put(@ticket, :identifier, "SY-3")})
    {_token, _digest} = RunToken.mint("run-3")
    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "run.dispatched", %{run_id: "run-3", host_id: host.id, kind: "implementation"}, run_id: "run-3")

    setup = SetupSteps.new(@ticket, "run-3", host.id)
    {_setup, true} = SetupSteps.from_host(setup, [step("Pull the run image", "running", "2026-12-09T10:00:00Z")])

    {:ok, command_id} = CommandStream.send(host.id, %{type: "run.start", run_id: "run-3"})
    capture_log(fn -> assert {:ok, _command} = Control.decline(host.id, command_id, "no space left on device", :transient, "Pull the run image") end)

    assert [_running, failed] = TicketEvents.query(@issue_id, types: ["run.setup_step"], run_id: "run-3", limit: :all)
    assert %{state: "failed", started_at: "2026-12-09T10:00:00Z", error: "no space left on device"} = failed.payload

    assert [%{payload: %{error: error}}] = TicketEvents.query(@issue_id, types: ["run.finished"], run_id: "run-3", limit: :all)
    assert error =~ "Pull the run image failed: no space left on device"
  end

  test "a decline naming no step, or of a run Symphony forgot, records no step" do
    assert SetupSteps.declined("hst_1", "run-gone", "Pull the run image", "boom") == :ok
    assert SetupSteps.declined("hst_1", "run-gone", nil, "boom") == :ok
    assert events("run-gone") == []
  end

  defp host!(attrs) do
    host = Entity.new(Host, Map.merge(%{created_by: "person"}, attrs), DateTime.utc_now())
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Host, host), []} end)
    host.id
  end

  test "a host is named by its own name and its machine's" do
    machine = host!(%{name: "tonypine-m2", kind: "machine"})
    vm = host!(%{name: "symphony-host", kind: "host", machine_id: machine})
    orphan = host!(%{name: "orphan-host", kind: "host", machine_id: "hst_gone"})

    assert Infrastructure.host_name(vm) == "symphony-host (tonypine-m2)"
    assert Infrastructure.host_name(orphan) == "orphan-host"
    assert Infrastructure.host_name(machine) == "tonypine-m2"
    assert Infrastructure.host_name(host!(%{kind: "host"})) == nil
    assert Infrastructure.host_name("hst_unknown") == nil
  end

  test "a host report keeps each run's setup steps and hands them to the run's waiting task" do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "steps-host", agent_version: "0.1.4"})
    {:ok, _owner} = Registry.register(HostRun, "run-5", nil)

    steps = [%{step: "Pull the run image", state: "running", started_at: "t1", bytes_done: 1, bytes_total: 2}]
    report = %{status: "live", services: %{}, machine: %{}, capacity: %{host_kind: "linux", slots_total: 2, slots_used: 1}}

    capture_log(fn ->
      {:ok, stored} = Infrastructure.report_host(host.id, Map.put(report, :runs, [%{run_id: "run-5", starting: true, setup_steps: steps}, %{run_id: "run-6", starting: true}]))
      assert [%{"run_id" => "run-5", "setup_steps" => [%{"step" => "Pull the run image", "bytes_done" => 1}]}, run_6] = stored.last_report["runs"]
      refute Map.has_key?(run_6, "setup_steps")
    end)

    assert_received {HostRun, :setup, "run-5", {:setup_steps, [%{"step" => "Pull the run image"}]}}
  end

  test "the waiting task follows the run's setup and tells the orchestrator what changed" do
    {:ok, _owner} = Registry.register(HostRun, "run-4", nil)
    :ok = HostRun.notify_setup_steps("run-4", [step("Pull the run image", "running", "t1")])
    :ok = HostRun.notify_setup("run-4", "run.prepared", %{})
    :ok = HostRun.notify_runner_heard("run-4")

    assert_received {HostRun, :setup, "run-4", {:setup_steps, [%{"step" => "Pull the run image"}]}}
    assert_received {HostRun, :setup, "run-4", {:runner_setup, "run.prepared", %{}}}
    assert_received {HostRun, :setup, "run-4", :runner_heard}
  end
end
