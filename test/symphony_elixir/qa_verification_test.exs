defmodule SymphonyElixir.QaVerificationTest do
  use SymphonyElixir.TestSupport
  import SymphonyElixir.QaVerificationSupport

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Handoff
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.MergeConfirmation
  alias SymphonyElixir.Pauses
  alias SymphonyElixir.QaVerification
  alias SymphonyElixir.QaVerificationSupport.FailingTracker
  alias SymphonyElixir.QaVerificationSupport.LivePolicy
  alias SymphonyElixir.QaVerificationSupport.NoPlaybookPolicy
  alias SymphonyElixir.QaVerificationSupport.NothingToVerifyPolicy
  alias SymphonyElixir.QaVerificationSupport.SkipPolicy
  alias SymphonyElixir.RunStore
  alias SymphonyElixir.SelfHeal
  alias SymphonyElixir.TicketPullRequest

  @repo_key "repo-qa-verification"
  @issue_id "issue-qa-verification"
  @other_issue_id "issue-qa-verification-other"
  @pr_url "https://github.com/acme/repo/pull/816"
  @base_head "abcdefabcdefabcdefabcdefabcdefabcdefabcd"

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    RunStore.delete_ticket_state(@issue_id)
    RunStore.delete_ticket_state(@other_issue_id)

    # Every QA ticket here has its open pull request; the tests that close it say so.
    :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url})
    :ok = TicketPullRequest.put(@repo_key, @other_issue_id, %{pr_url: "https://github.com/acme/repo/pull/817"})

    on_exit(fn ->
      RunStore.delete_ticket_state(@issue_id)
      RunStore.delete_ticket_state(@other_issue_id)
    end)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
      Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_result)
    end)

    :ok
  end

  defp custom_qa_settings, do: settings!(%{"tracker" => %{"kind" => "memory", "qa_state" => "Verification"}})

  # A fix ticket or a covering ticket is filed: Symphony holds its record.
  defp ticket_record!(id, identifier, phase) do
    record = %{repo_key: @repo_key, issue_id: id, issue_identifier: identifier, title: identifier, phase: phase}
    :ok = RunStore.put_ticket_state(record)
  end

  describe "qa_run?/2" do
    test "is true only for the configured QA state" do
      assert QaVerification.qa_run?(issue(), settings!())
      assert QaVerification.qa_run?(issue(" qa "), settings!())
      assert QaVerification.qa_run?(issue("Verification"), custom_qa_settings())
      refute QaVerification.qa_run?(issue("Code Review"), settings!())
      refute QaVerification.qa_run?(issue("Verification"), settings!())
      refute QaVerification.qa_run?(%Issue{id: "x", state: nil}, settings!())
    end
  end

  describe "journey/2" do
    test "is the ticket's `## User walkthrough` when it has one" do
      assert %{source: "the ticket's `## User walkthrough`", text: "1. Run `symphony check`."} =
               QaVerification.journey(issue())
    end

    test "carries the walkthrough's steps, each QA's while no event proves it: a description's `Proved by:` line proves nothing" do
      :ok = RunStore.clear()

      description = """
      ## User walkthrough

      1. Run `symphony check` → it passes. Proved by: `backend-ci` › `test/mix/tasks/check_test.exs`
      2. Read the output → it reads well. Proved by: `test/mix/tasks/check_test.exs`

      ## Acceptance criteria

      - It works.
      """

      assert %{steps: [%{number: 1, proof: %{by: :qa}, text: first}, %{number: 2, proof: %{by: :qa}}]} =
               QaVerification.journey(issue("QA", %{description: description}))

      assert first == "Run `symphony check` → it passes. Proved by: `backend-ci` › `test/mix/tasks/check_test.exs`"

      assert %{steps: []} = QaVerification.journey(issue("QA", %{description: "## Acceptance criteria\n\n- It works.\n"}))
      assert %{steps: []} = QaVerification.journey(issue("QA", %{description: nil}))
    end

    test "a recorded proof proves its step in a repo with no proof check" do
      :ok = RunStore.clear()
      record_proof!(1, "test/x_test.exs")
      description = "## User walkthrough\n\n1. Run it.\n2. Read it.\n"

      assert %{steps: [%{number: 1, proof: %{by: :test, test: "test/x_test.exs"}}, %{number: 2, proof: %{by: :qa}}]} =
               QaVerification.journey(issue("QA", %{description: description}))
    end

    test "reads the proofs recorded as evidence events, the latest a step's" do
      :ok = RunStore.clear()
      description = "## User walkthrough\n\n1. Run it.\n2. Read it.\n3. Look at it.\n"
      implementation = [actor: {:agent, "run-1", "implementation"}]

      for payload <- [
            %{caption: "step 2", proof: %{step: 2, test: "test/b_test.exs"}},
            %{caption: "a screenshot"},
            %{caption: "step 1", proof: %{step: 1, test: "test/c_test.exs"}},
            %{caption: "step 2 again", proof: %{step: 2, test: "test/d_test.exs"}}
          ] do
        {:ok, _event} = SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "evidence", payload, implementation)
      end

      assert %{
               steps: [
                 %{number: 1, proof: %{by: :test, test: "test/c_test.exs"}},
                 %{number: 2, proof: %{by: :test, test: "test/d_test.exs"}},
                 %{number: 3, proof: %{by: :qa}}
               ]
             } = QaVerification.journey(issue("QA", %{description: description}))

      journey = QaVerification.journey(issue("QA", %{id: nil, description: description}))
      assert %{steps: [%{proof: %{by: :qa}} | _rest]} = journey
    end

    test "a step that quotes a proof line in its prose is QA's to walk, its text whole" do
      description = """
      ## User walkthrough

      1. Let Symphony pick it up. Expected: two steps now end with `Proved by: <test path>` and the third is unchanged.
      2. Write a step ending with `Proved by: ci › test/x_test.exs` in the Symphony repo. Expected: the pre-check fails it.
      """

      :ok = RunStore.clear()

      assert %{steps: [%{number: 1, text: first, proof: %{by: :qa}}, %{number: 2, text: second, proof: %{by: :qa}}]} =
               QaVerification.journey(issue("QA", %{description: description}))

      assert first =~ "and the third is unchanged."
      assert second =~ "Expected: the pre-check fails it."
    end

    test "falls back to the acceptance criteria" do
      description = "Some context.\n\n## Acceptance criteria\n\n- It works.\n- It is fast.\n"

      assert %{source: "the ticket's acceptance criteria", text: "- It works.\n- It is fast."} =
               QaVerification.journey(issue("QA", %{description: description}))
    end

    test "asks the run to derive the journeys when the ticket names none" do
      assert %{source: "the ticket's walkthrough and acceptance criteria", text: nil} =
               QaVerification.journey(issue("QA", %{description: "Just context."}))
    end

    test "handles a heading with no body and a ticket with no description" do
      empty = issue("QA", %{description: "## User walkthrough\n\n## Acceptance criteria\n\n- It works.\n"})

      assert %{source: "the ticket's acceptance criteria", text: "- It works."} = QaVerification.journey(empty)

      assert %{text: nil} = QaVerification.journey(issue("QA", %{description: nil}))
    end
  end

  defp environment_paused! do
    ticket = {:ticket, @repo_key, @issue_id}
    {:ok, _pause} = Pauses.set(ticket, SelfHeal.environment_reason("worker_host"))
    {:ok, _pause} = Pauses.set(ticket, Pauses.ticket_reason(:dependency, "TP-9"))
    assert Pauses.why(ticket) == ["The QA machine is not reachable", "Waiting for TP-9 to finish"]
  end

  describe "run/3" do
    test "manual review on pauses a pass on a merge confirmation instead of moving to Merging" do
      {workspace, head} = git_workspace!()

      assert :ok = run(workspace, settings: settings!(%{"manual_review" => "on"}))

      # The run still happened, and its report is still published: only the step into Merging waits.
      assert_received {:qa_agent_run, job, %Schema{}}
      assert job.sha == head
      refute_received {:memory_tracker_state_update, @issue_id, _state}

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "## Symphony QA Report"

      assert_received {:memory_tracker_comment, @issue_id, request}
      assert request =~ "## Decision needed:"
      assert request =~ "Merge TP-816 (Land the QA state) into its base branch?"
      assert request =~ "Recommendation: every journey verified; ready to merge"
      assert request =~ "the ticket stays in QA until the decision is recorded"

      assert [%{kind: "qa", head_sha: ^head, outcome: "pass"}] = verdicts()

      assert %{confirm: "Merging"} = question = deciding()
      assert MergeConfirmation.confirm_target(question) == "Merging"

      assert [%{name: "qa", details: %{signal: "merge_confirmation", target: "Merging", reason: reason}}] =
               Handoff.signals(@repo_key, @issue_id)

      assert reason == "every journey verified; ready to merge"
    end

    test "a pass with no summary of its own carries its first finding instead" do
      {workspace, _head} = git_workspace!()

      Process.put(
        :qa_agent_result,
        {:ok, %{result: %{verdict: :pass, summary: nil, steps: [], findings: ["a deprecation warning shows"]}, tokens: %{}}}
      )

      assert :ok = run(workspace, settings: settings!(%{"manual_review" => "on"}))

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** pass"

      assert_received {:memory_tracker_comment, @issue_id, request}
      assert request =~ "## Decision needed:"
      assert request =~ "QA: a deprecation warning shows"
    end

    test "a pass already on this head carries the ticket on without a second run" do
      {workspace, head} = git_workspace!()
      :ok = put_verdict(@repo_key, @issue_id, "qa", head, "pass")

      assert :ok = run(workspace, [])

      refute_received {:qa_agent_run, _, _}
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** pass → Merging"
      assert report =~ "carried forward: QA already passed this head"

      # The verdict on record already covers the head: none is added.
      assert [%{kind: "qa", head_sha: ^head, outcome: "pass"}] = verdicts()

      assert [%{name: "qa", details: %{signal: "qa_pass", target: "Merging", carried: true}} | _] =
               Handoff.signals(@repo_key, @issue_id)
    end

    test "a fail verdict carries the report and the ticket to Rework" do
      {workspace, head} = git_workspace!()

      Process.put(
        :qa_agent_result,
        {:ok,
         %{
           result: %{verdict: :fail, summary: "The walkthrough fails.", steps: [], findings: ["`symphony check` exits 1"]},
           tokens: %{input: 1, output: 1}
         }}
      )

      assert :ok = run(workspace, [])

      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** fail → Rework"

      assert [%{head_sha: ^head, outcome: "fail"}] = verdicts()

      assert [%{name: "qa", details: %{signal: "qa_fail", reason: "`symphony check` exits 1"}}] =
               Handoff.signals(@repo_key, @issue_id)
    end

    test "a pass verdict ran on a working QA environment: the pause reason self-heal set for it clears (TP-1250)" do
      {workspace, _head} = git_workspace!()
      environment_paused!()

      assert :ok = run(workspace, [])
      assert Pauses.why({:ticket, @repo_key, @issue_id}) == ["Waiting for TP-9 to finish"]
    end

    test "a skip verdict lands the ticket in Merging with no agent run" do
      {workspace, head} = git_workspace!()

      assert :ok = run(workspace, qa_policy: SkipPolicy)

      refute_received {:qa_agent_run, _, _}
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** skipped → Merging"

      assert [%{head_sha: ^head, outcome: "skip"}] = verdicts()

      assert [%{name: "qa", details: %{signal: "qa_skip", reason: reason}}] = Handoff.signals(@repo_key, @issue_id)
      assert reason =~ "only changes docs, tests"
    end

    # TP-983 and TP-972: moved back to QA after a Backlog move closed their pull requests, they were
    # skipped on the base branch's head and sent to Merging.
    test "a ticket whose pull request is closed is held, with no verdict and no move" do
      {workspace, _head} = git_workspace!()
      TicketPullRequest.mark_finished(@repo_key, @pr_url, "closed")

      assert :ok = run(workspace, qa_policy: SkipPolicy)

      refute_received {:qa_agent_run, _, _}
      refute_received {:memory_tracker_state_update, _, _}
      assert verdicts() == []
      assert Handoff.signals(@repo_key, @issue_id) == []

      assert_received {:memory_tracker_comment, @issue_id, request}
      assert request =~ "Reopen the pull request of TP-816"
      assert request =~ "PR #816 closed"
      assert request =~ "the ticket stays in QA"

      assert %{title: "Reopen the pull request of TP-816", options: options} = deciding()
      assert Enum.map(options, & &1.label) == ["Reopen", "Restart", "Cancel"]
    end

    test "a PR whose diff GitHub reports empty is held instead of skipped into Merging" do
      {workspace, head} = git_workspace!()

      capture_log(fn -> assert :ok = run(workspace, nothing_opts(github_diff(head, 0))) end)

      refute_received {:qa_agent_run, _, _}
      refute_received {:memory_tracker_state_update, _, _}
      assert verdicts() == []

      assert_received {:memory_tracker_comment, @issue_id, request}
      assert request =~ "Restart or cancel TP-816"
      assert request =~ "(PR #816) that changes nothing"
      assert request =~ "GitHub compared the latest commit of the pull request with the latest commit of the main branch and found no changed file."
      assert request =~ "Symphony's copy of the work stood on that same commit."
      assert %{options: [%{label: "Restart", recommended?: true}, %{label: "Cancel"}]} = deciding()

      assert %{details: details} = Enum.find(Handoff.signals(@repo_key, @issue_id), &(&1.name == "empty_change_checked"))
      assert Map.take(details, [:workspace, :pr, :base, :changed_files]) == %{workspace: head, pr: head, base: @base_head, changed_files: 0}
    end

    test "a diff GitHub cannot answer blocks the run and asks nothing" do
      {workspace, head} = git_workspace!()
      refused = fn _args, _opts -> {"HTTP 502", 1} end

      capture_log(fn -> assert :ok = run(workspace, qa_policy: NothingToVerifyPolicy, gh_runner: refused) end)

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "Symphony could not read GitHub's diff of the pull request. A GitHub command failed."
      assert [%{outcome: "blocked", head_sha: ^head}] = verdicts()
      assert deciding() == nil
    end

    test "a request that cannot be posted for a closed pull request is reported, its question left open" do
      {workspace, _head} = git_workspace!()
      TicketPullRequest.mark_finished(@repo_key, @pr_url, "closed")
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :disk_full})

      capture_log(fn ->
        assert {:error, {:qa_hold_failed, {:decision_request_failed, :disk_full}}} = run(workspace, [])
      end)

      assert %{title: "Reopen the pull request of TP-816"} = deciding()
    end

    test "a pass still moves on when the report cannot be published" do
      {workspace, _head} = git_workspace!()
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :linear_down})

      assert :ok = run(workspace, [])
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      refute_received {:memory_tracker_comment, _, _}
    end

    test "a merge confirmation that cannot be posted leaves the pass's verdict unapplied, naming why" do
      {workspace, _head} = git_workspace!()
      Application.put_env(:symphony_elixir, :memory_tracker_create_comment_result, {:error, :linear_down})

      log = capture_log(fn -> run(workspace, settings: settings!(%{"manual_review" => "on"})) end)

      assert log =~ "could not be applied: {:qa_merge_confirmation_failed, {:merge_confirmation_request_failed, :linear_down}}"
      refute_received {:memory_tracker_state_update, @issue_id, _state}
    end

    test "a move to a state the team doesn't have leaves the pass's verdict unapplied, naming the move" do
      {workspace, _head} = git_workspace!()

      log = capture_log(fn -> run(workspace, tracker: FailingTracker) end)

      assert log =~ "could not be applied: {:qa_move_failed, :qa_pass, :state_not_found}"
    end

    test "a pass applies while Linear can't be reached: the ticket's record goes to Merging" do
      {workspace, _head} = git_workspace!()
      Process.put(:failing_tracker_reason, {:linear_api_request, %Req.TransportError{reason: :timeout}})

      log = capture_log(fn -> assert :ok = run(workspace, tracker: FailingTracker) end)

      refute log =~ "could not be applied"
      assert %{phase: "Merging", pending_projection: [%{type: :phase}]} = RunStore.get_ticket_state(@issue_id)
    end

    test "a ticket with no identifier is named by its id" do
      {workspace, head} = git_workspace!()
      Process.put(:qa_agent_result, {:ok, %{result: %{verdict: :fail, summary: "No.", steps: [], findings: ["The header is clipped."]}, tokens: %{}}})

      log = capture_log(fn -> assert :ok = run(workspace, issue: %{identifier: nil}, run_id: "run-qa-unnamed") end)

      assert log =~ "QA failed for #{inspect(@issue_id)} head=#{head}: The header is clipped."
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
    end
  end

  describe "blocked runs" do
    test "a block that needs a person logs it" do
      {workspace, _head} = git_workspace!()

      result = %{verdict: :blocked, summary: "No key.", steps: [], findings: [], needs_person: true, reason: "the QA host has no signing key"}
      Process.put(:qa_agent_result, {:ok, %{result: result, tokens: %{}}})

      log = capture_log(fn -> assert :ok = run(workspace, []) end)

      assert log =~ "needs_person=true playbooks=cli (attempt 1/2); self-healing: the QA host has no signing key"
      assert [%{details: %{needs_person: true, reason: "the QA host has no signing key"}}] = verdicts()
    end

    test "a usage limit holds the run instead of recording a blocked verdict" do
      {workspace, _head} = git_workspace!()

      info = %{
        provider: "anthropic",
        scope: :all,
        source: :rate_limit_event,
        window: "seven_day",
        resets_at: ~U[2026-10-19 16:00:00Z],
        utilization: nil,
        overage: "rejected"
      }

      Process.put(:qa_agent_result, {:error, {:qa_agent_failed, {:usage_limited, info}}, %{input: 10}})

      # SPEC §8.4.1: no verdict, no report, no self-heal — the orchestrator holds the run and starts
      # it again once the limit resets.
      assert {:error, {:usage_limited, ^info}} = run(workspace, [])

      assert verdicts() == []
      refute_received {:memory_tracker_comment, _issue_id, _body}
      refute_received {:memory_tracker_state_update, _issue_id, _state}
      refute blocked?(@issue_id)
      refute_received {:fixer_create, _}
    end

    test "an unreachable model API holds the run instead of self-healing a QA environment block" do
      {workspace, _head} = git_workspace!()

      info = %{
        provider: "anthropic",
        scope: :all,
        source: :api_unreachable,
        error: "ENOTFOUND",
        window: nil,
        resets_at: nil,
        utilization: nil
      }

      Process.put(:qa_agent_result, {:error, {:qa_agent_failed, {:model_api_unreachable, info}}, %{}})

      assert {:error, {:usage_limited, ^info}} = run(workspace, [])

      assert verdicts() == []
      refute blocked?(@issue_id)
      refute_received {:fixer_create, _}
    end

    test "an agent that could not sign in holds the run: no verdict, no question, no attempt" do
      {workspace, _head} = git_workspace!()

      info = %{
        provider: "anthropic",
        scope: :all,
        source: :api_unreachable,
        cause: :sign_in,
        error: "Failed to authenticate. API Error: 403 Attention Required! | Cloudflare",
        window: nil,
        resets_at: nil,
        utilization: nil
      }

      Process.put(:qa_agent_result, {:error, {:qa_agent_failed, {:model_api_unreachable, info}}, %{}})

      capture_log(fn ->
        assert {:error, {:usage_limited, ^info}} = run(workspace, [])
        assert {:error, {:usage_limited, ^info}} = run(workspace, [])
        assert {:error, {:usage_limited, ^info}} = run(workspace, [])
      end)

      assert verdicts() == []
      refute deciding()
      refute blocked?(@issue_id)
    end

    test "a block a QA answer says an open ticket already covers holds on that ticket and files nothing" do
      {workspace, _head} = git_workspace!()

      ticket_record!("covering-id", "TP-716", "Merging")

      blocked = %{verdict: :blocked, summary: "", steps: [], findings: [], reason: "the QA host has no fake gh", covered_by: "TP-716"}
      Process.put(:qa_agent_result, {:ok, %{result: blocked, tokens: %{input: 1, output: 1}}})

      assert :ok = run(workspace, [])
      assert :ok = run(workspace, [])

      refute_received {:fixer_create, _}
      refute_received {:fixer_block, _identifier}
      assert_received {:fixer_attach, "TP-716", evidence}
      assert evidence =~ "the QA host has no fake gh"

      assert fix_waits(@issue_id) == ["TP-716"]
    end

    test "a block on the project's own missing server files its fix ticket in the project's repo" do
      {workspace, _head} = git_workspace!()

      steps = [%{name: "Open the Pipeline board", status: "blocked", details: "no hub", evidence: []}]
      blocked = %{verdict: :blocked, summary: "", steps: steps, findings: [], reason: "the app has no hub to talk to", needs_dev_server: true}
      Process.put(:qa_agent_result, {:ok, %{result: blocked, tokens: %{input: 1, output: 1}}})

      assert :ok = run(workspace, [])
      assert :ok = run(workspace, [])

      assert_received {:fixer_create, %{scope: @repo_key, component: "dev_server", description: description}}
      assert description =~ "connect the app to it (`connections`, from the app to the server)"
    end

    test "names a ticket with no title by its identifier alone when it asks a person" do
      {workspace, _head} = git_workspace!()
      Process.put(:qa_agent_result, blocked_result(["Watch the update banner"], "The app cannot be pointed at a fake update feed"))

      capture_log(fn ->
        assert :ok = run(workspace, issue: %{title: nil})
        assert :ok = run(workspace, issue: %{title: nil})
      end)

      assert %{question: "QA ran TP-816 2 times on the same change without a pass or a fail. How should it continue?"} = deciding()
    end

    test "a QA agent's own account of a block files no fix ticket: it retries once, then asks a person" do
      {workspace, head} = git_workspace!()
      steps = ["Watch the update banner"]

      Process.put(:qa_agent_result, blocked_result(steps, "qa_launch_app cannot set the update feed"))
      assert :ok = run(workspace, [])
      refute deciding()

      Process.put(:qa_agent_result, blocked_result(steps, "The app cannot be pointed at a fake update feed"))
      log = capture_log(fn -> assert :ok = run(workspace, []) end)

      assert log =~ "QA for TP-816 could not reach a verdict after 2 run(s); asking a person: The app cannot be pointed at a fake update feed"
      refute_received {:fixer_create, _attrs}
      refute_received {:fixer_block, _identifier}
      refute blocked?(@issue_id)
      assert SymphonyElixir.TicketState.self_heal(RunStore.get_ticket_state(@issue_id)) == nil

      assert %{} = decision = deciding()
      assert decision.title == "QA could not finish its check of TP-816"
      assert decision.question == "QA ran TP-816 (Land the QA state) 2 times on the same change without a pass or a fail. How should it continue?"
      assert decision.why =~ "The last run ended with: The app cannot be pointed at a fake update list."
      assert [again, %{label: "Send it back to Rework", move: %{to: "Rework"}}, %{label: "Merge without a QA result", effect: merge, move: merge_move}] = decision.options
      assert %{label: "Run QA again", recommended?: true} = again
      refute Map.has_key?(again, :move)
      # The pick is Symphony's move, never the person's: no option asks them to move the ticket.
      assert merge == "Symphony moves TP-816 to Merging, and it merges on its review and CI alone"
      refute Enum.any?(decision.options, &(&1.effect =~ "you move"))
      assert merge_move == %{to: "Merging", verdict: %{kind: "qa", outcome: "skip", head_sha: head, reason: "skipped by decision"}}
      assert decision.asked_in == "QA"

      assert_received {:memory_tracker_comment, @issue_id, _retrying_report}
      assert_received {:memory_tracker_comment, @issue_id, _report}
      assert_received {:memory_tracker_comment, @issue_id, request}
      assert request =~ "QA could not finish its check of TP-816"
      assert Enum.map(verdicts(), & &1.outcome) == ["blocked", "blocked"]
      assert Enum.all?(verdicts(), &(&1.head_sha == head))
    end

    test "a block only a person can clear takes the hold immediately" do
      {workspace, _head} = git_workspace!()

      Process.put(
        :qa_agent_result,
        {:ok,
         %{
           result: %{verdict: :blocked, summary: "No emulator.", steps: [], findings: [], needs_person: true, reason: "the Android emulator is not set up"},
           tokens: %{}
         }}
      )

      log = capture_log(fn -> assert :ok = run(workspace, []) end)

      assert blocked?(@issue_id)
      assert log =~ "the Android emulator is not set up"

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** blocked → QA (blocked)"
    end

    test "a change no playbook applies to is blocked until it runs out of attempts" do
      {workspace, _head} = git_workspace!()

      assert :ok = run(workspace, qa_policy: NoPlaybookPolicy)

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "QA (blocked, retrying)"
    end

    test "a QA agent that fails with its own reason records that reason" do
      {workspace, _head} = git_workspace!()
      Process.put(:qa_agent_result, {:error, "the sandbox could not start", %{}})

      assert :ok = run(workspace, [])

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "the sandbox could not start"
    end
  end

  # Steps a pass cannot prove here (TP-1284).
  describe "steps QA cannot prove here" do
    defp run_hub(workspace, result, settings \\ hub_settings()) do
      Process.put(:qa_agent_result, {:ok, %{result: result, tokens: %{input: 1, output: 1}}})
      run(workspace, settings: settings)
    end

    defp step(name, status, details \\ "what QA saw"), do: %{name: name, status: status, details: details, evidence: []}

    test "a failing step on such a repo fails the pass to Rework, the failing step its finding" do
      {workspace, _head} = git_workspace!()

      result = needs_dev_server([step("Start a run", "fail", "the run never started"), step("Watch the run in the Mac app", "blocked")])
      assert :ok = run_hub(workspace, result)

      refute_received {:fixer_create, _attrs}
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "- Start a run: the run never started"
    end

    test "a failing step's own finding is kept when the agent wrote one" do
      {workspace, _head} = git_workspace!()

      result = %{needs_dev_server([step("Start a run", "fail"), step("Watch the run in the Mac app", "blocked")]) | findings: ["Start a run: the button is gone"]}
      assert :ok = run_hub(workspace, result)

      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "- Start a run: the button is gone"
      refute report =~ "- Start a run: what QA saw"
    end

    test "with nothing provable left the ticket asks a person at once, recommending a merge without a QA result" do
      {workspace, head} = git_workspace!()

      # A block that named no step: what the server would have shown is the one unprovable step.
      assert :ok = run_hub(workspace, needs_dev_server([]))

      refute_received {:fixer_create, _attrs}
      refute blocked?(@issue_id)
      assert [%{outcome: "blocked", head_sha: ^head}] = verdicts()

      assert %{} = decision = deciding()
      assert decision.title == "QA could not finish its check of TP-816"
      assert decision.question =~ "QA could not prove any step of TP-816 (Land the QA state) here"
      assert decision.why =~ "The steps that need the project's own server"

      assert [%{label: "Run QA again"} = again, %{label: "Send it back to Rework"}, %{label: "Merge without a QA result", recommended?: true}] = decision.options
      refute again.recommended?

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** blocked → QA (blocked)"
    end

    test "a repo without the opt-out keeps the dev-server repair, whatever playbooks it has" do
      {workspace, _head} = git_workspace!()
      settings = app_repo_settings()

      result = needs_dev_server([step("Start a run", "pass"), step("Watch the run in the Mac app", "blocked")])
      assert :ok = run_hub(workspace, result, settings)
      assert :ok = run_hub(workspace, result, settings)

      assert_received {:fixer_create, %{scope: @repo_key, component: "dev_server"}}
    end

    test "a step the agent marks unprovable is decided by the rest, unless another step is still blocked" do
      {workspace, _head} = git_workspace!()

      blocked = %{verdict: :blocked, summary: "", steps: [step("Run it", "blocked"), step("Open the Mac app", "unprovable", "no app playbook")], findings: [], reason: "the app is not in this pass"}
      assert :ok = run_hub(workspace, blocked, app_repo_settings())
      refute_received {:memory_tracker_state_update, @issue_id, _state}
      refute deciding()

      assert :ok = run_hub(workspace, %{blocked | steps: [step("Run it", "pass"), step("Open the Mac app", "unprovable", "no app playbook")]}, app_repo_settings())
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
    end

    test "a pass the agent gave with an unprovable step passes, naming that step" do
      {workspace, _head} = git_workspace!()

      passed = %{verdict: :pass, summary: "It ran.", steps: [step("Run it", "pass"), step("Open the Mac app", "unprovable", "no app playbook")], findings: []}
      assert :ok = run_hub(workspace, passed, app_repo_settings())

      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "It ran. Unprovable here: Open the Mac app (no app playbook)."
    end

    defp marked(name, needs), do: %{name: name, status: "unprovable", details: "Symphony marked it before any session: it needs #{needs}.", evidence: [], needs: [needs]}

    test "a step Symphony marked keeps unprovable on a pass that offered no such case, and the report and the ticket's record say what it needed" do
      {workspace, _head} = git_workspace!()
      steps = [step("Walkthrough step 2", "pass"), marked("Walkthrough step 1 (check c1)", "the live server, which this pass does not run")]
      Process.put(:qa_agent_result, {:ok, %{result: %{verdict: :pass, summary: "It ran.", steps: steps, findings: []}, tokens: %{}}})

      assert :ok = run(workspace, settings: settings!(), stepped: true)

      assert_received {:qa_agent_run, %{unprovable: %{unselected: [], dev_server_ruled_out: nil}}, _settings}
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "- **unprovable** Walkthrough step 1 (check c1)"

      assert [evidence] = for(%{payload: %{result: %{status: "unprovable"}}} = event <- SymphonyElixir.TicketEvents.query(@issue_id, types: ["evidence"], limit: 50), do: event)
      assert evidence.payload.step == "Walkthrough step 1 (check c1)"
      assert evidence.payload.result.actual == "Symphony marked it before any session: it needs the live server, which this pass does not run."
    end

    test "a pass with no unprovable step, and a fail, are left as the agent gave them" do
      {workspace, _head} = git_workspace!()

      fail = %{verdict: :fail, summary: "", steps: [step("Run it", "fail"), step("Open the Mac app", "unprovable")], findings: ["Run it: broke"], reason: nil}
      assert :ok = run_hub(workspace, fail)
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}

      assert :ok = run_hub(workspace, %{verdict: :pass, summary: "Fine.", steps: [step("Run it", "pass")], findings: []})
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
    end
  end

  describe "the app's environments in the report's header" do
    test "names the live server and the label that forced it, or fixtures only and the label that kept it off" do
      for {playbook, line} <- [
            {%{live: true, live_reason: "the issue has the `qa:live` label"}, "**App environments:** fixtures and a live server (the issue has the `qa:live` label)"},
            {%{live_reason: "the issue has the `qa:fixture` label"}, "**App environments:** fixtures only (the issue has the `qa:fixture` label)"}
          ] do
        RunStore.delete_ticket_state(@issue_id)
        {workspace, _head} = git_workspace!()
        Process.put(:qa_live_playbook, Map.merge(%{kind: "macos_app", paths: ["macos/**"], prompt: "Use the app."}, playbook))

        assert :ok = run(workspace, qa_policy: LivePolicy)

        assert_received {:memory_tracker_comment, @issue_id, report}
        assert report =~ line
      end
    end

    test "a pass with no live server says nothing about environments, and a blocked live pass still does" do
      {workspace, _head} = git_workspace!()
      assert :ok = run(workspace, [])
      assert_received {:memory_tracker_comment, @issue_id, report}
      refute report =~ "App environments"

      RunStore.delete_ticket_state(@issue_id)
      Process.put(:qa_live_playbook, %{kind: "macos_app", paths: ["macos/**"], prompt: "Use the app.", live: true, live_reason: "the issue has the `qa:live` label"})
      Process.put(:qa_agent_result, {:error, {:qa_host_fault, "app", "Web", "the app never started"}, %{}})

      capture_log(fn -> assert :ok = run(workspace, qa_policy: LivePolicy) end)
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**App environments:** fixtures and a live server (the issue has the `qa:live` label)"
    end
  end

  describe "a pass with nothing on screen to judge" do
    defp scope_none_result(app_check) do
      result = %{
        verdict: :pass,
        summary: "Nothing to judge.",
        steps: [],
        findings: [],
        scope: :none,
        reason: "the change touches no screen; the app built and launched; nothing to judge by sight"
      }

      result = if app_check, do: Map.put(result, :app_check, app_check), else: result
      {:ok, %{result: result, tokens: %{}}}
    end

    test "is a pass once the app built, launched and checked healthy, with the reason in the report" do
      {workspace, head} = git_workspace!()
      Process.put(:qa_agent_result, scope_none_result(%{built: true, launched: true, checked: true}))

      log = capture_log(fn -> assert :ok = run(workspace, []) end)

      assert log =~ "QA passed for TP-816 head=#{head} with nothing on screen to judge: the change touches no screen"
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert [%{outcome: "pass", head_sha: ^head, details: %{scope: "none", reason: reason}}] = verdicts()
      assert reason =~ "nothing to judge by sight"

      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** pass (nothing on screen to judge; the app built and launched) → Merging"
      assert report =~ "Why nothing was judged on screen: the change touches no screen; the app built and launched; nothing to judge by sight"
      assert report =~ "Nothing to judge."
      refute_received {:fixer_create, _attrs}
    end

    test "walked in steps, is a pass once its own build and launch steps proved the app" do
      {workspace, _head} = git_workspace!()
      Process.put(:qa_agent_result, scope_none_result(%{built: true, launched: true, checked: true}))
      assert :ok = run(workspace, stepped: true)
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert [%{outcome: "pass", details: %{scope: "none"}}] = verdicts()
    end

    for {app_check, why} <- [
          {%{built: true, launched: false, checked: false}, "but the pass never started the app, so"},
          {%{built: false, launched: true, checked: true}, "but no build step of the pass passed, so"},
          {%{built: true, launched: true, checked: false}, "but the app it started did not check healthy, so"},
          {nil, "but the run did not report whether the app started, so"}
        ] do
      test "walked in steps, is inconclusive with the true reason: #{why}" do
        {workspace, _head} = git_workspace!()
        Process.put(:qa_agent_result, scope_none_result(unquote(Macro.escape(app_check))))
        capture_log(fn -> assert :ok = run(workspace, stepped: true) end)
        refute_received {:memory_tracker_state_update, @issue_id, _state}
        assert [%{outcome: "inconclusive", details: %{reason: reason}}] = verdicts()
        assert reason =~ unquote(why)
      end
    end

    test "carries the reason into the merge confirmation with manual review on" do
      {workspace, _head} = git_workspace!()
      Process.put(:qa_agent_result, scope_none_result(%{built: true, launched: true, checked: true}))

      assert :ok = run(workspace, settings: settings!(%{"manual_review" => "on"}))

      refute_received {:memory_tracker_state_update, _, _}
      assert %{} = decision = deciding()
      assert decision.why =~ "nothing on screen to judge: the change touches no screen"
    end
  end
end
