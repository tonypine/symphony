defmodule SymphonyElixir.Inbox.FromRecordTest do
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.HumanActions.Request
  alias SymphonyElixir.Inbox
  alias SymphonyElixir.Inbox.{FromRecord, Item}
  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.{Pauses, PlanBrief, TicketEvents, TicketState}

  @repo_key "inbox-from-record"
  @fixture "test/fixtures/inbox/situation.exs"
  @backfilled "test/fixtures/inbox/backfilled_questions.exs"
  @director %{kind: :person, name: "Director"}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  defp settings do
    {:ok, settings} = Schema.parse(%{"tracker" => %{"kind" => "linear"}})
    settings
  end

  defp situation do
    {situation, _binding} = Code.eval_file(@fixture)
    situation
  end

  defp items(records, snapshot \\ %{}), do: FromRecord.items(records, snapshot, settings_fun: fn @repo_key -> settings() end)

  # What an observation of the node writes, at the move into its state, and what the fixture says
  # the record holds beside it.
  defp record(situation, node) do
    entered_at =
      node["history"]["nodes"]
      |> Enum.map(fn %{"createdAt" => at} -> at |> DateTime.from_iso8601() |> elem(1) end)
      |> Enum.max(DateTime)

    {record, :changed} = @repo_key |> TicketState.new(node["id"], %{}) |> TicketState.observe(Client.normalize_issue_for_test(node), entered_at)
    id = node["id"]

    record
    |> Map.merge(%{
      questions: Map.get(situation.questions, id, []),
      pause: pause(situation, id),
      projected: %{labels: [], section: nil, comments: Map.get(situation.projected, id, %{})}
    })
    |> TicketState.normalize()
  end

  defp pause(situation, id) do
    case Map.get(situation.pauses, id) do
      nil -> nil
      pause -> Pauses.normalize(Map.put(pause, :subject, {:ticket, @repo_key, id}))
    end
  end

  # The plan's brief as Symphony captures it when the plan enters `Plan Review`.
  defp capture_plan_brief(record, node) do
    id = node["id"]
    client = fn _query, %{id: ^id}, _opts -> {:ok, %{"data" => %{"issue" => node}}} end
    :ok = RunStore.put_ticket_state(record)
    opts = [linear_client: client, settings: settings(), now: ~U[2026-10-20 07:00:30Z]]
    {:ok, brief} = PlanBrief.capture({@repo_key, record.issue_id}, opts)
    TicketState.normalize(%{record | plan_brief: brief})
  end

  defp records(situation) do
    for node <- situation.nodes do
      record = record(situation, node)
      if record.phase == "Plan Review", do: capture_plan_brief(record, node), else: record
    end
  end

  # What the Inbox serves over the same records: the rows with the `references` and `context` it adds.
  defp served(records, snapshot) do
    snapshot
    |> Inbox.items(records: fn -> records end, settings_fun: fn @repo_key -> settings() end, github_repos: %{}, name: {:test, make_ref()})
    |> Enum.map(&Map.drop(&1, [:references, :context]))
  end

  describe "the Inbox" do
    test "the fixture's request comments are what the pause projector renders from its Questions" do
      situation = situation()

      for node <- situation.nodes, question <- Map.get(situation.questions, node["id"], []) do
        %{comment: comment_id} = situation.projected[node["id"]][question.id]
        assert Enum.find(node["comments"]["nodes"], &(&1["id"] == comment_id))["body"] == Request.render_question(question)
      end
    end

    test "the Inbox serves the rows built from the records, in order, field by field" do
      situation = situation()
      records = records(situation)

      new = items(records, situation.snapshot)

      assert Enum.map(new, &{&1.kind, &1.identifier}) == [
               {:clarify, "SHOP-5"},
               {:plan, "SHOP-3"},
               {:action, "SHOP-1"},
               {:action, "SHOP-2"},
               {:blocked, "SHOP-4"}
             ]

      assert served(records, situation.snapshot) == new

      # The record names each request's Question.
      assert [nil, nil, "q-signing", "q-merge", nil] == Enum.map(new, &get_in(&1, [:review, :question_id]))
      assert [%{question_id: "q-plan", comment_id: "c-plan"}] = Enum.find(new, &(&1.kind == :plan)).review.decisions
      assert %{confirm: "Merging"} = Enum.find(new, &(&1.identifier == "SHOP-2")).review
    end
  end

  describe "items/3" do
    setup do
      situation = situation()
      {:ok, situation: situation, records: records(situation)}
    end

    test "a ticket whose question was answered on the record yields no row", %{situation: situation, records: records} do
      signing = Enum.find(records, &(&1.issue_identifier == "SHOP-1"))
      answer = %{text: "Add it", option: 1, by: %{kind: :person, name: "Director"}, at: ~U[2026-10-20 13:00:00Z], scope: :ticket}
      answered = TicketState.normalize(%{signing | questions: Enum.map(signing.questions, &%{&1 | state: :answered, answer: answer})})

      assert [] = items([answered])
      refute Enum.any?(items([answered | records -- [signing]], situation.snapshot), &(&1.identifier == "SHOP-1"))
    end

    test "each open question is a row of its own, oldest first", %{records: records} do
      signing = Enum.find(records, &(&1.issue_identifier == "SHOP-1"))
      [first] = signing.questions
      second = %{first | id: "q-second", title: "Rotate the key", asked_at: ~U[2026-10-20 10:30:00Z]}

      rows = items([TicketState.normalize(%{signing | questions: [second, first], projected: nil})])

      assert [{"Add the signing secret", ~U[2026-10-20 10:00:00.000Z]}, {"Rotate the key", ~U[2026-10-20 10:30:00Z]}] = Enum.map(rows, &{&1.ask, &1.waiting_since})
      assert Enum.all?(rows, &(&1.review.comment_id == nil))
    end

    test "running tickets and tickets the orchestrator saw leave review are dropped; a pause stays", %{records: records} do
      watching = [%{issue_id: "id-SHOP-3", state: "Waiting on sub-tickets"}, %{issue_id: "id-SHOP-1", state: "Done"}, %{issue_id: "id-SHOP-4", state: "Rework"}]
      rows = items(records, %{running: [%{issue_id: "id-SHOP-2"}], watching: watching})

      assert [{:blocked, "SHOP-4", "Rework"}] = Enum.map(rows, &{&1.kind, &1.identifier, &1.state})

      kept = items(records, %{watching: [%{issue_id: "id-SHOP-3", state: "plan review"}, %{issue_id: "id-SHOP-1", state: "Plan Review"}]})
      assert Enum.map(kept, & &1.identifier) == ["SHOP-3", "SHOP-1", "SHOP-2", "SHOP-4"]
    end

    test "a run whose step waits for the answer to its Question lists it; any other run of the ticket hides it", %{records: records} do
      listed = fn step -> records |> items(%{running: [%{issue_id: "id-SHOP-2", step: step}]}) |> Enum.map(& &1.identifier) end

      assert "SHOP-2" in listed.(%{waiting: "answer", question_id: "q-merge"})
      refute "SHOP-2" in listed.(%{waiting: "slot", question_id: nil})
      refute "SHOP-2" in listed.(%{waiting: nil, question_id: nil})
      refute "SHOP-2" in listed.(nil)
    end

    test "working_ids/1 leaves out the runs waiting for an answer" do
      running = [%{issue_id: "working"}, %{issue_id: "on-a-step", step: %{waiting: nil}}, %{issue_id: "paused", step: %{waiting: "answer"}}]
      snapshot = %{running: running}

      assert FromRecord.working_ids(snapshot) == MapSet.new(["working", "on-a-step"])
      assert FromRecord.working_ids(%{}) == MapSet.new()
    end

    test "a question of a ticket the orchestrator watches in the state it is listed in stays, as a stopped park's does", %{records: records} do
      [listed] = items(records) |> Enum.filter(&(&1.identifier == "SHOP-1"))
      watched = String.upcase(" #{listed.state} ")

      assert [%{identifier: "SHOP-1", state: ^watched}] = records |> items(%{watching: [%{issue_id: "id-SHOP-1", state: watched}]}) |> Enum.filter(&(&1.identifier == "SHOP-1"))
      assert [] = records |> items(%{watching: [%{issue_id: "id-SHOP-1", state: nil}]}) |> Enum.filter(&(&1.identifier == "SHOP-1"))
    end

    test "a clarification for a ticket already listed adds no row, and a record with no issue id none", %{situation: situation, records: records} do
      plan = Enum.find(records, &(&1.issue_identifier == "SHOP-3"))
      [clarification] = situation.snapshot.awaiting_clarification
      snapshot = %{awaiting_clarification: [%{clarification | issue_id: plan.issue_id}], skipped: [%{issue_id: nil}]}

      assert [%{kind: :plan}] = items([plan, %{repo_key: @repo_key}], snapshot)
    end
  end

  describe "Item.from_plan_brief/2" do
    setup do
      situation = situation()
      {:ok, plan: situation |> records() |> Enum.find(&(&1.issue_identifier == "SHOP-3"))}
    end

    test "is nil for a ticket outside Plan Review, without the plan label or without a captured brief", %{plan: plan} do
      assert Item.from_plan_brief(%{plan | phase: "In Progress"}, settings()) == nil
      assert Item.from_plan_brief(%{plan | labels: []}, settings()) == nil
      assert Item.from_plan_brief(%{plan | plan_brief: nil}, settings()) == nil
    end

    test "counts the answers given since the plan entered review, and keeps a captured choice the record holds no Question of", %{plan: plan} do
      [open] = plan.questions
      # Briefs captured before choices were Questions on the record still hold them.
      choice = %{question_id: open.id, comment_id: "c-plan", title: open.title}
      legacy = %{choice | question_id: nil, title: "A choice asked before questions"}
      answer = fn at -> %{text: "CSV", option: 1, by: %{kind: :person, name: "Director"}, at: at, scope: :ticket} end

      questions = [
        %{open | id: "q-before", state: :answered, answer: answer.(~U[2026-10-20 06:59:00Z])},
        %{open | id: "q-after", state: :answered, answer: answer.(~U[2026-10-20 08:00:00Z])},
        %{open | options: []}
      ]

      record = %{plan | questions: questions, plan_brief: %{plan.plan_brief | choices: [choice, legacy]}}
      assert %{review: %{unapplied_answers: 1, decisions: [%{title: "A choice asked before questions"}]}} = Item.from_plan_brief(record, settings())
    end

    test "lists the choices its latest run could not ask, without those asked since or refused to an earlier run", %{plan: plan} do
      [asked] = plan.questions
      not_asked = fn title -> {:ok, _event} = TicketEvents.record(@repo_key, plan.issue_id, "question.not_asked", %{title: title, question: "#{title}?", cap: 12}) end
      unasked = fn -> Item.from_plan_brief(plan, settings()).review.unasked_choices end

      assert unasked.() == []

      not_asked.("From the run before")
      assert unasked.() == ["From the run before"]

      {:ok, _event} = TicketEvents.record(@repo_key, plan.issue_id, "run.started", %{run_id: "run-2", run_kind: "breakdown"})
      assert unasked.() == []

      Enum.each(["Who may export", "Who may export", asked.title, "Which export format"], not_asked)
      assert unasked.() == ["Who may export", "Which export format"]
    end

    test "a withdrawn Question does not count as asked, unless its title was asked again", %{plan: plan} do
      [asked] = plan.questions
      withdrawn = %{asked | id: "withdrawn", state: :withdrawn, withdrawn: %{reason: "Restarted", at: asked.asked_at}}

      unasked = fn questions ->
        Item.from_plan_brief(%{plan | questions: questions}, settings()).review.unasked_choices
      end

      {:ok, _event} = TicketEvents.record(@repo_key, plan.issue_id, "question.not_asked", %{title: asked.title, question: asked.question, cap: 12})

      assert unasked.([withdrawn]) == [asked.title]
      assert unasked.([withdrawn, asked]) == []
    end

    test "asks from the brief's first review line, its raw markdown, or to approve the plan", %{plan: plan} do
      brief = plan.plan_brief.brief
      ask = fn brief -> Item.from_plan_brief(put_in(plan.plan_brief.brief, brief), settings()).ask end

      assert ask.(%{brief | headline: nil}) == "SHOP-31: the export model"
      assert ask.(%{brief | headline: nil, what_to_review: []}) == "Approve the plan"
      assert ask.(%{format: "raw", markdown: "## Review brief\n\n**What to review:** By hand."}) == "By hand."
      assert ask.(nil) == "Approve the plan"
    end
  end

  defp person_reason(text, set_at), do: %{kind: :person, waits_on: %{action: "unblock"}, text: text, set_by: @director, set_at: set_at, releasable: true}

  describe "Item.from_pause/2" do
    test "a row with no known wait sorts last; the default settings are the repo's" do
      paused = fn id, set_at ->
        reasons = [person_reason("Paused by you", set_at)]
        pause = %{subject: {:ticket, @repo_key, id}, reasons: reasons, set_by: @director, since: set_at}
        TicketState.normalize(%{repo_key: @repo_key, issue_id: id, issue_identifier: id, pause: pause})
      end

      records = [paused.("SHOP-8", nil), paused.("SHOP-7", ~U[2026-10-20 12:00:00Z])]

      assert ["SHOP-7", "SHOP-8"] = records |> items() |> Enum.map(& &1.identifier)
      assert FromRecord.items([], %{}) == []
    end

    test "is nil without a pause or without a reason the Director may release; Unblock clears the one it names" do
      record = TicketState.new(@repo_key, "id-SHOP-9", %{})
      question = %{person_reason("Waiting on your answer", nil) | kind: :question, waits_on: %{question_id: "q"}, releasable: false}

      assert Item.from_pause(record, nil) == nil
      assert Item.from_pause(record, %{reasons: [question]}) == nil

      assert %{kind: :blocked, ask: "Paused by you", review: %{reason: "Paused by you", clearing_condition: "when a person unblocks it"}} =
               Item.from_pause(record, %{reasons: [question, person_reason("Paused by you", nil)]})
    end
  end

  describe "a ticket Symphony can't tell what it waits on (TP-1518)" do
    defp unknown_record(overrides \\ %{}) do
      facts = struct(SymphonyElixir.PrDecision.Facts, phase: :qa, ci: :green, pr: :open)

      @repo_key
      |> TicketState.new("id-TP-8", Map.merge(%{issue_identifier: "TP-8", title: "A ticket", phase: "QA", phase_at: ~U[2026-11-16 19:11:00Z]}, overrides))
      |> TicketState.put_pr_watch(%{facts: facts, decision: %{rule: "R15a", kind: :to_rework, reason: "x"}})
    end

    test "lists as blocked with the ticket page's words, since its phase began" do
      assert [
               %{
                 identifier: "TP-8",
                 kind: :blocked,
                 state: "QA",
                 ask: "Symphony can't tell what it waits on",
                 waiting_since: ~U[2026-11-16 19:11:00Z],
                 review: %{reason: "Symphony can't tell what it waits on", clearing_condition: "when Symphony can tell what it waits on, or a person moves it"}
               }
             ] = items([unknown_record()])

      assert Item.on_director?(Item.from_not_known(unknown_record()))
    end

    test "lists nothing while a run works on it, or once its phase has a run" do
      assert items([unknown_record()], %{running: [%{issue_id: "id-TP-8", run_kind: "qa"}]}) == []
      assert items([TicketState.new(@repo_key, "id-TP-8", %{issue_identifier: "TP-8", phase: "Rework"})]) == []
    end
  end

  describe "a CI Fix ticket waiting on CI (TP-1175)" do
    @since ~U[2026-11-06 09:00:00Z]

    defp waiting_record(phase, decision) do
      facts = struct(SymphonyElixir.PrDecision.Facts, phase: phase)

      @repo_key
      |> TicketState.new("id-TP-7", %{issue_identifier: "TP-7", title: "A ticket", phase: "CI Fix", phase_at: ~U[2026-11-06 08:00:00Z]})
      |> TicketState.put_pr_watch(%{facts: facts, pr_url: "https://github.com/acme/app/pull/7", decision: decision})
    end

    test "lists as waiting on CI with what it waits on and what clears it, since the decision stands" do
      decision = %{rule: "R24", kind: :wait, owner: :ci, reason: "Checks are running on PR #7's head", since: @since}

      assert [
               %{
                 identifier: "TP-7",
                 kind: :waiting,
                 state: "CI Fix",
                 ask: "Checks are running on PR #7's head",
                 waiting_since: @since,
                 review: %{
                   reason: "Checks are running on PR #7's head",
                   clearing_condition: "when the checks report",
                   pull_request: %{url: "https://github.com/acme/app/pull/7"}
                 }
               }
             ] = items([waiting_record(:ci_fix, decision)])
    end

    test "a rerun of its check lists too, from the phase's time when the decision keeps none" do
      decision = %{rule: "U2", kind: :rerun_failed, reason: "A cancelled run was rerun"}

      assert [%{kind: :waiting, waiting_since: ~U[2026-11-06 08:00:00Z]}] = items([waiting_record(:ci_fix, decision)])
    end

    test "lists nothing in another phase, on another decision, or with no decision" do
      wait = %{rule: "R24", kind: :wait, owner: :ci, reason: "Checks are running"}

      assert items([waiting_record(:qa, wait)]) == []
      assert items([waiting_record(:ci_fix, %{rule: "R21", kind: :dispatch, reason: "Red"})]) == []
      assert items([waiting_record(:ci_fix, %{wait | owner: :github})]) == []
      assert items([waiting_record(:ci_fix, nil)]) == []
    end

    test "what asks the Director something comes first: an open Question takes the row" do
      record = waiting_record(:ci_fix, %{rule: "R24", kind: :wait, owner: :ci, reason: "Checks are running"})
      question = %{Enum.at(backfilled(), 0) | state: :open}

      assert [%{kind: :action}] = items([%{record | questions: [question]}])
    end
  end

  describe "a Question the backfill stored" do
    defp backfilled do
      {questions, _binding} = Code.eval_file(@backfilled)
      questions
    end

    defp backfilled_record(questions, repo_key \\ @repo_key, identifier \\ "TP-1074") do
      repo_key
      |> TicketState.new("id-" <> identifier, %{issue_identifier: identifier, title: "QA fixtures for the go-back screens", phase: "Todo", questions: questions})
      |> TicketState.normalize()
    end

    test "the TP-1074 Question from the v0.0.1.773 log renders its row, with nothing it unblocks" do
      [tp_1074 | _others] = backfilled()
      refute Map.has_key?(tp_1074, :unblocks)

      assert [%{kind: :action, identifier: "TP-1074", ask: "Make the move of TP-1074 to the Job Search Hub project", review: review}] =
               items([backfilled_record([tp_1074])])

      assert %{question_id: "backfill-e36e1800010dcd90", unblocks: nil, steps: [], confirm: nil} = review
      assert review.requested_at == ~U[2026-10-12 14:03:00.000000Z]
      assert [%{label: "Move it by hand", recommended: true, tradeoffs: [good]}, %{label: "Leave it", recommended: false}] = review.options
      assert good == %{kind: "good", text: "One move"}
    end

    test "every backfilled Question reads as rows, alone and together, through the Inbox" do
      questions = backfilled()

      for question <- questions do
        rows = items([backfilled_record([question])])
        assert length(rows) == if(question.state == :open, do: 1, else: 0)
      end

      record = backfilled_record(questions)
      assert [_tp_1074, _no_why, %{review: %{confirm: "Merging", options: merge_options}}] = items([record])
      assert [[], []] == Enum.map(merge_options, & &1.tradeoffs)
      assert length(served([record], %{})) == 3
    end

    test "a record whose rows raise is logged with its ticket and skipped; the other tickets still list" do
      settings_fun = fn
        @repo_key -> settings()
        "broken" -> raise "no settings"
      end

      records = [backfilled_record(backfilled(), "broken", "TP-9"), backfilled_record(Enum.take(backfilled(), 1))]

      log = capture_log(fn -> assert [%{identifier: "TP-1074"}] = FromRecord.items(records, %{}, settings_fun: settings_fun) end)

      assert log =~ "Inbox skipped a ticket whose record it could not read issue_id=id-TP-9 issue_identifier=TP-9"
      assert log =~ "no settings"
    end
  end
end
