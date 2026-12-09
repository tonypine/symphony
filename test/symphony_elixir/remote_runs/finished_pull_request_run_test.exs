defmodule SymphonyElixir.RemoteRuns.FinishedPullRequestRunTest do
  # The end of a pull request's run on a host (SymphonyElixir.RemoteRuns.FinishedPullRequestRun):
  # applied to the pull request, through the same `run.finished` report a ticket's run sends, and no
  # ticket is moved.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.RemoteRuns.{FinishedPullRequestRun, FinishedRun, HostRun, Report}
  alias SymphonyElixir.TicketEvents

  @head String.duplicate("e", 40)

  setup do
    :ok = RunStore.clear()
    offline = Application.get_env(:symphony_elixir, :pull_request_run_gh_runner)
    gh(gh_recorder({"", 0}))

    on_exit(fn ->
      Application.put_env(:symphony_elixir, :pull_request_run_gh_runner, offline)
      RunStore.clear()
    end)

    host_id = "host-pr-#{System.unique_integer([:positive])}"
    {:ok, _pending} = CommandStream.connect(host_id, nil)
    %{host_id: host_id}
  end

  # A pull request's run as the Dispatcher keeps it, with the orchestrator's task waiting on it.
  defp pull_request_run!(run_id, host_id) do
    spec = %{
      run_id: run_id,
      host_id: host_id,
      kind: "implementation",
      subject: %{type: "pull_request", repository: "acme/web", number: 7, head_sha: @head},
      ticket: %{repo_key: "default", issue_id: "pr:default:7", identifier: "PR-7"},
      steps: [%{id: "handoff"}]
    }

    :ok = RunStore.put_run_spec(run_id, spec)
    {:ok, _owner} = Registry.register(HostRun, run_id, nil)
    spec
  end

  defp gh(runner), do: Application.put_env(:symphony_elixir, :pull_request_run_gh_runner, runner)

  defp gh_recorder(answer) do
    test = self()

    fn args, _opts ->
      send(test, {:gh, args})
      answer
    end
  end

  test "a passed run's end is a comment on its pull request and the removal of its own sandbox; no ticket moves", %{host_id: host_id} do
    pull_request_run!("pr-default-7-1", host_id)
    report = %{"seq" => 1, "type" => "run.finished", "payload" => %{"run_id" => "pr-default-7-1", "outcome" => "passed", "head" => @head}}

    assert {:ok, 1} = Report.apply("pr-default-7-1", [report])

    assert_receive {HostRun, "pr-default-7-1", :decided}, 2_000
    assert_receive {:gh, ["pr", "comment", "https://github.com/acme/web/pull/7", "--body", _body]}
    assert_receive {CommandStream, :command, %{type: "run.stop", run_id: "pr-default-7-1"}}
    assert_receive {CommandStream, :command, %{type: "run.remove", run_id: "pr-default-7-1"}}
    assert [%{payload: %{run_id: "pr-default-7-1"}}] = TicketEvents.query("pr:default:7", types: ["run.finished"])
    assert [%{payload: %{host_id: ^host_id}}] = TicketEvents.query("pr:default:7", types: ["run.removed"])
    assert TicketEvents.query("pr:default:7", types: ["run.decided", "run.awaiting"]) == []
    assert %{phase: nil} = RunStore.get_ticket_state("pr:default:7")
    assert RunStore.get_run_spec("pr-default-7-1") == nil
  end

  test "the comment names the run, its outcome, its head and a failed run's error, on GitHub or GitHub Enterprise's address", %{host_id: host_id} do
    spec = pull_request_run!("pr-default-7-2", host_id)

    assert FinishedPullRequestRun.apply_end(spec, %{outcome: "passed", head: @head}) == :ok
    assert_receive {:gh, ["pr", "comment", "https://github.com/acme/web/pull/7", "--body", body]}
    assert body =~ "Symphony's run `pr-default-7-2` on this pull request passed, leaving its head at `eeeeeeeeeeee`."
    assert_receive {HostRun, "pr-default-7-2", :decided}

    failed_run = pull_request_run!("pr-default-7-3", host_id)
    payload = %{"outcome" => "failed", "error" => "the tests failed"}

    gh(gh_recorder({"refused", 1}))
    log = capture_log(fn -> assert FinishedPullRequestRun.apply_end(failed_run, payload) == :ok end)

    assert_receive {:gh, ["pr", "comment", "https://github.com/acme/web/pull/7", "--body", failed]}
    assert failed =~ "ended failed."
    assert failed =~ "the tests failed"
    assert log =~ "Symphony could not comment on pull request https://github.com/acme/web/pull/7 at the end of run pr-default-7-3"
    assert_receive {HostRun, "pr-default-7-3", {:ended, "failed", "the tests failed"}}

    assert FinishedPullRequestRun.pull_request_url(%{repository: "github.example.com/acme/web", number: 7}) ==
             "https://github.example.com/acme/web/pull/7"
  end

  test "a repository in nested groups has its address, and one that names no owner has none and is not commented on", %{host_id: host_id} do
    assert FinishedPullRequestRun.pull_request_url(%{repository: "git.example.com/acme/tools/web", number: 7}) ==
             "https://git.example.com/acme/tools/web/pull/7"

    assert FinishedPullRequestRun.pull_request_url(%{repository: "web", number: 7}) == nil

    spec = put_in(pull_request_run!("pr-default-7-6", host_id), [:subject, :repository], "web")
    log = capture_log(fn -> assert FinishedPullRequestRun.apply_end(spec, %{outcome: "passed"}) == :ok end)

    assert log =~ "Run pr-default-7-6's pull request has no address Symphony can read"
    refute_received {:gh, ["pr", "comment" | _rest]}
    assert_receive {HostRun, "pr-default-7-6", :decided}
  end

  test "a run with no outcome and no head says so, and a sandbox the ledger cannot record the removal of is logged", %{host_id: host_id} do
    spec = pull_request_run!("pr-default-7-4", host_id)
    table = :symphony_run_store_ticket_events
    on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
    {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)

    log = capture_log(fn -> assert FinishedPullRequestRun.apply_end(spec, %{}) == :ok end)

    {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_write)
    assert_receive {:gh, ["pr", "comment", _url, "--body", body]}
    assert body =~ "ended without an outcome."
    assert log =~ "The sandbox of run pr-default-7-4 was not removed"
    assert_receive {HostRun, "pr-default-7-4", {:ended, nil, nil}}
  end

  test "FinishedRun applies a pull request's run's end in its task", %{host_id: host_id} do
    spec = pull_request_run!("pr-default-7-5", host_id)

    assert FinishedRun.start("pr-default-7-5", spec, %{outcome: "stopped"}) == :ok

    assert_receive {:gh, ["pr", "comment", _url, "--body", body]}, 2_000
    assert body =~ "ended stopped."
    assert_receive {HostRun, "pr-default-7-5", {:ended, "stopped", nil}}
  end
end
