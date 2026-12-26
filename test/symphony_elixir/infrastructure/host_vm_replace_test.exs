defmodule SymphonyElixir.Infrastructure.HostVmReplaceTest do
  # Replace… on a host VM (SymphonyElixir.Infrastructure.HostVmReplace): each stage kept on the host before it acts, so
  # Symphony's restart goes on from it; refused while a site or its data is on the VM.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DirectorMoves, HostDispatchDouble, Infrastructure, TicketEvents}
  alias SymphonyElixir.Infrastructure.{CommandStream, Host, HostVmReplace, Move, Runner, Secret, Store}
  alias SymphonyElixir.RemoteRuns.RunnerLoss

  @ticket %{repo_key: "web", issue_id: "issue-1", identifier: "SY-1"}

  setup do
    :ok = RunStore.clear()
    # The runs that save a ticket's work come to the test (`Dispatcher.save_work/3`).
    HostDispatchDouble.install()
    root = Path.join(System.tmp_dir!(), "replace-saved-#{System.unique_integer([:positive])}")
    Application.put_env(:symphony_elixir, :saved_work_root, root)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :saved_work_root)
      File.rm_rf(root)
      RunStore.clear()
    end)

    %{root: root}
  end

  test "a VM is replaced stage by stage, each surviving Symphony's restart, its ticket's work saved first", %{root: root} do
    machine = machine!()
    host = host_vm!(machine, ["web-issue-1"])
    {:ok, []} = CommandStream.connect(machine.id, nil)
    # A run of the ticket is on it.
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host.id, kind: "implementation", ticket: @ticket})
    {:ok, _event} = TicketEvents.record("web", "issue-1", "run.dispatched", %{run_id: "run-1", host_id: host.id, kind: "implementation"}, run_id: "run-1")

    offer = Infrastructure.replace_offer(get(host))
    assert %{title: "Replace symphony-host?", action: "Replace", message: message} = offer
    assert message == "It takes no new work, finishes what it runs, and is made again from the saved copy.\nThe work of its 1 ticket is saved first."
    assert {:error, {:replace_changed, ^offer}} = DirectorMoves.replace_host(host.id, confirmed: "other")

    assert {:ok, replacing} = DirectorMoves.replace_host(host.id, by: "Tony", confirmed: offer.digest)
    assert %{"stage" => "wait_for_jobs", "by" => "Tony", "waiting" => "1 run or job left"} = replacing.vm_replace
    assert Infrastructure.host_status(get(host)) == "Replacing: 1 run or job left"
    assert Infrastructure.host_draining?(get(host))
    assert Infrastructure.replace_offer(get(host)) == nil
    assert "infrastructure.host_vm_replace" in event_types()

    # Symphony restarts: the stage is where it was kept.
    :ok = HostVmReplace.advance_all(DateTime.utc_now())
    assert get(host).vm_replace["stage"] == "wait_for_jobs"

    # The run ends without saving (an older runner): the replace sends a run that saves its ticket's work, once.
    :ok = RunStore.delete_run_spec("run-1")
    :ok = Infrastructure.after_run_finished(host.id)
    assert %{"stage" => "save", "waiting" => "saving 1 ticket's work"} = get(host).vm_replace
    assert_received {:save_asked, save_run, %{repo_key: "web", issue_id: "issue-1"}, host_id} when host_id == host.id
    :ok = HostVmReplace.advance_all(DateTime.utc_now())
    refute_received {:save_asked, _run, _ticket, _host_id}

    # It saved it: the VM is deleted, its recreate asked once.
    :ok = RunStore.delete_run_spec(save_run)
    saved = Path.join([root, "web", "issue-1", save_run])
    File.mkdir_p!(saved)
    File.write!(Path.join(saved, "saved.json"), Jason.encode!(%{run_id: save_run, host_kind: "linux", pieces: []}))
    {:ok, _host} = report!(host)
    assert %{"stage" => "copy", "recreate_id" => step_id} = get(host).vm_replace
    assert_receive {CommandStream, :command, %{type: "vm.recreate", step_id: ^step_id}}
    assert Infrastructure.host_status(get(host)) == "Replacing: copying"

    :ok = HostVmReplace.advance_all(DateTime.utc_now())
    refute_receive {CommandStream, :command, %{type: "vm.recreate"}}, 50

    # The machine makes the new VM from its copy, whose agent enrols and runs its checks.
    assert {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: step_id)
    {:ok, _machine} = Infrastructure.report_host(machine.id, machine_report(%{"last_command" => %{"type" => "vm.recreate", "ok" => true, "step_id" => step_id}}))
    assert get(host).vm_replace["stage"] == "identity"
    :ok = HostVmReplace.advance_all(DateTime.utc_now())
    assert get(host).vm_replace["stage"] == "identity"

    enrolled!(host)
    {:ok, _host} = report!(host, %{"vm_check" => %{"state" => "running"}})
    assert %{"stage" => "proof"} = get(host).vm_replace
    assert Infrastructure.host_status(get(host)) == "Replacing: checking"

    {:ok, _host} = report!(host, %{"vm_check" => %{"state" => "failed", "failed" => "the desktop test"}})
    assert get(host).vm_replace["waiting"] == "check failed"

    {:ok, _host} = report!(host, %{"vm_check" => %{"state" => "passed"}})
    assert get(host).vm_replace == nil
    refute Infrastructure.host_draining?(get(host))
    assert "infrastructure.host_vm_replaced" in event_types()
  end

  test "a VM with a site or its kept data is not replaced; what comes before it is deleted stops the replace" do
    machine = machine!()
    site = host_vm!(machine, [], [%{"name" => "web-prod", "containers" => 2}])

    assert %{action: "", title: "symphony-host can't be replaced", message: "A site or its data is on it. Move it first.\n" <> _what} =
             Infrastructure.replace_offer(get(site))

    assert {:error, {:replace_refused, "A site or its data is on it" <> _rest} = refusal} = Infrastructure.replace_host_vm(site.id, "Tony", [], "x")
    assert Infrastructure.refusal_message(refusal) =~ "Move it first."

    other = host_vm!(machine!("tony-mac"), [])
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    move = %{id: "mov-1", environment_id: "env-1", from_host_id: other.id, to_host_id: site.id, old_copy: "kept", state: "done", stage: "done", created_at: now, updated_at: now}
    {:ok, _, []} = Store.write(fn -> with :ok <- Store.insert(Move, move), do: {:ok, move, []} end)
    assert %{action: "", message: "The old copy of a site's data is still on it" <> _rest} = Infrastructure.replace_offer(get(other))

    # A VM that holds nothing starts, and a site put on it before its delete stops the replace there.
    clean = host_vm!(machine!("tony-pc-2"), [])
    {:ok, host} = Infrastructure.replace_host_vm(clean.id, "Tony", [], Infrastructure.replace_offer(get(clean)).digest)
    assert %{"stage" => "copy", "recreate_id" => _asked} = host.vm_replace
    stopped = host_vm!(machine!("tony-pc-3"), [])
    :ok = set_replace!(stopped, %{"stage" => "delete", "by" => "Tony", "at" => now, "stage_at" => now})
    {:ok, _host} = report!(stopped, %{}, [%{"name" => "web-prod", "containers" => 1}])
    assert %{"stopped" => "A site or its data is on it" <> _rest} = get(stopped).vm_replace
    assert Infrastructure.host_status(get(stopped)) =~ "Replace stopped: A site or its data is on it"
    assert "infrastructure.host_vm_replace_stopped" in event_types()
    # The VM works again, and Replace… is offered again, once what stopped it is gone.
    refute Infrastructure.host_draining?(get(stopped))
    assert %{action: ""} = Infrastructure.replace_offer(get(stopped))
    # The stop is kept while the site is on it, and goes with it: the VM's status no longer says a replace stopped.
    {:ok, _host} = report!(stopped, %{}, [%{"name" => "web-prod", "containers" => 1}])
    assert %{"stopped" => _why, "stopped_over" => "site"} = get(stopped).vm_replace
    {:ok, _host} = report!(stopped)
    assert get(stopped).vm_replace == nil
    assert Infrastructure.host_status(get(stopped)) == nil
    assert %{action: "Replace"} = Infrastructure.replace_offer(get(stopped))
    assert {:ok, _host} = HostVmReplace.advance(stopped.id, DateTime.utc_now())
    assert HostVmReplace.advance("no-host", DateTime.utc_now()) == {:error, {:unknown_host, "no-host"}}

    # A recreate the machine's VM can't take stops the replace with why.
    refused = host_vm!(machine!("tony-pc-4"), [])
    set!(refused, %{stopped_by: %{"by" => "Tony"}})
    :ok = set_replace!(refused, %{"stage" => "delete", "by" => "Tony", "at" => now, "stage_at" => now})
    later = DateTime.to_iso8601(DateTime.utc_now())
    :ok = set_replace!(refused, %{"stage" => "delete", "by" => "Tony", "at" => later, "stage_at" => later})

    assert {:ok, %{vm_replace: %{"stopped" => "its recreate was refused: symphony-host is stopped: start it first."}}} =
             HostVmReplace.advance(refused.id, DateTime.utc_now())

    # A recreate that failed is of the VM as it is: the stop stays until the VM is recreated. So does an older build's
    # stop past `save`, which says nothing of what it was over.
    assert {:ok, %{vm_replace: %{"stopped" => _why, "stopped_over" => "recreate"}}} = HostVmReplace.advance(refused.id, DateTime.utc_now())
    :ok = set_replace!(refused, %{"stage" => "delete", "by" => "Tony", "at" => later, "stage_at" => later, "stopped" => "its recreate was refused"})
    assert {:ok, %{vm_replace: %{"stopped" => "its recreate was refused"}}} = HostVmReplace.advance(refused.id, DateTime.utc_now())
  end

  test "a replace saves each ticket's work newer than its last run, and stops on a save that failed with the ticket and why", %{root: root} do
    host = host_vm!(machine!(), ["web-issue-1", "web-issue-2", "web-issue-3", "run-pr-1"])
    assert Infrastructure.replace_offer(get(host)).message =~ "The work of its 4 tickets is saved first."
    # A save of an older run of the ticket: its last run's work is not in it. The third ticket's last run saved it.
    for {issue_id, run_id} <- [{"issue-1", "run-0"}, {"issue-3", "run-3"}] do
      saved = Path.join([root, "web", issue_id, run_id])
      File.mkdir_p!(saved)
      File.write!(Path.join(saved, "saved.json"), Jason.encode!(%{run_id: run_id, host_kind: "linux", pieces: []}))
    end

    for {issue_id, run_id} <- [{"issue-1", "run-1"}, {"issue-2", "run-2"}, {"issue-3", "run-3"}] do
      {:ok, _event} = TicketEvents.record("web", issue_id, "run.dispatched", %{run_id: run_id, host_id: host.id, kind: "implementation"}, run_id: run_id)
    end

    # The host can't start them yet: the replace waits, and asks again at its next turn.
    HostDispatchDouble.answer({:held, :no_platform})
    {:ok, replacing} = HostVmReplace.start(host.id, "Tony", Infrastructure.replace_offer(get(host)).digest, DateTime.utc_now())
    assert %{"stage" => "save", "waiting" => "saving 2 tickets' work"} = replacing.vm_replace
    assert_received {:save_asked, _held, %{issue_id: "issue-1"}, _host_id}
    assert_received {:save_asked, _held, %{issue_id: "issue-2"}, _host_id}

    HostDispatchDouble.answer(:placed)
    {:ok, _host} = HostVmReplace.advance(host.id, DateTime.utc_now())
    assert_received {:save_asked, first, %{issue_id: "issue-1"}, _host_id}
    assert_received {:save_asked, _second, %{issue_id: "issue-2"}, _host_id}

    # The first one's save failed: the replace stops there, with the ticket and why.
    {:ok, _event} = TicketEvents.record("web", "issue-1", "work.save_failed", %{run_id: first, error: "commits.bundle: git bundle exited 128"}, run_id: first)
    {:ok, stopped} = HostVmReplace.advance(host.id, DateTime.utc_now())
    assert stopped.vm_replace["stopped"] == "issue-1's work could not be saved: commits.bundle: git bundle exited 128"

    # A save the host refuses stops it too.
    HostDispatchDouble.answer({:error, :no_agent_url})
    now = DateTime.to_iso8601(DateTime.utc_now())
    :ok = set_replace!(host, %{"stage" => "save", "by" => "Tony", "at" => now, "stage_at" => now})
    {:ok, refused} = HostVmReplace.advance(host.id, DateTime.utc_now())

    assert refused.vm_replace["stopped"] ==
             "issue-1's work could not be saved: Symphony has no address a machine can reach it at: start Tailscale on this Mac, or set SYMPHONY_AGENT_URL."

    # A refusal Symphony has no sentence for still says its cause.
    HostDispatchDouble.answer({:error, :closed})
    now = DateTime.to_iso8601(DateTime.utc_now())
    :ok = set_replace!(host, %{"stage" => "save", "by" => "Tony", "at" => now, "stage_at" => now})
    {:ok, closed} = HostVmReplace.advance(host.id, DateTime.utc_now())
    assert closed.vm_replace["stopped"] == "issue-1's work could not be saved: Symphony couldn't do that: :closed"

    # The stop is kept while the ticket's sandbox is on the VM, and goes with it.
    assert closed.vm_replace["stopped_over"] == %{"ticket" => ["web", "issue-1"]}
    {:ok, _host} = report!(host, %{}, [], ["web-issue-1", "web-issue-2"])
    assert get(host).vm_replace["stopped"] =~ "issue-1's work could not be saved"
    {:ok, _host} = report!(host, %{}, [], ["web-issue-2"])
    assert get(host).vm_replace == nil
    assert Infrastructure.host_status(get(host)) == nil

    # An older build's stop at `save` names no ticket: nothing says what it waits on, and it is dropped.
    :ok = set_replace!(host, %{"stage" => "save", "by" => "Tony", "at" => now, "stage_at" => now, "stopped" => "SY-1's work could not be saved"})
    assert {:ok, %{vm_replace: nil}} = HostVmReplace.advance(host.id, DateTime.utc_now())
  end

  test "a save run the VM had no place for failed nothing: it is asked again, and the replace goes on; one still going is waited for" do
    host = host_vm!(machine!(), ["web-issue-1"])
    {:ok, _event} = TicketEvents.record("web", "issue-1", "run.dispatched", %{run_id: "run-1", host_id: host.id, kind: "implementation"}, run_id: "run-1")

    {:ok, replacing} = HostVmReplace.start(host.id, "Tony", Infrastructure.replace_offer(get(host)).digest, DateTime.utc_now())
    assert %{"stage" => "save", "waiting" => "saving 1 ticket's work"} = replacing.vm_replace
    assert_received {:save_asked, first, %{issue_id: "issue-1"}, _host_id}

    # It goes: the next reports of the VM ask nothing more.
    {:ok, _host} = HostVmReplace.advance(host.id, DateTime.utc_now())
    refute_received {:save_asked, _run, _ticket, _host_id}

    # The VM's agent declines its start: other runs it counts as going fill its places.
    capture_log(fn -> assert RunnerLoss.start_declined(host.id, first, "the host has no place left: a run is going for 2 other tickets, of the 2 it takes", :full) == :ok end)
    assert RunStore.get_run_spec(first) == nil
    assert TicketEvents.query("issue-1", types: ["work.save_failed"]) == []

    {:ok, waiting} = HostVmReplace.advance(host.id, DateTime.utc_now())
    assert %{"stage" => "save", "waiting" => "saving 1 ticket's work"} = waiting.vm_replace
    refute Map.has_key?(waiting.vm_replace, "stopped")
    assert_received {:save_asked, again, %{issue_id: "issue-1"}, _host_id}
    assert again != first

    # While the VM has no place by Symphony's own count, nothing is sent: it waits for the next report.
    :ok = RunStore.delete_run_spec(again)
    HostDispatchDouble.answer({:held, :no_free_slot})
    {:ok, held} = HostVmReplace.advance(host.id, DateTime.utc_now())
    assert %{"stage" => "save"} = held.vm_replace
    refute Map.has_key?(held.vm_replace, "stopped")
  end

  test "the old VM reporting between the recreate's ask and the new VM's enrolment ends nothing; a Stop is refused, a recreate gone stops the replace" do
    machine = machine!()
    host = host_vm!(machine, [])
    {:ok, []} = CommandStream.connect(machine.id, nil)
    # The old VM's agent started long before the replace, and reports every 30 s while the machine makes the new one.
    old_agent = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.to_iso8601()
    {:ok, replacing} = Infrastructure.replace_host_vm(host.id, "Tony", [], Infrastructure.replace_offer(get(host)).digest)
    assert %{"stage" => "copy", "recreate_id" => step_id} = replacing.vm_replace

    {:ok, _host} = report!(host, %{"agent_started_at" => old_agent})
    assert %{"step" => "recreate", "id" => ^step_id} = get(host).recovery

    # A person's Stop would take the place of the recreate: refused until the replace ends or stops.
    assert {:error, {:vm_being_replaced, "symphony-host"} = reason} = Infrastructure.stop_host_vm(host.id, "Tony", nil)
    assert Infrastructure.refusal_message(reason) == "symphony-host is being replaced: stop it once the replace ended."
    assert %{"id" => ^step_id} = get(host).recovery

    assert {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: step_id)
    {:ok, _host} = report!(host, %{"agent_started_at" => old_agent})
    {:ok, _machine} = Infrastructure.report_host(machine.id, machine_report(%{"last_command" => %{"type" => "vm.recreate", "ok" => true, "step_id" => step_id}}))
    assert get(host).vm_replace["stage"] == "identity"

    # A replace whose recreate ended before the machine made anything stops there, with why.
    gone = host_vm!(machine!("tony-pc-2"), [])
    {:ok, %{vm_replace: %{"stage" => "copy"}}} = Infrastructure.replace_host_vm(gone.id, "Tony", [], Infrastructure.replace_offer(get(gone)).digest)
    set!(gone, %{recovery: nil})
    assert {:ok, %{vm_replace: %{"stopped" => "its recreate ended before the machine made the new VM"}}} = HostVmReplace.advance(gone.id, DateTime.utc_now())
  end

  test "a replace waits while the GitHub runners can't be read: one may have a job on the VM" do
    machine = machine!()
    host = host_vm!(machine, [])
    {:ok, []} = CommandStream.connect(machine.id, nil)
    digest = Infrastructure.replace_offer(get(host)).digest
    replace = fn -> Infrastructure.replace_host_vm(host.id, "Tony", [], digest) end

    log = capture_log(fn -> send(self(), {:replacing, run_store_table_unreadable(Runner.table(), replace)}) end)
    assert_received {:replacing, {:ok, %{vm_replace: %{"stage" => "wait_for_jobs", "waiting" => "Symphony could not read its GitHub runners"}}}}
    assert log =~ "The GitHub runners could not be read reason="

    :ok = HostVmReplace.advance_all(DateTime.utc_now())
    assert get(host).vm_replace["stage"] != "wait_for_jobs"
  end

  test "a recreate asked before the replace's delete began is not its own: it asks its own" do
    host = host_vm!(machine!(), [])
    {:ok, []} = CommandStream.connect(host.machine_id, nil)
    before = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
    set!(host, %{recovery: %{"step" => "recreate", "id" => "vms_old", "at" => before, "by" => "symphony"}})
    now = DateTime.to_iso8601(DateTime.utc_now())
    :ok = set_replace!(host, %{"stage" => "delete", "by" => "Tony", "at" => now, "stage_at" => now})
    assert {:ok, %{vm_replace: %{"stage" => "copy", "recreate_id" => step_id}}} = HostVmReplace.advance(host.id, DateTime.utc_now())
    assert step_id != "vms_old"
  end

  test "Replace… is offered for a VM only, never one stopped or replaced already, and its refusals read in words" do
    machine = machine!()
    assert HostVmReplace.offer(machine) == nil
    host = host_vm!(machine, [])
    assert {:error, {:unknown_host, "none"}} = Infrastructure.replace_host_vm("none", "Tony", [], nil)
    set!(host, %{stopped_by: %{"by" => "Tony"}})
    assert Infrastructure.replace_offer(get(host)) == nil
    assert {:error, {:replace_refused, "symphony-host can't be replaced now."}} = Infrastructure.replace_host_vm(host.id, "Tony", [], nil)
    assert Infrastructure.refusal_message({:replace_changed, %{title: "T", message: "M"}}) == "What Replace does changed: T\nM"
    assert HostVmReplace.stages() == ~w(stop_new_work wait_for_jobs save delete copy identity proof)
    assert HostVmReplace.start_advance_all() == :ok
  end

  defp machine!(name \\ "tony-pc") do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: machine}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.3.0", kind: "machine"})
    machine
  end

  defp host_vm!(machine, sandboxes, projects \\ []) do
    {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine.id, making: "create")
    enrolled!(host)
    {:ok, _host} = report!(host, %{}, projects, sandboxes)
    get(host)
  end

  defp enrolled!(host) do
    %{vm_made: %{"token_id" => token_id}} = get(host)
    at = DateTime.to_iso8601(DateTime.utc_now())
    {:ok, _, []} = Store.write(fn -> with {:ok, secret} <- Store.update(Secret, token_id, %{used_at: at}, DateTime.utc_now()), do: {:ok, secret, []} end)
    set!(host, %{enrolled_at: at})
  end

  defp report!(host, more \\ %{}, projects \\ [], sandboxes \\ []) do
    capacity = %{"host_kind" => "linux", "slots_total" => 2, "slots_used" => 0, "sandboxes" => sandboxes}
    started = DateTime.to_iso8601(DateTime.utc_now())
    contents = %{"projects" => projects, "age_seconds" => 0}
    report = Map.merge(%{"status" => "live", "services" => %{}, "contents" => contents, "capacity" => capacity, "agent_started_at" => started}, more)
    Infrastructure.report_host(host.id, report)
  end

  defp machine_report(more) do
    host_vm = %{"state" => "Running", "heartbeat" => "OkApplicationsUnknown", "guest_reachable" => false, "address" => "192.168.231.10"}
    host_vm = Map.merge(host_vm, more)
    %{"status" => "live", "services" => %{}, "machine" => %{"vcpu" => 12}, "agent_version" => "0.3.0", "host_vm" => host_vm}
  end

  defp set_replace!(host, replace) do
    set!(host, %{vm_replace: replace})
    :ok
  end

  defp set!(host, changes) do
    {:ok, host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host.id, changes, DateTime.utc_now()), do: {:ok, host, []} end)
    host
  end

  defp get(host), do: Store.read(fn -> Store.get(Host, host.id) end)

  defp event_types, do: Enum.map(Infrastructure.events(), & &1.type)
end
