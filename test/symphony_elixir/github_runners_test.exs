defmodule SymphonyElixir.GitHubRunnersTest do
  # The GitHub jobs that ask for one of Symphony's runners, and the runners started for them, against a stand-in for
  # GitHub's API that keeps jobs and registrations. The hosts are rows whose reports the tests send, as
  # their agents would.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{BuildInfo, DirectorMoves, GitHubRunners, Infrastructure, Pauses, Questions, SavedEnvironments}
  alias SymphonyElixir.GitHub.Webhook
  alias SymphonyElixir.GitHubRunners.{Api, Demand, JobFailures, Jobs, Registration, Reruns, Runners}
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, GitHubJob, Host, Runner, Store}
  alias SymphonyElixir.PrWatch.Ingest
  alias SymphonyElixir.RemoteRuns.{Control, Placement, Places}
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketState
  alias SymphonyElixirWeb.ObservabilityPubSub

  @repository %{key: "web", github: "acme/web"}
  @api %{key: "api", github: "acme/api"}
  @linux ["self-hosted", "symphony-linux"]
  @macos ["self-hosted", "symphony-macos"]
  @limits %{"places" => 3, "tickets" => 2, "github_jobs" => 2, "kept_for_github" => 1, "heavy_steps" => 1, "place_reserve_mb" => 2048, "place_max_mb" => 4096, "free_memory_floor_mb" => 0}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)

    world = %{
      jobs: %{},
      heads: %{},
      registered: %{},
      registered_labels: %{},
      next: 900,
      private: false,
      approval: "all_external_contributors",
      fails: %{},
      calls: []
    }

    github = start_supervised!({Agent, fn -> world end})
    %{github: github, gh: [gh_runner: &answer(github, &1, &2)]}
  end

  describe "a job" do
    test "asks for a runner by its labels" do
      assert Jobs.host_kind(["symphony-linux"]) == :linux
      assert Jobs.host_kind(["self-hosted", "macOS", "ARM64", "Symphony-macOS"]) == :macos
      assert Jobs.host_kind(["ubuntu-latest"]) == nil
      assert Jobs.host_kind(["symphony-linux", "symphony-macos"]) == nil
      # A runner with the labels Symphony's have would not take it.
      assert Jobs.host_kind(["symphony-linux", "gpu"]) == nil
      assert Enum.map([:linux, :macos], &Jobs.label/1) == ["symphony-linux", "symphony-macos"]

      # GitHub gives a job to a runner that has each of its labels, in any case, and adds its system's to a
      # runner's own.
      assert Jobs.runner_labels(["Symphony-Linux", "X64"]) == ["symphony-linux", "x64", "self-hosted", "linux"]
      assert Jobs.runner_labels(["symphony-macos"]) == ["symphony-macos", "self-hosted", "macos", "arm64"]
      assert Jobs.runner_labels(["gpu"]) == ["gpu"]
      assert Jobs.fits?(["Self-Hosted", "linux"], Jobs.runner_labels(["symphony-linux"]))
      refute Jobs.fits?(["self-hosted", "arm64"], Jobs.runner_labels(["symphony-linux", "x64"]))
    end

    test "a delivery of one that asks for none, or does not read, is no job of Symphony's" do
      for labels <- [["ubuntu-latest"], ["self-hosted", "gpu"], []] do
        assert {:ok, {:job, %{job: nil, check: %{name: "test 1"}}} = delivery} = parsed(job(1, "queued", %{"labels" => labels}))
        assert GitHubRunners.delivered(delivery, self(), [@repository]) == :ignored
      end

      refute_received {:"$gen_cast", :wake}
      assert Jobs.list() == []

      # One a runner of Symphony's would take though it asks for none, as a fork's may, is kept.
      assert {:ok, {:job, %{job: %{labels: ["self-hosted"]}}}} = parsed(job(1, "queued", %{"labels" => ["self-hosted"]}))
      assert parsed(%{"id" => "one"}) == {:ok, :ignored}
      assert {:ok, {:job, %{repo: "acme/web", job: read}}} = parsed(job(1, "queued", %{"runner_name" => ""}))
      assert %{github_job_id: 1, state: "queued", runner_name: nil} = read
    end

    test "a completed that arrives before its in_progress leaves the job completed" do
      record!(job(1, "queued"))
      record!(job(1, "completed", %{"conclusion" => "success", "runner_name" => "rnr_1"}))
      record!(job(1, "in_progress"))
      assert [%{state: "completed", conclusion: "success", runner_name: "rnr_1"}] = Jobs.list()
    end

    test "one GitHub still holds, for an approval or another job, is not kept yet" do
      record!(job(1, "waiting"))
      assert Jobs.list() == []
    end

    test "is taken from a webhook's delivery whether or not a watcher runs, for a configured repository only" do
      {:ok, delivery} = parsed(job(1, "queued"))
      assert GitHubRunners.delivered(delivery, self(), [@repository]) == :ok
      assert_received {:"$gen_cast", :wake}
      assert [%{repository_id: "web", github_job_id: 1}] = Jobs.list("queued")

      assert GitHubRunners.delivered(delivery, self(), [%{key: "api", github: "acme/api"}]) == :ignored
      assert Ingest.deliver(delivery, "https://github.com/acme/web", watchers: [], github_runners: self()) == :unavailable
    end

    test "a delivered workflow_job tells the live channel each time its job changes, and keeps no event", %{} do
      :ok = ObservabilityPubSub.subscribe_ticket_events()
      on_exit(fn -> ObservabilityPubSub.unsubscribe_ticket_events() end)

      {:ok, queued} = parsed(job(1, "queued"))
      assert GitHubRunners.delivered(queued, self(), [@repository]) == :ok
      assert_receive {:ticket_event, %{issue_id: "infrastructure", repo_key: nil, type: "infrastructure.github_job_changed", event_id: event_id}}
      assert is_binary(event_id)

      # The same delivery again, as GitHub may send it, changes nothing: no notice.
      assert GitHubRunners.delivered(queued, self(), [@repository]) == :ok
      refute_receive {:ticket_event, %{issue_id: "infrastructure"}}

      {:ok, completed} = parsed(job(1, "completed", %{"conclusion" => "success", "runner_name" => "rnr_1"}))
      assert GitHubRunners.delivered(completed, self(), [@repository]) == :ok
      assert_receive {:ticket_event, %{issue_id: "infrastructure", type: "infrastructure.github_job_changed"}}

      refute Enum.any?(Infrastructure.events(), &(&1.type == "infrastructure.github_job_changed"))
    end

    test "a job's row sends a notice when it is added or changes, and none when a write changes nothing" do
      :ok = ObservabilityPubSub.subscribe_ticket_events()
      on_exit(fn -> ObservabilityPubSub.unsubscribe_ticket_events() end)

      record!(job(1, "queued"))
      assert_receive {:ticket_event, %{type: "infrastructure.github_job_changed", issue_id: "infrastructure"}}
      record!(job(1, "queued"))
      # A queued that arrives after its in_progress changes nothing either.
      record!(job(1, "in_progress", %{"runner_name" => "rnr_1"}))
      assert_receive {:ticket_event, %{type: "infrastructure.github_job_changed"}}
      record!(job(1, "queued"))
      refute_receive {:ticket_event, _notice}

      [kept] = Jobs.list()
      now = DateTime.utc_now()
      assert Jobs.notices(kept, kept, now) == []
      assert Jobs.notices(kept, %{kept | updated_at: "later"}, now) == []

      assert [%{type: "infrastructure.github_job_changed", issue_id: "infrastructure", payload: %{github_job_id: 1, repository_id: "web", state: "completed"}}] =
               Jobs.notices(kept, %{kept | state: "completed"}, now)
    end

    test "a job that can't be kept is said in the log", %{} do
      {:ok, {:job, job}} = parsed(job(1, "queued"))
      take = fn -> assert GitHubRunners.delivered({:job, job}, self(), [@repository]) == :ignored end
      log = capture_log(fn -> table_unreadable(:symphony_infrastructure_github_jobs, take) end)
      assert log =~ "A GitHub job could not be kept github_job_id=1"
    end
  end

  describe "what GitHub says when asked" do
    test "jobs queued while Symphony was away are found, and one that ended meanwhile is completed", %{github: github, gh: gh} do
      record!(job(1, "queued"))
      record!(job(2, "in_progress"))
      github!(github, [job(1, "completed", %{"conclusion" => "success"}), job(3, "queued"), job(4, "in_progress")])

      assert Jobs.refresh(@repository, DateTime.utc_now(), gh) == :ok
      assert Map.new(Jobs.list(), &{&1.github_job_id, {&1.state, &1.conclusion}}) == %{1 => {"completed", "success"}, 2 => {"completed", "gone"}, 3 => {"queued", nil}, 4 => {"in_progress", nil}}

      # One that GitHub now says asks for another machine is none of Symphony's any more.
      github!(github, [job(3, "completed", %{"labels" => ["ubuntu-latest"]}), job(4, "in_progress")])
      assert Jobs.refresh(@repository, DateTime.utc_now(), gh) == :ok
      assert %{state: "completed", conclusion: "gone"} = Enum.find(Jobs.list(), &(&1.github_job_id == 3))
    end

    test "an answer that fails says so and changes nothing", %{github: github, gh: gh} do
      record!(job(1, "queued"))
      fail!(github, "actions/jobs/1", "gh: Server Error (HTTP 500)")
      assert {:error, reason} = Jobs.refresh(@repository, DateTime.utc_now(), gh)
      assert Api.sentence(reason) == "GitHub answered: gh: Server Error (HTTP 500)"
      unfail!(github)
      garbled = fn args, opts -> if(Enum.at(args, 1) =~ "actions/jobs/", do: {"<html>", 0}, else: gh[:gh_runner].(args, opts)) end
      assert Jobs.refresh(@repository, DateTime.utc_now(), gh_runner: garbled) == {:error, :unreadable_answer}
      fail!(github, "actions/runs?status=queued&per_page=100", "gh: Not Found (HTTP 404)")
      assert {:error, reason} = Jobs.refresh(@repository, DateTime.utc_now(), gh)
      assert Api.sentence(reason) =~ "needs admin access"
      assert [%{state: "queued"}] = Jobs.list()
    end

    test "an answer is never in an error: it may hold a runner's configuration" do
      assert Api.call("acme/web", "x", [], gh_runner: fn _args, _opts -> {"secret {", 0} end) == {:error, :unreadable_answer}
      assert Api.sentence(:unreadable_answer) == "GitHub's answer could not be read."
      assert Api.sentence({:gh_unavailable, "enoent"}) == "The GitHub CLI (gh) isn't installed."
      assert Api.status({:gh_failed, [], 1, "no route"}) == nil
      assert Api.status(:other) == nil
    end

    test "another GitHub is asked at its own host" do
      test = self()
      assert Api.call("git.acme.dev/acme/web", "actions/runs", [], gh_runner: fn args, _opts -> send(test, args) && {"", 0} end) == {:ok, nil}
      assert_received ["api", "--hostname", "git.acme.dev", "repos/acme/web/actions/runs"]
    end
  end

  describe "the runners" do
    test "jobs queued while Symphony was away are found at start, and each gets a runner", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued"), job(2, "queued")])
      start!(world)

      assert [%{state: "starting", host_id: ^host, repository_id: "web", labels: @linux}, %{state: "starting"}] = Runners.list_unended()
      assert [%{type: "github_runner.start", repository: "web", vm_limits: %{"github_jobs" => 2}}, %{type: "github_runner.start"}] = commands(host)
      # The two places are held, and a third job waits.
      record!(job(3, "queued"))
      look!()
      assert length(Runners.list_unended()) == 2
      # GitHub picks which of the three jobs the two runners take: each says why a third runner does not start.
      why = "2 runners are on the way for 3 jobs like this one, and GitHub picks the job. No other starts: linux-1 runs as many GitHub jobs as it takes at once (2)."
      assert waits_by_job() == %{1 => why, 2 => why, 3 => why}

      # The look its own timer brings sees a place freed meanwhile.
      [first | _second] = Runners.list_unended()
      {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(Runner, first.id, %{state: "ended"}, DateTime.utc_now()), do: {:ok, row, []}) end)
      send(GitHubRunners, :look)
      _state = :sys.get_state(GitHubRunners)
      assert length(Runners.list_unended()) == 2
      assert length(commands(host)) == 3
    end

    test "a runner's start and each move send a notice, as does a job whose wait changed; what changes nothing sends none", %{github: github} = world do
      host = host!("linux-1", %{"github_jobs" => 1})
      github!(github, [job(1, "queued")])
      start!(world)
      assert [runner] = Runners.list_unended()
      :ok = ObservabilityPubSub.subscribe_ticket_events()
      on_exit(fn -> ObservabilityPubSub.unsubscribe_ticket_events() end)

      # A look that changes no row and no wait tells nothing.
      look!()
      refute_receive {:ticket_event, _notice}

      # The second job waits for the place the first holds: its wait is told.
      record!(job(2, "queued"))
      assert_receive {:ticket_event, %{type: "infrastructure.github_job_changed"}}
      look!()
      why = "1 runner is on the way for 2 jobs like this one, and GitHub picks the job. No other starts: linux-1 runs as many GitHub jobs as it takes at once (1)."
      assert waits_by_job() == %{1 => why, 2 => why}
      assert_receive {:ticket_event, %{type: "infrastructure.github_job_changed", issue_id: "infrastructure"}}

      report!(host, [%{"id" => runner.id, "state" => "running"}])
      assert_receive {:ticket_event, %{type: "infrastructure.github_runner_changed", issue_id: "infrastructure"}}
      assert [%{state: "waiting"}] = Runners.list_unended()
      refute Enum.any?(Infrastructure.events(), &(&1.type in ["infrastructure.github_job_changed", "infrastructure.github_runner_changed"]))
    end

    test "a runner's row sends a notice as it starts, and none for a write that changes nothing" do
      host = host!("linux-1")
      :ok = ObservabilityPubSub.subscribe_ticket_events()
      on_exit(fn -> ObservabilityPubSub.unsubscribe_ticket_events() end)
      now = DateTime.utc_now()

      :ok = Runners.start(host, @repository, @linux, now)
      [runner] = Runners.list_unended()
      runner_id = runner.id
      assert_receive {:ticket_event, %{type: "infrastructure.github_runner_changed", issue_id: "infrastructure"}}

      # Its VM says it is still starting, report after report: the start grace counts from the last, and no notice goes.
      still_starting = %{id: runner_id, state: "starting", took_job: false, broke: false, why: nil, output: nil}
      :ok = Runners.after_report(host, [still_starting], now)
      :ok = Runners.after_report(host, [still_starting], DateTime.add(now, 60))
      :ok = Runners.after_report(host, [still_starting], DateTime.add(now, 120))
      assert [%{state: "starting", state_at: state_at}] = Runners.list_unended()
      assert state_at == now |> DateTime.add(120) |> DateTime.to_iso8601()
      refute_receive {:ticket_event, _notice}

      assert %{type: "infrastructure.github_runner_changed", payload: %{runner_id: ^runner_id, state: "starting", repository_id: "web"}} =
               Runners.build_changed_event(runner, now)
    end

    test "of three jobs of two workflows and one place, one runner is on its way and each job says why no other starts", %{github: github} = world do
      host = host!("linux-1", %{"github_jobs" => 1})
      github!(github, [job(3, "queued"), job(1, "queued"), job(2, "queued", %{"run_id" => 11, "workflow_name" => "deploy"})])
      start!(world)
      assert [%{state: "starting"} = runner] = Runners.list_unended()
      why = "1 runner is on the way for 3 jobs like this one, and GitHub picks the job. No other starts: linux-1 runs as many GitHub jobs as it takes at once (1)."
      assert waits_by_job() == %{1 => why, 2 => why, 3 => why}
      look!()
      assert waits_by_job() == %{1 => why, 2 => why, 3 => why}
      report!(host, [%{"id" => runner.id, "state" => "starting"}])
      look!()
      assert waits_by_job() == %{1 => why, 2 => why, 3 => why}
    end

    test "a runner whose row can't be kept is said on its job", %{github: github} = world do
      host!("linux-1")
      github!(github, [job(1, "queued")])
      {:atomic, :ok} = :mnesia.change_table_access_mode(:symphony_infrastructure_runners, :read_only)
      on_exit(fn -> :mnesia.change_table_access_mode(:symphony_infrastructure_runners, :read_write) end)
      log = capture_log(fn -> start!(world) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(:symphony_infrastructure_runners, :read_write)
      assert log =~ "A GitHub runner could not be written down"
      assert waits_by_job() == %{1 => "Symphony could not write its runner down."}
    end

    test "a runner is placed while no ticket is placed and no VM stopped: it waits for one under way", %{github: github} = world do
      _host = host!("linux-1")
      github!(github, [job(1, "queued")])
      test = self()

      holder =
        spawn(fn ->
          Placement.exclusively(fn ->
            send(test, :held)
            receive do: (:go -> :ok)
          end)
        end)

      assert_receive :held
      start_supervised!({GitHubRunners, [repositories: fn -> [@repository] end] ++ world.gh})
      :ok = GitHubRunners.wake()
      refute_receive :never, 200
      assert Runners.list_unended() == []
      send(holder, :go)
      _state = :sys.get_state(GitHubRunners, 5_000)
      assert [%{state: "starting"}] = Runners.list_unended()
    end

    test "a runner that got the other job leaves the first job a runner of its own", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      configured!(world, host, runner)

      # A second job is queued, and GitHub gives it the runner that was made for the first.
      github!(github, [job(1, "queued"), job(2, "in_progress", %{"runner_name" => runner.id})])
      record!(job(2, "in_progress", %{"runner_name" => runner.id}))
      report!(host, [%{"id" => runner.id, "state" => "running"}])
      look!()

      assert [%{state: "busy", github_job_id: 2}, %{state: "starting", github_job_id: nil}] = Runners.list_unended()
      assert %{github_job: 2} = held(host)
      look!()
      assert length(Runners.list_unended()) == 2
    end

    test "a lost start: the place is freed, the registration deleted, another runner made", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      configured!(world, host, runner)
      assert registered(github) == [runner.id]

      ago!(Runner, runner.id, :state_at, 121)
      look!()

      assert [%{id: other, state: "starting"}] = Runners.list_unended()
      assert other != runner.id
      assert %{state: "ended", lost: false, ended_why: "Its VM did not start it.", github_runner_id: nil} = row(runner)
      assert registered(github) == []
    end

    test "a start whose VM is still fetching what it needs is not lost", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      # A report from before the command reached the VM does not know it.
      report!(host, [])
      assert [%{state: "starting"}] = Runners.list_unended()
      ago!(Runner, runner.id, :state_at, 300)
      report!(host, [%{"id" => runner.id, "state" => "starting"}])
      look!()
      assert [%{state: "starting"}] = Runners.list_unended()
    end

    test "a restart between registration and start makes no second place", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      configured!(world, host, runner)
      stop_supervised!(GitHubRunners)
      [%{id: id}] = commands(host)
      {:ok, _taken} = CommandStream.ack(host, id)

      start!(world)
      assert [%{id: kept}] = Runners.list_unended()
      assert kept == runner.id
      # The command went with the old Symphony: it is sent again.
      assert [%{type: "github_runner.start", runner_id: ^kept}] = commands(host)
    end

    test "a restart after 15 minutes away ends no runner before its VM could report", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued"), job(2, "queued")])
      start!(world)
      [waiting, starting] = Runners.list_unended()
      report!(host, [%{"id" => waiting.id, "state" => "running"}, %{"id" => starting.id, "state" => "starting"}])
      stop_supervised!(GitHubRunners)

      # Symphony comes back 15 minutes later: nothing could report to it meanwhile.
      ago!(Host, host, :last_reported_at, 900)
      ago!(Runner, starting.id, :state_at, 900)
      start_supervised!({GitHubRunners, [repositories: fn -> [@repository] end] ++ world.gh})
      look!()
      assert [%{state: "waiting"}, %{state: "starting"}] = Runners.list_unended()
      refute Enum.any?(commands(host), &(&1.type == "github_runner.stop"))

      # The same after a sleep of the Mac: the look after it is the first in 15 minutes.
      ago = &DateTime.add(DateTime.utc_now(), -&1)
      :sys.replace_state(GitHubRunners, &%{&1 | listening_since: ago.(3600), looked_at: ago.(900)})
      ago!(Host, host, :last_reported_at, 900)
      look!()
      assert [%{state: "waiting"}, %{state: "starting"}] = Runners.list_unended()

      # Ten minutes of listening with no word from the VM end them all the same.
      :sys.replace_state(GitHubRunners, &%{&1 | listening_since: ago.(601)})
      look!()
      assert Runners.list_unended() == []
      assert %{state: "ended", lost: true, ended_why: "linux-1 stopped answering."} = row(waiting)
    end

    test "a second fetch of the configuration deletes the first registration and makes another", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      first = configured!(world, host, runner)
      second = configured!(world, host, runner)
      assert first != second
      assert registered(github) == [runner.id]
      refute inspect(Store.read(fn -> Store.all(Runner) end)) =~ second

      # Another host's agent gets none, nor does the runner's own once it runs.
      assert Runners.configuration(host!("linux-2"), runner.id, world.gh) == {:error, :not_found}
      report!(host, [%{"id" => runner.id, "state" => "running"}])
      assert Runners.configuration(host, runner.id, world.gh) == {:error, :not_found}
      assert Runners.configuration(host, "rnr_none", world.gh) == {:error, :not_found}
    end

    test "a configuration GitHub would not make is said with why", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      fail!(github, "actions/runners/generate-jitconfig", "gh: Server Error (HTTP 500)")
      log = capture_log(fn -> assert {:error, {:registration, _sentence}} = Runners.configuration(host, runner.id, world.gh) end)
      assert log =~ "A GitHub runner could not be registered runner_id=#{runner.id} repository=acme/web reason=GitHub answered: gh: Server Error (HTTP 500)"
      assert %{last_error: "It could not be registered: GitHub answered: gh: Server Error (HTTP 500)"} = row(runner)

      # One whose registration GitHub has given a job has started already.
      unfail!(github)
      configured!(world, host, runner)
      assert %{last_error: nil} = row(runner)
      %{github_runner_id: registration} = row(runner)
      fail!(github, "actions/runners/#{registration}", "gh: is currently running a job (HTTP 422)")
      assert Runners.configuration(host, runner.id, world.gh) == {:error, :not_found}
    end

    test "two fetches of the configuration at once leave the row with the registration GitHub keeps", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      test = self()

      # The first fetch is slow to hear back from GitHub, as an agent's retry after a timeout races it.
      slow = fn args, opts ->
        answered = answer(github, args, opts)

        if Enum.any?(args, &String.ends_with?(&1, "generate-jitconfig")) and Process.get(:slow) do
          send(test, :registered)
          receive do: (:go -> :ok)
        end

        answered
      end

      first =
        Task.async(fn ->
          Process.put(:slow, true)
          Runners.configuration(host, runner.id, gh_runner: slow)
        end)

      assert_receive :registered
      second = Task.async(fn -> Runners.configuration(host, runner.id, world.gh) end)
      refute_receive :never, 100
      send(first.pid, :go)
      assert {:ok, _config} = Task.await(first)
      assert {:ok, _config} = Task.await(second)

      assert [kept] = github |> Agent.get(& &1.registered) |> Map.keys()
      assert %{github_runner_id: ^kept} = row(runner)
    end

    test "a runner that ended while GitHub was asked for its configuration keeps no registration", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()

      ends_meanwhile = fn args, opts ->
        if "actions/runners/generate-jitconfig" in (args |> Enum.map(&String.replace(&1, "repos/acme/web/", ""))), do: Runners.declined(runner.id, "No room.", DateTime.utc_now())
        answer(github, args, opts)
      end

      assert Runners.configuration(host, runner.id, gh_runner: ends_meanwhile) == {:error, :not_found}
      assert registered(github) == []
    end

    test "a registration left by a fetch that was never kept is removed, and one that can't be is said", %{github: github, gh: gh} do
      runner = %{id: "rnr_1", github: "acme/web", labels: @linux, github_runner_id: nil}
      {:ok, _first} = Registration.create(runner, gh)
      assert {:ok, %{config: config}} = Registration.create(runner, gh)
      assert is_binary(config)
      assert registered(github) == ["rnr_1"]

      fail!(github, "actions/runners?name=rnr_1", "gh: Server Error (HTTP 500)")
      assert {:error, {:gh_failed, _args, 1, _output}} = Registration.create(runner, gh)
      unfail!(github)
      fail!(github, "actions/runners/901", "gh: busy (HTTP 422)")
      assert {:error, :name_taken} = Registration.create(runner, gh)
      assert Registration.sentence(:name_taken) == "GitHub still has an earlier registration of the runner."

      assert Registration.create(runner, gh_runner: fn _args, _opts -> {~s({"encoded_jit_config": "x"}), 0} end) == {:error, :no_configuration}
      assert Registration.sentence(:no_configuration) == "GitHub answered no configuration for the runner."
    end

    test "release jobs go before others, and a paused queue stops no GitHub job", %{github: github} = world do
      {:ok, _pause} = Pauses.set(:symphony, Pauses.dispatch_reason("deploy window"))
      host = host!("linux-1", %{"github_jobs" => 1})
      release = job(2, "queued", %{"run_id" => 20, "created_at" => "2026-12-17T11:00:00Z"})
      github!(github, [job(1, "queued"), Map.put(release, "labels", ["symphony-linux"])])
      Agent.update(github, &put_in(&1, [:heads, 20], {"acme/web", ".github/workflows/release.yml"}))
      start!(world)

      assert [%{labels: ["symphony-linux"], host_id: ^host}] = Runners.list_unended()
    end

    test "a runner with no job after 10 minutes ends", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      configured!(world, host, runner)
      report!(host, [%{"id" => runner.id, "state" => "running"}])
      look!()
      assert [%{state: "waiting"}] = Runners.list_unended()

      ago!(Runner, runner.id, :state_at, 601)
      # GitHub has just given it a job: it stays.
      registration = runner.id |> row() |> Map.fetch!(:github_runner_id)
      fail!(github, "actions/runners/#{registration}", "gh: is currently running a job (HTTP 422)")
      look!()
      refute Enum.any?(commands(host), &(&1.type == "github_runner.stop"))

      unfail!(github)
      look!()
      assert registered(github) == []
      assert Enum.any?(commands(host), &match?(%{type: "github_runner.stop"}, &1))
      # An idle runner's stop says nothing of its code: only one that ran a fork's is `untrusted`.
      refute Enum.any?(commands(host), &is_map_key(&1, :untrusted))
      # The place is the agent's to free.
      assert [%{state: "waiting"}] = Runners.list_unended()
      report!(host, [%{"id" => runner.id, "state" => "ended", "why" => "Stopped.", "output" => "bye"}])
      assert %{state: "ended", lost: false, ended_why: "Stopped.", output: "bye"} = row(runner)
    end

    test "a runner whose job was cancelled before it got it is stopped at once", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued"), job(2, "queued")])
      start!(world)
      [first, second] = Runners.list_unended()
      for runner <- [first, second], do: configured!(world, host, runner)
      report!(host, [%{"id" => first.id, "state" => "running"}, %{"id" => second.id, "state" => "running"}])

      record!(job(2, "completed", %{"conclusion" => "cancelled"}))
      look!()
      # One of them is more than the jobs that wait: the newest goes.
      assert registered(github) == [first.id]
      assert [%{type: "github_runner.stop", runner_id: stopped}] = Enum.filter(commands(host), &(&1.type == "github_runner.stop"))
      assert stopped == second.id
    end

    test "a runner whose job ended long ago is stopped, and one Symphony ended already too", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      report!(host, [%{"id" => runner.id, "state" => "running"}])
      record!(job(1, "completed", %{"conclusion" => "success", "runner_name" => runner.id}))
      [job] = Jobs.list()
      ago!(GitHubJob, job.id, :updated_at, 601)
      look!()
      assert [%{state: "busy"}] = Runners.list_unended()
      assert Enum.any?(commands(host), &match?(%{type: "github_runner.stop"}, &1))

      report!(host, [%{"id" => "rnr_unknown", "state" => "running"}, %{"id" => runner.id, "state" => "running"}])
      assert Enum.any?(commands(host), &match?(%{type: "github_runner.stop", runner_id: "rnr_unknown"}, &1))
    end

    test "a VM that does not answer, or is gone, keeps no runner", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued"), job(2, "queued")])
      start!(world)
      [first, second] = Runners.list_unended()
      report!(host, [%{"id" => first.id, "state" => "running"}, %{"id" => second.id, "state" => "running"}])
      # An agent that could not read its runners says nothing of them.
      report!(host, nil)
      assert [%{state: "waiting"}, %{state: "waiting"}] = Runners.list_unended()
      # One the agent no longer lists went with its container.
      report!(host, [%{"id" => second.id, "state" => "running"}])
      assert %{state: "ended", lost: true, ended_why: "Its VM no longer runs it."} = row(first)

      ago!(Host, host, :last_reported_at, 599)
      look!()
      assert %{state: "waiting"} = row(second)
      ago!(Host, host, :last_reported_at, 601)
      look!()
      assert %{state: "ended", lost: true, ended_why: "linux-1 stopped answering."} = row(second)

      # A VM made again that never reported in the ten minutes Symphony listened holds no place.
      :ok = Runners.start(host, @repository, @linux, DateTime.utc_now())
      [fourth] = Runners.list_unended()
      report!(host, [%{"id" => fourth.id, "state" => "running"}])
      {:ok, _host, []} = Store.write(fn -> with({:ok, row} <- Store.update(Host, host, %{last_reported_at: nil}, DateTime.utc_now()), do: {:ok, row, []}) end)
      look!()
      assert %{state: "ended", lost: true, ended_why: "linux-1 stopped answering."} = row(fourth)

      :ok = Runners.start(host, @repository, @linux, DateTime.utc_now())
      [third] = Runners.list_unended()
      {:ok, :ok, []} = Store.write(fn -> with(:ok <- Store.delete(Host, host), do: {:ok, :ok, []}) end)
      look!()
      assert %{state: "ended", lost: true, ended_why: "Its VM was removed."} = row(third)
    end

    test "a start its VM declined ends the runner with why", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      [%{id: command}] = commands(host)
      assert {:ok, _command} = Control.decline(host, command, "No image.")
      assert %{state: "ended", ended_why: "No image."} = row(runner)
    end

    test "a registration GitHub could not be asked about goes at the next look", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      configured!(world, host, runner)
      %{github_runner_id: registration} = row(runner)
      record!(job(1, "completed", %{"conclusion" => "cancelled"}))
      :ok = Runners.declined(runner.id, "No room.", DateTime.utc_now())
      fail!(github, "actions/runners/#{registration}", "gh: Server Error (HTTP 502)")
      log = capture_log(fn -> look!() end)
      assert log =~ "A GitHub runner's registration could not be removed runner_id=#{runner.id} repository=acme/web reason=GitHub answered: gh: Server Error (HTTP 502)"
      assert %{github_runner_id: ^registration, last_error: "Its registration could not be removed: GitHub answered: gh: Server Error (HTTP 502)"} = row(runner)
      unfail!(github)
      look!()
      assert %{github_runner_id: nil, last_error: nil} = row(runner)
    end

    test "rows older than a week are forgotten", %{gh: gh} do
      for id <- [1, 2], do: record!(job(id, "completed"))
      [old, _new] = Jobs.list()
      ago!(GitHubJob, old.id, :updated_at, 8 * 86_400)
      :ok = Jobs.forget_old(DateTime.utc_now())
      assert [%{github_job_id: 2}] = Jobs.list()

      :ok = Runners.start("hst_1", @repository, @linux, DateTime.utc_now())
      [runner] = Runners.list()
      :ok = Runners.declined(runner.id, "No.", DateTime.utc_now())
      :ok = Runners.forget_old(DateTime.utc_now())
      assert [_kept] = Runners.list()
      ago!(Runner, runner.id, :state_at, 8 * 86_400)
      :ok = Runners.forget_old(DateTime.utc_now())
      assert Runners.list() == []
      assert Runners.look(DateTime.utc_now(), DateTime.utc_now(), gh) == :ok
    end

    test "while the rows can't be read no job and no ticket is placed, and it says why" do
      _host = host!("linux-1")

      place = fn ->
        assert Placement.place_github_job(:linux) == {:error, "Symphony could not read its GitHub runners."}
        assert Placement.place_github_job(:macos, repository_id: "web") == {:error, "Symphony could not read its GitHub runners."}
        assert Placement.pick(%{issue_id: "iss_1"}, :linux) == {:error, :no_free_slot}
        assert Runners.failing("web", @linux, DateTime.utc_now()) == "Symphony could not read its GitHub runners."
        assert {:error, {:github_runners_unreadable, _reason}} = Runners.configuration("hst_1", "rnr_1")
        assert {:error, _reason} = Runners.take_jobs(DateTime.utc_now(), [])
        # What does nothing with none counts none.
        assert Runners.list_unended() == []
      end

      log = capture_log(fn -> table_unreadable(:symphony_infrastructure_runners, place) end)
      assert log =~ "The GitHub runners could not be read reason="
      assert {:ok, _host} = Placement.place_github_job(:linux)
    end
  end

  describe "where a job may go" do
    test "GitHub is asked for nothing while no VM takes GitHub jobs", %{github: github} = world do
      host!("sites-1", %{"places" => 0, "tickets" => 0, "github_jobs" => 0, "kept_for_github" => 0})
      record!(job(1, "queued"))
      start!(world)
      assert calls(github) == []
      assert GitHubRunners.waits() == %{}
      assert Runners.list_unended() == []
    end

    test "a repository added later has its runners at the next look, and the jobs of one that is gone wait for none", %{github: github} = world do
      host!("linux-1")
      repositories = start_supervised!({Agent, fn -> [] end}, id: :repositories)
      start!(world, fn -> Agent.get(repositories, & &1) end)
      github!(github, [job(1, "queued")])
      Agent.update(repositories, fn [] -> [@repository] end)
      look!()
      assert [%{repository_id: "web"}] = Runners.list_unended()

      record!(job(2, "queued"))
      look!()
      assert length(Runners.list_unended()) == 2
      Agent.update(repositories, fn _web -> [] end)
      look!()
      assert GitHubRunners.waits() |> Map.values() |> Enum.uniq() == ["Symphony no longer has its repository."]
    end

    test "a VM that can't run one says why on the job", %{github: github} = world do
      host = host!("linux-1", %{}, %{github_runner: %{"problem" => "Sysbox is not installed."}})
      github!(github, [job(1, "queued")])
      start!(world)
      assert Map.values(GitHubRunners.waits()) == ["linux-1: Sysbox is not installed."]

      report!(host, [], %{github_runner: nil})
      look!()
      assert Map.values(GitHubRunners.waits()) == ["linux-1: its agent is older than GitHub jobs."]
      assert Placement.place_github_job(:macos, repository_id: "web") == {:error, "No Mac takes GitHub jobs."}
    end

    test "runners that get no job one after the other wait longer each time, and their job says why", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)

      fail_one = fn ->
        [runner] = Runners.list_unended()
        report!(host, [%{"id" => runner.id, "state" => "ended", "broke" => false, "why" => "It could not start: no image."}])
        look!()
        runner.id
      end

      all_ended = fn seconds -> for runner <- Runners.list(), do: ago!(Runner, runner.id, :state_at, seconds) end
      # The first is tried again at once.
      fail_one.()
      fail_one.()
      assert Runners.list_unended() == []
      assert Map.values(GitHubRunners.waits()) == ["The last runner got no job: It could not start: no image."]

      all_ended.(61)
      look!()
      fail_one.()
      all_ended.(61)
      look!()
      assert Runners.list_unended() == []
      all_ended.(121)
      look!()
      assert [_fourth] = Runners.list_unended()
      # Another repository's are not held by them.
      assert Runners.failing("api", @linux, DateTime.utc_now()) == nil
    end

    test "a runner that took and ended a job GitHub's deliveries said nothing of has it, and the next job's runner starts at once", %{github: github} = world do
      host = host!("linux-1", %{"github_jobs" => 1})
      github!(github, [job(1, "queued"), job(2, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      report!(host, [%{"id" => runner.id, "state" => "running", "took_job" => false}])
      assert [%{state: "waiting"}] = Runners.list_unended()

      # It took the job and ended it before any delivery or the next read of GitHub's jobs.
      github!(github, [job(1, "completed", %{"conclusion" => "success", "runner_name" => runner.id}), job(2, "queued"), job(3, "queued")])
      report!(host, [%{"id" => runner.id, "state" => "ended", "took_job" => true, "broke" => false}])
      _state = :sys.get_state(GitHubRunners)

      assert %{state: "ended", lost: false, github_job_id: 1, took_job_at: at} = row(runner)
      assert is_binary(at)
      assert [%{state: "starting", id: next}] = Runners.list_unended()
      assert next != runner.id
      # The job queued behind it is known too.
      why = "1 runner is on the way for 2 jobs like this one, and GitHub picks the job. No other starts: linux-1 runs as many GitHub jobs as it takes at once (1)."
      assert waits_by_job() == %{2 => why, 3 => why}
      assert Runners.fetch_unsettled(DateTime.utc_now()) == {:ok, []}
    end

    test "a runner its agent says took a job is busy with it as soon as GitHub is asked, and is never stopped as idle", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()

      # GitHub can't be asked yet: it is asked again, though not at each look, and the runner stays.
      fail!(github, "actions/runs?status=queued&per_page=100", "gh: Server Error (HTTP 500)")
      report!(host, [%{"id" => runner.id, "state" => "running", "took_job" => true}])
      _state = :sys.get_state(GitHubRunners)
      asked = length(calls(github))
      ago!(Runner, runner.id, :state_at, 601)
      look!()
      assert length(calls(github)) == asked
      assert [%{state: "waiting", github_job_id: nil}] = Runners.list_unended()
      refute Enum.any?(commands(host), &(&1.type == "github_runner.stop"))

      unfail!(github)
      github!(github, [job(1, "in_progress", %{"runner_name" => runner.id})])
      :sys.replace_state(GitHubRunners, &%{&1 | settle_asked: Map.new(&1.settle_asked, fn {key, at} -> {key, at - 10_000} end)})
      look!()
      assert [%{state: "busy", github_job_id: 1}] = Runners.list_unended()

      # GitHub has said which, so it is asked no more until the runner ends.
      asked = length(calls(github))
      look!()
      assert length(calls(github)) == asked
    end

    test "runners that took a job are no failed starts, whether they broke or GitHub never says which job" do
      host = host!("linux-1")

      end_one = fn said ->
        :ok = Runners.start(host, @repository, @linux, DateTime.utc_now())
        [runner] = Runners.list_unended()
        report!(host, [Map.merge(%{"id" => runner.id, "state" => "ended"}, said)])
        runner
      end

      for _again <- 1..3, do: end_one.(%{"took_job" => true, "broke" => true, "why" => "Its container ended with status 1."})
      assert failing_events() == []
      assert Runners.failing("web", @linux, DateTime.utc_now()) == nil
      assert {:ok, [_first, _second, _third]} = Runners.fetch_unsettled(DateTime.utc_now())
      assert Runners.fetch_unsettled(DateTime.add(DateTime.utc_now(), 300)) == {:ok, []}

      # One that had a job ends a row of failures.
      for _again <- 1..2, do: end_one.(%{"broke" => false, "why" => "It could not start: no image."})
      assert Runners.failing("web", @linux, DateTime.utc_now()) =~ "no image"
      end_one.(%{"took_job" => true, "broke" => false})
      assert Runners.failing("web", @linux, DateTime.utc_now()) == nil
      end_one.(%{"broke" => false, "why" => "It could not start: no image."})
      assert failing_events() == []
    end

    test "the third runner in a row that fails for the same reason on a VM is an event, once, and no question" do
      host = host!("linux-1")
      # Each error names its own runner and container.
      why = &"It could not start: no such volume #{&1} of #{String.duplicate("0a", 32)}"

      fail_one = fn repository, why ->
        :ok = Runners.start(host, repository, @linux, DateTime.utc_now())
        [runner] = Runners.list_unended()
        report!(host, [%{"id" => runner.id, "state" => "ended", "broke" => false, "why" => why.(runner.id)}])
        runner
      end

      fail_one.(@repository, why)
      fail_one.(@repository, why)
      assert failing_events() == []
      log = capture_log(fn -> send(self(), {:third, fail_one.(%{key: "api", github: "acme/api"}, why)}) end)
      assert log =~ "GitHub runners keep failing on a VM for the same reason host_id=#{host} failures=3"
      assert_received {:third, third}
      assert [%{payload: payload, summary: %{title: title}}] = failing_events()
      assert payload == %{host_id: host, name: "linux-1", repository_id: "api", failures: 3, cause: why.(third.id)}
      assert title == "3 GitHub runners in a row failed on linux-1 for the same reason"
      # The next ones say nothing more, until something else happened between.
      fail_one.(@repository, why)
      assert [_once] = failing_events()
      fail_one.(@repository, fn _id -> "It could not start: the disk is full." end)
      for _again <- 1..3, do: fail_one.(@repository, why)
      assert [_first, _second] = failing_events()
      assert Questions.open(:symphony) == []
    end

    test "runners that ended by themselves, or were stopped as they waited, are no failures of their VM" do
      host = host!("linux-1")

      for {state, end_said} <- [{"waiting", %{"why" => "Its container ended with status 143."}}, {"starting", %{}}], _again <- 1..3 do
        :ok = Runners.start(host, @repository, @linux, DateTime.utc_now())
        [runner] = Runners.list_unended()
        if state == "waiting", do: report!(host, [%{"id" => runner.id, "state" => "running"}])
        report!(host, [Map.merge(%{"id" => runner.id, "state" => "ended", "broke" => false}, end_said)])
      end

      assert failing_events() == []
    end

    test "a job that asks for a processor goes to a VM of that processor only", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued", %{"labels" => ["symphony-linux", "arm64"]}), job(2, "queued", %{"labels" => ["symphony-linux", "X64"]})])
      start!(world)
      assert [%{labels: ["X64", "symphony-linux"], host_id: ^host}] = Runners.list_unended()
      assert waits_by_job()[1] == "No Linux VM on arm64 takes GitHub jobs."

      arm = host!("linux-arm", %{}, %{agent_arch: "arm64"})
      look!()
      assert [%{host_id: ^host}, %{labels: ["arm64", "symphony-linux"], host_id: ^arm}] = Runners.list_unended()
    end

    test "a runner its VM reported running is in the memory the VM reports, and counts once", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued"), job(2, "queued")])
      start!(world)
      [first, second] = Runners.list_unended()
      host_row = fn -> Store.read(fn -> Store.get(Host, host) end) end
      # Two starting runners the report does not know yet need a reserve each beside the one more place.
      report!(host, [%{"id" => first.id, "state" => "starting"}, %{"id" => second.id, "state" => "starting"}], %{memory_available_mb: 4096})
      assert Places.low_memory(host_row.()) == {:low_memory, 0, 2048}

      report!(host, [%{"id" => first.id, "state" => "running"}, %{"id" => second.id, "state" => "running"}], %{memory_available_mb: 4096})
      assert Places.low_memory(host_row.()) == nil
    end

    test "a report while the rows can't be read stops no runner, and says why", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued"), job(2, "queued")])
      start!(world)
      [waiting, busy] = Runners.list_unended()
      report!(host, [%{"id" => waiting.id, "state" => "running"}, %{"id" => busy.id, "state" => "running"}])
      record!(job(2, "in_progress", %{"runner_name" => busy.id}))
      look!()
      assert [%{state: "waiting"}, %{state: "busy"}] = Runners.list_unended()

      said = [%{"id" => waiting.id, "state" => "running"}, %{"id" => busy.id, "state" => "running"}]

      # The report has the process look too: that look ends before the rows are back, as they come back one by one.
      report = fn ->
        report!(host, said)
        :sys.get_state(GitHubRunners)
      end

      log = capture_log(fn -> run_store_table_unreadable(:symphony_infrastructure_runners, report) end)
      refute Enum.any?(commands(host), &(&1.type == "github_runner.stop"))
      assert log =~ "The runners a report listed were left as they are host_id=#{host} reason="
      assert [%{state: "waiting"}, %{state: "busy"}] = Runners.list_unended()
    end

    test "a look that can't read the runners starts none, though they can be read again as it places them", %{github: github} = world do
      host!("linux-1", %{"github_jobs" => 3})
      github!(github, [job(1, "queued"), job(2, "queued")])
      start!(world)
      started = Enum.map(Runners.list_unended(), & &1.id)
      assert length(started) == 2
      test = self()

      # A look that counted the runners as none waits here to place more, until the rows are back.
      holder =
        spawn(fn ->
          Placement.exclusively(fn ->
            send(test, :held)
            receive do: (:go -> :ok)
          end)
        end)

      assert_receive :held

      look_unread = fn ->
        :ok = GitHubRunners.wake()
        refute_receive :never, 200
      end

      log = capture_log(fn -> run_store_table_unreadable(:symphony_infrastructure_runners, look_unread) end)
      send(holder, :go)
      _state = :sys.get_state(GitHubRunners)
      assert log =~ "The GitHub runners could not be read"
      assert Enum.map(Runners.list_unended(), & &1.id) == started
      assert waits_by_job() == %{}
    end

    test "a look that can't read which runners took a job starts none for that job, though it can read them again as it starts", %{github: github} = world do
      host = host!("linux-1", %{"github_jobs" => 3})
      github!(github, [job(1, "queued")])
      test = self()

      # GitHub's answer about a new job's workflow run waits here, once asked for, until the rows are back.
      answer_later = fn args, opts ->
        if Enum.at(args, 1) =~ "actions/runs/77" do
          send(test, {:asked, self()})
          receive do: (:go -> :ok)
        end

        world.gh[:gh_runner].(args, opts)
      end

      start!(%{world | gh: [gh_runner: answer_later]})
      [runner] = Runners.list_unended()

      # It took job 1 and ended, and GitHub was not asked since: Symphony still has that job queued.
      github!(github, [job(1, "completed", %{"conclusion" => "success", "runner_name" => runner.id}), job(2, "queued", %{"run_id" => 77, "labels" => @macos})])
      _ok = :sys.suspend(GitHubRunners)
      report!(host, [%{"id" => runner.id, "state" => "ended", "took_job" => true, "broke" => false}])
      record!(job(2, "queued", %{"run_id" => 77, "labels" => @macos}))

      look_unread = fn ->
        :sys.resume(GitHubRunners)
        assert_receive {:asked, look}, 5_000
        look
      end

      unread = fn -> run_store_table_unreadable(:symphony_infrastructure_runners, look_unread) end
      capture_log(fn -> send(self(), {:look, unread.()}) end)
      assert_received {:look, look}
      send(look, :go)
      _state = :sys.get_state(GitHubRunners)
      assert Runners.list_unended() == []
    end

    test "a look that can't read the runners takes none of them for ended, and frees no place", %{github: github} = world do
      host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      before = :sys.get_state(GitHubRunners).runners
      assert [_started] = before
      capture_log(fn -> run_store_table_unreadable(:symphony_infrastructure_runners, &look!/0) end)
      assert :sys.get_state(GitHubRunners).runners == before
    end

    test "every VM that could have taken it is named, with why it did not" do
      full = host!("linux-1", %{"places" => 1, "tickets" => 1, "github_jobs" => 1, "kept_for_github" => 0})
      :ok = Runners.start(full, @repository, @linux, DateTime.utc_now())
      # Set to three places, and its memory beside a site holds one: a job has it.
      lowered = host!("linux-2", %{"place_reserve_mb" => 4096}, %{machine: %{"ram_gb" => 10}})
      SavedEnvironments.save!("shop", "production", %{host_id: lowered, services: %{"site" => %{"memory_mb" => 4096}}})
      :ok = Runners.start(lowered, @repository, @linux, DateTime.utc_now())
      host!("linux-3", %{}, %{memory_available_mb: 1024})
      host!("linux-4", %{}, %{github_runner: %{"problem" => "Sysbox is not installed."}})
      host!("linux-5", %{"github_jobs" => 0, "kept_for_github" => 0})

      assert {:no_room, why, causes} = Placement.place_github_job(:linux)

      for sentence <- [
            "linux-1 is full.",
            "linux-2 is full (set to 3 at once, 1 fits: 10240 MB reported, 4352 MB promised to its sites and their connector, 0 MB kept free, 4096 MB guaranteed to each).",
            "linux-3 has 1 GB of memory free and a job needs 2.",
            "linux-4: Sysbox is not installed."
          ],
          do: assert(why =~ sentence)

      refute why =~ "linux-5"
      assert length(causes) == 4
    end

    test "a runner's start is logged, and why a job waits once per change of it, not at each look or as its VM's free memory moves", %{github: github} = world do
      host = host!("linux-1", %{}, %{memory_available_mb: 1024})
      github!(github, [job(1, "queued")])
      log = capture_log(fn -> start!(world) end)
      assert log =~ ~s(A GitHub job waits for a runner github_job_id=1 job="test 1" repository=web reason="linux-1 has 1 GB of memory free and a job needs 2.")
      refute log =~ "A GitHub runner started"

      report!(host, [], %{memory_available_mb: 512})
      refute capture_log(fn -> look!() end) =~ "A GitHub job waits"
      assert waits_by_job() == %{1 => "linux-1 has 0.5 GB of memory free and a job needs 2."}

      # Its cause changes: said again, at the first look after the report, which the server's own timer may make.
      log =
        capture_log(fn ->
          report!(host, [], %{github_runner: %{"problem" => "Sysbox is not installed."}})
          look!()
        end)

      assert log =~ ~s(reason="linux-1: Sysbox is not installed.")

      log =
        capture_log(fn ->
          report!(host, [])
          look!()
        end)

      assert [%{id: runner}] = Runners.list_unended()
      assert log =~ "A GitHub runner started runner_id=#{runner} host_id=#{host} repository=acme/web labels=#{Enum.join(@linux, ",")}"
      refute log =~ "A GitHub job waits"
      assert waits_by_job() == %{}
    end

    test "a VM with too little memory says how much" do
      host = host!("linux-1")
      report!(host, [], %{memory_available_mb: 1024})
      assert Placement.place_github_job(:linux) == {:no_room, "linux-1 has 1 GB of memory free and a job needs 2.", [{:low_memory, host}]}
    end
  end

  describe "a macOS job" do
    test "goes to a Mac that says it runs them; a silent, draining or older one, or one of another processor, takes none" do
      place = &Placement.place_github_job(:macos, Keyword.merge([repository_id: "web"], &1))
      assert place.([]) == {:error, "No Mac takes GitHub jobs."}
      assert place.(architecture: "arm64") == {:error, "No Mac on arm64 takes GitHub jobs."}

      # An agent older than job VMs says nothing of them: its Mac takes none.
      older = mac!("old-mac", %{github_runner: nil})
      refute Placement.takes_github_jobs?(host_row(older))
      assert Placement.github_job_kinds(Infrastructure.list_hosts()) == []
      assert place.([]) == {:error, "No Mac takes GitHub jobs."}

      # One that can't make job VMs says why.
      mac = mac!("tony-mac", %{github_runner: %{"problem" => "Tart is not installed."}})
      assert Placement.takes_github_jobs?(host_row(mac))
      assert Placement.github_job_kinds(Infrastructure.list_hosts()) == [:macos]
      assert place.([]) == {:error, "tony-mac: Tart is not installed."}

      mac_report!(mac, [])
      assert place.([]) == {:ok, mac}
      assert place.(architecture: "arm64") == {:ok, mac}
      assert place.(architecture: "x64") == {:error, "No Mac on x64 takes GitHub jobs."}

      # Silent for six of its agent's passes, it takes none until it reports again.
      ago!(Host, mac, :last_reported_at, 181)
      assert place.([]) == {:error, "No Mac takes GitHub jobs."}
      mac_report!(mac, [])
      assert place.([]) == {:ok, mac}

      # Nor while it drains.
      {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(Host, mac, %{stopped_by: "person"}, DateTime.utc_now()), do: {:ok, row, []}) end)
      assert place.([]) == {:error, "No Mac takes GitHub jobs."}

      # Of several, each that could have says why it does not: one that updates its agent, one that can't make job VMs.
      %{agent_update: nil} = host_row(mac)
      in_flight = %{"to" => "b", "from" => "a", "attempts" => 1, "sent_at" => DateTime.to_iso8601(DateTime.utc_now())}
      {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(Host, mac, %{stopped_by: nil, agent_update: in_flight}, DateTime.utc_now()), do: {:ok, row, []}) end)
      other = mac!("other-mac", %{github_runner: %{"problem" => "Tart is not installed."}})
      assert place.([]) == {:error, "tony-mac is updating its agent. other-mac: Tart is not installed."}
      {:ok, _row, []} = Store.write(fn -> {:ok, Store.delete(Host, other), []} end)
      {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(Host, mac, %{stopped_by: "person", agent_update: nil}, DateTime.utc_now()), do: {:ok, row, []}) end)

      # Linux VMs and Macs are offered side by side.
      host!("linux-1")
      assert Placement.github_job_kinds(Infrastructure.list_hosts()) == [:linux, :macos]
    end

    test "a Mac's report keeps where its network fence stands; a state the app does not know is dropped" do
      fence = %{"state" => "ready_to_install", "source" => "/Users/tony/vms/softnet/0.26.0/softnet", "version" => "0.26.0", "sha256" => String.duplicate("2", 64)}
      mac = mac!("tony-mac", %{job_vm_fence: fence})
      assert host_row(mac).last_report["job_vm_fence"] == fence

      mac_report!(mac, [], %{job_vm_fence: %{"state" => "failed", "version" => "0.26.0", "problem" => "No network.", "source" => 7}})
      assert host_row(mac).last_report["job_vm_fence"] == %{"state" => "failed", "version" => "0.26.0", "problem" => "No network."}

      mac_report!(mac, [], %{job_vm_fence: %{"state" => "melted"}})
      refute Map.has_key?(host_row(mac).last_report, "job_vm_fence")
      mac_report!(mac, [])
      refute Map.has_key?(host_row(mac).last_report, "job_vm_fence")
    end

    test "a Mac holds one job VM at a time, of as many jobs as it has slots; of two Macs, the free one takes another repository's" do
      place = &Placement.place_github_job(:macos, repository_id: &1)
      mac = mac!("tony-mac")
      :ok = Runners.start(mac, @repository, @macos, DateTime.utc_now())

      assert place.("api") == {:waits_for_mac, "tony-mac's job VM runs the jobs of acme/web, and a Mac holds one job VM at a time."}
      assert place.("web") == {:error, "tony-mac's job VM runs as many jobs as it takes at once."}

      slots!(mac, 2)
      assert place.("web") == {:ok, mac}

      other = mac!("lab-mac")
      assert place.("api") == {:ok, other}

      # Once its runner ended, no runner holds the first Mac's job VM: any repository's job may go there. The Mac takes
      # the start, which waits for the ended runner's removal and has the idle job VM deleted for the new one.
      [runner] = Runners.list_unended()
      :ok = Runners.declined(runner.id, "No room.", DateTime.utc_now())
      :ok = Runners.start(other, @api, @macos, DateTime.utc_now())
      assert place.("api") == {:ok, mac}
    end

    test "a Mac keeps the job VM of its runners' repository, and after them while a job of the repository's own code goes on" do
      mac = mac!("tony-mac")
      assert kept_job_vms(mac) == []

      :ok = Runners.start(mac, @repository, @macos, DateTime.utc_now())
      assert kept_job_vms(mac) == ["web"]

      # Its last runner ended and no job of the repository waits: the job VM goes.
      [runner] = Runners.list_unended()
      :ok = Runners.declined(runner.id, "No room.", DateTime.utc_now())
      assert kept_job_vms(mac) == []

      # A job whose code is not read yet, a Linux job, and another repository's keep none.
      record!(job(1, "queued", %{"labels" => @macos}))
      record!(job(2, "queued", %{"labels" => @linux}))
      :ok = 3 |> job("queued", %{"labels" => @macos}) |> Jobs.read() |> Jobs.record("api")
      head!(2, "acme/web")
      head!(3, "acme/api")
      assert kept_job_vms(mac) == []

      # A fork's keeps none: it gets no runner here.
      head!(1, "stranger/web")
      assert kept_job_vms(mac) == []

      # A macOS job of the repository's own code that waits keeps it, and so does one that runs; an ended one does not.
      head!(1, "acme/web")
      assert kept_job_vms(mac) == ["web"]
      record!(job(1, "in_progress", %{"labels" => @macos}))
      assert kept_job_vms(mac) == ["web"]
      record!(job(1, "completed", %{"labels" => @macos, "conclusion" => "success"}))
      assert kept_job_vms(mac) == []

      # Another Mac, which ran none of them, keeps none.
      assert kept_job_vms(mac!("lab-mac")) == []
    end

    test "a Mac is told which job VM it keeps the moment that changes, and not again while it stays", %{github: github} = world do
      mac = mac!("tony-mac")
      kept = fn -> for %{type: "job_vm.keep", repositories: repositories} <- commands(mac), do: repositories end
      github!(github, [job(1, "queued", %{"labels" => @macos})])
      start!(world)
      [runner] = Runners.list_unended()
      # Told once as its runner starts: the look before had no Mac to tell.
      assert kept.() == [["web"]]
      look!()
      assert kept.() == [["web"]]

      # Its runner ended and GitHub says the job is over: it is told at that look that it keeps none.
      mac_report!(mac, [%{"id" => runner.id, "state" => "running"}])
      record!(job(1, "completed", %{"labels" => @macos, "conclusion" => "cancelled"}))
      mac_report!(mac, [%{"id" => runner.id, "state" => "ended"}])
      look!()
      assert kept.() == [["web"], []]
      look!()
      assert kept.() == [["web"], []]
    end

    test "a Mac is told to drop no job VM while the runners, their jobs or the hosts can't be read", %{github: github} = world do
      mac = mac!("tony-mac")
      github!(github, [job(1, "queued", %{"labels" => @macos})])
      start!(world)
      look!()
      process = Process.whereis(GitHubRunners)
      kept = fn -> for %{type: "job_vm.keep", repositories: repositories} <- commands(mac), do: repositories end
      assert kept.() == [["web"]]

      for table <- ~w(symphony_infrastructure_runners symphony_infrastructure_github_jobs symphony_infrastructure_hosts)a do
        capture_log(fn -> run_store_table_unreadable(table, &look!/0) end)
        assert kept.() == [["web"]], "#{table}"
      end

      # No look crashed on it, and the next one has nothing new to say.
      look!()
      assert Process.whereis(GitHubRunners) == process
      assert kept.() == [["web"]]
    end

    test "while the jobs can't be read no macOS job is placed: whose idle job VM a Mac keeps is not known" do
      keeps_webs_idle_job_vm!(mac!("tony-mac"))
      place = fn -> Placement.place_github_job(:macos, repository_id: "api") end
      unread = fn -> run_store_table_unreadable(:symphony_infrastructure_github_jobs, place) end
      log = capture_log(fn -> send(self(), {:placed, unread.()}) end)
      assert_received {:placed, {:error, "Symphony could not read its GitHub runners."}}
      assert log =~ "The GitHub jobs could not be read reason="
    end

    test "of two Macs with room, the one that holds the repository's job VM takes its next job" do
      first = mac!("a-mac")
      second = mac!("b-mac")
      for mac <- [first, second], do: slots!(mac, 2)
      assert Placement.place_github_job(:macos, repository_id: "web") == {:ok, first}

      :ok = Runners.start(second, @repository, @macos, DateTime.utc_now())
      assert Placement.place_github_job(:macos, repository_id: "web") == {:ok, second}
      assert Placement.place_github_job(:macos, repository_id: "api") == {:ok, first}
    end

    # The Mac's runner ended, and it keeps web's job VM for the job of web that waits.
    defp keeps_webs_idle_job_vm!(mac) do
      :ok = Runners.start(mac, @repository, @macos, DateTime.utc_now())
      [runner] = Runners.list_unended()
      :ok = Runners.declined(runner.id, "No room.", DateTime.utc_now())
      record!(job(1, "queued", %{"labels" => @macos}))
      head!(1, "acme/web")
      assert Runners.list_unended() == []
      assert kept_job_vms(mac) == ["web"]
    end

    test "of two Macs with no runner, the one that keeps the repository's idle job VM takes its next job" do
      first = mac!("a-mac")
      second = mac!("b-mac")
      keeps_webs_idle_job_vm!(second)
      assert kept_job_vms(first) == []
      assert Placement.place_github_job(:macos, repository_id: "web") == {:ok, second}
      assert Placement.place_github_job(:macos, repository_id: "api") == {:ok, first}
    end

    test "another repository's job goes to the Mac that keeps no job VM; alone, the Mac that keeps one takes it" do
      first = mac!("a-mac")
      second = mac!("b-mac")
      keeps_webs_idle_job_vm!(first)
      assert Placement.place_github_job(:macos, repository_id: "web") == {:ok, first}
      assert Placement.place_github_job(:macos, repository_id: "api") == {:ok, second}

      # The start there has the Mac delete web's idle job VM and make api's.
      {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(Host, second, %{stopped_by: "person"}, DateTime.utc_now()), do: {:ok, row, []}) end)
      assert Placement.place_github_job(:macos, repository_id: "api") == {:ok, first}
    end

    test "is run by a ready Mac's own agent, which reports its runner as a VM's does", %{github: github} = world do
      mac = mac!("tony-mac")
      linux = host!("linux-1")
      queued = job(1, "queued", %{"labels" => @macos})
      github!(github, [queued])
      start!(world)

      # The runner is the Mac's, and its start goes to the Mac's own stream.
      assert [%{state: "starting", host_id: ^mac, repository_id: "web", labels: @macos} = runner] = Runners.list_unended()
      runner_id = runner.id
      start = %{type: "github_runner.start", host_id: mac, runner_id: runner_id, repository: "web"}
      assert [^start, %{type: "job_vm.keep", repositories: ["web"]}] = for(command <- commands(mac), do: Map.delete(command, :id))
      refute Enum.any?(commands(linux), &(&1.type == "github_runner.start"))

      # The Mac's agent gets the runner's configuration; another host's agent gets none.
      configured!(world, mac, runner)
      assert registered(github) == [runner_id]
      assert Runners.configuration(linux, runner_id, world.gh) == {:error, :not_found}

      # Its reports move the runner: waiting, busy with the job GitHub gave it, ended.
      mac_report!(mac, [%{"id" => runner_id, "state" => "running"}])
      look!()
      assert [%{state: "waiting"}] = Runners.list_unended()

      in_progress = Map.merge(queued, %{"status" => "in_progress", "runner_name" => runner_id})
      github!(github, [in_progress])
      record!(in_progress)
      look!()
      assert [%{state: "busy", github_job_id: 1, host_id: ^mac}] = Runners.list_unended()

      completed = Map.merge(in_progress, %{"status" => "completed", "conclusion" => "success"})
      github!(github, [completed])
      record!(completed)
      mac_report!(mac, [%{"id" => runner_id, "state" => "ended", "took_job" => true, "broke" => false, "why" => "Its job ended."}])
      look!()
      assert Runners.list_unended() == []
      assert %{state: "ended", lost: false, github_job_id: 1, ended_why: "Its job ended."} = row(runner)
    end

    test "of another repository waits while the Mac's job VM is the first's, and starts once its runners ended", %{github: github} = world do
      mac = mac!("tony-mac")
      web = job(1, "queued", %{"labels" => @macos})
      api = job(2, "queued", %{"labels" => @macos, "repo" => "acme/api", "run_id" => 20})
      github!(github, [web, api])
      start!(world, fn -> [@repository, @api] end)

      assert [%{repository_id: "web", host_id: ^mac} = runner] = Runners.list_unended()
      assert waits_by_job() == %{2 => "tony-mac's job VM runs the jobs of acme/web, and a Mac holds one job VM at a time."}

      # The first repository's job ends, and with it its runner: the Mac's job VM goes, and the second's starts.
      mac_report!(mac, [%{"id" => runner.id, "state" => "running"}])
      completed = Map.merge(web, %{"status" => "completed", "conclusion" => "success", "runner_name" => runner.id})
      github!(github, [completed, api])
      record!(completed)
      mac_report!(mac, [%{"id" => runner.id, "state" => "ended", "took_job" => true, "broke" => false}])
      look!()

      assert [%{repository_id: "api", github: "acme/api", host_id: ^mac}] = Runners.list_unended()
      assert waits_by_job() == %{}
      assert [%{repository: "web"}, %{repository: "api"}] = Enum.filter(commands(mac), &(&1.type == "github_runner.start"))
    end

    test "of a repository whose job VM has two slots: two run at once, and a third waits", %{github: github} = world do
      mac = mac!("tony-mac")
      slots!(mac, 2)
      github!(github, for(id <- 1..3, do: job(id, "queued", %{"labels" => @macos})))
      start!(world)

      assert [%{host_id: ^mac, state: "starting"}, %{host_id: ^mac, state: "starting"}] = Runners.list_unended()
      why = "2 runners are on the way for 3 jobs like this one, and GitHub picks the job. No other starts: tony-mac's job VM runs as many jobs as it takes at once."
      assert waits_by_job() == %{1 => why, 2 => why, 3 => why}
    end
  end

  describe "a Mac whose two places tickets and GitHub jobs share" do
    setup do
      mac = mac!("tony-mac", shared([]))
      slots!(mac, 2)
      queued!(["first", "second", "third"])
      %{mac: mac}
    end

    test "a repository's job VM holds one place, however many of its jobs run in it", %{github: github, mac: mac} = world do
      github!(github, for(id <- 1..2, do: job(id, "queued", %{"labels" => @macos})))
      start!(world)

      assert [%{host_id: ^mac}, %{host_id: ^mac}] = Runners.list_unended()
      assert held(mac) == %{github_job: 1}
      assert Placement.pick(ticket("first"), :macos) == {:ok, mac}

      mac_report!(mac, [], shared(["first"]))
      assert Placement.pick(ticket("second"), :macos) == {:error, {:mac_full, "tony-mac"}}
    end

    test "a job waits while tickets' VMs hold both places, and starts once one's run ended", %{github: github, mac: mac} = world do
      mac_report!(mac, [], shared(["first", "second"]))
      github!(github, [job(1, "queued", %{"labels" => @macos})])
      start!(world)

      assert waits_by_job() == %{1 => "tony-mac runs as many macOS VMs as macOS allows at once."}
      assert [%{repository_id: "web", place: []}] = GitHubRunners.waiting_for_mac()

      # The Mac's own word that it is full is not a problem of its set-up: Symphony counts its places.
      mac_report!(mac, [], ["first"] |> shared() |> Map.put(:github_runner, %{"problem" => "Two macOS VMs run.", "full" => true}))
      look!()
      assert [%{host_id: ^mac}] = Runners.list_unended()
      assert GitHubRunners.waiting_for_mac() == []
    end

    test "a place that came free has the waiting tickets decided again: a run's end in the Mac's report, a runner's end", %{github: github, mac: mac} = world do
      Process.register(self(), SymphonyElixir.Orchestrator)
      mac_report!(mac, [], shared(["first"]))
      refute_received {:"$gen_cast", :place_freed}
      mac_report!(mac, [], shared([]))
      assert_received {:"$gen_cast", :place_freed}

      github!(github, [job(1, "queued", %{"labels" => @macos})])
      start!(world)
      assert [%{id: runner}] = Runners.list_unended()
      refute_received {:"$gen_cast", :place_freed}
      github!(github, [])
      mac_report!(mac, [%{"id" => runner, "state" => "ended", "took_job" => true, "broke" => false}], shared([]))
      look!()
      assert_received {:"$gen_cast", :place_freed}
    end

    test "the last place goes to a job of a branch no ticket owns before any ticket", %{github: github, mac: mac} = world do
      waiting_jobs!(world, github, mac, "main")
      assert Placement.pick(ticket("second"), :macos) == {:error, {:mac_place_for_github, "tony-mac"}}
      assert Placement.pick_in_order(ticket("second"), [{:macos, %{}}]) == {:error, {:mac_place_for_github, "tony-mac"}}
    end

    test "the last place goes to the ticket before the job's in the queue, and not to the one after it", %{github: github, mac: mac} = world do
      waiting_jobs!(world, github, mac, "auto/SY-SECOND")
      assert Placement.pick(ticket("first"), :macos) == {:ok, mac}
      assert Placement.pick(ticket("second"), :macos) == {:error, {:mac_place_for_github, "tony-mac"}}
      assert Placement.pick(ticket("third"), :macos) == {:error, {:mac_place_for_github, "tony-mac"}}

      # Its own sandbox there gives a ticket no place before the job.
      {:ok, _event} = TicketEvents.record("web", "third", "run.dispatched", %{run_id: "third-9-1", host_id: mac, kind: "implementation"}, run_id: "third-9-1")
      assert Placement.pick(ticket("third"), :macos) == {:error, {:mac_place_for_github, "tony-mac"}}

      # With both places free a ticket leaves the job one and goes.
      mac_report!(mac, [], shared([]))
      assert Placement.pick(ticket("third"), :macos) == {:ok, mac}
    end

    test "a job leaves the last place to a waiting ticket before its own, and takes it once none waits", %{github: github, mac: mac} = world do
      mac_report!(mac, [], shared(["other"]))
      github!(github, [job(1, "queued", %{"labels" => @macos, "head_branch" => "auto/SY-SECOND"})])
      record!(job(1, "queued", %{"labels" => @macos, "head_branch" => "auto/SY-SECOND"}))
      :ok = start_waiting(world, [ticket("first"), ticket("third")])
      assert waits_by_job() == %{1 => "SY-FIRST is before it in the queue and takes tony-mac's next place."}

      :ok = GitHubRunners.tickets_wait_for_mac([Map.take(ticket("third"), [:issue_id, :identifier])])
      # Said again by the next pass, it changes nothing.
      :ok = GitHubRunners.tickets_wait_for_mac([Map.take(ticket("third"), [:issue_id, :identifier])])
      _state = :sys.get_state(GitHubRunners)
      assert [%{host_id: ^mac}] = Runners.list_unended()
      assert waits_by_job() == %{}
    end

    # A Mac whose agent takes tickets too, with a run of each of `tickets` going.
    defp shared(tickets) do
      runs = for ticket <- tickets, do: %{run_id: "#{ticket}-10-1", starting: false, runner_gone: false}
      sandboxes = Enum.map(tickets, &"web-#{&1}")
      capacity = %{host_kind: "macos", slots_total: 2, slots_used: length(runs), sandboxes: sandboxes, places_by_runs: true}
      %{capacity: capacity, runs: runs}
    end

    defp ticket(id), do: %{repo_key: "web", issue_id: id, identifier: "SY-#{String.upcase(id)}"}

    defp queued!(ids) do
      for id <- ids, do: :ok = RunStore.put_ticket_state(TicketState.new("web", id, %{issue_identifier: ticket(id).identifier, phase: "Todo"}))
    end

    # A job of `branch` that waits, as two other tickets hold both places; then one place is free.
    defp waiting_jobs!(world, github, mac, branch) do
      mac_report!(mac, [], shared(["other", "another"]))
      github!(github, [job(1, "queued", %{"labels" => @macos, "head_branch" => branch})])
      start!(world)
      assert [%{repository_id: "web"}] = GitHubRunners.waiting_for_mac()
      # The tickets are placed before the next look, which gives the job the place.
      :ok = :sys.suspend(GitHubRunners)
      mac_report!(mac, [], shared(["other"]))
    end

    defp start_waiting(world, tickets) do
      mac_ids = for %{id: id, kind: "machine"} <- Infrastructure.list_hosts(), do: id
      for id <- mac_ids, do: mac_report!(id, [], shared(["other", "another"]))
      start!(world)
      :ok = GitHubRunners.tickets_wait_for_mac(Enum.map(tickets, &Map.take(&1, [:issue_id, :identifier])))
      _state = :sys.get_state(GitHubRunners)
      for id <- mac_ids, do: mac_report!(id, [], shared(["other"]))
      look!()
    end
  end

  describe "outside code" do
    test "a fork's job gets no runner, and while one waits with the same labels no runner of that repository starts on them", %{github: github} = world do
      host!("linux-1")
      theirs = job(2, "queued", %{"run_id" => 66, "name" => "theirs", "labels" => ["self-hosted", "symphony-linux", "arm64"]})
      github!(github, [job(1, "queued"), theirs, job(3, "queued", %{"labels" => ["symphony-linux", "x64"]})])
      Agent.update(github, &put_in(&1, [:heads, 66], {"stranger/web", ".github/workflows/ci.yml"}))
      start!(world)

      # Only the job whose runner would not have each of the fork's job's labels: one on x64. Job 1's could be on arm64.
      assert [%{labels: ["symphony-linux", "x64"]}] = Runners.list_unended()
      waits = waits_by_job()
      assert waits[2] == "It runs the code of stranger/web, not of this repository: cancel it on GitHub."
      assert waits[1] == "Waits for theirs, which asks for the same runner: It runs the code of stranger/web, not of this repository: cancel it on GitHub."

      record!(job(2, "completed", %{"conclusion" => "cancelled"}))
      look!()
      assert length(Runners.list_unended()) == 2
    end

    test "a fork job queued while a runner waits unregisters that runner", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued"), job(3, "queued")])
      start!(world)
      [waiting, starting] = Runners.list_unended()
      configured!(world, host, waiting)
      configured!(world, host, starting)
      report!(host, [%{"id" => waiting.id, "state" => "running"}])
      assert [%{state: "waiting"}, %{state: "starting"}] = Runners.list_unended()

      # What GitHub answers is set before the fork's job is recorded: the look the report brought may still be to come,
      # and reads whose code that job runs as soon as it is.
      Agent.update(github, &put_in(&1, [:heads, 66], {"stranger/web", ".github/workflows/ci.yml"}))
      fail!(github, "actions/runs/66", "gh: Server Error (HTTP 500)")
      %{github_runner_id: registration} = row(waiting)
      fail!(github, "actions/runners/#{registration}", "gh: Server Error (HTTP 502)")

      # A fork's job asks for the same runner. Until its code is read it may be anyone's: no runner waits for it either.
      log =
        capture_log(fn ->
          github!(github, [job(1, "queued"), job(3, "queued"), job(2, "queued", %{"run_id" => 66, "name" => "theirs"})])
          record!(job(2, "queued", %{"run_id" => 66, "name" => "theirs"}))
          look!()
        end)

      assert log =~ "A GitHub runner's registration could not be removed runner_id=#{waiting.id}"
      assert %{last_error: "Its registration could not be removed: GitHub answered: gh: Server Error (HTTP 502)"} = row(waiting)
      assert registered(github) == [waiting.id]
      assert %{state: "ended", lost: false, ended_why: "Symphony has not read whose code it runs yet."} = row(starting)

      # One GitHub has just given a job keeps it.
      fail!(github, "actions/runners/#{registration}", "gh: is currently running a job (HTTP 422)")
      look!()
      refute Enum.any?(commands(host), &match?(%{type: "github_runner.stop", runner_id: id} when id == waiting.id, &1))

      unfail!(github)
      look!()
      assert registered(github) == []
      assert %{state: "waiting", github_runner_id: nil} = row(waiting)
      assert Enum.any?(commands(host), &match?(%{type: "github_runner.stop", runner_id: id} when id == waiting.id, &1))
      assert waits_by_job()[2] == "It runs the code of stranger/web, not of this repository: cancel it on GitHub."
      assert [%{id: id}] = Runners.list_unended()
      assert id == waiting.id
    end

    test "a runner GitHub gave a fork's job is stopped, and the job is not run again", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      configured!(world, host, runner)
      report!(host, [%{"id" => runner.id, "state" => "running"}])
      # The look the report woke ends first: it would say the stop before the log is captured.
      _state = :sys.get_state(GitHubRunners)

      # GitHub gave the runner a fork's job before Symphony heard of it.
      theirs = job(2, "in_progress", %{"run_id" => 66, "name" => "theirs", "runner_name" => runner.id})
      github!(github, [job(1, "queued"), theirs])
      Agent.update(github, &put_in(&1, [:heads, 66], {"stranger/web", ".github/workflows/ci.yml"}))
      record!(theirs)
      log = capture_log(fn -> look!() end)

      assert log =~ "Stopped a GitHub runner that runs another repository's code runner_id=#{runner.id} github_job_id=2 head=stranger/web"
      assert %{state: "busy", github_job_id: 2} = row(runner)
      # The stop says the runner ran code that is not the repository's: a Mac gives that job VM no new runner.
      stops = fn -> for %{type: "github_runner.stop"} = command <- commands(host), do: Map.delete(command, :id) end
      assert stops.() == [%{type: "github_runner.stop", host_id: host, runner_id: runner.id, untrusted: true}]
      assert %{head_repository: "stranger/web", rerun: "outside_code"} = Enum.find(Jobs.list(), &(&1.github_job_id == 2))
      # Said once; the stop goes again at the next look, as one taken may have been lost.
      for %{id: id} <- commands(host), do: {:ok, _taken} = CommandStream.ack(host, id)
      assert capture_log(fn -> look!() end) == ""
      assert stops.() == [%{type: "github_runner.stop", host_id: host, runner_id: runner.id, untrusted: true}]

      # Its VM ends it as broken, and GitHub calls the job failed: it is not run again, and its registration goes.
      report!(host, [%{"id" => runner.id, "state" => "ended", "broke" => true, "why" => "Stopped."}])
      record!(Map.merge(theirs, %{"status" => "completed", "conclusion" => "failure"}))
      look!()
      refute Enum.any?(calls(github), &("repos/acme/web/actions/jobs/2/rerun" in &1))
      assert registered(github) == []

      # One whose code is not read yet, or of a repository Symphony no longer has, is left running.
      refute Demand.runs_outside_code?(%{head_repository: nil, repository_id: "web"}, %{"web" => "acme/web"})
      refute Demand.runs_outside_code?(%{head_repository: "stranger/web", repository_id: "web"}, %{})
    end

    test "with two slots, the runner that waits beside the one GitHub gave a fork's job is taken from GitHub before the untrusted stop", %{github: github} = world do
      mac = mac!("tony-mac")
      slots!(mac, 2)
      linux = host!("linux-1")
      own = [job(1, "queued", %{"labels" => @macos}), job(2, "queued", %{"labels" => @macos}), job(4, "queued")]
      github!(github, own)
      start!(world)
      assert [taken, beside] = Enum.filter(Runners.list_unended(), &(&1.host_id == mac))
      assert [elsewhere] = Enum.filter(Runners.list_unended(), &(&1.host_id == linux))
      for runner <- [taken, beside], do: configured!(world, mac, runner)
      configured!(world, linux, elsewhere)
      mac_report!(mac, for(runner <- [taken, beside], do: %{"id" => runner.id, "state" => "running"}))
      report!(linux, [%{"id" => elsewhere.id, "state" => "running"}])
      look!()
      assert Enum.map(Runners.list_unended(), & &1.state) == ["waiting", "waiting", "waiting"]
      for host <- [mac, linux], %{id: id} <- commands(host), do: {:ok, _taken} = CommandStream.ack(host, id)
      stops = fn host -> for %{type: "github_runner.stop"} = command <- commands(host), do: Map.delete(command, :id) end

      # GitHub gave one of the Mac's two runners a fork's job before Symphony heard of it.
      theirs = job(3, "in_progress", %{"run_id" => 66, "name" => "theirs", "labels" => @macos, "runner_name" => taken.id})
      github!(github, own ++ [theirs])
      Agent.update(github, &put_in(&1, [:heads, 66], {"stranger/web", ".github/workflows/ci.yml"}))
      record!(theirs)
      look!()

      # The runner beside it goes first, registration and all: GitHub can hand it nothing in that job VM. Then the stop
      # that has the Mac distrust the job VM. The repository's runner on another host stays.
      assert stops.(mac) == [
               %{type: "github_runner.stop", host_id: mac, runner_id: beside.id},
               %{type: "github_runner.stop", host_id: mac, runner_id: taken.id, untrusted: true}
             ]

      assert %{state: "waiting", github_runner_id: nil} = row(beside)
      assert registered(github) == [elsewhere.id]
      assert stops.(linux) == []
      assert %{state: "waiting", github_runner_id: registration} = row(elsewhere)
      assert is_integer(registration)

      # A runner started after that waits for the Mac's next job VM: it is left alone while the first still ends.
      for %{id: id} <- commands(mac), do: {:ok, _taken} = CommandStream.ack(mac, id)
      mac_report!(mac, [%{"id" => taken.id, "state" => "running"}, %{"id" => beside.id, "state" => "ended", "why" => "Stopped."}])
      look!()
      assert [later] = Enum.filter(Runners.list_unended(), &(&1.host_id == mac and &1.state == "starting"))
      for %{id: id} <- commands(mac), do: {:ok, _taken} = CommandStream.ack(mac, id)
      look!()
      assert stops.(mac) == [%{type: "github_runner.stop", host_id: mac, runner_id: taken.id, untrusted: true}]
      assert %{state: "starting"} = row(later)
    end

    test "a runner still starting beside the one GitHub gave a fork's job ends with why, and one GitHub does not let go keeps its registration", %{github: github} = world do
      mac = mac!("tony-mac")
      slots!(mac, 3)
      github!(github, for(id <- 1..3, do: job(id, "queued", %{"labels" => @macos})))
      start!(world)
      [taken, waiting, starting] = Runners.list_unended()
      for runner <- [taken, waiting], do: configured!(world, mac, runner)
      mac_report!(mac, for(runner <- [taken, waiting], do: %{"id" => runner.id, "state" => "running"}))
      look!()
      %{github_runner_id: registration} = row(waiting)
      fail!(github, "actions/runners/#{registration}", "gh: is currently running a job (HTTP 422)")

      theirs = job(9, "in_progress", %{"run_id" => 66, "name" => "theirs", "labels" => @macos, "runner_name" => taken.id})
      github!(github, for(id <- 1..3, do: job(id, "queued", %{"labels" => @macos})) ++ [theirs])
      Agent.update(github, &put_in(&1, [:heads, 66], {"stranger/web", ".github/workflows/ci.yml"}))
      record!(theirs)
      capture_log(fn -> look!() end)

      assert %{state: "ended", lost: false, ended_why: "A runner beside it ran the code of stranger/web, not of this repository."} = row(starting)
      # GitHub has just given it a job: it keeps it, and no stop goes to it.
      assert %{state: "waiting", github_runner_id: ^registration} = row(waiting)
      refute Enum.any?(commands(mac), &match?(%{type: "github_runner.stop", runner_id: id} when id == waiting.id, &1))
      assert Enum.any?(commands(mac), &match?(%{type: "github_runner.stop", runner_id: id, untrusted: true} when id == taken.id, &1))
    end

    test "a fork's job that asks for fewer labels, or only self-hosted, unregisters a runner that has them all", %{github: github} = world do
      host = host!("linux-1")
      labels = ["self-hosted", "symphony-linux", "x64"]
      github!(github, [job(1, "queued", %{"labels" => labels})])
      start!(world)
      [waiting] = Runners.list_unended()
      configured!(world, host, waiting)
      report!(host, [%{"id" => waiting.id, "state" => "running"}])

      fork = job(2, "queued", %{"run_id" => 66, "name" => "theirs", "labels" => ["self-hosted"]})
      github!(github, [job(1, "queued", %{"labels" => labels}), fork])
      Agent.update(github, &put_in(&1, [:heads, 66], {"stranger/web", ".github/workflows/ci.yml"}))
      record!(fork)
      look!()

      assert registered(github) == []
      assert Enum.any?(commands(host), &match?(%{type: "github_runner.stop", runner_id: id} when id == waiting.id, &1))
      # No runner starts for the repository's own job while the fork's waits, and the fork's asks for none of
      # Symphony's.
      assert [%{id: id}] = Runners.list_unended()
      assert id == waiting.id
      waits = waits_by_job()
      assert waits[1] == "Waits for theirs, which asks for the same runner: It runs the code of stranger/web, not of this repository: cancel it on GitHub."
      refute Map.has_key?(waits, 2)
      assert Demand.missing(Jobs.list("queued"), [], %{"web" => "acme/web"}) == []
    end

    test "while the rows can't be read, a fork's job unregisters the free runners GitHub lists", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [waiting] = Runners.list_unended()
      configured!(world, host, waiting)
      report!(host, [%{"id" => waiting.id, "state" => "running"}])
      # A registration that is not Symphony's stays.
      Agent.update(github, &%{&1 | registered: Map.put(&1.registered, 5, "the-own-runner"), registered_labels: Map.put(&1.registered_labels, 5, ["symphony-linux"])})

      fork = job(2, "queued", %{"run_id" => 66, "name" => "theirs", "labels" => ["symphony-linux"]})
      github!(github, [job(1, "queued"), fork])
      Agent.update(github, &put_in(&1, [:heads, 66], {"stranger/web", ".github/workflows/ci.yml"}))
      record!(fork)
      log = capture_log(fn -> run_store_table_unreadable(:symphony_infrastructure_runners, &look!/0) end)

      assert registered(github) == ["the-own-runner"]
      assert log =~ "The GitHub runners could not be read reason="
      assert log =~ "Removed the registrations GitHub lists as free repository=acme/web"

      # What GitHub does not answer, or refuses, is said with why; a repository Symphony no longer has is not asked
      # about.
      withdraw = fn repository -> :ok = Runners.withdraw_free_runners(repository, ["self-hosted"], "theirs", DateTime.utc_now(), world.gh) end
      Agent.update(github, &%{&1 | registered: Map.put(&1.registered, 6, "rnr_6"), registered_labels: Map.put(&1.registered_labels, 6, ["symphony-linux"])})
      fail!(github, "actions/runners/6", "gh: Server Error (HTTP 502)")

      log =
        capture_log(fn ->
          run_store_table_unreadable(:symphony_infrastructure_runners, fn ->
            withdraw.(@repository)
            fail!(github, "actions/runners?per_page=100", "gh: Forbidden (HTTP 403)")
            withdraw.(@repository)
            withdraw.(%{key: "gone", github: nil})
          end)
        end)

      assert log =~ "The registrations GitHub lists as free could not be removed repository=acme/web reason=GitHub answered: gh: Server Error (HTTP 502)"
      assert log =~ "The registrations GitHub lists as free could not be removed repository=acme/web reason=GitHub refused it: gh: Forbidden (HTTP 403)"
      assert log =~ "The free runners of a repository Symphony no longer has could not be withdrawn repository_id=gone"
      garbled = [gh_runner: fn _args, _opts -> {"{}", 0} end]
      assert Registration.delete_free("acme/web", ["self-hosted"], garbled) == {:error, :unreadable_answer}
      not_runners = [gh_runner: fn _args, _opts -> {~s([{"runners": 1}]), 0} end]
      assert Registration.delete_free("acme/web", ["self-hosted"], not_runners) == {:error, :unreadable_answer}
    end

    test "while the rows can't be read, the free runners on each page of GitHub's list are unregistered" do
      test = self()
      runner = fn id -> %{id: id, name: "rnr_#{id}", busy: false, labels: [%{name: "self-hosted"}, %{name: "symphony-linux"}]} end
      first = %{total_count: 101, runners: [runner.(1)] ++ for(id <- 3..101, do: %{runner.(id) | busy: true})}
      second = %{total_count: 101, runners: [runner.(2)]}

      # GitHub answers one page at a time: the second only to `gh api --paginate`, which slurps them into a list.
      pages = fn
        ["api", "repos/acme/web/actions/runners?per_page=100" | args], _opts ->
          if "--paginate" in args, do: {Jason.encode!([first, second]), 0}, else: {Jason.encode!(first), 0}

        ["api", "repos/acme/web/actions/runners/" <> id, "--method", "DELETE"], _opts ->
          send(test, {:deleted, id})
          {"", 0}
      end

      assert {:ok, deleted} = Registration.delete_free("acme/web", ["self-hosted"], gh_runner: pages)
      assert Enum.sort(deleted) == [1, 2]
      assert_received {:deleted, "2"}
    end

    test "a job whose code could not be read, or is a deleted fork's, gets none", %{github: github} = world do
      host!("linux-1")
      own = ["self-hosted", "symphony-linux", "x64"]
      github!(github, [job(1, "queued", %{"labels" => own}), job(2, "queued", %{"run_id" => 66, "labels" => ["symphony-linux", "arm64"]})])
      Agent.update(github, &put_in(&1, [:heads, 66], nil))
      fail!(github, "actions/runs/10", "gh: Server Error (HTTP 500)")
      log = capture_log(fn -> start!(world) end)
      assert log =~ "GitHub's workflow runs could not be read repository=acme/web"
      assert Runners.list_unended() == []
      assert waits_by_job()[1] == "Symphony has not read whose code it runs yet."
      unfail!(github)
      look!()
      assert waits_by_job()[2] == "It runs the code of deleted, not of this repository: cancel it on GitHub."
      assert [%{labels: ^own}] = Runners.list_unended()
    end

    test "a job whose head could not be kept is said with why", %{github: github} do
      record!(job(1, "queued"))
      [kept] = Jobs.list()

      gone_meanwhile = fn args, opts ->
        if Enum.any?(args, &String.ends_with?(&1, "actions/runs/10")), do: Store.write(fn -> {:ok, Store.delete(GitHubJob, kept.id), []} end)
        answer(github, args, opts)
      end

      log = capture_log(fn -> assert Jobs.read_heads(@repository, gh_runner: gone_meanwhile) == :ok end)
      assert log =~ "Whose code a GitHub job runs could not be kept github_job_id=1 reason="
    end

    test "a repository that runs an outside contributor's workflow without an approval gets no runner", %{github: github} = world do
      host!("linux-1")
      github!(github, [job(1, "queued")])
      Agent.update(github, &%{&1 | approval: "first_time_contributors"})
      start!(world)
      assert Runners.list_unended() == []
      why = ~s(Set "Require approval for all external contributors" in the repository's Actions settings on GitHub.)
      assert GitHubRunners.offer("web", "acme/web") == %{labels: ["symphony-linux"], refused: why}
      assert Map.values(GitHubRunners.waits()) == [why]
    end

    test "a private repository's forks are asked about too, and what GitHub does not say is a refusal", %{github: github, gh: gh} do
      alias SymphonyElixir.GitHubRunners.OutsideCode
      Agent.update(github, &%{&1 | private: true, approval: %{"run_workflows_from_fork_pull_requests" => false}})
      assert OutsideCode.approval("acme/web", gh) == :ok
      Agent.update(github, &%{&1 | approval: %{"run_workflows_from_fork_pull_requests" => true, "require_approval_for_fork_pr_workflows" => true}})
      assert OutsideCode.approval("acme/web", gh) == :ok
      Agent.update(github, &%{&1 | approval: %{"run_workflows_from_fork_pull_requests" => true, "require_approval_for_fork_pr_workflows" => false}})
      assert {:error, "Set \"Require approval for fork pull request workflows\"" <> _rest} = OutsideCode.approval("acme/web", gh)
      fail!(github, "", "gh: Forbidden (HTTP 403)")
      assert {:error, "GitHub refused it" <> _rest} = OutsideCode.approval("acme/web", gh)
      assert OutsideCode.approval("acme/web", gh_runner: fn _args, _opts -> {"[]", 0} end) == {:error, "GitHub did not say whether outside contributors need an approval."}
    end
  end

  describe "a VM that broke during a job" do
    test "the job is rerun once, when GitHub takes it", %{github: github} = world do
      fail!(github, "actions/jobs/1/rerun", "gh: The workflow run is already running (HTTP 403)")
      %{runner: runner} = broken!(world, job(1, "queued"))
      look!()
      assert [%{rerun: nil}] = Jobs.list()
      unfail!(github)
      look!()
      assert [%{rerun: "asked"}] = Jobs.list()
      asked = length(calls(github))
      look!()
      assert length(calls(github)) == asked

      # Its second attempt breaks too: it stays failed, and an event says so.
      record!(job(5, "completed", %{"conclusion" => "failure", "run_attempt" => 2, "runner_name" => runner.id}))
      look!()
      look!()
      refute Enum.any?(calls(github), &("repos/acme/web/actions/jobs/5/rerun" in &1))
      assert [%{payload: %{github_job_id: 5, run_attempt: 2, cause: "The job's runner broke. It was killed."}}] = not_run_again_events()
    end

    test "several jobs of one workflow run that broke are rerun by one request, once the run is over", %{github: github} = world do
      host = host!("linux-1")
      for _runner <- 1..2, do: :ok = Runners.start(host, @repository, @linux, DateTime.utc_now())
      [first, second] = runners = Runners.list_unended()
      github!(github, [job(3, "in_progress", %{"name" => "gate"})])
      for {id, runner} <- [{1, first}, {2, second}], do: record!(job(id, "completed", %{"conclusion" => "failure", "runner_name" => runner.id}))
      report!(host, for(runner <- runners, do: %{"id" => runner.id, "state" => "ended", "broke" => true, "why" => "It was killed."}))
      start!(world)
      look!()
      reruns = fn -> for args <- calls(github), path <- args, path =~ "/rerun", do: path end
      assert reruns.() == []

      github!(github, [job(3, "completed", %{"name" => "gate", "conclusion" => "failure"})])
      record!(job(3, "completed", %{"name" => "gate", "conclusion" => "failure"}))
      look!()
      look!()
      assert reruns.() == ["repos/acme/web/actions/runs/10/rerun-failed-jobs"]
      assert for(id <- [1, 2], do: Enum.find(Jobs.list(), &(&1.github_job_id == id)).rerun) == ["asked", "asked"]
    end

    test "a job whose run has a later attempt is not rerun: GitHub reruns none of an earlier one", %{github: github} = world do
      fail!(github, "actions/jobs/1/rerun", "gh: The workflow run is already running (HTTP 403)")
      broken!(world, job(1, "queued"))
      look!()
      record!(job(5, "completed", %{"name" => "test 1", "conclusion" => "success", "run_attempt" => 2}))
      asked = length(calls(github))
      look!()
      assert length(calls(github)) == asked
      assert not_run_again_events() == []
    end

    test "a rerun GitHub refuses for good is an event with its words, said once, and one it could not answer is neither", %{github: github} = world do
      fail!(github, "actions/jobs/1/rerun", "gh: Resource not accessible by integration (HTTP 403)")
      # The look a report wakes may ask before the test's own.
      log =
        capture_log(fn ->
          broken!(world, job(1, "queued"))
          look!()
        end)

      assert log =~ "[warning] GitHub refused to rerun the job github_job_id=1 repository=acme/web"
      refused = "gh: Resource not accessible by integration (HTTP 403)"
      assert [%{rerun: nil, rerun_refusal: ^refused}] = Jobs.list()

      # Said once: the next looks are asked again, quietly while GitHub says the same.
      assert capture_log(fn -> look!() end) == ""
      assert [%{payload: payload}] = not_run_again_events()
      assert payload == %{github_job_id: 1, repository_id: "web", name: "test 1", http_status: 403, cause: refused}

      for unanswered <- ["gh: Bad gateway (HTTP 502)", "gh: API rate limit exceeded (HTTP 403)", "error connecting to api.github.com"] do
        fail!(github, "actions/jobs/1/rerun", unanswered)
        assert capture_log(fn -> look!() end) =~ "[warning] GitHub could not be asked to rerun the job github_job_id=1"
      end

      assert [_refusal] = not_run_again_events()
      unfail!(github)
      look!()
      assert [%{rerun: "asked", rerun_refusal: nil}] = Jobs.list()
    end

    test "a job that failed by itself is not rerun", %{github: github} = world do
      host = host!("linux-1")
      github!(github, [job(1, "queued")])
      start!(world)
      [runner] = Runners.list_unended()
      report!(host, [%{"id" => runner.id, "state" => "running"}])
      report!(host, [%{"id" => runner.id, "state" => "ended", "broke" => false}])
      record!(job(1, "completed", %{"conclusion" => "failure", "runner_name" => runner.id}))
      look!()
      refute Enum.any?(calls(github), &("repos/acme/web/actions/jobs/1/rerun" in &1))
    end

    test "a job that filled its runner's disk is rerun once, and a second attempt that fills its too is an event", %{github: github} = world do
      log = capture_log(fn -> filled!(world, job(1, "queued")) end)
      [runner] = Enum.filter(Runners.list(), &(&1.disks != nil))
      assert log =~ "lost=false reason=The job's Docker disk was full: 11.9 of 12.0 GB. docker_disk_size_gb=12.0 docker_disk_reused=true docker_disk_full=true"
      assert log =~ "docker_disk_start_gb=6.0 docker_disk_start_files=10 docker_disk_peak_gb=11.9 docker_disk_peak_files=40"
      assert %{lost: false, ended_why: "The job's Docker disk was full: 11.9 of 12.0 GB.", disks: [%{"name" => "docker", "start" => %{"used_inodes" => 10}}, %{"name" => "cache"}]} = runner
      look!()
      assert [%{rerun: "asked"}] = Jobs.list()
      assert Enum.any?(calls(github), &("repos/acme/web/actions/jobs/1/rerun" in &1))
      assert not_run_again_events() == []

      record!(job(5, "completed", %{"conclusion" => "failure", "run_attempt" => 2, "runner_name" => runner.id}))
      assert capture_log(fn -> look!() end) =~ "A GitHub job run again already failed for its runner github_job_id=5 repository=acme/web run_attempt=2"
      look!()
      refute Enum.any?(calls(github), &("repos/acme/web/actions/jobs/5/rerun" in &1))
      assert [%{payload: payload}] = not_run_again_events()
      assert payload == %{github_job_id: 5, repository_id: "web", name: "test 5", run_attempt: 2, cause: "The job's Docker disk was full: 11.9 of 12.0 GB."}
      assert %{rerun: "failed_again"} = Enum.find(Jobs.list(), &(&1.github_job_id == 5))

      # A person has that one run again, though its workflow was never read; the other stays as it is.
      :ok = Reruns.request([5])
      look!()
      assert %{rerun: "asked"} = Enum.find(Jobs.list(), &(&1.github_job_id == 5))
      assert Enum.any?(calls(github), &("repos/acme/web/actions/jobs/5/rerun" in &1))
    end

    test "a job whose process the VM's system killed for memory is rerun, and its runner says what it used", %{github: github} = world do
      kill = %{"processes" => 1, "used_mb" => 5210, "guaranteed_mb" => 2048}
      why = "The system killed a process of the job for memory: it was seen to use 5,210 MB, and 2,048 MB are guaranteed to it."
      log = capture_log(fn -> failed!(world, job(1, "queued"), %{"memory_kill" => kill}) end)
      assert log =~ "lost=false reason=#{why}"
      # A look between the runner's end and the job's starts another for the job, still queued then.
      [runner] = Enum.filter(Runners.list(), &(&1.memory_kill != nil))
      assert %{lost: false, ended_why: ^why, memory_kill: ^kill} = runner
      assert JobFailures.describe(runner) == why
      look!()
      assert [%{rerun: "asked"}] = Jobs.list()
      assert Enum.any?(calls(github), &("repos/acme/web/actions/jobs/1/rerun" in &1))
    end

    test "a release's job that filled its runner's disk asks, with the disk", %{github: github} = world do
      Agent.update(github, &put_in(&1, [:heads, 10], {"acme/web", ".github/workflows/release.yml"}))
      filled!(world, job(1, "queued"))
      look!()
      assert [%{question: question}] = Questions.open(:symphony)
      assert question == "\"test 1\" failed. The job's Docker disk was full: 11.9 of 12.0 GB. Should Symphony run it again?"
      refute Enum.any?(calls(github), &("repos/acme/web/actions/jobs/1/rerun" in &1))
    end

    test "a release's job is never rerun by itself: it asks, and the answer has it run again", %{github: github} = world do
      Agent.update(github, &put_in(&1, [:heads, 10], {"acme/web", ".github/workflows/release.yml"}))
      broken!(world, job(1, "queued"))
      look!()
      assert [%{title: "acme/web's release broke off", step: "github_job:" <> _id} = question] = Questions.open(:symphony)
      assert question.question == "\"test 1\" failed. The job's runner broke. It was killed. Should Symphony run it again?"
      look!()
      assert [_one] = Questions.open(:symphony)
      refute Enum.any?(calls(github), &("repos/acme/web/actions/jobs/1/rerun" in &1))

      assert {:ok, %{answered: true}} = DirectorMoves.decide_subject(%{question_id: question.id, picks: [%{question: question.title, answer: "1"}]})
      look!()
      assert [%{rerun: "asked"}] = Jobs.list()
    end

    test "a release's job first seen completed is read before anything is done of it", %{github: github} = world do
      Agent.update(github, &put_in(&1, [:heads, 10], {"acme/web", ".github/workflows/release.yml"}))
      fail!(github, "actions/runs/10", "gh: Server Error (HTTP 500)")
      log = capture_log(fn -> broken_unread!(world) end)
      assert log =~ "The workflow of a job whose runner broke could not be read github_job_id=1"
      assert Questions.open(:symphony) == []
      refute Enum.any?(calls(github), &("repos/acme/web/actions/jobs/1/rerun" in &1))

      unfail!(github)
      look!()
      assert [%{workflow_path: ".github/workflows/release.yml"}] = Jobs.list()
      assert [%{title: "acme/web's release broke off"}] = Questions.open(:symphony)
      refute Enum.any?(calls(github), &("repos/acme/web/actions/jobs/1/rerun" in &1))
    end

    test "a job whose workflow run GitHub no longer has is not run again, and an event says why", %{github: github} = world do
      fail!(github, "actions/runs/10", "gh: Not Found (HTTP 404)")
      log = capture_log(fn -> broken_unread!(world) end)
      assert log =~ "A GitHub job whose runner broke is not run again: its workflow run could not be read github_job_id=1"
      assert [%{rerun: "unreadable", workflow_read_failures: 1}] = Jobs.list()

      assert [%{payload: payload, summary: summary}] = not_run_again_events()
      assert payload == %{github_job_id: 1, repository_id: "web", name: "test 1", cause: "gh: Not Found (HTTP 404)"}
      assert summary == %{title: "test 1 was not run again", detail: "GitHub could not show its workflow run: gh: Not Found (HTTP 404)"}

      # Nothing is read or run of it again, and no person is asked.
      unfail!(github)
      read = length(calls(github))
      look!()
      assert length(calls(github)) == read
      assert Questions.open(:symphony) == []
      assert [_once] = not_run_again_events()
    end

    test "a job whose workflow run could not be read three times is not run again, across a restart", %{github: github} = world do
      fail!(github, "actions/runs/10", "gh: Server Error (HTTP 500)")
      # Symphony's start looks twice.
      broken_unread!(world)
      assert [%{rerun: nil, workflow_read_failures: 2}] = Jobs.list()
      assert not_run_again_events() == []

      # The failures are counted on the job: a restart of Symphony goes on from them. The event says the last one.
      :ok = stop_supervised(GitHubRunners)
      fail!(github, "actions/runs/10", {"<html>", 0})
      start!(world)
      assert [%{rerun: "unreadable", workflow_read_failures: 3}] = Jobs.list()
      assert [%{payload: %{cause: "GitHub's answer could not be read"}}] = not_run_again_events()

      unfail!(github)
      look!()
      refute Enum.any?(calls(github), &("repos/acme/web/actions/jobs/1/rerun" in &1))
      assert Questions.open(:symphony) == []
    end

    test "a job whose workflow run is read after a failure is run again", %{github: github} = world do
      fail!(github, "actions/runs/10", "gh: Server Error (HTTP 500)")
      broken_unread!(world)
      assert [%{rerun: nil, workflow_read_failures: 2}] = Jobs.list()
      unfail!(github)
      look!()
      assert [%{rerun: "asked", workflow_path: ".github/workflows/ci.yml"}] = Jobs.list()
      assert not_run_again_events() == []
    end

    test "a question about a release that can't be kept is said, and asked at the next look", %{github: github} = world do
      Agent.update(github, &put_in(&1, [:heads, 10], {"acme/web", ".github/workflows/release.yml"}))
      broken!(world, job(1, "queued"))
      {:atomic, :ok} = :mnesia.change_table_access_mode(:symphony_run_store_pause, :read_only)
      on_exit(fn -> :mnesia.change_table_access_mode(:symphony_run_store_pause, :read_write) end)
      log = capture_log(fn -> look!() end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(:symphony_run_store_pause, :read_write)
      assert log =~ "Could not ask about the release job github_job_id=1"
      look!()
      assert [_question] = Questions.open(:symphony)
    end

    test "the release of Symphony's own repository is left to the watch of its builds", %{github: github, gh: gh} = world do
      Agent.update(github, &put_in(&1, [:heads, 10], {"acme/web", ".github/workflows/release.yml"}))
      build = %{BuildInfo.current() | repo: "https://github.com/acme/web"}
      broken!(%{world | gh: gh ++ [build: build]}, job(1, "queued"))
      look!()
      assert Questions.open(:symphony) == []
    end
  end

  test "a defect in a look is said and the next one goes on", world do
    host!("linux-1")
    repositories = fn -> raise "no repositories" end
    log = capture_log(fn -> start!(world, repositories) end)
    assert log =~ "GitHub's runners could not be looked at"
    assert GitHubRunners.offer("web", "acme/web") == %{labels: ["symphony-linux"], refused: nil}
  end

  test "with no process there is nothing to say" do
    assert GitHubRunners.waits(:no_runners) == %{}
    assert GitHubRunners.offer("web", "acme/web", :no_runners) == nil
    host!("linux-1")
    assert GitHubRunners.offer("web", "acme/web", :no_runners) == %{labels: ["symphony-linux"], refused: nil}
    assert GitHubRunners.offer("web", nil) == nil
  end

  ## Helpers

  defp job(id, status, more \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "run_id" => 10,
        "run_attempt" => 1,
        "workflow_name" => "ci",
        "name" => "test #{id}",
        "html_url" => "https://github.com/acme/web/actions/runs/10/job/#{id}",
        "labels" => @linux,
        "head_branch" => "main",
        "head_sha" => "abc",
        "status" => status,
        "conclusion" => nil,
        "runner_name" => nil,
        "created_at" => "2026-12-17T10:00:0#{rem(id, 10)}Z",
        "started_at" => nil,
        "completed_at" => nil
      },
      more
    )
  end

  defp parsed(job), do: {:ok, Webhook.parse("workflow_job", %{"action" => "queued", "workflow_job" => job, "repository" => %{"full_name" => "acme/web"}}, ["workflow_job"])}

  defp record!(said), do: :ok = said |> Jobs.read() |> Jobs.record("web")

  # A Symphony that has listened for an hour: a VM silent for ten minutes is silent.
  defp start!(world, repositories \\ fn -> [@repository, %{key: "local", github: nil}] end) do
    start_supervised!({GitHubRunners, [repositories: repositories, listening_since: DateTime.add(DateTime.utc_now(), -3600)] ++ world.gh})
    look!()
  end

  # A look, and the state after it.
  defp look! do
    :ok = GitHubRunners.wake()
    _state = :sys.get_state(GitHubRunners)
    :ok
  end

  defp waits_by_job do
    ids = Map.new(Jobs.list(), &{&1.id, &1.github_job_id})
    Map.new(GitHubRunners.waits(), fn {id, why} -> {ids[id], why} end)
  end

  defp host!(name, limits \\ %{}, report \\ %{}) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.4"})
    {:ok, _host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, host.id, %{vm_limits: Map.merge(@limits, limits)}, DateTime.utc_now()), do: {:ok, host, []}) end)
    report!(host.id, [], report)
    host.id
  end

  defp report!(host_id, runners, more \\ %{}) do
    {available, more} = Map.pop(more, :memory_available_mb, 16_000)
    capacity = %{host_kind: "linux", slots_total: 3, slots_used: 0, sandboxes: [], memory_available_mb: available}
    digest = String.duplicate("a", 64)

    base = %{
      status: "live",
      services: %{},
      machine: %{},
      capacity: capacity,
      agent_digest: digest,
      agent_arch: "amd64",
      github_runner: %{"ready" => true},
      github_runners: runners
    }

    {:ok, _host} = Infrastructure.report_host(host_id, Map.merge(base, more))
  end

  # A Mac paired by a person: its own agent runs GitHub's macOS jobs in a job VM, and reports their runners.
  defp mac!(name, report \\ %{}) do
    now = DateTime.utc_now()
    fields = %{name: name, kind: "machine", provider_account_id: "pac_owned", created_by: "person", enrolled_at: DateTime.to_iso8601(now)}
    mac = Entity.new(Host, fields, now)
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Host, mac), []} end)
    mac_report!(mac.id, [], report)
    mac.id
  end

  defp mac_report!(mac_id, runners, more \\ %{}) do
    agent = %{agent_arch: "darwin-arm64", github_runner: %{"ready" => true}, github_runners: runners}
    base = Map.merge(%{status: "live", services: %{}, machine: %{vcpu: 12, ram_gb: 32}}, agent)
    {:ok, _mac} = Infrastructure.report_host(mac_id, Map.merge(base, more))
  end

  defp kept_job_vms(mac_id) do
    {:ok, %{^mac_id => repositories}} = Runners.fetch_kept_job_vms([mac_id])
    repositories
  end

  defp host_row(id), do: Store.read(fn -> Store.get(Host, id) end)

  # Whose code job `github_job_id` runs, as a read of its workflow run found it.
  defp head!(github_job_id, head) do
    %{id: id} = Enum.find(Jobs.list(), &(&1.github_job_id == github_job_id))
    {:ok, _job, []} = Store.write(fn -> with({:ok, row} <- Store.update(GitHubJob, id, %{head_repository: head}, DateTime.utc_now()), do: {:ok, row, []}) end)
  end

  # The job VM's slots as a person set them (`Infrastructure.change_job_vm/2`, tested with the control API).
  defp slots!(mac_id, slots) do
    job_vm = %{"cpu" => 8, "memory_mb" => 6144, "slots" => slots}
    {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(Host, mac_id, %{job_vm: job_vm}, DateTime.utc_now()), do: {:ok, row, []}) end)
  end

  defp configured!(world, host_id, runner) do
    {:ok, configuration} = Runners.configuration(host_id, runner.id, world.gh)
    configuration
  end

  # A runner that ran `said` and broke, and GitHub's word that the job failed.
  defp broken!(world, said), do: failed!(world, said, %{"broke" => true, "why" => "It was killed."})

  # A runner that ended by itself, its job having filled its Docker disk, as the agent reports it
  # (`manifest.GitHubRunnerDisk` in host_agent/), and GitHub's word that the job failed.
  defp filled!(world, said) do
    size = 12_884_901_888

    use = fn used_gb, files ->
      %{"used_bytes" => round(used_gb * 1_073_741_824), "size_bytes" => size, "used_inodes" => files, "inodes" => 1000}
    end

    uses = %{"start" => use.(6, 10), "peak" => use.(11.9, 40), "end" => use.(5, 30)}
    docker = Map.merge(uses, %{"name" => "docker", "size_bytes" => size, "reused" => true, "full" => true})
    failed!(world, said, %{"disks" => [docker, %{"name" => "cache", "size_bytes" => 4_294_967_296, "made_why" => "none was kept"}]})
  end

  defp failed!(world, said, ended) do
    host = host!("linux-1")
    github!(world.github, [said])
    start!(world)
    [runner] = Runners.list_unended()
    report!(host, [%{"id" => runner.id, "state" => "running"}])
    report!(host, [Map.merge(%{"id" => runner.id, "state" => "ended"}, ended)])
    record!(Map.merge(said, %{"status" => "completed", "conclusion" => "failure", "runner_name" => runner.id}))
    github!(world.github, [])
    %{host: host, runner: runner}
  end

  # A job whose runner broke, first seen completed: its queued delivery was lost, so its workflow is read at the look.
  defp broken_unread!(world) do
    host = host!("linux-1")
    :ok = Runners.start(host, @repository, @linux, DateTime.utc_now())
    [runner] = Runners.list_unended()
    report!(host, [%{"id" => runner.id, "state" => "running"}])
    report!(host, [%{"id" => runner.id, "state" => "ended", "broke" => true, "why" => "It was killed."}])
    record!(job(1, "completed", %{"conclusion" => "failure", "runner_name" => runner.id}))
    start!(world)
  end

  defp not_run_again_events, do: Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.github_job_not_rerun"))

  defp failing_events, do: Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.github_runners_failing"))

  defp commands(host_id) do
    test = self()

    spawn_link(fn ->
      {:ok, commands} = CommandStream.connect(host_id, 0)
      send(test, {:commands, commands})
    end)

    assert_receive {:commands, commands}
    commands
  end

  defp held(host_id), do: Places.list_holders() |> Map.get(host_id, MapSet.new()) |> Enum.frequencies_by(&elem(&1, 0))

  defp row(%{id: id}), do: row(id)
  defp row(id), do: Store.read(fn -> Store.get(Runner, id) end)

  defp ago!(entity, id, field, seconds) do
    at = DateTime.utc_now() |> DateTime.add(-seconds)
    {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(entity, id, %{field => DateTime.to_iso8601(at)}, at), do: {:ok, row, []}) end)
  end

  defp table_unreadable(table, fun) do
    {:atomic, :ok} = :mnesia.delete_table(table)
    fun.()
  after
    {:atomic, :ok} = :mnesia.create_table(table, attributes: [:id, :record], disc_copies: [node()])
  end

  ## GitHub

  defp github!(github, jobs), do: Agent.update(github, &%{&1 | jobs: Map.new(jobs, fn job -> {job["id"], job} end)})
  defp fail!(github, path, output), do: Agent.update(github, &put_in(&1, [:fails, path], output))
  defp unfail!(github), do: Agent.update(github, &%{&1 | fails: %{}})
  defp registered(github), do: github |> Agent.get(& &1.registered) |> Map.values()
  defp calls(github), do: Agent.get(github, & &1.calls)

  # A repository of acme's sees its own jobs: each names its repository (`"repo"`), acme/web when it names none.
  defp answer(github, ["api", "repos/acme/" <> rest | args], _opts) do
    {repository, path} =
      case String.split(rest, "/", parts: 2) do
        [name, path] -> {"acme/" <> name, path}
        [name] -> {"acme/" <> name, ""}
      end

    Agent.get_and_update(github, fn state ->
      state = %{state | calls: [["repos/#{repository}/" <> path | args] | state.calls]}

      case state.fails[path] do
        nil -> said_of(state, repository, path, args)
        {output, status} -> {{output, status}, state}
        output -> {{output, 1}, state}
      end
    end)
  end

  defp said_of(state, repository, path, args) do
    own = for {id, job} <- state.jobs, Map.get(job, "repo", "acme/web") == repository, into: %{}, do: {id, job}
    {answer, said} = said(Map.merge(state, %{jobs: own, repository: repository}), path, args)
    {answer, said |> Map.delete(:repository) |> Map.put(:jobs, state.jobs)}
  end

  defp said(state, "", _args), do: {json(%{private: state.private}), state}
  defp said(state, "actions/permissions/fork-pr-contributor-approval", _args), do: {json(%{approval_policy: state.approval}), state}
  defp said(state, "actions/permissions/fork-pr-workflows-private-repos", _args), do: {json(state.approval), state}

  defp said(state, "actions/runs?status=" <> asked, _args) do
    [status, _page] = String.split(asked, "&")
    runs = for {_id, %{"status" => ^status, "run_id" => run}} <- state.jobs, uniq: true, do: %{id: run}
    {json(%{workflow_runs: runs}), state}
  end

  defp said(state, "actions/runs/" <> rest, _args) do
    case String.split(rest, "/") do
      [_run, "rerun-failed-jobs"] ->
        {{"", 0}, state}

      [run, _jobs] ->
        {json(%{jobs: for({_id, %{"run_id" => id} = job} <- state.jobs, id == String.to_integer(run), do: job)}), state}

      [run] ->
        case Map.get(state.heads, String.to_integer(run), {state.repository, ".github/workflows/ci.yml"}) do
          nil -> {json(%{head_repository: nil, path: nil}), state}
          {name, path} -> {json(%{head_repository: %{full_name: name}, path: path}), state}
        end
    end
  end

  defp said(state, "actions/jobs/" <> rest, _args) do
    case Integer.parse(rest) do
      {_id, "/rerun"} -> {{"", 0}, state}
      {id, ""} -> if(job = state.jobs[id], do: {json(job), state}, else: {{"gh: Not Found (HTTP 404)", 1}, state})
    end
  end

  defp said(state, "actions/runners/generate-jitconfig", args) do
    "name=" <> name = Enum.find(args, &String.starts_with?(&1, "name="))

    if name in Map.values(state.registered) do
      {{"gh: Already exists (HTTP 409)", 1}, state}
    else
      id = state.next
      labels = for "labels[]=" <> label <- args, do: label
      registered = %{state | registered: Map.put(state.registered, id, name), registered_labels: Map.put(state.registered_labels, id, labels)}
      {json(%{runner: %{id: id, name: name}, encoded_jit_config: "jit-#{id}"}), %{registered | next: id + 1}}
    end
  end

  # GitHub adds the labels of the runner's system to those it was registered with.
  # Every page, as `gh api --paginate --slurp` gives them: one here.
  defp said(state, "actions/runners?per_page=100", args) do
    runners =
      for {id, name} <- state.registered do
        %{id: id, name: name, busy: false, labels: Enum.map(Enum.uniq(state.registered_labels[id] ++ ["self-hosted", "Linux", "X64"]), &%{name: &1})}
      end

    page = %{total_count: length(runners), runners: runners}
    {json(if("--paginate" in args, do: [page], else: page)), state}
  end

  defp said(state, "actions/runners?name=" <> name, _args), do: {json(%{runners: for({id, ^name} <- state.registered, do: %{id: id, name: name})}), state}

  defp said(state, "actions/runners/" <> id, ["--method", "DELETE"]) do
    id = String.to_integer(id)
    if is_map_key(state.registered, id), do: {{"", 0}, %{state | registered: Map.delete(state.registered, id)}}, else: {{"gh: Not Found (HTTP 404)", 1}, state}
  end

  defp json(value), do: {Jason.encode!(value), 0}
end
