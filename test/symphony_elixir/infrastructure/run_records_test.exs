defmodule SymphonyElixir.Infrastructure.RunRecordsTest do
  # The Runs tab's records (SymphonyElixir.Infrastructure.RunRecords): what runs on each VM, each step's time beside its
  # usual time, and what waits for a VM and why.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Infrastructure, TicketEvents}
  alias SymphonyElixir.Infrastructure.{GitHubJob, Runner, RunRecords, Store}

  @now ~U[2026-12-17 12:00:00Z]

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  test "a ticket's run names its step, its time beside the median of the last runs of that step, and is slow at 1.5 times" do
    host = host!("linux")
    other = host!("macos")
    :ok = RunStore.put_ticket_state(%{SymphonyElixir.TicketState.new("web", "issue-1") | title: "Export a trip"})

    # Past runs of the repository: the code step took 100, 200 and 300 seconds on Linux, and an hour on the Mac.
    for {run_id, seconds, host_id} <- [{"run-a", 100, host}, {"run-b", 200, host}, {"run-c", 300, host}, {"run-m", 3600, other}] do
      dispatched = DateTime.add(@now, -10_000)
      record!("issue-0", "run.dispatched", %{run_id: run_id, host_id: host_id, kind: "implementation"}, run_id, dispatched)
      record!("issue-0", "step.started", step("code"), run_id, DateTime.add(dispatched, 30))
      record!("issue-0", "step.completed", Map.put(step("code"), :outcome, "passed"), run_id, DateTime.add(dispatched, 30 + seconds))
    end

    # The run now: set up in 60 seconds, on its code step for 400.
    spec = %{
      run_id: "run-1",
      host_id: host,
      kind: "implementation",
      ticket: %{repo_key: "web", issue_id: "issue-1", identifier: "SY-1"},
      steps: [%{id: "code", title: "Code"}, %{id: "handoff", title: "Hand off"}]
    }

    :ok = RunStore.put_run_spec("run-1", spec)
    record!("issue-1", "run.dispatched", %{run_id: "run-1", host_id: host, kind: "implementation"}, "run-1", DateTime.add(@now, -460))
    record!("issue-1", "step.started", step("code"), "run-1", DateTime.add(@now, -400))

    assert %{running: [run], waiting: []} = RunRecords.read(@now, snapshot: %{}, job_waits: %{})

    assert %{id: "run-1", by: "symphony", name: "SY-1", what: "Coding", title: "Export a trip", repository: "web", host_id: ^host} = run
    assert %{vm: "vm-linux", step: "Code", step_seconds: 400, usual_seconds: 200, slow: true, total_seconds: 460} = run

    assert [
             %{title: "Set up", seconds: 60, usual_seconds: 30, state: "done", slow: true},
             %{title: "Code", seconds: 400, usual_seconds: 200, state: "now"},
             %{title: "Hand off", seconds: nil, state: "next", slow: false}
           ] = run.steps
  end

  test "a GitHub job on a VM is one step, beside the median of the same job's last runs; a queued one waits with why" do
    host = host!("linux")
    job!("ghj-1", "in_progress", started: -120)
    runner!(host, 1)
    for {id, seconds} <- [{"ghj-0", 100}, {"ghj-00", 300}], do: job!(id, "completed", started: -10_000, completed: -10_000 + seconds)
    job!("ghj-2", "queued", queued: -30)
    job!("ghj-3", "queued", queued: -10)

    assert %{running: [job], waiting: [first, second]} = RunRecords.read(@now, snapshot: %{}, job_waits: %{"ghj-2" => "Waits for a place on a Linux VM"})
    assert %{id: "ghj-1", by: "github", name: "CI", what: "Job", title: "main", step: "tests", vm: "vm-linux"} = job
    assert %{step_seconds: 120, usual_seconds: 200, total_seconds: 120} = job
    assert job.url == "https://github.com/acme/web/actions/runs/1/job/1"
    assert %{id: "ghj-2", why: "Waits for a place on a Linux VM", waiting_seconds: 30} = first
    assert %{id: "ghj-3", why: "A runner is on its way", waiting_seconds: 10} = second
  end

  test "tickets wait for a place or on a host's gate, behind the ticket ahead of them; other holds are not the Runs tab's" do
    since = DateTime.add(@now, -90)

    snapshot = %{
      slot_waiting: [%{issue_id: "issue-2", identifier: "SY-2", title: "Search", reason: "Host full", since: since}],
      dispatch_skipped: [
        %{issue_id: "issue-3", identifier: "SY-3", title: "Map", reason: "Low memory on vm-linux", gate: :low_memory, since: since},
        %{issue_id: "issue-4", identifier: "SY-4", title: "Paused", reason: "Paused by a rule", gate: nil, since: since}
      ],
      dispatch_order: %{entries: [%{issue_id: "issue-3", behind: "SY-2"}, %{issue_id: "issue-2", behind: nil}]}
    }

    assert %{waiting: [two, three]} = RunRecords.read(@now, snapshot: snapshot, job_waits: %{})
    assert %{id: "issue-2", name: "SY-2", what: "Ticket", why: "Host full", behind: nil, waiting_seconds: 90} = two
    assert %{id: "issue-3", why: "Low memory on vm-linux", behind: "SY-2"} = three

    # Kept by issue, as the orchestrator holds them; none when it does not answer.
    assert %{waiting: [_one]} = RunRecords.read(@now, snapshot: %{slot_waiting: %{"issue-2" => Map.delete(hd(snapshot.slot_waiting), :issue_id)}}, job_waits: %{})
    assert %{running: [], waiting: []} = RunRecords.read(@now, job_waits: %{})
  end

  test "the median of an even count is between its two middles, and of none is nil" do
    assert RunRecords.median([]) == nil
    assert RunRecords.median([4, 1, 3]) == 3
    assert RunRecords.median([10, 20, 40, 30]) == 25
  end

  defp step(id), do: %{step_id: id, title: id, mode: "delegated"}

  defp record!(issue_id, type, payload, run_id, at) do
    {:ok, _event} = TicketEvents.record("web", issue_id, type, payload, run_id: run_id, at: at)
  end

  defp host!(kind) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "vm-#{kind}", agent_version: "0.3.0"})
    {:ok, _host} = Infrastructure.report_host(host.id, %{"status" => "live", "services" => %{}, "capacity" => %{"host_kind" => kind, "slots_total" => 2, "slots_used" => 0}})
    host.id
  end

  defp job!(id, state, times) do
    at = fn seconds -> seconds && @now |> DateTime.add(seconds) |> DateTime.to_iso8601() end
    stamp = DateTime.to_iso8601(@now)

    job = %{
      id: id,
      github_job_id: if(id == "ghj-1", do: 1, else: System.unique_integer([:positive])),
      repository_id: "web",
      run_id: 1,
      workflow: "CI",
      name: "tests",
      url: "https://github.com/acme/web/actions/runs/1/job/1",
      labels: ["self-hosted", "symphony-linux"],
      head_branch: "main",
      state: state,
      queued_at: at.(times[:queued] || -20_000),
      started_at: at.(times[:started]),
      completed_at: at.(times[:completed]),
      created_at: stamp,
      updated_at: stamp
    }

    {:ok, _row, []} = Store.write(fn -> with :ok <- Store.insert(GitHubJob, job), do: {:ok, job, []} end)
  end

  defp runner!(host_id, github_job_id) do
    stamp = DateTime.to_iso8601(@now)
    runner = %{id: "rnr-1", host_id: host_id, repository_id: "web", labels: [], state: "busy", github_job_id: github_job_id}
    runner = Map.merge(runner, %{created_at: stamp, updated_at: stamp})
    {:ok, _row, []} = Store.write(fn -> with :ok <- Store.insert(Runner, runner), do: {:ok, runner, []} end)
  end
end
