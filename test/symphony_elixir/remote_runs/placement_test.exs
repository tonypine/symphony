defmodule SymphonyElixir.RemoteRuns.PlacementTest do
  # Where a ticket's next remote run goes (SymphonyElixir.RemoteRuns.Placement): back to its last
  # host, else the host of its kind with the most free slots, counting the runs Symphony keeps a
  # spec for.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.Dispatch.HostHold
  alias SymphonyElixir.{Infrastructure, RepoManifest, TicketEvents}
  alias SymphonyElixir.Infrastructure.{AgentUpdate, CommandStream, Host, Store}
  alias SymphonyElixir.RemoteRuns.{Control, Placement, Places}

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

  describe "a ticket whose last host is full" do
    setup do
      root = Path.join(System.tmp_dir!(), "placement-full-#{System.unique_integer([:positive])}")
      Application.put_env(:symphony_elixir, :saved_work_root, root)
      on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_root) && File.rm_rf(root) end)

      # Two other tickets' runs go on the host that holds the ticket's sandbox: it has no place left.
      full = host!("linux-1", "linux", 2, 2)
      going = for other <- ["other-1", "other-2"], do: %{run_id: "#{other}-10-1", starting: false, runner_gone: false}
      report_runs!(full, ["web-issue-1", "web-other-1", "web-other-2"], going)
      roomy = host!("linux-2", "linux", 2, 0)
      %{full: full, roomy: roomy, saved_work_root: root, order: [{:linux, %{}}]}
    end

    test "waits for that host, which the refusal and the reason a person reads name, while the work in its sandbox there has no save", ctx do
      dispatched!(@ticket, "run-0", ctx.full)

      assert Placement.pick(@ticket, :linux) == {:error, {:last_host_full, "linux-1"}}
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:last_host_full, "linux-1"}}
      assert HostHold.describe({:last_host_full, "linux-1"}) == "linux-1 is full, and its sandbox there holds work Symphony has no save of: it waits for a place on linux-1"
      # A ticket of no repository has no saved work to go on from.
      assert Placement.pick_in_order(Map.delete(@ticket, :repo_key), ctx.order) == {:error, {:last_host_full, "linux-1"}}
    end

    test "goes on another VM of its system when the saved work is the save of the latest run in that sandbox", ctx do
      dispatched!(@ticket, "run-0", ctx.full)
      saved!(ctx.saved_work_root, "run-0", "linux")

      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, ctx.roomy, :linux}
    end

    test "goes on another VM after a QA run in that sandbox, which leaves no work of its own to save", ctx do
      dispatched!(@ticket, "run-0", ctx.full)
      dispatched!(@ticket, "qa-1", ctx.full, "qa")
      # The work of the run before QA has no save: it is still in that sandbox alone.
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:last_host_full, "linux-1"}}

      saved!(ctx.saved_work_root, "run-0", "linux")
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, ctx.roomy, :linux}
    end

    test "does not wait for a host where only its QA ran, its work being saved from another", ctx do
      dispatched!(@ticket, "run-0", ctx.roomy)
      saved!(ctx.saved_work_root, "run-0", "linux")
      dispatched!(@ticket, "qa-1", ctx.full, "qa")

      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, ctx.roomy, :linux}
    end

    test "is placed like a ticket with no sandbox once that host no longer lists it, in a report later than its last run's end", ctx do
      dispatched!(@ticket, "run-0", ctx.full)
      going = for other <- ["other-1", "other-2"], do: %{run_id: "#{other}-10-1", starting: false, runner_gone: false}

      # A report from before that run's end may be older than the sandbox: the ticket still waits for the host.
      report_runs!(ctx.full, ["web-other-1", "web-other-2"], going)
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:last_host_full, "linux-1"}}
      {:ok, _event} = TicketEvents.record("web", "issue-1", "run.finished", %{run_id: "run-0", outcome: "passed"}, run_id: "run-0")
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:last_host_full, "linux-1"}}

      # The VM was recreated without a save: its next report lists other tickets' sandboxes only. Nothing is there to
      # wait for.
      report_runs!(ctx.full, ["web-other-1", "web-other-2"], going)
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, ctx.roomy, :linux}

      # With every other host full too, it is held as any ticket is, not for a sandbox that is gone.
      report_runs!(ctx.roomy, ["web-other-3", "web-other-4"], for(other <- ["other-3", "other-4"], do: %{run_id: "#{other}-10-1", starting: false, runner_gone: false}))
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, :no_free_slot}
    end

    test "goes back into the sandbox a host lists when its agent counts each sandbox as a place held, however many it holds", ctx do
      # An agent rolled back to before places were counted by runs, on a host where three open tickets left a folder.
      folders = %{host_kind: "linux", slots_total: 2, slots_used: 3, sandboxes: ["web-issue-1", "web-other-1", "web-other-2"]}
      {:ok, _host} = Infrastructure.report_host(ctx.full, %{status: "live", services: %{}, machine: %{}, capacity: folders})
      dispatched!(@ticket, "run-0", ctx.full)

      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, ctx.full, :linux}

      # A ticket with no folder there is counted against the folders, as that agent counts them.
      newcomer = %{repo_key: "web", issue_id: "issue-9", identifier: "SY-9"}
      dispatched!(newcomer, "run-9", ctx.full)
      assert Placement.pick_in_order(newcomer, ctx.order) == {:error, {:last_host_full, "linux-1"}}
    end

    test "waits for that host when the saved work is older than its sandbox: a later run there never saved", ctx do
      dispatched!(@ticket, "run-0", ctx.full)
      saved!(ctx.saved_work_root, "run-0", "linux")
      # The ticket's next run worked in the same sandbox and was lost before it saved.
      dispatched!(@ticket, "run-1", ctx.full)
      {:ok, _event} = TicketEvents.record("web", "issue-1", "run.finished", %{run_id: "run-1", outcome: "lost", error: "its runner is gone"}, run_id: "run-1")

      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:last_host_full, "linux-1"}}

      # A run sent to save that sandbox's work is the latest in it: its save is the one to go on from.
      {:ok, _event} = TicketEvents.record("web", "issue-1", "work.save_asked", %{run_id: "issue-1-save-1", host_id: ctx.full}, run_id: "issue-1-save-1")
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:last_host_full, "linux-1"}}
      saved!(ctx.saved_work_root, "issue-1-save-1", "linux")
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, ctx.roomy, :linux}

      # A run the full host declined never went into the sandbox: the save is still its latest.
      dispatched!(@ticket, "run-2", ctx.full)
      declined = %{run_id: "run-2", outcome: "lost", error: "no place left", ended_because: "host_full"}
      {:ok, _event} = TicketEvents.record("web", "issue-1", "run.finished", declined, run_id: "run-2")
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, ctx.roomy, :linux}

      # A save made on another system goes back to no VM of this one.
      saved!(ctx.saved_work_root, "issue-1-save-1", "macos")
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:last_host_full, "linux-1"}}
    end
  end

  describe "a host whose agent is behind the build Symphony serves" do
    @old_build String.duplicate("a", 64)
    @moduletag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      previous = Application.get_env(:symphony_elixir, :host_agent)
      on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
      Application.put_env(:symphony_elixir, :host_agent, binary_dir: tmp_dir, url: "http://symphony.test:4100")
      File.write!(Path.join(tmp_dir, "symphony-agent-linux-amd64"), "the served build")
      root = Path.join(tmp_dir, "saved")
      Application.put_env(:symphony_elixir, :saved_work_root, root)
      on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_root) end)
      served = Base.encode16(:crypto.hash(:sha256, "the served build"), case: :lower)
      %{served: served, saved_work_root: root, order: [{:linux, %{}}]}
    end

    test "takes no new run, even with a run going and no update sent yet; another host with room takes it", ctx do
      behind = host!("behind", "linux", 4, 0)
      {:ok, []} = CommandStream.connect(behind, nil)
      # A run going keeps the update from being sent: the host is behind, not updating yet.
      :ok = RunStore.put_run_spec("run-going", %{run_id: "run-going", host_id: behind})
      agent!(behind, @old_build, runs: [%{run_id: "run-going", starting: false, runner_gone: false}])
      refute_received {CommandStream, :command, %{type: "agent.update"}}
      assert host(behind).agent_update == nil
      assert AgentUpdate.behind?(host(behind))
      assert Infrastructure.held_for_agent?(host(behind))

      other = host!("other", "linux", 2, 1)
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, other, :linux}
      assert Placement.pick(@ticket, :linux) == {:ok, other}

      # Alone, it is waited for: never "no host".
      silent!(other)
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:updating, "behind"}}
      assert Placement.pick(@ticket, :linux) == {:error, {:updating, "behind"}}
      assert HostHold.describe({:host_updating, "behind"}) == "host behind is updating its agent to the build Symphony serves"
      # Beside the other holds placement gives, each naming its host.
      assert HostHold.describe({:start_refused, "behind", "no runner cache"}) == "host behind refuses its runs: no runner cache"
      assert HostHold.describe({:mac_place_for_github, "mac"}) == "GitHub jobs before it in the queue take mac's next place"

      # The run going there is left as it is: its spec is kept, and nothing is sent to stop or move it.
      assert %{host_id: ^behind} = RunStore.get_run_spec("run-going")
      refute_received {CommandStream, :command, _any}
    end

    test "a host that would take the run, but is full, does not hide one updating", ctx do
      behind = host!("behind", "linux", 2, 0)
      :ok = RunStore.put_run_spec("run-going", %{run_id: "run-going", host_id: behind})
      agent!(behind, @old_build)
      _full = host!("full", "linux", 2, 2)
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:updating, "behind"}}
    end

    test "on the served build, or reporting no build, it is placed as before", %{served: served} = ctx do
      same = host!("same", "linux", 4, 0)
      agent!(same, served)
      refute AgentUpdate.behind?(host(same))
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, same, :linux}

      # No build reported: as today, whatever Symphony serves.
      silent!(same)
      unknown = host!("unknown", "linux", 4, 0)
      refute AgentUpdate.behind?(host(unknown))
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, unknown, :linux}
    end

    test "after a refused update it takes runs on its old build until the backoff ends, then waits for the retry", ctx do
      behind = host!("behind", "linux", 4, 0)
      {:ok, []} = CommandStream.connect(behind, nil)
      agent!(behind, @old_build)
      assert_receive {CommandStream, :command, %{type: "agent.update", id: id}}
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:updating, "behind"}}

      {:ok, _command} = Control.decline(behind, id, "a runner is running in sandbox sy-1")
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, behind, :linux}
      assert %{error: "a runner is running in sandbox sy-1", retry_at: _at} = AgentUpdate.on_old_build(host(behind))
      assert Infrastructure.host_status(host(behind)) =~ ~r/^Agent update failed: a runner is running in sandbox sy-1\. Takes runs on its old build until the next try at \d\d:\d\d\.$/

      # A run went there in the window; the backoff ends: held again, and the retry goes once that run ended.
      :ok = RunStore.put_run_spec("run-old", %{run_id: "run-old", host_id: behind})
      past = DateTime.utc_now() |> DateTime.add(-1) |> DateTime.to_iso8601()

      {:ok, _host, []} =
        Store.write(fn -> with {:ok, host} <- Store.update(Host, behind, %{agent_update: Map.put(host(behind).agent_update, "retry_at", past)}, DateTime.utc_now()), do: {:ok, host, []} end)

      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:updating, "behind"}}
      assert AgentUpdate.on_old_build(host(behind)) == nil
      assert Infrastructure.host_status(host(behind)) == nil
      :ok = AgentUpdate.after_report(behind)
      refute_received {CommandStream, :command, %{type: "agent.update"}}

      :ok = RunStore.delete_run_spec("run-old")
      :ok = Infrastructure.after_run_finished(behind)
      assert_receive {CommandStream, :command, %{type: "agent.update"}}
    end

    test "a failed update, too, leaves it to runs on its old build for the backoff", ctx do
      behind = host!("behind", "linux", 4, 0)
      agent!(behind, @old_build)
      agent!(behind, @old_build, agent_started_at: DateTime.utc_now() |> DateTime.add(5) |> DateTime.to_iso8601())
      assert %{error: "The agent started again on its old build."} = AgentUpdate.on_old_build(host(behind))
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, behind, :linux}
    end

    test "a ticket whose last host is behind waits for it while its sandbox holds unsaved work", ctx do
      behind = host!("behind", "linux", 4, 0)
      :ok = RunStore.put_run_spec("run-going", %{run_id: "run-going", host_id: behind})
      agent!(behind, @old_build, sandboxes: ["web-issue-1"], places_by_runs: true)
      other = host!("other", "linux", 4, 0)
      dispatched!(@ticket, "run-0", behind)

      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:updating, "behind"}}
      assert Placement.pick(@ticket, :linux) == {:error, {:updating, "behind"}}

      # Its latest work saved, it goes on from the save on the other host.
      saved!(ctx.saved_work_root, "run-0", "linux")
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, other, :linux}
    end

    test "a ticket whose last host is behind and no longer lists its sandbox is placed anew", ctx do
      behind = host!("behind", "linux", 4, 0)
      :ok = RunStore.put_run_spec("run-going", %{run_id: "run-going", host_id: behind})
      dispatched!(@ticket, "run-0", behind)
      {:ok, _event} = TicketEvents.record("web", "issue-1", "run.finished", %{run_id: "run-0", outcome: "passed"}, run_id: "run-0")
      agent!(behind, @old_build, sandboxes: [], places_by_runs: true)
      other = host!("other", "linux", 4, 0)

      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, other, :linux}
    end

    test "a Linux VM that takes GitHub jobs takes none while behind", %{served: served} do
      behind = host!("behind", "linux", 3, 0)
      limits = %{"places" => 3, "tickets" => 2, "github_jobs" => 2, "kept_for_github" => 0, "heavy_steps" => 1, "place_reserve_mb" => 0, "place_max_mb" => 4096, "free_memory_floor_mb" => 0}
      {:ok, _host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, behind, %{vm_limits: limits}, DateTime.utc_now()), do: {:ok, host, []}) end)
      agent!(behind, @old_build, github_runner: %{"ready" => true}, memory_available_mb: 16_000)

      assert Placement.place_github_job(:linux) == {:no_room, "behind is updating its agent.", ["behind is updating its agent."]}

      agent!(behind, served, github_runner: %{"ready" => true}, memory_available_mb: 16_000)
      assert Placement.place_github_job(:linux) == {:ok, behind}
    end
  end

  describe "a host VM that takes a new size" do
    @moduletag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "saved")
      Application.put_env(:symphony_elixir, :saved_work_root, root)
      on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_root) end)
      %{saved_work_root: root, order: [{:linux, %{}}]}
    end

    test "is waited for, by its name, when no other host has room; one whose change failed takes runs again", ctx do
      resizing = host!("resizing", "linux", 4, 0)
      resize!(resizing, %{"wanted" => %{"memory_gb" => 13}})
      other = host!("other", "linux", 2, 1)
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, other, :linux}

      silent!(other)
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:resizing, "resizing"}}
      assert Placement.pick(@ticket, :linux) == {:error, {:resizing, "resizing"}}
      assert HostHold.describe({:host_resizing, "resizing"}) == "host resizing takes no new run until it has its new size, once the runs on it end"

      # A person stopped it meanwhile: only their start brings it back.
      stop!(resizing, %{"by" => "mac_app"})
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:stopped, "resizing", "mac_app"}}
      stop!(resizing, nil)

      resize!(resizing, %{"wanted" => %{"memory_gb" => 13}, "failed" => "no memory left"})
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, resizing, :linux}
    end

    test "keeps the ticket whose unsaved work its sandbox holds: it goes elsewhere only from a save", ctx do
      resizing = host!("resizing", "linux", 4, 0)
      other = host!("other", "linux", 4, 0)
      dispatched!(@ticket, "run-0", resizing)
      resize!(resizing, %{"wanted" => %{"memory_gb" => 13}})
      assert Placement.pick_in_order(@ticket, ctx.order) == {:error, {:resizing, "resizing"}}

      saved!(ctx.saved_work_root, "run-0", "linux")
      assert Placement.pick_in_order(@ticket, ctx.order) == {:ok, other, :linux}
    end

    test "keeps a GitHub job waiting for it, by its name" do
      resizing = host!("resizing", "linux", 3, 0)
      limits = %{"places" => 3, "tickets" => 2, "github_jobs" => 2, "kept_for_github" => 0, "heavy_steps" => 1, "place_reserve_mb" => 0, "place_max_mb" => 4096, "free_memory_floor_mb" => 0}
      put_fields!(resizing, %{vm_limits: limits, vm_size_change: %{"wanted" => %{"memory_gb" => 13}}})

      assert Placement.place_github_job(:linux) == {:no_room, "resizing is taking a new size.", ["resizing is taking a new size."]}
    end
  end

  describe "the report a host's agent sends (the contract fixture)" do
    @contract "../../support/fixtures/host_agent/report.json" |> Path.expand(__DIR__) |> File.read!() |> Jason.decode!() |> Map.delete("host_manifest_id")

    defp contract_host!(change) do
      {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
      {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "contract-#{System.unique_integer([:positive])}", agent_version: "0.1.4"})
      capture_log(fn -> {:ok, _host} = Infrastructure.report_host(host.id, change.(@contract)) end)
      Enum.find(Infrastructure.list_hosts(), &(&1.id == host.id))
    end

    defp runners_gone(report, run_ids), do: update_in(report, ["runs"], &Enum.map(&1, fn run -> if run["run_id"] in run_ids, do: %{run | "runner_gone" => true}, else: run end))

    test "says its agent counts places by the runs that are going, and those runs are what holds the host's places" do
      # It takes two at once. The run it is starting and the one whose runner is up hold both; the sandbox folder it
      # lists and the run whose runner is gone hold none.
      host = contract_host!(& &1)
      assert host.last_report["capacity"]["places_by_runs"] == true
      assert Places.free(host, :ticket) == {0, :no_free_slot}
      assert Placement.pick(%{repo_key: "mayor-profile", issue_id: "SY-9"}, :linux) == {:error, :no_free_slot}
    end

    test "with a runner gone has that run's place free, though its sandbox folder is still listed" do
      host = contract_host!(&runners_gone(&1, ["run-contract"]))
      assert Places.free(host, :ticket) == {1, nil}
      assert Placement.pick(%{repo_key: "mayor-profile", issue_id: "SY-9"}, :linux) == {:ok, host.id}

      # No run going: both places are free beside the folder. An agent that does not say it counts by runs counts
      # the folder, and so does Symphony.
      idle = &(&1 |> runners_gone(["run-contract"]) |> update_in(["runs"], fn runs -> Enum.reject(runs, fn run -> run["starting"] end) end))
      assert Places.free(contract_host!(idle), :ticket) == {2, nil}
      assert Places.free(contract_host!(&(&1 |> idle.() |> update_in(["capacity"], fn capacity -> Map.delete(capacity, "places_by_runs") end))), :ticket) == {1, nil}
    end
  end

  test "the runs that went into a ticket's sandbox on a host are the ones sent there, newest first, but one a full host declined" do
    events = [
      %{type: "run.dispatched", payload: %{run_id: "r1", host_id: "A"}},
      %{type: "run.dispatched", payload: %{run_id: "r2", host_id: "B"}},
      %{type: "work.save_asked", payload: %{"run_id" => "s1", "host_id" => "A"}},
      %{type: "run.dispatched", payload: %{run_id: "r3", host_id: "A"}},
      %{type: "run.finished", payload: %{run_id: "r3", ended_because: "host_full"}},
      %{type: "run.finished", payload: %{run_id: "r1", outcome: "passed"}}
    ]

    assert Placement.runs_on(events, "A") == ["s1", "r1"]
    assert Placement.runs_on(events, "B") == ["r2"]
    assert Placement.runs_on(events, "C") == []
  end

  test "an agent that only says how many sandboxes it holds counts the asking ticket's among them" do
    full = host!("linux-1", "linux", 2, 2)
    dispatched!(@ticket, "run-0", full)

    # One of the two it holds is the ticket's own: its run goes back. Another ticket finds no place.
    assert Placement.pick(@ticket, :linux) == {:ok, full}
    assert Placement.pick(%{@ticket | issue_id: "issue-2"}, :linux) == {:error, :no_free_slot}
  end

  test "a ticket does not go back to its last host while the GitHub runners, which hold places, can't be read" do
    host = host!("linux-1", "linux", 2, 0)
    dispatched!(@ticket, "run-0", host)

    log = capture_log(fn -> assert run_store_table_unreadable(:symphony_infrastructure_runners, fn -> Placement.pick(@ticket, :linux) end) == {:error, :no_free_slot} end)

    assert log =~ "The GitHub runners could not be read"
    assert Placement.pick(@ticket, :linux) == {:ok, host}
  end

  test "a sandbox removed from a host the ticket left keeps the ticket on the host of its last run" do
    old = host!("linux-1", "linux", 2, 0)
    new = host!("linux-2", "linux", 2, 0)
    dispatched!(@ticket, "run-0", old)
    dispatched!(@ticket, "run-1", new)
    {:ok, _event} = TicketEvents.record("web", "issue-1", "run.removed", %{run_id: "run-0", host_id: old}, run_id: "run-0")

    assert Placement.sandbox("issue-1") == %{run_id: "run-1", host_id: new}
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

  test "a second ticket at once goes to the Linux VM where it gets the most memory, though each has one more place for it" do
    # Linux VM #1, and Linux VM #2 with what its site leaves of it (11,980 MB less 2,560).
    first = shared_host!("Linux VM #1", 9.7, %{"places" => 3, "tickets" => 2, "github_jobs" => 2, "kept_for_github" => 0})
    second = shared_host!("Linux VM #2", 9.2, %{"places" => 2, "tickets" => 2, "github_jobs" => 2, "kept_for_github" => 1})
    order = [{:linux, %{}}]
    other_ticket = %{@ticket | issue_id: "issue-2"}
    third_ticket = %{@ticket | issue_id: "issue-3"}

    # Alone it has 7,884 MB on the first and 4,300 on the second; beside the first ticket, 3,942 and 4,300.
    assert Placement.pick_in_order(@ticket, order, reserve_for: "run-a") == {:ok, first, :linux}
    assert Placement.pick(other_ticket, :linux) == {:ok, second}
    assert Placement.pick_in_order(other_ticket, order, reserve_for: "run-b") == {:ok, second, :linux}

    # With the second full, the first is the one that can take it.
    assert Placement.pick(third_ticket, :linux) == {:ok, first}
  end

  test "a ticket goes back to its sandbox's host even when it would get more memory on another" do
    first = shared_host!("Linux VM #1", 9.7, %{"places" => 3, "tickets" => 2, "github_jobs" => 2, "kept_for_github" => 0})
    _second = shared_host!("Linux VM #2", 9.2, %{"places" => 2, "tickets" => 2, "github_jobs" => 2, "kept_for_github" => 1})
    assert Placement.pick_in_order(%{@ticket | issue_id: "issue-2"}, [{:linux, %{}}], reserve_for: "run-a") == {:ok, first, :linux}
    dispatched!(@ticket, "run-0", first)

    assert Placement.pick(@ticket, :linux) == {:ok, first}
  end

  test "a host still to fetch the pinned Claude Code comes after every ready one with room, a later place's too" do
    _fetching_mac = host!("fetching mac", "macos", 8, 0)
    ready = host!("ready", "linux", 1, 0)
    report_claude_code!(ready, 1, 0)
    _fetching = host!("fetching", "linux", 4, 0)

    assert Placement.pick(@ticket, :linux) == {:ok, ready}
    assert Placement.pick_in_order(@ticket, [{:macos, %{}}, {:linux, %{}}]) == {:ok, ready, :linux}
  end

  test "with no room on a ready host, one still to fetch the pinned Claude Code is picked, which its run waits for" do
    full = host!("full", "linux", 1, 1)
    report_claude_code!(full, 1, 1)
    fetching = host!("fetching", "linux", 4, 0)

    assert Placement.pick(@ticket, :linux) == {:ok, fetching}
    assert Placement.pick_in_order(@ticket, [{:linux, %{}}]) == {:ok, fetching, :linux}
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

  test "a host VM draining for its machine's new settings takes no new run, and its own ticket waits for it" do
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
    newcomer = %{repo_key: "web", issue_id: "issue-9", identifier: "SY-9"}
    assert Placement.pick(newcomer, :linux) == {:ok, other}
    assert Placement.pick(@ticket, :linux) == {:error, {:resizing, "symphony-host"}}

    # Its last run ended: vm.reconfigure is sent and stops the VM, so no run is placed on it until the
    # machine says how it went.
    :ok = RunStore.delete_run_spec("run-0")
    :ok = Infrastructure.after_run_finished(host_vm.id)
    assert %{vm_settings_change: %{"sent_at" => _sent}} = Enum.find(Infrastructure.list_hosts(), &(&1.id == machine.id))
    assert Placement.pick(newcomer, :linux) == {:ok, other}
    assert Placement.pick(@ticket, :linux) == {:error, {:resizing, "symphony-host"}}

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

  test "a run that picks again keeps one place: its own last one, or the one it picks now" do
    host = host!("one", "linux", 1, 0)
    order = [{:linux, %{}}]
    assert Placement.pick_in_order(@ticket, order, reserve_for: "run-a") == {:ok, host, :linux}
    assert Placement.pick_in_order(@ticket, order, reserve_for: "run-a") == {:ok, host, :linux}
    assert Places.reserved_on(host) == ["run-a"]
    assert Placement.pick_in_order(%{@ticket | issue_id: "issue-2"}, order, reserve_for: "run-b") == {:error, :no_free_slot}

    # The capability it turned out to need is on another host.
    other = host!("emulator", "linux", 1, 0, %{"android-emulator" => "kvm"})
    assert Placement.pick_in_order(@ticket, [{:linux, %{"android-emulator" => "kvm"}}], reserve_for: "run-a") == {:ok, other, :linux}
    assert Places.reserved_on(host) == []
    assert Places.reserved_on(other) == ["run-a"]
    :ok = Places.release("run-a")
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

    # Its own sandbox is not counted against it; another ticket finds the free place kept for GitHub.
    report_places!(low, ["web-issue-1"], 9000)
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
      orbstack = android_host!("orbstack", "linux", "kvm", "orbstack", 2, 1)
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

  defp report_claude_code!(host_id, slots_total, slots_used) do
    claude_code = %{"version" => Release.version(), "state" => "ready"}
    capacity = %{host_kind: "linux", slots_total: slots_total, slots_used: slots_used, claude_code: claude_code}
    {:ok, _host} = Infrastructure.report_host(host_id, %{status: "live", services: %{}, machine: %{}, capacity: capacity})
  end

  # A Linux VM whose limits a person set while it had 12 GB (3 GB guaranteed to each place, 1 GB kept free) and that has
  # `ram_gb` now.
  defp shared_host!(name, ram_gb, limits) do
    host_id = host!(name, "linux", 2, 0)
    capacity = %{host_kind: "linux", slots_total: 2, slots_used: 0, sandboxes: [], places_by_runs: true}
    report = %{status: "live", services: %{}, machine: %{ram_gb: 12}, capacity: capacity}
    {:ok, _host} = Infrastructure.report_host(host_id, report)
    limits!(host_id, Map.merge(%{"heavy_steps" => 2, "place_reserve_mb" => 3072, "place_max_mb" => 4096, "free_memory_floor_mb" => 1024}, limits))
    {:ok, _host} = Infrastructure.report_host(host_id, %{report | machine: %{ram_gb: ram_gb}})
    host_id
  end

  # A report of an agent that counts its places by the runs that are going.
  defp report_runs!(host_id, sandboxes, runs) do
    capacity = %{host_kind: "linux", slots_total: 2, slots_used: length(runs), sandboxes: sandboxes, places_by_runs: true}
    report = %{status: "live", services: %{}, machine: %{}, capacity: capacity, runs: runs}
    {:ok, _host} = Infrastructure.report_host(host_id, report)
  end

  defp saved!(root, run_id, host_kind) do
    ticket_folder = Path.join([root, "web", "issue-1"])
    File.rm_rf!(ticket_folder)
    File.mkdir_p!(Path.join(ticket_folder, run_id))
    File.write!(Path.join([ticket_folder, run_id, "saved.json"]), Jason.encode!(%{run_id: run_id, host_kind: host_kind, pieces: []}))
  end

  # A report of a Linux agent that names its build, with the host's current capacity; `opts` add to the capacity
  # (`sandboxes`, `places_by_runs`, `memory_available_mb`) or to the report (`runs`, `github_runner`,
  # `agent_started_at`).
  defp agent!(host_id, digest, opts \\ []) do
    capacity_keys = [:sandboxes, :places_by_runs, :memory_available_mb]
    {capacity_opts, report_opts} = Keyword.split(opts, capacity_keys)
    capacity = host(host_id).last_report["capacity"] |> Map.merge(Map.new(capacity_opts, fn {key, value} -> {Atom.to_string(key), value} end))
    report = Map.merge(%{status: "live", services: %{}, machine: %{}, capacity: capacity, agent_digest: digest, agent_arch: "amd64"}, Map.new(report_opts))
    {:ok, _host} = Infrastructure.report_host(host_id, report)
  end

  defp host(host_id), do: Store.read(fn -> Store.get(Host, host_id) end)

  defp resize!(host_id, change), do: put_fields!(host_id, %{vm_size_change: change})
  defp stop!(host_id, stopped_by), do: put_fields!(host_id, %{stopped_by: stopped_by})

  defp put_fields!(host_id, fields) do
    {:ok, _host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host_id, fields, DateTime.utc_now()), do: {:ok, host, []} end)
  end

  defp dispatched!(ticket, run_id, host_id, kind \\ "implementation") do
    {:ok, _event} = TicketEvents.record(ticket.repo_key, ticket.issue_id, "run.dispatched", %{run_id: run_id, host_id: host_id, kind: kind}, run_id: run_id)
  end
end
