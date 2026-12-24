defmodule SymphonyElixir.RemoteRuns.RunnerLossTest do
  # A remote run whose runner is gone, as its host reports it, ends lost
  # (SymphonyElixir.RemoteRuns.RunnerLoss): through the host's report, and once at Symphony's startup
  # from each host's last stored report.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.{Infrastructure, TicketEvents}
  alias SymphonyElixir.Infrastructure.{CommandStream, Host, Store}
  alias SymphonyElixir.RemoteRuns.{Control, Dispatcher, Placement, RefusedReports, RunnerLoss, RunToken}

  @repo_key "web"
  @issue_id "issue-1"

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    host_id = host!()
    {:ok, _report} = report(host_id, nil)
    %{host_id: host_id, host: Store.read(fn -> Store.get(Host, host_id) end)}
  end

  defp host! do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "host-#{System.unique_integer([:positive])}", agent_version: "0.1.4"})
    host.id
  end

  defp report(host_id, runs) do
    report = %{status: "live", services: %{}, machine: %{}, capacity: %{host_kind: "linux", slots_total: 2, slots_used: 1}}
    Infrastructure.report_host(host_id, if(runs, do: Map.put(report, :runs, runs), else: report))
  end

  # A run on `host_id`, dispatched now: its spec kept, its token minted and its dispatch recorded.
  defp run!(run_id, host_id) do
    ticket = %{repo_key: @repo_key, issue_id: @issue_id, identifier: "SY-1"}
    :ok = RunStore.put_run_spec(run_id, %{run_id: run_id, host_id: host_id, kind: "implementation", ticket: ticket})
    {token, _digest} = RunToken.mint(run_id)
    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "run.dispatched", %{run_id: run_id, host_id: host_id, kind: "implementation"}, run_id: run_id)
    token
  end

  defp finished(run_id), do: TicketEvents.query(@issue_id, types: ["run.finished"], run_id: run_id, limit: :all)
  defp later(seconds), do: DateTime.add(DateTime.utc_now(), seconds, :second)

  test "a host that reports a run's runner gone ends it lost: its token revoked, its spec forgotten, so its ticket goes on", %{host_id: host_id} do
    token = run!("run-1", host_id)
    run!("run-2", host_id)

    runs = [%{run_id: "run-1", runner_gone: true}, %{run_id: "run-2", runner_gone: false}]
    capture_log(fn -> assert {:ok, _host} = report(host_id, runs) end)

    assert [%{payload: %{outcome: "lost", error: error, ended_because: "runner_gone"}}] = finished("run-1")
    assert error =~ "The runner of run run-1 on host host-"
    assert RunStore.get_run_spec("run-1") == nil
    assert RunToken.verify("run-1", token) == :error

    # Its runner answers: the run goes on.
    assert finished("run-2") == []
    assert %{run_id: "run-2"} = RunStore.get_run_spec("run-2")

    assert %{last_report: %{"runs" => [%{"run_id" => "run-1", "runner_gone" => true}, %{"run_id" => "run-2", "starting" => false}]}} =
             Store.read(fn -> Store.get(Host, host_id) end)
  end

  test "a runner gone with its sandbox out of memory is lost saying so", %{host_id: host_id} do
    run!("run-1", host_id)
    run!("run-2", host_id)
    unreadable = %{run_id: "run-2", runner_gone: true, out_of_memory_mb: "all"}
    runs = [%{run_id: "run-1", runner_gone: true, out_of_memory_mb: 4096}, unreadable]
    capture_log(fn -> assert {:ok, _host} = report(host_id, runs) end)

    assert [%{payload: %{outcome: "lost", error: error, ended_because: "out_of_memory"}}] = finished("run-1")
    assert error =~ "is gone, and the system killed a process of its sandbox, which had used all of its 4 GB of memory."
    assert [%{payload: %{ended_because: "runner_gone"}}] = finished("run-2")
  end

  test "a runner its host saw end is lost with its exit status and the end of what it printed as why", %{host_id: host_id} do
    for run_id <- ~w(run-1 run-2 run-3 run-4), do: run!(run_id, host_id)
    long = String.duplicate("x", 5_000) <> "\nthe last line"

    runs = [
      %{run_id: "run-1", runner_gone: true, runner_end: %{status: "exit status 1", output: "** (RuntimeError) default CA trust store not available\n"}},
      %{run_id: "run-2", runner_gone: true, runner_end: %{"status" => "signal: killed", "output" => ""}},
      %{run_id: "run-3", runner_gone: true, runner_end: %{status: "exit status 1", output: long}},
      # An end that is not one says nothing: the run is lost as a gone runner's is.
      %{run_id: "run-4", runner_gone: true, runner_end: %{status: 1, output: ["x"]}}
    ]

    capture_log(fn -> assert {:ok, _host} = report(host_id, runs) end)

    assert [%{payload: %{outcome: "lost", error: error, ended_because: "runner_ended", runner_status: "exit status 1"}}] = finished("run-1")
    assert error =~ ~r/\AThe runner of run run-1 on host host-\S+ ended \(exit status 1\) without reporting the run's end\. Its last output:\n/
    assert String.ends_with?(error, "** (RuntimeError) default CA trust store not available")

    assert [%{payload: %{error: error, runner_status: "signal: killed"}}] = finished("run-2")
    assert String.ends_with?(error, "ended (signal: killed) without reporting the run's end. It printed nothing.")

    # The reason fits a run's error: the output's end is kept.
    assert [%{payload: %{error: error}}] = finished("run-3")
    assert String.length(error) == 1_900
    assert String.ends_with?(error, "x\nthe last line")

    assert [%{payload: %{error: error}}] = finished("run-4")
    assert error =~ "is gone: its sandbox runs no runner"

    assert %{last_report: %{"runs" => [%{"runner_end" => %{"status" => "exit status 1", "output" => "** (RuntimeError)" <> _}}, _, %{"runner_end" => %{"output" => kept}}, run_4]}} =
             Store.read(fn -> Store.get(Host, host_id) end)

    assert String.length(kept) == 4_000
    refute Map.has_key?(run_4, "runner_end")
  end

  test "a run the host does not list is lost once its start no longer waits and its grace passed", %{host_id: host_id, host: host} do
    run!("run-1", host_id)

    # Just dispatched: it may still be on its way to the host.
    assert RunnerLoss.after_host_report(host, [], DateTime.utc_now()) == :ok
    assert finished("run-1") == []

    # Its run.start still waits for the agent to take it: the host may be pulling its image.
    {:ok, command_id} = CommandStream.send(host_id, %{type: "run.start", run_id: "run-1"})
    assert CommandStream.pending?(host_id, "run-1", "run.start")
    assert RunnerLoss.after_host_report(host, [], later(600)) == :ok
    assert finished("run-1") == []

    {:ok, _command} = CommandStream.ack(host_id, command_id)
    refute CommandStream.pending?(host_id, "run-1", "run.start")
    capture_log(fn -> assert RunnerLoss.after_host_report(host, [], later(600)) == :ok end)
    assert [%{payload: %{outcome: "lost", error: error, ended_because: "run_missing"}}] = finished("run-1")
    assert error =~ "has no run run-1"
  end

  test "a run the host lists as starting is never lost, however long its start takes and with no run.start pending", %{host_id: host_id} do
    run!("run-1", host_id)
    refute CommandStream.pending?(host_id, "run-1", "run.start")

    # Symphony restarted while the host pulled the run's image: its report says the run is on its way.
    assert {:ok, _host} = report(host_id, [%{run_id: "run-1", starting: true, runner_gone: false}])
    host = Store.read(fn -> Store.get(Host, host_id) end)
    assert %{last_report: %{"runs" => [%{"run_id" => "run-1", "starting" => true, "runner_gone" => false}]}} = host
    assert RunnerLoss.after_host_report(host, host.last_report["runs"], later(3_600)) == :ok
    assert finished("run-1") == []
    assert %{run_id: "run-1"} = RunStore.get_run_spec("run-1")
  end

  test "a run.start the host's agent declines ends its run lost with the agent's reason; another host's run is left alone", %{host_id: host_id} do
    run!("run-1", host_id)
    other = host!()
    run!("run-other", other)
    {:ok, command_id} = CommandStream.send(host_id, %{type: "run.start", run_id: "run-1"})
    {:ok, other_command_id} = CommandStream.send(host_id, %{type: "run.start", run_id: "run-other"})

    capture_log(fn ->
      assert {:ok, _command} = Control.decline(host_id, command_id, "sandbox formbricks-SY-1: docker: pull access denied for run:abc")
      assert {:ok, _command} = Control.decline(host_id, other_command_id, "not mine")
    end)

    assert [%{payload: %{outcome: "lost", error: error, ended_because: "start_declined"} = payload}] = finished("run-1")
    assert error =~ ~r/^Host host-\d+ did not start run run-1: sandbox formbricks-SY-1: docker: pull access denied/
    # A transient decline is a loss like any other.
    refute Map.has_key?(payload, :start_refused)
    refute CommandStream.pending?(host_id, "run-1", "run.start")
    assert finished("run-other") == []
    assert %{run_id: "run-other"} = RunStore.get_run_spec("run-other")
  end

  test "a run whose runner never reached Symphony ends lost in its start step, its runner stopped; another host's run is left alone", %{host_id: host_id} do
    run!("run-1", host_id)
    other = host!()
    run!("run-other", other)

    capture_log(fn ->
      assert RunnerLoss.runner_unreached(host_id, "run-1", "The runner could not reach Symphony") == :ok
      assert RunnerLoss.runner_unreached(host_id, "run-other", "The runner could not reach Symphony") == :ok
      # A run that ended already is left alone.
      assert RunnerLoss.runner_unreached(host_id, "run-1", "again") == :ok
    end)

    assert [%{payload: %{outcome: "lost", error: "Start the runner failed: The runner could not reach Symphony", ended_because: "runner_unreached"} = payload}] =
             finished("run-1")

    refute Map.has_key?(payload, :start_refused)
    assert CommandStream.pending?(host_id, "run-1", "run.stop")
    assert finished("run-other") == []
  end

  test "a run.start declined for good ends its run lost, marked as a start its host refused", %{host_id: host_id} do
    run!("run-1", host_id)
    {:ok, command_id} = CommandStream.send(host_id, %{type: "run.start", run_id: "run-1"})

    capture_log(fn ->
      assert {:ok, _command} = Control.decline(host_id, command_id, "this host has no runner cache", {:permanent, "2026-12-08T10:00:00Z"})
    end)

    assert [%{payload: %{outcome: "lost", start_refused: true, error: error}}] = finished("run-1")
    assert error =~ "did not start run run-1: this host has no runner cache"
  end

  test "a host that says nothing of its runs, a run of another host and a run whose dispatch is not recorded end nothing", %{host_id: host_id, host: host} do
    run!("run-1", host_id)
    other = host!()
    run!("run-other", other)
    :ok = RunStore.put_run_spec("run-unrecorded", %{run_id: "run-unrecorded", host_id: host_id, ticket: %{repo_key: @repo_key, issue_id: "issue-unrecorded"}})
    :ok = RunStore.put_run_spec("run-no-ticket", %{run_id: "run-no-ticket", host_id: host_id})

    assert {:ok, _host} = report(host_id, nil)
    assert RunnerLoss.after_host_report(host, nil, later(600)) == :ok
    assert RunnerLoss.after_host_report(host, [%{"run_id" => "run-1", "runner_gone" => false}], later(600)) == :ok

    assert finished("run-1") == []
    assert finished("run-other") == []
    assert %{} = RunStore.get_run_spec("run-unrecorded")
    assert %{} = RunStore.get_run_spec("run-no-ticket")
  end

  test "a loss that cannot be recorded is logged", %{host_id: host_id, host: host} do
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host_id, ticket: %{}})

    log = capture_log(fn -> RunnerLoss.after_host_report(host, [%{"run_id" => "run-1", "runner_gone" => true}], DateTime.utc_now()) end)
    assert log =~ "Lost run run-1 on host #{host_id} was not ended as lost"
  end

  defp silent_since!(host_id, at) do
    stored = %{last_reported_at: DateTime.to_iso8601(at)}
    {:ok, host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host_id, stored, DateTime.utc_now()), do: {:ok, host, []} end)
    host
  end

  test "a host silent past the window ends its runs lost; silence counts from Symphony's start at the earliest", %{host_id: host_id} do
    run!("run-1", host_id)
    reporting = host!()
    {:ok, _report} = report(reporting, nil)
    run!("run-reporting", reporting)
    now = DateTime.utc_now()
    silent_since!(host_id, DateTime.add(now, -11, :minute))

    # Symphony started five minutes ago: the host could not report before.
    assert RunnerLoss.after_silence(now, since: DateTime.add(now, -5, :minute)) == :ok
    assert finished("run-1") == []

    capture_log(fn -> assert RunnerLoss.after_silence(now, since: DateTime.add(now, -1, :hour)) == :ok end)
    assert [%{payload: %{outcome: "lost", error: error, ended_because: "host_silent"}}] = finished("run-1")
    assert error =~ "has not reported for 11 minutes"
    assert finished("run-reporting") == []
    # A runner that outlived the silence is stopped before the ticket's next run starts there.
    assert CommandStream.pending?(host_id, "run-1", "run.stop")
    refute CommandStream.pending?(reporting, "run-reporting", "run.stop")

    # By default silence counts from Symphony's start, a moment ago here; a host that never
    # reported counts from it too.
    run!("run-never", host_id)
    never = %{last_reported_at: nil, enrolled_at: nil}
    {:ok, _host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host_id, never, now), do: {:ok, host, []} end)
    assert RunnerLoss.after_silence(DateTime.utc_now()) == :ok
    assert finished("run-never") == []
    capture_log(fn -> assert RunnerLoss.after_silence(now, since: DateTime.add(now, -1, :hour)) == :ok end)
    assert [%{payload: %{outcome: "lost"}}] = finished("run-never")
    silent_since!(host_id, DateTime.add(now, -11, :minute))

    # The poll's trigger, in a task.
    run!("run-2", host_id)

    capture_log(fn ->
      assert RunnerLoss.start_silence_check(since: DateTime.add(now, -1, :hour)) == :ok
      assert_eventually(fn -> finished("run-2") != [] end)
    end)
  end

  test "a silence while Symphony did not answer at its own address ends no run, and counts anew from then", %{host_id: host_id} do
    on_exit(fn -> :persistent_term.erase({RunnerLoss, :unanswered_at}) end)
    run!("run-1", host_id)
    now = DateTime.utc_now()
    silent_since!(host_id, DateTime.add(now, -11, :minute))
    check = fn at, answer -> RunnerLoss.after_silence(at, since: DateTime.add(now, -1, :hour), answers_from_outside: fn -> answer end) end

    # The house's internet is out: no host can report, whatever it runs.
    log = capture_log(fn -> assert check.(now, {:error, "Timed out"}) == :ok end)
    assert log =~ "Symphony does not answer at its own address: their runs go on"
    assert finished("run-1") == []

    # It is back: the host has its ten minutes again, and ends its runs only when it says nothing in them.
    assert check.(DateTime.add(now, 9, :minute), :ok) == :ok
    assert finished("run-1") == []
    capture_log(fn -> assert check.(DateTime.add(now, 11, :minute), :ok) == :ok end)
    assert [%{payload: %{outcome: "lost", ended_because: "host_silent"}}] = finished("run-1")
  end

  test "a silence check with no task supervisor up (Symphony stopping) is skipped and logged" do
    assert :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, SymphonyElixir.TaskSupervisor)
    on_exit(fn -> Supervisor.restart_child(SymphonyElixir.Supervisor, SymphonyElixir.TaskSupervisor) end)

    assert capture_log(fn -> assert RunnerLoss.start_silence_check() == :ok end) =~ "The runs of silent hosts were not checked at this poll"
  end

  test "a run whose reports Symphony refused past the window ends lost; a refusal of an ended run is forgotten", %{host_id: host_id} do
    now = DateTime.utc_now()
    token = run!("run-refused", host_id)
    run!("run-recent", host_id)
    :ok = RefusedReports.refused("run-refused", DateTime.add(now, -11, :minute))
    :ok = RefusedReports.refused("run-recent", DateTime.add(now, -1, :minute))
    :ok = RefusedReports.refused("run-ended", DateTime.add(now, -11, :minute))

    # The host reports: only the refusal ends the run.
    capture_log(fn -> assert RunnerLoss.after_silence(now) == :ok end)
    assert [%{payload: %{outcome: "lost", error: error, ended_because: "reports_refused"}}] = finished("run-refused")
    assert error == "Symphony could not store the reports of run run-refused for 11 minutes: the run cannot report its end."
    assert RunToken.verify("run-refused", token) == :error
    assert finished("run-recent") == []
    refute Map.has_key?(RefusedReports.all(), "run-ended")

    for run_id <- ["run-refused", "run-recent"], do: RefusedReports.taken(run_id)
  end

  test "hosts or specs Symphony cannot read end nothing and forget no refusal", %{host_id: host_id} do
    now = DateTime.utc_now()
    run!("run-1", host_id)
    :ok = RefusedReports.refused("run-1", later(3_540))

    log =
      capture_log(fn ->
        table_unreadable(:symphony_infrastructure_hosts, [:id, :record], fn ->
          assert RunnerLoss.stop_unheard(host_id, "run-1", now: later(3_600)) == :heard
          assert RunnerLoss.after_silence(later(3_600), since: DateTime.add(now, -1, :hour)) == :ok
        end)

        table_unreadable(:symphony_run_store_totals, [:key, :record], fn ->
          assert RunnerLoss.after_silence(later(3_600)) == :ok
          assert %{"run-1" => _since} = RefusedReports.all()
        end)
      end)

    assert log =~ "Symphony could not read the hosts"
    assert log =~ "their specs cannot be read"
    RefusedReports.taken("run-1")
  end

  defp table_unreadable(table, attributes, fun) do
    {:atomic, :ok} = :mnesia.delete_table(table)

    try do
      fun.()
    after
      {:atomic, :ok} = :mnesia.create_table(table, attributes: attributes, disc_copies: [node()])
    end
  end

  test "a run.stop that cannot be queued is logged, and the silence check still ends the host's other runs", %{host_id: host_id} do
    run!("run-1", host_id)
    run!("run-2", host_id)
    now = DateTime.utc_now()
    silent_since!(host_id, DateTime.add(now, -11, :minute))

    log =
      capture_log(fn ->
        assert RunnerLoss.after_silence(now, since: DateTime.add(now, -1, :hour), command_stream: :no_command_stream) == :ok
      end)

    assert [%{payload: %{outcome: "lost"}}] = finished("run-1")
    assert [%{payload: %{outcome: "lost"}}] = finished("run-2")
    assert log =~ "Lost run run-1 on host #{host_id} was not sent run.stop"
    assert log =~ "Lost run run-2 on host #{host_id} was not sent run.stop"

    # Ended, the runs are not checked again: the next poll ends none a second time. The one stop that waits for the
    # host is the one every run's end sends (`Dispatcher.run_ended_on_host/1`).
    capture_log(fn -> assert RunnerLoss.after_silence(now, since: DateTime.add(now, -1, :hour)) == :ok end)
    assert length(finished("run-1")) == 1
    {:ok, pending} = CommandStream.connect(host_id, nil)
    :ok = CommandStream.disconnect(host_id)
    assert [%{type: "run.stop", run_id: "run-1"}, %{type: "run.stop", run_id: "run-2"}] = Enum.sort_by(pending, & &1.run_id)
  end

  describe "a start its host declined because it was full" do
    defp report_sandboxes(host_id, sandboxes) do
      capacity = %{host_kind: "linux", slots_total: 2, slots_used: 2, sandboxes: sandboxes, places_by_runs: true}
      report = %{status: "live", services: %{}, machine: %{}, capacity: capacity, runs: []}
      {:ok, _host} = Infrastructure.report_host(host_id, report)
    end

    test "on a host that does not list the ticket's sandbox made none: the ticket is placed afresh", %{host_id: host_id} do
      report_sandboxes(host_id, ["web-issue-9"])
      run!("run-1", host_id)

      capture_log(fn -> assert RunnerLoss.start_declined(host_id, "run-1", "the host has no place left", :full) == :ok end)

      assert [%{payload: %{outcome: "lost", ended_because: "host_full"}}] = finished("run-1")
      assert [%{payload: %{run_id: "run-1", host_id: ^host_id}}] = TicketEvents.query(@issue_id, types: ["run.removed"])
      assert Placement.sandbox(@issue_id) == nil
    end

    test "on a host that lists the ticket's sandbox keeps the ticket placed there: its work is in it", %{host_id: host_id} do
      {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "run.dispatched", %{run_id: "run-0", host_id: host_id, kind: "implementation"}, run_id: "run-0")
      report_sandboxes(host_id, ["web-issue-1", "web-issue-9"])
      run!("run-1", host_id)

      capture_log(fn -> assert RunnerLoss.start_declined(host_id, "run-1", "the host has no place left", :full) == :ok end)

      assert [%{payload: %{outcome: "lost", ended_because: "host_full"}}] = finished("run-1")
      assert RunStore.get_run_spec("run-1") == nil
      assert TicketEvents.query(@issue_id, types: ["run.removed"]) == []
      assert Placement.sandbox(@issue_id) == %{run_id: "run-1", host_id: host_id}
    end

    test "while the hosts can't be read records no removal: the sandbox may be there", %{host_id: host_id} do
      run!("run-1", host_id)
      declined = fn -> RunnerLoss.start_declined(host_id, "run-1", "the host has no place left", :full) end

      capture_log(fn -> assert run_store_table_unreadable(:symphony_infrastructure_hosts, declined) == :ok end)

      assert [%{payload: %{ended_because: "host_full"}}] = finished("run-1")
      assert TicketEvents.query(@issue_id, types: ["run.removed"]) == []
    end
  end

  test "a stop a silent host cannot hear ends its run stopped; a host that reports hears it", %{host_id: host_id} do
    run!("run-1", host_id)
    now = DateTime.utc_now()
    assert RunnerLoss.stop_unheard(host_id, "run-1", now: now, since: DateTime.add(now, -1, :hour)) == :heard
    assert RunnerLoss.stop_unheard("hst_unknown", "run-1", now: now) == :heard

    silent_since!(host_id, DateTime.add(now, -4, :minute))
    assert RunnerLoss.stop_unheard(host_id, "run-1", now: now, since: DateTime.add(now, -1, :hour)) == :ended
    assert [%{payload: %{outcome: "stopped", error: error, ended_because: "host_silent"}}] = finished("run-1")
    assert error =~ ~r/^Stopped while host host-\d+ was silent/
    assert RunStore.get_run_spec("run-1") == nil

    # Ended already: nothing more is recorded.
    capture_log(fn -> assert RunnerLoss.stop_unheard(host_id, "run-1", now: now, since: DateTime.add(now, -1, :hour)) == :ended end)
    assert length(finished("run-1")) == 1

    # Dispatcher's stop asks too: a host that reported within the window hears the stop, so the run waits for it.
    run!("run-2", host_id)
    silent_since!(host_id, DateTime.add(DateTime.utc_now(), -1, :minute))
    assert Dispatcher.stop("run-2") == :ok
    assert finished("run-2") == []
    assert CommandStream.pending?(host_id, "run-2", "run.stop")
  end

  test "a stop a silent host cannot hear never waits on a batch of the run's reports: the run ends once the batch is through", %{host_id: host_id} do
    run!("run-1", host_id)
    now = DateTime.utc_now()
    silent_since!(host_id, DateTime.add(now, -4, :minute))
    test = self()

    # A batch of the run's reports holds the run's lock while it is applied.
    batch =
      spawn(fn ->
        :global.trans({{SymphonyElixir.RemoteRuns.Report, "run-1"}, self()}, fn ->
          send(test, :batch_applying)
          receive do: (:batch_through -> :ok)
        end)
      end)

    assert_receive :batch_applying
    stopping = Task.async(fn -> RunnerLoss.stop_unheard(host_id, "run-1", now: now, since: DateTime.add(now, -1, :hour)) end)
    assert Task.await(stopping, 1_000) == :ended
    assert finished("run-1") == []

    send(batch, :batch_through)
    assert Enum.any?(1..100, fn _ -> finished("run-1") != [] or (Process.sleep(20) && false) end)
    assert [%{payload: %{outcome: "stopped", ended_because: "host_silent"}}] = finished("run-1")
  end

  test "startup ends the runs each host's last stored report says are gone, once, and ignores a host that never reported its runs", %{host_id: host_id} do
    # The host's last report before Symphony stopped: the runner was gone, its run not yet known here.
    {:ok, _host} = report(host_id, [%{run_id: "run-1", runner_gone: true}])
    run!("run-1", host_id)
    silent = host!()
    run!("run-silent", silent)

    capture_log(fn -> assert RunnerLoss.reconcile() == :ok end)
    assert [%{payload: %{outcome: "lost"}}] = finished("run-1")
    assert finished("run-silent") == []

    # Started in a task at boot.
    run!("run-3", host_id)
    stored = %{last_report: %{"runs" => [%{"run_id" => "run-3", "runner_gone" => true}]}}
    {:ok, _host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host_id, stored, DateTime.utc_now()), do: {:ok, host, []} end)

    capture_log(fn ->
      assert RunnerLoss.start_reconcile() == :ok
      assert_eventually(fn -> finished("run-3") != [] end)
    end)
  end

  defp wait_and_check(check, attempts) do
    Process.sleep(20)
    assert_eventually(check, attempts - 1)
  end

  defp assert_eventually(check, attempts \\ 100) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("the check never held")
      true -> wait_and_check(check, attempts)
    end
  end
end
