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

  test "a Mac VM that took both keeps its tickets and takes no GitHub job, with the reason; others are left as they are" do
    [mac, pc | _vms] =
      saved!([
        %{name: "tony-mac", kind: "machine", agent_arch: "darwin-arm64"},
        %{name: "tony-pc", kind: "machine", agent_arch: "windows-amd64"}
      ])

    both = limits(places: 3, tickets: 2, github_jobs: 2, kept_for_github: 1)

    saved!([
      %{name: "mac-1", kind: "host", machine_id: mac.id, vm_name: "mac-1", vm_limits: both},
      %{name: "mac-2", kind: "host", machine_id: mac.id, vm_name: "mac-2", vm_limits: limits(places: 2, tickets: 0, github_jobs: 2, kept_for_github: 0)},
      %{name: "linux-1", kind: "host", machine_id: pc.id, vm_name: "linux-1", vm_limits: both},
      %{name: "linux-2", kind: "host", machine_id: pc.id, vm_name: "linux-2", vm_limits: nil}
    ])

    left = Map.new(~w(mac-2 linux-1 linux-2), &{&1, named(&1)})
    restart_symphony_store()

    mac_1 = named("mac-1")
    assert %{"places" => 3, "tickets" => 2, "github_jobs" => 0, "kept_for_github" => 0} = mac_1.vm_limits
    assert VmLimits.check(VmLimits.read(mac_1), nil, :macos) == :ok
    for {name, host} <- left, do: assert(named(name) == host)

    mac_1_id = mac_1.id
    assert [%{payload: %{host_id: ^mac_1_id, tickets: 2, github_jobs: 0, reason: reason}}] = Infrastructure.events()
    assert reason =~ "a Mac VM takes tickets or GitHub jobs, not both"

    # Once: the next start finds nothing to change.
    restart_symphony_store()
    assert length(Infrastructure.events()) == 1
  end
end
