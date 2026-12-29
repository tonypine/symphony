defmodule SymphonyElixir.ErrorSentenceTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentRunner.RunFailedError
  alias SymphonyElixir.ErrorSentence

  @host %{host_name: "symphony-host"}

  defp lost(ended_because, extra \\ %{}),
    do: ErrorSentence.describe({:host_run_ended, "lost", "raw"}, Map.put(@host, :run_finished, Map.merge(%{"ended_because" => ended_because}, extra)))

  describe "a run on a host" do
    test "lost: each way Symphony ended it reads as its own sentence" do
      assert lost("runner_ended", %{"runner_status" => "exit status 137"}) == "The runner on symphony-host stopped before it reported, with exit status 137."
      assert lost("runner_ended") == "The runner on symphony-host stopped before it reported."
      assert lost("runner_ended", %{"runner_status" => "signal: killed"}) == "The runner on symphony-host stopped before it reported, with signal: killed."
      assert lost("start_declined") == "Symphony-host declined to start the run."
      assert lost("runner_unreached") == "The runner on symphony-host never reached Symphony."
      assert lost("runner_gone") == "The runner on symphony-host is gone, so the run cannot report."
      assert lost("run_missing") == "Symphony-host has no trace of the run: its sandbox is gone."
      assert lost("host_silent") == "Symphony-host stopped reporting, so the run was lost."
      assert lost("reports_refused") == "Symphony could not store the run's reports, so the run could not report its end."
      assert lost("host_recreated") == "Symphony-host was recreated, and the run's sandbox with it."
      assert lost("host_restarted") == "Symphony-host restarted under the run."

      assert ErrorSentence.describe({:host_restarted, "raw"}, @host) == "Symphony-host restarted under the run, and the next run goes on from where it stopped."

      interrupted = Map.put(@host, :run_finished, %{"ended_because" => "symphony_unreachable"})
      assert ErrorSentence.describe({:host_run_ended, "stopped", "raw"}, interrupted) == "Symphony-host could not reach Symphony for too long, so the run was interrupted."

      assert ErrorSentence.describe({:symphony_unreachable, "raw"}, @host) ==
               "Symphony-host could not reach Symphony for too long, so the run was interrupted, and the next run goes on from where it stopped."
    end

    test "lost with no recorded cause, and a runner status that is not words, read as the runner stopping" do
      assert lost(nil) == "The runner on symphony-host stopped before it reported."
      assert lost("runner_ended", %{"runner_status" => "{:exit, 1}"}) == "The runner on symphony-host stopped before it reported."
    end

    test "the payload's fields are read with atom keys too" do
      context = Map.put(@host, :run_finished, %{ended_because: "runner_ended", runner_status: "exit status 1"})
      assert ErrorSentence.describe({:host_run_ended, "lost", nil}, context) == "The runner on symphony-host stopped before it reported, with exit status 1."
    end

    test "the runner's own ends" do
      assert ErrorSentence.describe({:host_run_ended, "failed", "The agent's turn failed: command timeout"}, @host) ==
               "The run failed on symphony-host. The agent's turn failed: command timeout."

      assert ErrorSentence.describe({:host_run_ended, "failed", "npm error code E401\n`npm ci` exited with status 1\n"}, @host) ==
               "The run failed on symphony-host. `npm ci` exited with status 1."

      assert ErrorSentence.describe({:host_run_ended, "failed", " "}, @host) == "The run failed on symphony-host."
      assert ErrorSentence.describe({:host_run_ended, "cancelled", nil}, @host) == "The run on symphony-host was cancelled."
      assert ErrorSentence.describe({:host_run_ended, "stopped", nil}, @host) == "The run on symphony-host was stopped."
      assert ErrorSentence.describe({:host_run_ended, nil, nil}, @host) == "The run on symphony-host ended without passing."

      assert lost("out_of_memory") == "Symphony-host ran out of memory for its runs and stopped this one."
      assert lost("out_of_memory", %{"memory_used_mb" => 5210}) == "Symphony-host ran out of memory for its runs and stopped this one, which used 5,210 MB."
      stopped = %{memory_used_mb: 5210, memory_guaranteed_mb: 3072, ended_because: "out_of_memory"}
      used = "Symphony-host ran out of memory for its runs and stopped this one, which used 5,210 MB and is guaranteed 3,072 MB."
      assert ErrorSentence.describe({:host_run_ended, "lost", "raw"}, Map.put(@host, :run_finished, stopped)) == used
      assert ErrorSentence.describe({:out_of_memory, "raw"}, Map.put(@host, :run_finished, stopped)) == used
      assert lost("host_full") == "Symphony-host had no place left for the run."
      stopped_silent = Map.put(@host, :run_finished, %{"ended_because" => "host_silent"})
      assert ErrorSentence.describe({:host_run_ended, "stopped", nil}, stopped_silent) == "Symphony-host stopped reporting, so the run was stopped."
    end

    test "an unknown host reads as its host" do
      assert ErrorSentence.describe({:host_run_ended, "failed", nil}) == "The run failed on its host."
      assert ErrorSentence.describe({:host_run_ended, "failed", nil}, %{host_name: "", run_finished: "not a map"}) == "The run failed on its host."
    end

    test "the reason inside the runner's exception, a QA pass's error and a held pull request run" do
      reason = {:host_run_ended, "lost", "The runner of run 01M9 on host symphony-host ended (exit status 1)"}
      wrapped = {RunFailedError.exception(issue_context: "issue_id=01M9 issue_identifier=SY-17", reason: reason), []}
      context = Map.put(@host, :run_finished, %{"ended_because" => "runner_ended", "runner_status" => "exit status 1"})

      assert ErrorSentence.host_run_end?(wrapped)
      assert ErrorSentence.describe(wrapped, context) == "The runner on symphony-host stopped before it reported, with exit status 1."
      qa_failure = RunFailedError.exception(issue_context: "issue_id=x", reason: {:host_run_failed, reason})
      assert ErrorSentence.describe(qa_failure, context) =~ "stopped before it reported"
      refute ErrorSentence.host_run_end?(:killed)

      assert ErrorSentence.describe({:host_held_pull_request_run, {:host_held, :no_free_slot}}) == "The run is held: every host that takes its runs is full."
    end

    test "the other host run ends" do
      assert ErrorSentence.describe({:host_run_undecided, "Run x ended"}) == "The run ended, but Symphony could not decide what comes after it."
      assert ErrorSentence.describe({:host_dispatch_failed, :no_host}) == "Symphony could not send the run to a host."
      assert ErrorSentence.describe({:orchestrator_down, :killed}) == "Symphony restarted while the run was waiting on its host."
    end
  end

  test "the agent's and the run's own ends" do
    expected = [
      {{:usage_limited, %{}}, "The agent reached its provider's usage limit."},
      {{:model_api_unreachable, %{error: "ENOTFOUND"}}, "The agent could not reach the model API."},
      {{:budget_exhausted, %{limit: 10_000, tokens: %{total_tokens: 12_000}}}, "The run spent its token budget of 10k tokens."},
      {{:ci_pending, %{sha: "abc", runs: []}}, "The run ended to wait for CI, which was still running."},
      {{:ci_pending, %{sha: "8f89fc0411dc", runs: [%{workflow_name: "macos"}, %{workflow_name: nil}]}}, "The run ended to wait for CI, still running: macos, a workflow."},
      {{:instructions_behind, %{commit: "abc"}}, "The run's instructions need a newer Symphony build, so it waits for that build."},
      {{:workflow_unrenderable, %{error: "unknown variable `run.phase`", rendering: "ab12"}}, "The repository's WORKFLOW.md can't be rendered: unknown variable `run.phase`."},
      {{:linear_unavailable, {:http, 503}}, "Linear could not be reached."},
      {{:setup_block, {:verification_failed, :health_timeout}}, "The verification dev server did not pass its health check in time."},
      {{:setup_block, {:verification_failed, {:dev_server_build_failed, 127}}}, "The verification dev server's build ran a command the sandbox does not have."},
      {{:setup_block, {:verification_failed, {:dev_server_build_failed, 2}}}, "The verification dev server's build failed with exit status 2."},
      {{:setup_block, {:verification_failed, :dev_server_build_timeout}}, "The verification dev server's build took longer than its time limit."},
      {{:setup_block, {:verification_failed, {:dev_server_exit, 1}}}, "The verification dev server exited with status 1 before it was healthy."},
      {{:setup_block, {:verification_failed, {:dev_server_not_on_socket, "/tmp/s"}}}, "The verification dev server did not start, so the run could not set up."},
      {{:setup_block, :other}, "The verification dev server did not start, so the run could not set up."},
      {{:tool_failure_circuit_breaker, %{count: 3}}, "The agent repeated a failing tool call until Symphony stopped it."},
      {{:port_exit, 1, %{stderr: "fatal: missing --verbose flag"}}, "The agent's process exited with status 1."},
      {{:port_exit, :epipe, %{stderr: "fatal: no such subcommand"}}, "The agent's process ended while Symphony was writing to it."},
      {{:port_exit, :epipe}, "The agent's process ended while Symphony was writing to it."},
      {{:exit_status, 7, %{stderr: "fatal"}}, "The agent's process exited with status 7."},
      {{:exit_status, 2}, "The agent's process exited with status 2."},
      {{:resume_not_found, %{session_id: "s-0", message: "No conversation found with session ID: s-0"}},
       "The agent could not resume its saved session s-0: Claude Code found no conversation with that id."},
      {:turn_timeout, "The agent's turn took longer than its time limit."},
      {:answer_cut, "The agent's answer ran past the model's length limit."},
      {:response_timeout, "The agent stopped answering."},
      {{:turn_failed, %{"error" => "x"}}, "The agent's turn failed."},
      {{:turn_cancelled, nil}, "The agent's turn was cancelled."},
      {{:turn_input_required, %{}}, "The agent asked for input that no one can give during a run."},
      {{:agent_command_not_found, "claude"}, "The agent's command is not installed where the run ran."},
      {{:agent_command_start_failed, "enoent"}, "The agent's command did not start."},
      {:timeout, "It took longer than its time limit."},
      {{:timeout, {GenServer, :call, []}}, "It took longer than its time limit."},
      {:killed, "Its process was killed."},
      {{:workspace_hook_timeout, "after_create", 1_000}, "A workspace hook took longer than its time limit."},
      {{:workspace_hook_failed, "after_create", 1, "boom"}, "A workspace hook failed."},
      {{:workspace_sync_failed, :diverged}, "Symphony could not bring the run's workspace up to date."},
      {{:workspace_prepare_failed, "host", 1, "out"}, "Symphony could not prepare the run's workspace."},
      {{:workspace_outside_root, "/a", "/b"}, "The run's workspace is outside the workspace root, so Symphony refused it."},
      {{:dependency_audit_failed, :x}, "The dependency audit before the run failed."},
      {{:ticket_repo, {:ticket_has_no_repo, "01M9"}}, "Its ticket names no repository."},
      {{:ticket_repo, {:repo_not_configured, "api"}}, "Its ticket's repository is not set up in Symphony."},
      {{:ticket_repo, :unreadable}, "Symphony could not tell which repository its ticket belongs to."},
      {{%RuntimeError{message: "boom"}, []}, "Symphony hit an error in its own code; its log has the details."}
    ]

    for {reason, sentence} <- expected, do: assert(ErrorSentence.describe(reason) == sentence, inspect(reason))
  end

  test "an agent that could not sign in says so" do
    assert ErrorSentence.describe({:model_api_unreachable, %{cause: :sign_in}}) == "The agent could not sign in to its model provider."
  end

  test "a reason with no sentence reads as the unknown one, with no term in it" do
    for reason <- [:boom, {:something_new, %{id: "01M9"}}, "text", {}, {"tag", 1}, 42] do
      assert ErrorSentence.describe(reason) == ErrorSentence.unknown_reason_sentence()
    end

    refute ErrorSentence.unknown_reason_sentence() =~ ~r/[{}:%]|issue_id/
  end

  test "a sentence is bound, cut at a word" do
    long_host = String.duplicate("very-long-host-name ", 10) |> String.trim()
    sentence = ErrorSentence.describe({:host_run_ended, "failed", nil}, %{host_name: long_host})

    assert String.length(sentence) <= ErrorSentence.max_length()
    assert String.ends_with?(sentence, "name…")

    one_word = String.duplicate("x", 300)
    cut = ErrorSentence.describe({:host_run_ended, "failed", nil}, %{host_name: one_word})
    assert cut == "The run failed on…"
  end

  test "a run's failure keeps its reason as data, and the log's line with its ticket and raw term as its message" do
    error = assert_raise RunFailedError, fn -> raise RunFailedError, issue_context: "issue_id=1 issue_identifier=SY-1", reason: {:turn_failed, :x} end
    assert error.reason == {:turn_failed, :x}
    assert Exception.message(error) == "Agent run failed for issue_id=1 issue_identifier=SY-1: {:turn_failed, :x}"
  end

  test "the end kinds a host run's run.finished takes" do
    assert "runner_ended" in ErrorSentence.ended_because_values()
  end

  describe "Symphony's other errors" do
    test "Linear's and GitHub's" do
      expected = [
        {{:linear_api_status, 429, %{}}, "Linear could not be reached."},
        {{:linear_api_status, 503, "busy"}, "Linear could not be reached."},
        {{:linear_api_status, 400, %{}}, "Linear refused the request (HTTP status 400)."},
        {{:linear_api_request, :econnrefused}, "Linear could not be reached."},
        {%Req.TransportError{reason: :closed}, "The connection closed before an answer came."},
        {%Req.TransportError{reason: :nxdomain}, "The connection failed before an answer came."},
        {%Req.HTTPError{protocol: :http2, reason: :unprocessed}, "The connection failed before an answer came."},
        {{:linear_unavailable, :timeout}, "Linear could not be reached."},
        {:linear_unavailable, "Linear could not be reached."},
        {{:linear_graphql_errors, [%{}]}, "Linear refused the request."},
        {:missing_linear_api_token, "Symphony has no Linear API token."},
        {{:state_not_found, "In Progress"}, "Linear has no state named “In Progress”."},
        {{:gh_failed, 1, "boom"}, "A GitHub command failed."},
        {{:gh_failed, ["pr", "view", "auto/SY-1"], 1, "no pull requests found for branch \"auto/SY-1\""}, "No pull request for this branch yet."},
        {{:gh_failed, ["pr", "view"], 1, "HTTP 502"}, "A GitHub command failed."},
        {:rate_limited, "The rate limit was reached, so Symphony waits."},
        {:enospc, "The disk is full."},
        {%RuntimeError{message: "boom"}, "Symphony hit an error in its own code; its log has the details."}
      ]

      for {reason, sentence} <- expected, do: assert(ErrorSentence.describe(reason) == sentence, inspect(reason))
    end

    test "a tag with no sentence reads as the known error it wraps, and a wrapping tag prefers it" do
      assert ErrorSentence.describe({:error, :busy}) == "Another Symphony task held its lock."
      assert ErrorSentence.describe({:store_failed, "id", {:error, :disk_full}}) == "The disk is full."
      assert ErrorSentence.describe({:store_failed, "id", :nope}) == ErrorSentence.unknown_reason_sentence()

      assert ErrorSentence.describe({:pushed_head_handoff_failed, {:handoff_signal_missing, "In Review"}}) ==
               "The run did not say it was ready to hand off."

      assert ErrorSentence.describe({:pushed_head_handoff_failed, :nope}) == "Symphony could not move the ticket to Code Review."
    end

    test "a failure reads as what failed, then why; an unknown why goes to the log" do
      assert ErrorSentence.describe_failure("Symphony could not start the run.", {:gh_failed, 1, "x"}) ==
               "Symphony could not start the run. A GitHub command failed."

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert ErrorSentence.describe_failure("Symphony could not start the run.", {:weird, %{id: "01M9"}}) ==
                   "Symphony could not start the run. Its log has the details."
        end)

      assert log =~ ~s(Symphony could not start the run. reason={:weird, %{id: "01M9"}})
      assert String.length(ErrorSentence.describe_failure(String.duplicate("word ", 40), :enospc)) <= ErrorSentence.max_length()
    end

    test "a lock, a service, a permission and a process each name what they are" do
      assert ErrorSentence.describe(:busy) == "Another Symphony task held its lock."
      assert ErrorSentence.describe(:unavailable) == "The Symphony service it called was not running."
      assert ErrorSentence.describe(:forbidden) == "Symphony's GitHub token lacks the permission."
      assert ErrorSentence.describe(:eacces) == "The file system denied Symphony access to a file it needed."
      assert ErrorSentence.describe(:noproc) == "A Symphony process it called was not running."
      assert ErrorSentence.describe({:noproc, {GenServer, :call, [SymphonyElixir.RunStore, :get, 5_000]}}) == "Symphony's store was not running."
      ci_poller_down = {:task_exit, {:noproc, {GenServer, :call, [SymphonyElixir.Dispatch.CiPoller, :x]}}}
      assert ErrorSentence.describe(ci_poller_down) == "Symphony's ci poller was not running."
      assert ErrorSentence.describe({:noproc, {GenServer, :call, [:symphony_pubsub, :x]}}) == "Symphony's symphony pubsub was not running."
      assert ErrorSentence.describe({:http_status, 403, %{}}) == "The service refused it: Symphony lacks the permission (HTTP status 403)."
      assert ErrorSentence.describe({:http_status, 503, ""}) == "The service it called was unavailable (HTTP status 503)."
      assert ErrorSentence.describe(:protected_paths_unread) == "Symphony could not read which paths are protected."

      assert ErrorSentence.describe({:protected_paths_changed, ["WORKFLOW.md", ".github/ci.yml"]}) ==
               "The change touches protected paths, which need your approval: WORKFLOW.md, .github/ci.yml."

      assert ErrorSentence.describe({:not_allowed, "the ledger is closed."}) == "Symphony refused it: the ledger is closed."
    end

    test "a value a person gave is quoted" do
      assert ErrorSentence.quote_value("SY-1") == "“SY-1”"
      assert ErrorSentence.quote_value(42) == "“42”"
      assert ErrorSentence.quote_value(:jira) == "“jira”"
      assert ErrorSentence.quote_value(%{a: 1}) == "that value"
      assert ErrorSentence.quote_value(nil) == "that value"
      assert ErrorSentence.quote_value(String.duplicate("x", 100)) == "“#{String.duplicate("x", 60)}”"
    end
  end

  test "name/1 calls an error by its tag, its text and its numbers, never as an Elixir term" do
    assert ErrorSentence.name("the host was gone.") == "the host was gone"
    assert ErrorSentence.name({:host_not_allowed, "example.com"}) == "host not allowed: example.com"
    assert ErrorSentence.name({:file_upload_status, 500, %{body: "raw"}}) == "file upload status 500"
    assert ErrorSentence.name(%{raw: 1}) == "an error Symphony has no name for"
  end
end
