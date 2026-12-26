defmodule SymphonyElixir.Infrastructure.HostMemoryTest do
  # One calculation behind what a host's card says, what is let through and where a ticket may go.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Infrastructure, SavedEnvironments}
  alias SymphonyElixir.Infrastructure.{Compose, Deploy, Entity, Environment, Host, HostMemory, Move, Store, VmLimits}
  alias SymphonyElixir.RemoteRuns.{Placement, Places}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "apps"})
    %{host: reporting!(host, %{"ram_gb" => 20}, 4)}
  end

  defp reporting!(host, machine, slots) do
    capacity = %{"host_kind" => "linux", "slots_total" => slots, "slots_used" => 0, "platform" => "linux-amd64"}
    {:ok, host} = Infrastructure.report_host(host.id, %{"status" => "live", "services" => %{}, "machine" => machine, "capacity" => capacity})
    host
  end

  # The tickets placed on an empty host.
  defp slots(host), do: host |> Places.free(:ticket, %{}) |> elem(0)

  defp promises(host), do: Store.read(fn -> HostMemory.promises(host.id) end)

  defp live!(revision, plan, state \\ "live") do
    fields = %{environment_id: revision.environment_id, revision_id: revision.id, kind: "deploy", state: state, plan: plan}
    {:ok, _live, []} = Store.write(fn -> with(:ok <- Store.insert(Deploy, Entity.new(Deploy, fields, DateTime.utc_now())), do: {:ok, :live, []}) end)
  end

  test "an environment is promised its limits from when it is saved, and the larger while its live version has more", %{host: host} do
    assert promises(host) == []
    assert HostMemory.reserved_mb([]) == 0
    assert HostMemory.tickets_at_once(host, []) == 4

    revision = SavedEnvironments.save!("shop", "production", %{host_id: host.id, services: ["site", "postgres"]})
    assert [%{label: "shop, production", memory_mb: 1536}] = promises(host)
    # 20 GB less the connector and the environment is 18 688 MB: four tickets.
    assert HostMemory.reserved_mb(promises(host)) == 1792
    assert HostMemory.tickets_at_once(host, promises(host)) == 4

    live!(revision, %{"memory_mb" => 6144})
    assert [%{memory_mb: 6144}] = promises(host)
    assert HostMemory.tickets_at_once(host, promises(host)) == 3

    # A deploy that runs starts what it planned, more than was saved or is live.
    live!(revision, %{"memory_mb" => 8192}, "running")
    assert [%{memory_mb: 8192}] = promises(host)
    live!(revision, %{"memory_mb" => 16_384}, "failed")
    assert [%{memory_mb: 8192}] = promises(host)
  end

  test "a ticket is placed by the same number the card says, though the agent still says more", %{host: host} do
    assert slots(host) == 4
    SavedEnvironments.save!("shop", "production", %{host_id: host.id, services: %{"site" => %{"memory_mb" => 4096}, "postgres" => %{"memory_mb" => 4096}}})
    assert slots(host) == 2
    assert HostMemory.fit(host, [], 8192).tickets == 2
    # With the environments out of reach, a ticket goes by what the agent says, as it does with the runs out of reach.
    assert run_store_table_unreadable(Environment.table(), fn -> slots(host) end) == 4

    SavedEnvironments.save!("shop", "preview", %{host_id: host.id, services: %{"site" => %{"memory_mb" => 4096}, "postgres" => %{"memory_mb" => 4096}}})
    assert slots(host) == 0
    assert Placement.pick(%{issue_id: "issue-none"}, :linux) == {:error, :no_free_slot}
  end

  test "a site on its way to a host is promised its memory there from the moment its move starts, and no more once it failed", %{host: host} do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: old}} = Infrastructure.enrol_host(token, %{name: "old"})
    %{environment_id: id} = SavedEnvironments.save!("shop", "production", %{host_id: old.id, services: %{"site" => %{"memory_mb" => 4096}, "postgres" => %{"memory_mb" => 4096}}})
    assert {promises(host), slots(host)} == {[], 4}

    fields = %{environment_id: id, from_host_id: old.id, to_host_id: host.id, state: "running"}
    move = Entity.new(Move, fields, DateTime.utc_now())
    {:ok, _move, []} = Store.write(fn -> with(:ok <- Store.insert(Move, move), do: {:ok, move, []}) end)
    assert [%{environment_id: ^id, label: "shop, production", memory_mb: 8192}] = promises(host)
    assert [%{memory_mb: 8192}] = promises(old)
    assert slots(host) == 2

    {:ok, _move, []} = Store.write(fn -> with({:ok, move} <- Store.update(Move, move.id, %{state: "failed"}, DateTime.utc_now()), do: {:ok, move, []}) end)
    assert {promises(host), slots(host)} == {[], 4}
  end

  test "limits a person set hold beside what the sites are promised", %{host: host} do
    set = %{places: 3, tickets: 3, github_jobs: 1, kept_for_github: 1}
    limits = :linux |> VmLimits.default(%{"memory_gb" => 20}) |> struct!(set) |> VmLimits.to_map()
    {:ok, host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, host.id, %{vm_limits: limits}, DateTime.utc_now()), do: {:ok, host, []}) end)
    assert HostMemory.tickets_at_once(host, []) == 2
    SavedEnvironments.save!("shop", "production", %{host_id: host.id, services: %{"site" => %{"memory_mb" => 4096}, "postgres" => %{"memory_mb" => 4096}}})
    set = VmLimits.of(host)
    room = div(20_480 - 8192 - Compose.connector_memory_mb() - set.free_memory_floor_mb, set.place_reserve_mb)
    assert HostMemory.places_at_once(host, set, promises(host)) == min(3, room)

    # Why it holds fewer than it is set to, with the numbers, and nothing while it holds them all.
    assert HostMemory.describe_fewer_places(host, set, []) == nil
    set = %{set | place_reserve_mb: 6144, free_memory_floor_mb: 1024}

    assert HostMemory.describe_fewer_places(host, set, promises(host)) ==
             "set to 3 at once, 1 fits: 20480 MB reported, 8448 MB promised to its sites and their connector, 1024 MB kept free, 6144 MB guaranteed to each"

    assert HostMemory.describe_fewer_places(host, %{set | place_reserve_mb: 4096}, promises(host)) =~ "set to 3 at once, 2 fit: "
    assert HostMemory.tickets_at_once(host, promises(host)) == min(2, room - 1)
  end

  test "what a host has left, and what it is short of", %{host: host} do
    assert HostMemory.fit(host, [], 2944) == %{total_mb: 20_224, tickets: 4, tickets_now: 4, left_mb: 20_224 - 2944 - 16_384, missing_mb: 0}
    neighbour = [%{environment_id: "env_1", label: "shop, production", memory_mb: 18_000}]
    assert %{tickets: 0, tickets_now: 0, left_mb: 0, missing_mb: 720} = HostMemory.fit(host, neighbour, 2944)
    assert %{tickets: 0, left_mb: 1224, missing_mb: 0} = HostMemory.fit(host, neighbour, 1000)
  end

  test "the room a host has for its tickets' sandboxes is what the promises, the system, the free floor and the GitHub jobs leave", %{host: host} do
    limits = VmLimits.default(:linux, %{"memory_gb" => 20})
    assert limits.github_jobs > limits.kept_for_github and limits.kept_for_github > 0
    kept_mb = 1024 + limits.free_memory_floor_mb + limits.kept_for_github * limits.place_reserve_mb
    assert HostMemory.sandboxes_room_mb(host, limits, []) == 20_480 - kept_mb

    SavedEnvironments.save!("shop", "production", %{host_id: host.id, services: ["site"]})
    promised = promises(host)
    assert HostMemory.sandboxes_room_mb(host, limits, promised) == 20_480 - kept_mb - HostMemory.reserved_mb(promised)
    assert HostMemory.sandboxes_room_mb(host, limits, [%{environment_id: "env_1", label: "shop, production", memory_mb: 30_000}]) == 0
    assert HostMemory.sandboxes_room_mb(%{last_report: nil}, limits, []) == nil
  end

  test "the limits a host's agent is sent say the room its runs and GitHub jobs share, the reserves kept for GitHub in it", %{host: host} do
    assert HostMemory.limits_for_agent(%{host | vm_limits: nil}) == nil
    limits = VmLimits.default(:linux, %{"memory_gb" => 20})
    limited = %{host | vm_limits: VmLimits.to_map(limits)}
    sent = fn host -> Store.read(fn -> HostMemory.limits_for_agent(host) end) end
    room_mb = 20_480 - 1024 - limits.free_memory_floor_mb
    assert HostMemory.work_room_mb(host, limits, []) == room_mb
    assert sent.(limited) == Map.put(VmLimits.to_map(limits), "work_room_mb", room_mb)
    # Never less than one's reserve, and unsaid while the host's memory is not known.
    assert sent.(put_in(limited.last_report["ram_gb"], 1))["work_room_mb"] == limits.place_reserve_mb
    assert sent.(%{limited | last_report: nil}) == VmLimits.to_map(limits)
  end

  test "a host that never said its memory takes what its agent says", %{host: host} do
    silent = reporting!(host, %{}, 3)
    assert HostMemory.reported_mb(silent) == nil
    SavedEnvironments.save!("shop", "production", %{host_id: host.id, services: ["site"]})
    assert slots(silent) == 3
    assert HostMemory.tickets_at_once(silent, promises(silent)) == 3
    assert HostMemory.most_tickets(%{last_report: nil}) == 0
    assert HostMemory.reported_mb(%{last_report: nil}) == nil
  end

  test "data a person put up keeps its own limits, and a plan from before it said its memory is summed", %{host: host} do
    revision = SavedEnvironments.save!("shop", "production", %{host_id: host.id, services: ["site", "postgres", "redis"]})
    by_hand = %{"project" => "shop-production", "services" => ["postgres", "redis"], "memory_mb" => 3000}

    {:ok, environment, []} =
      Store.write(fn -> with({:ok, environment} <- Store.update(Environment, revision.environment_id, %{adopted_data: by_hand}, DateTime.utc_now()), do: {:ok, environment, []}) end)

    assert Store.read(fn -> HostMemory.promised_to(environment) end) == 3512
    assert HostMemory.deployed_mb(%{"app" => %{"project" => %{"memory_mb" => 1024}}, "data_project" => nil}, environment) == 4024
    assert HostMemory.deployed_mb(%{"app" => %{"project" => %{"memory_mb" => 1024}}, "data_project" => %{"memory_mb" => 100}}, %{}) == 1124
    assert HostMemory.deployed_mb(%{"adopted" => %{"memory_mb" => 900}, "adopts" => %{"data" => %{"memory_mb" => 100}}}, %{}) == 1000
  end
end
