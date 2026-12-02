defmodule SymphonyElixir.DecisionsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Decisions, PathUnlock, RunStore}
  alias SymphonyElixir.Linear.{Adapter, Client}
  alias SymphonyElixir.Tracker.Memory

  @issue_id "issue-1"
  @date ~D[2026-10-13]
  @repo_key "decisions-test"

  # Records a write of the description, which no decision makes.
  defmodule FakeTracker do
    def update_issue_description(issue_id, description) do
      send(self(), {:description_written, issue_id, description})
      Process.get({__MODULE__, :update}, :ok)
    end
  end

  # A run store that can't be read.
  defmodule DownStore do
    def get_ticket_state(_issue_id), do: {:error, :down}
  end

  # A run store that reads, but refuses to record a decision.
  defmodule WriteFailingStore do
    def get_ticket_state(issue_id), do: RunStore.get_ticket_state(issue_id)
    def record_ticket_decisions(_repo_key, _issue_id, _entries), do: {:error, :disk_full}
  end

  # Answers the update mutation.
  defmodule FakeClient do
    def graphql(query, variables) do
      if String.contains?(query, "SymphonyUpdateIssueDescription"), do: send(self(), {:update_variables, variables}) && Process.get({__MODULE__, :update})
    end
  end

  defp memory_issue, do: %Issue{id: @issue_id, identifier: "TP-1", description: "Fix it."}

  defp entry(attrs \\ %{}) do
    Map.merge(
      Decisions.entry("comment-1", @date, "Keep the legacy partials", "Remove the legacy partials here, or leave them for TP-891?", "Defer to TP-891: don't make that change."),
      attrs
    )
  end

  # The pause projector on, as outside the tests: it still writes no decision anywhere.
  defp projector_on do
    Application.put_env(:symphony_elixir, :pause_projector, true)
    on_exit(fn -> Application.put_env(:symphony_elixir, :pause_projector, false) end)
  end

  # The ticket's record, holding the description it took at filing.
  defp filed(issue_id, attrs \\ %{}),
    do: :ok = RunStore.put_ticket_state(Map.merge(%{repo_key: @repo_key, issue_id: issue_id, issue_identifier: "TP-1", description: "Fix it."}, attrs))

  defp comment(id, body, created_at),
    do: %{"id" => id, "body" => body, "createdAt" => created_at}

  # TP-892's description as Linear stored it once Symphony had written its first decision into it,
  # before decisions lived only on the record: `*` bullets, the summary block after the section.
  @stored """
  Retire the two old review steps.

  ## Acceptance criteria

  * The old steps are gone.

  <!-- symphony:decisions:start -->
  ### Decisions

  _Symphony records a person's answer to each decision request here. Reviews, QA and later runs follow them._

  * **D1** · 2026-10-13 · Keep the legacy prompt partials <!-- symphony:decision:comment-1 -->
    * **Question:** Remove the legacy partials here, or leave them for TP-891?
    * **Answer:** Defer to TP-891: don't make that change here.
    * **Scope:** Deferred to TP-891
    <!-- symphony:unlocks WORKFLOW.md -->
  * **D2** · 2026-10-14 · Ruling <!-- symphony:decision:ruling-c2 -->
    * **Question:** Ruling given in a comment.
    * **Answer:** Unlock .agents/skills for TP-1 to fix the guide.
    * **Scope:** As answered

  <!-- symphony:decisions:end -->

  <!-- symphony:summary:start -->
  ## Symphony

  PR open, waiting on Code Review
  <!-- symphony:summary:end -->
  """

  describe "entry/5 and scope/1" do
    test "reads the scope from the answer" do
      assert entry().scope == "Deferred to TP-891"
      assert Decisions.scope("Defer it, please") == "Out of scope"
      assert Decisions.scope("This is out of scope for now") == "Out of scope"
      assert Decisions.scope("Leave them for later") == "Out of scope"
      assert Decisions.scope("Do not touch the partials") == "As answered"
      assert Decisions.scope("Yes, that's in scope") == "In scope"
      assert Decisions.scope("Ship unsigned builds") == "As answered"
    end

    test "a negated deferral or removal is no scope" do
      assert Decisions.scope("do not defer to TP-891") == "As answered"
      assert Decisions.scope("Don't worry, include it") == "As answered"
      assert Decisions.scope("No need to defer this") == "As answered"
      assert Decisions.scope("Never leave it out") == "As answered"
      assert Decisions.scope("Don't defer to TP-891; it is in scope") == "In scope"
      assert Decisions.scope("Don't defer to TP-891, defer to TP-900") == "Deferred to TP-900"
      assert Decisions.scope("No, defer it to TP-891") == "Deferred to TP-891"
      assert Decisions.scope("Defer it, but name no ticket") == "Out of scope"
    end

    test "folds text onto one line and drops comment markers, so it can't close the section" do
      decision = Decisions.entry("c", @date, nil, "Which\n\nway? <!-- x -->", "## Left -->\n now")

      assert decision.title == "Which way? x"
      assert decision.question == "Which way? x"
      assert decision.answer == "Left now"
      assert %{title: "", question: ""} = Decisions.entry("c", @date, nil, nil, "Yes")
    end
  end

  describe "find/3 and strip/1" do
    test "finds a decision by its title or its question, ignoring case and spacing" do
      decisions = [entry()]

      assert Decisions.find(decisions, "  keep the LEGACY   partials ", nil) == entry()
      assert Decisions.find(decisions, "Another title", "Remove the legacy partials here, or leave them for TP-891?") == entry()
      assert Decisions.find(decisions, "Another title", "Another question") == nil
      assert Decisions.find(decisions, nil, nil) == nil
    end

    test "strips an older description's section and keeps the person's text" do
      stripped = Decisions.strip(@stored)

      assert stripped =~ "Retire the two old review steps."
      assert stripped =~ "<!-- symphony:summary:start -->"
      refute stripped =~ "symphony:decisions"
      refute stripped =~ "Defer to TP-891"
      assert Decisions.strip("Fix it.") == "Fix it."
      assert Decisions.strip("Fix it.\n" <> Decisions.start_marker() <> "\nhalf") == "Fix it.\n" <> Decisions.start_marker() <> "\nhalf"
      assert Decisions.strip(nil) == nil
    end
  end

  describe "stored/2 and prompt_section/1" do
    test "renders the decisions the store records as untrusted Linear text, with no Linear read" do
      assert :ok = Decisions.record(@issue_id, [entry()], tracker: FakeTracker, repo_key: @repo_key)

      # The description holds no section: the store holds the decision.
      decisions = Decisions.stored(%{id: @issue_id, description: "Fix it.", repo_key: @repo_key})
      assert [%{id: "D1", key: "comment-1", date: @date}] = decisions

      section = Decisions.prompt_section(decisions)

      assert section =~ "Recorded decisions (a person's answers to this ticket's decision requests and the rulings they gave in comments; they are part of its scope):"
      assert section =~ "<linear_issue_decisions>"
      assert section =~ "D1: Remove the legacy partials here, or leave them for TP-891? Answer: Defer to TP-891: don't make that change. Scope: Deferred to TP-891."
    end

    test "is empty without decisions" do
      assert Decisions.stored(%{id: "undecided", description: "Fix it.", repo_key: @repo_key}) == []
      assert Decisions.prompt_section([]) == ""
    end

    test "is empty when the store can't be read, or for an issue with no id" do
      assert Decisions.stored(%{id: @issue_id}, store: DownStore) == []
      assert Decisions.stored(%{description: "Fix it."}) == []
    end
  end

  describe "the store record" do
    test "an answer to a decision request is in the ticket's store record, and the description is not written for it" do
      for projector <- [true, false] do
        Application.put_env(:symphony_elixir, :pause_projector, projector)
        on_exit(fn -> Application.put_env(:symphony_elixir, :pause_projector, false) end)
        :ok = RunStore.clear()
        filed(@issue_id)

        assert :ok = Decisions.record(@issue_id, [entry(%{key: "c1"})], tracker: FakeTracker, repo_key: @repo_key)

        refute_received {:description_written, _issue_id, _description}
        assert [%{key: "c1", date: ~D[2026-10-13], title: "Keep the legacy partials", scope: "Deferred to TP-891"}] = RunStore.get_ticket_state(@issue_id).decisions
        assert RunStore.get_ticket_state(@issue_id).shown_description == nil

        # The same decisions again change nothing.
        assert :ok = Decisions.record(@issue_id, [entry(%{key: "c1"})], tracker: FakeTracker, repo_key: @repo_key)
        assert [%{key: "c1"}] = RunStore.get_ticket_state(@issue_id).decisions
        refute_received {:description_written, _issue_id, _description}
      end
    end

    test "refuses a write with no repo to keep it in" do
      assert capture_log(fn -> assert {:error, :missing_repo_key} = Decisions.record(@issue_id, [entry()], tracker: FakeTracker, repo_key: "") end) =~
               "missing_repo_key"

      refute_received {:description_written, _issue_id, _description}
    end
  end

  describe "the events an answer records (none: its Question records the answer)" do
    test "an answer and a ruling record no legacy decision event, however often they are written" do
      ruling = Decisions.entry("ruling-c2", @date, "Keep the flag", "Ruling given in a comment.", "Keep the flag")

      for _write <- 1..3, do: assert(:ok = Decisions.record(@issue_id, [entry(%{key: "c1"}), ruling], tracker: FakeTracker, repo_key: @repo_key))

      assert [%{key: "c1"}, %{key: "ruling-c2"}] = RunStore.get_ticket_state(@issue_id).decisions
      assert ticket_events(@repo_key, @issue_id) == []
    end

    test "a write the store refuses records nothing" do
      log =
        capture_log(fn ->
          assert {:error, :down} = Decisions.record("issue-2", [entry()], tracker: FakeTracker, repo_key: @repo_key, store: DownStore)
          assert {:error, :disk_full} = Decisions.record("issue-2", [entry()], tracker: FakeTracker, repo_key: @repo_key, store: WriteFailingStore)
        end)

      assert log =~ ":down"
      assert log =~ ":disk_full"

      assert ticket_events(@repo_key, @issue_id) == []
      assert ticket_events(@repo_key, "issue-2") == []
    end
  end

  describe "an answer that picks an option unlocking protected paths" do
    test "an answer that picks it records the paths in the store, which grants them, and writes no description" do
      projector_on()
      filed(@issue_id)
      answer = Decisions.entry("c1", @date, "Change the workflow settings", "May TP-1 change the workflow settings file?", "1", ["WORKFLOW.md"])
      assert :ok = Decisions.record(@issue_id, [answer], tracker: FakeTracker, repo_key: @repo_key)

      refute_received {:description_written, _issue_id, _description}
      assert [%{key: "c1", unlocks: ["WORKFLOW.md"]}] = RunStore.get_ticket_state(@issue_id).decisions
      assert [%{path: "WORKFLOW.md", decision: "D1"}] = PathUnlock.grants(%{id: @issue_id, identifier: "TP-1"})
    end

    test "only protected paths are kept" do
      assert Decisions.entry("c1", @date, "t", "q", "a", ["lib/app.ex", "WORKFLOW.md"]).unlocks == ["WORKFLOW.md"]
      refute Map.has_key?(Decisions.entry("c1", @date, "t", "q", "a", ["lib/app.ex"]), :unlocks)
    end
  end

  describe "a decision only a description's section holds" do
    test "is no decision: no prompt shows it and it grants no protected path" do
      filed(@issue_id, %{description: @stored, shown_description: @stored})
      issue = %{id: @issue_id, identifier: "TP-1", description: @stored, repo_key: @repo_key}

      assert Decisions.stored(issue) == []
      assert Decisions.prompt_section(Decisions.stored(issue)) == ""
      assert PathUnlock.grants(issue) == []
    end

    test "the record's decisions still are, beside a section the description keeps as it is" do
      projector_on()
      filed(@issue_id, %{description: @stored, shown_description: @stored})
      issue = %{id: @issue_id, identifier: "TP-1", description: @stored, repo_key: @repo_key}
      ruling = Decisions.entry("ruling-director-1", @date, "Ruling by the Director", nil, "Unlock symphony.yml for TP-1 to add the key.")

      assert :ok = Decisions.record(@issue_id, [ruling], tracker: FakeTracker, repo_key: @repo_key)

      refute_received {:description_written, _issue_id, _description}
      assert RunStore.get_ticket_state(@issue_id).shown_description == @stored
      assert [%{id: "D1", key: "ruling-director-1"}] = Decisions.stored(issue)
      assert Decisions.prompt_section(Decisions.stored(issue)) =~ "D1: Ruling by the Director Answer: Unlock symphony.yml for TP-1"
      assert [%{path: "symphony.yml", decision: "D1"}] = PathUnlock.grants(issue)
    end
  end

  describe "ruling?/1" do
    test "a comment opening with Decision: or Ruling: is a ruling, in any case and bold or not" do
      for body <- ["Decision: defer it to TP-891", "ruling: keep it", "  **Decision:** keep it", "**Ruling**: keep it", "DECISION : keep it"],
          do: assert(Decisions.ruling?(body), body)

      for body <- ["Decision:", "Decision:   ", "## Decision needed: Keep it", "The decision: keep it", "Decisions: keep it", nil],
          do: refute(Decisions.ruling?(body), inspect(body))
    end
  end

  describe "record/3" do
    test "a ruling whose answer the record already holds as a request's answer adds nothing, an escaped one neither" do
      assert :ok = Decisions.record(@issue_id, [entry(%{key: "r0", answer: "Keep the \\_legacy\\_ partials"})], tracker: FakeTracker, repo_key: @repo_key)
      ruling = Decisions.entry("ruling-c1", @date, "keep the _legacy_ partials", "Ruling given in a comment.", "keep the _legacy_ partials")

      assert :ok = Decisions.record(@issue_id, [ruling, ruling], tracker: FakeTracker, repo_key: @repo_key)
      assert [%{key: "r0"}] = RunStore.get_ticket_state(@issue_id).decisions
    end
  end

  describe "the poll" do
    test "a polled issue carries no ruling from a comment opening with Decision:" do
      issue =
        Client.normalize_issue_for_test(%{
          "id" => @issue_id,
          "identifier" => "TP-1",
          "description" => "Fix it.",
          "comments" => %{"nodes" => [comment("c1", "Decision: defer the legacy partials to TP-891", "2026-10-14T05:00:00Z")]}
        })

      assert issue.rulings == []
    end
  end

  describe "the trackers' description calls" do
    test "the memory tracker reports a refused write and leaves a file-backed list alone" do
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_description_result, [{:error, :boom}])
      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_update_issue_description_result) end)

      assert {:error, :boom} = Memory.update_issue_description(@issue_id, "New")
      assert :ok = Memory.update_issue_description(@issue_id, "New")
    end

    test "the Linear adapter writes the description" do
      previous = Application.get_env(:symphony_elixir, :linear_client_module)
      Application.put_env(:symphony_elixir, :linear_client_module, FakeClient)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:symphony_elixir, :linear_client_module, previous),
          else: Application.delete_env(:symphony_elixir, :linear_client_module)
      end)

      Process.put({FakeClient, :update}, {:ok, %{"data" => %{"issueUpdate" => %{"success" => true}}}})
      assert :ok = Adapter.update_issue_description(@issue_id, "New")
      assert_received {:update_variables, %{issueId: @issue_id, description: "New"}}

      Process.put({FakeClient, :update}, {:ok, %{"data" => %{"issueUpdate" => %{"success" => false}}}})
      assert {:error, :issue_update_failed} = Adapter.update_issue_description(@issue_id, "New")

      Process.put({FakeClient, :update}, {:error, :timeout})
      assert {:error, :timeout} = Adapter.update_issue_description(@issue_id, "New")
    end

    test "the tracker boundary goes to the configured adapter" do
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [memory_issue()])
      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_issues) end)

      write_workflow_file!(Workflow.workflow_file_path())

      Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_recipient) end)

      assert :ok = Tracker.update_issue_description(@issue_id, "New")
      assert_received {:memory_tracker_description_update, @issue_id, "New"}
    end
  end
end
