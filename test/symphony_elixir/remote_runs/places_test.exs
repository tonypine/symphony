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

  test "on a host whose agent counts folders, a kept sandbox and a new run of another ticket hold two places" do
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

  test "one more run gets an even part of the host's room, less the jobs beyond their kept places" do
    limits = %{places: 5, tickets: 4, github_jobs: 2, kept_for_github: 0, place_reserve_mb: 3072}
    limits = Map.put(limits, :free_memory_floor_mb, 1024)
    linux = put_in(host([], limits, %{"places_by_runs" => true}), [:last_report, "ram_gb"], 9.7)
    held = &%{"hst_1" => MapSet.new(&1)}

    assert Places.even_memory_part_mb(linux, held.([])) == 7884
    assert Places.even_memory_part_mb(linux, held.([{:ticket, "web-issue-1"}])) == 3942
    assert Places.even_memory_part_mb(linux, held.([{:github_job, "job-1"}])) == 7884 - 3072
    assert Places.even_memory_part_mb(linux, held.([{:ticket, "web-issue-1"}, {:ticket, "web-issue-2"}])) == 3072

    # Not known, or shared by nobody: what one place holds.
    assert Places.even_memory_part_mb(host([], Map.put(limits, :place_max_mb, 5000)), held.([])) == 5000
    assert Places.even_memory_part_mb(host([], nil), held.([])) == 4096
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
    # The ticket that asks holds one of the sandboxes that agent counts: it is not counted against itself.
    assert Places.free_for(unlisted.(4), "web-issue-9", %{}) == {1, nil}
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

  test "a report frees a place when a run it listed no longer goes, or its host takes more" do
    going = %{"run_id" => "issue-1-10-1", "starting" => false, "runner_gone" => false}
    host = fn runs, total -> [] |> host(nil, %{"slots_total" => total}) |> put_in([:last_report, "runs"], runs) end

    assert Places.freed?(nil, host.([], 2))
    assert Places.freed?(host.([going], 2), host.([], 2))
    assert Places.freed?(host.([going], 2), host.([%{going | "runner_gone" => true}], 2))
    assert Places.freed?(host.([], 1), host.([], 2))
    refute Places.freed?(host.([going], 2), host.([going], 2))
    refute Places.freed?(host.([], 2), host.([going], 2))
    refute Places.freed?(%{last_report: nil}, %{last_report: nil})
  end

  describe "a host whose agent counts places by runs" do
    defp by_runs(sandboxes, runs, limits \\ nil) do
      sandboxes |> host(limits, %{"places_by_runs" => true}) |> put_in([:last_report, "runs"], runs)
    end

    # A run as the host's agent lists it: over (its runner gone) unless said otherwise. One it is still starting is
    # listed with its runner not gone, as the agent's contract report has it (`run-starting`).
    defp reported(run_id, facts), do: Map.merge(%{"run_id" => run_id, "starting" => false, "runner_gone" => facts["starting"] != true}, facts)

    defp contract_run(run_id) do
      report = "test/support/fixtures/host_agent/report.json" |> File.read!() |> Jason.decode!()
      Enum.find(report["runs"], &(&1["run_id"] == run_id))
    end

    test "a sandbox folder with no run in it holds nothing" do
      host = by_runs(["web-issue-1", "web-issue-2"], [reported("issue-1-10-1", %{}), reported("issue-2-10-1", %{})])
      assert Places.free(host, :ticket) == {4, nil}

      # The same report from an agent that counts folders holds two places.
      assert Places.free(put_in(host, [:last_report, "capacity", "places_by_runs"], nil), :ticket) == {2, nil}
    end

    test "a run paused on a person's answer, whose spec Symphony keeps, holds its place" do
      run!("issue-1-10-1", "issue-1")
      assert Places.free(by_runs(["web-issue-1"], [reported("issue-1-10-1", %{"runner_gone" => false})]), :ticket) == {3, nil}
      # However the host reports it: the spec is what holds.
      assert Places.free(by_runs(["web-issue-1"], []), :ticket) == {3, nil}
    end

    test "a run the host reports as going holds a place by its ticket, starting or with its runner up" do
      going = reported("issue-1-10-1", %{"runner_gone" => false})
      assert Places.free(by_runs(["web-issue-1"], [going]), :ticket) == {3, nil}

      # One whose sandbox is not made yet holds under the sandbox Symphony knows it by, else under its own id.
      starting = reported("issue-2-10-1", %{"starting" => true})
      assert Places.free(by_runs(["web-issue-1"], [going, starting]), :ticket) == {2, nil}
      run!("issue-2-10-1", "issue-2")
      assert Places.free(by_runs(["web-issue-1"], [going, starting]), :ticket) == {2, nil}

      # A pull request's run in its own sandbox, and a run whose id names no ticket.
      own = reported("pr-web-7-10-1", %{"runner_gone" => false})
      odd = reported("odd", %{"starting" => true})
      assert Places.free(by_runs(["run-pr-web-7-10-1"], [own, odd]), :ticket) == {1, nil}
    end

    test "the ticket that asks is not counted against itself, with either kind of agent" do
      going = reported("issue-1-10-1", %{"runner_gone" => false})
      limits = %{places: 1, tickets: 1, github_jobs: 0, kept_for_github: 0}

      assert Places.free(by_runs(["web-issue-1"], [going], limits), :ticket) == {0, :no_free_slot}
      assert Places.free_for(by_runs(["web-issue-1"], [going], limits), "web-issue-1", %{}) == {1, nil}
      assert Places.free_for(host(["web-issue-1"], limits), "web-issue-1", %{}) == {1, nil}
      assert Places.free_for(host(["web-issue-1"], limits), "web-issue-2", %{}) == {0, :no_free_slot}
    end

    test "a run id names its ticket, a run that only saves its work too" do
      assert Places.issue_of_run("01MA098SYBNEAD3PP5SMV4CQD6-1797542988101507-31362") == "01MA098SYBNEAD3PP5SMV4CQD6"
      assert Places.issue_of_run("issue-1-save-1797542988101507") == "issue-1"
      assert Places.issue_of_run("run-1") == nil
    end

    test "a run that saves a sandbox's work holds the one place of its ticket, kept and reported" do
      run!("issue-1-save-1797542988101507", "issue-1")
      saving = reported("issue-1-save-1797542988101507", %{"runner_gone" => false})
      assert Places.free(by_runs(["web-issue-1"], [saving]), :ticket) == {3, nil}
    end

    test "a run just sent into a sandbox the host lists with no runner up is charged its memory" do
      limits = Map.merge(@three, %{places: 4, tickets: 4, kept_for_github: 0, place_reserve_mb: 4096, free_memory_floor_mb: 0})
      idle = fn runs -> by_runs(["web-issue-1", "web-issue-2"], runs, limits) |> put_in([:last_report, "capacity", "memory_available_mb"], 6000) end
      gone = [reported("issue-1-10-1", %{}), reported("issue-2-10-1", %{})]

      # Both folders are idle, and the memory free is all the host's: one run fits, and a second would not.
      assert Places.free(idle.(gone), :ticket) == {4, nil}
      run!("issue-1-20-1", "issue-1")
      assert Places.free(idle.(gone), :ticket) == {0, {:low_memory, 1904, 4096}}
      # A run the host is still starting (image pull, sandbox creation: minutes) has no runner up either, though the
      # agent lists it with its runner not gone: it is charged until its runner is up.
      starting = reported("issue-1-20-1", %{"starting" => true})
      assert starting == %{"run_id" => "issue-1-20-1", "starting" => true, "runner_gone" => false}
      assert Map.take(contract_run("run-starting"), ["starting", "runner_gone"]) == Map.take(starting, ["starting", "runner_gone"])
      assert Places.free(idle.([starting, reported("issue-2-10-1", %{})]), :ticket) == {0, {:low_memory, 1904, 4096}}
      assert Places.low_memory(idle.([starting, reported("issue-2-10-1", %{})])) == {:low_memory, 1904, 4096}

      # Its runner is up: what it uses is out of what the host reports available.
      up = [reported("issue-1-20-1", %{"runner_gone" => false}), reported("issue-2-10-1", %{})]
      assert Places.free(idle.(up), :ticket) == {3, nil}

      # An agent that counts folders says nothing of runners: a sandbox it lists is taken as counted.
      assert Places.free(put_in(idle.(gone), [:last_report, "capacity", "places_by_runs"], nil), :ticket) == {2, nil}
    end
  end
end
