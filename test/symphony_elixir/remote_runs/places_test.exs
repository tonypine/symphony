defmodule SymphonyElixir.RemoteRuns.PlacesTest do
  # The one count of what a host holds (SymphonyElixir.RemoteRuns.Places).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Infrastructure.VmLimits
  alias SymphonyElixir.RemoteRuns.Places

  @three %{places: 3, tickets: 2, github_jobs: 2, kept_for_github: 1}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  # A host whose agent lists its sandboxes, with the limits a person set (nil for none).
  defp host(sandboxes, limits, capacity \\ %{}) do
    stored = limits && VmLimits.to_map(struct!(VmLimits.default(:macos, %{"memory_gb" => 12}), limits))
    reported = Map.merge(%{"host_kind" => "linux", "slots_total" => 4, "slots_used" => length(sandboxes), "sandboxes" => sandboxes}, capacity)
    %{id: "hst_1", name: "linux-1", vm_limits: stored, last_report: %{"capacity" => reported}}
  end

  defp run!(run_id, ticket, subject \\ %{type: "ticket"}) do
    spec = %{run_id: run_id, host_id: "hst_1", subject: subject, ticket: %{repo_key: "web", issue_id: ticket}}
    :ok = RunStore.put_run_spec(run_id, spec)
  end

  test "a kept sandbox and a new run of another ticket hold two places" do
    run!("run-2", "issue-2")
    assert Places.free(host(["web-issue-1"], nil), :ticket) == {2, nil}
    assert Places.free(host(["web-issue-1", "web-issue-2"], nil), :ticket) == {2, nil}
  end

  test "a pull request's run holds the place of its own sandbox, and a spec that names neither one of its own" do
    run!("run-pr", "pr-7", %{type: "pull_request"})
    assert Places.free(host(["run-run-pr"], nil), :ticket) == {3, nil}
    :ok = RunStore.put_run_spec("run-old", %{run_id: "run-old", host_id: "hst_1"})
    :ok = RunStore.put_run_spec("nameless", %{host_id: "hst_1"})
    assert Places.free(host(["run-run-pr"], nil), :ticket) == {1, nil}
  end

  test "tickets never take the place kept for GitHub" do
    host = host(["web-issue-1", "web-issue-2"], @three)
    assert Places.free(host, :ticket) == {0, :kept_for_github}
    assert Places.free(host, :github_job) == {1, nil}
  end

  test "two jobs and one ticket fill three places" do
    :ok = Places.reserve("job-1", "hst_1", :github_job, "job-1")
    :ok = Places.reserve("job-2", "hst_1", :github_job, "job-2")
    host = host(["web-issue-1"], @three)
    assert Places.free(host, :ticket) == {0, :no_free_slot}
    assert Places.free(host, :github_job) == {0, :no_free_slot}

    :ok = Places.release("job-2")
    assert Places.free(host, :ticket) == {1, nil}
    assert Places.free(host, :github_job) == {1, nil}
    :ok = Places.release("job-1")
  end

  test "each kind has its own most, however many places are free" do
    roomy = %{places: 5, tickets: 1, github_jobs: 1, kept_for_github: 0}
    :ok = Places.reserve("job-1", "hst_1", :github_job, "job-1")
    assert Places.free(host(["web-issue-1"], roomy), :ticket) == {0, :no_free_slot}
    assert Places.free(host(["web-issue-1"], roomy), :github_job) == {0, :no_free_slot}
    :ok = Places.release("job-1")
    assert Places.free(host([], %{places: 0, tickets: 0, github_jobs: 0, kept_for_github: 0}), :ticket) == {0, :no_free_slot}
  end

  test "an agent without a sandbox list is counted as before" do
    run!("run-2", "issue-2")
    unlisted = fn used -> update_in(host([], nil, %{"slots_used" => used}), [:last_report, "capacity"], &Map.delete(&1, "sandboxes")) end
    assert Places.free(unlisted.(0), :ticket) == {3, nil}
    assert Places.free(unlisted.(1), :ticket) == {3, nil}
    assert Places.free(unlisted.(4), :ticket) == {0, :no_free_slot}
    assert Places.free(%{id: "hst_1", last_report: nil}, :ticket) == {0, :no_free_slot}
  end

  test "low free memory holds new work, counting the places its host has not reported yet" do
    limits = %{place_reserve_mb: 2048, free_memory_floor_mb: 1024}
    with_memory = fn available -> host(["web-issue-1"], Map.merge(@three, limits), %{"memory_available_mb" => available}) end
    assert Places.free(with_memory.(3072), :ticket) == {1, nil}
    assert Places.free(with_memory.(3071), :ticket) == {0, {:low_memory, 3071, 3072}}
    assert Places.low_memory(with_memory.(3071)) == {:low_memory, 3071, 3072}

    # A job being started will take its share of what the report called free.
    :ok = Places.reserve("job-1", "hst_1", :github_job, "job-1")
    assert Places.free(with_memory.(5000), :ticket) == {0, {:low_memory, 2952, 3072}}
    assert Places.free(with_memory.(5120), :ticket) == {1, nil}
    :ok = Places.release("job-1")

    # Nobody set this host's limits: it takes what it took.
    assert Places.free(host([], nil, %{"memory_available_mb" => 10}), :ticket) == {4, nil}
  end

  test "a reservation is gone as soon as its process ended" do
    for n <- 1..200 do
      {pid, ref} = spawn_monitor(fn -> Places.reserve("run-#{n}", "hst_1", :ticket, "web-issue-#{n}") end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert Places.reserved_on("hst_1") == []
    end

    :ok = Places.reserve("run-mine", "hst_1", :ticket, "web-issue-1")
    assert Places.reserved_on("hst_1") == ["run-mine"]
    assert Places.reserved_on("hst_2") == []
    :ok = Places.release("run-mine")
  end
end
