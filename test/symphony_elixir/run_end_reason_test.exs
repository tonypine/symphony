defmodule SymphonyElixir.RunEndReasonTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentRunner.RunFailedError
  alias SymphonyElixir.RunEndReason

  @host %{host_name: "symphony-host"}

  defp lost(ended_because, extra \\ %{}),
    do: RunEndReason.describe({:host_run_ended, "lost", "raw"}, Map.put(@host, :run_finished, Map.merge(%{"ended_because" => ended_because}, extra)))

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
    end

    test "lost with no recorded cause, and a runner status that is not words, read as the runner stopping" do
      assert lost(nil) == "The runner on symphony-host stopped before it reported."
      assert lost("runner_ended", %{"runner_status" => "{:exit, 1}"}) == "The runner on symphony-host stopped before it reported."
    end

    test "the payload's fields are read with atom keys too" do
      context = Map.put(@host, :run_finished, %{ended_because: "runner_ended", runner_status: "exit status 1"})
      assert RunEndReason.describe({:host_run_ended, "lost", nil}, context) == "The runner on symphony-host stopped before it reported, with exit status 1."
    end

    test "the runner's own ends" do
      assert RunEndReason.describe({:host_run_ended, "failed", "step tests failed"}, @host) == "The run failed on symphony-host."
      assert RunEndReason.describe({:host_run_ended, "cancelled", nil}, @host) == "The run on symphony-host was cancelled."
      assert RunEndReason.describe({:host_run_ended, "stopped", nil}, @host) == "The run on symphony-host was stopped."
      assert RunEndReason.describe({:host_run_ended, nil, nil}, @host) == "The run on symphony-host ended without passing."

      stopped_silent = Map.put(@host, :run_finished, %{"ended_because" => "host_silent"})
      assert RunEndReason.describe({:host_run_ended, "stopped", nil}, stopped_silent) == "Symphony-host stopped reporting, so the run was stopped."
    end

    test "an unknown host reads as its host" do
      assert RunEndReason.describe({:host_run_ended, "failed", nil}) == "The run failed on its host."
      assert RunEndReason.describe({:host_run_ended, "failed", nil}, %{host_name: "", run_finished: "not a map"}) == "The run failed on its host."
    end

    test "the reason inside the runner's exception, a QA pass's error and a held pull request run" do
      reason = {:host_run_ended, "lost", "The runner of run 01M9 on host symphony-host ended (exit status 1)"}
      wrapped = {RunFailedError.exception(issue_context: "issue_id=01M9 issue_identifier=SY-17", reason: reason), []}
      context = Map.put(@host, :run_finished, %{"ended_because" => "runner_ended", "runner_status" => "exit status 1"})

      assert RunEndReason.host_run_end?(wrapped)
      assert RunEndReason.describe(wrapped, context) == "The runner on symphony-host stopped before it reported, with exit status 1."
      qa_failure = RunFailedError.exception(issue_context: "issue_id=x", reason: {:host_run_failed, reason})
      assert RunEndReason.describe(qa_failure, context) =~ "stopped before it reported"
      refute RunEndReason.host_run_end?(:killed)

      assert RunEndReason.describe({:host_held_pull_request_run, {:host_held, :no_free_slot}}) == "The run is held: every host that takes its runs is full."
    end

    test "the other host run ends" do
      assert RunEndReason.describe({:host_run_undecided, "Run x ended"}) == "The run ended, but Symphony could not decide what comes after it."
      assert RunEndReason.describe({:host_dispatch_failed, :no_host}) == "Symphony could not send the run to a host."
      assert RunEndReason.describe({:orchestrator_down, :killed}) == "Symphony restarted while the run was waiting on its host."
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
      {{:exit_status, 7, %{stderr: "fatal"}}, "The agent's process exited with status 7."},
      {{:exit_status, 2}, "The agent's process exited with status 2."},
      {:turn_timeout, "The agent's turn took longer than its time limit."},
      {:response_timeout, "The agent stopped answering."},
      {{:turn_failed, %{"error" => "x"}}, "The agent's turn failed."},
      {{:turn_cancelled, nil}, "The agent's turn was cancelled."},
      {{:turn_input_required, %{}}, "The agent asked for input that no one can give during a run."},
      {{:agent_command_not_found, "claude"}, "The agent's command is not installed where the run ran."},
      {{:agent_command_start_failed, "enoent"}, "The agent's command did not start."},
      {:timeout, "The run took longer than its time limit."},
      {{:timeout, {GenServer, :call, []}}, "The run took longer than its time limit."},
      {:killed, "The run's process was killed."},
      {{:workspace_hook_timeout, "after_create", 1_000}, "A workspace hook took longer than its time limit."},
      {{:workspace_hook_failed, "after_create", 1, "boom"}, "A workspace hook failed."},
      {{:workspace_sync_failed, :diverged}, "Symphony could not bring the run's workspace up to date."},
      {{:workspace_prepare_failed, "host", 1, "out"}, "Symphony could not prepare the run's workspace."},
      {{:workspace_outside_root, "/a", "/b"}, "The run's workspace is outside the workspace root, so Symphony refused it."},
      {{:dependency_audit_failed, :x}, "The dependency audit before the run failed."},
      {{:ticket_repo, {:ticket_has_no_repo, "01M9"}}, "Its ticket names no repository."},
      {{:ticket_repo, {:repo_not_configured, "api"}}, "Its ticket's repository is not set up in Symphony."},
      {{:ticket_repo, :unreadable}, "Symphony could not tell which repository its ticket belongs to."},
      {{%RuntimeError{message: "boom"}, []}, "The run stopped on an error inside Symphony; its log has the details."}
    ]

    for {reason, sentence} <- expected, do: assert(RunEndReason.describe(reason) == sentence, inspect(reason))
  end

  test "an agent that could not sign in says so" do
    assert RunEndReason.describe({:model_api_unreachable, %{cause: :sign_in}}) == "The agent could not sign in to its model provider."
  end

  test "a reason with no sentence reads as the unknown one, with no term in it" do
    for reason <- [:boom, {:something_new, %{id: "01M9"}}, "text", {}, {"tag", 1}, 42] do
      assert RunEndReason.describe(reason) == RunEndReason.unknown_reason_sentence()
    end

    refute RunEndReason.unknown_reason_sentence() =~ ~r/[{}:%]|issue_id/
  end

  test "a sentence is bound, cut at a word" do
    long_host = String.duplicate("very-long-host-name ", 10) |> String.trim()
    sentence = RunEndReason.describe({:host_run_ended, "failed", nil}, %{host_name: long_host})

    assert String.length(sentence) <= RunEndReason.max_length()
    assert String.ends_with?(sentence, "name…")

    one_word = String.duplicate("x", 300)
    cut = RunEndReason.describe({:host_run_ended, "failed", nil}, %{host_name: one_word})
    assert cut == "The run failed on…"
  end

  test "a run's failure keeps its reason as data, and the log's line with its ticket and raw term as its message" do
    error = assert_raise RunFailedError, fn -> raise RunFailedError, issue_context: "issue_id=1 issue_identifier=SY-1", reason: {:turn_failed, :x} end
    assert error.reason == {:turn_failed, :x}
    assert Exception.message(error) == "Agent run failed for issue_id=1 issue_identifier=SY-1: {:turn_failed, :x}"
  end

  test "the end kinds a host run's run.finished takes" do
    assert "runner_ended" in RunEndReason.ended_because_values()
  end
end
