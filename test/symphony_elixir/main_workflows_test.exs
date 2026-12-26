defmodule SymphonyElixir.MainWorkflowsTest do
  @moduledoc """
  A failed run of any workflow on `main`: one Urgent fix ticket per repo and workflow, first in the
  queue, with what an agent needs to start, the next failure of the same workflow added to it while
  it is open, a new one once it is closed, and no ticket held back while it is open.
  """

  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.{BuildInfo, FailingTests, MainWorkflows, Questions, TicketEvents, TicketState}
  alias SymphonyElixir.Conductor.{Facts, PlanTrace}
  alias SymphonyElixir.Config.SystemSchema
  alias SymphonyElixir.GitHubRunners.{Disks, Runners}
  alias SymphonyElixir.Infrastructure.{Entity, Runner, Store}
  alias SymphonyElixir.MainWorkflows.RunNote
  alias SymphonyElixir.TestSupport.{JobLogs, RerunRun}

  @repo "acme/symphony"
  @sha "9f54098b96666e6e233247d53fc995c3b293c4f2"
  @run_id "41086214847"
  @url "https://github.com/acme/symphony/actions/runs/41086214847"

  defmodule Fixer do
    @moduledoc false
    def create(attrs, opts), do: reply({:create, attrs, opts})
    def attach(identifier, body, _opts), do: reply({:attach, identifier, body})
    def retitle(identifier, title, _opts), do: reply({:retitle, identifier, title})

    defp reply(message) do
      send(SymphonyElixir.MainWorkflowsTest.test_pid(), message)
      SymphonyElixir.MainWorkflowsTest.test_get({:main_workflows_reply, elem(message, 0)}, default(elem(message, 0)))
    end

    defp default(:create), do: {:ok, %{id: "issue-1520", identifier: "TP-1520", url: "https://linear.app/t/TP-1520"}}
    defp default(:attach), do: :ok
    defp default(:retitle), do: :ok
  end

  defmodule Tracker do
    @moduledoc false
    # The read back of a fix ticket the real filer just filed, and the comment it attaches.
    def fetch_issue_states_by_ids(ids), do: {:ok, for(id <- ids, do: %SymphonyElixir.Linear.Issue{id: id, identifier: "TP-1520", state: "Todo"})}

    def create_comment(issue_id, body) do
      send(SymphonyElixir.MainWorkflowsTest.test_pid(), {:comment, issue_id, body})
      :ok
    end

    def update_issue_title(_issue_id, _title), do: :ok
  end

  # A store whose first read of `key` runs the test's `:meanwhile` (a failure recorded meanwhile),
  # then answers as the run store does.
  defmodule MeanwhileStore do
    @moduledoc false
    def get_ticket_state(id), do: meanwhile(fn -> RunStore.get_ticket_state(id) end)
    def list_all_ticket_states, do: RunStore.list_all_ticket_states()
    def get_github_updates({:release_build, _sha} = key), do: meanwhile(fn -> RunStore.get_github_updates(key) end)
    def get_github_updates(key), do: RunStore.get_github_updates(key)
    def update_github_updates(key, fun), do: RunStore.update_github_updates(key, fun)

    defp meanwhile(read) do
      with fun when is_function(fun, 0) <- Process.delete(:meanwhile), do: fun.()
      read.()
    end
  end

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> :ok = RunStore.clear() end)
    Process.put(:main_workflows_test, self())

    move = fn identifier, target ->
      send(test_pid(), {:move, identifier, target})
      test_get(:main_workflows_move_reply, {:ok, %{}})
    end

    opts = [fixer: Fixer, tracker: Tracker, move: move, gh_runner: gh(), repos: {:ok, repos()}]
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

  # A failed job of the run as the jobs API lists it, its one failed step from 16:00:01 to 16:00:03.
  defp job(name, step, fields \\ %{}) do
    step = %{name: step, number: 3, conclusion: "failure", started_at: "2026-11-13T16:00:01Z", completed_at: "2026-11-13T16:00:03Z"}

    Map.merge(
      %{id: 7001, name: name, conclusion: "failure", html_url: "#{@url}/job/7001", started_at: "2026-11-13T16:00:00Z", completed_at: "2026-11-13T16:00:04Z", steps: [step]},
      fields
    )
  end

  defp jobs(jobs), do: {Jason.encode!(%{jobs: jobs}), 0}

  # `gh` as GitHub answers the failed attempt's jobs, a job's log, the commit and its pull requests.
  # A rerun it is asked for is told to the test.
  defp gh(overrides \\ %{}) do
    fn
      ["run", "rerun" | rerun], _opts ->
        send(test_pid(), {:rerun, rerun})
        Map.get(overrides, :rerun, {"", 0})

      ["api", "repos/acme/symphony/actions/runs/" <> _jobs], _opts ->
        Map.get(overrides, :jobs, jobs([job("release gate", "Test the update")]))

      ["api", "repos/acme/symphony/actions/jobs/" <> _log], _opts ->
        Map.get(
          overrides,
          :log,
          {"2026-11-13T16:00:01.0Z ok [build]\n2026-11-13T16:00:02.0Z 1 failed: rollback ```\n2026-11-13T16:00:03.0Z ##[error]Process completed with exit code 1.\n", 0}
        )

      ["api", "repos/acme/symphony/commits/" <> path, "--jq", _filter], _opts ->
        if String.ends_with?(path, "/pulls"),
          do: Map.get(overrides, :pulls, {"[]", 0}),
          else:
            Map.get(
              overrides,
              :commit,
              {Jason.encode!(%{message: "TP-1507 Shared Row (#914)\n\nbody", url: "https://github.com/acme/symphony/commit/9f54098", files: ["macos/Sources/A.swift", 7]}), 0}
            )
    end
  end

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

  test "a failed release gate files one Urgent ticket in Symphony's repository with the failure", %{opts: opts} do
    log = capture_log(fn -> assert MainWorkflows.failed(build(), opts) == {:filed, "TP-1520"} end)
    assert log =~ "filed TP-1520"

    assert_received {:create, attrs, create_opts}
    assert create_opts[:priority] == 1
    assert %{scope: "symphony", repo_key: "symphony", component: "main_workflow", place: :end} = attrs
    assert attrs.title == "Release gate failed on main: Test the update (v#{BuildInfo.release_version(950)} build not published)"

    for part <- [
          "was not published",
          "* Run: #{@url} ([attempt 1](#{@url}/attempts/1))\n",
          "* Commit: `9f54098b` TP-1507 Shared Row (#914) ([commit](https://github.com/acme/symphony/commit/9f54098))\n",
          "* Job “release gate”, step “Test the update” ([log](#{@url}/job/7001#step:3:1))",
          "* First error: `1 failed: rollback '''`",
          "* Read the whole log with Symphony's `github_ci_log` tool: `job_id` 7001 (job “release gate”, step “Test the update”). The failure is attempt 1 of run #{@run_id}.\n",
          "## The failed step's log\n\n```text\nok [build]\n1 failed: rollback '''\n##[error]Process completed with exit code 1.\n```",
          "## What the commit changed\n\n* `macos/Sources/A.swift`",
          "* What made the step “Test the update” fail is fixed at its cause.",
          "never skipped, loosened or removed"
        ] do
      assert attrs.description =~ part
    end

    assert fix_of("symphony", "release") ==
             %{
               identifier: "TP-1520",
               sha: @sha,
               job: "release gate",
               job_id: "7001",
               step: "Test the update",
               run_id: @run_id,
               number: 950,
               attempt: 1,
               tests: [],
               red: true
             }
  end

  test "the fix ticket of a failed macOS end-to-end test says where its logs are and that no pull request shows it", %{opts: opts} do
    in_release = build(%{failure: %{job: "release gate / macos e2e / macos end-to-end test", step: "Run a ticket on this Mac, end to end"}})

    for run <- [in_release, %{in_release | workflow: "macos-e2e", failure: %{job: "macos end-to-end test", step: nil}}] do
      capture_log(fn -> assert {:filed, _identifier} = MainWorkflows.failed(run, opts) end)
      assert_received {:create, %{description: description}, _opts}
      assert description =~ "it runs only in a release and by hand: no pull request shows it"
      assert description =~ "`macos-e2e-logs`"
    end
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
    assert body =~ "([attempt 2](#{@url}/attempts/2))"
    assert body =~ "* Commit: `11111111`"
    # It stays where it is in the queue, wherever the Director put it.
    refute_received {:move, _identifier, _target}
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

    # Tickets already queued: the fix ticket is filed above its own repository's, below the other's.
    :ok = RunStore.put_ticket_state(TicketState.new("cycle", "id-MOT-1", %{issue_identifier: "MOT-1", phase: "Todo"}))
    :ok = RunStore.put_ticket_state(TicketState.new("symphony", "id-TP-1", %{issue_identifier: "TP-1", phase: "Todo"}))
    in_order = fn -> RunStore.list_all_ticket_states() |> Enum.map(&TicketState.normalize/1) |> Enum.sort_by(& &1.sort_key) end

    capture_log(fn -> send(self(), MainWorkflows.failed(build(), opts)) end)
    assert_received {:filed, identifier}

    assert [%{issue_identifier: "MOT-1"}, %{issue_identifier: ^identifier} = record, %{issue_identifier: "TP-1"}] = in_order.()
    assert %{repo_key: "symphony", phase: "Todo", priority: 1} = record
    assert TicketState.linear_behind?(record)

    opts = Keyword.delete(opts, :move)
    capture_log(fn -> assert {:attached, ^identifier} = MainWorkflows.failed(build(%{attempt: 2}), opts) end)
    assert_received {:comment, comment_id, body}
    assert comment_id == record.issue_id
    assert body =~ "[attempt 2]"
    assert length(RunStore.list_all_ticket_states()) == 3

    # Moved down by the Director, it stays there at the next failure.
    :ok = RunStore.move_in_queue(record.issue_id, :end)
    capture_log(fn -> assert {:attached, ^identifier} = MainWorkflows.failed(build(%{attempt: 3}), opts) end)
    assert ["MOT-1", "TP-1", ^identifier] = Enum.map(in_order.(), & &1.issue_identifier)

    # Red again after it was found flaky, which moved it to the end: ahead of its repository's again.
    put_fix("release", Map.put(fix_of("symphony", "release"), :flaky, true))
    capture_log(fn -> assert {:attached, ^identifier} = MainWorkflows.failed(build(%{attempt: 4}), opts) end)
    assert ["MOT-1", ^identifier, "TP-1"] = Enum.map(in_order.(), & &1.issue_identifier)
  end

  test "a reused fix ticket the queue cannot move is added to all the same, and the refusal logged", %{opts: opts} do
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), opts) end)
    put_issue("TP-1520", "Todo")
    put_fix("release", Map.put(fix_of("symphony", "release"), :flaky, true))
    Process.put(:main_workflows_move_reply, {:error, {:conflict, "TP-1520 holds no place in the queue."}})
    log = capture_log(fn -> assert {:attached, "TP-1520"} = MainWorkflows.failed(build(%{attempt: 2}), opts) end)
    assert log =~ "Could not move the fix ticket TP-1520 in the queue (:end)"
  end

  test "what GitHub does not give is named with why, and the ticket is filed all the same", %{opts: opts} do
    opts = Keyword.put(opts, :gh_runner, gh(%{log: {"HTTP 502", 1}, commit: {"not json", 0}}))
    unknown = build(%{url: nil, number: nil, attempt: nil, failure: %{job: "release gate", step: nil}})
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(unknown, opts) end)
    assert_received {:create, attrs, _opts}
    assert attrs.title == "Release gate failed on main: the job “release gate” (release build not published)"

    assert attrs.description =~
             "* Run: not known\n* Commit: `9f54098b`\n* Job “release gate”, GitHub does not say which step ([log](#{@url}/job/7001#step:3:1))\n" <>
               "* The log of job “release gate”, step “Test the update” could not be read, so what it says is not here " <>
               "(Symphony's `github_ci_log` tool tries again with `job_id` 7001). GitHub answered: HTTP 502 (gh ended with status 1).\n\n## Goal"

    refute attrs.description =~ "Read the whole log"
    assert fix_of("symphony", "release").job_id == "7001"
    assert attrs.description =~ "* What made the job `release gate` fail is fixed at its cause."
    refute attrs.description =~ "## The failed step's log"
    refute attrs.description =~ "## What the commit changed"

    no_run = build(%{run_id: nil, attempt: nil})
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(no_run, Keyword.put(opts, :gh_runner, gh(%{commit: {"HTTP 404", 1}}))) end)

    assert_received {:create, %{description: no_run_description}, _opts}
    refute no_run_description =~ "## The failed step's log"
    refute no_run_description =~ "GitHub did not give"
    assert no_run_description =~ "* Run: #{@url}\n"

    # A log with no line and jobs GitHub cannot list are said too; a pull request read that fails says nothing.
    silent = gh(%{log: {"", 0}, commit: {Jason.encode!(%{message: "subject only", files: []}), 0}, pulls: {"HTTP 502", 1}})
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), Keyword.put(opts, :gh_runner, silent)) end)
    assert_received {:create, attrs, _opts}
    assert attrs.description =~ "* Commit: `9f54098b` subject only\n"
    assert attrs.description =~ "tries again with `job_id` 7001). GitHub gave an empty log.\n"
    refute attrs.description =~ "## The failed step's log"

    unlisted = gh(%{jobs: {"HTTP 502", 1}})
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), Keyword.put(opts, :gh_runner, unlisted)) end)
    assert_received {:create, attrs, _opts}
    refute attrs.description =~ "## The failed step's log"
    assert attrs.description =~ "* GitHub did not give the run's jobs, so the failed step and its log are not here. GitHub answered: HTTP 502 (gh ended with status 1).\n"
    assert MainWorkflows.failed(build(%{repo: nil}), opts) == {:error, {:unknown_repo, nil}}
  end

  test "the excerpt and first error are the failed step's own lines, though later steps of its job printed more", %{opts: opts} do
    jobs = fn times -> jobs([job("release gate", nil, %{steps: JobLogs.steps(:snake, times: times)})]) end
    gate = build(%{failure: %{job: "release gate", step: "Test the desktop lock"}})

    opts = Keyword.put(opts, :gh_runner, gh(%{log: {JobLogs.log(), 0}, jobs: jobs.(true)}))
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(gate, opts) end)
    assert_received {:create, attrs, _opts}
    assert attrs.description =~ "* First error: `#{JobLogs.failure()}`"

    assert attrs.description =~
             "## The failed step's log\n\n```text\n##[group]Run scripts/test-desktop-lock.sh\n##[endgroup]\nTesting the desktop lock\n#{JobLogs.failure()}\n##[error]Process completed with exit code 1.\n```"

    refute attrs.description =~ "Downloading"
    refute attrs.description =~ "Pruned"

    # Without the step's times, its lines cannot be told apart: the job's lines up to its first error
    # stand in, and the ticket says so.
    opts = Keyword.put(opts, :gh_runner, gh(%{log: {JobLogs.log(), 0}, jobs: jobs.(false)}))
    capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(gate, opts) end)
    assert_received {:create, attrs, _opts}
    assert attrs.description =~ "GitHub's log did not place the failed step's lines, so these are read from the job's lines up to its first error."
    assert attrs.description =~ "* First error: `#{JobLogs.failure()}`"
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
      def list_all_ticket_states, do: {:error, :disk_full}
    end

    log = capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(build(), Keyword.put(opts, :run_store, DownStore)) end)
    assert log =~ "Could not record the fix ticket TP-1520 of release: :disk_full"

    log = capture_log(fn -> assert MainWorkflows.passed(build(%{attempt: 2}), Keyword.put(opts, :run_store, DownStore)) == :ok end)
    assert log =~ "Could not record the pass of release on main in symphony: :disk_full"

    # A flaky fix ticket that fails again and cannot take back its failure's title is added to all the same.
    put_fix("release", %{identifier: "TP-1520", sha: "0000000011111111222222223333333344444444", attempt: 1, red: false, flaky: true})
    put_issue("TP-1520", "Todo")
    Process.put({:main_workflows_reply, :retitle}, {:error, :linear_down})
    log = capture_log(fn -> assert {:attached, "TP-1520"} = MainWorkflows.failed(build(), opts) end)
    assert log =~ "Could not give the fix ticket TP-1520 back its failure title: :linear_down"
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

    # `gh` answering the failed attempt's jobs as `jobs`, and the log and commit as `gh/1` does.
    defp gh_jobs(jobs), do: gh(%{jobs: jobs})

    defp coverage_failed do
      jobs([%{id: 7000, name: "lint", conclusion: "success", steps: [%{name: "Run lint", conclusion: "success"}]}, job("coverage report", "Report coverage")])
    end

    # GitHub's answers for SY-55: run 48706815977's first attempt, whose `coverage (2/4)` job failed
    # one ExUnit test and whose `backend-ci` gate job failed only because of it, and the pull
    # request of the commit.
    defp sy55 do
      fixtures = "test/fixtures/github_actions"

      answers =
        gh(%{
          jobs: {File.read!(Path.join(fixtures, "backend_ci_attempt_1_jobs.json")), 0},
          log: {File.read!(Path.join(fixtures, "coverage_job.log")), 0},
          pulls: {Jason.encode!([%{number: 1250, url: "https://github.com/acme/symphony/pull/1250"}]), 0}
        })

      fn
        ["api", "repos/acme/symphony/actions/jobs/149721859241/logs"], _opts -> {File.read!(Path.join(fixtures, "gate_job.log")), 0}
        args, opts -> answers.(args, opts)
      end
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

    test "a failed backend-ci run on main files one Urgent ticket naming the failed test with its evidence (SY-55)",
         %{opts: opts} do
      opts = Keyword.put(opts, :gh_runner, sy55())
      log = capture_log(fn -> assert deliver(event(), opts) == :started end)
      assert log =~ "The workflow backend-ci failed on #{@sha} (Run coverage partition); filed TP-1520 to fix it, ahead of its repository's tickets"

      assert_received {:create, attrs, create_opts}
      assert create_opts[:priority] == 1
      # The job that failed its test, not the gate job that only summed it up.
      assert %{scope: "symphony", place: :end, title: "backend-ci failed on main: Run coverage partition"} = attrs
      job_url = "https://github.com/tonypine/symphony/actions/runs/48706815977/job/149720024670"
      test = "test TP-1560: a merged parent waits on its one sub-ticket, and closes once the Director cancels it (SymphonyElixir.QaSeedTest)"

      for part <- [
            "The workflow `backend-ci` failed on `main`, on a merge. This ticket goes ahead of this repository's other tickets; the ones that work keep running.",
            "* Run: #{@url} ([attempt 1](#{@url}/attempts/1))\n",
            "([commit](https://github.com/acme/symphony/commit/9f54098)), from pull request [#1250](https://github.com/acme/symphony/pull/1250)\n",
            "* Workflow: `backend-ci`\n* Job “coverage (2/4)”, step “Run coverage partition” ([log](#{job_url}#step:8:1))\n" <>
              "* Read the whole log with Symphony's `github_ci_log` tool: `job_id` 149720024670 (job “coverage (2/4)”, step “Run coverage partition”). " <>
              "The failure is attempt 1 of run #{@run_id}.\n\n## The failed tests",
            "Job “coverage (2/4)”, step “Run coverage partition” ([log](#{job_url}#step:8:1)): 2713 tests, 1 failed.\n\n" <>
              "* `#{test}` at `test/symphony_elixir/qa_seed_test.exs:155`\n\n" <>
              "  ```text\n  Expected false or nil, got true\n  code: refute RunStore.merged_wait?(\"qa-seed-114\")\n  stacktrace:\n" <>
              "    test/symphony_elixir/qa_seed_test.exs:204: (test)\n  ```",
            "## Reproduce locally\n\n" <>
              "Each failed test alone. One that passes at once may fail only some of the time: run it again a few times.\n\n" <>
              "```sh\nmix test test/symphony_elixir/qa_seed_test.exs:155\n```",
            "## Goal\n\nWhat made the workflow `backend-ci` fail is fixed.",
            "## Acceptance\n\n* What made the step “Run coverage partition” fail is fixed at its cause.\n* The fix repairs what broke",
            "never skipped, loosened or removed",
            "* The workflow is `.github/workflows/backend-ci.yml`."
          ] do
        assert attrs.description =~ part
      end

      for summary <- ["Summarize gate results", "Process completed with exit code", "* First error", "## The failed step's log", "backend-ci”"],
          do: refute(attrs.description =~ summary)

      assert %{identifier: "TP-1520", job: "coverage (2/4)", step: "Run coverage partition", run_id: @run_id, number: 3012, tests: [^test], red: true} =
               fix_of("symphony", "backend-ci")

      assert MainWorkflows.fix_ticket?("symphony", "TP-1520")
      # The ticket owns the test: a pull request it fails on is told of it.
      assert [%{test: ^test, ticket: "TP-1520", job: "coverage (2/4)", file: "test/symphony_elixir/qa_seed_test.exs", flakes: nil}] = FailingTests.list("symphony", opts)

      # The same commit's run, rerun with no change, passes: the test is flaky. The ticket stays open,
      # retitled to name it, with a comment linking the rerun, and leaves the top for the queue's end.
      put_issue("TP-1520", "Todo")
      rerun = event(%{conclusion: "success", run_attempt: 2})
      log = capture_log(fn -> assert deliver(rerun, opts) == :started end)
      assert log =~ "The workflow backend-ci passed when rerun on #{@sha} with no change in symphony: flaky"

      assert_received {:retitle, "TP-1520", "Flaky in CI: TP-1560: a merged parent waits on its one sub-ticket, and closes once the Director cancels it (SymphonyElixir.QaSeedTest)"}

      assert_received {:attach, "TP-1520", body}
      assert body =~ "The workflow `backend-ci` passed when the run that failed was run again on the same commit `9f54098b`, with no change made for it: "
      assert body =~ "#{@url} ([attempt 2](#{@url}/attempts/2)). `#{test}` failed and then passed: it is flaky."
      assert body =~ "Why it failed is in the log of attempt 1, not the rerun's: read it with Symphony's `github_ci_log` tool, `job_id` 149720024670."
      assert body =~ "This ticket stays open"
      assert body =~ "moved to the end of the queue, where a new ticket goes"
      assert_received {:move, "TP-1520", :end}
      assert %{red: false, flaky: true} = fix_of("symphony", "backend-ci")
      assert [%{test: ^test, ticket: "TP-1520", flakes: %{count: 1, last_head: @sha, seen_on: ["main"]}}] = FailingTests.list("symphony", opts)
      assert MainWorkflows.red_workflows(opts) == []
      assert MainWorkflows.fix_ticket?("symphony", "TP-1520")

      # The flaky test fails again on a later merge: red again, its evidence added to the same ticket,
      # ahead of its repository's again.
      again = event(%{head_sha: "1111111122222222333333334444444455555555", run_id: "41086214900", run_number: 3013})
      capture_log(fn -> assert deliver(again, opts) == :started end)
      assert_received {:attach, "TP-1520", body}
      assert body =~ "The workflow `backend-ci` failed again on `main`."
      assert body =~ "* `#{test}` at `test/symphony_elixir/qa_seed_test.exs:155`"
      assert_received {:move, "TP-1520", :end}
      # Red again, it takes back the failure's title and is no longer flaky.
      assert_received {:retitle, "TP-1520", "backend-ci failed on main: Run coverage partition"}
      refute Map.get(fix_of("symphony", "backend-ci"), :flaky)
      refute_received {:create, _attrs, _opts}
      assert [%{workflow: "backend-ci", fix_ticket: "TP-1520"}] = MainWorkflows.red_workflows(opts)
    end

    # SY-97: its plan waited on a question while the workflow failed again, for another reason, and the
    # ticket's own history never said so.
    test "a later run of the workflow is on the ticket's history, and its unfinished plan is written again with it", %{opts: opts} do
      put_issue("TP-1520", "Todo")
      ticket = {:ticket, "symphony", "id-TP-1520"}
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(), opts) end)

      {:ok, _ask} = TicketEvents.record("symphony", "id-TP-1520", "ask.recorded", %{text: "Fix it.", source: "linear"})
      began_at = DateTime.to_iso8601(DateTime.utc_now())

      {:ok, draft} =
        TicketEvents.record("symphony", "id-TP-1520", "plan.drafted", %{
          shape: "single",
          layers: ["tests"],
          summary: "It is fixed.",
          text: "Fix it.",
          checks: [],
          size: %{tokens: 1, runs: 1},
          version: 1,
          reason: "Grooming",
          by: "grooming",
          began_at: began_at
        })

      segment = %{id: "p1", name: "The step", where: "CI", exists: "no", evidence: "read", owner: nil, tested_by: nil}
      gap = %{segment: "p1", missing: "The account.", would_cause: "It stops.", suggested_fix: "Say which.", severity: "major", needs_director: true}
      {:ok, trace} = SymphonyElixir.TraceRecord.parse(%{segments: [segment], gaps: [gap]})

      for number <- 1..5, do: {:ok, _traced} = TicketEvents.record("symphony", "id-TP-1520", "plan.traced", Map.put(trace, :draft_id, draft.id), idempotency: "trace-#{number}")

      next = fn -> PlanTrace.next_step(Facts.events("id-TP-1520"), Questions.open(ticket)) end
      assert next.() == {:ask, :not_converging}
      {:ok, asked} = Questions.ask(ticket, PlanTrace.question(:not_converging, Facts.events("id-TP-1520")), asked_by: %{kind: :run, name: "Conductor", run_id: PlanTrace.asker()})
      {:ok, other} = Questions.ask(ticket, PlanTrace.question(:failing, []), asked_by: %{kind: :run, name: "Conductor", run_id: PlanTrace.asker()})
      assert next.() == :wait

      # It fails again on a later merge, twice delivered, and the rerun of that run passes.
      later = %{sha: "1111111122222222333333334444444455555555", run_id: "41086214900", number: 3013}
      capture_log(fn -> for _delivery <- 1..2, do: assert({:attached, "TP-1520"} = MainWorkflows.failed(run(later), opts)) end)
      assert [%{id: id, withdrawn: %{cause: "settled"}}] = Questions.withdrawn(ticket)
      assert id == asked.id
      # A question about anything else stays the person's to answer.
      assert [%{id: kept}] = Questions.open(ticket)
      assert kept == other.id
      {:ok, _settled} = Questions.settle(ticket, other.id, "The test goes on.")

      # The same run delivered once more says nothing new to a question asked since.
      {:ok, newer} = Questions.ask(ticket, PlanTrace.question(:not_converging, Facts.events("id-TP-1520")), asked_by: %{kind: :run, name: "Conductor", run_id: PlanTrace.asker()})
      {:ok, issue} = SymphonyElixir.TicketRecord.fetch("TP-1520")
      assert RunNote.record(issue, run(later), :failed, "again") == :ok
      assert [%{id: open}] = Questions.open(ticket)
      assert open == newer.id
      {:ok, _settled} = Questions.settle(ticket, newer.id, "The test goes on.")
      assert next.() == :draft

      capture_log(fn -> assert MainWorkflows.passed(run(Map.put(later, :attempt, 2)), opts) == :green end)
      record = TicketState.normalize(RunStore.get_ticket_state("id-TP-1520"))
      events = Facts.events("id-TP-1520")

      for facts <- [Facts.build(record, "grooming", map: nil, records: []), Facts.plan_trace(record, draft, events, map: nil)] do
        assert [%{text: failed}, %{text: passed}] = facts.main_runs
        assert failed =~ "The workflow `backend-ci` failed again on `main`."
        assert failed =~ "https://github.com/acme/symphony/actions/runs/"
        assert passed =~ "failed and then passed: it is flaky."
      end
    end

    test "a run that cannot be put on the ticket's history is logged, and one too long for it is shortened", %{opts: _opts} do
      issue = %{id: "id-TP-1520", identifier: "TP-1520", repo_key: "symphony"}
      put_issue("TP-1520", "Todo")
      assert RunNote.record(issue, %{sha: @sha}, :failed, String.duplicate("a", 5_000)) == :ok
      assert [note] = Enum.filter(Facts.events("id-TP-1520"), &RunNote.note?/1)
      assert String.length(note.payload.text) == 4_000
      assert note.idempotency == "main_run:#{@sha}:1:failed"
      assert capture_log(fn -> assert RunNote.record(issue, %{sha: @sha, run_id: "9"}, :failed, "") == :ok end) =~ "Could not record a run on main on its fix ticket issue_id=id-TP-1520"
    end

    test "a pass delivered while the failure's evidence is still read turns the workflow green once the failure is recorded", %{opts: opts} do
      put_issue("TP-1520", "Todo")
      answers = gh_jobs(coverage_failed())

      # The rerun's pass arrives while the failed job's log is read: no red fix is recorded yet.
      reading = fn pass ->
        fn
          ["api", "repos/acme/symphony/actions/jobs/" <> _log] = args, gh_opts ->
            assert MainWorkflows.passed(pass, opts) == :ok
            answers.(args, gh_opts)

          args, gh_opts ->
            answers.(args, gh_opts)
        end
      end

      log = capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(), Keyword.put(opts, :gh_runner, reading.(run(%{attempt: 2})))) end)
      assert log =~ "The workflow backend-ci passed when rerun on #{@sha} with no change in symphony: flaky"
      assert_received {:create, _attrs, _opts}
      assert_received {:retitle, "TP-1520", "Flaky in CI: Report coverage (backend-ci)"}
      assert_received {:attach, "TP-1520", _flaky_comment}
      assert_received {:move, "TP-1520", :end}
      assert %{red: false, flaky: true} = fix_of("symphony", "backend-ci")
      assert MainWorkflows.red_workflows(opts) == []

      # The next failure, on a later merge, meets a pass of a later run still: added to the ticket, then green again.
      second = run(%{sha: "1111111122222222333333334444444455555555", run_id: "41086214900", number: 3013})
      later = run(%{sha: "2222222233333333444444445555555566666666", run_id: "41086214950", number: 3014})
      log = capture_log(fn -> assert {:attached, "TP-1520"} = MainWorkflows.failed(second, Keyword.put(opts, :gh_runner, reading.(later))) end)
      assert log =~ "The workflow backend-ci passed again on 2222222233333333444444445555555566666666 in symphony"
      assert_received {:attach, "TP-1520", _failed_again}
      assert_received {:retitle, "TP-1520", "backend-ci failed on main: Report coverage"}
      assert_received {:move, "TP-1520", :end}
      assert_received {:attach, "TP-1520", passed_comment}
      assert passed_comment =~ "passed"
      assert %{red: false, sha: "1111111122222222333333334444444455555555"} = fix_of("symphony", "backend-ci")

      # A pass kept from before a failure, or one of an older run, never turns it green.
      third = run(%{sha: "3333333344444444555555556666666677777777", run_id: "41086215000", number: 3015})
      older = run(%{sha: "0000000011111111222222223333333344444444", run_id: "41086214000", number: 3001})
      capture_log(fn -> assert {:attached, "TP-1520"} = MainWorkflows.failed(third, Keyword.put(opts, :gh_runner, reading.(older))) end)
      assert %{red: true, sha: "3333333344444444555555556666666677777777"} = fix_of("symphony", "backend-ci")
      assert [%{workflow: "backend-ci"}] = MainWorkflows.red_workflows(opts)

      # Nor one of the same commit whose attempt is unknown.
      fourth = run(%{sha: "4444444455555555666666667777777788888888", run_id: "41086215100", number: 3016})
      unknown = %{fourth | attempt: nil, number: 3015}
      capture_log(fn -> assert {:attached, "TP-1520"} = MainWorkflows.failed(fourth, Keyword.put(opts, :gh_runner, reading.(unknown))) end)
      assert %{red: true, sha: "4444444455555555666666667777777788888888"} = fix_of("symphony", "backend-ci")
    end

    test "a flaky failure's steps that fail are logged and the others go on; a closed ticket is left alone", %{opts: opts} do
      put_fix("backend-ci", %{identifier: "TP-1520", sha: @sha, attempt: 1, step: "Report coverage", red: true})
      put_issue("TP-1520", "Todo")
      Process.put({:main_workflows_reply, :attach}, {:error, :linear_down})
      Process.put({:main_workflows_reply, :retitle}, {:error, :ticket_record_not_found})
      Process.put(:main_workflows_move_reply, {:error, {:conflict, "TP-1520 holds no place in the queue."}})

      log = capture_log(fn -> assert MainWorkflows.passed(run(%{attempt: 2}), opts) == :green end)
      assert log =~ "Could not tell TP-1520 that the workflow backend-ci is flaky: :linear_down"
      assert log =~ "Could not retitle the flaky fix ticket TP-1520: :ticket_record_not_found"
      assert log =~ "Could not move the fix ticket TP-1520 in the queue (:end)"
      # With no failed test known, the title names the step.
      assert_received {:retitle, "TP-1520", "Flaky in CI: Report coverage (backend-ci)"}
      assert_received {:attach, "TP-1520", _refused}

      put_fix("backend-ci", %{identifier: "TP-1520", sha: @sha, attempt: 1, tests: ["test a (M)", "test b (M)", "test c (M)"], red: true})
      Process.put({:main_workflows_reply, :retitle}, :ok)
      capture_log(fn -> assert MainWorkflows.passed(run(%{attempt: 2, url: nil}), opts) == :green end)
      assert_received {:retitle, "TP-1520", "Flaky in CI: a (M); b (M) and 1 more"}
      assert_received {:attach, "TP-1520", body}
      assert body =~ "with no change made for it: the same run. `test a (M)`, `test b (M)`, `test c (M)` failed and then passed"

      assert_received {:move, "TP-1520", :end}
      assert_received {:move, "TP-1520", :end}

      # A fix ticket that named no job is titled by its workflow; one with no record is left alone.
      put_fix("backend-ci", %{identifier: "TP-1520", sha: @sha, attempt: 1, red: true})
      capture_log(fn -> assert MainWorkflows.passed(run(%{attempt: 2}), opts) == :green end)
      assert_received {:retitle, "TP-1520", "Flaky in CI: backend-ci"}
      assert_received {:move, "TP-1520", :end}

      put_fix("backend-ci", %{identifier: "TP-1520", sha: @sha, attempt: 1, red: true})
      put_issue("TP-1520", nil)
      capture_log(fn -> assert MainWorkflows.passed(run(%{attempt: 2}), opts) == :green end)
      refute_received {:retitle, _identifier, _title}

      put_fix("backend-ci", %{identifier: "TP-1520", sha: @sha, attempt: 1, red: true})
      put_issue("TP-1520", "Done")
      capture_log(fn -> assert MainWorkflows.passed(run(%{attempt: 2}), opts) == :green end)
      refute_received {:retitle, _identifier, _title}
      refute_received {:move, _identifier, _target}
    end

    test "a second failure of the same workflow adds to its ticket; another workflow files its own", %{opts: opts} do
      opts = Keyword.put(opts, :gh_runner, gh_jobs(coverage_failed()))
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(), opts) end)
      assert_received {:create, _attrs, _opts}
      put_issue("TP-1520", "In Progress")

      second = run(%{sha: "1111111122222222333333334444444455555555", run_id: "41086214900", number: 3013})
      capture_log(fn -> assert {:attached, "TP-1520"} = MainWorkflows.failed(second, opts) end)
      assert_received {:attach, "TP-1520", body}
      assert body =~ "The workflow `backend-ci` failed again on `main`."
      assert body =~ "* Commit: `11111111`"
      assert body =~ "* First error: `1 failed: rollback '''`"
      assert body =~ "## The failed step's log"
      refute_received {:move, _identifier, _target}
      refute_received {:create, _attrs, _opts}

      # A scheduled sandbox-profile-check run fails: its own ticket, the backend-ci one untouched.
      Process.put({:main_workflows_reply, :create}, {:ok, %{identifier: "TP-1521"}})
      jobs = jobs([job("profile", "Profile the agent")])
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

    test "the failed jobs of a first attempt run again once, and a rerun that fails too is left for the fix", %{opts: opts} do
      opts = Keyword.put(opts, :gh_runner, gh_jobs(coverage_failed()))
      capture_log(fn -> assert deliver(event(%{run_attempt: 1}), opts) == :started end)
      assert_received {:rerun, [@run_id, "--failed", "-R", @repo]}
      put_issue("TP-1520", "Todo")

      capture_log(fn -> assert deliver(event(%{run_attempt: 2}), opts) == :started end)
      assert_received {:attach, "TP-1520", _body}
      refute_received {:rerun, _run}
    end

    test "a rerun GitHub refuses is logged and said on the fix ticket's history", %{opts: opts} do
      put_issue("TP-1520", "Todo")
      refused = {"HTTP 403: Resource not accessible by personal access token", 1}
      opts = Keyword.put(opts, :gh_runner, gh(%{jobs: coverage_failed(), rerun: refused}))
      log = capture_log(fn -> assert deliver(event(%{run_attempt: 1}), opts) == :started end)
      assert log =~ "GitHub did not run the failed jobs of The workflow backend-ci on"

      assert [text] = for(%{payload: %{text: text}} = event <- Facts.events("id-TP-1520"), RunNote.note?(event), text =~ "run the failed jobs", do: text)
      assert text =~ "and it did not. GitHub answered: HTTP 403: Resource not accessible"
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
      starved = jobs([job("coverage report", nil, %{steps: []})])
      log = capture_log(fn -> assert deliver(event(%{conclusion: "timed_out"}), Keyword.put(opts, :gh_runner, gh_jobs(starved))) == :started end)
      assert log =~ "ran no step (no machine took it); filed no fix ticket"
      refute_received {:create, _attrs, _opts}

      log = capture_log(fn -> assert deliver(event(), Keyword.put(opts, :gh_runner, gh_jobs({"HTTP 502", 1}))) == :started end)
      assert log =~ "Could not read which step of the backend-ci run #{@run_id} failed"
      assert_received {:create, attrs, _opts}
      assert attrs.title == "backend-ci failed on main: a job GitHub does not name"
      assert attrs.description =~ "* GitHub does not say which job"
      assert attrs.description =~ "* What made the workflow `backend-ci` fail is fixed at its cause."
    end

    # A job of `runner`'s that failed, and the runner's row as Symphony has it: `disks` as its VM's agent reports them.
    defp job_on(runner, name, fields), do: job(name, "Build", Map.merge(%{runner_name: runner}, fields))

    defp put_runner(state, disks \\ [], attrs \\ %{}) do
      now = DateTime.utc_now()
      place = %{host_id: "hst_1", repository_id: "symphony", github: @repo, labels: ["symphony-linux"]}
      fields = Map.merge(place, %{state: state, state_at: DateTime.to_iso8601(now), lost: false})
      runner = Runner |> Entity.new(fields, now) |> Map.merge(Map.put(attrs, :disks, Disks.read(disks)))
      {:ok, _runner, []} = Store.write(fn -> with(:ok <- Store.insert(Runner, runner), do: {:ok, runner, []}) end)
      runner.id
    end

    defp full_disk do
      peak = %{"used_bytes" => 17_000_000_000, "size_bytes" => 17_000_000_000, "used_inodes" => 5, "inodes" => 100}
      %{"name" => "docker", "size_bytes" => 17_179_869_184, "full" => true, "peak" => peak}
    end

    test "a job that filled its runner's disk files nothing, nor the gate that sums it up; another failed job is filed for alone", %{opts: opts} do
      runner = put_runner("ended", [full_disk()])
      images = job_on(runner, "images", %{id: 7001})
      gate = job("ci", "Summarize", %{id: 7002, started_at: "2026-11-13T16:00:05Z", completed_at: "2026-11-13T16:00:09Z", steps: [%{name: "Summarize", number: 2, conclusion: "failure"}]})
      gate_log = {"2026-11-13T16:00:06.0Z ##[error]Process completed with exit code 1.\n", 0}

      log = capture_log(fn -> assert deliver(event(), Keyword.put(opts, :gh_runner, gh(%{jobs: jobs([images, gate]), log: gate_log}))) == :started end)
      assert log =~ "failed for their runner, which is no failure of the repository's: images: The job's Docker disk was full: 15.8 of 15.8 GB."
      refute_received {:create, _attrs, _opts}
      assert MainWorkflows.red_workflows(opts) == []

      # The runner of the other job is GitHub's own.
      lint = job_on("GitHub Actions 7", "lint", %{id: 7003})
      capture_log(fn -> assert deliver(event(), Keyword.put(opts, :gh_runner, gh_jobs(jobs([images, lint, gate])))) == :started end)
      assert_received {:create, attrs, _opts}
      assert attrs.title == "backend-ci failed on main: Build"
      assert attrs.description =~ "* Job “lint”"
      refute attrs.description =~ "images"
    end

    test "a job whose runner was lost files nothing", %{opts: opts} do
      runner = put_runner("ended", [], %{lost: true, ended_why: "Its VM stopped reporting."})
      log = capture_log(fn -> assert deliver(event(), Keyword.put(opts, :gh_runner, gh_jobs(jobs([job_on(runner, "images", %{})])))) == :started end)
      assert log =~ "failed for their runner, which is no failure of the repository's: images: The job's runner broke. Its VM stopped reporting."
      refute_received {:create, _attrs, _opts}
    end

    test "a failed job whose runner has not ended is judged once its VM says how it ended", %{opts: opts} do
      runner = put_runner("busy")
      github = gh_jobs(jobs([job_on(runner, "images", %{})]))

      # The end is written once the jobs were read, as a report that comes after GitHub's delivery.
      report =
        Task.async(fn ->
          said = Runners.read_report([%{"id" => runner, "state" => "ended", "disks" => [full_disk()]}], nil)
          receive do: (:jobs_read -> Runners.after_report("hst_1", said, DateTime.utc_now()))
        end)

      gh_runner = fn args, gh_opts -> tap(github.(args, gh_opts), fn _answer -> send(report.pid, :jobs_read) end) end
      capture_log(fn -> assert deliver(event(), Keyword.put(opts, :gh_runner, gh_runner)) == :started end)
      assert Task.await(report) == :ok
      refute_received {:create, _attrs, _opts}

      # One whose VM never says it is filed for with what is known.
      runner = put_runner("busy")
      opts = Keyword.merge(opts, gh_runner: gh_jobs(jobs([job_on(runner, "images", %{})])), runner_end_timeout_ms: 0)
      log = capture_log(fn -> assert deliver(event(), opts) == :started end)
      assert log =~ "whether it failed for them is not known runner_ids=#{runner}"
      assert_received {:create, _attrs, _opts}
    end

    test "a failure no test is named for is quoted with the line that names its cause, and points at the failed attempt once a rerun passes (MA-20)", %{opts: opts} do
      gh = fn
        ["api", "repos/acme/symphony/actions/" <> _path] = args, gh_opts -> RerunRun.gh(@repo).(args, gh_opts)
        args, gh_opts -> gh().(args, gh_opts)
      end

      opts = Keyword.put(opts, :gh_runner, gh)
      failed = event(%{workflow: "ci", run_id: RerunRun.run_id()})
      capture_log(fn -> assert deliver(failed, opts) == :started end)

      assert_received {:create, %{title: "ci failed on main: Publish the app images", description: description}, _opts}
      assert description =~ "## The failed step's log\n\n```text\n##[group]Run pnpm images:publish\n"
      assert description =~ "\n#{RerunRun.cause()}\n\u2009ELIFECYCLE\u2009 Command failed with exit code 1.\n##[error]Process completed with exit code 1.\n```"
      assert description =~ "`job_id` #{RerunRun.failed_job_id()} (job “publish-images”, step “Publish the app images”). The failure is attempt 1 of run #{RerunRun.run_id()}."
      refute description =~ "* First error"

      assert %{run_id: "50888396461", attempt: 1, job: "publish-images", job_id: job_id} = fix_of("symphony", "ci")
      assert job_id == RerunRun.failed_job_id()

      put_issue("TP-1520", "Todo")
      capture_log(fn -> assert deliver(%{failed | conclusion: "success", run_attempt: 2}, opts) == :started end)
      assert_received {:retitle, "TP-1520", "Flaky in CI: Publish the app images (ci)"}
      assert_received {:attach, "TP-1520", body}
      assert body =~ "Why it failed is in the log of attempt 1, not the rerun's: read it with Symphony's `github_ci_log` tool, `job_id` #{job_id}."
    end

    test "a failed test only GitHub's annotations name is the fix ticket's, and names it once a rerun passes", %{opts: opts} do
      name = "apps/site/src/list.test.ts > adds a listing"
      annotation = %{annotation_level: "failure", path: "apps/site/src/list.test.ts", title: "src/list.test.ts > adds a listing"}

      gh = fn
        ["api", "repos/acme/symphony/check-runs/7001/annotations"], _gh_opts -> {Jason.encode!([annotation]), 0}
        args, gh_opts -> gh(%{jobs: jobs([job("checks", "Run the unit tests")])}).(args, gh_opts)
      end

      opts = Keyword.put(opts, :gh_runner, gh)
      capture_log(fn -> assert deliver(event(%{workflow: "ci"}), opts) == :started end)
      assert [%{test: ^name, job: "checks", file: "apps/site/src/list.test.ts", ticket: "TP-1520"}] = FailingTests.list("symphony", opts)

      put_issue("TP-1520", "Todo")
      capture_log(fn -> assert deliver(event(%{workflow: "ci", conclusion: "success", run_attempt: 2}), opts) == :started end)
      assert_received {:retitle, "TP-1520", "Flaky in CI: " <> ^name}
      assert [%{test: ^name, flakes: %{count: 1}}] = FailingTests.list("symphony", opts)
    end

    test "a failure whose attempt GitHub's delivery does not name is placed by its run", %{opts: opts} do
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(%{attempt: nil}), opts) end)
      assert_received {:create, %{description: description}, _opts}
      assert description =~ "(job “release gate”, step “Test the update”). The failure is in run #{@run_id}."
    end

    test "more failed jobs than the ticket quotes: it says how many failed in all and names the others with their ids", %{opts: opts} do
      failed = fn count -> jobs(for n <- 1..count, do: job("shard #{n}", "Run shard", %{id: 7000 + n})) end

      describe = fn count ->
        capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(), Keyword.put(opts, :gh_runner, gh(%{jobs: failed.(count)}))) end)
        assert_received {:create, %{description: description}, _opts}
        description
      end

      assert describe.(6) =~
               "* 6 jobs failed in all. This ticket quotes 4 of them, not job “shard 5” (`job_id` 7005), job “shard 6” (`job_id` 7006). " <>
                 "Symphony's `github_ci_log` tool reads each by its `job_id`.\n"

      refute describe.(4) =~ "failed in all"
    end

    test "a long failed step is quoted by its end, and the ticket says of how many lines", %{opts: opts} do
      long = Enum.map_join(1..100, "\n", &"2026-11-13T16:00:02.0Z line #{&1}")
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(), Keyword.put(opts, :gh_runner, gh(%{jobs: coverage_failed(), log: {long, 0}}))) end)
      assert_received {:create, %{description: description}, _opts}
      assert description =~ "## The failed step's log\n\nThe last 60 of its 100 lines.\n\n```text\nline 41\n"
    end

    test "a failed job with no failed step, and a run started otherwise, are named as GitHub says", %{opts: opts} do
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(%{failure: %{job: "sandbox-ci", step: nil}, trigger: "workflow_dispatch"}), opts) end)
      assert_received {:create, attrs, _opts}
      assert attrs.title == "backend-ci failed on main: the job “sandbox-ci”"
      assert attrs.description =~ "in a run started by `workflow_dispatch`"
      assert attrs.description =~ "* Job “sandbox-ci”, GitHub does not say which step"
      assert attrs.description =~ "* What made the job `sandbox-ci` fail is fixed at its cause."

      Process.put({:main_workflows_reply, :create}, {:ok, %{identifier: "TP-1521"}})
      capture_log(fn -> assert {:filed, "TP-1521"} = MainWorkflows.failed(run(%{workflow: "sandbox-ci", trigger: nil}), opts) end)
      assert_received {:create, %{description: description}, _opts}
      assert description =~ "failed on `main`. This ticket"

      # Several jobs caused it: each is named with its log, each step's own evidence quoted apart.
      failed_jobs = [
        job("lint", "Run lint"),
        job("build", nil, %{id: 7002, html_url: "#{@url}/job/7002", steps: [%{name: "Checkout", conclusion: "success"}]}),
        job("format", "Check format", %{id: 7003, html_url: "#{@url}/job/7003"})
      ]

      several = fn
        ["api", "repos/acme/symphony/actions/jobs/7002/logs"], _opts ->
          {"2026-11-13T16:00:02.0Z   1) test a (M)\n2026-11-13T16:00:02.0Z      test/m_test.exs:3\n2026-11-13T16:00:02.0Z      boom\n", 0}

        ["api", "repos/acme/symphony/actions/jobs/7003/logs"], _opts ->
          {"2026-11-13T16:00:02.0Z error: format differs\n", 0}

        args, opts ->
          gh(%{jobs: jobs(failed_jobs), log: {"2026-11-13T16:00:02.0Z error: lint failed\n", 0}}).(args, opts)
      end

      Process.put({:main_workflows_reply, :create}, {:ok, %{identifier: "TP-1522"}})
      capture_log(fn -> assert deliver(event(%{workflow: "lint-ci", run_id: "41086215100"}), Keyword.put(opts, :gh_runner, several)) == :started end)
      assert_received {:create, %{title: "lint-ci failed on main: Run lint", description: description}, _opts}

      for part <- [
            "* Job “lint”, step “Run lint” ([log](#{@url}/job/7001#step:3:1))\n* Also failed: job “build” ([log](#{@url}/job/7002))\n" <>
              "* Also failed: job “format”, step “Check format” ([log](#{@url}/job/7003#step:3:1))\n* First error: `error: lint failed`",
            "## The failed tests\n\nJob “build” ([log](#{@url}/job/7002)). GitHub's log did not place the failed step's lines",
            "* `test a (M)` at `test/m_test.exs:3`",
            "## Reproduce locally",
            "mix test test/m_test.exs:3",
            "## The failed step's log: job “lint”, step “Run lint”\n\n```text\nerror: lint failed\n```",
            "## The failed step's log: job “format”, step “Check format”\n\n```text\nerror: format differs\n```"
          ] do
        assert description =~ part
      end

      passed_steps = [%{name: "s", conclusion: "SUCCESS"}]
      assert MainWorkflows.failure([%{name: "a", conclusion: "FAILURE", steps: passed_steps}]) == %{job: "a", step: nil}
      assert MainWorkflows.failure([%{name: "a", conclusion: "SUCCESS", steps: []}]) == nil
    end

    test "a failed XCUITest test is run again by its product's suite line from the manifest of Symphony's clone", %{opts: opts} do
      xcode_log =
        Enum.map_join(
          [
            "/Users/runner/HomeTests.swift:40: error: -[SymphonyE2ETests.HomeTests testDrag] : XCTAssertEqual failed",
            "Test Case '-[SymphonyE2ETests.HomeTests testDrag]' failed (2.0 seconds).",
            "Failing tests:",
            "\tHomeTests.testDrag()",
            "** TEST FAILED **"
          ],
          "\n",
          &"2026-11-13T16:00:02.0Z #{&1}"
        )

      repos = [%SystemSchema.Repo{name: "default", team: "TP", workspace: %SystemSchema.Repo.Workspace{github: "acme/symphony"}}]
      opts = Keyword.merge(opts, repos: {:ok, repos}, gh_runner: gh(%{jobs: jobs([job("macos e2e", "Run the end-to-end tests")]), log: {xcode_log, 0}}))

      # No clone to read the manifest from: the ticket says why there is no command.
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(), opts) end)
      assert_received {:create, %{description: description}, _opts}

      assert description =~
               "## Reproduce locally\n\n* HomeTests.testDrag(): no scenario of the repository's manifest has an XCUITest suite whose `-scheme` is `SymphonyE2ETests`"

      root = Path.join(System.tmp_dir!(), "main-workflows-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(root) end)
      source = Path.join(root, "source")

      git = fn dir, args ->
        {_output, 0} =
          System.cmd("git", ["-C", dir | args], env: [{"GIT_AUTHOR_NAME", "t"}, {"GIT_AUTHOR_EMAIL", "t@t"}, {"GIT_COMMITTER_NAME", "t"}, {"GIT_COMMITTER_EMAIL", "t@t"}], stderr_to_stdout: true)
      end

      File.mkdir_p!(Path.join(source, ".symphony"))
      git.(root, ["init", "-q", "--bare", "-b", "main", Path.join(root, "origin.git")])
      git.(source, ["init", "-q", "-b", "main"])
      git.(source, ["remote", "add", "origin", Path.join(root, "origin.git")])
      File.write!(Path.join(source, ".symphony/manifest.yml"), File.read!("test/fixtures/remote_run_e2e/mac_repo/.symphony/manifest.yml") |> String.replace("HelloUITests", "SymphonyE2ETests"))
      git.(source, ["add", "."])
      git.(source, ["commit", "-q", "-m", "base"])
      git.(source, ["push", "-q", "-u", "origin", "main"])
      write_workflow_file!(Workflow.workflow_file_path(), workspace_repo: source, workspace_strategy: "worktree")

      # The failed commit is not in the clone: the base branch's manifest names the product.
      put_fix("backend-ci", %{identifier: "TP-1520", red: true})
      capture_log(fn -> assert {:filed, "TP-1520"} = MainWorkflows.failed(run(), opts) end)
      assert_received {:create, %{description: description}, _opts}

      assert description =~
               "```sh\ncd App && xcodebuild test -project Hello.xcodeproj -scheme SymphonyE2ETests -only-testing:SymphonyE2ETests/HomeTests/testDrag\n```"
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
      refute_received {:move, _identifier, _target}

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

    test "a poll that read a fix before a new failure was recorded leaves the new failure red", %{opts: opts} do
      newer = %{identifier: "TP-1600", sha: "1111111122222222333333334444444455555555", number: 3013, attempt: 1, red: true}
      meanwhile = fn workflow -> Process.put(:meanwhile, fn -> put_fix(workflow, newer) end) end

      # The terminal ticket's read is made before the lock; the failure recorded meanwhile stays.
      put_fix("backend-ci", %{identifier: "TP-1520", sha: @sha, number: 3012, attempt: 1, red: true})
      put_issue("TP-1520", "Done")
      meanwhile.("backend-ci")
      log = capture_log(fn -> assert MainWorkflows.reconcile([], "symphony", Keyword.put(opts, :store, MeanwhileStore)) == :ok end)
      refute log =~ "no longer red"
      assert fix_of("symphony", "backend-ci") == newer

      # So does the release gate's, against the build read before the lock.
      put_fix("release", %{identifier: "TP-1520", sha: @sha, number: 950, attempt: 1, red: true})
      put_build(@sha, %{state: :built, attempt: 2})
      meanwhile.("release")
      log = capture_log(fn -> assert MainWorkflows.reconcile([%{identifier: "TP-1520"}], "symphony", Keyword.put(opts, :run_store, MeanwhileStore)) == :ok end)
      refute log =~ "passed"
      refute_received {:attach, _identifier, _body}
      assert fix_of("symphony", "release") == newer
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
      assert log =~ "The release gate passed when rerun on 9f54098b"
      assert MainWorkflows.fix_ticket?("symphony", "TP-1520")
      assert_received {:attach, "TP-1520", body}
      assert body =~ "The release gate passed when the run that failed was run again on the same commit `9f54098b`"
      assert body =~ "The step “Test the update” failed and then passed: it is flaky."
      assert_received {:retitle, "TP-1520", "Flaky in CI: Test the update (the release gate)"}
      assert_received {:move, "TP-1520", :end}

      # A fix record kept before attempts were kept: any pass of the failed commit is a rerun.
      put_fix("release", %{identifier: "TP-1520", sha: @sha, number: 950, red: true})
      capture_log(fn -> assert MainWorkflows.passed(build(), opts) == :green end)
      assert_received {:retitle, "TP-1520", "Flaky in CI: the job “release gate” (the release gate)"}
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
      assert log =~ "The release gate passed when rerun on 9f54098b"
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
