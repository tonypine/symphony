defmodule SymphonyElixir.Conductor.AnswerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.Conductor.Answer

  @question %{
    "title" => "The login step failed three times",
    "question" => "Should Symphony try another approach or wait for you?",
    "why" => "QA failed the same step three times.",
    "if_unanswered" => "The ticket stays paused.",
    "recommendation_reason" => "A fourth try would repeat the third.",
    "options" => [
      %{"label" => "Try another approach", "effect" => "The next rework starts over.", "recommended" => true, "action" => "rework", "finding" => "  Start from the login form. "},
      %{"label" => "Wait for me", "effect" => "Nothing runs until you say.", "action" => "continue"}
    ]
  }

  defp json(map), do: Jason.encode!(map)

  test "reads the instructions, the update, its refs and the question" do
    text = json(%{"instructions" => "  Fix the login step first. ", "update" => "QA failed the login step.", "refs" => ["evt_1", "evt_1", "evt_2"], "ask_person" => @question})

    assert {:ok, answer} = Answer.parse(text)
    assert answer.instructions == "Fix the login step first."
    assert answer.update == "QA failed the login step."
    assert answer.refs == ["evt_1", "evt_2"]

    assert answer.ask_person == %{
             title: "The login step failed three times",
             question: "Should Symphony try another approach or wait for you?",
             why: "QA failed the same step three times.",
             if_unanswered: "The ticket stays paused.",
             recommendation_reason: "A fourth try would repeat the third.",
             options: [
               %{label: "Try another approach", effect: "The next rework starts over.", recommended: true, action: "rework", finding: "Start from the login form."},
               %{label: "Wait for me", effect: "Nothing runs until you say.", recommended: false, action: "continue"}
             ]
           }
  end

  test "every action of the closed list is read" do
    for action <- Answer.actions() -- ["rework"] do
      options = [%{"label" => "A", "effect" => "x", "action" => action}, %{"label" => "B", "effect" => "y", "action" => "continue"}]
      assert {:ok, %{ask_person: %{options: [%{action: ^action} | _rest]}}} = Answer.parse(json(%{"instructions" => "x", "ask_person" => Map.put(@question, "options", options)}))
    end

    assert Answer.actions() == ["continue", "rerun", "rework", "back_to_review", "accept_without_qa", "cancel"]
  end

  test "an option of the question may name the checks of the plan its pick waives" do
    [rework, wait] = @question["options"]
    options = [rework, Map.put(wait, "waives", ["c2", 7, "c3"])]
    assert {:ok, %{ask_person: %{options: [first, second]}}} = Answer.parse(json(%{"instructions" => "x", "ask_person" => Map.put(@question, "options", options)}))
    refute Map.has_key?(first, :waives)
    assert second.waives == ["c2", "c3"]
  end

  test "an option of the question may name the protected paths its pick unlocks, and one that is not protected refuses the answer" do
    [rework, wait] = @question["options"]
    parse = fn unlocks -> Answer.parse(json(%{"instructions" => "x", "ask_person" => Map.put(@question, "options", [Map.put(rework, "unlocks", unlocks), wait])})) end

    assert {:ok, %{ask_person: %{options: [first, second]}}} = parse.([".github/workflows/ci.yml", ".claude/skills"])
    assert first.unlocks == [".github/workflows/ci.yml", ".agents/skills"]
    refute Map.has_key?(second, :unlocks)

    assert {:error, why} = parse.(["WORKFLOW.md", "lib/app.ex", 7])
    assert why =~ ~s(names paths that are not protected: "lib/app.ex", 7. It may only name the protected paths: WORKFLOW.md, )
    assert why =~ "or one path inside .github"
  end

  test "a question with an option Symphony cannot act on is dropped, and the rest of the answer kept" do
    [rework, wait] = @question["options"]

    for {options, why} <- [
          {[rework, Map.delete(wait, "action")], ~s(option "Wait for me" names the action nil)},
          {[rework, Map.put(wait, "action", "merge")], ~s(option "Wait for me" names the action "merge", not one of)},
          {[Map.delete(rework, "finding"), wait], ~s(option "Try another approach" sends the ticket to Rework without a `finding`)},
          {[Map.put(rework, "finding", " "), wait], ~s(option "Try another approach" sends the ticket to Rework with a blank `finding`)}
        ] do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          text = json(%{"instructions" => "Go on.", "update" => "QA is stuck.", "ask_person" => Map.put(@question, "options", options)})
          assert {:ok, %{instructions: "Go on.", update: "QA is stuck.", ask_person: nil}} = Answer.parse(text)
        end)

      assert log =~ "question \"The login step failed three times\" was dropped"
      assert log =~ why
    end
  end

  test "a missing or blank update is none, and so is a missing question and refs" do
    assert {:ok, %{update: nil, refs: [], ask_person: nil}} = Answer.parse(json(%{"instructions" => "Go on."}))
    assert {:ok, %{update: nil}} = Answer.parse(json(%{"instructions" => "Go on.", "update" => "  ", "ask_person" => nil}))
  end

  test "refuses an answer outside the schema, saying why" do
    for {answer, why} <- [
          {"[1]", "the answer is not a JSON object"},
          {"{not json", "the answer is not valid JSON"},
          {json(%{"instructions" => 3}), "`instructions` must be a string or null"},
          {json(%{"instructions" => "x", "update" => 3}), "`update` must be a string or null"},
          {json(%{"instructions" => "x", "refs" => [1]}), "`refs` must list event ids"},
          {json(%{"instructions" => "x", "refs" => "evt_1"}), "`refs` must list event ids"},
          {json(%{"instructions" => "x", "ask_person" => "yes"}), "`ask_person` must be an object or null"},
          {json(%{"instructions" => "x", "ask_person" => Map.delete(@question, "why")}), "`ask_person.why` must be a non-blank string"},
          {json(%{"instructions" => "x", "ask_person" => Map.put(@question, "options", [hd(@question["options"])])}), "`ask_person.options` must list two to four options"},
          {json(%{"instructions" => "x", "ask_person" => Map.put(@question, "options", [%{"label" => "A"}, %{"label" => "B"}])}), "each of `ask_person.options` needs a `label` and an `effect`"}
        ] do
      assert Answer.parse(answer) == {:error, why}, answer
    end
  end

  test "a text over its limit is cut at a boundary and the answer accepted" do
    sentence = "This is one sentence of the advice. "
    instructions = String.duplicate(sentence, 100)
    steer = String.duplicate("word ", 400)
    title = String.duplicate("t", 130)
    question = Map.put(@question, "title", title)
    update = String.duplicate("u", Answer.update_max() + 5)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        text = json(%{"instructions" => instructions, "update" => update, "ask_person" => question, "steer" => %{"message" => steer, "when" => "now"}})
        assert {:ok, answer} = Answer.parse(text, watch: true)
        send(self(), {:answer, answer})
      end)

    assert_received {:answer, answer}
    assert String.length(answer.instructions) <= Answer.instructions_max()
    assert String.ends_with?(answer.instructions, "advice. [cut by Symphony]")
    assert String.length(answer.update) == Answer.update_max()
    assert String.length(answer.steer.message) <= 1_500
    assert String.ends_with?(answer.steer.message, "word [cut by Symphony]")
    assert String.length(answer.ask_person.title) == 120
    assert log =~ "`instructions` was"
    assert log =~ "`update` was"
    assert log =~ "`steer.message` was"
    assert log =~ "`ask_person.title` was"
  end

  test "blocks: well formed picks are kept, the first 3, and the rest are dropped one by one" do
    picks = [
      %{"type" => "steps"},
      %{"type" => "steps", "run_id" => "run-1"},
      %{"type" => "steps", "run_id" => 4},
      %{"type" => "steps", "extra" => 1},
      %{"type" => "budget"},
      %{"type" => "budget", "extra" => 1},
      %{"type" => "path"},
      %{"type" => "nonsense"},
      %{"type" => "question"},
      "steps",
      %{"type" => "findings"}
    ]

    assert {:ok, %{blocks: blocks}} = Answer.parse(json(%{"instructions" => "x", "blocks" => picks}))
    assert blocks == [%{type: "steps"}, %{type: "steps", run_id: "run-1"}, %{type: "budget"}]

    assert {:ok, %{blocks: [%{type: "epic"}, %{type: "findings"}, %{type: "path"}]}} =
             Answer.parse(json(%{"instructions" => "x", "blocks" => [%{"type" => "epic"}, %{"type" => "findings"}, %{"type" => "path"}, %{"type" => "budget"}]}))

    assert {:ok, %{blocks: []}} = Answer.parse(json(%{"instructions" => "x", "blocks" => "steps"}))
    assert {:ok, %{blocks: []}} = Answer.parse(json(%{"instructions" => "x"}))
  end

  test "blocks: evidence, attempts and compare picks are checked for their own fields" do
    picks = [
      %{"type" => "evidence", "refs" => ["e1", "e1", "e2"]},
      %{"type" => "evidence", "refs" => []},
      %{"type" => "evidence", "refs" => ["a", "b", "c", "d", "e"]},
      %{"type" => "evidence", "refs" => [1]},
      %{"type" => "evidence", "refs" => ["a"], "extra" => 1},
      %{"type" => "attempts", "step_id" => "build"},
      %{"type" => "attempts", "step_id" => "build", "run_id" => "run-1"},
      %{"type" => "attempts", "step_id" => "build", "run_id" => ""},
      %{"type" => "attempts", "step_id" => "build", "extra" => 1},
      %{"type" => "attempts"},
      %{"type" => "compare", "expected" => %{"text" => " A list "}, "actual" => %{"ref" => "e1"}},
      %{"type" => "compare", "expected" => %{"text" => String.duplicate("a", 81)}, "actual" => %{"ref" => "e1"}},
      %{"type" => "compare", "expected" => %{"text" => " "}, "actual" => %{"ref" => "e1"}},
      %{"type" => "compare", "expected" => %{"text" => "A", "label" => "x"}, "actual" => %{"ref" => "e1"}},
      %{"type" => "compare", "expected" => %{"ref" => ""}, "actual" => %{"ref" => "e1"}},
      %{"type" => "compare", "expected" => %{"text" => "A"}, "actual" => %{"ref" => "e1"}, "expected_label" => "x"}
    ]

    for {pick, expected} <- [
          {Enum.at(picks, 0), [%{type: "evidence", refs: ["e1", "e2"]}]},
          {Enum.at(picks, 5), [%{type: "attempts", step_id: "build"}]},
          {Enum.at(picks, 6), [%{type: "attempts", step_id: "build", run_id: "run-1"}]},
          {Enum.at(picks, 10), [%{type: "compare", expected: %{text: "A list"}, actual: %{ref: "e1"}}]}
        ] do
      assert {:ok, %{blocks: ^expected}} = Answer.parse(json(%{"instructions" => "x", "blocks" => [pick]}))
    end

    dropped = Enum.reject(picks, &(&1 in [Enum.at(picks, 0), Enum.at(picks, 5), Enum.at(picks, 6), Enum.at(picks, 10)]))
    assert {:ok, %{blocks: []}} = Answer.parse(json(%{"instructions" => "x", "blocks" => dropped}))
  end

  test "a watch turn may steer or stop the run and leave the instructions null" do
    assert {:ok, %{instructions: nil, steer: %{message: "Read the error first.", when: "now"}, stop: %{reason: "It loops."}}} =
             Answer.parse(json(%{"instructions" => nil, "steer" => %{"message" => " Read the error first. ", "when" => "now"}, "stop" => %{"reason" => "It loops."}}), watch: true)

    assert {:ok, %{steer: nil, stop: nil}} = Answer.parse(json(%{"instructions" => "Go on."}))
    # Any turn may: instructions are written only when the next run needs direction.
    assert {:ok, %{instructions: nil}} = Answer.parse(json(%{"instructions" => nil}))
    assert {:ok, %{instructions: nil}} = Answer.parse(json(%{"instructions" => " "}))
    assert {:ok, %{instructions: nil, update: nil, route: nil, move: nil}} = Answer.parse(json(%{}))
    assert {:ok, %{instructions: nil}} = Answer.read([json(%{"steer" => nil})], watch: true)

    steer = "`steer` must be null or hold a `message` and `when` (`next_turn` or `now`)"

    for {answer, why} <- [
          {%{"steer" => %{"message" => "x", "when" => "later"}}, steer},
          {%{"steer" => "x"}, steer},
          {%{"steer" => %{"message" => " ", "when" => "now"}}, "`steer.message` is blank"},
          {%{"stop" => %{"reason" => ""}}, "`stop` must be null or hold a `reason`"}
        ] do
      assert Answer.parse(json(answer), watch: true) == {:error, why}
    end
  end

  test "a route is read only where Symphony takes one, and a malformed one is refused there" do
    rework = %{"to" => "rework", "finding" => "  Add a flag QA can set to make the state request fail. "}

    assert {:ok, %{route: %{to: "rework", finding: "Add a flag QA can set to make the state request fail."}}} =
             Answer.parse(json(%{"instructions" => "Build the flag.", "route" => rework}), route: true)

    assert {:ok, %{route: %{to: "rerun"}}} = Answer.parse(json(%{"instructions" => "Use the stand-in.", "route" => %{"to" => "rerun"}}), route: true)
    assert {:ok, %{route: nil}} = Answer.parse(json(%{"instructions" => "Go on.", "route" => nil}), route: true)
    assert {:ok, %{route: nil}} = Answer.parse(json(%{"instructions" => "Go on."}), route: true)

    # At every other junction the field is ignored, whatever it holds.
    assert {:ok, %{route: nil}} = Answer.parse(json(%{"instructions" => "Go on.", "route" => rework}))
    assert {:ok, %{route: nil}} = Answer.parse(json(%{"instructions" => "Go on.", "route" => "merge"}))

    long = String.duplicate("Add a seam. ", 80)
    assert {:ok, %{route: %{finding: finding}}} = Answer.parse(json(%{"instructions" => "x", "route" => %{"to" => "rework", "finding" => long}}), route: true)
    assert String.length(finding) <= 600 and String.ends_with?(finding, " [cut by Symphony]")

    malformed = "`route` must be null, `{\"to\": \"rerun\"}`, `{\"to\": \"rework\", \"finding\": ...}` or `{\"to\": \"ticket\", ...}`"

    for {route, why} <- [
          {%{"to" => "merge"}, malformed},
          {%{"to" => "rework"}, malformed},
          {%{"to" => "rerun", "finding" => "x"}, malformed},
          {%{"to" => "rework", "finding" => 3}, malformed},
          {"rerun", malformed},
          {%{"to" => "rework", "finding" => " "}, "`route.finding` is blank"}
        ] do
      assert Answer.parse(json(%{"instructions" => "x", "route" => route}), route: true) == {:error, why}
    end
  end

  test "a ticket route is read as given where Symphony may file one, and only there" do
    route = %{
      "to" => "ticket",
      "relation" => "blocks",
      "repo" => " symphony ",
      "title" => String.duplicate("Long title ", 20),
      "problem" => "QA builds a Mac app Cycle lacks.",
      "wanted" => "  ",
      "acceptance" => ["A pass starts.", " ", 3, "A pass starts."],
      "walkthrough" => "not a list",
      "evidence" => ["evt_1"],
      "existing" => 12,
      "failing_tests" => ["a.test.ts > adds", 4]
    }

    assert {:ok, %{route: ticket}} = Answer.parse(json(%{"instructions" => "x", "route" => route}), route: :ticket)
    assert %{to: "ticket", relation: "blocks", repo: "symphony", problem: "QA builds a Mac app Cycle lacks.", wanted: nil, existing: nil} = ticket
    assert ticket.acceptance == ["A pass starts."]
    assert ticket.walkthrough == []
    assert ticket.evidence == ["evt_1"]
    assert ticket.failing_tests == ["a.test.ts > adds"]
    assert String.length(ticket.title) <= 120

    # At `after_qa_blocked` it is one route among the others.
    assert {:ok, %{route: %{to: "ticket"}}} = Answer.parse(json(%{"instructions" => "x", "route" => route}), route: true)

    # Where only a ticket route is read, any other is ignored; where none is, a ticket route is too.
    assert {:ok, %{route: nil}} = Answer.parse(json(%{"instructions" => "x", "route" => %{"to" => "rerun"}}), route: :ticket)
    assert {:ok, %{route: nil}} = Answer.parse(json(%{"instructions" => "x", "route" => "merge"}), route: :ticket)
    assert {:ok, %{route: nil}} = Answer.parse(json(%{"instructions" => "x", "route" => route}))
  end

  test "reads the first answer that meets the schema among the turn's texts, else the first refusal" do
    assert {:ok, %{instructions: "Second."}} =
             Answer.read(["Here it is: ```json\n{\"instructions\": 3}\n```", "{\"instructions\": \"Second.\"}"])

    assert Answer.read(["{\"instructions\": 3}", "{\"update\": 1}"]) == {:error, "`instructions` must be a string or null"}
    assert Answer.read(["no json here", ""]) == {:error, "the answer holds no JSON object"}
    assert Answer.read([]) == {:error, "the answer holds no JSON object"}
  end

  describe "the Grooming turn's plan" do
    @plan %{
      "shape" => "single",
      "layers" => ["screen", "api", "screen"],
      "summary" => " The ticket list keeps its filter. ",
      "text" => "Approach: store the filter in the view state.\n\nOut of scope: sorting.",
      "checks" => [
        %{"kind" => "outcome", "statement" => "The filter is kept after a reload.", "type" => "test"},
        %{
          "kind" => "evidence",
          "statement" => "The list shows the filtered tickets.",
          "type" => "qa_step",
          "needs" => "3 tickets, 1 Done",
          "action" => "Pick Done in the filter, then reload",
          "expect" => "1 ticket",
          "size" => "wide",
          "story" => "ticket-list/filtered",
          "setting" => %{"source" => "live", "page" => %{"view" => "tickets"}},
          "walked_on" => [%{"path" => "priv/qa_seed", "holds" => "present"}]
        },
        %{"id" => " proof ", "kind" => "evidence", "statement" => "The old list is gone.", "type" => "removed", "search" => " OldList ", "path" => "lib/list", "size" => "huge"}
      ],
      "size" => %{"tokens" => 2_000_000, "runs" => 2}
    }

    defp grooming(attrs), do: Answer.parse(json(attrs), plan: true)
    defp plan(attrs), do: grooming(%{"plan" => Map.merge(@plan, attrs)})

    test "a plan with more checks or sub-tickets than a person reads is refused, naming the limit" do
      check = %{"kind" => "outcome", "statement" => "It works.", "type" => "test"}
      sub = %{"title" => "A part", "ask" => "Build it."}
      assert {:ok, %{plan: %{checks: checks}}} = plan(%{"checks" => List.duplicate(check, 30)})
      assert length(checks) == 30
      assert plan(%{"checks" => List.duplicate(check, 31)}) == {:error, "`plan.checks` lists 31 entries, and a plan holds at most 30"}

      assert {:ok, %{plan: %{sub_tickets: subs}}} = plan(%{"shape" => "split", "sub_tickets" => List.duplicate(sub, 12)})
      assert length(subs) == 12

      assert plan(%{"shape" => "split", "sub_tickets" => List.duplicate(sub, 13)}) ==
               {:error, "`plan.sub_tickets` lists 13 entries, and a plan holds at most 12"}
    end

    test "is read as plan.written holds it, each check with the id it gave or none, and the instructions may be null" do
      assert {:ok, %{instructions: nil, plan: plan}} = grooming(%{"plan" => @plan, "update" => "I wrote the plan."})
      assert %{shape: "single", layers: ["screen", "api"], summary: "The ticket list keeps its filter.", size: %{tokens: 2_000_000, runs: 2}} = plan
      assert plan.text =~ "Out of scope: sorting."
      refute Map.has_key?(plan, :sub_tickets)

      # A check that names no id has none here: `TicketPlan.write/4` names it.
      assert plan.checks == [
               %{kind: "outcome", statement: "The filter is kept after a reload.", type: "test", proof: "test"},
               %{
                 kind: "evidence",
                 statement: "The list shows the filtered tickets.",
                 type: "qa_step",
                 proof: "qa",
                 state: "3 tickets, 1 Done",
                 action: "Pick Done in the filter, then reload",
                 expect: "1 ticket",
                 size: "wide",
                 story: "ticket-list/filtered",
                 setting: %{source: "live", page: %{view: "tickets"}},
                 walked_on: [%{path: "priv/qa_seed", holds: "present"}]
               },
               %{id: "proof", kind: "evidence", statement: "The old list is gone.", type: "removed", proof: "search", search: "OldList", path: "lib/list"}
             ]
    end

    test "a check that carries after_merge is read as a plain check, without the key" do
      marked = %{"kind" => "outcome", "statement" => "The page loads.", "type" => "test", "after_merge" => true}

      assert {:ok, %{plan: %{checks: [read | _rest]}}} = plan(%{"checks" => [marked | @plan["checks"]]})
      assert read == %{kind: "outcome", statement: "The page loads.", type: "test", proof: "test"}
    end

    test "is not read at another turn, which answers as before" do
      assert {:ok, %{plan: nil}} = Answer.parse(json(%{"instructions" => "x", "plan" => @plan}))
      assert {:ok, %{plan: nil, instructions: nil}} = Answer.parse(json(%{"plan" => @plan}))
    end

    test "a split names its sub-tickets, each with a key; a single plan keeps none" do
      subs = [
        %{"title" => "The API returns the filter", "ask" => "Add the filter to the list endpoint.", "repo" => "web"},
        %{"key" => "screen", "title" => "The list keeps it", "ask" => "Read the filter.", "after" => ["s1", " ", 3, "s1"]},
        %{"title" => "The docs", "ask" => "Describe it.", "identifier" => " TP-12 "}
      ]

      assert {:ok, %{plan: %{shape: "split", sub_tickets: sub_tickets}}} = plan(%{"shape" => "split", "sub_tickets" => subs})

      assert sub_tickets == [
               %{key: "s1", title: "The API returns the filter", ask: "Add the filter to the list endpoint.", after: [], repo: "web"},
               %{key: "screen", title: "The list keeps it", ask: "Read the filter.", after: ["s1"]},
               %{key: "s3", title: "The docs", ask: "Describe it.", after: [], identifier: "TP-12"}
             ]

      assert {:ok, %{plan: plan}} = plan(%{"sub_tickets" => subs})
      refute Map.has_key?(plan, :sub_tickets)
    end

    test "a split may hold each new sub-ticket's plan, read as the ticket's own is" do
      sub = %{"title" => "The API", "ask" => "Add the filter."}
      own = Map.merge(@plan, %{"shape" => nil, "services" => ["redis", 3]})
      split = fn entry -> plan(%{"shape" => "split", "sub_tickets" => [Map.merge(sub, entry)]}) end

      {:ok, %{plan: single}} = plan(%{})
      assert {:ok, %{plan: %{sub_tickets: [%{key: "s1", plan: read}]}}} = split.(%{"plan" => own})
      assert Map.delete(read, :services) == Map.delete(single, :reason)
      assert read.services == ["redis"]

      # One it already has keeps the plan it has.
      assert {:ok, %{plan: %{sub_tickets: [adopted]}}} = split.(%{"plan" => own, "identifier" => "TP-12"})
      refute Map.has_key?(adopted, :plan)

      assert {:error, why} = split.(%{"plan" => %{own | "shape" => "split"}})
      assert why =~ "`plan.sub_tickets[1].plan` is a split: leave the `plan`"
      assert {:error, "`plan.sub_tickets[1].plan` must be an object"} = split.(%{"plan" => "the same"})
      assert {:error, why} = split.(%{"plan" => %{own | "text" => " "}})
      assert why =~ "in `plan.sub_tickets[1].plan`: `plan.text`"
    end

    test "an over-long text for the person is cut; one an agent builds from refuses the plan" do
      long = String.duplicate("word ", 5_000)

      log =
        capture_log(fn ->
          assert {:ok, %{plan: %{summary: summary}}} = plan(%{"summary" => long})
          assert String.length(summary) <= 600
        end)

      assert log =~ "`plan.summary` was 24999 characters; cut to 600"

      check = %{"kind" => "outcome", "statement" => "It works.", "type" => "test"}
      sub = %{"title" => "One", "ask" => "Build it."}
      over = fn max -> String.duplicate("a", max + 1) end

      for {attrs, field, max} <- [
            {%{"text" => long}, "plan.text", 20_000},
            {%{"checks" => [%{check | "statement" => over.(600)}]}, "plan.checks[1].statement", 600},
            {%{"checks" => [Map.put(check, "needs", over.(400))]}, "plan.checks[1].needs", 400},
            {%{"checks" => [%{check | "type" => "removed"} |> Map.put("search", over.(200))]}, "plan.checks[1].search", 200},
            {%{"shape" => "split", "sub_tickets" => [%{sub | "ask" => over.(20_000)}]}, "plan.sub_tickets[1].ask", 20_000},
            {%{"shape" => "split", "sub_tickets" => [Map.put(sub, "key", over.(20))]}, "plan.sub_tickets[1].key", 20}
          ] do
        assert {:error, why} = plan(attrs)
        assert why =~ ~r/^`#{Regex.escape(field)}` holds \d+ characters, and it may hold at most #{max} \(\d+ too many\)/
      end
    end

    test "the answers to a trace's gaps are read whole or refused" do
      reply = fn answers -> Answer.parse(json(%{"plan" => @plan, "answers" => answers}), plan: true, gap_answers: true) end
      long = String.duplicate("a", 3_000)
      assert {:ok, %{answers: [%{gap: "g1", answer: ^long}]}} = reply.([%{"gap" => "g1", "answer" => long}])
      assert {:ok, %{answers: []}} = reply.("none")
      assert {:error, "`answers.answer` holds 3001 characters" <> _} = reply.([%{"gap" => "g1", "answer" => long <> "a"}])
      assert {:error, "`answers` lists 101 entries" <> _} = reply.(List.duplicate(%{"gap" => "g1", "answer" => "a"}, 101))
    end

    test "an ask over its limit refuses an operation, a new ticket and a kept sub-ticket" do
      long = String.duplicate("a", 20_001)
      ops = [%{"op" => "rewrite", "ticket" => "TP-1", "ask" => long, "reason" => "x"}]
      assert {:error, "`tree[1]`: `tree[1].ask` holds 20001 characters" <> _} = Answer.parse(json(%{"tree" => ops}), tree: true)

      new = %{"title" => "One", "ask" => long}
      assert {:error, "`new_ticket.ask` holds 20001 characters" <> _} = Answer.parse(json(%{"new_ticket" => new}), new_ticket: true)

      kept = json(%{"plan" => Map.put(@plan, "sub_tickets", [%{"identifier" => "TP-1", "ask" => long}])})
      assert {:error, "`plan.sub_tickets[1].ask` holds 20001 characters" <> _} = Answer.parse(kept, plan: true, sub_tickets: :kept)
    end

    test "a question leaves the plan unread, and an answer with neither is refused" do
      assert {:ok, %{plan: nil, ask_person: %{title: _title}}} = grooming(%{"plan" => %{"shape" => "nonsense"}, "ask_person" => @question})
      assert grooming(%{"update" => "Nothing to plan."}) == {:error, "the answer holds neither a `plan` nor a question (`ask_person`)"}
    end

    test "a plan that misses its shape is refused, with what is wrong" do
      check = %{"kind" => "outcome", "statement" => "It works.", "type" => "test"}

      for {attrs, why} <- [
            {%{"shape" => "epic"}, "`plan.shape` must be one of single, split"},
            {%{"summary" => " "}, "`plan.summary` must be a non-blank string"},
            {%{"text" => 3}, "`plan.text` must be a non-blank string"},
            {%{"checks" => []}, "`plan.checks` must list at least one entry"},
            {%{"checks" => ["it works"]}, "`plan.checks[1]` must be an object"},
            {%{"checks" => [check, %{check | "kind" => "wish"}]}, "`plan.checks[2].kind` must be one of outcome, evidence"},
            {%{"checks" => [%{check | "type" => "trust"}]}, "`plan.checks[1].type` must be one of design_match, qa_step, removed, test"},
            {%{"checks" => [%{check | "statement" => ""}]}, "`plan.checks[1].statement` must be a non-blank string"},
            {%{"checks" => [%{check | "kind" => "evidence"}]}, "`plan.checks` holds no check of kind `outcome`"},
            {%{"checks" => [check, Map.delete(Enum.at(@plan["checks"], 1), "expect")]}, "`plan.checks[2].expect` must be a non-blank string: a `qa_step` check says what to do and what to expect"},
            {%{"checks" => [check, %{"kind" => "evidence", "statement" => "Gone.", "type" => "removed"}]},
             "`plan.checks[2].search` must be one line of text: a `removed` check names what Symphony searches the repository for"},
            {%{"checks" => [check, %{"kind" => "evidence", "statement" => "Gone.", "type" => "removed", "search" => "one\ntwo"}]},
             "`plan.checks[2].search` must be one line of text: a `removed` check names what Symphony searches the repository for"},
            {%{"checks" => [check, %{"kind" => "evidence", "statement" => "Gone.", "type" => "removed", "search" => "old", "path" => "../lib"}]},
             ~s|`plan.checks[2].path` must be the repo-relative path Symphony searches under (not absolute, and no "~", "./" or ".." in it)|},
            {%{"checks" => [%{"kind" => "outcome", "statement" => "It works.", "proof" => "attached"}]}, "`plan.checks[1].type` must be one of design_match, qa_step, removed, test"},
            {%{"size" => %{"tokens" => "many", "runs" => 1}}, "`plan.size` must hold `tokens` and `runs`, both whole numbers"},
            {%{"shape" => "split"}, "`plan.sub_tickets` must list at least one entry"},
            {%{"shape" => "split", "sub_tickets" => ["one"]}, "`plan.sub_tickets[1]` must be an object"},
            {%{"shape" => "split", "sub_tickets" => [%{"title" => "One"}]}, "`plan.sub_tickets[1].ask` must be a non-blank string"},
            {%{"shape" => "split", "sub_tickets" => [%{"ask" => "One"}]}, "`plan.sub_tickets[1].title` must be a non-blank string"}
          ] do
        assert plan(attrs) == {:error, why}
      end

      # Everything wrong is said at once: the answer is given back only once.
      new = %{"type" => "qa_step", "statement" => "The bar lines up.", "setting" => %{"source" => "staging", "page" => "Home"}}
      assert {:error, all} = plan(%{"shape" => "epic", "checks" => [%{check | "kind" => "wish"}, new]})

      for field <- ~w(shape checks[1].kind checks[2].kind checks[2].action checks[2].expect checks[2].setting.source checks[2].setting.page checks[2].walked_on) do
        assert all =~ "`plan.#{field}` ", "#{field} is not named in: #{all}"
      end

      # So is what is wrong outside the plan, and the sub-tickets of a plan with no shape.
      epic = Map.merge(@plan, %{"shape" => "epic", "sub_tickets" => ["one"]})
      assert {:error, all} = grooming(%{"plan" => epic, "move" => %{"stage" => "QA"}})
      for field <- ~w(move plan.shape plan.sub_tickets[1]), do: assert(all =~ "`#{field}", "#{field} is not named in: #{all}")

      long = String.duplicate("a", 401)
      walked = Map.merge(Enum.at(@plan["checks"], 1), %{"action" => long, "expect" => long, "part" => String.duplicate("p", 200), "platform" => "tv"})
      assert {:error, all} = plan(%{"checks" => [%{check | "kind" => "evidence"}, walked], "shape" => "split"})
      for field <- ~w(checks[2].action checks[2].expect checks[2].part checks[2].platform checks sub_tickets), do: assert(all =~ "`plan.#{field}` ", "#{field} is not named in: #{all}")

      assert grooming(%{"plan" => "single"}) == {:error, "`plan` must be an object"}
      assert Answer.layers() == ~w(screen gallery api logic config tests tooling docs)
    end

    test "layers never refuse a plan: unknown names are dropped, an empty or missing list reads as none" do
      assert {:ok, %{plan: %{layers: ["screen", "tests"], checks: [_ | _]}}} = plan(%{"layers" => ["backend", "screen", "tests", 3, "android", "tests"]})
      assert {:ok, %{plan: %{layers: [], checks: [_ | _]}}} = plan(%{"layers" => []})
      assert {:ok, %{plan: %{layers: [], checks: [_ | _]}}} = plan(%{"layers" => "screen"})
      assert {:ok, %{plan: %{layers: []}}} = grooming(%{"plan" => Map.delete(@plan, "layers")})
      # `engine` is `logic`'s older name, and plans already recorded hold it.
      assert {:ok, %{plan: %{layers: ["logic", "docs"]}}} = plan(%{"layers" => ["engine", "docs", "logic"]})
    end
  end

  describe "a turn's answer on a ticket with sub-tickets" do
    defp tree(attrs), do: Answer.parse(Jason.encode!(attrs), tree: true)

    test "holds done and the operations, each with its reason; the instructions may be null" do
      operations = [
        %{"op" => "add", "title" => "The docs", "ask" => "Write them.", "after" => ["TP-2", " ", 3, "TP-2"], "repo" => "web", "reason" => "Nobody holds them."},
        %{"op" => "cancel", "ticket" => " TP-3 ", "reason" => "The API covers it."},
        %{"op" => "rewrite", "ticket" => "TP-4", "ask" => "Read the new field.", "stop" => true, "reason" => "The field was renamed."},
        %{"op" => "rewrite", "ticket" => "TP-5", "ask" => "Read it.", "reason" => "Same."},
        %{"op" => "stop", "ticket" => "TP-6", "reason" => "It builds on TP-3."}
      ]

      assert {:ok, %{instructions: nil, done: true, tree: tree}} = tree(%{"done" => true, "tree" => operations})

      assert tree == [
               %{op: "add", title: "The docs", ask: "Write them.", after: ["TP-2"], repo: "web", reason: "Nobody holds them."},
               %{op: "cancel", ticket: "TP-3", reason: "The API covers it."},
               %{op: "rewrite", ticket: "TP-4", ask: "Read the new field.", stop: true, reason: "The field was renamed."},
               %{op: "rewrite", ticket: "TP-5", ask: "Read it.", stop: false, reason: "Same."},
               %{op: "stop", ticket: "TP-6", reason: "It builds on TP-3."}
             ]

      assert {:ok, %{done: false, tree: []}} = tree(%{"done" => "yes", "tree" => []})
      assert {:ok, %{done: false, tree: []}} = tree(%{})
    end

    test "an operation that misses its shape or its reason refuses the answer, naming each one, and so do more than ten" do
      malformed = [
        "cancel TP-3",
        %{"op" => "merge", "ticket" => "TP-3", "reason" => "Why not."},
        %{"op" => "cancel", "ticket" => "TP-3"},
        %{"op" => "cancel", "reason" => "No ticket."},
        %{"op" => "add", "title" => "The docs", "reason" => "No ask."},
        %{"op" => "add", "ask" => "Write them.", "reason" => "No title."},
        %{"op" => "rewrite", "ticket" => "TP-4", "reason" => "No ask."},
        %{"op" => "rewrite", "ask" => "Read it.", "reason" => "No ticket."},
        %{"op" => "stop", "ticket" => "TP-6", "reason" => "It is kept."}
      ]

      # Every one is named, in words the Conductor can act on, and the good one is not carried out alone.
      assert {:error, why} = tree(%{"tree" => malformed})

      assert String.split(why, "; ") == [
               "`tree[1]`: an operation must be an object",
               ~s(`tree[2]`: `op` must be one of add, cancel, rewrite, stop, reorder, depend, not "merge"),
               "`tree[3]`: it needs a `reason`, a non-blank string",
               "`tree[4]`: it needs the `ticket` it is about",
               "`tree[5]`: an `add` needs a `title` and an `ask`",
               "`tree[6]`: an `add` needs a `title` and an `ask`",
               "`tree[7]`: a `rewrite` needs the `ticket` and its new `ask`",
               "`tree[8]`: a `rewrite` needs the `ticket` and its new `ask`"
             ]

      many = for n <- 1..12, do: %{"op" => "stop", "ticket" => "TP-#{n}", "reason" => "Stop."}
      assert tree(%{"tree" => many}) == {:error, "`tree` lists 12 operations, and an answer holds at most 10"}
      assert tree(%{"tree" => "none"}) == {:error, "`tree` must be a list of operations"}
    end

    test "reorder, depend and an add's place and key are read, each with what it takes (TP-1621)" do
      operations = [
        %{"op" => "add", "title" => "The base", "ask" => "Build the base.", "before" => "TP-2", "key" => "base", "reason" => "It goes first."},
        %{"op" => "reorder", "ticket" => "TP-3", "before" => "TP-2", "reason" => "It is needed sooner."},
        %{"op" => "reorder", "ticket" => "TP-4", "to" => "last", "reason" => "It can wait."},
        %{"op" => "depend", "ticket" => "TP-2", "after" => ["base", " TP-3 ", ""], "reason" => "It builds on both."},
        %{"op" => "depend", "ticket" => "TP-5", "after" => [], "reason" => "It waits on nothing now."}
      ]

      assert {:ok, %{tree: tree}} = tree(%{"tree" => operations})

      assert tree == [
               %{op: "add", title: "The base", ask: "Build the base.", after: [], before: "TP-2", key: "base", reason: "It goes first."},
               %{op: "reorder", ticket: "TP-3", before: "TP-2", reason: "It is needed sooner."},
               %{op: "reorder", ticket: "TP-4", to: "last", reason: "It can wait."},
               %{op: "depend", ticket: "TP-2", after: ["base", "TP-3"], reason: "It builds on both."},
               %{op: "depend", ticket: "TP-5", after: [], reason: "It waits on nothing now."}
             ]

      malformed = [
        %{"op" => "reorder", "ticket" => "TP-3", "reason" => "Nowhere."},
        %{"op" => "reorder", "ticket" => "TP-3", "before" => "TP-2", "to" => "first", "reason" => "Both."},
        %{"op" => "reorder", "ticket" => "TP-3", "to" => "middle", "reason" => "No such place."},
        %{"op" => "reorder", "before" => "TP-2", "reason" => "No ticket."},
        %{"op" => "depend", "ticket" => "TP-2", "reason" => "No list."},
        %{"op" => "depend", "after" => ["TP-3"], "reason" => "No ticket."}
      ]

      {:error, why} = tree(%{"tree" => malformed})
      reorder = ~s[a `reorder` needs either `before`, the sub-ticket it goes in front of, or `to`, "first" or "last", not both]

      assert String.split(why, "; ") == [
               "`tree[1]`: " <> reorder,
               "`tree[2]`: " <> reorder,
               "`tree[3]`: " <> reorder,
               "`tree[4]`: a `reorder` needs the `ticket` it moves",
               "`tree[5]`: a `depend` needs `after`: the complete list of sub-tickets it waits on, `[]` for none",
               "`tree[6]`: a `depend` needs the `ticket` and the list it waits `after`"
             ]
    end

    test "a plan outside Grooming needs no sub-tickets, and the ones it lists are read as the same intent (TP-1621)" do
      plan = %{
        "reason" => "The design changed.",
        "shape" => "split",
        "summary" => "A real queue.",
        "text" => "Approach: the engine first.",
        "checks" => [%{"kind" => "outcome", "statement" => "A slot belongs to one ticket.", "type" => "test"}],
        "size" => %{"tokens" => 1, "runs" => 4}
      }

      kept = fn attrs -> Answer.parse(Jason.encode!(%{"update" => "Done.", "plan" => Map.merge(plan, attrs)}), plan: :optional, tree: true, sub_tickets: :kept) end

      # A split plan with no sub-tickets, or an empty list, is the next version; the list stays Symphony's.
      assert {:ok, %{plan: %{shape: "split", reason: "The design changed."} = read}} = kept.(%{})
      refute Map.has_key?(read, :sub_tickets)
      assert {:ok, %{plan: read}} = kept.(%{"sub_tickets" => []})
      refute Map.has_key?(read, :sub_tickets)

      # One named by its identifier with no ask keeps that sub-ticket; one with an ask rewrites it; a new one adds.
      entries = [
        %{"key" => "front", "title" => "The engine", "ask" => "Build the engine."},
        %{"identifier" => "TP-1607", "title" => "Engine and API"},
        %{"identifier" => "TP-1609", "ask" => "Home reads the queue.", "after" => ["front", " "]}
      ]

      assert {:ok, %{plan: %{sub_tickets: listed}}} = kept.(%{"sub_tickets" => entries})

      assert listed == [
               %{key: "front", title: "The engine", ask: "Build the engine."},
               %{identifier: "TP-1607", title: "Engine and API"},
               %{identifier: "TP-1609", ask: "Home reads the queue.", after: ["front"]}
             ]

      # A new one without a title or an ask is refused, with what to write instead.
      assert {:error, why} = kept.(%{"sub_tickets" => [%{"identifier" => "TP-1607"}, %{"title" => "The engine"}]})
      assert why =~ "`plan.sub_tickets[2]` names no `identifier`, so it would be a new sub-ticket, and a new one needs a `title` and an `ask`."
      assert why =~ "leave `plan.sub_tickets` out and change the sub-tickets with `tree` operations"
      assert {:error, "`plan.sub_tickets[1]` must be an object"} = kept.(%{"sub_tickets" => ["TP-1607"]})

      # Grooming's split still lists its sub-tickets, each complete.
      assert {:error, "`plan.sub_tickets` must list at least one entry"} = Answer.parse(Jason.encode!(%{"plan" => plan}), plan: true)
    end

    test "any other turn's answer holds neither" do
      assert {:ok, %{done: false, tree: []}} = Answer.parse(Jason.encode!(%{"instructions" => "Go on.", "done" => true, "tree" => [%{"op" => "stop"}]}))
    end
  end

  describe "a turn that answers a message" do
    @plan %{
      "shape" => "single",
      "layers" => ["engine"],
      "summary" => "It keeps the filter.",
      "text" => "Approach: store it.",
      "checks" => [%{"kind" => "outcome", "statement" => "The filter survives.", "type" => "test"}],
      "size" => %{"tokens" => 1, "runs" => 1}
    }

    defp said(attrs, opts \\ [message: true]), do: Answer.parse(Jason.encode!(attrs), opts)

    test "the services the ticket's runs start with are the names of a list; anything else changes nothing" do
      assert {:ok, %{services: nil}} = said(%{"update" => "Done."})
      assert {:ok, %{services: nil}} = said(%{"update" => "Done.", "services" => "redis"})
      assert {:ok, %{services: []}} = said(%{"update" => "Done.", "services" => []})
      assert {:ok, %{services: ["redis", "postgres"]}} = said(%{"update" => "Done.", "services" => [" redis ", "postgres", "redis", "", 7]})
      assert {:ok, %{services: eight}} = said(%{"update" => "Done.", "services" => Enum.map(1..12, &"svc#{&1}")})
      assert length(eight) == 8
    end

    test "the reply must be there, and nothing else has to be" do
      assert {:ok, read} = said(%{"update" => "Done."})
      assert %{update: "Done.", instructions: nil, ask: false, plan: nil, new_ticket: nil, waive: []} = read
      assert said(%{"update" => " "}) == {:error, "`update` must hold the reply to the person's message"}
      assert said(%{}) == {:error, "`update` must hold the reply to the person's message"}
      assert said(%{"update" => 7}) == {:error, "`update` must be a string or null"}
    end

    test "a changed ask must bring its plan, with the reason it changed for" do
      assert {:ok, %{ask: true, plan: %{reason: "More was asked.", checks: [%{kind: "outcome"}]}}} =
               said(%{"update" => "Ok.", "ask" => true, "plan" => Map.put(@plan, "reason", "More was asked.")})

      assert said(%{"update" => "Ok.", "ask" => true}) == {:error, "`ask` is true, so the answer must hold the new `plan`"}
      assert said(%{"update" => "Ok.", "ask" => true, "plan" => "later"}) == {:error, "`ask` is true, so the answer must hold the new `plan`"}
      assert {:error, "`plan.shape` must be one of single, split; " <> _the_rest} = said(%{"update" => "Ok.", "ask" => true, "plan" => %{}})
      # No changed ask, or a finished ticket's answer: the plan is left unread.
      assert {:ok, %{ask: false, plan: nil}} = said(%{"update" => "Ok.", "plan" => @plan})
      assert {:ok, %{ask: false, plan: nil}} = said(%{"update" => "Ok.", "ask" => true, "plan" => @plan}, message: :reply)
      assert said(%{"ask" => true}, message: :reply) == {:error, "`update` must hold the reply to the person's message"}
    end

    test "a question leaves the changed ask and its plan unread" do
      question = %{
        "title" => "Which list?",
        "question" => "Which list is meant?",
        "why" => "There are two.",
        "if_unanswered" => "It waits.",
        "recommendation_reason" => "The first is the usual one.",
        "options" => [%{"label" => "The first", "effect" => "It goes on.", "recommended" => true, "action" => "continue"}, %{"label" => "Cancel", "effect" => "It ends.", "action" => "cancel"}]
      }

      assert {:ok, %{ask: false, plan: nil, ask_person: %{title: "Which list?"}}} = said(%{"update" => "I need to know.", "ask" => true, "ask_person" => question})
    end

    test "`resume` runs the ticket again only from a message turn, and never beside a question (TP-1657)" do
      question = %{
        "title" => "Which stage?",
        "question" => "Which stage is meant?",
        "why" => "There are two.",
        "if_unanswered" => "It waits.",
        "recommendation_reason" => "QA is the usual one.",
        "options" => [%{"label" => "QA", "effect" => "It goes to QA.", "recommended" => true, "action" => "continue"}, %{"label" => "Cancel", "effect" => "It ends.", "action" => "cancel"}]
      }

      assert {:ok, %{resume: true}} = said(%{"update" => "I run it again.", "resume" => true})
      assert {:ok, %{resume: false}} = said(%{"update" => "Ok."})
      assert {:ok, %{resume: false}} = said(%{"update" => "Ok.", "resume" => "yes"})
      assert {:ok, %{resume: false}} = said(%{"update" => "I need to know.", "resume" => true, "ask_person" => question})
      assert {:ok, %{resume: false}} = said(%{"instructions" => "Go on.", "resume" => true}, [])
    end

    test "an optional plan is read when the answer holds one" do
      assert {:ok, %{plan: nil, update: nil}} = said(%{"tree" => []}, plan: :optional, tree: true)
      assert {:ok, %{plan: %{summary: "It keeps the filter."}}} = said(%{"plan" => @plan}, plan: :optional)
      assert {:error, "`plan.shape` must be one of single, split; " <> _the_rest} = said(%{"plan" => %{}}, plan: :optional)
      assert {:ok, %{plan: nil}} = said(%{"plan" => "later"}, plan: :optional)
    end

    test "a new ticket is read only where one may be created, and one that misses its shape is dropped" do
      new = %{"title" => "Keep the search text", "ask" => "Also keep the search text.", "repo" => "default"}

      assert {:ok, %{new_ticket: %{title: "Keep the search text", ask: "Also keep the search text.", repo: "default"}}} =
               said(%{"update" => "Ok.", "new_ticket" => new}, message: :reply, new_ticket: true)

      assert {:ok, %{new_ticket: nil}} = said(%{"update" => "Ok.", "new_ticket" => new})
      assert {:ok, %{new_ticket: nil}} = said(%{"update" => "Ok."}, message: :reply, new_ticket: true)

      log =
        capture_log(fn ->
          assert {:ok, %{new_ticket: nil}} = said(%{"update" => "Ok.", "new_ticket" => %{"title" => "No ask"}}, message: :reply, new_ticket: true)
          assert {:ok, %{new_ticket: nil}} = said(%{"update" => "Ok.", "new_ticket" => "one"}, message: :reply, new_ticket: true)
        end)

      assert log =~ "`new_ticket` was dropped"
    end
  end

  describe "the merge hold (TP-1589)" do
    defp holding(hold, opts \\ [hold: true]), do: Answer.parse(Jason.encode!(%{"instructions" => "Go on.", "hold" => hold}), opts)

    test "is read where a turn may hold the merge, with its reason, and a malformed one is dropped" do
      assert {:ok, %{hold: %{reason: "It merges the marker the person asked to remove."}}} = holding(%{"reason" => " It merges the marker the person asked to remove. "})
      assert {:ok, %{hold: nil}} = holding(%{"reason" => "It merges the marker."}, [])
      assert {:ok, %{hold: nil}} = holding(nil)

      long = String.duplicate("It merges the old work. ", 60)
      capture_log(fn -> send(self(), holding(%{"reason" => long})) end)
      assert_received {:ok, %{hold: %{reason: reason}}}
      assert String.length(reason) <= 1_000

      log =
        capture_log(fn ->
          assert {:ok, %{hold: nil}} = holding(%{"reason" => " "})
          assert {:ok, %{hold: nil}} = holding("hold it")
        end)

      assert log =~ "`hold` was dropped: it needs a `reason`"
    end
  end

  describe "the wait for other tickets" do
    defp waiting(wait, opts \\ []), do: Answer.parse(Jason.encode!(%{"instructions" => "Go on.", "update" => "It waits.", "wait_for" => wait}), opts)

    test "is read at every junction, each identifier once, and beside it Grooming needs no plan" do
      wait = %{"tickets" => [" MA-16 ", "MA-17", "MA-16"], "reason" => " It needs the articles table. "}
      wanted = %{tickets: ["MA-16", "MA-17"], reason: "It needs the articles table."}

      for opts <- [[], [plan: true], [watch: true], [message: true, tree: true], [tree: true]] do
        assert {:ok, %{wait_for: ^wanted, plan: nil}} = waiting(wait, opts), inspect(opts)
      end

      assert {:ok, %{wait_for: nil}} = waiting(nil)
      assert {:error, "the answer holds neither a `plan`" <> _rest} = waiting(nil, plan: true)
    end

    test "refuses the answer when it misses its shape" do
      assert {:error, "`wait_for.tickets` names no ticket"} = waiting(%{"tickets" => [" "], "reason" => "It needs them."})
      assert {:error, "`wait_for.reason` is blank"} = waiting(%{"tickets" => ["MA-16"], "reason" => " "})
      assert {:error, "`wait_for` must be null or" <> _shape} = waiting("MA-16")
    end
  end

  describe "the move (TP-1656)" do
    defp moving(move, opts), do: Answer.parse(Jason.encode!(%{"instructions" => "Go on.", "update" => "I moved it.", "move" => move}), opts)

    # What each junction's answer is read for (`Conductor`'s read opts): the move is read at every one.
    @every_junction [
      [plan: true],
      [message: true, tree: true, waive: true, hold: true],
      [message: :reply, new_ticket: true, tree: true],
      [plan: :optional, tree: true],
      [waive: true],
      [route: :ticket],
      [route: true],
      [hold: true, waive: true],
      [watch: true, route: :ticket, hold: true, waive: true],
      [tree: true, waive: true],
      []
    ]

    test "is read at every junction, its stage trimmed and its reason cut to 1,000 characters" do
      move = %{"stage" => " QA ", "reason" => " Nothing is left to code; the person said to go on to QA. "}

      for opts <- @every_junction do
        answer = %{"instructions" => "Go on.", "update" => "I moved it.", "move" => move}
        answer = if opts[:plan] == true, do: Map.merge(answer, %{"plan" => nil, "ask_person" => @question}), else: answer
        assert {:ok, %{move: %{stage: "QA", reason: "Nothing is left to code; the person said to go on to QA."}}} = Answer.parse(Jason.encode!(answer), opts), inspect(opts)
      end

      assert {:ok, %{move: nil}} = moving(nil, [])
      assert {:ok, %{move: nil}} = Answer.parse(Jason.encode!(%{"instructions" => "Go on."}))

      long = String.duplicate("It has nothing to code. ", 60)
      capture_log(fn -> send(self(), moving(%{"stage" => "QA", "reason" => long}, [])) end)
      assert_received {:ok, %{move: %{reason: reason}}}
      assert String.length(reason) <= 1_000
    end

    test "a move that misses its shape refuses the answer, with why" do
      shape = "`move` must be null or `{\"stage\": ..., \"reason\": ...}`, both strings"

      for {move, why} <- [
            {%{"stage" => " ", "reason" => "Go on."}, "`move.stage` is blank"},
            {%{"stage" => "QA", "reason" => ""}, "`move.reason` is blank"},
            {%{"stage" => "QA"}, shape},
            {%{"reason" => "Go on."}, shape},
            {%{"stage" => 3, "reason" => "Go on."}, shape},
            {"QA", shape}
          ] do
        assert moving(move, []) == {:error, why}, inspect(move)
      end
    end
  end

  describe "waivers" do
    defp waiving(waive, opts \\ [waive: true]), do: Answer.parse(Jason.encode!(%{"instructions" => "Go on.", "waive" => waive}), opts)

    test "are read where a turn may waive, one per check, and a malformed one is dropped" do
      assert {:ok, %{waive: [%{check_id: "c2", reason: "No test can reach it."}]}} = waiving([%{"check_id" => " c2 ", "reason" => "No test can reach it."}])
      assert {:ok, %{waive: []}} = waiving([%{"check_id" => "c2", "reason" => "No test can reach it."}], [])
      assert {:ok, %{waive: []}} = waiving("c2")
      assert {:ok, %{waive: []}} = waiving(nil)

      log =
        capture_log(fn ->
          assert {:ok, %{waive: [%{check_id: "c1", reason: "First."}]}} =
                   waiving([%{"check_id" => "c1", "reason" => "First."}, %{"check_id" => "c1", "reason" => "Again."}, %{"check_id" => "c3"}, %{"reason" => "No check."}, "c4"])
        end)

      assert log =~ "`waive[3]` was dropped"
      assert log =~ "`waive[4]` was dropped"
      assert log =~ "`waive[5]` was dropped"

      many = for n <- 1..25, do: %{"check_id" => "c#{n}", "reason" => "Why."}
      assert {:ok, %{waive: kept}} = waiving(many)
      assert length(kept) == 20
    end
  end

  describe "items for later runs" do
    defp itemizing(items, opts \\ [items: true]), do: Answer.parse(Jason.encode!(%{"instructions" => nil, "items" => items}), opts)

    test "are read where a turn may record them, and a malformed one is dropped" do
      assert {:ok, %{items: [%{run_kind: "code_review", text: "Read the mapping."}], instructions: nil}} =
               itemizing([%{"run_kind" => "code_review", "text" => " Read the mapping. "}])

      assert {:ok, %{items: []}} = itemizing([%{"run_kind" => "code_review", "text" => "Read it."}], [])
      assert {:ok, %{items: []}} = itemizing(nil)

      log =
        capture_log(fn ->
          assert {:ok, %{items: [%{run_kind: "qa"}]}} =
                   itemizing([%{"run_kind" => "landing", "text" => "No."}, %{"run_kind" => "qa", "text" => "Walk it."}, %{"run_kind" => "qa", "text" => " "}, "qa"])
        end)

      assert log =~ "`items[1]` was dropped"
      assert log =~ "`items[3]` was dropped"
      assert log =~ "`items[4]` was dropped"
    end

    test "a text over its limit, or more of them than an answer holds, refuses the answer" do
      assert {:error, why} = itemizing([%{"run_kind" => "qa", "text" => String.duplicate("a", 1_001)}])
      assert why =~ "`items[1].text` holds 1001 characters"
      assert {:error, many} = itemizing(List.duplicate(%{"run_kind" => "qa", "text" => "A."}, 11))
      assert many =~ "at most 10"
    end
  end

  describe "proofs from QA's record (TP-1679)" do
    defp proving(prove, opts \\ [prove: true]), do: Answer.parse(Jason.encode!(%{"instructions" => "Go on.", "prove" => prove}), opts)

    test "are read where a turn may prove, one per check, and a malformed one is dropped" do
      id = "01JQAEVENT0000000000000001"

      assert {:ok, %{prove: [%{check_id: "c2", evidence: ^id, details: "Step 2 passed."}]}} =
               proving([%{"check_id" => " c2 ", "evidence" => id, "details" => "Step 2 passed."}])

      assert {:ok, %{prove: [%{check_id: "c2", evidence: ^id} = proof]}} = proving([%{"check_id" => "c2", "evidence" => id}])
      refute Map.has_key?(proof, :details)
      assert {:ok, %{prove: []}} = proving([%{"check_id" => "c2", "evidence" => id}], [])
      assert {:ok, %{prove: []}} = proving("c2")
      assert {:ok, %{prove: []}} = proving(nil)

      log =
        capture_log(fn ->
          assert {:ok, %{prove: [%{check_id: "c1"}]}} =
                   proving([%{"check_id" => "c1", "evidence" => id}, %{"check_id" => "c1", "evidence" => "other"}, %{"check_id" => "c3"}, "c4"])
        end)

      assert log =~ "`prove[3]` was dropped"
      assert log =~ "`prove[4]` was dropped"
    end
  end

  test "a check that stands, named by its id, may leave out how it is proved: the plan carries it" do
    walked = %{"id" => "c1", "kind" => "outcome", "statement" => "Seen.", "type" => "qa_step"}
    gone = %{"id" => "c2", "kind" => "evidence", "statement" => "Gone.", "type" => "removed", "search" => nil, "path" => "lib"}
    # `state` copied from the facts is where the check stands, never the app state it needs.
    walked = Map.put(walked, "state", "open")
    plan = %{"shape" => "single", "summary" => "s", "text" => "t", "checks" => [walked, gone], "size" => %{"tokens" => 1, "runs" => 1}}

    assert {:ok, %{plan: %{checks: [%{id: "c1"} = read, %{id: "c2", path: "lib"} = removed]}}} = Answer.parse(json(%{"plan" => plan}), plan: true, sub_tickets: :kept)
    refute Map.has_key?(read, :action) or Map.has_key?(read, :state) or Map.has_key?(removed, :search)
  end

  describe "a QA check's setting and walked-on state (TP-1673)" do
    @outcome %{"kind" => "outcome", "statement" => "The filter is kept after a reload.", "type" => "test"}
    @setting %{"source" => "fixture", "fixture" => "macos/Tests/Fixtures/director-app", "page" => %{"view" => "Tickets"}, "window" => %{"width" => 1440, "height" => 900}, "appearance" => "light"}
    @walked_on [%{"path" => "priv/qa_seed/symphony/seed.json", "holds" => "present"}, %{"path" => "macos/Tests/Fixtures/director-app/filtered", "holds" => "added"}]
    @qa %{"kind" => "evidence", "statement" => "The list is filtered.", "type" => "qa_step", "action" => "Reload", "expect" => "Filtered", "setting" => @setting, "walked_on" => @walked_on}

    defp placed_plan(qa, opts \\ [plan: true, qa_setting: true]) do
      plan = %{"shape" => "single", "summary" => "Keeps the filter.", "text" => "Approach: store it.", "checks" => [@outcome, qa], "size" => %{"tokens" => 1, "runs" => 1}}
      Answer.parse(json(%{"plan" => plan}), opts)
    end

    defp in_setting(attrs), do: Map.put(@qa, "setting", Map.merge(@setting, attrs))

    test "Grooming's QA check holds both as data: closed values, px and repo-relative paths" do
      assert {:ok, %{plan: %{checks: [_outcome, qa]}}} = placed_plan(@qa)

      assert qa.setting == %{
               source: "fixture",
               fixture: "macos/Tests/Fixtures/director-app",
               page: %{view: "tickets"},
               window: %{width: 1440, height: 900},
               appearance: "light"
             }

      assert qa.walked_on == [%{path: "priv/qa_seed/symphony/seed.json", holds: "present"}, %{path: "macos/Tests/Fixtures/director-app/filtered", holds: "added"}]

      live = @setting |> Map.delete("fixture") |> Map.merge(%{"source" => "live", "page" => %{"view" => " home "}, "unknown" => 1})
      assert {:ok, %{plan: %{checks: [_outcome, %{setting: setting}]}}} = placed_plan(Map.put(@qa, "setting", live))
      assert setting == %{source: "live", page: %{view: "overview"}, window: %{width: 1440, height: 900}, appearance: "light"}
    end

    test "a window or an appearance left out is the plan's write to refuse, and a window's name is dropped" do
      unopened = in_setting(%{"window" => nil, "appearance" => nil})
      assert {:ok, %{plan: %{checks: [_outcome, %{setting: setting}]}}} = placed_plan(unopened)
      refute Map.has_key?(setting, :window) or Map.has_key?(setting, :appearance)

      named = in_setting(%{"window" => %{"name" => "minimum", "width" => 1440, "height" => 900}})
      assert {:ok, %{plan: %{checks: [_outcome, %{setting: setting}]}}} = placed_plan(named)
      assert setting.window == %{width: 1440, height: 900}
    end

    test "a QA check about a ticket's page names the ticket as data, alone or over a page of the window (TP-1695)" do
      for {page, read} <- [
            {%{"ticket" => "SHOP-410"}, %{ticket: "SHOP-410"}},
            {%{"ticket" => " shop-410 "}, %{ticket: "SHOP-410"}},
            {%{"ticket" => "SHOP-410", "view" => "tickets"}, %{ticket: "SHOP-410", view: "tickets"}}
          ] do
        assert {:ok, %{plan: %{checks: [_outcome, %{setting: setting}]}}} = placed_plan(in_setting(%{"page" => page}))
        assert setting.page == read
      end
    end

    test "a QA check starts from a place by name, with its params, in place of a page" do
      without_page = fn place -> Map.update!(in_setting(%{"place" => place}), "setting", &Map.delete(&1, "page")) end

      for {place, read} <- [
            {%{"name" => "tickets"}, %{name: "tickets"}},
            {%{"name" => "ticket", "params" => %{"id" => "SHOP-410"}}, %{name: "ticket", params: %{"id" => "SHOP-410"}}}
          ] do
        assert {:ok, %{plan: %{checks: [_outcome, %{setting: setting}]}}} = placed_plan(without_page.(place))
        assert Map.reject(setting.place, fn {_key, value} -> value == %{} end) == read
        refute setting[:page]
      end

      assert {:error, both} = placed_plan(in_setting(%{"place" => %{"name" => "tickets"}}))
      assert both =~ "`plan.checks[2].setting"

      for place <- ["tickets", %{}, %{"name" => " "}, %{"name" => "ticket", "params" => "SHOP-410"}, %{"name" => "ticket", "params" => %{"id" => ["x"]}}] do
        assert {:error, refused} = placed_plan(without_page.(place))
        assert refused =~ "`plan.checks[2].setting.place", "#{inspect(place)}: #{refused}"
      end
    end

    test "a start place in free text or outside the fixed shape is refused with the field's path (TP-1695)" do
      # A page object whose parts are all null names no start place either.
      empty = [%{"view" => nil}, %{"ticket" => nil}, %{"view" => nil, "ticket" => nil}]
      outside = [%{"view" => "board"}, %{"view" => 3}, %{"ticket" => "SHOP 410"}, %{"ticket" => 410}, %{"ticket" => "SHOP-410", "tab" => "runs"}]

      for page <- ["Ticket page", "SHOP-410's page", " ", "/articles/first", %{}] ++ outside ++ empty do
        assert {:error, refused} = placed_plan(in_setting(%{"page" => page}))
        assert String.starts_with?(refused, ~s(`plan.checks[2].setting.page` must name where the walk starts, as data: {"view": )), "#{inspect(page)}: #{refused}"
        assert refused =~ ~s[`tickets` (Tickets)]
        assert refused =~ ~s[{"ticket": <the identifier of the ticket whose page the check is about, such as "SHOP-410">}]
      end
    end

    test "a QA check of an app with no named places names no start: its walk starts on the app's first page" do
      setting = @qa["setting"] |> Map.drop(["page", "place"])

      for unplaced <- [setting, Map.put(setting, "page", nil)] do
        assert {:ok, %{plan: %{checks: checks}}} = placed_plan(Map.put(@qa, "setting", unplaced))
        assert %{setting: read} = Enum.find(checks, &Map.has_key?(&1, :setting))
        refute Map.has_key?(read, :page)
        refute Map.has_key?(read, :place)
      end
    end

    test "Grooming's QA check with no setting, or a malformed one, is refused with the field it misses" do
      for {qa, why} <- [
            {Map.delete(@qa, "setting"),
             "`plan.checks[2].setting` is missing: a `qa_step` check says where it is walked: its `source`, its `place` (of a client that lists `places`), its `window` and `appearance`"},
            {Map.put(@qa, "setting", "the tickets page"), "`plan.checks[2].setting` must be an object: its `source`, its `place` (of a client that lists `places`), its `window` and `appearance`"},
            {in_setting(%{"source" => "staging"}), "`plan.checks[2].setting.source` must be one of fixture, live"},
            {in_setting(%{"fixture" => nil}), "`plan.checks[2].setting.fixture` must be the repo-relative path of the fixture directory"},
            {in_setting(%{"fixture" => "/Users/me/fixtures"}), "`plan.checks[2].setting.fixture` must be the repo-relative path"},
            {in_setting(%{"fixture" => "./macos/Tests"}), "`plan.checks[2].setting.fixture` must be the repo-relative path"},
            {in_setting(%{"fixture" => "~/fixtures"}), "`plan.checks[2].setting.fixture` must be the repo-relative path"},
            {in_setting(%{"fixture" => "macos/../secrets"}), "`plan.checks[2].setting.fixture` must be the repo-relative path"},
            {in_setting(%{"fixture" => "macos\\Tests"}), "`plan.checks[2].setting.fixture` must be the repo-relative path"},
            {in_setting(%{"fixture" => " "}), "`plan.checks[2].setting.fixture` must be the repo-relative path"},
            {in_setting(%{"source" => "live"}), "`plan.checks[2].setting.fixture` must be left out: the `source` is \"live\""},
            {in_setting(%{"page" => " "}), "`plan.checks[2].setting.page` must name where the walk starts"},
            {in_setting(%{"window" => "minimum"}), "`plan.checks[2].setting.window` must be an object holding the `width` and the `height`, in px"},
            {in_setting(%{"window" => %{"width" => 1440}}), "`plan.checks[2].setting.window` must be an object holding the `width` and the `height`"},
            {in_setting(%{"window" => %{"width" => 100, "height" => 900}}), "`plan.checks[2].setting.window.width` must be a whole number of px from 320 to 8192"},
            {in_setting(%{"window" => %{"width" => 1440, "height" => 8193}}), "`plan.checks[2].setting.window.height` must be a whole number of px"},
            {in_setting(%{"window" => %{"width" => 1440.5, "height" => 900}}), "`plan.checks[2].setting.window.width` must be a whole number of px"},
            {in_setting(%{"appearance" => "sepia"}), "`plan.checks[2].setting.appearance` must be one of light, dark"}
          ] do
        assert {:error, refused} = placed_plan(qa)
        assert String.starts_with?(refused, why), "#{inspect(qa["setting"])}: #{refused}"
      end
    end

    test "Grooming's QA check that does not name its walked-on state in the fixed shape is refused with the field" do
      for {walked_on, why} <- [
            {nil, "`plan.checks[2].walked_on` is missing: a `qa_step` check says the state it is walked on"},
            {[], "`plan.checks[2].walked_on` must list at least one"},
            {"the seed", "`plan.checks[2].walked_on` must list at least one"},
            {["priv/qa_seed"], "`plan.checks[2].walked_on[1]` must be an object: its `path` and what it `holds`"},
            {[%{"path" => "priv/qa_seed/symphony/seed.json"}], "`plan.checks[2].walked_on[1].holds` must be one of present, added"},
            {[%{"path" => "priv/qa_seed", "holds" => "maybe"}], "`plan.checks[2].walked_on[1].holds` must be one of present, added"},
            {[hd(@walked_on), %{"holds" => "added"}], "`plan.checks[2].walked_on[2].path` must be the repo-relative path of a seed or fixture file or directory"},
            {[%{"path" => "../qa_seed", "holds" => "added"}], "`plan.checks[2].walked_on[1].path` must be the repo-relative path"},
            {[%{"path" => String.duplicate("a", 301), "holds" => "added"}], "`plan.checks[2].walked_on[1].path` must be the repo-relative path"},
            {List.duplicate(hd(@walked_on), 21), "`plan.checks[2].walked_on` lists 21 entries, and a check holds at most 20"}
          ] do
        qa = if walked_on, do: Map.put(@qa, "walked_on", walked_on), else: Map.delete(@qa, "walked_on")
        assert {:error, refused} = placed_plan(qa)
        assert String.starts_with?(refused, why), "#{inspect(walked_on)}: #{refused}"
      end
    end

    test "outside Grooming a check kept by its id says only its type; a new QA check gives both, a malformed one is refused, and other kinds carry neither" do
      assert {:ok, %{plan: %{checks: [_outcome, kept]}}} = placed_plan(%{"id" => "c2", "type" => "qa_step"}, plan: true)
      assert kept == %{id: "c2", type: "qa_step", proof: "qa"}

      assert {:error, refused} = placed_plan(Map.drop(@qa, ["id", "setting", "walked_on"]), plan: true)
      assert refused =~ "`plan.checks[2].setting` is missing" and refused =~ "`plan.checks[2].walked_on` is missing"

      assert {:error, "`plan.checks[2].setting.appearance` must be one of light, dark"} = placed_plan(in_setting(%{"appearance" => "blue"}), plan: true)

      outcome = Map.merge(@outcome, %{"setting" => @setting, "walked_on" => @walked_on})
      assert {:ok, %{plan: %{checks: [read, _qa]}}} = placed_plan_with(outcome)
      assert read == %{kind: "outcome", statement: "The filter is kept after a reload.", type: "test", proof: "test"}
    end

    test "a design check may say where its screen is drawn and never has to; a removed check names only its search" do
      design = %{"kind" => "evidence", "statement" => "The list matches its design.", "type" => "design_match", "story" => "ticket-list"}
      assert {:ok, %{plan: %{checks: [_outcome, read]}}} = placed_plan(design)
      assert read == %{kind: "evidence", statement: "The list matches its design.", type: "design_match", proof: "design", story: "ticket-list"}

      assert {:ok, %{plan: %{checks: [_outcome, placed]}}} = placed_plan(Map.merge(design, %{"setting" => @setting, "walked_on" => @walked_on}))
      assert %{setting: %{source: "fixture"}, walked_on: [%{holds: "present"} | _added]} = placed
      assert {:error, "`plan.checks[2].setting.appearance` must be one of light, dark"} = placed_plan(Map.put(design, "setting", Map.put(@setting, "appearance", "blue")))

      removed = %{"kind" => "outcome", "statement" => "The workpad is gone.", "type" => "removed", "search" => "workpad", "setting" => @setting}
      assert {:ok, %{plan: %{checks: [_outcome, read]}}} = placed_plan(removed)
      assert read == %{kind: "outcome", statement: "The workpad is gone.", type: "removed", proof: "search", search: "workpad"}
    end

    defp placed_plan_with(outcome) do
      plan = %{"shape" => "single", "summary" => "Keeps the filter.", "text" => "Approach: store it.", "checks" => [outcome, @qa], "size" => %{"tokens" => 1, "runs" => 1}}
      Answer.parse(json(%{"plan" => plan}), plan: true, qa_setting: true)
    end

    test "a plan names the parts of the map it touches and its limits, and a QA check the client it drives and its platform" do
      limits = [%{"statement" => " The update on a person's Mac. ", "because" => "runner ships with server, server with mac-app (release)"}]
      qa = Map.merge(@qa, %{"part" => " mac-app ", "platform" => "macos"})
      plan = %{"shape" => "single", "summary" => "s", "text" => "t", "checks" => [@outcome, qa], "size" => %{"tokens" => 1, "runs" => 1}}
      read = &Answer.parse(json(%{"plan" => Map.merge(plan, &1)}), plan: true, qa_setting: true)

      assert {:ok, %{plan: mapped}} = read.(%{"parts" => ["runner", " runner", "", 3], "limits" => limits})
      assert %{parts: ["runner"], limits: [%{statement: "The update on a person's Mac.", because: "runner ships with" <> _rest}]} = mapped
      assert [%{type: "test"} = outcome, %{part: "mac-app", platform: "macos"}] = mapped.checks
      refute Map.has_key?(outcome, :part)

      # Left out, neither is read: the plan keeps the ones before it.
      assert {:ok, %{plan: unmapped}} = read.(%{})
      refute Map.has_key?(unmapped, :parts) or Map.has_key?(unmapped, :limits)
      assert {:ok, %{plan: %{limits: []}}} = read.(%{"limits" => []})

      # A plan names at most 30 parts, as its event holds; the same name twice counts once.
      thirty = for n <- 1..30, do: "part-#{n}"
      assert {:ok, %{plan: %{parts: ^thirty}}} = read.(%{"parts" => thirty ++ ["part-1"]})
      assert {:error, "`plan.parts` lists 31 parts, and a plan names at most 30"} = read.(%{"parts" => thirty ++ ["part-31"]})

      assert {:error, "`plan.checks[2].platform` must be one of web, ios, android, macos, windows, linux"} = read.(%{"checks" => [@outcome, %{qa | "platform" => "amiga"}]})
      assert {:error, "`plan.limits[1].because` must be a non-blank string"} = read.(%{"limits" => [%{"statement" => "x"}]})
      assert {:error, "`plan.limits[1]` must be an object with its `statement` and `because`"} = read.(%{"limits" => ["x"]})
      assert {:error, "`plan.limits` must list at most 10 limits, each with its `statement` and `because`"} = read.(%{"limits" => List.duplicate(hd(limits), 11)})
      assert {:error, "`plan.limits` must list" <> _rest} = read.(%{"limits" => "none"})
    end

    test "a `plan_change` reads as the whole plan it makes of the last draft, by the same rules" do
      last_draft = %{"shape" => "single", "summary" => "s", "text" => "Keep it.", "checks" => [Map.put(@outcome, "id", "c1")], "size" => %{"tokens" => 1, "runs" => 1}}
      read = &Answer.parse(json(&1), plan: true, qa_setting: true, last_draft: last_draft)
      edit = fn words -> %{"plan_change" => %{"text_edits" => [%{"find" => "it", "replace" => words}]}} end

      assert {:ok, %{plan: %{text: "Keep the filter.", checks: [%{id: "c1", kind: "outcome"}]}}} = read.(edit.("the filter"))
      assert {:error, "`plan.text` holds 20006 characters" <> _rest} = read.(edit.(String.duplicate("x", 20_000)))
      assert {:error, "the answer holds a `plan` and a `plan_change`: give one of them"} = read.(Map.put(edit.("x"), "plan", last_draft))
      assert {:error, "there is no `last_draft` to change" <> _rest} = Answer.parse(json(edit.("x")), plan: true, last_draft: nil)
      # Only a turn that may change the last draft is read for one.
      assert {:error, "the answer holds neither a `plan` nor a question (`ask_person`)"} = Answer.parse(json(edit.("x")), plan: true)
    end

    test "Grooming's rules name every field a `plan_change` takes" do
      rules = File.read!(Path.join(:code.priv_dir(:symphony_elixir), "conductor/grooming_prompt.md"))
      [_before, form] = String.split(rules, ~s("plan_change": null or {), parts: 2)
      [form, _after] = String.split(form, ~s("answers":), parts: 2)
      for field <- ~w("text_edits" "checks" "removed_checks" "sub_tickets" "ask_edits" "removed_sub_tickets" `shape` `layers` `parts` `summary` `text` `limits` `size`), do: assert(form =~ field)
    end

    test "Grooming's rules ask for the map's parts, a QA check's client and platform, and the limits the plan states" do
      rules = File.read!(Path.join(:code.priv_dir(:symphony_elixir), "conductor/grooming_prompt.md"))

      for words <- [~s("parts": ["<the id of a part), ~s("part": "<the client of the map it drives>", "platform"), ~s("limits": [{"statement"), "never\n   another ticket's to prove"] do
        assert rules =~ words
      end
    end

    test "Grooming's rules ask for both in the validated shapes, their own example passes, and new state ships with the change" do
      rules = File.read!(Path.join(:code.priv_dir(:symphony_elixir), "conductor/grooming_prompt.md"))
      [_before, after_example] = String.split(rules, "A small example, for the ask", parts: 2)
      [example, _facts] = String.split(after_example, "The facts (JSON", parts: 2)
      [_ask, example] = String.split(example, "\n\n", parts: 2)

      assert {:ok, %{plan: %{checks: checks}}} = Answer.parse(example, plan: true, qa_setting: true)
      assert [%{kind: "evidence", setting: %{source: "fixture", appearance: "dark", place: %{name: "tickets"}}, walked_on: [%{holds: "present"}]}] = Enum.filter(checks, &(&1.type == "qa_step"))

      # The example of a check about a ticket's page names that ticket, and Grooming's own reader takes it.
      [_before, ticket_example] = String.split(rules, "walked on the fixture that serves SHOP-410:\n\n", parts: 2)
      [ticket_check, _rest] = String.split(ticket_example, "\n\n", parts: 2)
      plan = %{"shape" => "single", "summary" => "s", "text" => "t", "checks" => [@outcome, Jason.decode!(ticket_check)], "size" => %{"tokens" => 1, "runs" => 1}}
      assert {:ok, %{plan: %{checks: [_outcome, %{setting: %{place: %{name: "ticket", params: %{"id" => "SHOP-410"}}}}]}}} = Answer.parse(json(%{"plan" => plan}), plan: true, qa_setting: true)
      assert rules =~ "For a client whose part lists no `places`, leave `place` out"

      for words <- [~s("setting": {"source": "fixture" or "live"), ~s("walked_on": [{"path"), ~s("holds": "present" or "added"), "each of them the repository has, in the same pull request"] do
        assert rules =~ words
      end
    end
  end
end
