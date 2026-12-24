defmodule SymphonyElixir.Infrastructure.VmRecordsMigrationTest do
  # The rows and reports are the released version's own (test/support/fixtures/released_vm_records): written by running
  # it, for a Windows machine whose Linux VM holds a site and for Symphony's own Mac with a macOS VM.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, Environment, EnvironmentRevision, Host, HostVm, Store}

  @fixtures Path.expand("../../support/fixtures/released_vm_records", __DIR__)
  @new_fields [:vm_name, :vm_size, :vm_size_change]

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  # The rows as that version left them, and what they were.
  defp released!(name) do
    {rows, _bindings} = @fixtures |> Path.join(name <> ".term") |> File.read!() |> Code.eval_string()
    {:ok, :ok, []} = Store.write(fn -> {:ok, Enum.each(rows, fn {entity, row} -> :mnesia.write({entity.table(), row.id, row}) end), []} end)
    for {Host, row} <- rows, into: %{}, do: {row.id, row}
  end

  defp released_report(name), do: @fixtures |> Path.join(name <> "_report.json") |> File.read!() |> Jason.decode!()

  # Symphony starts: the store opens, and runs the migration.
  defp restart_symphony_store do
    case Supervisor.terminate_child(SymphonyElixir.Supervisor, RunStore) do
      :ok ->
        {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, RunStore)

      {:error, :not_found} ->
        if pid = Process.whereis(RunStore), do: GenServer.stop(pid)
        {:ok, _pid} = GenServer.start(RunStore, [], name: RunStore)
    end
  end

  defp hosts, do: Map.new(Infrastructure.list_hosts(), &{&1.id, &1})
  defp named(name), do: Enum.find(Infrastructure.list_hosts(), &(&1.name == name))
  defp vm_of(machine), do: Enum.find(Infrastructure.list_hosts(), &(&1.machine_id == machine.id))
  defp update!(host, changes), do: {:ok, _, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host.id, changes, DateTime.utc_now()), do: {:ok, host, []} end)

  test "a machine's settings and a change on its way move to its VM, once" do
    before = released!("changing")
    {waiting, sent} = {named("example-pc"), named("example-mac")}
    restart_symphony_store()

    for machine <- [waiting, sent] do
      vm = vm_of(machine)
      assert vm.vm_name == "symphony-host"
      assert vm.vm_size == machine.vm_settings
      assert vm.vm_size_change == machine.vm_settings_change
      assert Map.drop(vm, [:updated_at | @new_fields]) == Map.drop(before[vm.id], [:updated_at])
      # The machine's own row is not written: the version before this one still reads it.
      assert hosts()[machine.id] == before[machine.id]
    end

    assert %{"wanted" => %{"memory_gb" => 20}} = vm_of(waiting).vm_size_change
    assert %{"sent_at" => _sent} = vm_of(sent).vm_size_change

    moved = hosts()
    restart_symphony_store()
    assert hosts() == moved
    assert Infrastructure.events() == []
  end

  test "a site's saved environment and its VM are both brought to this version at one start, and the next start changes nothing" do
    released!("pair")
    [environment] = Store.read(fn -> Store.all(Environment) end)
    before = Path.expand("../../fixtures/previous_release/environments.json", __DIR__) |> File.read!() |> Jason.decode!() |> Map.fetch!("live")

    revision = %{
      id: environment.current_revision_id,
      environment_id: environment.id,
      number: 1,
      saved_by: "person",
      services: before["services"],
      domain: before["domain"],
      rollout: before["rollout"],
      created_at: environment.created_at,
      updated_at: environment.updated_at
    }

    {:atomic, :ok} = :mnesia.transaction(fn -> :mnesia.write({EnvironmentRevision.table(), revision.id, revision}) end)
    stored = fn -> Store.read(fn -> {Store.all(EnvironmentRevision), Store.all(Environment)} end) end
    restart_symphony_store()

    assert {[revision], [^environment]} = migrated = stored.()
    assert %{addresses: %{"site" => %{"name" => "shop.example.com"}}, services: %{"site" => %{"memory_mb" => 512}}} = revision
    assert %{vm_name: "symphony-host", vm_size: %{"cpu_cores" => _cores}} = vm_of(named("example-pc"))

    hosts = hosts()
    restart_symphony_store()
    assert {stored.(), hosts()} == {migrated, hosts}
  end

  test "a machine whose VM is being made is moved when the making ends" do
    before = released!("making")
    restart_symphony_store()
    size = %{"cpu_cores" => 8, "memory_gb" => 16, "disk_gb" => 100}

    # No VM asked for yet: the size stays on the machine, and is its VM's from when that has a row.
    chosen = named("example-chosen")
    assert hosts()[chosen.id] == before[chosen.id]
    {:ok, %{host: vm}} = Infrastructure.enrol_host_vm(chosen.id, making: "create")
    assert %{vm_name: "symphony-host", vm_size: ^size, vm_size_change: nil} = vm

    # The first one is being made, or a recreate was allowed: the row is the same, and what it waits for with it.
    for name <- ["example-making", "example-recreating"] do
      vm = vm_of(named(name))
      assert %{vm_size: ^size} = vm
      assert Map.take(vm, [:vm_making, :vm_made, :recovery]) == Map.take(before[vm.id], [:vm_making, :vm_made, :recovery])
    end

    recreating = named("example-recreating")
    %{vm_making: %{"step_id" => step_id}} = vm = vm_of(recreating)
    made = put_in(released_report("windows"), ["host_vm", "last_command"], %{"type" => "vm.recreate", "ok" => true, "step_id" => step_id})
    {:ok, _} = Infrastructure.report_host(recreating.id, made)
    assert %{vm_making: nil, vm_made: %{"at" => _at}, vm_size: ^size} = hosts()[vm.id]
  end

  test "after the upgrade each VM is the same one: its machine's released agent is sent nothing, and what it holds is protected" do
    before = released!("pair")
    restart_symphony_store()
    now = DateTime.to_iso8601(DateTime.utc_now())

    for {name, report} <- [{"example-pc", "windows"}, {"example-mac", "mac"}] do
      machine = named(name)
      vm = vm_of(machine)
      # Another test of these same rows may have left a command waiting.
      {:ok, _earlier} = CommandStream.connect(machine.id, nil)
      update!(vm, %{last_reported_at: now})

      # The machine's agent first, as it was released: its report is read, for the one VM it has.
      {:ok, reported} = Infrastructure.report_host(machine.id, released_report(report))
      refute is_map_key(reported.last_report, "host_vms")
      assert reported.last_report["host_vm"] |> Map.take(Map.keys(before[machine.id].last_report["host_vm"])) == before[machine.id].last_report["host_vm"]
      assert HostVm.status(hosts()[vm.id]) == nil
      assert HostVm.decide(reported, hosts()[vm.id], DateTime.utc_now()) == :none
      refute_receive {CommandStream, :command, _command}, 20

      # Its answer still has what that agent reads, for that VM.
      assert Infrastructure.host_vm_summary(machine.id).host_id == vm.id
      assert Infrastructure.host_vm_settings(machine.id).current == machine.vm_settings
    end

    site = vm_of(named("example-pc"))
    assert [%{host_id: host_id}] = Store.read(fn -> Store.all(Environment) end)
    assert host_id == site.id
    assert Infrastructure.recreate_erasure(site).holds != "nothing"
    assert {:error, {:recreate_erases, %{message: message}}} = Infrastructure.recover_host_vm(site.id, :recreate, "director")
    assert message =~ "example-site-production"
  end

  test "what the version before this one changed after a rollback holds; a stop it ended is ended" do
    released!("pair")
    restart_symphony_store()
    machine = named("example-pc")
    vm = vm_of(machine)

    # A change made by this version is on the machine's row too, where that one reads it.
    {:ok, _} = Infrastructure.report_host(machine.id, released_report("windows"))
    wanted = %{"cpu_cores" => 8, "memory_gb" => 20, "disk_gb" => 100}
    {:ok, _} = Infrastructure.change_host_vm_settings(vm.id, wanted, "mac_app")
    assert %{"wanted" => ^wanted, "sent_at" => _sent} = change = hosts()[machine.id].vm_settings_change
    assert hosts()[vm.id].vm_size_change == change

    # Rolled back, that version settles it on the machine's row alone, and ends a stop it knows nothing of.
    update!(machine, %{vm_settings: wanted, vm_settings_change: nil})
    update!(vm, %{stopped_by: %{"by" => "Tony", "why" => nil, "at" => "2026-12-17T10:00:00Z"}, recovery: nil})
    restart_symphony_store()
    assert %{vm_size: ^wanted, vm_size_change: nil, stopped_by: nil} = hosts()[vm.id]

    # One that is still stopped stays so, and one that was stopped when a person deleted it.
    for recovery <- [%{"step" => "stop", "kept" => "Stopped by Tony."}, %{"step" => "delete", "kept" => "Deleted by Tony."}] do
      update!(vm, %{stopped_by: %{"by" => "Tony"}, recovery: recovery})
      restart_symphony_store()
      assert %{stopped_by: %{"by" => "Tony"}, recovery: ^recovery} = hosts()[vm.id]
    end
  end

  test "another VM of the machine is left as it is" do
    released!("pair")
    machine = named("example-mac")
    {:ok, other, []} = Store.write(fn -> {:ok, insert_vm(machine, "android"), []} end)
    restart_symphony_store()
    assert hosts()[other.id] == other
  end

  defp insert_vm(machine, name) do
    host = Entity.new(Host, %{name: name, kind: "host", machine_id: machine.id, vm_name: name}, DateTime.utc_now())
    :ok = Store.insert(Host, host)
    host
  end
end
