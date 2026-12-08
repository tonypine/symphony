defmodule SymphonyElixir.RemoteRuns.QaPassTest do
  # A QA pass that goes to a host (SymphonyElixir.RemoteRuns.QaPass): dispatched once the guards on
  # this Mac let it go (SymphonyElixir.QaVerification), and its verdict applied from the run's end as
  # a pass on this Mac is applied.
  use SymphonyElixir.TestSupport
  import SymphonyElixir.QaVerificationSupport

  alias SymphonyElixir.{HostDispatchDouble, QaVerification, TicketEvents, TicketPullRequest}
  alias SymphonyElixir.QaVerificationSupport.{FakeFixer, SkipPolicy}
  alias SymphonyElixir.RemoteRuns.{FinishedRun, HostRun, QaPass}

  @repo_key "repo-qa-verification"
  @issue_id "issue-qa-verification"
  @pr_url "https://github.com/acme/repo/pull/816"
  @profile %{kind: :qa, harness: "claude", model: "claude-test", effort: nil}

  setup do
    :ok = RunStore.clear()
    write_workflow_file!(Workflow.workflow_file_path())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    HostDispatchDouble.install()
    :ok = put_ticket_record(@issue_id, @repo_key)
    :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url, branch: "auto/TP-816"})

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
      RunStore.clear()
    end)

    :ok
  end

  defp pass(head), do: %{head: head, pr_url: @pr_url, playbooks: ["cli"], environments: nil, checks: [], unprovable: %{unselected: [], dev_server_ruled_out: nil}}

  defp pass_end(verdict, extra \\ %{}), do: Map.merge(%{verdict: verdict, gaps: [], app_started: true, error: nil, files: %{}}, extra)

  defp apply_pass(pass_end, head \\ String.duplicate("c", 40)) do
    opts = [settings: settings!(), repo_key: @repo_key, run_id: "run-qa", fixer: FakeFixer, symphony_repo_key: "repo-symphony"]
    QaVerification.apply_host_pass(issue(), pass(head), pass_end, opts)
  end

  @passed %{"verdict" => "pass", "summary" => "Every journey worked.", "steps" => [%{"name" => "Open the page", "status" => "pass"}]}

  describe "the guards before dispatch" do
    test "let a pass go to a host: it carries the job's prompt, the pass and its head's branch, and waits for its end" do
      {workspace, head} = git_workspace!()
      task = Task.async(fn -> run(workspace, qa_on_host: true, run_profile: @profile, qa_steps: []) end)

      assert_receive {:host_dispatched, run_id, ticket, :qa, opts}, 10_000
      assert ticket == %{repo_key: @repo_key, issue_id: @issue_id, identifier: "TP-816"}
      assert %{head: ^head, pr_branch: "auto/TP-816", playbooks: ["cli"], checks: []} = opts[:qa]
      assert opts[:branch] == "qa/TP-816"
      assert opts[:qa_steps] == []
      assert opts[:prompt] =~ "## This pass runs on a host"

      :ok = HostRun.notify_end(run_id, :decided)
      assert Task.await(task) == :ok
    end

    test "send the steps of phases.qa, and no branch when the pull request names none" do
      {workspace, _head} = git_workspace!()
      :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url})
      task = Task.async(fn -> run(workspace, qa_on_host: true, run_profile: @profile) end)

      assert_receive {:host_dispatched, run_id, _ticket, :qa, opts}, 10_000
      assert %{pr_branch: nil} = opts[:qa]
      assert opts[:qa_steps] == SymphonyElixir.PhaseSteps.steps(:qa)

      :ok = HostRun.notify_end(run_id, :decided)
      assert Task.await(task) == :ok
    end

    test "that end the pass dispatch nothing" do
      {workspace, _head} = git_workspace!()

      assert :ok = run(workspace, qa_on_host: true, run_profile: @profile, qa_policy: SkipPolicy)
      refute_received {:host_dispatched, _run_id, _ticket, _kind, _opts}
    end

    test "ask the dispatcher whether the pass goes to a host; a ticket with no repository stays here" do
      refute QaPass.on_host?(issue(), [])
      HostDispatchDouble.qa_on_host(true)
      assert QaPass.on_host?(issue(), [])
      refute QaPass.on_host?(issue("QA", %{repo_key: nil}), [])
      refute QaPass.on_host?(issue(), qa_on_host: false)
    end
  end

  describe "a verdict from a host" do
    test "a pass moves to Merging, its gaps listed apart in the report" do
      gaps = [%{tool: "ui_drag", adapter: "web-playwright", reason: "no drag here"}]
      assert :ok = apply_pass(pass_end(@passed, %{gaps: gaps}))

      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** pass → Merging"
      assert report =~ "### Gaps (not failures)\n\n- `ui_drag` on web-playwright: no drag here\n"
    end

    test "a fail sends the ticket to Rework" do
      failed = %{"verdict" => "fail", "summary" => "Broken.", "steps" => [%{"name" => "Save", "status" => "fail", "details" => "no row"}], "findings" => ["Saving shows no row."]}
      assert :ok = apply_pass(pass_end(failed))
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
    end

    test "a pass with nothing on screen to judge rests on an app having started" do
      none = %{"verdict" => "pass", "summary" => "Nothing to see.", "scope" => "none", "reason" => "a server-only change", "steps" => []}

      assert :ok = apply_pass(pass_end(none, %{app_started: false}))
      refute_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, rerunning}
      assert rerunning =~ "inconclusive"

      assert :ok = apply_pass(pass_end(none))
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
    end

    test "a run that ended without a verdict, or with one the tool would refuse, is a block naming why" do
      for {pass_end, why} <- [
            {pass_end(nil, %{error: "the sandbox ran out of memory"}), "the sandbox ran out of memory"},
            {pass_end(nil), "its agent never called qa_verdict"},
            {pass_end(%{"verdict" => "maybe"}), "the recorded verdict is not one: `verdict` must be one of pass, fail or blocked."}
          ] do
        assert :ok = apply_pass(pass_end)
        refute_received {:memory_tracker_state_update, @issue_id, _state}
        assert_received {:memory_tracker_comment, @issue_id, report}
        assert report =~ "the QA run on its host ended without a verdict: #{why}", why
        flush_comments()
      end
    end
  end

  describe "the run's end" do
    defp spec(head), do: %{kind: "qa", ticket: %{repo_key: @repo_key, issue_id: @issue_id}, qa: pass(head)}

    defp await_end(run_id) do
      {:ok, _owner} = Registry.register(HostRun, run_id, nil)
      :ok
    end

    test "applies the verdict the runner held, with the evidence its notes name, records the decision and tells the waiting task" do
      head = String.duplicate("d", 40)
      await_end("run-qa")

      {:ok, _note} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "QA picture: qa-evidence/open.png"}, run_id: "run-qa", artifacts: ["artifact-open"])
      verdict = put_in(@passed, ["steps", Access.at(0), "evidence"], ["qa-evidence/open.png"])
      payload = %{"outcome" => "passed", "qa" => %{"verdict" => verdict, "gaps" => [%{"tool" => "ui_drag", "adapter" => "web-playwright", "reason" => "no drag"}], "app_started" => true}}

      fetch_issue = fn @issue_id -> {:ok, issue()} end
      assert QaPass.apply_end("run-qa", spec(head), payload, fetch_issue: fetch_issue, settings: settings!()) == :decided

      assert_received {HostRun, "run-qa", :decided}
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "artifact-open"
      assert report =~ "`ui_drag` on web-playwright: no drag"
      assert [%{payload: %{result: "decided", run_id: "run-qa"}}] = TicketEvents.query(@issue_id, types: ["run.decided"])
    end

    test "a ticket it cannot read fails the decision; a stopped run applies nothing" do
      await_end("run-qa")

      fetch_issue = fn _id -> {:error, :gone} end
      failed_end = %{outcome: "failed", error: "boom"}
      assert QaPass.apply_end("run-qa", spec("e"), failed_end, fetch_issue: fetch_issue, settings: settings!()) == :failed
      assert_received {HostRun, "run-qa", {:failed, failed}}
      assert failed =~ ":gone"
      assert [%{payload: %{result: "failed"}}] = TicketEvents.query(@issue_id, types: ["run.decided"])

      refused = %{spec("e") | ticket: %{repo_key: "", issue_id: @issue_id}}
      opts = [fetch_issue: fetch_issue, settings: settings!()]
      log = capture_log(fn -> assert QaPass.apply_end("run-refused", refused, %{outcome: "failed"}, opts) == :failed end)
      assert log =~ "The decision on QA run run-refused was not recorded"

      assert QaPass.apply_end("run-qa", spec("e"), %{"outcome" => "stopped", "error" => "stopped by you"}) == :skipped
      assert_received {HostRun, "run-qa", {:ended, "stopped", "stopped by you"}}
      refute_received {:memory_tracker_state_update, _issue_id, _state}
    end

    test "FinishedRun hands a QA run's end to the pass" do
      await_end("run-qa")
      assert FinishedRun.start("run-qa", spec("f"), %{"outcome" => "stopped"}) == :ok
      assert_receive {HostRun, "run-qa", {:ended, "stopped", nil}}
    end
  end

  defp flush_comments do
    receive do
      {:memory_tracker_comment, @issue_id, _comment} -> flush_comments()
    after
      0 -> :ok
    end
  end
end
