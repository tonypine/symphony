defmodule SymphonyElixir.Infrastructure.RunRecordsTest do
  # The Runs tab's records (SymphonyElixir.Infrastructure.RunRecords): what runs on each VM, each step's time beside its
  # usual time, and what waits for a VM and why.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Infrastructure, TicketEvents}
  alias SymphonyElixir.Infrastructure.{Entity, GitHubJob, Host, Runner, RunRecords, Store}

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
    assert %{vm: "vm-linux", system: "linux", step: "Code", step_seconds: 400, usual_seconds: 200, slow: true, total_seconds: 460} = run

    assert [
             %{title: "Set up", seconds: 60, usual_seconds: 30, state: "done", slow: true},
             %{title: "Code", seconds: 400, usual_seconds: 200, state: "now"},
             %{title: "Hand off", seconds: nil, state: "next", slow: false}
           ] = run.steps
  end

  test "a run sent back by a check is on the step it went back to; what came after is to come again, and each pass has its own time" do
    host = host!("linux")
    :ok = RunStore.put_ticket_state(SymphonyElixir.TicketState.new("web", "issue-1"))
    steps = for id <- ~w(prepare code lint build checks handoff), do: %{id: id, title: id}
    ticket = %{repo_key: "web", issue_id: "issue-1", identifier: "SY-1"}
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host, kind: "implementation", ticket: ticket, steps: steps})
    at = &DateTime.add(@now, &1)
    started = &record!("issue-1", "step.started", step(&1), "run-1", at.(&2))
    completed = &record!("issue-1", "step.completed", Map.put(step(&1), :outcome, &2), "run-1", at.(&3))
    read = fn -> hd(RunRecords.read(@now, snapshot: %{}, job_waits: %{}).running) end
    states = fn run -> Enum.map(run.steps, &{&1.title, &1.state, &1.seconds}) end

    record!("issue-1", "run.dispatched", %{run_id: "run-1", host_id: host, kind: "implementation"}, "run-1", at.(-1000))
    started.("code", -940)
    completed.("code", "passed", -640)
    started.("lint", -630)
    completed.("lint", "passed", -610)
    # Nothing to run: it ends without a start.
    completed.("build", "empty", -610)
    started.("checks", -600)
    record!("issue-1", "step.completed", Map.merge(step("checks"), %{outcome: "failed", returns_to: "code"}), "run-1", at.(-590))
    started.("code", -580)

    back = read.()
    assert %{step: "code", step_seconds: 580} = back
    to_come = for title <- ~w(lint build checks handoff), do: {title, "next", nil}
    assert states.(back) == [{"Set up", "done", 60}, {"prepare", "done", nil}, {"code", "now", 580} | to_come]

    completed.("code", "passed", -100)
    # Passed before and nothing changed since: skipped, with the time it took when it ran.
    skipped = Map.merge(step("lint"), %{outcome: "skipped", reason: "It passed before"})
    record!("issue-1", "step.completed", skipped, "run-1", at.(-90))
    completed.("build", "empty", -90)

    between = read.()
    assert %{step: "checks", step_seconds: 0} = between

    assert [{"code", "done", 480}, {"lint", "done", 20}, {"build", "done", nil}, {"checks", "next", nil} | _handoff] =
             Enum.drop(states.(between), 2)

    # The passes of the code step took 300 and 480 seconds.
    assert Enum.find(between.steps, &(&1.title == "code")).usual_seconds == 390
  end

  test "the usual time is read from the repository's most recently updated tickets only, never all of its past" do
    host = host!("linux")
    dispatched = DateTime.add(@now, -10_000)
    record!("issue-old", "run.dispatched", %{run_id: "run-old", host_id: host, kind: "implementation"}, "run-old", dispatched)
    record!("issue-old", "step.started", step("code"), "run-old", DateTime.add(dispatched, 30))
    record!("issue-old", "step.completed", Map.put(step("code"), :outcome, "passed"), "run-old", DateTime.add(dispatched, 1030))
    :ok = RunStore.put_ticket_state(%{SymphonyElixir.TicketState.new("web", "issue-old") | updated_at: DateTime.add(@now, -365, :day)})

    for n <- 1..50 do
      :ok = RunStore.put_ticket_state(%{SymphonyElixir.TicketState.new("web", "issue-#{n}") | updated_at: @now})
    end

    spec = %{run_id: "run-1", host_id: host, kind: "implementation", ticket: %{repo_key: "web", issue_id: "issue-1"}, steps: [%{id: "code"}]}
    :ok = RunStore.put_run_spec("run-1", spec)
    record!("issue-1", "run.dispatched", %{run_id: "run-1", host_id: host, kind: "implementation"}, "run-1", DateTime.add(@now, -60))
    record!("issue-1", "step.started", step("code"), "run-1", DateTime.add(@now, -30))

    {read, ticket_reads} = ticket_index_reads(fn -> RunRecords.read(@now, snapshot: %{}, job_waits: %{}) end)
    assert %{running: [%{step: "code", usual_seconds: nil}]} = read
    # Only the 50 newest ticket records are read out of the store (and the run's own, for its title): never all of them.
    refute :all in ticket_reads
    assert length(ticket_reads) <= 51
  end

  @ticket_index :symphony_run_store_ticket_index

  # The ticket records `fun` reads out of the run store's ticket index, one entry per key read, `:all` for a read of
  # every record (a match on the whole table).
  defp ticket_index_reads(fun) do
    test = self()
    tracer = spawn_link(fn -> collect_ticket_index_reads(test, []) end)
    :erlang.trace_pattern({:mnesia, :read, :_}, true, [:global])
    :erlang.trace_pattern({:mnesia, :match_object, :_}, true, [:global])
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      result = fun.()
      :erlang.trace(self(), false, [:call])
      send(tracer, :done)
      assert_receive {:ticket_index_reads, reads}
      {result, reads}
    after
      :erlang.trace_pattern({:mnesia, :_, :_}, false, [:global])
    end
  end

  defp collect_ticket_index_reads(test, reads) do
    receive do
      {:trace, _pid, :call, {:mnesia, function, args}} ->
        collect_ticket_index_reads(test, ticket_index_read(function, args) ++ reads)

      :done ->
        send(test, {:ticket_index_reads, reads})
    end
  end

  defp ticket_index_read(:read, [@ticket_index, key | _lock]), do: [key]
  defp ticket_index_read(:read, [{@ticket_index, key} | _lock]), do: [key]
  defp ticket_index_read(:match_object, [@ticket_index | _rest]), do: [:all]
  defp ticket_index_read(:match_object, [pattern | _rest]) when elem(pattern, 0) == @ticket_index, do: [:all]
  defp ticket_index_read(_function, _args), do: []

  test "a GitHub job on a VM is one step, beside the median of the same job's last runs; a queued one waits with why" do
    host = host!("linux")
    job!("ghj-1", "in_progress", started: -120)
    runner!(host, 1)
    for {id, seconds} <- [{"ghj-0", 100}, {"ghj-00", 300}], do: job!(id, "completed", started: -10_000, completed: -10_000 + seconds)
    job!("ghj-2", "queued", queued: -30)
    job!("ghj-3", "queued", queued: -10)
    # A fork's job that asks only for `self-hosted` is kept for the runners it fits, and waits for none of Symphony's.
    job!("ghj-4", "queued", queued: -5, labels: ["self-hosted"])

    assert %{running: [job], waiting: [first, second]} = RunRecords.read(@now, snapshot: %{}, job_waits: %{"ghj-2" => "Waits for a place on a Linux VM"})
    assert %{id: "ghj-1", by: "github", name: "CI", what: "Job", title: "main", step: "tests", vm: "vm-linux", job_vm: false} = job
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

  test "a run with less to tell: no title, no usual time, a VM that never said its kind, a past with no dispatch" do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: %{id: host}}} = Infrastructure.enrol_host(token, %{name: "vm-quiet", agent_version: "0.3.0"})
    :ok = RunStore.put_ticket_state(SymphonyElixir.TicketState.new("web", "issue-8"))
    # A past run of the repository whose dispatch was never recorded.
    record!("issue-8", "step.started", step("code"), "run-old", DateTime.add(@now, -9_000))
    record!("issue-8", "step.completed", Map.put(step("code"), :outcome, "passed"), "run-old", DateTime.add(@now, -8_900))

    ticket = %{repo_key: "web", issue_id: "issue-9", identifier: "SY-9"}
    spec = %{run_id: "run-2", host_id: host, kind: "implementation", ticket: ticket, steps: [%{"id" => "look"}, %{"id" => "code"}]}
    :ok = RunStore.put_run_spec("run-2", spec)
    record!("issue-9", "step.started", step("look"), "run-2", DateTime.add(@now, -50))
    # A run that has told nothing yet, of a ticket Symphony keeps no record of.
    :ok = RunStore.put_run_spec("run-3", %{spec | run_id: "run-3", ticket: %{repo_key: "web", issue_id: "issue-7", identifier: "SY-7"}})

    assert %{running: running} = RunRecords.read(@now, snapshot: :unavailable, job_waits: %{})
    assert %{"run-2" => run, "run-3" => quiet} = Map.new(running, &{&1.id, &1})
    assert %{title: nil, system: nil, step: "look", step_seconds: 50} = run
    assert %{usual_seconds: nil, slow: false, total_seconds: 0} = run
    assert [%{title: "Set up", seconds: nil}, %{title: "look", state: "now"}, %{title: "code", state: "next", usual_seconds: 100}] = run.steps
    assert %{title: nil, total_seconds: 0} = quiet
  end

  test "a GitHub job on a Mac runs in the job VM of its repository, which its record names; it and a ticket's own VM are macOS" do
    now = DateTime.utc_now()
    mac = Entity.new(Host, %{name: "tony-mac", kind: "machine", agent_arch: "darwin-arm64", provider_account_id: "pac_owned", created_by: "symphony"}, now)
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Host, mac), []} end)
    job!("ghj-1", "in_progress", started: -60, labels: ["self-hosted", "symphony-macos"])
    runner!(mac.id, 1)

    assert %{running: [job]} = RunRecords.read(@now, snapshot: %{}, job_waits: %{})
    assert %{host_id: host_id, vm: "symphony-job-web", system: "macos", job_vm: true} = job
    assert host_id == mac.id

    # A ticket's run placed on the Mac itself, which makes the VM it is in.
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: mac.id, kind: "implementation", ticket: %{repo_key: "web", issue_id: "issue-1"}, steps: [%{id: "code"}]})
    %{running: running} = RunRecords.read(@now, snapshot: %{}, job_waits: %{})
    assert %{vm: "tony-mac", system: "macos", job_vm: false} = Enum.find(running, &(&1.id == "run-1"))
    :ok = RunStore.delete_run_spec("run-1")

    # A job on a VM runs on the VM itself.
    linux = host!("linux")
    {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(Runner, "rnr-1", %{host_id: linux}, now), do: {:ok, row, []}) end)
    assert %{running: [%{vm: "vm-linux", system: "linux", job_vm: false}]} = RunRecords.read(@now, snapshot: %{}, job_waits: %{})
  end

  test "a job GitHub has not said started yet has been on it no time" do
    host = host!("linux")
    job!("ghj-1", "in_progress", [])
    runner!(host, 1)
    assert %{running: [%{id: "ghj-1", step_seconds: 0, total_seconds: 0}]} = RunRecords.read(@now, snapshot: %{}, job_waits: %{})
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
      labels: times[:labels] || ["self-hosted", "symphony-linux"],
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

  test "a run's latest picture is the newest screenshot its QA pass kept; another run's, another kind's or none is nil" do
    folder = Path.join(System.tmp_dir!(), "run-pictures-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf(folder) end)
    :ok = RunStore.put_run_spec("run-qa", %{run_id: "run-qa", host_id: "hst_1", ticket: %{repo_key: "web", issue_id: "issue-qa"}})
    assert RunRecords.latest_picture("run-qa") == nil
    assert RunRecords.latest_picture("run-none") == nil

    ingest = fn name, bytes, meta ->
      path = Path.join(folder, name)
      File.write!(path, bytes)
      {:ok, artifact} = SymphonyElixir.Artifacts.ingest(path, Map.merge(%{repo_key: "web", issue_id: "issue-qa"}, meta), roots: [folder])
      artifact
    end

    jpeg = fn n -> <<0xFF, 0xD8, 0xFF, 0xE0, 0, 16, "JFIF", 0, n>> end
    _first = ingest.("a.jpg", jpeg.(1), %{run_id: "run-qa", kind: "screenshot"})
    newest = ingest.("b.jpg", jpeg.(2), %{run_id: "run-qa", kind: "screenshot"})
    _other_run = ingest.("c.jpg", jpeg.(3), %{run_id: "run-other", kind: "screenshot"})

    assert %{artifact_id: id, captured_at: %DateTime{}} = RunRecords.latest_picture("run-qa")
    assert id == newest.id
  end
end
