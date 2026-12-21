defmodule SymphonyElixir.RemoteRuns.PlacementTest do
  # Where a ticket's next remote run goes (SymphonyElixir.RemoteRuns.Placement): back to its last
  # host, else the host of its kind with the most free slots, counting the runs Symphony keeps a
  # spec for.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Dispatch.HostHold
  alias SymphonyElixir.{Infrastructure, RepoManifest, TicketEvents}
  alias SymphonyElixir.Infrastructure.{Host, Store}
  alias SymphonyElixir.RemoteRuns.{Placement, Places}

  @ticket %{repo_key: "web", issue_id: "issue-1", identifier: "SY-1"}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  test "a ticket goes back to the host of its last run, even when another has more free slots" do
    small = host!("small", "linux", 2, 1)
    _big = host!("big", "linux", 8, 0)
    dispatched!(@ticket, "run-0", small)

    assert Placement.pick(@ticket, :linux) == {:ok, small}
  end

  test "a run with a sandbox of its own is placed afresh, never back on its ticket's last host" do
    small = host!("small", "linux", 2, 1)
    big = host!("big", "linux", 8, 0)
    dispatched!(@ticket, "run-0", small)

    assert Placement.pick(@ticket, :linux, own_sandbox: true) == {:ok, big}
  end

  test "any other ticket goes to the host of its kind with the most free slots" do
    _full = host!("full", "linux", 2, 2)
    roomy = host!("roomy", "linux", 4, 1)
    _mac = host!("mac", "macos", 8, 0)
    _quiet = host!("quiet", nil, 0, 0)

    assert Placement.pick(@ticket, :linux) == {:ok, roomy}
  end

  test "a ticket whose last host no longer takes its kind is placed afresh" do
    old = host!("old", "macos", 2, 0)
    other = host!("other", "linux", 2, 0)
    dispatched!(@ticket, "run-0", old)

    assert Placement.pick(@ticket, :linux) == {:ok, other}
  end

  test "a waiting ticket keeps its slot: a run Symphony keeps a spec for counts as used" do
    host = host!("one", "linux", 1, 0)
    :ok = RunStore.put_run_spec("run-waiting", %{run_id: "run-waiting", host_id: host, ticket: %{repo_key: "web", issue_id: "issue-2"}})
    :ok = RunStore.put_run_spec("run-elsewhere", %{run_id: "run-elsewhere", ticket: %{repo_key: "web", issue_id: "issue-3"}})

    assert Placement.pick(@ticket, :linux) == {:error, :no_free_slot}
    assert Placement.pick(%{@ticket | issue_id: "issue-2"}, :linux) == {:error, :no_free_slot}

    dispatched!(%{@ticket | issue_id: "issue-2"}, "run-waiting", host)
    assert Placement.pick(%{@ticket | issue_id: "issue-2"}, :linux) == {:ok, host}
  end

  test "a run store that cannot be read counts each host's reported slots only, and says so" do
    _full = host!("full", "linux", 2, 2)
    roomy = host!("roomy", "linux", 2, 1)

    log = capture_log(fn -> assert run_specs_unreadable(fn -> Placement.pick(@ticket, :linux) end) == {:ok, roomy} end)

    assert log =~ "Placement could not read the runs on hosts"
  end

  test "a ticket whose sandbox was removed is placed afresh, not back on its last host" do
    small = host!("small", "linux", 2, 1)
    big = host!("big", "linux", 8, 0)
    dispatched!(@ticket, "run-0", small)
    {:ok, _event} = TicketEvents.record("web", "issue-1", "run.removed", %{run_id: "run-0", host_id: small}, run_id: "run-0")

    assert Placement.sandbox("issue-1") == nil
    assert Placement.pick(@ticket, :linux) == {:ok, big}

    dispatched!(@ticket, "run-1", small)
    assert Placement.sandbox("issue-1") == %{run_id: "run-1", host_id: small}
    assert Placement.pick(@ticket, :linux) == {:ok, small}
  end

  test "a host silent for longer than three minutes takes no run, even the ticket's own" do
    host = host!("one", "linux", 2, 0)
    dispatched!(@ticket, "run-0", host)
    now = DateTime.utc_now()

    assert Placement.pick(@ticket, :linux, now: DateTime.add(now, 170, :second)) == {:ok, host}
    assert Placement.pick(@ticket, :linux, now: DateTime.add(now, 190, :second)) == {:error, :no_host}
  end

  test "a run that requires node 22 skips a host without it, and one with an older node" do
    _bare = host!("bare", "linux", 8, 0)
    _old = host!("old", "linux", 8, 0, %{"node" => "20.11.1"})
    with_node = host!("with-node", "linux", 2, 1, %{"node" => "24"})

    assert Placement.pick(@ticket, :linux, requires: %{"node" => "22"}) == {:ok, with_node}
    assert Placement.pick(@ticket, :linux) != {:ok, with_node}
  end

  test "a ticket's last host that lacks a required capability is passed over" do
    last = host!("last", "linux", 8, 0)
    granted = host!("granted", "linux", 2, 1, %{"accessibility-grant" => "true", "node" => "v22.3.0"})
    dispatched!(@ticket, "run-0", last)

    assert Placement.pick(@ticket, :linux, requires: %{"accessibility-grant" => true, "node" => "22.3"}) == {:ok, granted}
  end

  test "no host with every required capability is held, naming what the nearest host lacks" do
    _bare = host!("bare", "linux", 8, 0, "not a map")
    named = host!("named", "linux", 8, 0, %{"node" => "lts", "xcode" => 26})

    assert Placement.pick(@ticket, :linux, requires: %{"node" => "22", "xcode" => true}) == {:error, {:missing, ["node 22", "xcode"]}}
    assert Placement.pick(@ticket, :linux, requires: %{"node" => "lts"}) == {:ok, named}
    assert Placement.missing_status(["node 22", "xcode"]) == "No host with node 22, xcode"
  end

  test "no enrolled host of the kind is no host" do
    _linux = host!("linux", "linux", 2, 0)

    assert Placement.pick(@ticket, :macos) == {:error, :no_host}
  end

  test "a host VM draining for its machine's new settings takes no new run, its own ticket's included" do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: machine}} = Infrastructure.enrol_host(token, %{name: "tony-pc", agent_version: "0.4.0", kind: "machine"})
    {:ok, _machine} = Infrastructure.report_host(machine.id, %{status: "live", services: %{}, machine: %{vcpu: 16, ram_gb: 32, disk_free_gb: 400}})
    {:ok, _machine} = Infrastructure.change_host_vm_settings(machine.id, %{cpu_cores: 4, memory_gb: 8, disk_gb: 100}, "machine_page")

    {:ok, %{user_data: user_data}} = Infrastructure.enrol_host_vm(machine.id)
    [_, vm_token] = Regex.run(~r{enrolment-token\n    permissions: "0600"\n    content: "([^"]+)"}, user_data)
    {:ok, %{host: host_vm}} = Infrastructure.enrol_host(vm_token, %{name: "symphony-host", agent_version: "0.4.0"})
    capacity = %{host_kind: "linux", slots_total: 4, slots_used: 1}
    {:ok, _host} = Infrastructure.report_host(host_vm.id, %{status: "live", services: %{}, machine: %{}, capacity: capacity})
    other = host!("other", "linux", 2, 1)
    dispatched!(@ticket, "run-0", host_vm.id)
    :ok = RunStore.put_run_spec("run-0", %{run_id: "run-0", host_id: host_vm.id, ticket: %{repo_key: "web", issue_id: "issue-1"}})

    assert Placement.pick(@ticket, :linux) == {:ok, host_vm.id}
    {:ok, _machine} = Infrastructure.change_host_vm_settings(machine.id, %{cpu_cores: 8, memory_gb: 16, disk_gb: 200}, "mac_app")
    assert Placement.pick(@ticket, :linux) == {:ok, other}

    # Its last run ended: vm.reconfigure is sent and stops the VM, so no run is placed on it until the
    # machine says how it went.
    :ok = RunStore.delete_run_spec("run-0")
    :ok = Infrastructure.after_run_finished(host_vm.id)
    assert %{vm_settings_change: %{"sent_at" => _sent}} = Enum.find(Infrastructure.list_hosts(), &(&1.id == machine.id))
    assert Placement.pick(@ticket, :linux) == {:ok, other}

    applied = %{"state" => "Running", "guest_reachable" => true, "last_command" => %{"type" => "vm.reconfigure", "ok" => true}}
    facts = %{vcpu: 16, ram_gb: 32, disk_free_gb: 400}
    {:ok, _machine} = Infrastructure.report_host(machine.id, %{status: "live", services: %{}, machine: facts, host_vm: applied})
    assert Placement.pick(@ticket, :linux) == {:ok, host_vm.id}
  end

  test "a dispatch's pick reserves its host's last slot: another dispatch at the same time finds none until it is released" do
    host = host!("one", "linux", 1, 0)
    order = [{:linux, %{}}]
    test = self()

    first =
      spawn(fn ->
        send(test, {:first, Placement.pick_in_order(@ticket, order, reserve_for: "run-a")})
        receive do: (:release -> send(test, {:released, Places.release("run-a")}))
        receive do: (:stop -> :ok)
      end)

    assert_receive {:first, {:ok, ^host, :linux}}
    other_ticket = %{@ticket | issue_id: "issue-2"}
    assert Placement.pick_in_order(other_ticket, order, reserve_for: "run-b") == {:error, :no_free_slot}
    # The dispatch gate reserves nothing, and counts the reservation all the same.
    assert Placement.pick_in_order(other_ticket, order) == {:error, :no_free_slot}

    send(first, :release)
    assert_receive {:released, :ok}
    assert Placement.pick_in_order(other_ticket, order, reserve_for: "run-b") == {:ok, host, :linux}
    :ok = Places.release("run-b")
    send(first, :stop)
  end

  test "a reservation goes with the dispatch that made it, and a run whose spec is kept holds the slot once" do
    host = host!("two", "linux", 2, 0)
    order = [{:linux, %{}}]
    other_ticket = %{@ticket | issue_id: "issue-2"}

    task = Task.async(fn -> Placement.pick_in_order(@ticket, order, reserve_for: "run-a") end)
    assert Task.await(task) == {:ok, host, :linux}
    assert Placement.pick_in_order(other_ticket, order, reserve_for: "run-b") == {:ok, host, :linux}

    # run-b's spec is kept while it is still reserved: one slot, not two.
    :ok = RunStore.put_run_spec("run-b", %{run_id: "run-b", host_id: host, ticket: other_ticket})
    assert Placement.pick_in_order(%{@ticket | issue_id: "issue-3"}, order) == {:ok, host, :linux}
    :ok = Places.release("run-b")
  end

  test "what keeps a run from a host is told of the one that would have had a place, and reads in words" do
    _full = host!("full", "linux", 2, 2)
    low = host!("linux-1", "linux", 0, 0)
    order = [{:linux, %{}}]
    report_places!(low, [], 1843)
    limits!(low, %{"places" => 2, "tickets" => 2, "heavy_steps" => 1, "place_reserve_mb" => 2048, "free_memory_floor_mb" => 1024})

    assert {:error, hold} = Placement.pick_in_order(@ticket, order)
    assert hold == {:low_memory, "linux-1", 1843, 3072}
    assert Placement.pick(@ticket, :linux) == {:error, hold}
    assert HostHold.describe(hold) == "linux-1 is low on memory (1.8 GB free, a run needs 3)"

    # Its own ticket's run waits for the memory too.
    dispatched!(@ticket, "run-0", low)
    assert Placement.pick(@ticket, :linux) == {:error, hold}
    assert Placement.pick_in_order(@ticket, order) == {:error, hold}

    report_places!(low, ["web-issue-2"], 9000)
    limits!(low, %{"github_jobs" => 1, "kept_for_github" => 1})
    assert Placement.pick_in_order(@ticket, order) == {:ok, low, :linux}
    assert Placement.pick_in_order(%{@ticket | issue_id: "issue-3"}, order) == {:error, {:kept_for_github, "linux-1"}}
    assert HostHold.describe({:kept_for_github, "linux-1"}) == "linux-1 keeps its free room for GitHub jobs"
  end

  test "a ticket whose last host is low on memory goes on another VM of its system when its work is saved, and waits when not" do
    low = host!("linux-1", "linux", 0, 0)
    roomy = host!("linux-2", "linux", 2, 0)
    _mac = host!("mac", "macos", 4, 0)
    order = [{:linux, %{}}]
    report_places!(low, ["web-issue-1"], 1843)
    limits!(low, %{"places" => 2, "tickets" => 2, "heavy_steps" => 1, "place_reserve_mb" => 2048, "free_memory_floor_mb" => 1024})
    dispatched!(@ticket, "run-0", low)

    assert Placement.pick_in_order(@ticket, order) == {:error, {:low_memory, "linux-1", 1843, 3072}}

    root = Path.join(System.tmp_dir!(), "placement-saved-#{System.unique_integer([:positive])}")
    Application.put_env(:symphony_elixir, :saved_work_root, root)
    on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_root) && File.rm_rf(root) end)
    saved = Path.join([root, "web", "issue-1", "run-0"])
    File.mkdir_p!(saved)

    File.write!(Path.join(saved, "saved.json"), Jason.encode!(%{run_id: "run-0", host_kind: "macos", pieces: []}))
    assert Placement.pick_in_order(@ticket, order) == {:error, {:low_memory, "linux-1", 1843, 3072}}

    File.write!(Path.join(saved, "saved.json"), Jason.encode!(%{run_id: "run-0", host_kind: "linux", pieces: []}))
    assert Placement.pick_in_order(@ticket, order) == {:ok, roomy, :linux}
    assert Placement.pick_in_order(Map.delete(@ticket, :repo_key), order) == {:error, {:low_memory, "linux-1", 1843, 3072}}
  end

  defp report_places!(host_id, sandboxes, available_mb) do
    capacity = %{host_kind: "linux", slots_total: 0, slots_used: length(sandboxes), sandboxes: sandboxes}
    capacity = Map.put(capacity, :memory_available_mb, available_mb)
    report = %{status: "live", services: %{}, machine: %{ram_gb: 10.8}, capacity: capacity}
    {:ok, _host} = Infrastructure.report_host(host_id, report)
  end

  defp limits!(host_id, limits), do: {:ok, _host} = Infrastructure.change_host_limits(host_id, limits)

  describe "pick_in_order/3 for an Android product's run" do
    setup do
      {:ok, manifest} = RepoManifest.parse(android_manifest())
      %{order: RepoManifest.placement(manifest, :qa)}
    end

    test "the Windows host VM comes before OrbStack when both offer KVM", %{order: order} do
      _orbstack = android_host!("orbstack", "linux", "kvm", "orbstack")
      windows = android_host!("windows-vm", "linux", "kvm", "hyperv")
      _mac = android_host!("mac", "macos", "hvf", "none")

      assert Placement.pick_in_order(@ticket, order) == {:ok, windows, :linux}
    end

    test "with the Windows host VM down, OrbStack takes the run", %{order: order} do
      windows = android_host!("windows-vm", "linux", "kvm", "hyperv")
      orbstack = android_host!("orbstack", "linux", "kvm", "orbstack")
      silent!(windows)

      assert Placement.pick_in_order(@ticket, order) == {:ok, orbstack, :linux}
    end

    test "with KVM nowhere, the macOS host with Hypervisor.framework takes the run", %{order: order} do
      _no_kvm = android_host!("windows-vm", "linux", nil, "hyperv")
      mac = android_host!("mac", "macos", "hvf", "none")

      assert Placement.pick_in_order(@ticket, order) == {:ok, mac, :macos}
    end

    test "with no host taking any entry's kind the run is refused as no_host, as pick/3 refuses it", %{order: order} do
      assert Placement.pick_in_order(@ticket, order) == {:error, :no_host}
      assert Placement.pick_in_order(@ticket, [{:linux, %{}}]) == {:error, :no_host}
    end

    test "entries that share no requirement are refused as no_host, never as a nameless missing", %{order: order} do
      _no_kvm = android_host!("windows-vm", "linux", nil, "hyperv")

      assert Placement.pick_in_order(@ticket, [{:linux, %{"android-emulator" => "kvm"}}, {:linux, %{"xcode" => "16"}}]) == {:error, :no_host}
      assert {:error, {:missing, ["android-emulator"]}} = Placement.pick_in_order(@ticket, order)
    end

    test "with no emulator anywhere the run is held as No host with android-emulator", %{order: order} do
      _no_kvm = android_host!("windows-vm", "linux", nil, "hyperv")
      _no_hvf = android_host!("mac", "macos", nil, "none")

      assert {:error, {:missing, missing}} = Placement.pick_in_order(@ticket, order)
      assert Placement.missing_status(missing) == "No host with android-emulator"
      # Once both have gone silent, no host takes runs at all.
      assert Placement.pick_in_order(@ticket, order, now: DateTime.add(DateTime.utc_now(), 600, :second)) == {:error, :no_host}
    end

    test "the ticket's last host comes first while it still qualifies, even after an earlier entry", %{order: order} do
      _windows = android_host!("windows-vm", "linux", "kvm", "hyperv")
      orbstack = android_host!("orbstack", "linux", "kvm", "orbstack", 2, 2)
      dispatched!(@ticket, "run-0", orbstack)

      assert Placement.pick_in_order(@ticket, order) == {:ok, orbstack, :linux}
      assert {:ok, _windows, :linux} = Placement.pick_in_order(@ticket, order, own_sandbox: true)
    end

    test "a full Windows host VM passes the run to OrbStack; every capable host full is no free slot", %{order: order} do
      _windows = android_host!("windows-vm", "linux", "kvm", "hyperv", 2, 2)
      orbstack = android_host!("orbstack", "linux", "kvm", "orbstack", 2, 1)

      assert Placement.pick_in_order(@ticket, order) == {:ok, orbstack, :linux}

      {:ok, _host} = Infrastructure.report_host(orbstack, android_report("linux", "kvm", "orbstack", 2, 2))
      assert Placement.pick_in_order(@ticket, order) == {:error, :no_free_slot}
    end

    test "a host that refuses runs takes none, its ticket's own included, and is the hold when no other has room", %{order: order} do
      windows = android_host!("windows-vm", "linux", "kvm", "hyperv")
      orbstack = android_host!("orbstack", "linux", "kvm", "orbstack", 2, 2)
      dispatched!(@ticket, "run-0", windows)
      :ok = Infrastructure.refuse_run_starts(windows, "run-0", nil, "this host has no runner cache")

      # The full OrbStack host is the nearer cause: a slot comes free there.
      assert Placement.pick_in_order(@ticket, order) == {:error, :no_free_slot}

      {:ok, _host} = Infrastructure.report_host(orbstack, android_report("linux", "kvm", "orbstack", 2, 1))
      assert Placement.pick_in_order(@ticket, order) == {:ok, orbstack, :linux}

      silent!(orbstack)
      assert Placement.pick_in_order(@ticket, order) == {:error, {:refused, "windows-vm", "this host has no runner cache"}}

      # Its agent restarted: the refusal ends.
      report = put_in(android_report("linux", "kvm", "hyperv", 2, 0), [:agent_started_at], "2026-12-08T10:00:00Z")
      {:ok, _host} = Infrastructure.report_host(windows, report)
      assert Placement.pick_in_order(@ticket, order) == {:ok, windows, :linux}
    end

    test "a new VM takes no run until its checks pass", %{order: order} do
      new = android_host!("new-vm", "linux", "kvm", "hyperv")
      report = fn vm_check -> {:ok, _host} = Infrastructure.report_host(new, Map.put(android_report("linux", "kvm", "hyperv", 2, 0), :vm_check, vm_check)) end

      report.(%{state: "failed", failed: "A container can't be started"})
      assert {:error, {:refused, "new-vm", "new-vm failed a new VM's checks: A container can't be started." <> _}} = Placement.pick_in_order(@ticket, order)
      report.(%{state: "passed"})
      assert Placement.pick_in_order(@ticket, order) == {:ok, new, :linux}
    end

    test "a run of any other kind keeps its manifest's host kind and needs no emulator" do
      {:ok, manifest} = RepoManifest.parse(android_manifest())
      plain = host!("plain", "linux", 2, 0)

      assert RepoManifest.placement(manifest, :implementation) == [{:linux, %{}}]
      assert Placement.pick_in_order(@ticket, RepoManifest.placement(manifest, :implementation)) == {:ok, plain, :linux}
    end
  end

  defp android_manifest do
    """
    version: 6
    status: empty
    products:
      - {name: Droid, kind: frontend, platform: android, path: android, source: build.gradle, ui: {target: {app_package: com.example.droid}}}
    """
  end

  defp android_host!(name, host_kind, emulator, vm_platform, slots_total \\ 2, slots_used \\ 0) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.4"})
    {:ok, _host} = Infrastructure.report_host(host.id, android_report(host_kind, emulator, vm_platform, slots_total, slots_used))
    host.id
  end

  defp android_report(host_kind, emulator, vm_platform, slots_total, slots_used) do
    capabilities = if emulator, do: %{"android-emulator" => emulator, "node" => "24"}, else: %{"node" => "24"}
    capacity = %{host_kind: host_kind, slots_total: slots_total, slots_used: slots_used, capabilities: capabilities}
    %{status: "live", services: %{}, machine: %{vcpu: 8, vm_platform: vm_platform}, capacity: capacity}
  end

  # The host's agent last reported ten minutes ago: it is down.
  defp silent!(host_id) do
    ten_minutes_ago = DateTime.utc_now() |> DateTime.add(-600, :second)
    silenced = %{last_reported_at: DateTime.to_iso8601(ten_minutes_ago)}
    {:ok, _host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host_id, silenced, ten_minutes_ago), do: {:ok, host, []} end)
  end

  defp host!(name, host_kind, slots_total, slots_used, capabilities \\ %{}) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.4"})

    capacity =
      if host_kind,
        do: %{host_kind: host_kind, slots_total: slots_total, slots_used: slots_used, capabilities: capabilities}

    {:ok, _host} = Infrastructure.report_host(host.id, %{status: "live", services: %{}, machine: %{}, capacity: capacity})
    host.id
  end

  defp dispatched!(ticket, run_id, host_id) do
    {:ok, _event} = TicketEvents.record(ticket.repo_key, ticket.issue_id, "run.dispatched", %{run_id: run_id, host_id: host_id, kind: "implementation"}, run_id: run_id)
  end
end
