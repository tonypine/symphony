defmodule SymphonyElixir.Infrastructure.VmLimitsMigrationTest do
  # The limits saved on a Mac VM that took tickets and GitHub jobs, brought to tickets only at Symphony's start
  # (SymphonyElixir.Infrastructure.VmLimitsMigration).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Entity, Environment, Host, HostVm, Store, VmLimits}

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

  test "a Mac VM that took GitHub jobs keeps the tickets it really took, with the reason; others are left as they are" do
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
      # Every place kept for GitHub jobs: no ticket ever had one, whatever `tickets` says.
      %{name: "mac-4", kind: "host", machine_id: mac.id, vm_name: "mac-4", vm_limits: limits(places: 2, tickets: 2, github_jobs: 2, kept_for_github: 2)},
      # One place of three left to tickets.
      %{name: "mac-5", kind: "host", machine_id: mac.id, vm_name: "mac-5", vm_limits: limits(places: 3, tickets: 3, github_jobs: 3, kept_for_github: 2)},
      %{name: "linux-1", kind: "host", machine_id: pc.id, vm_name: "linux-1", vm_limits: both},
      %{name: "linux-2", kind: "host", machine_id: pc.id, vm_name: "linux-2", vm_limits: nil}
    ])

    left = Map.new(~w(mac-3 linux-1 linux-2), &{&1, named(&1)})
    restart_symphony_store()

    # One that took both keeps the tickets that had a place, and holds no more than those; one no ticket had a place
    # on, which nobody chose for tickets, takes no work.
    took = fn name -> Map.take(named(name).vm_limits, ~w(places tickets github_jobs kept_for_github)) end
    assert took.("mac-1") == %{"places" => 2, "tickets" => 2, "github_jobs" => 0, "kept_for_github" => 0}
    assert took.("mac-2") == %{"places" => 0, "tickets" => 0, "github_jobs" => 0, "kept_for_github" => 0}
    assert took.("mac-4") == %{"places" => 0, "tickets" => 0, "github_jobs" => 0, "kept_for_github" => 0}
    assert took.("mac-5") == %{"places" => 1, "tickets" => 1, "github_jobs" => 0, "kept_for_github" => 0}
    for name <- ~w(mac-1 mac-2 mac-4 mac-5), do: assert(VmLimits.check(VmLimits.read(named(name)), nil, :macos) == :ok)

    for {name, host} <- left, do: assert(named(name) == host)

    events = Map.new(Infrastructure.events(), &{&1.payload.host_id, &1})
    assert events |> Map.keys() |> Enum.sort() == Enum.sort(for name <- ~w(mac-1 mac-2 mac-4 mac-5), do: named(name).id)
    assert Enum.all?(Map.values(events), &(&1.type == "infrastructure.host_limits_changed"))
    reason = "Symphony stopped this Mac VM taking GitHub jobs: the Mac runs them in a job VM of their own."

    alone =
      "Symphony stopped this Mac VM taking GitHub jobs, its only work: the Mac runs them in a job VM of their own, which it can make once this VM is stopped."

    assert %{places: 2, tickets: 2, github_jobs: 0, reason: ^reason} = events[named("mac-1").id].payload
    assert %{places: 1, tickets: 1, github_jobs: 0, reason: ^reason} = events[named("mac-5").id].payload
    assert %{places: 0, tickets: 0, github_jobs: 0, reason: ^alone} = events[named("mac-2").id].payload
    assert %{places: 0, tickets: 0, github_jobs: 0, reason: ^alone} = events[named("mac-4").id].payload

    # Once: the next start finds nothing to change.
    restart_symphony_store()
    assert length(Infrastructure.events()) == 4
  end

  describe "the row of a Mac VM that takes no work" do
    @words "Takes no work: Stop it so this Mac can make a job VM."

    defp set!(host, changes) do
      {:ok, host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host.id, changes, DateTime.utc_now()), do: {:ok, host, []} end)
      host
    end

    # A Mac and a PC that report, each with its tickets VM and a second VM whose limits are `second`.
    defp machines_with_two_vms(second) do
      heard = DateTime.to_iso8601(DateTime.utc_now())

      [mac, pc] =
        saved!([
          %{name: "tony-mac", kind: "machine", agent_arch: "darwin-arm64", last_reported_at: heard},
          %{name: "tony-pc", kind: "machine", agent_arch: "windows-amd64", last_reported_at: heard}
        ])

      tickets = limits(places: 2, tickets: 2, github_jobs: 0, kept_for_github: 0)

      saved!([
        %{name: "mac-tickets", kind: "host", machine_id: mac.id, vm_name: "symphony-host", vm_limits: tickets, last_reported_at: heard},
        %{name: "mac-second", kind: "host", machine_id: mac.id, vm_name: "mac-second", vm_limits: second, last_reported_at: heard},
        %{name: "linux-tickets", kind: "host", machine_id: pc.id, vm_name: "symphony-host", vm_limits: tickets, last_reported_at: heard},
        %{name: "linux-second", kind: "host", machine_id: pc.id, vm_name: "linux-second", vm_limits: second, last_reported_at: heard}
      ])

      mac
    end

    test "it says so from its limits, as long as it keeps the Mac from making a job VM" do
      mac = machines_with_two_vms(limits(places: 2, tickets: 0, github_jobs: 2, kept_for_github: 0))
      assert Infrastructure.host_status(named("mac-second")) == nil

      # Symphony starts on this version: the VM that took GitHub jobs alone takes no work, and its row says what to do.
      restart_symphony_store()
      assert named("mac-second").vm_limits["places"] == 0
      assert Infrastructure.host_status(named("mac-second")) == @words
      assert HostVm.no_work_status() == @words

      # The VMs that take work, the Mac itself, and a Linux VM that takes none (it keeps no job VM from being made) say
      # nothing.
      set!(named("linux-second"), %{vm_limits: limits(places: 0, tickets: 0, github_jobs: 0, kept_for_github: 0)})
      for name <- ~w(mac-tickets linux-tickets linux-second), do: assert(Infrastructure.host_status(named(name)) == nil)
      assert Infrastructure.host_status(mac) == nil

      # A status of the VM's own comes first.
      set!(named("mac-second"), %{recovery: %{"step" => "restart", "at" => DateTime.to_iso8601(DateTime.utc_now())}})
      assert Infrastructure.host_status(named("mac-second")) == "Restarting host"
      set!(named("mac-second"), %{recovery: nil})

      # A site deployed to it is work, and removing it would take the site down.
      environment = Entity.new(Environment, %{repository_id: "example-site", name: "production", host_id: named("mac-second").id}, DateTime.utc_now())
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Environment, environment), []} end)
      assert Infrastructure.host_status(named("mac-second")) == nil
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.delete(Environment, environment.id), []} end)
      assert Infrastructure.host_status(named("mac-second")) == @words

      # A person stops the Mac's other VM. While its row says "Stopping host", or "Stop failed", it still runs: the
      # words stay.
      stopped_by = %{"by" => "Tony", "why" => "", "at" => DateTime.to_iso8601(DateTime.utc_now())}
      set!(named("mac-tickets"), %{stopped_by: stopped_by, recovery: %{"step" => "stop", "at" => "now"}})
      assert Infrastructure.host_status(named("mac-tickets")) == "Stopping host"
      assert Infrastructure.host_status(named("mac-second")) == @words
      set!(named("mac-tickets"), %{recovery: %{"step" => "stop", "at" => "now", "failed" => "tart did not answer"}})
      assert Infrastructure.host_status(named("mac-tickets")) == "Stop failed"
      assert Infrastructure.host_status(named("mac-second")) == @words

      # Once it is stopped, one macOS VM runs, and the Mac can make its job VM.
      set!(named("mac-tickets"), %{recovery: %{"step" => "stop", "done" => "now"}})
      assert Infrastructure.host_status(named("mac-tickets")) == "Stopped by Tony"
      assert Infrastructure.host_status(named("mac-second")) == nil
    end

    test "a Mac that can make no job VM says why on its own row, in its agent's words, unless its fence says it" do
      mac = machines_with_two_vms(limits(places: 2, tickets: 2, github_jobs: 0, kept_for_github: 0))
      pc = named("tony-pc")
      two = "This Mac already runs two macOS VMs."
      said = fn machine, report -> Infrastructure.host_status(set!(machine, %{last_report: report})) end

      # Both of its VMs take tickets: no VM's row has anything to say, and the Mac's says it.
      assert said.(mac, %{"github_runner" => %{"ready" => false, "problem" => two}}) == "Takes no macOS job: " <> two
      assert HostVm.no_macos_job_prefix() == "Takes no macOS job: "
      for name <- ~w(mac-tickets mac-second), do: assert(Infrastructure.host_status(named(name)) == nil)
      # An installed fence is nothing to say; one that is not is the more exact reason, which the row says by itself.
      assert said.(mac, %{"github_runner" => %{"ready" => false, "problem" => two}, "job_vm_fence" => %{"state" => "installed"}}) == "Takes no macOS job: " <> two

      for state <- ~w(fetching failed ready_to_install) do
        assert said.(mac, %{"github_runner" => %{"ready" => false, "problem" => "No fence."}, "job_vm_fence" => %{"state" => state}}) == nil
      end

      # A Mac that is ready, or said nothing of GitHub's jobs, says nothing; nor does a machine that is no Mac.
      assert said.(mac, %{"github_runner" => %{"ready" => true}}) == nil
      assert said.(mac, %{}) == nil
      assert said.(pc, %{"github_runner" => %{"ready" => false, "problem" => two}}) == nil

      # What a silent Mac last said is not told as current.
      long_ago = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -86_400))
      silent = set!(mac, %{last_reported_at: long_ago, last_report: %{"github_runner" => %{"ready" => false, "problem" => two}}})
      # Its VM reports: the Mac is on, and only its agent is not heard.
      assert Infrastructure.host_status(silent) == "Agent not reporting"
    end

    test "a Mac VM nobody set limits on, and one that takes tickets, say nothing" do
      machines_with_two_vms(nil)
      assert Infrastructure.host_status(named("mac-second")) == nil
      set!(named("mac-second"), %{vm_limits: limits(places: 1, tickets: 1, github_jobs: 0, kept_for_github: 0)})
      assert Infrastructure.host_status(named("mac-second")) == nil
    end
  end
end
