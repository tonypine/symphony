defmodule SymphonyElixir.Infrastructure.VmLimitsMigrationTest do
  # The limits saved on a Mac VM that took tickets and GitHub jobs, brought to tickets only at Symphony's start
  # (SymphonyElixir.Infrastructure.VmLimitsMigration).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Entity, Host, Store, VmLimits}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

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

  defp saved!(rows) do
    now = DateTime.utc_now()
    rows = Enum.map(rows, &Entity.new(Host, Map.put(&1, :provider_account_id, "pac_owned"), now))
    {:ok, :ok, []} = Store.write(fn -> {:ok, Enum.each(rows, &Store.insert(Host, &1)), []} end)
    rows
  end

  defp limits(fields), do: :linux |> VmLimits.default(%{"memory_gb" => 12}) |> struct!(fields) |> VmLimits.to_map()
  defp named(name), do: Enum.find(Infrastructure.list_hosts(), &(&1.name == name))

  test "a Mac VM that took GitHub jobs takes tickets only, with the reason; others are left as they are" do
    [mac, pc | _vms] =
      saved!([
        %{name: "tony-mac", kind: "machine", agent_arch: "darwin-arm64"},
        %{name: "tony-pc", kind: "machine", agent_arch: "windows-amd64"}
      ])

    both = limits(places: 3, tickets: 2, github_jobs: 2, kept_for_github: 1)

    saved!([
      %{name: "mac-1", kind: "host", machine_id: mac.id, vm_name: "mac-1", vm_limits: both},
      %{name: "mac-2", kind: "host", machine_id: mac.id, vm_name: "mac-2", vm_limits: limits(places: 2, tickets: 0, github_jobs: 2, kept_for_github: 0)},
      %{name: "mac-3", kind: "host", machine_id: mac.id, vm_name: "mac-3", vm_limits: limits(places: 2, tickets: 2, github_jobs: 0, kept_for_github: 0)},
      %{name: "linux-1", kind: "host", machine_id: pc.id, vm_name: "linux-1", vm_limits: both},
      %{name: "linux-2", kind: "host", machine_id: pc.id, vm_name: "linux-2", vm_limits: nil}
    ])

    left = Map.new(~w(mac-3 linux-1 linux-2), &{&1, named(&1)})
    restart_symphony_store()

    # One that took both keeps its tickets; one that took GitHub jobs alone, which nobody chose for tickets, takes no
    # work.
    mac_1 = named("mac-1")
    assert %{"places" => 3, "tickets" => 2, "github_jobs" => 0, "kept_for_github" => 0} = mac_1.vm_limits
    assert VmLimits.check(VmLimits.read(mac_1), nil, :macos) == :ok

    mac_2 = named("mac-2")
    assert %{"places" => 0, "tickets" => 0, "github_jobs" => 0, "kept_for_github" => 0} = mac_2.vm_limits
    assert VmLimits.check(VmLimits.read(mac_2), nil, :macos) == :ok

    for {name, host} <- left, do: assert(named(name) == host)

    {mac_1_id, mac_2_id} = {mac_1.id, mac_2.id}
    events = Enum.sort_by(Infrastructure.events(), &(&1.payload.host_id == mac_2_id))
    assert [%{payload: %{host_id: ^mac_1_id, tickets: 2, github_jobs: 0, reason: reason}}, %{payload: second}] = events
    assert %{host_id: ^mac_2_id, places: 0, tickets: 0, github_jobs: 0, reason: alone} = second
    assert Enum.all?(events, &(&1.type == "infrastructure.host_limits_changed"))
    assert reason == "Symphony stopped this Mac VM taking GitHub jobs: the Mac runs them in a job VM of their own."

    assert alone ==
             "Symphony stopped this Mac VM taking GitHub jobs, its only work: the Mac runs them in a job VM of their own, which it can make once this VM is removed."

    # Once: the next start finds nothing to change.
    restart_symphony_store()
    assert length(Infrastructure.events()) == 2
  end
end
