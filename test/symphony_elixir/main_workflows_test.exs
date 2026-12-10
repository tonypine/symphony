defmodule SymphonyElixir.MainWorkflowsTest do
  @moduledoc """
  A failed run of any workflow on `main`: one Urgent fix ticket per repo and workflow, first in the
  queue, with what an agent needs to start, the next failure of the same workflow added to it while
  it is open, a new one once it is closed, and no ticket held back while it is open.
  """

  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.{BuildInfo, MainWorkflows, TicketState}
  alias SymphonyElixir.Config.SystemSchema
  alias SymphonyElixir.TestSupport.JobLogs

  @repo "acme/symphony"
  @sha "9f54098b96666e6e233247d53fc995c3b293c4f2"
  @run_id "41086214847"
  @url "https://github.com/acme/symphony/actions/runs/41086214847"

  defmodule Fixer do
    @moduledoc false
    def create(attrs, opts), do: reply({:create, attrs, opts})
    def attach(identifier, body, _opts), do: reply({:attach, identifier, body})

    defp reply(message) do
      send(SymphonyElixir.MainWorkflowsTest.test_pid(), message)
      SymphonyElixir.MainWorkflowsTest.test_get({:main_workflows_reply, elem(message, 0)}, default(elem(message, 0)))
    end

    defp default(:create), do: {:ok, %{id: "issue-1520", identifier: "TP-1520", url: "https://linear.app/t/TP-1520"}}
    defp default(:attach), do: :ok
  end

  defmodule Tracker do
    @moduledoc false
    # The read back of a fix ticket the real filer just filed, and the comment it attaches.
    def fetch_issue_states_by_ids(ids), do: {:ok, for(id <- ids, do: %SymphonyElixir.Linear.Issue{id: id, identifier: "TP-1520", state: "Todo"})}

    def create_comment(issue_id, body) do
      send(SymphonyElixir.MainWorkflowsTest.test_pid(), {:comment, issue_id, body})
      :ok
    end
  end

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> :ok = RunStore.clear() end)
    Process.put(:main_workflows_test, self())

    to_top = fn identifier ->
      send(test_pid(), {:to_top, identifier})
      test_get(:main_workflows_to_top_reply, {:ok, %{}})
    end

    opts = [fixer: Fixer, tracker: Tracker, to_top: to_top, gh_runner: gh(), repos: {:ok, repos()}]
    opts = Keyword.put(opts, :terminal_states, ["Done", "Canceled"])
    {:ok, opts: opts}
  end

  # The test's process, from a task `delivered/2` started too, and what the test put in its dictionary.
  @doc false
  def test_pid, do: Process.get(:main_workflows_test) || List.last(Process.get(:"$callers", []))

  @doc false
  def test_get(key, default) do
    {:dictionary, dictionary} = Process.info(test_pid(), :dictionary)
    List.keyfind(dictionary, key, 0, {key, default}) |> elem(1)
  end

  defp put_fix(workflow, fix), do: :ok = RunStore.put_github_updates({:main_workflow_fixes, "symphony"}, %{workflow => fix})

  # The fix ticket kept for `repo_key`'s `workflow`, or nil.
  defp fix_of(repo_key, workflow), do: Map.get(RunStore.get_github_updates({:main_workflow_fixes, repo_key}) || %{}, workflow)

  # The fix ticket `identifier`'s record in `state`: none for nil, one whose phase is unknown for `:unknown`.
  defp put_issue(identifier, nil), do: :ok = RunStore.delete_ticket_state("id-" <> identifier)
  defp put_issue(identifier, :unknown), do: put_record(identifier, nil)
  defp put_issue(identifier, state), do: put_record(identifier, state)

  defp put_record(identifier, phase),
    do: :ok = RunStore.put_ticket_state(TicketState.new("symphony", "id-" <> identifier, %{issue_identifier: identifier, phase: phase}))

  # A config whose primary repo is Cycle, with Symphony's own repository configured beside it.
  defp repos do
    [
      %SystemSchema.Repo{name: "cycle", default: true, team: "MOT", workspace: %SystemSchema.Repo.Workspace{github: "acme/cycle"}},
      %SystemSchema.Repo{name: "symphony", team: "TP", workspace: %SystemSchema.Repo.Workspace{github: "Acme/Symphony"}}
    ]
  end

  # `gh` as GitHub answers the failed log of the run, its jobs and the commit.
  defp gh(overrides \\ %{}) do
    fn
      ["run", "view", @run_id, "--json", "jobs" | _rest], _opts ->
        Map.get(overrides, :jobs, {Jason.encode!(%{jobs: [%{name: "release gate", conclusion: "failure", steps: [%{name: "Test the update", conclusion: "failure"}]}]}), 0})

      ["run", "view", @run_id, "--log-failed" | _rest], _opts ->
        Map.get(
          overrides,
          :log,
          {"release gate\tTest the update\t2026-11-13T16:00:01.0Z ok [build]\nrelease gate\tTest the update\t2026-11-13T16:00:02.0Z 1 failed: rollback ```\nrelease gate\tTest the update\t2026-11-13T16:00:03.0Z ##[error]Process completed with exit code 1.\n",
           0}
        )

      ["api", "repos/" <> _path, "--jq", _filter], _opts ->
        Map.get(overrides, :commit, {Jason.encode!(%{message: "TP-1507 Shared Row (#914)\n\nbody", url: "https://github.com/acme/symphony/commit/9f54098", files: ["macos/Sources/A.swift", 7]}), 0})
    end
  end

  defp gh_log, do: gh().(["run", "view", @run_id, "--log-failed"], [])

  defp put_build(sha, fields),
    do: :ok = RunStore.put_github_updates({:release_build, sha}, Map.merge(%{sha: sha, repo: @repo, number: 950, state: :built}, fields))

  defp build(overrides \\ %{}) do
    Map.merge(
      %{
        sha: @sha,
        repo: @repo,
        repo_key: nil,
        url: @url,
        run_id: @run_id,
        number: 950,
        attempt: 1,
        workflow: "release",
        failure: %{job: "release gate", step: "Test the update"}
      },
      overrides
    )
  end

  test "a failed release gate files one Urgent ticket in Symphony's repository with the failure, first in the queue", %{opts: opts} do
    log = capture_log(fn -> assert MainWorkflows.failed(build(), opts) == {:filed, "TP-1520"} end)
    assert log =~ "filed TP-1520"

    assert_received {:create, attrs, create_opts}
    assert create_opts[:priority] == 1
    assert %{scope: "symphony", repo_key: "symphony", component: "main_workflow", place: :top} = attrs
    assert attrs.title == "Release gate failed on main: Test the update (v#{BuildInfo.release_version(950)} build not published)"

    for part <- [
          "was not published",
          "* Run: #{@url}\n",
          "* Commit: `9f54098b` TP-1507 Shared Row (#914) ([commit](https://github.com/acme/symphony/commit/9f54098))",
          "* Job “release gate”, step “Test the update”",
          "* First error: `1 failed: rollback '''`",
          "```text\n1 failed: rollback '''\n##[error]Process completed with exit code 1.\n```",
          "## What the commit changed\n\n* `macos/Sources/A.swift`",
          "* The step “Test the update” passes on this ticket's pull request.",
          "never skipped, loosened or removed"
        ] do
      assert attrs.description =~ part
    end

    assert fix_of("symphony", "release") ==
             %{identifier: "TP-1520", sha: @sha, job: "release gate", step: "Test the update", run_id: @run_id, number: 950, attempt: 1, red: true}
  end

  test "while that ticket is open, the next failure is added to it; once it is closed, a new one is filed", %{opts: opts} do
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), opts) end)
    assert_received {:create, _attrs, _opts}

    put_issue("TP-1520", "In Progress")
    later = build(%{sha: "1111111122222222333333334444444455555555", attempt: 2})
    log = capture_log(fn -> assert MainWorkflows.failed(later, opts) == {:attached, "TP-1520"} end)
    assert log =~ "added it to TP-1520"
    assert_received {:attach, "TP-1520", body}
    assert body =~ "failed again on `main`"
    assert body =~ "(attempt 2)"
    assert body =~ "* Commit: `11111111`"
    assert_received {:to_top, "TP-1520"}
    refute_received {:create, _attrs, _opts}

    # The same run and attempt delivered again adds nothing.
    assert MainWorkflows.failed(later, opts) == {:attached, "TP-1520"}
    refute_received {:attach, _identifier, _body}
    later = %{later | run_id: "41086214848"}

    Process.put({:main_workflows_reply, :attach}, {:error, :linear_down})
    assert capture_log(fn -> assert MainWorkflows.failed(later, opts) == {:error, :linear_down} end) =~ "Could not add"

    put_issue("TP-1520", " done ")
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(later, opts) end)
    assert_received {:create, _attrs, _opts}

    put_issue("TP-1520", nil)
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(later, opts) end)

    # A ticket whose state Linear does not say is not written on either.
    put_issue("TP-1520", :unknown)
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(later, opts) end)
  end

  test "the fix ticket it just filed is in Symphony's record at once, in Todo: the next failure is added to it, with no Linear call",
       %{opts: opts} do
    path = Workflow.workflow_file_path()
    repos = [[key: "cycle", workflow: path, team: "MOT", default: true], [key: "symphony", workflow: path, team: "TP"]]
    write_workflow_file!(path, repos: repos)

    opts =
      Keyword.merge(opts,
        fixer: SymphonyElixir.SelfHeal.Fixer,
        repo: fn _scope -> {:ok, %{team: "TP", projects: []}} end,
        scope_filter: fn _repo -> {:ok, %{}} end,
        creation: [linear: :later]
      )

    # A ticket already queued: the fix ticket is filed above it.
    :ok = RunStore.put_ticket_state(TicketState.new("symphony", "id-TP-1", %{issue_identifier: "TP-1", phase: "Todo"}))

    capture_log(fn -> send(self(), MainWorkflows.failed(build(), opts)) end)
    assert_received {:filed, identifier}

    records = RunStore.list_all_ticket_states() |> Enum.map(&TicketState.normalize/1) |> Enum.sort_by(& &1.sort_key)
    assert [%{issue_identifier: ^identifier} = record, %{issue_identifier: "TP-1"}] = records
    assert %{repo_key: "symphony", phase: "Todo", priority: 1} = record
    assert TicketState.linear_behind?(record)

    # Reused, it is moved to the top of the queue as the Director's move puts it there.
    opts = Keyword.delete(opts, :to_top)
    capture_log(fn -> assert {:attached, ^identifier} = MainWorkflows.failed(build(%{attempt: 2}), opts) end)
    assert_received {:comment, comment_id, body}
    assert comment_id == record.issue_id
    assert body =~ "(attempt 2)"
    assert length(RunStore.list_all_ticket_states()) == 2

    # Moved below the other ticket, the next failure puts it back on top.
    :ok = RunStore.move_in_queue(record.issue_id, :end)
    capture_log(fn -> assert {:attached, ^identifier} = MainWorkflows.failed(build(%{attempt: 3}), opts) end)
    ordered = RunStore.list_all_ticket_states() |> Enum.map(&TicketState.normalize/1) |> Enum.sort_by(& &1.sort_key)
    assert [^identifier, "TP-1"] = Enum.map(ordered, & &1.issue_identifier)
  end

  test "a reused fix ticket the queue cannot move is added to all the same, and the refusal logged", %{opts: opts} do
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), opts) end)
    put_issue("TP-1520", "Todo")
    Process.put(:main_workflows_to_top_reply, {:error, {:conflict, "TP-1520 holds no place in the queue."}})
    log = capture_log(fn -> assert {:attached, "TP-1520"} = MainWorkflows.failed(build(%{attempt: 2}), opts) end)
    assert log =~ "Could not move the fix ticket TP-1520 to the top of the queue"
  end

  test "what GitHub cannot say is left out, and the ticket is filed all the same", %{opts: opts} do
    opts = Keyword.put(opts, :gh_runner, gh(%{log: {"HTTP 502", 1}, commit: {"not json", 0}}))
    unknown = build(%{url: nil, number: nil, failure: %{job: "release gate", step: nil}})
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(unknown, opts) end)
    assert_received {:create, attrs, _opts}
    assert attrs.title == "Release gate failed on main: the job “release gate” (release build not published)"
    assert attrs.description =~ "* Run: not known\n* Commit: `9f54098b`\n* Job “release gate”, GitHub does not say which step\n\n## Goal"
    assert attrs.description =~ "* The job `release gate` passes on this ticket's pull request."
    refute attrs.description =~ "## The end of the failed step's log"
    refute attrs.description =~ "## What the commit changed"

    no_run = build(%{run_id: nil})
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(no_run, Keyword.put(opts, :gh_runner, gh(%{commit: {"HTTP 404", 1}}))) end)

    silent = Keyword.put(opts, :gh_runner, gh(%{log: {"", 0}, commit: {Jason.encode!(%{message: "subject only", files: []}), 0}}))
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), silent) end)
    assert_received {:create, %{description: no_run_description}, _opts}
    refute no_run_description =~ "## The end of the failed step's log"
    assert_received {:create, attrs, _opts}
    assert attrs.description =~ "* Commit: `9f54098b` subject only\n"
  end

  test "the excerpt and first error are the failed step's own lines, though later steps of its job printed more", %{opts: opts} do
    jobs = fn times -> {Jason.encode!(%{jobs: [%{name: "release gate", conclusion: "failure", steps: JobLogs.steps(:camel, times: times)}]}), 0} end
    gate = build(%{failure: %{job: "release gate", step: "Test the desktop lock"}})

    opts = Keyword.put(opts, :gh_runner, gh(%{log: {JobLogs.log(job: "release gate"), 0}, jobs: jobs.(true)}))
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(gate, opts) end)
    assert_received {:create, attrs, _opts}
    assert attrs.description =~ "* First error: `#{JobLogs.failure()}`"
    assert attrs.description =~ "## The end of the failed step's log\n\n```text\n#{JobLogs.failure()}\n##[error]Process completed with exit code 1.\n```"
    refute attrs.description =~ "Downloading"
    refute attrs.description =~ "Pruned"

    # Without the step's times, its lines cannot be told apart: the ticket says so and quotes none.
    opts = Keyword.put(opts, :gh_runner, gh(%{log: {JobLogs.log(job: "release gate"), 0}, jobs: jobs.(false)}))
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(gate, opts) end)
    assert_received {:create, attrs, _opts}
    assert attrs.description =~ "The lines of the failed step “Test the desktop lock” (job “release gate”) could not be separated from the job's log"
    refute attrs.description =~ "* First error"
    refute attrs.description =~ "Downloading"
  end

  test "a commit with many files names the first forty", %{opts: opts} do
    files = for n <- 1..43, do: "lib/file_#{n}.ex"
    opts = Keyword.put(opts, :gh_runner, gh(%{commit: {Jason.encode!(%{message: "big", url: nil, files: files}), 0}}))
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), opts) end)
    assert_received {:create, attrs, _opts}
    assert attrs.description =~ "* `lib/file_40.ex`\n* and 3 more"
    refute attrs.description =~ "file_41"
  end

  test "a ticket that cannot be filed, or recorded, is said in the log", %{opts: opts} do
    Process.put({:main_workflows_reply, :create}, {:error, {:self_heal_team_unknown, "symphony"}})
    assert capture_log(fn -> assert MainWorkflows.failed(build(), opts) == {:error, {:self_heal_team_unknown, "symphony"}} end) =~ "Could not file"

    Process.put({:main_workflows_reply, :create}, {:ok, %{}})
    assert capture_log(fn -> assert MainWorkflows.failed(build(), opts) == {:error, :fix_ticket_not_filed} end) =~ "Could not file"
    assert fix_of("symphony", "release") == nil

    Process.delete({:main_workflows_reply, :create})

    defmodule DownStore do
      @moduledoc false
      def get_github_updates(_key), do: nil
      def update_github_updates(_key, _fun), do: {:error, :disk_full}
    end

    log = capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), Keyword.put(opts, :run_store, DownStore)) end)
    assert log =~ "Could not record the fix ticket TP-1520 of release: :disk_full"
  end

  test "the ticket is filed under the configured repo whose repository sent the delivery, never the primary one", %{opts: opts} do
    # The build's own repo key (the primary's, from a held ticket) does not decide either.
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(%{repo_key: "cycle"}), opts) end)
    assert_received {:create, %{scope: "symphony", repo_key: "symphony"}, _opts}

    put_issue("TP-1520", "In Progress")

    # Symphony's ticket is open, and a failure from Cycle's repository files Cycle's own ticket.
    Process.put({:main_workflows_reply, :create}, {:ok, %{identifier: "MOT-104"}})
    cycle = build(%{repo: "acme/cycle"})
    capture_log(fn -> assert {:filed, "MOT-104"} = MainWorkflows.failed(cycle, opts) end)
    assert_received {:create, %{scope: "cycle", repo_key: "cycle"}, _opts}
    refute_received {:attach, _identifier, _body}
    assert fix_of("cycle", "release").identifier == "MOT-104"
    assert fix_of("symphony", "release").identifier == "TP-1520"

    # Each repo's next failure is added to its own open ticket.
    put_issue("MOT-104", "Todo")
    capture_log(fn -> assert {:attached, "TP-1520"} = MainWorkflows.failed(build(%{attempt: 2}), opts) end)
    assert_received {:attach, "TP-1520", _body}
    capture_log(fn -> assert {:attached, "MOT-104"} = MainWorkflows.failed(%{cycle | attempt: 2}, opts) end)
    assert_received {:attach, "MOT-104", _body}
    refute_received {:create, _attrs, _opts}
  end

  test "a delivery from a repository no configured repo has files nothing and names it", %{opts: opts} do
    for {build, repos} <- [
          {build(%{repo: "acme/other"}), {:ok, repos()}},
          {build(%{repo: nil}), {:ok, repos()}},
          {build(), {:error, :missing_symphony_config}}
        ] do
      {result, log} = with_log(fn -> MainWorkflows.failed(build, Keyword.put(opts, :repos, repos)) end)
      assert result == {:error, {:unknown_repo, build.repo}}
      assert log =~ "no configured repo is its repository #{inspect(build.repo)}; filed no fix ticket"
    end

    refute_received {:create, _attrs, _opts}
    refute_received {:attach, _identifier, _body}
  end

  test "without injected repos the configured ones are read, and the test config has no acme/symphony", %{opts: opts} do
    opts = Keyword.delete(opts, :repos)
    assert capture_log(fn -> assert {:error, {:unknown_repo, @repo}} = MainWorkflows.failed(build(), opts) end) =~ "filed no fix ticket"
  end

  describe "any other workflow on main" do
    defp run(overrides \\ %{}) do
      Map.merge(
        %{
          sha: @sha,
          repo: @repo,
          workflow: "backend-ci",
          path: ".github/workflows/backend-ci.yml",
          trigger: "push",
          url: @url,
          run_id: @run_id,
          number: 3012,
          attempt: 1,
          failure: %{job: "coverage report", step: "Report coverage"}
        },
        overrides
      )
    end

    defp event(overrides \\ %{}) do
      Map.merge(
        %{
          event: "workflow_run",
          action: "completed",
          head_sha: String.upcase(@sha),
          conclusion: "failure",
          workflow: "backend-ci",
          workflow_path: ".github/workflows/backend-ci.yml",
          head_branch: "main",
          repo: @repo,
          trigger: "push",
          run_id: @run_id,
          run_number: 3012,
          run_attempt: 1,
          url: @url
        },
        overrides
      )
    end

    # `gh` answering the run's jobs as `jobs`, and the log and commit as `gh/1` does.
    # The release gate's log, its lines named for the job and step `jobs` failed in.
    defp gh_jobs(jobs) do
      fallback = gh(%{log: {String.replace(elem(gh_log(), 0), "release gate\tTest the update", "coverage report\tReport coverage"), 0}})

      fn
        ["run", "view", _run_id, "--json", "jobs" | _rest], _opts -> jobs
        args, opts -> fallback.(args, opts)
      end
    end

    defp coverage_failed do
      jobs = [
        %{name: "lint", conclusion: "success", steps: [%{name: "Run lint", conclusion: "success"}]},
        %{name: "coverage report", conclusion: "failure", steps: [%{name: "Report coverage", conclusion: "failure"}]}
      ]

      {Jason.encode!(%{jobs: jobs}), 0}
    end

    # Runs `delivered/2` and waits for the read it started.
    defp deliver(event, opts) do
      {:ok, supervisor} = Task.Supervisor.start_link()
      result = MainWorkflows.delivered(event, Keyword.put(opts, :supervisor, supervisor))

      for pid <- Task.Supervisor.children(supervisor) do
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000
      end

      result
    end

    test "a failed backend-ci run on main files one Urgent ticket naming the workflow, job and step, first in the queue", %{opts: opts} do
      opts = Keyword.put(opts, :gh_runner, gh_jobs(coverage_failed()))
      log = capture_log(fn -> assert deliver(event(), opts) == :started end)
      assert log =~ "The workflow backend-ci failed on #{@sha} (Report coverage); filed TP-1520 to fix it, first in the queue"

      assert_received {:create, attrs, create_opts}
      assert create_opts[:priority] == 1
      assert %{scope: "symphony", place: :top, title: "backend-ci failed on main: Report coverage"} = attrs

      for part <- [
            "The workflow `backend-ci` failed on `main`, on a merge. This ticket is first in the queue; other tickets keep running.",
            "* Run: #{@url}\n",
            "* Workflow: `backend-ci`\n* Job “coverage report”, step “Report coverage”",
            "* First error: `1 failed: rollback '''`",
            "## Goal\n\nThe workflow `backend-ci` passes on `main` again.",
            "* The step “Report coverage” passes on this ticket's pull request when `backend-ci` runs on pull requests",
            "* After the merge, the next `backend-ci` run on `main` passes.",
            "never skipped, loosened or removed",
            "* The workflow is `.github/workflows/backend-ci.yml`."
          ] do
        assert attrs.description =~ part
      end

      assert %{identifier: "TP-1520", job: "coverage report", step: "Report coverage", run_id: @run_id, number: 3012, red: true} = fix_of("symphony", "backend-ci")
      assert MainWorkflows.fix_ticket?("symphony", "TP-1520")
    end

    test "a second failure of the same workflow adds to its ticket; another workflow files its own", %{opts: opts} do
      opts = Keyword.put(opts, :gh_runner, gh_jobs(coverage_failed()))
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(), opts) end)
      assert_received {:create, _attrs, _opts}
      put_issue("TP-1520", "In Progress")

      second = run(%{sha: "1111111122222222333333334444444455555555", run_id: "41086214900", number: 3013})
      capture_log(fn -> assert {:attached, "TP-1520"} = MainWorkflows.failed(second, opts) end)
      assert_received {:attach, "TP-1520", body}
      assert body =~ "The workflow `backend-ci` failed again on `main`. This ticket is back at the top of the queue."
      assert body =~ "* Commit: `11111111`"
      assert_received {:to_top, "TP-1520"}
      refute_received {:create, _attrs, _opts}

      # A scheduled sandbox-profile-check run fails: its own ticket, the backend-ci one untouched.
      Process.put({:main_workflows_reply, :create}, {:ok, %{identifier: "TP-1521"}})
      jobs = {Jason.encode!(%{jobs: [%{name: "profile", conclusion: "failure", steps: [%{name: "Profile the agent", conclusion: "failure"}]}]}), 0}
      scheduled = event(%{workflow: "sandbox-profile-check", workflow_path: nil, trigger: "schedule", run_id: "41086215000", run_number: 12})
      capture_log(fn -> assert deliver(scheduled, Keyword.put(opts, :gh_runner, gh_jobs(jobs))) == :started end)
      assert_received {:create, attrs, _opts}
      assert attrs.title == "sandbox-profile-check failed on main: Profile the agent"
      assert attrs.description =~ "in a scheduled run (the commit is `main`'s head when it ran, not necessarily the cause)"
      assert attrs.description =~ "the file under `.github/workflows/` whose `name:` is `sandbox-profile-check`"
      refute_received {:attach, _identifier, _body}

      assert [
               %{repo_key: "symphony", workflow: "backend-ci", fix_ticket: "TP-1520", sha: "1111111122222222333333334444444455555555"},
               %{repo_key: "symphony", workflow: "sandbox-profile-check", fix_ticket: "TP-1521", job: "profile", step: "Profile the agent"}
             ] = MainWorkflows.red_workflows(opts)

      assert MainWorkflows.fix_ticket?("symphony", "TP-1521")
      refute MainWorkflows.fix_ticket?("symphony", "TP-1")
      refute MainWorkflows.fix_ticket?(nil, "TP-1520")
      assert MainWorkflows.red_workflows(repos: {:error, :no_config}) == []
      # Without options, the configured repos and the default run store are read.
      assert is_list(MainWorkflows.red_workflows())

      # A run with no commit or workflow is no run; a kept entry with no ticket is no fix ticket.
      assert MainWorkflows.failed(%{}, opts) == {:error, :invalid_build}
      put_fix("sandbox-ci", %{red: true})
      assert MainWorkflows.red_workflows(opts) == []
    end

    test "a run on another branch, a pull request's, a cancelled, a release, or another repository's files nothing", %{opts: opts} do
      for ignored <- [
            event(%{head_branch: "auto/TP-7"}),
            event(%{trigger: "pull_request"}),
            event(%{conclusion: "cancelled"}),
            event(%{conclusion: nil}),
            event(%{workflow: "release"}),
            event(%{repo: "acme/other"}),
            event(%{run_id: nil}),
            event(%{action: "requested"}),
            %{event: "check_suite"},
            nil
          ] do
        assert MainWorkflows.delivered(ignored, opts) == :ignored
      end

      refute_received {:create, _attrs, _opts}
    end

    test "a run whose jobs ran no step had no machine: nothing is filed; a run GitHub cannot read is filed with what is known", %{opts: opts} do
      starved = {Jason.encode!(%{jobs: [%{name: "coverage report", conclusion: "failure", steps: []}]}), 0}
      log = capture_log(fn -> assert deliver(event(%{conclusion: "timed_out"}), Keyword.put(opts, :gh_runner, gh_jobs(starved))) == :started end)
      assert log =~ "ran no step (no machine took it); filed no fix ticket"
      refute_received {:create, _attrs, _opts}

      log = capture_log(fn -> assert deliver(event(), Keyword.put(opts, :gh_runner, gh_jobs({"HTTP 502", 1}))) == :started end)
      assert log =~ "Could not read which step of the backend-ci run #{@run_id} failed"
      assert_received {:create, attrs, _opts}
      assert attrs.title == "backend-ci failed on main: a job GitHub does not name"
      assert attrs.description =~ "* GitHub does not say which job"
      assert attrs.description =~ "* The workflow `backend-ci` passes on this ticket's pull request"
    end

    test "a failed job with no failed step, and a run started otherwise, are named as GitHub says", %{opts: opts} do
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(%{failure: %{job: "sandbox-ci", step: nil}, trigger: "workflow_dispatch"}), opts) end)
      assert_received {:create, attrs, _opts}
      assert attrs.title == "backend-ci failed on main: the job “sandbox-ci”"
      assert attrs.description =~ "in a run started by `workflow_dispatch`"
      assert attrs.description =~ "* Job “sandbox-ci”, GitHub does not say which step"
      assert attrs.description =~ "* The job `sandbox-ci` passes"

      Process.put({:main_workflows_reply, :create}, {:ok, %{identifier: "TP-1521"}})
      capture_log(fn -> assert {:filed, "TP-1521"} = MainWorkflows.failed(run(%{workflow: "sandbox-ci", trigger: nil}), opts) end)
      assert_received {:create, %{description: description}, _opts}
      assert description =~ "failed on `main`. This ticket"

      passed_steps = [%{name: "s", conclusion: "SUCCESS"}]
      assert MainWorkflows.failure([%{name: "a", conclusion: "FAILURE", steps: passed_steps}]) == %{job: "a", step: nil}
      assert MainWorkflows.failure([%{name: "a", conclusion: "SUCCESS", steps: []}]) == nil
    end

    test "a run that passes while the ticket is open turns the workflow green and says so; the ticket is kept", %{opts: opts} do
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(), opts) end)
      put_issue("TP-1520", "In Progress")

      # An older run, and another workflow's pass, say nothing.
      assert MainWorkflows.passed(run(%{sha: "0000000011111111222222223333333344444444", number: 3011}), opts) == :ok
      assert MainWorkflows.passed(run(%{workflow: "sandbox-ci"}), opts) == :ok

      passing = event(%{conclusion: "success", head_sha: "6f280e7e11111111222222223333333344444444", run_number: 3014})
      log = capture_log(fn -> assert deliver(passing, opts) == :started end)
      assert log =~ "The workflow backend-ci passed again on 6f280e7e11111111222222223333333344444444 in symphony"
      assert_received {:attach, "TP-1520", body}
      assert body =~ "The workflow `backend-ci` passed again on `main` (commit `6f280e7e`), and this ticket's fix is not merged."
      assert body =~ "The step “Report coverage” failed on `9f54098b` and passed here with no change made for it."
      assert body =~ "A check that fails at random is a defect in the check"

      assert MainWorkflows.red_workflows(opts) == []
      assert MainWorkflows.fix_ticket?("symphony", "TP-1520")
      refute_received {:to_top, _identifier}

      # A fix ticket whose failure named no job says the run.
      put_fix("backend-ci", %{identifier: "TP-1520", red: true})
      capture_log(fn -> assert MainWorkflows.passed(run(), opts) == :green end)
      assert_received {:attach, "TP-1520", body}
      assert body =~ "The run failed and passed here"
    end

    test "each poll turns a workflow green once its fix ticket is terminal, and leaves an open one as it is", %{opts: opts} do
      assert MainWorkflows.reconcile([], "symphony", opts) == :ok
      assert MainWorkflows.reconcile([], nil, opts) == :ok

      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(), opts) end)

      # Polled among the active tickets, read open, or unreadable: nothing changes.
      put_issue("TP-1520", "Backlog")
      assert MainWorkflows.reconcile([%{identifier: "TP-1520"}], "symphony", opts) == :ok
      assert MainWorkflows.reconcile([%{identifier: "TP-1"}], "symphony", opts) == :ok
      put_issue("TP-1520", nil)
      assert MainWorkflows.reconcile([], "symphony", opts) == :ok
      assert [%{workflow: "backend-ci"}] = MainWorkflows.red_workflows(opts)

      put_issue("TP-1520", "Done")
      log = capture_log(fn -> assert MainWorkflows.reconcile([], "symphony", opts) == :ok end)
      assert log =~ "The fix ticket TP-1520 of backend-ci on main is Done; backend-ci is no longer red in symphony"
      assert MainWorkflows.red_workflows(opts) == []
    end
  end

  describe "the release gate" do
    test "a later build that passes the gate turns it green and tells the open fix ticket what it still asks for", %{opts: opts} do
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), opts) end)
      put_issue("TP-1520", "In Progress")

      # The failed attempt of the failed commit's own run, an older build, and another repository's say nothing.
      assert MainWorkflows.passed(build(%{number: 951}), opts) == :ok
      assert MainWorkflows.passed(build(%{sha: "0000000011111111222222223333333344444444", number: 949}), opts) == :ok
      assert MainWorkflows.passed(build(%{sha: "0000000011111111222222223333333344444444", repo: "acme/other"}), opts) == :ok
      assert MainWorkflows.passed(%{}, opts) == :ok
      refute_received {:attach, _identifier, _body}

      passing = build(%{sha: "6f280e7e11111111222222223333333344444444", number: 955})
      log = capture_log(fn -> assert MainWorkflows.passed(passing, opts) == :green end)
      assert log =~ "The release gate passed again on 6f280e7e"
      assert MainWorkflows.fix_ticket?("symphony", "TP-1520")

      assert_received {:attach, "TP-1520", body}
      assert body =~ "passed again on `main` with the v#{BuildInfo.release_version(955)} build (commit `6f280e7e`)"
      assert body =~ "The step “Test the update” failed on `9f54098b` and passed here with no change made for it."
      assert body =~ "A check that fails at random is a defect in the check"

      # Green already: the next build says nothing.
      assert MainWorkflows.passed(%{passing | number: 956}, opts) == :ok
      refute_received {:attach, _identifier, _body}
    end

    test "a passing build tells nothing to a fix ticket that already landed, and a comment Linear refuses is logged", %{opts: opts} do
      unknown_step = build(%{failure: %{job: "release gate", step: nil}, number: nil})
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(unknown_step, opts) end)
      put_issue("TP-1520", "Done")
      later = build(%{sha: "6f280e7e11111111222222223333333344444444", number: nil})
      capture_log(fn -> assert MainWorkflows.passed(later, opts) == :green end)
      refute_received {:attach, _identifier, _body}

      put_fix("release", %{identifier: "TP-1520", red: true})
      put_issue("TP-1520", "Todo")
      Process.put({:main_workflows_reply, :attach}, {:error, :linear_down})
      log = capture_log(fn -> assert MainWorkflows.passed(later, opts) == :green end)
      assert_received {:attach, "TP-1520", body}
      assert body =~ "The job “release gate” failed and passed here"
      assert body =~ "release build (commit `6f280e7e`)"
      assert log =~ "Could not tell TP-1520 that the release gate passed again: :linear_down"
    end

    test "a rerun that passes on the commit that failed turns it green, the fix ticket still open (TP-1583)", %{opts: opts} do
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), opts) end)
      put_issue("TP-1520", "In Progress")

      log = capture_log(fn -> assert MainWorkflows.passed(build(%{attempt: 2}), opts) == :green end)
      assert log =~ "The release gate passed again on 9f54098b"
      assert MainWorkflows.fix_ticket?("symphony", "TP-1520")
      assert_received {:attach, "TP-1520", body}
      assert body =~ "The step “Test the update” failed on `9f54098b` and passed when the same run was run again with no change made for it."

      # A fix record kept before attempts were kept: any pass of the failed commit is a rerun.
      put_fix("release", %{identifier: "TP-1520", sha: @sha, number: 950, red: true})
      capture_log(fn -> assert MainWorkflows.passed(build(), opts) == :green end)
    end

    test "a poll turns the gate green from the builds kept, when the delivery was missed (TP-1583)", %{opts: opts} do
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), opts) end)
      put_issue("TP-1520", "In Progress")

      # Nothing built since the failure: the gate stays red.
      put_build(@sha, %{state: :failed, attempt: 1})
      :ok = RunStore.put_github_updates({:release_build, :latest}, %{sha: "older", number: 949})
      put_build("older", %{state: :built, number: 949, attempt: 1})
      put_build("other", %{state: :built, number: 960, attempt: 1, repo: "acme/other"})
      assert MainWorkflows.reconcile([], "symphony", opts) == :ok
      assert [%{workflow: "release", fix_ticket: "TP-1520"}] = MainWorkflows.red_workflows(opts)

      # Another repository's newer build says nothing about this gate.
      :ok = RunStore.put_github_updates({:release_build, :latest}, %{sha: "other", number: 960})
      assert MainWorkflows.reconcile([], "symphony", opts) == :ok
      assert [%{workflow: "release"}] = MainWorkflows.red_workflows(opts)

      # The failed commit's run, rerun and published: green at the poll.
      put_build(@sha, %{state: :built, attempt: 2})
      log = capture_log(fn -> assert MainWorkflows.reconcile([%{identifier: "TP-1"}], "symphony", opts) == :ok end)
      assert log =~ "The release gate passed again on 9f54098b"
      assert MainWorkflows.red_workflows(opts) == []
      assert_received {:attach, "TP-1520", _body}

      # The newest merge's build, later than the failure, turns it green too.
      put_fix("release", %{identifier: "TP-1520", red: true, number: 950, attempt: 1})
      put_build("newer", %{state: :built, number: 955, attempt: 1})
      :ok = RunStore.put_github_updates({:release_build, :latest}, %{sha: "newer", number: 955})
      capture_log(fn -> assert MainWorkflows.reconcile([], "symphony", opts) == :ok end)
      assert MainWorkflows.red_workflows(opts) == []
    end
  end

  describe "the carry-over from the release gate's older key" do
    test "an open release gate fix ticket carries over with its ticket, stays exempt, and the next failure adds to it", %{opts: opts} do
      old = %{identifier: "TP-1520", sha: @sha, step: "Test the update", number: 950, attempt: 1, red: true}
      :ok = RunStore.put_github_updates({:release_gate_fix, "symphony"}, old)
      # Cycle's `release` entry exists already and is kept.
      :ok = RunStore.put_github_updates({:release_gate_fix, "cycle"}, %{identifier: "MOT-1", red: true})
      :ok = RunStore.put_github_updates({:main_workflow_fixes, "cycle"}, %{"release" => %{identifier: "MOT-2", red: true}})

      # With no configured repos to read, nothing carries over and it runs again later.
      assert MainWorkflows.carry_over(repos: {:error, :no_config}) == 0

      assert capture_log(fn -> assert MainWorkflows.carry_over(opts) == 2 end) =~ "Carried 2 release gate fix ticket(s) over"
      assert fix_of("symphony", "release") == old
      assert fix_of("cycle", "release").identifier == "MOT-2"
      assert RunStore.get_github_updates({:release_gate_fix, "symphony"}) == nil
      assert RunStore.get_github_updates({:release_gate_fix, "cycle"}) == nil

      # No update hold waits on it, and the state lists the gate as red with it.
      assert MainWorkflows.fix_ticket?("symphony", "TP-1520")

      assert [%{repo_key: "cycle", fix_ticket: "MOT-2"}, %{repo_key: "symphony", workflow: "release", fix_ticket: "TP-1520"}] =
               MainWorkflows.red_workflows(opts)

      # The gate's next failure adds to the same ticket.
      put_issue("TP-1520", "In Progress")
      capture_log(fn -> assert {:attached, "TP-1520"} = MainWorkflows.failed(build(%{sha: "1111111122222222333333334444444455555555", attempt: 1, number: 951}), opts) end)
      assert_received {:attach, "TP-1520", _body}
      refute_received {:create, _attrs, _opts}

      # Once only.
      :ok = RunStore.put_github_updates({:release_gate_fix, "symphony"}, old)
      assert MainWorkflows.carry_over(opts) == 0
    end
  end
end
