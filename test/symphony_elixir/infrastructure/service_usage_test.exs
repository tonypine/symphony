defmodule SymphonyElixir.Infrastructure.ServiceUsageTest do
  # What a host reports of its containers is kept for a day, a quarter of an hour at a time, with its spikes.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{Compose, Host, ServiceUsage, Store}

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  @now ~U[2026-12-17 12:07:00Z]

  defp used(last, highest, ago), do: %{"last" => last, "highest" => highest, "highest_seconds_ago" => ago}
  defp rows(world), do: Store.read(fn -> Store.where(ServiceUsage, :environment_id, world.environment_id) end) |> Enum.sort_by(& &1.quarter)
  defp kept(world, usage, now), do: {:ok, :kept, []} = Store.write(fn -> with(:ok <- ServiceUsage.record(world.host.id, ServiceUsage.read_report(usage), now), do: {:ok, :kept, []}) end)

  defp bucket(ago, services), do: %{"seconds_ago" => ago, "services" => services}
  defp postgres(cpu), do: %{"shop-production/postgres" => %{"cpu" => cpu, "memory_mb" => used(50, 60, 30)}}

  test "a quarter reported twice keeps its higher spike and its later value, and one Symphony missed is filled in", world do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    site = "#{live.plan["app"]["project"]["name"]}/#{Compose.app_service("site", live.id)}"
    kept(world, %{"buckets" => [bucket(1320, postgres(used(1, 80, 1000))), bucket(420, Map.put(postgres(used(2, 14, 60)), site, %{"memory_mb" => used(5, 9, 10)}))]}, @now)
    # A minute later the clocks are a moment apart: it is the same quarter.
    kept(world, %{"buckets" => [bucket(479, postgres(used(3, 9, 5)))]}, DateTime.add(@now, 60))

    assert [%{quarter: "2026-12-17T11:45:00Z"} = missed, %{quarter: "2026-12-17T12:00:00Z"} = running] = rows(world)
    assert missed.services["postgres"]["cpu"] == %{"last" => 1, "highest" => 80, "highest_at" => "2026-12-17T11:50:20Z"}
    assert running.services["postgres"]["cpu"] == %{"last" => 3, "highest" => 14, "highest_at" => "2026-12-17T12:06:00Z"}
    assert running.services["site"] == %{"memory_mb" => %{"last" => 5, "highest" => 9, "highest_at" => "2026-12-17T12:06:50Z"}}

    kept(world, %{"buckets" => [bucket(480, postgres(used(4, 90, 1)))]}, DateTime.add(@now, 61))
    assert List.last(rows(world)).services["postgres"]["cpu"]["highest"] == 90
  end

  test "a day is kept, and no more", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    start = ~U[2026-12-16 00:00:00Z]
    for quarter <- 0..130, do: kept(world, %{"buckets" => [bucket(0, postgres(used(1, quarter, 0)))]}, DateTime.add(start, quarter * 900))
    assert length(rows(world)) == 97
    assert hd(rows(world)).quarter == "2026-12-16T08:30:00Z"
    # A quarter from before it is not taken in.
    kept(world, %{"buckets" => [bucket(100_000, postgres(used(1, 1, 0)))]}, DateTime.add(start, 130 * 900))
    assert length(rows(world)) == 97
  end

  test "a host's report is read, kept and shown: now from the last report, nothing of now once it is silent", world do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))

    usage = %{
      "now" => %{"shop-production/postgres" => %{"cpu_percent" => 1.5, "memory_mb" => 53, "limit_mb" => 1024}, "other/x" => %{"cpu_percent" => "no"}, "bad" => 1},
      "storage_mb" => %{"shop-production/postgres" => 48, "other" => nil},
      "buckets" => [bucket(60, postgres(used(1, 14, 30))), %{"seconds_ago" => -1}, "x", bucket(60, %{"shop-production/redis" => %{"cpu" => %{"last" => 1}}})]
    }

    host = DeployWorld.report!(world.host, %{"usage" => usage})
    assert host.last_report["usage"]["storage_mb"] == %{"shop-production/postgres" => 48}
    refute Map.has_key?(host.last_report["usage"], "buckets")

    {:ok, view} = Infrastructure.environment(world.environment_id)
    shown = ServiceUsage.of_services(view.usage, view.environment, live, host)
    assert %{cpu: %{now: 1.5, highest: 14, points: [%{value: 14}]}, storage_mb: 48} = shown["postgres"]
    assert %{now_mb: 53, highest_mb: 60, limit_mb: 1024} = shown["postgres"].memory
    assert %{cpu: nil, memory: %{now_mb: nil, points: []}, storage_mb: nil} = shown["redis"]

    {:ok, silent, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, host.id, %{last_reported_at: "2026-01-01T00:00:00Z"}, DateTime.utc_now()), do: {:ok, host, []}) end)
    shown = ServiceUsage.of_services(view.usage, view.environment, live, silent)
    assert %{cpu: %{now: nil, highest: 14}, memory: %{now_mb: nil, limit_mb: nil, highest_mb: 60}} = shown["postgres"]
    assert ServiceUsage.of_services([], view.environment, nil, host) == %{}
  end

  test "a site put up by hand is read by its own project, and a report without usage keeps nothing", world do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    by_hand = %{live | plan: Map.put(live.plan, "adopted", %{"project" => "by-hand"})}
    assert {"by-hand/site", "site"} in ServiceUsage.names(DeployWorld.environment(world), by_hand)
    assert ServiceUsage.read_report(nil) == nil
    assert ServiceUsage.read_report(%{"now" => 1}) == %{"now" => %{}, "storage_mb" => %{}, "buckets" => []}
    assert ServiceUsage.record(world.host.id, nil, @now) == :ok
    assert rows(world) == []
    assert ServiceUsage.prefix() == "sus"
  end
end
