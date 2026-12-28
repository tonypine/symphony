defmodule SymphonyElixir.QaVerificationPassTest do
  use SymphonyElixir.TestSupport
  import SymphonyElixir.QaVerificationSupport

  alias SymphonyElixir.Conductor
  alias SymphonyElixir.Conductor.Facts
  alias SymphonyElixir.Handoff
  alias SymphonyElixir.Pauses
  alias SymphonyElixir.QaVerification
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Part, Product}
  alias SymphonyElixir.RepoManifest.Product.Ui
  alias SymphonyElixir.RunStore
  alias SymphonyElixir.TicketPullRequest

  @repo_key "repo-qa-verification"
  @issue_id "issue-qa-verification"
  @other_issue_id "issue-qa-verification-other"
  @pr_url "https://github.com/acme/repo/pull/816"
  @appearance %{"appearance" => %{description: "Looks", values: %{"light" => %{}, "dark" => %{}}}}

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

  # A workspace whose head tracks `test/check_test.exs`, the test the pre-check tests' proofs name.
  defp named_workspace! do
    {dir, _head} = git_workspace!()
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/check_test.exs"), "test \"it checks\" do\nend\n")
    {_out, 0} = System.cmd("git", ["add", "."], cd: dir)
    {_out, 0} = System.cmd("git", ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "test"], cd: dir)
    {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: dir)
    {dir, String.trim(head)}
  end

  # A plan on the ticket: an outcome a test proves and two QA checks, one of them a design check.
  @groomed_plan %{
    reason: "Grooming",
    by: "grooming",
    shape: "single",
    layers: ["engine"],
    summary: "The check command passes and the dashboard shows it.",
    text: "Make `symphony check` pass and show its result.",
    checks: [
      %{id: "c1", kind: "outcome", statement: "`symphony check` passes.", proof: "test"},
      %{id: "c2", kind: "qa", statement: "The dashboard shows the result.", proof: "qa", state: "A run that passed", action: "Open the dashboard", expect: "It says passed"},
      %{id: "c3", kind: "qa", statement: "The result matches the design.", proof: "design", action: "Compare it", expect: "It matches"}
    ],
    size: %{tokens: 100_000, runs: 1}
  }

  defp groom!(plan \\ @groomed_plan) do
    {:ok, _ask} = SymphonyElixir.TicketPlan.record_ask(@repo_key, @issue_id, "Make the check pass and show it.")
    {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, plan)
    :ok
  end

  defp prove_check!(check_id, test) do
    proof = %{check_id: check_id, by: "test", test: test}
    {:ok, _event} = SymphonyElixir.TicketChecks.prove(@repo_key, @issue_id, proof, actor: {:agent, "run-1", "implementation"})
  end

  # An empty store, but for the open pull request every QA ticket here has.
  defp clear_store! do
    :ok = RunStore.clear()
    :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url})
  end

  describe "inconclusive runs" do
    defp target_missing do
      reason = "the app was not judged at the QA target: no `qa_resize_window` call set its window to the target size, so the screens were not checked at the size QA judges them"
      result = %{verdict: :inconclusive, summary: "Every journey worked.", steps: [], findings: [], reason: reason}
      {:ok, %{result: result, tokens: %{}}}
    end

    test "an inconclusive pass on a head CI rejects is the PR watcher's" do
      {workspace, head} = git_workspace!()
      watch = [phase: :qa, head_sha: head, facts: %{ci: :red}, decision: :wait]
      SymphonyElixir.PrWatchSupport.put_watch!(@repo_key, @issue_id, watch)
      Process.put(:qa_agent_result, target_missing())

      capture_log(fn -> assert :ok = run(workspace, stepped: true) end)

      assert [%{outcome: "blocked", details: %{component: "ci", reason: "CI is red on this head"}}] = verdicts()
      refute deciding()
    end

    test "a missing target resize reruns once, then asks a person, and never reaches the self-heal lane" do
      {workspace, head} = git_workspace!()
      Process.put(:qa_agent_result, target_missing())

      log = capture_log(fn -> assert :ok = run(workspace, stepped: true) end)

      assert log =~ "QA inconclusive for TP-816 head=#{head} model=claude-test playbooks=cli (attempt 1/2); rerunning: the app was not judged at the QA target"
      refute deciding()
      assert_received {:memory_tracker_comment, @issue_id, rerunning}
      assert rerunning =~ "**Verdict:** inconclusive → QA (inconclusive, rerunning)"

      log = capture_log(fn -> assert :ok = run(workspace, stepped: true) end)

      assert log =~ "(attempt 2/2); asking a person: the app was not judged at the QA target"
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** inconclusive → QA (inconclusive; a person decides)"

      # The self-heal lane was never asked: no fix ticket, no hold of its own, no move.
      refute_received {:fixer_create, _attrs}
      refute blocked?(@issue_id)
      refute_received {:memory_tracker_state_update, _, _}
      assert %{question: "QA ran TP-816 (Land the QA state) 2 times on the same change without a pass or a fail. How should it continue?"} = deciding()
      assert Enum.map(verdicts(), & &1.outcome) == ["inconclusive", "inconclusive"]
    end
  end

  describe "the Conductor after a pass that could not judge the change (TP-1550)" do
    @own_block "QA cannot make the app's own Symphony fail its state request"
    @finding "Add a flag QA can set to make the state request fail, and name it in walkthrough step 3."

    # The Conductor's turn, standing in for the real one: it says it ran and answers what the test gives.
    defp conductor(route) do
      test = self()

      fn issue, repo_key ->
        send(test, {:conductor, issue.id, repo_key})
        route
      end
    end

    defp own_block, do: Process.put(:qa_agent_result, blocked_result(["Watch the state error"], @own_block))

    defp new_head!(workspace) do
      {_out, 0} = System.cmd("git", ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "merge main"], cd: workspace)
      {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: workspace)
      String.trim(head)
    end

    defp rework_ended! do
      {:ok, _event} = SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "run.ended", %{run_id: "rework-1", run_kind: "rework", exit: "handoff"}, run_id: "rework-1")
    end

    test "an inconclusive pass takes the Conductor's turn too" do
      {workspace, _head} = git_workspace!()
      Process.put(:qa_agent_result, {:ok, %{result: %{verdict: :inconclusive, summary: "It ran.", steps: [], findings: [], reason: "the app was not judged"}, tokens: %{}}})

      capture_log(fn -> assert :ok = run(workspace, stepped: true, conductor: conductor({:rework, @finding})) end)

      assert_received {:conductor, @issue_id, @repo_key}
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert [%{outcome: "inconclusive"}] = verdicts()
    end

    test "a Conductor that routes nothing leaves the pass as it was: a retry, then Symphony's own question" do
      {workspace, _head} = git_workspace!()
      own_block()

      assert :ok = run(workspace, conductor: conductor(:none))
      assert_received {:conductor, @issue_id, @repo_key}
      refute deciding()

      assert :ok = run(workspace, conductor: conductor(:none))
      assert_received {:conductor, @issue_id, @repo_key}
      assert %{title: "QA could not finish its check of TP-816"} = deciding()
      refute_received {:memory_tracker_state_update, _, _}
    end

    test "a plan that names no window or appearance takes no host: the Conductor's turn names them once, then a person is asked" do
      {workspace, _head} = git_workspace!()
      ui = %Ui{launch_settings: @appearance, window_sizes: %{"wide" => {2460, 1360}}}
      app = %Product{name: "mac-app", kind: :frontend, platform: :macos, ui: ui}
      manifest = %RepoManifest{version: 7, products: [app]}
      opened = %{source: "live", page: %{view: "overview"}, window: %{width: 2460, height: 1360}, appearance: "dark"}
      unopened = %{source: "live", page: %{view: "overview"}}
      check = %{id: "c2", kind: "qa", statement: "Home shows it.", proof: "qa", action: "Open Home", expect: "It is there"}
      checks = [Map.put(check, :setting, opened), Map.merge(check, %{id: "c3", setting: unopened})]
      # Stored before a check had to name them: a write refuses it now.
      stored = %{@groomed_plan | checks: [hd(@groomed_plan.checks) | checks]}
      {:ok, _ask} = SymphonyElixir.TicketPlan.record_ask(@repo_key, @issue_id, "Show it on Home.")
      {:ok, _plan} = SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "plan.written", Map.put(stored, :version, 1), [])
      Process.put(:qa_live_playbook, %{kind: "macos_app", live: true, paths: [], prompt: "Drive the app."})
      read_manifest = fn ^workspace, _head -> {:ok, manifest} end
      policy = SymphonyElixir.QaVerificationSupport.LivePolicy
      opts = [qa_policy: policy, read_manifest: read_manifest, conductor: conductor(:rerun)]

      assert :ok = run(workspace, opts)
      assert_received {:conductor, @issue_id, @repo_key}
      refute_received {:qa_agent_run, _job, _settings}
      assert [%{outcome: "blocked", details: %{component: "plan", reason: reason}}] = verdicts()
      assert reason =~ "check c3 names no `setting.window`, the size its app opens at: mac-app declares `wide` (2460x1360 px)"
      assert reason =~ "check c3 names no `setting.appearance`: mac-app takes one of `dark`, `light`"
      refute reason =~ "check c2"
      refute deciding()

      assert :ok = run(workspace, opts)
      refute_received {:conductor, _, _}
      assert %{title: "QA could not finish its check of TP-816"} = deciding()

      # The manifest of the head names no app the pass drives: the pass says so itself.
      assert :ok = run(workspace, Keyword.put(opts, :read_manifest, fn _clone, _head -> {:error, :missing} end))
      assert_received {:qa_agent_run, _job, _settings}
    end

    test "a check with no setting opens in what another names, though a recorded test proves that one: the pass runs" do
      {workspace, _head} = git_workspace!()
      ui = %Ui{launch_settings: @appearance, window_sizes: %{"wide" => {2460, 1360}}}
      app = %Product{name: "mac-app", kind: :frontend, platform: :macos, ui: ui}
      read_manifest = fn _clone, _head -> {:ok, %RepoManifest{version: 7, products: [app]}} end
      opened = %{source: "live", page: %{view: "overview"}, window: %{width: 2460, height: 1360}, appearance: "dark"}
      check = %{id: "c2", kind: "qa", statement: "Home shows it.", proof: "qa", action: "Open Home", expect: "It is there"}
      checks = [Map.put(check, :setting, opened), %{check | id: "c3"}]
      stored = %{@groomed_plan | checks: [hd(@groomed_plan.checks) | checks]}
      {:ok, _ask} = SymphonyElixir.TicketPlan.record_ask(@repo_key, @issue_id, "Show it on Home.")
      {:ok, _plan} = SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "plan.written", Map.put(stored, :version, 1), [])
      proof = %{check_id: "c2", by: "test", test: "home_test.exs: shows it"}
      {:ok, _proof} = SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "check.proved", proof, [])
      Process.put(:qa_live_playbook, %{kind: "macos_app", live: true, paths: [], prompt: "Drive the app."})

      policy = SymphonyElixir.QaVerificationSupport.LivePolicy
      assert :ok = run(workspace, qa_policy: policy, read_manifest: read_manifest)
      assert_received {:qa_agent_run, _job, _settings}
    end

    test "the pass's prompt names the design documents its head's manifest declares and the head holds, and no other" do
      {workspace, _head} = git_workspace!()
      File.write!(Path.join(workspace, "look.md"), "The tokens.")
      {_out, 0} = System.cmd("git", ["add", "."], cd: workspace)
      identity = ["-c", "user.email=t@example.com", "-c", "user.name=t"]
      {_out, 0} = System.cmd("git", identity ++ ["commit", "-q", "-m", "the look"], cd: workspace)

      documents = [%{path: "look.md", covers: "The tokens."}, %{path: "gone.md", covers: "Nothing."}]
      gallery = %Part{id: "gallery", kind: :catalog}
      manifest = %RepoManifest{version: 7, parts: [gallery], design_documents: documents}
      policy = SymphonyElixir.QaVerificationSupport.LivePolicy
      Process.put(:qa_live_playbook, %{kind: "web", live: true, paths: [], prompt: "Drive the app."})

      declared = fn _clone, _head -> {:ok, manifest} end
      log = capture_log(fn -> assert :ok = run(workspace, qa_policy: policy, read_manifest: declared) end)
      assert_received {:qa_agent_run, %{host_prompt: prompt}, _settings}
      assert prompt =~ "2. The repository's design documents, in this checkout:\n   - `look.md`: The tokens.\n"
      refute prompt =~ "gone.md"
      assert log =~ "its tree lacks: gone.md"

      # The same head judged afresh, not by the pass just recorded.
      RunStore.delete_ticket_state(@issue_id)
      :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url})
      undeclared = %{manifest | design_documents: []}
      assert :ok = run(workspace, qa_policy: policy, read_manifest: fn _clone, _head -> {:ok, undeclared} end)
      assert_received {:qa_agent_run, %{host_prompt: prompt}, _settings}
      assert prompt =~ "2. The app's existing screens: the pages this change leaves as they were, and the changed stories of its component catalog."
    end

    test "a ticket with no plan is not asked for more than its own walkthrough: the pass runs" do
      {workspace, _head} = git_workspace!()
      app = %Product{name: "mac-app", kind: :frontend, platform: :macos, ui: %Ui{launch_settings: @appearance}}
      read_manifest = fn _clone, _head -> {:ok, %RepoManifest{version: 7, products: [app]}} end
      Process.put(:qa_live_playbook, %{kind: "macos_app", live: true, paths: [], prompt: "Drive the app."})

      policy = SymphonyElixir.QaVerificationSupport.LivePolicy
      assert :ok = run(workspace, qa_policy: policy, read_manifest: read_manifest)
      assert_received {:qa_agent_run, _job, _settings}
    end

    test "with the Conductor off, the default turn runs nothing and the pass goes on as before" do
      {workspace, _head} = git_workspace!()
      own_block()

      assert :ok = run(workspace, [])
      assert :ok = run(workspace, [])
      assert %{title: "QA could not finish its check of TP-816"} = deciding()
      assert RunStore.list_ticket_events(@issue_id, types: ["run.started", "conductor.instructions"]) == []
    end

    test "a rework route records the Conductor's finding in the QA run and moves the ticket to Rework under its own signal" do
      {workspace, head} = git_workspace!()
      own_block()

      log = capture_log(fn -> assert :ok = run(workspace, conductor: conductor({:rework, @finding})) end)

      assert log =~ "QA for TP-816 goes back to Rework on the Conductor's route head=#{head}"
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      refute deciding()
      refute_received {:fixer_create, _attrs}
      assert [%{outcome: "blocked", head_sha: ^head}] = verdicts()

      assert [%{name: "qa", details: %{signal: "qa_blocked_rework", target: "Rework", reason: @finding}} | _] =
               Handoff.signals(@repo_key, @issue_id)

      run_id = "qa-TP-816-" <> String.slice(head, 0, 12)

      assert [%{run_id: ^run_id, actor: %{kind: :agent}, payload: finding}] =
               RunStore.list_ticket_events(@issue_id, types: ["finding.recorded"])

      assert finding == %{class: "unclassified", severity: "unrated", description: @finding}
      assert [%{payload: %{to: "Rework", via: "qa_blocked_rework"}}] = RunStore.list_ticket_events(@issue_id, types: ["phase.entered"])
    end

    test "a rerun route leaves the ticket in QA for one more pass where Symphony would have asked" do
      {workspace, _head} = git_workspace!()
      own_block()

      assert :ok = run(workspace, conductor: conductor(:none))
      log = capture_log(fn -> assert :ok = run(workspace, conductor: conductor(:rerun)) end)

      assert log =~ "QA for TP-816 runs again on the Conductor's route"
      refute deciding()
      refute_received {:memory_tracker_state_update, _, _}
      assert Enum.map(verdicts(), & &1.outcome) == ["blocked", "blocked"]

      # The passes this module records are what bounds the Conductor's next rerun.
      assert Conductor.open_routes(Facts.events(@issue_id)) == ["rerun", "rework"]
      new_head!(workspace)
      assert :ok = run(workspace, conductor: conductor(:rerun))
      assert Conductor.open_routes(Facts.events(@issue_id)) == ["rework"]
    end

    test "a ticket the Conductor moved itself is left where it moved it, and Symphony asks none of its own (TP-1656)" do
      {workspace, _head} = git_workspace!()
      own_block()

      assert :ok = run(workspace, conductor: conductor(:none))
      log = capture_log(fn -> assert :ok = run(workspace, conductor: conductor(:moved)) end)

      assert log =~ "QA for TP-816 leaves the ticket where the Conductor moved it; Symphony asks none of its own"
      refute deciding()
      refute_received {:memory_tracker_state_update, _, _}
    end

    test "a question the Conductor asked holds the ticket, and Symphony asks none of its own" do
      {workspace, _head} = git_workspace!()
      own_block()

      assert :ok = run(workspace, conductor: conductor(:none))
      log = capture_log(fn -> assert :ok = run(workspace, conductor: conductor(:held)) end)

      assert log =~ "QA for TP-816 waits on the Conductor's question; Symphony asks none of its own"
      refute deciding()
      refute_received {:memory_tracker_state_update, _, _}
    end

    test "with the Conductor's question open in QA, a blocked pass asks none of its own: the ticket holds one question" do
      {workspace, _head} = git_workspace!()
      own_block()

      request = %{
        title: "QA cannot set up a failing state request",
        question: "How should TP-816 get past this QA check?",
        why: "QA stopped at the same step twice.",
        if_unanswered: "TP-816 stays in QA.",
        recommendation_reason: "The unit tests prove the step.",
        options: [%{label: "Run QA again", effect: "QA runs once more.", recommended: true}, %{label: "Leave it", effect: "Nothing moves."}]
      }

      {:ok, conductor} =
        SymphonyElixir.Questions.ask({:ticket, @repo_key, @issue_id}, request, request: true, asked_in: "QA", asked_by: %{kind: :run, name: "Conductor", run_id: "conductor-1"})

      assert :ok = run(workspace, conductor: conductor(:none))
      log = capture_log(fn -> assert :ok = run(workspace, conductor: conductor(:none)) end)

      assert log =~ ~s{QA for TP-816 could not reach a verdict after 2 run(s); it already waits on "QA cannot set up a failing state request", so it asks nothing more}
      assert [%{id: id}] = SymphonyElixir.Questions.open({:ticket, @repo_key, @issue_id})
      assert id == conductor.id

      # Answering the one question lets the ticket continue.
      {:ok, _answered} = SymphonyElixir.Questions.answer({:ticket, @repo_key, @issue_id}, id, "Run QA again")
      refute SymphonyElixir.Pauses.paused?({:ticket, @repo_key, @issue_id})
    end

    test "a new head with no change of the PR's own counts on: main merged into the PR earns no fresh retries" do
      {workspace, first} = git_workspace!()
      own_block()

      assert :ok = run(workspace, [])
      refute deciding()

      second = new_head!(workspace)
      log = capture_log(fn -> assert :ok = run(workspace, []) end)

      assert log =~ "QA blocked for TP-816 head=#{second} model=claude-test needs_person=false playbooks=cli (attempt 2/2); asking a person"
      assert %{question: question} = deciding()
      assert question == "QA ran TP-816 (Land the QA state) 2 times on the same change without a pass or a fail. How should it continue?"
      assert Enum.map(verdicts(), & &1.head_sha) == [second, first]

      # A rework run ended: its change is new, and so is the count.
      rework_ended!()
      new_head!(workspace)
      log = capture_log(fn -> assert :ok = run(workspace, []) end)
      assert log =~ "(attempt 1/2); retrying"
    end

    test "once the person picked Run QA again and QA ended the same way, the question recommends sending it back to Rework" do
      {workspace, _head} = git_workspace!()
      own_block()

      assert :ok = run(workspace, [])
      capture_log(fn -> assert :ok = run(workspace, []) end)
      assert %{id: first_id, options: [%{label: "Run QA again", recommended?: true}, rework, _merge]} = deciding()
      refute rework.recommended?
      assert {:ok, _answered} = SymphonyElixir.Questions.answer({:ticket, @repo_key, @issue_id}, first_id, "Run QA again")
      refute deciding()

      new_head!(workspace)
      capture_log(fn -> assert :ok = run(workspace, []) end)

      assert %{id: second_id} = decision = deciding()
      assert second_id != first_id
      assert decision.question =~ "3 times on the same change"
      assert [%{label: "Run QA again"} = again, %{label: "Send it back to Rework", recommended?: true, move: %{to: "Rework"}}, merge] = decision.options
      refute again.recommended?
      refute merge.recommended?
      assert decision.recommendation_reason == "QA ended the same way after the last rerun you asked for, so one more run would likely end the same way. A rework can change what stops QA."

      # The rework ran: its change is new, and one more run is worth it again.
      assert {:ok, _answered} = SymphonyElixir.Questions.answer({:ticket, @repo_key, @issue_id}, second_id, "Send it back to Rework")
      rework_ended!()
      assert :ok = run(workspace, [])
      capture_log(fn -> assert :ok = run(workspace, []) end)
      assert %{options: [%{label: "Run QA again", recommended?: true} | _rest]} = deciding()
    end
  end

  describe "the self-heal lane's input" do
  end

  describe "a head CI rejects" do
    # The PR and CI watcher's record of the head while the QA run is under way (R9 waits on it).
    defp watch_head!(head, facts) do
      attrs = [phase: :qa, head_sha: head, facts: facts, decision: :wait]
      SymphonyElixir.PrWatchSupport.put_watch!(@repo_key, @issue_id, attrs)
    end

    defp fail_result do
      {:ok, %{result: %{verdict: :fail, summary: "CI did not run.", steps: [], findings: ["the backend-ci workflow never ran on this head"]}, tokens: %{}}}
    end

    test "a fail on a head whose CI failed too goes to Rework with QA's findings: one run answers both" do
      {workspace, head} = git_workspace!()
      watch_head!(head, %{ci: :red, failing_check: "coverage (2/4)"})
      Process.put(:qa_agent_result, fail_result())

      assert :ok = run(workspace, [])

      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert [%{outcome: "fail", head_sha: ^head}] = verdicts()
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** fail → Rework"
      assert report =~ "- the backend-ci workflow never ran on this head"
    end

    test "the ticket moves on the verdict, before Linear has QA's report" do
      {workspace, _head} = git_workspace!()
      Process.put(:qa_agent_result, fail_result())
      test_pid = self()

      assert :ok = run(workspace, start_task: fn publish -> {:ok, send(test_pid, {:publish, publish})} end)

      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      refute_received {:memory_tracker_comment, @issue_id, _report}
      assert_received {:publish, publish}
      publish.()
      assert_received {:memory_tracker_comment, @issue_id, "## Symphony QA Report" <> _report}
    end

    test "a block on a failed head, and a fail on one that conflicts with the base, are handed to the PR watcher, never Rework" do
      blocked = {:error, :environment_unreachable, %{}}

      for {facts, result, reason} <- [
            {%{mergeable: :dirty}, fail_result(), "the PR conflicts with its base branch, so CI cannot run on this head"},
            {%{ci: :red}, blocked, "CI is red on this head"},
            {%{ci: :red, failing_check: "coverage (2/4)"}, blocked, "CI is red on this head: coverage (2/4) failed"}
          ] do
        RunStore.delete_ticket_state(@issue_id)
        {workspace, head} = git_workspace!()
        watch_head!(head, facts)
        Process.put(:qa_agent_result, result)

        log = capture_log(fn -> assert :ok = run(workspace, []) end)

        assert log =~ "QA blocked on CI for TP-816 head=#{head} model=claude-test; handing the head to the PR watcher: #{reason}"
        refute_received {:memory_tracker_state_update, _, _}
        refute_received {:fixer_create, _}
        refute blocked?(@issue_id)
        assert [%{outcome: "blocked", details: %{component: "ci", reason: ^reason, needs_person: false}} | _] = verdicts()
        assert_received {:memory_tracker_comment, @issue_id, report}
        assert report =~ "**Verdict:** blocked → QA (blocked on CI; the PR watcher routes the head)"
      end
    end

    test "a block beside a CI state that holds no QA pass back is counted as any block" do
      reds = for kind <- [:cancelled, :runner_failure], do: %{ci: :red, red_kind: kind}

      for facts <- [%{ci: :pending}, %{ci: :required_missing}] ++ reds do
        clear_store!()
        {workspace, head} = git_workspace!()
        watch_head!(head, facts)
        Process.put(:qa_agent_result, {:error, :environment_unreachable, %{}})

        assert capture_log(fn -> assert :ok = run(workspace, []) end) =~ "(attempt 1/2); retrying"
      end
    end

    test "an environment block on a red head is handed to the watcher and spends no attempt" do
      {workspace, head} = git_workspace!()
      watch_head!(head, %{ci: :red})
      Process.put(:qa_agent_result, {:error, :environment_unreachable, %{}})

      capture_log(fn -> assert :ok = run(workspace, []) end)

      refute_received {:fixer_create, _}
      assert [%{outcome: "blocked", details: %{component: "ci"}}] = verdicts()

      # The rerun turned the same head green: a real environment block is its first attempt.
      watch_head!(head, %{ci: :green})
      log = capture_log(fn -> assert :ok = run(workspace, []) end)

      assert log =~ "(attempt 1/2); retrying"
      refute_received {:fixer_create, _}
    end

    test "a fail on a green head, on another head, or with no watcher record still goes to Rework" do
      for watch <- [{:same, %{ci: :green}}, {:other, %{ci: :red}}, :none] do
        RunStore.delete_ticket_state(@issue_id)
        {workspace, head} = git_workspace!()

        case watch do
          {:same, facts} -> watch_head!(head, facts)
          {:other, facts} -> watch_head!("another-head", facts)
          :none -> :ok
        end

        Process.put(:qa_agent_result, fail_result())

        capture_log(fn -> assert :ok = run(workspace, []) end)

        assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
        assert [%{outcome: "fail", head_sha: ^head} | _] = verdicts()
      end
    end
  end

  describe "a groomed ticket" do
    setup do
      clear_store!()
      groom!()
      :ok
    end

    test "a pass that leaves checks of the plan open does not merge: the ticket goes to Rework with them named (TP-1589)" do
      {workspace, _head} = git_workspace!()

      log = capture_log(fn -> assert :ok = run(workspace, []) end)

      assert log =~ "QA passed, but the plan's checks c1, c2, c3 are still open"
      refute_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
    end

    test "each check QA saw pass is proved by QA on the head it judged, a design check by design" do
      {workspace, head} = git_workspace!()

      steps = [
        %{name: "[c2] The dashboard shows the result", status: "pass", details: "It says passed.", evidence: []},
        %{name: "[c3] The result matches the design", status: "pass", details: "It matches.", evidence: []}
      ]

      Process.put(:qa_agent_result, {:ok, %{result: %{verdict: :pass, summary: "Both checks passed.", steps: steps, findings: []}, tokens: %{}}})
      assert :ok = run(workspace, [])

      assert [%{id: "c1", state: :open}, second, third] = SymphonyElixir.TicketChecks.list(@issue_id)
      assert %{id: "c2", state: :proved, proved_by: walked} = second
      assert %{id: "c3", state: :proved, proved_by: design} = third

      assert %{by: "qa", details: "It says passed.", head: ^head} = walked
      assert %{by: "design", head: ^head} = design
    end

    test "a pass whose steps name only their number proves the checks its plan gave them, and goes to Merging (TP-1679)" do
      {workspace, head} = named_workspace!()
      prove_check!("c1", "test/check_test.exs")

      # TP-1642's pass: "Step 5: ...", never the check's id.
      steps = [
        %{name: "Step 2: Open the dashboard", status: "pass", details: "It says passed.", evidence: []},
        %{name: "Step 3: Compare it", status: "pass", details: "It matches.", evidence: []}
      ]

      Process.put(:qa_agent_result, {:ok, %{result: %{verdict: :pass, summary: "Both passed.", steps: steps, findings: []}, tokens: %{}}})
      never = fn _issue, _repo_key -> flunk("nothing is open: the gate asks no turn") end
      assert :ok = run(workspace, merge_conductor: never)

      assert [_c1, c2, c3] = SymphonyElixir.TicketChecks.list(@issue_id)
      assert %{id: "c2", state: :proved, proved_by: %{by: "qa", head: ^head}} = c2
      assert %{id: "c3", state: :proved, proved_by: %{by: "design"}} = c3

      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      refute_received {:memory_tracker_state_update, @issue_id, "Rework"}
    end

    test "a pass whose Design check passed proves the design checks it judged, and goes to Merging with no Rework (TP-1679)" do
      {workspace, _head} = named_workspace!()
      prove_check!("c1", "test/check_test.exs")

      # TP-1688: the walk proved c2; c3 rests on the Design check alone, whose words name nothing.
      steps = [%{name: "[c2] The dashboard shows the result", status: "pass", details: "It says passed.", evidence: []}]
      design = %{status: "pass", checks: ["c3"], details: "The run-conversation components match the approved design."}
      Process.put(:qa_agent_result, {:ok, %{result: %{verdict: :pass, summary: "Passed.", steps: steps, findings: [], design: design}, tokens: %{}}})

      assert :ok = run(workspace, stepped: true, merge_conductor: fn _issue, _repo_key -> flunk("nothing is open") end)

      assert %{state: :proved, proved_by: %{by: "design", details: "The run-conversation components match the approved design."}} =
               Enum.find(SymphonyElixir.TicketChecks.list(@issue_id), &(&1.id == "c3"))

      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      refute_received {:memory_tracker_state_update, @issue_id, "Rework"}
    end

    for {name, design} <- [failed: %{status: "fail", checks: ["c3"]}, unjudged: %{status: "pass", checks: []}] do
      test "a Design check that #{name} proves no design check" do
        {workspace, _head} = named_workspace!()
        prove_check!("c1", "test/check_test.exs")
        steps = [%{name: "[c2] The dashboard shows the result", status: "pass", details: "It says passed.", evidence: []}]
        result = %{verdict: :pass, summary: "Passed.", steps: steps, findings: [], design: unquote(Macro.escape(design))}
        Process.put(:qa_agent_result, {:ok, %{result: result, tokens: %{}}})

        none = fn _issue, _repo_key -> {:none, nil} end
        capture_log(fn -> assert :ok = run(workspace, stepped: true, merge_conductor: none) end)
        assert %{state: :open} = Enum.find(SymphonyElixir.TicketChecks.list(@issue_id), &(&1.id == "c3"))
        assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      end
    end

    test "a pass the gate holds on open checks asks the before_merge turn first, which may prove them so the ticket goes to Merging (TP-1679)" do
      {workspace, head} = named_workspace!()
      prove_check!("c1", "test/check_test.exs")
      test = self()

      conductor = fn issue, repo_key ->
        send(test, {:merge_conductor, issue.id, repo_key})

        for id <- ["c2", "c3"] do
          {:ok, _proved} = SymphonyElixir.TicketChecks.prove(repo_key, issue.id, %{check_id: id, by: "qa"}, head_sha: head)
        end

        {:none, nil}
      end

      capture_log(fn -> assert :ok = run(workspace, merge_conductor: conductor) end)

      assert_received {:merge_conductor, @issue_id, @repo_key}
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      refute_received {:memory_tracker_state_update, @issue_id, "Rework"}
    end

    test "checks the before_merge turn leaves open send the ticket to Rework with what it named as missing (TP-1679)" do
      {workspace, _head} = git_workspace!()
      conductor = fn _issue, _repo_key -> {:none, "c2 has no step of the pass behind it: walk the dashboard."} end

      log = capture_log(fn -> assert :ok = run(workspace, merge_conductor: conductor) end)

      assert log =~ "QA passed, but the plan's checks c1, c2, c3 are still open"
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}

      assert [%{payload: %{via: "merge_held", reason: reason}} | _] =
               @issue_id |> RunStore.list_ticket_events(types: ["phase.entered"]) |> Enum.filter(&(&1.payload[:via] == "merge_held"))

      assert reason =~ "The Conductor: c2 has no step of the pass behind it: walk the dashboard."
    end

    test "a before_merge turn that moved the ticket or asked the person leaves it where it is (TP-1679)" do
      {workspace, _head} = git_workspace!()

      for routed <- [:moved, :held] do
        capture_log(fn -> assert :ok = run(workspace, merge_conductor: fn _issue, _repo_key -> routed end) end)
        refute_received {:memory_tracker_state_update, @issue_id, "Rework"}
        refute_received {:memory_tracker_state_update, @issue_id, "Merging"}
      end
    end

    test "a check that failed stays open, and the one that passed beside it is proved" do
      {workspace, _head} = git_workspace!()

      steps = [
        %{name: "[c2] The dashboard shows the result", status: "pass", details: "It says passed.", evidence: []},
        %{name: "[c3] The result matches the design", status: "fail", details: "The colour is off.", evidence: []}
      ]

      failed = %{verdict: :fail, summary: "One check failed.", steps: steps, findings: ["[c3] The colour is off."]}
      Process.put(:qa_agent_result, {:ok, %{result: failed, tokens: %{}}})
      assert :ok = run(workspace, [])

      assert [%{id: "c1", state: :open}, %{id: "c2", state: :proved}, %{id: "c3", state: :open}] = SymphonyElixir.TicketChecks.list(@issue_id)
    end
  end

  describe "the seed and fixtures check before a pass (TP-1671)" do
    setup do
      clear_store!()
      :ok
    end

    # The test's own small seed on the head, never the repository's.
    defp seeded_workspace! do
      {dir, _head} = git_workspace!()
      File.mkdir_p!(Path.join(dir, "priv/qa_seed/demo"))
      File.write!(Path.join(dir, "priv/qa_seed/demo/seed.json"), ~s({"tickets": 1}))
      {_out, 0} = System.cmd("git", ["add", "."], cd: dir)
      {_out, 0} = System.cmd("git", ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "seed"], cd: dir)
      {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: dir)
      {dir, String.trim(head)}
    end

    defp groom_walked_on!(paths) do
      walked_on = Enum.map(paths, &%{path: &1, holds: "present"})
      [outcome, walk, design] = @groomed_plan.checks
      groom!(%{@groomed_plan | checks: [outcome, Map.put(walk, :walked_on, walked_on), design]})
    end

    defp qa_state_steps(head) do
      for %{type: "step.completed", payload: %{step_id: "qa_state"} = payload, head_sha: ^head} <-
            RunStore.list_ticket_events(@issue_id, []),
          do: payload
    end

    test "a head that misses a QA check's seed state goes to Rework with no QA session, told what is missing" do
      {workspace, head} = seeded_workspace!()
      groom_walked_on!(["priv/qa_seed/demo/split.json"])

      log = capture_log(fn -> assert :ok = run(workspace, run_id: "run-qa-1") end)

      assert log =~ "QA for TP-816 head=#{head} goes back to Rework without a QA session"
      refute_received {:qa_agent_run, _job, _settings}
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert verdicts() == []

      assert [%{outcome: "failed", qa_state: [c2, %{check_id: "c3", status: "unjudged"}]}] = qa_state_steps(head)
      assert %{check_id: "c2", status: "missing", paths: [%{path: "priv/qa_seed/demo/split.json", why: "absent"}]} = c2

      assert [%{state: :open, finding: %{run_id: "run-qa-1", payload: %{class: "qa_state", description: description}}}] =
               @issue_id |> RunStore.list_ticket_events([]) |> SymphonyElixir.TicketEvents.findings()

      assert description =~ "QA check c2 (The dashboard shows the result.)"

      assert description =~
               "priv/qa_seed/demo/split.json (the plan says the seed or fixtures hold it already; the head does not hold it)"
    end

    test "a head that holds every QA check's seed state goes on to the QA session" do
      {workspace, head} = seeded_workspace!()
      groom_walked_on!(["priv/qa_seed/demo/seed.json"])

      capture_log(fn -> assert :ok = run(workspace, run_id: "run-qa-1") end)

      assert_received {:qa_agent_run, _job, _settings}

      assert [%{outcome: "passed", qa_state: [%{check_id: "c2", status: "held"}, %{check_id: "c3", status: "unjudged"}]}] =
               qa_state_steps(head)
    end
  end

  describe "a recorded test proof" do
    # Step 1's proof is an event, as the implementer records it; the description names none.
    setup do
      clear_store!()
      record_proof!(1, "test/check_test.exs")
      :ok
    end
  end

  # A reused workspace still holds the head of its last run, while branch upkeep merged the base
  # branch into the PR after the approve. `origin` is a bare repo holding the PR head where GitHub
  # keeps it, `refs/pull/816/head`.
  describe "the workspace synced to the PR head" do
    # The walkthrough's step 1 is proved by an event.
    setup do
      clear_store!()
      record_proof!(1, "test/check_test.exs")
      :ok
    end

    test "a workspace the re-sync cannot bring to the PR head pauses on the Unblock reason" do
      {workspace, head} = git_workspace!()
      pr_head = "9999999999999999999999999999999999999999"

      capture_log(fn -> assert :ok = run(workspace, nothing_opts(github_diff(pr_head, 2))) end)

      assert deciding() == nil
      assert {:ok, %{reasons: [%{text: text, releasable: true}]}} = Pauses.get({:ticket, @repo_key, @issue_id})
      assert text =~ "QA found no change in its workspace at #{String.slice(head, 0, 12)}, but GitHub's PR head 999999999999 changes 2 files"
    end
  end

  describe "the pass's ledger events" do
    setup do
      :ok = RunStore.clear()
      :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url})
      :ok
    end

    defp events, do: SymphonyElixir.TicketEvents.query(@issue_id, limit: 200)

    defp agent_result(result), do: Process.put(:qa_agent_result, {:ok, %{result: result, tokens: %{}}})

    test "findings given only as lines are recorded with no step or evidence" do
      {workspace, _head} = git_workspace!()
      agent_result(%{verdict: :fail, summary: "No.", steps: [], findings: ["The header is clipped."]})

      assert :ok = run(workspace, run_id: "run-qa-3")

      assert [%{type: "finding.recorded", artifacts: [], payload: %{description: "The header is clipped."} = payload}, %{type: "verdict.recorded"}] =
               Enum.filter(events(), &(&1.type in ["evidence", "finding.recorded", "verdict.recorded"]))

      refute Map.has_key?(payload, :step)
    end

    # A finding QA recorded, resolved by a rework run on `head`.
    defp resolved_finding!(fields, head) do
      payload = Map.merge(%{class: "unclassified", severity: "unrated", description: "The row is clipped."}, fields)
      {:ok, finding} = SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "finding.recorded", payload, actor: {:agent, "run-qa-0", "qa"})

      {:ok, resolution} =
        SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "finding.resolved", %{finding_id: finding.id, how: "Let the row wrap"}, actor: {:agent, "run-rw", "rework"}, head_sha: head)

      {finding, resolution}
    end

    defp finding_states do
      @issue_id |> RunStore.list_ticket_events([]) |> SymphonyElixir.TicketEvents.findings() |> Map.new(&{&1.finding.id, &1})
    end

    test "a fail on the same step reopens the resolved finding, pointing at the resolution it supersedes" do
      {workspace, head} = git_workspace!()
      {finding, resolution} = resolved_finding!(%{step: "Step 2", viewport: "1400×900 pt"}, head)
      {elsewhere, _other} = resolved_finding!(%{step: "Step 3"}, head)

      findings = [
        %{summary: "The row is still clipped.", step: "step 2", viewport: "1400×900 pt", evidence: ["qa-evidence/row.png"]},
        %{summary: "The row is clipped again.", step: "Step 2", viewport: "1400×900 pt"},
        "The header is clipped."
      ]

      agent_result(%{verdict: :fail, summary: "Still clipped.", steps: [], findings: findings})

      assert :ok = run(workspace, run_id: "run-qa-9")
      assert :ok = run(workspace, run_id: "run-qa-9")

      assert [_found, _elsewhere_found, reopen, second, header] = Enum.filter(events(), &(&1.type == "finding.recorded"))
      assert reopen.supersedes == resolution.id
      assert reopen.payload.evidence == ["qa-evidence/row.png"]
      # One report finding supersedes a resolution at most; a finding with no step matches none.
      assert second.supersedes == nil
      assert header.supersedes == nil

      states = finding_states()
      assert %{state: :reopened, reopened_by: %{id: reopen_id}, superseded: %{id: superseded}} = states[finding.id]
      assert {reopen_id, superseded} == {reopen.id, resolution.id}
      assert %{state: :resolved} = states[elsewhere.id]
    end

    test "a fail with no findings records its failing steps as findings, and moves on a reason of its own" do
      {workspace, head} = git_workspace!()
      step = %{name: "Open the home", status: "fail", details: "It is blank.", evidence: []}
      agent_result(%{verdict: :fail, summary: "No.", steps: [step], findings: []})

      log = capture_log(fn -> assert :ok = run(workspace, run_id: "run-qa-2") end)

      assert [%{type: "finding.recorded", payload: %{description: "Open the home: It is blank.", step: "Open the home"}}] =
               Enum.filter(events(), &(&1.type == "finding.recorded"))

      assert log =~ "QA failed for TP-816 head=#{head}: the run could not verify the change"
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
    end

    test "a fail matches the viewport too: the same step at another viewport is a new finding" do
      {workspace, head} = git_workspace!()
      {finding, _resolution} = resolved_finding!(%{step: "Step 2", viewport: "1400×900 pt"}, head)

      agent_result(%{verdict: :fail, summary: "Clipped.", steps: [], findings: [%{summary: "clipped.", step: "Step 2", viewport: "2560×1440 pt"}]})

      assert :ok = run(workspace, run_id: "run-qa-10")

      assert %{state: :resolved} = finding_states()[finding.id]
      assert [%{supersedes: nil}] = Enum.filter(events(), &(&1.type == "finding.recorded" and &1.run_id == "run-qa-10"))
    end

    test "a pass confirms every finding resolved and awaiting QA, by that verdict, once however often it is handled" do
      {workspace, head} = git_workspace!()
      {finding, resolution} = resolved_finding!(%{step: "Step 2"}, "0ld0ld0ld")
      {on_head, on_head_resolution} = resolved_finding!(%{step: "Step 3"}, head)
      {:ok, open} = SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "finding.recorded", %{class: "unclassified", severity: "unrated", description: "Open."}, actor: {:agent, "run-qa-0", "qa"})

      agent_result(%{verdict: :pass, summary: "Fine.", steps: [], findings: []})
      assert :ok = run(workspace, run_id: "run-qa-11")
      assert :ok = run(workspace, run_id: "run-qa-11")

      assert [first, second] = Enum.filter(events(), &(&1.type == "finding.confirmed"))
      assert %{actor: %{kind: :machine}, run_id: "run-qa-11", head_sha: ^head, payload: payload} = first
      assert %{finding_id: finding_id, resolution: resolution_id, head: ^head} = payload
      assert {finding_id, resolution_id} == {finding.id, resolution.id}
      assert second.payload.resolution == on_head_resolution.id
      assert first.summary.title == "QA confirmed a finding fixed"

      states = finding_states()
      assert %{state: :confirmed, resolution: ^resolution} = states[finding.id]
      assert %{state: :confirmed} = states[on_head.id]
      assert %{state: :open} = states[open.id]
    end
  end

  describe "the operator's walkthrough" do
    setup do
      :ok = RunStore.clear()
      :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url})
      root = Path.join(System.tmp_dir!(), "qa-walkthrough-#{System.unique_integer([:positive])}")
      projects = Path.join(root, "projects")
      Application.put_env(:symphony_elixir, :claude_projects_dir, projects)

      on_exit(fn ->
        Application.delete_env(:symphony_elixir, :claude_projects_dir)
        File.rm_rf(root)
        File.rm_rf(SymphonyElixir.Paths.artifacts_dir())
      end)

      %{settings: settings!(%{"workspace" => %{"root" => Path.join(root, "workspaces")}, "auto_review" => %{"kind" => "claude"}}), projects: projects}
    end
  end

  describe "a pass on an earlier head, once a fix pushed a new one" do
    # The decision QA makes on the fix's own paths, over the test map, as `QaPolicy` reads it in a clone.
    defmodule EarlierPassPolicy do
      alias SymphonyElixir.QaPolicy
      alias SymphonyElixir.TestSupport.QaMap

      defdelegate decide(issue, settings, opts), to: SymphonyElixir.QaVerificationSupport.RunPolicy

      def fix_decision(issue, settings, opts),
        do: QaPolicy.fix_decision(issue, settings, Keyword.put(opts, :read_manifest, fn _workspace, _sha -> {:ok, QaMap.manifest()} end))
    end

    # The ticket's branch, one commit QA passed ahead of its base branch.
    defp passed_workspace! do
      {workspace, base} = git_workspace!()
      {_out, 0} = System.cmd("git", ["update-ref", "refs/remotes/origin/main", base], cd: workspace)
      passed = push!(workspace, "lib/symphony_elixir/cli.ex", "the change")
      :ok = put_verdict(@repo_key, @issue_id, "qa", passed, "pass")
      {workspace, passed}
    end

    defp push!(workspace, path, content) do
      File.mkdir_p!(Path.dirname(Path.join(workspace, path)))
      File.write!(Path.join(workspace, path), content)
      {_out, 0} = System.cmd("git", ["add", "."], cd: workspace)
      {_out, 0} = System.cmd("git", ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", path], cd: workspace)
      {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: workspace)
      String.trim(head)
    end

    test "a fix that touched only a test keeps the pass and its proofs: on to Merging with no session" do
      :ok = groom!()
      prove_check!("c1", "test/check_test.exs")

      for id <- ["c2", "c3"] do
        proof = %{check_id: id, by: "qa", details: "It passed."}
        {:ok, _event} = SymphonyElixir.TicketChecks.prove(@repo_key, @issue_id, proof, actor: {:agent, "run-qa", "qa"})
      end

      {workspace, passed} = passed_workspace!()
      fixed = push!(workspace, "test/cli_test.exs", "the fix")

      log = capture_log(fn -> assert :ok = run(workspace, qa_policy: EarlierPassPolicy) end)

      assert log =~ "QA carried the earlier pass for TP-816 head=#{fixed}; not verifying again"
      refute_received {:qa_agent_run, _, _}
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert [carried, %{outcome: "pass", head_sha: ^passed}] = verdicts()
      assert %{outcome: "pass", head_sha: ^fixed, details: %{carried: true, reason: reason}} = carried
      assert reason =~ "QA passed #{String.slice(passed, 0, 8)}, and the pushes since do not touch what it tested: "
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "carried forward: #{reason}"
      assert SymphonyElixir.TicketJourney.owed_by_qa(issue()) == []

      # No run gave the carried verdict.
      assert %{run_id: nil} = @issue_id |> SymphonyElixir.TicketEvents.query(types: ["verdict.recorded"]) |> List.last()
    end

    test "a fix that touched the product is walked again" do
      {workspace, passed} = passed_workspace!()
      fixed = push!(workspace, "lib/symphony_elixir/cli.ex", "the fix")

      log = capture_log(fn -> assert :ok = run(workspace, qa_policy: EarlierPassPolicy) end)

      assert log =~ "QA walks TP-816 again head=#{fixed}: the pushes since its pass on #{passed} touch what it tested: the change reaches cli"
      assert_received {:qa_agent_run, %{sha: ^fixed}, _settings}
      assert [%{outcome: "pass", head_sha: ^fixed}, %{head_sha: ^passed}] = verdicts()
    end

    test "a check only QA proves that is open is walked, whatever the fix touched" do
      :ok = groom!()
      {workspace, _passed} = passed_workspace!()
      fixed = push!(workspace, "test/cli_test.exs", "the fix")

      assert :ok = run(workspace, qa_policy: EarlierPassPolicy)
      assert_received {:qa_agent_run, %{sha: ^fixed}, _settings}
    end

    test "a merge a person confirmed under the pass is not asked again; one nobody confirmed is" do
      by_hand = settings!(%{"manual_review" => "on"})

      for {entered_merging?, asked?} <- [{true, false}, {false, true}] do
        clear_store!()
        {workspace, _passed} = passed_workspace!()

        if entered_merging? do
          {:ok, _event} = SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "phase.entered", %{from: "QA", to: "Merging"})
        end

        push!(workspace, "test/cli_test.exs", "the fix")
        capture_log(fn -> assert :ok = run(workspace, qa_policy: EarlierPassPolicy, settings: by_hand) end)

        assert deciding() != nil == asked?

        if asked?,
          do: refute_received({:memory_tracker_state_update, _, _}),
          else: assert_received({:memory_tracker_state_update, @issue_id, "Merging"})

        refute_received {:qa_agent_run, _, _}
      end
    end

    test "passed_other_head?/3: only the newest verdict, a pass, on another head" do
      refute QaVerification.passed_other_head?(@repo_key, @issue_id, "new-head")
      :ok = put_verdict(@repo_key, @issue_id, "qa", "old-head", "pass")
      assert QaVerification.passed_other_head?(@repo_key, @issue_id, "new-head")
      refute QaVerification.passed_other_head?(@repo_key, @issue_id, "old-head")
      refute QaVerification.passed_other_head?(@repo_key, @issue_id, nil)
      :ok = put_verdict(@repo_key, @issue_id, "qa", "old-head", "fail")
      refute QaVerification.passed_other_head?(@repo_key, @issue_id, "new-head")
    end
  end
end
