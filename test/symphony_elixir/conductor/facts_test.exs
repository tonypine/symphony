defmodule SymphonyElixir.Conductor.FactsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Conductor.{Answer, Facts, Grooming}
  alias SymphonyElixir.PrDecision
  alias SymphonyElixir.RepoManifest.Slice
  alias SymphonyElixir.{RunStore, TicketEvents, TicketPlan, TicketState}

  @description """
  Intro line.

  ## Problem
  The login button does nothing.

  ## Acceptance criteria
  - Clicking it signs in.

  ## User walkthrough
  1. Open the app.
  2. Click Login.
  """

  setup do
    n = System.unique_integer([:positive])
    repo = "facts-#{n}"
    issue_id = "issue-facts-#{n}"

    record = %{
      repo_key: repo,
      issue_id: issue_id,
      issue_identifier: "FACT-#{n}",
      phase: "Rework",
      title: "Fix login",
      description: @description,
      url: "https://linear.app/t/FACT-#{n}",
      decisions: [%{key: "k1", date: "2026-11-18", title: "Scope", question: "Which?", answer: "Only the button.", scope: "ticket"}]
    }

    :ok = RunStore.put_ticket_state(record)
    %{repo: repo, issue_id: issue_id, record: record, identifier: record.issue_identifier}
  end

  defp record!(ctx, type, payload, opts \\ []) do
    {:ok, event} = TicketEvents.record(ctx.repo, ctx.issue_id, type, payload, opts)
    event
  end

  defp agent(run_id, kind), do: {:agent, run_id, kind}

  defp seed!(ctx) do
    record!(ctx, "run.started", %{run_id: "run-1", run_kind: "implementation", model: "model-a"}, run_id: "run-1")
    build = record!(ctx, "step.completed", %{step_id: "build", title: "Build", mode: "machine", outcome: "failed", returns_to: "code"}, run_id: "run-1")
    brief = record!(ctx, "brief.written", %{text: "Signs a person in.", walkthrough: "Click Login."}, actor: agent("run-1", "implementation"))
    record!(ctx, "run.ended", %{run_id: "run-1", run_kind: "implementation", exit: "normal", tokens: 1_000}, run_id: "run-1")
    record!(ctx, "run.started", %{run_id: "run-2", run_kind: "qa"}, run_id: "run-2")

    finding =
      record!(ctx, "finding.recorded", %{class: "login", severity: "high", description: "Expected a session; got nothing.", evidence: "shot.png"}, actor: agent("run-2", "qa"))

    verdict = record!(ctx, "verdict.recorded", %{kind: "qa", outcome: "fail", reason: "Login broken"})
    record!(ctx, "run.ended", %{run_id: "run-2", run_kind: "qa", exit: "normal", tokens: %{total_tokens: 500}}, run_id: "run-2")
    note = record!(ctx, "note", %{text: "Keep the old button."}, actor: {:person, "Director"})
    record!(ctx, "note", %{text: "An agent's note."}, actor: agent("run-2", "qa"))
    record!(ctx, "question.asked", %{question_id: "q1", title: "Which button?", question: "Keep which button?"})
    answer = record!(ctx, "question.answered", %{question_id: "q1", answer: "The old one.", option: "Old"})
    record!(ctx, "run.started", %{run_id: "run-3", run_kind: "rework"}, run_id: "run-3")
    resolution = record!(ctx, "finding.resolved", %{finding_id: finding.id, how: "Wired the handler.", head: "abc123"}, actor: agent("run-3", "rework"))
    record!(ctx, "run.ended", %{run_id: "run-3", run_kind: "rework", exit: "normal"}, run_id: "run-3")
    record!(ctx, "run.started", %{run_id: "run-4", run_kind: "qa"}, run_id: "run-4")
    reopened = record!(ctx, "finding.recorded", %{class: "login", severity: "high", description: "Still nothing."}, actor: agent("run-4", "qa"), supersedes: resolution.id)
    record!(ctx, "run.ended", %{run_id: "run-4", run_kind: "qa", exit: "normal", tokens: 250}, run_id: "run-4")
    update = record!(ctx, "conductor.update", %{junction: "after_qa_fail", text: "QA failed the login again.", refs: [reopened.id]}, run_id: "conductor-1")
    record!(ctx, "run.started", %{run_id: "conductor-1", run_kind: "conductor"}, run_id: "conductor-1")
    record!(ctx, "run.ended", %{run_id: "conductor-1", run_kind: "conductor", exit: "answered", tokens: 40, counted: false}, run_id: "conductor-1")

    %{build: build, brief: brief, finding: finding, verdict: verdict, note: note, answer: answer}
    |> Map.merge(%{resolution: resolution, reopened: reopened, update: update})
  end

  test "builds one document from the ticket's record and events, each fact with its event's id", ctx do
    seeded = seed!(ctx)
    facts = Facts.build(ctx.record, "after_qa_fail", token_cap: 5_000, diff_stat: fn _record -> [%{path: "lib/a.ex", added: 3, removed: 1}] end)

    assert facts.schema == "symphony.conductor.facts/1"
    assert facts.junction == "after_qa_fail"
    assert facts.focus =~ "rework"

    assert %{identifier: identifier, title: "Fix login", problem: "The login button does nothing.", acceptance: "- Clicking it signs in."} = facts.ticket
    assert identifier == ctx.identifier
    assert facts.ticket.walkthrough =~ "Click Login."
    assert facts.ticket.brief == %{event_id: seeded.brief.id, text: "Signs a person in.", walkthrough: "Click Login."}
    assert facts.ticket.decisions == [%{title: "Scope", answer: "Only the button."}]
    assert [%{event_id: note_id, text: "Keep the old button."}] = facts.ticket.notes
    assert note_id == seeded.note.id
    assert [%{event_id: answer_id, question: "Which button?", answer: "The old one.", option: "Old"}] = facts.ticket.answers
    assert answer_id == seeded.answer.id

    assert facts.standing == %{phase: "Rework", attempt: 2, pull_request: nil, head: nil}

    assert %{kind: "qa", run_id: "run-4", exit: "normal", tokens: 250, steps: [], resolved_findings: []} = facts.last_run
    assert facts.last_run.files_changed == [%{path: "lib/a.ex", added: 3, removed: 1}]

    assert [finding] = facts.findings
    assert finding.event_id == seeded.finding.id
    assert finding.state == "reopened"
    assert finding.class == "login"
    assert finding.class_count == 2
    assert finding.evidence == ["shot.png"]
    assert finding.reopened_by == seeded.reopened.id

    assert [%{event_id: verdict_id, kind: "qa", outcome: "fail", reason: "Login broken"}] = facts.verdicts
    assert verdict_id == seeded.verdict.id
    assert [%{event_id: update_id, type: "update", junction: "after_qa_fail", text: "QA failed the login again."}] = facts.conductor
    assert update_id == seeded.update.id

    # SY-89: the limit is one run's, beside the last run's own tokens; the ticket's total has none.
    assert facts.budget == %{ticket_tokens: 1_790, last_run_tokens: 250, tokens_limit_per_run: 5_000, qa_passes: 2, rework_runs: 1}
    assert %{open: true, filed: [], left: 2} = facts.filings
    assert {:ok, _json} = Jason.encode(facts)
  end

  test "the last run carries its steps and the findings it resolved", ctx do
    seeded = seed!(ctx)
    events = Facts.events(ctx.issue_id)
    first_run = Enum.take_while(events, &(&1.type != "run.started" or &1.payload.run_id != "run-2"))
    rework = Enum.take_while(events, &(&1.type != "run.started" or &1.payload.run_id != "run-4"))

    assert %{kind: "implementation", model: "model-a", steps: [step]} = Facts.build(ctx.record, nil, events: first_run, diff_stat: fn _record -> nil end).last_run
    assert step == %{event_id: seeded.build.id, step_id: "build", title: "Build", mode: "machine", outcome: "failed", returns_to: "code"}

    answered = %SymphonyElixir.TicketEvents.Event{
      id: "s9",
      type: "step.completed",
      run_id: "run-1",
      payload: %{
        step_id: "walk_1",
        title: "Walk",
        mode: "orchestrated",
        outcome: "passed",
        result: %{status: "blocked", expected: "Rows", actual: "Empty state"},
        verdict_summary: "Blocked."
      }
    }

    assert %{steps: [_build, walked]} = Facts.build(ctx.record, nil, events: first_run ++ [answered], diff_stat: fn _record -> nil end).last_run
    assert walked.result == %{status: "blocked", expected: "Rows", actual: "Empty state"}
    assert walked.outcome == "blocked", "a QA check's word is what it judged, not that it ran"
    assert walked.verdict_summary == "Blocked."

    layout = %{answered | payload: Map.put(answered.payload, :answer, [%{label: "layout", value: "two columns"}, %{"label" => "why", "value" => "fits"}, "junk"])}

    assert %{steps: [_build, %{answer: [%{label: "layout", value: "two columns"}, %{label: "why", value: "fits"}]}]} =
             Facts.build(ctx.record, nil, events: first_run ++ [layout], diff_stat: fn _record -> nil end).last_run

    string_keys = %{answered | payload: %{answered.payload | result: %{"status" => "blocked", "expected" => "Rows", "actual" => "Empty"}}}
    assert %{steps: [_build, %{result: %{status: "blocked", actual: "Empty"}}]} = Facts.build(ctx.record, nil, events: first_run ++ [string_keys], diff_stat: fn _record -> nil end).last_run

    facts = Facts.build(ctx.record, "after_rework", events: rework, diff_stat: fn _record -> nil end, token_cap: nil)
    assert facts.last_run.resolved_findings == [%{event_id: seeded.resolution.id, finding_id: seeded.finding.id, how: "Wired the handler."}]
    refute Map.has_key?(facts.last_run, :files_changed)
    refute Map.has_key?(Facts.build(%{ctx.record | issue_identifier: nil}, nil, events: rework, token_cap: nil).last_run, :files_changed)
    assert [%{state: "resolved", resolution: %{how: "Wired the handler."}}] = facts.findings
  end

  test "TP-1550: after a blocked QA the facts hold every QA pass, why each was blocked, and the Conductor's earlier routes and steers", ctx do
    record!(ctx, "run.started", %{run_id: "qa-1", run_kind: "qa"}, run_id: "qa-1")

    step =
      record!(
        ctx,
        "step.completed",
        %{step_id: "walk_1", title: "Walk 1", mode: "orchestrated", outcome: "passed", result: %{status: "blocked", expected: "A state error", actual: "QA cannot make the state request fail"}},
        run_id: "qa-1"
      )

    passed = %{step_id: "walk_2", title: "Walk 2", mode: "orchestrated", outcome: "passed", result: %{status: "pass", expected: "Rows", actual: "Rows"}}
    record!(ctx, "step.completed", passed, run_id: "qa-1")
    record!(ctx, "step.completed", %{step_id: "plan", title: "Plan", mode: "orchestrated", outcome: "passed"}, run_id: "qa-1")
    evidence = record!(ctx, "evidence", %{caption: "Step 3: blocked", step: "Step 3", result: %{status: "blocked", actual: "No way to fail the request."}}, actor: agent("qa-1", "qa"))
    record!(ctx, "evidence", %{caption: "Step 1: pass", step: "Step 1", result: %{status: "pass"}}, actor: agent("qa-1", "qa"))
    # Step evidence an earlier release wrote, with its status and details beside the step (TP-1680).
    {:ok, built} = TicketEvents.build(ctx.repo, ctx.issue_id, "evidence", %{caption: "Step 4: blocked"}, actor: agent("qa-1", "qa"))
    {:ok, old} = RunStore.append_ticket_event(%{built | payload: %{caption: "Step 4: blocked", step: "Step 4", status: "blocked", details: "No seed for it."}})
    first = record!(ctx, "verdict.recorded", %{kind: "qa", outcome: "blocked", head: "aaa", details: %{reason: "QA cannot make the state request fail"}}, run_id: "qa-1")
    record!(ctx, "conductor.instructions", %{junction: "after_qa_blocked", text: "Use the stand-in server.", route: "rerun"}, run_id: "conductor-1")
    record!(ctx, "conductor.steer", %{text: "Leave the blocked step.", when: "next_turn", trigger: "qa_step_answer"}, run_id: "qa-2")
    ci = record!(ctx, "verdict.recorded", %{kind: "qa", outcome: "blocked", head: "bbb", details: %{reason: "CI is red on this head", component: "ci"}})
    record!(ctx, "verdict.recorded", %{kind: "code_review", outcome: "approve", head: "bbb"})

    facts = Facts.build(ctx.record, "after_qa_blocked", diff_stat: fn _record -> nil end, token_cap: nil)
    assert facts.focus =~ "QA could not judge the change"

    assert [blocked, on_ci] = facts.qa_passes

    assert blocked == %{
             event_id: first.id,
             run_id: "qa-1",
             outcome: "blocked",
             head: "aaa",
             reason: "QA cannot make the state request fail",
             blocked_steps: [
               %{event_id: step.id, step_id: "walk_1", title: "Walk 1", result: %{status: "blocked", expected: "A state error", actual: "QA cannot make the state request fail"}},
               %{event_id: evidence.id, step: "Step 3", details: "No way to fail the request."},
               %{event_id: old.id, step: "Step 4", details: "No seed for it."}
             ]
           }

    assert on_ci == %{event_id: ci.id, outcome: "blocked", head: "bbb", reason: "CI is red on this head", on_ci: true, blocked_steps: []}
    assert Enum.find(facts.verdicts, &(&1.event_id == first.id)).reason == "QA cannot make the state request fail"

    assert [%{type: "instructions", route: "rerun", junction: "after_qa_blocked"}, %{type: "steer", text: "Leave the blocked step.", when: "next_turn", trigger: "qa_step_answer"}] =
             facts.conductor

    refute Map.has_key?(Facts.build(ctx.record, "after_qa_fail", diff_stat: fn _record -> nil end, token_cap: nil), :qa_passes)
    assert {:ok, _json} = Jason.encode(facts)
  end

  test "the walkthrough steps recorded as proved by a test are in the facts, the newest proof of each", ctx do
    record!(ctx, "evidence", %{caption: "Step 2 proof", proof: %{step: 2, test: "old_test.exs"}}, actor: agent("run-1", "implementation"))
    newest = record!(ctx, "evidence", %{caption: "Step 2 proof", proof: %{step: 2, test: "test/walkthrough_test.exs"}}, actor: agent("run-2", "rework"))
    first = record!(ctx, "evidence", %{caption: "Step 1 proof", proof: %{step: 1, test: "parses each step"}}, actor: agent("run-2", "rework"))
    record!(ctx, "evidence", %{caption: "A screenshot"}, actor: agent("run-2", "rework"))

    facts = Facts.build(ctx.record, "after_rework", diff_stat: fn _record -> nil end, token_cap: nil)

    assert facts.ticket.proved_steps == [
             %{step: 1, test: "parses each step", event_id: first.id},
             %{step: 2, test: "test/walkthrough_test.exs", event_id: newest.id}
           ]
  end

  test "the pull request's CI is the one the watcher read on its head", ctx do
    pull_request = %{number: 7, url: "https://github.com/o/r/pull/7", state: "open", head_sha: "def456"}
    watch = %{head_sha: "def456", facts: %PrDecision.Facts{ci: :red, failing_check: "unit tests"}}

    read = fn watch ->
      record = ctx.record |> Map.put(:pull_request, pull_request) |> Map.put(:pr_watch, watch)
      Facts.build(record, "before_merge", events: [], diff_stat: fn _record -> nil end, token_cap: nil).standing.pull_request
    end

    assert %{ci: "red", failing_check: "unit tests"} = read.(watch)
    assert %{ci: "green"} = green = read.(%{watch | facts: %PrDecision.Facts{ci: :green, failing_check: nil}})
    refute is_map_key(green, :failing_check)
    refute is_map_key(read.(%{watch | head_sha: "older"}), :ci)
  end

  test "a ticket with no events, no description and no pull request reads empty facts", ctx do
    record = %{ctx.record | description: nil} |> Map.put(:pull_request, %{number: 7, url: "https://github.com/o/r/pull/7", state: "OPEN", head_sha: "def456"})
    facts = Facts.build(record, nil, events: [], diff_stat: fn _record -> nil end, token_cap: nil)

    assert facts.junction == nil and facts.focus == nil and facts.last_run == nil
    assert %{problem: nil, acceptance: nil, walkthrough: nil, proved_steps: [], brief: nil, notes: [], answers: []} = facts.ticket
    assert facts.standing.pull_request == %{number: 7, url: "https://github.com/o/r/pull/7", state: "OPEN"}
    assert facts.standing.head == "def456"

    assert Facts.build(%{issue_id: nil}, nil).findings == []
  end

  test "a description with no heading is the problem; long texts are cut with a marker", ctx do
    long = String.duplicate("x", 3_100)
    facts = Facts.build(%{ctx.record | description: long}, nil, events: [], diff_stat: fn _ -> nil end, token_cap: nil)

    assert String.ends_with?(facts.ticket.problem, " [cut by Symphony]")
    assert String.length(facts.ticket.problem) == 3_000 + String.length(" [cut by Symphony]")
    assert Facts.cut("  ", 10) == nil
    assert Facts.cut(nil, 10) == nil
  end

  test "reads the git numstat and a run's tokens in either shape" do
    assert Facts.numstat("3\t1\tlib/a.ex\n-\t-\tpriv/logo.png\n") == [%{path: "lib/a.ex", added: 3, removed: 1}, %{path: "priv/logo.png", added: nil, removed: nil}]
    assert Facts.tokens(5) == 5
    assert Facts.tokens(%{total_tokens: 6}) == 6
    assert Facts.tokens(%{"total_tokens" => 7}) == 7
    assert Facts.tokens("8") == nil
  end

  test "after a failed run the facts hold each run that failed in a row, with its error and the setup step it failed in", ctx do
    record!(ctx, "run.ended", %{run_id: "run-old", run_kind: "implementation", exit: "failed (boom)", failed: true})
    record!(ctx, "run.ended", %{run_id: "run-good", run_kind: "implementation", exit: "ended normally"})

    error = "could not install xcodegen 2.49.0 for runs: mise ERROR xcodegen is not available on linux"
    step = %{run_id: "run-1", step: "Install xcodegen 2.49.0", started_at: "2026-12-17T19:02:23Z", host_id: "hst_1"}
    record!(ctx, "run.setup_step", Map.put(step, :state, "running"))
    failed = record!(ctx, "run.setup_step", Map.merge(step, %{state: "failed", error: error}))
    record!(ctx, "run.finished", %{run_id: "run-1", outcome: "lost", error: "The host did not start it: " <> error})
    first = record!(ctx, "run.ended", %{run_id: "run-1", run_kind: "implementation", exit: "failed (declined)", failed: true})
    record!(ctx, "run.ended", %{run_id: "conductor-1", run_kind: "conductor", exit: "answered"})
    left = %{start_head: "c0", head: "c2", pushed_head: "c1", clean: true, unpushed_commits: 1, took_base: false}
    record!(ctx, "run.finished", %{run_id: "run-2", outcome: "failed", workspace: left})
    second = record!(ctx, "run.ended", %{run_id: "run-2", run_kind: "implementation", exit: "failed (crashed)", failed: true})

    facts = Facts.build(ctx.record, "after_run_failed", diff_stat: fn _record -> nil end, token_cap: nil)
    assert facts.focus =~ "The ticket's last run failed."

    assert [%{run_id: "run-1", exit: "failed (declined)", error: "The host did not start it: " <> ^error} = declined, crashed] = facts.failed_runs
    assert declined.event_id == first.id
    assert declined.failed_setup_step == %{event_id: failed.id, step: "Install xcodegen 2.49.0", error: error, host_id: "hst_1"}
    refute Map.has_key?(declined, :work)
    assert %{run_id: "run-2", exit: "failed (crashed)", work: %{head: "c2", pushed_head: "c1", unpushed_commits: 1, clean: true}} = crashed
    assert crashed.event_id == second.id
    refute Map.has_key?(crashed, :error) or Map.has_key?(crashed, :failed_setup_step)

    refute Map.has_key?(Facts.build(ctx.record, "after_coding", diff_stat: fn _record -> nil end, token_cap: nil), :failed_runs)
    assert {:ok, _json} = Jason.encode(facts)
  end

  test "read/3 finds the ticket by identifier in any case or by id, and refuses an unknown one or junction", ctx do
    assert {:ok, %{ticket: %{identifier: identifier}, junction: "after_coding"}} = Facts.read(String.downcase(ctx.identifier), "after_coding", diff_stat: fn _ -> nil end, token_cap: 1)
    assert identifier == ctx.identifier
    assert {:ok, %{junction: nil}} = Facts.read(ctx.issue_id, "", diff_stat: fn _ -> nil end, token_cap: 1)
    assert Facts.read("NOPE-1", nil) == {:error, :not_found}

    assert {:error,
            {:invalid,
             "junction must be one of: grooming, after_coding, after_qa_fail, after_qa_blocked, after_rework, after_run_failed, before_merge, message, sub_ticket_ended, final_check, child_message, during_run, before_park"}} =
             Facts.read(ctx.identifier, "whenever")
  end

  describe "fit/2" do
    test "keeps a text that fits, trimmed" do
      assert Facts.fit("  short  ", 20) == "short"
    end

    test "cuts at the last sentence end that leaves room for the marker" do
      assert Facts.fit("One sentence here. Two sentence here. Three sentence here.", 56) == "One sentence here. Two sentence here. [cut by Symphony]"
      "One sentence here. Two sentence here. [cut by Symphony]" |> then(fn _ -> Facts.fit("One sentence here. Two sentence here. Three sentence here.", 40) end)

      assert Facts.fit("Alpha beta gamma. Delta epsilon zeta eta theta.", 40) == "Alpha beta gamma. [cut by Symphony]"
    end

    test "cuts at a line end, else at a word end, else mid-word" do
      assert Facts.fit("First line is here\nsecond line is here too and more", 40) == "First line is here [cut by Symphony]"
      assert Facts.fit("alpha beta gamma delta epsilon zeta", 30) == "alpha beta [cut by Symphony]"
      assert Facts.fit(String.duplicate("x", 50), 30) == String.duplicate("x", 12) <> " [cut by Symphony]"
    end

    test "never goes over the limit" do
      for max <- [25, 40, 100], text <- ["a. b. c. d. e. f. g. h. i. j. k. l. m. n.", String.duplicate("é ", 80)] do
        assert String.length(Facts.fit(text, max)) <= max
      end
    end
  end

  describe "at grooming" do
    defp family!(ctx) do
      n = System.unique_integer([:positive])
      parent = %{repo_key: ctx.repo, issue_id: "parent-#{n}", issue_identifier: "PAR-#{n}", phase: "Waiting on sub-tickets", title: "Filters"}
      child_of = %{identifier: parent.issue_identifier}
      sibling = %{repo_key: ctx.repo, issue_id: "sibling-#{n}", issue_identifier: "SIB-#{n}", phase: "Done", title: "The API filter", parent: child_of}
      quiet = %{sibling | issue_id: "quiet-#{n}", issue_identifier: "QUIET-#{n}"}
      for record <- [parent, sibling, quiet], do: :ok = RunStore.put_ticket_state(record)
      child = Map.put(ctx.record, :parent, child_of)
      :ok = RunStore.put_ticket_state(child)
      %{parent: parent, sibling: sibling, child: child}
    end

    defp plan do
      %{
        reason: "Grooming",
        by: "grooming",
        shape: "split",
        layers: ["api", "screen"],
        summary: "Two sub-tickets: the API, then the list.",
        text: "Approach: the API first.",
        checks: [%{id: "c1", kind: "outcome", statement: "The list is filtered.", type: "test", proof: "test"}],
        size: %{tokens: 1, runs: 1},
        sub_tickets: [%{key: "s1", title: "The API filter", ask: "Add it."}]
      }
    end

    test "the files a person attached are listed with what they are for, at every junction of a groomed ticket", ctx do
      files = [%{path: "index.html", artifact: "a1", bytes: 3}]
      record!(ctx, "files.attached", %{name: "prototype", about: "The design to build.", files: files}, actor: {:person, "the Director"})
      listed = [%{name: "prototype", about: "The design to build.", file_count: 1, bytes: 3, paths: ["index.html"]}]
      assert Facts.build(ctx.record, "grooming", token_cap: 10).files == listed

      {:ok, _plan} = TicketPlan.write(ctx.repo, ctx.issue_id, plan())
      record!(ctx, "message.sent", %{text: "Build this.", files: ["prototype"]}, actor: {:person, "the Director"})
      record!(ctx, "message.sent", %{text: "Soon."}, actor: {:person, "the Director"})
      conversation = Facts.build(ctx.record, "message", token_cap: 10)
      assert conversation.files == listed
      assert [%{text: "Build this.", files: ["prototype"]}, %{text: "Soon.", files: []}] = Enum.filter(conversation.conversation, &(&1.kind == "message"))
      assert Facts.build(ctx.record, "final_check", token_cap: 10).files == listed
    end

    test "the document is what was asked and the layer vocabulary, with no run facts", ctx do
      {:ok, ask} = TicketPlan.record_ask(ctx.repo, ctx.issue_id, "Keep the filter after a reload.")
      note = record!(ctx, "note", %{text: "Only the list."}, actor: {:person, "Director"})

      facts = Facts.build(ctx.record, "grooming", token_cap: 10)

      assert %{schema: "symphony.conductor.facts/1", junction: "grooming", parent: nil, siblings: [], sub_tickets: []} = facts
      assert %{conductor: [], earlier_tries: []} = facts
      assert %{ticket_tokens: 0, last_run_tokens: nil, tokens_limit_per_run: 10} = facts.budget
      assert facts.focus =~ "you write its plan"
      assert facts.ticket == %{identifier: ctx.identifier, title: "Fix login", url: ctx.record.url, repo: ctx.repo, labels: []}
      assert facts.asks == [%{event_id: ask.id, source: "linear", text: "Keep the filter after a reload."}]
      assert [%{event_id: id, text: "Only the list."}] = facts.notes
      assert id == note.id
      assert facts.decisions == [%{title: "Scope", answer: "Only the button."}]
      assert facts.answers == []
      assert Enum.map(facts.layers, & &1.name) == Answer.layers()
      assert Enum.all?(facts.layers, &is_binary(&1.means))
      refute Map.has_key?(facts, :last_run)
      assert {:ok, _json} = Jason.encode(facts)
    end

    test "the layer vocabulary fits any repository: an app's screens, its logic and its tests", ctx do
      layers = Map.new(Facts.build(ctx.record, "grooming", token_cap: 10).layers, &{&1.name, &1.means})

      assert layers["screen"] =~ "a person sees"
      assert layers["logic"] =~ "behind the screens"
      assert layers["tests"] =~ "only tests change"
      refute Map.has_key?(layers, "engine")

      for {name, means} <- layers, word <- ["Symphony", "dispatch", "runs,", "Director"] do
        refute means =~ word, "#{name} means #{inspect(means)}, which names Symphony's own internals"
      end
    end

    test "a try after a refused answer reads why the earlier one was refused", ctx do
      why = "unreadable answer: `plan.layers` must name at least one of screen, gallery"
      assert Grooming.failed(ctx.repo, ctx.issue_id, why) == :ok

      assert [%{try: "1", reason: reason, event_id: id, at: at}] = Facts.build(ctx.record, "grooming", token_cap: 10).earlier_tries
      assert reason =~ why
      assert is_binary(id) and is_binary(at)
    end

    test "a sub-ticket reads its parent's plan and notes, and its siblings' tagged notes", ctx do
      family = family!(ctx)
      {:ok, written} = TicketPlan.write(ctx.repo, family.parent.issue_id, plan())
      {:ok, base} = TicketEvents.record(ctx.repo, family.parent.issue_id, "note", %{text: "main fails to build.", tag: "base_fault"}, actor: agent("run-p", "implementation"))
      {:ok, found} = TicketEvents.record(ctx.repo, family.sibling.issue_id, "note", %{text: "The endpoint pages by 50.", tag: "discovery"}, actor: agent("run-s", "implementation"))
      {:ok, _plain} = TicketEvents.record(ctx.repo, family.sibling.issue_id, "note", %{text: "No tag."}, actor: agent("run-s", "implementation"))

      facts = Facts.build(family.child, "grooming", token_cap: nil)

      assert facts.parent == %{
               identifier: family.parent.issue_identifier,
               title: "Filters",
               plan: %{
                 event_id: written.id,
                 version: 1,
                 shape: "split",
                 layers: ["api", "screen"],
                 summary: "Two sub-tickets: the API, then the list.",
                 text: "Approach: the API first.",
                 size: %{tokens: 1, runs: 1},
                 sub_tickets: [%{key: "s1", title: "The API filter", ask: "Add it.", filed: false}]
               },
               notes: [%{event_id: base.id, tag: "base_fault", text: "main fails to build."}]
             }

      assert facts.siblings == [
               %{identifier: family.sibling.issue_identifier, title: "The API filter", phase: "Done", notes: [%{event_id: found.id, tag: "discovery", text: "The endpoint pages by 50."}]}
             ]
    end

    test "a sub-ticket reads the parts of its parent's traced path it owns, each with its neighbours", ctx do
      family = family!(ctx)
      child = %{family.child | title: "The list"}
      part = %{name: "A part", where: "app", exists: "no", evidence: "read", tested_by: "a test"}
      segment = fn id, owner -> Map.merge(part, %{id: id, owner: owner}) end
      owners = [{"p1", nil}, {"p2", "s1"}, {"p3", "s2"}, {"p4", "s1"}, {"p5", "none needed"}, {"p6", "s1"}]
      segments = for {id, owner} <- owners, do: segment.(id, owner)
      entries = [%{key: "s1", title: "The API", ask: "Add it.", identifier: "SIB-1"}, %{key: "s2", title: "The list", ask: "Read it."}]
      drafted = Map.merge(plan(), %{began_at: "2026-12-14T09:00:00Z", sub_tickets: entries})
      {:ok, draft} = TicketPlan.draft(ctx.repo, family.parent.issue_id, drafted, [])
      traced = %{draft_id: draft.id, segments: segments, gaps: [], earlier: []}
      {:ok, _traced} = TicketEvents.record(ctx.repo, family.parent.issue_id, "plan.traced", traced)
      owned = fn child -> Facts.build(child, "grooming", token_cap: nil).parent |> Map.get(:segments, []) |> Enum.map(& &1.id) end

      # No plan of the parent's, or an entry of it that is another ticket's, owns nothing here.
      assert owned.(child) == []
      {:ok, _plan} = TicketPlan.write(ctx.repo, family.parent.issue_id, %{plan() | sub_tickets: entries})
      assert owned.(%{child | title: "Another"}) == []

      # Found by its title until the entry names it, then by its identifier.
      assert owned.(child) == ["p2", "p3", "p4"]
      named = List.update_at(entries, 1, &Map.put(&1, :identifier, ctx.identifier))
      {:ok, _plan} = TicketPlan.write(ctx.repo, family.parent.issue_id, %{plan() | sub_tickets: named})
      assert owned.(%{child | title: "Renamed"}) == ["p2", "p3", "p4"]

      # The plan is a later draft, never traced, that puts a sub-ticket in front: the trace's keys stay its own draft's.
      [api, list] = named
      later = [%{key: "s1", title: "The store", ask: "Add it."}, %{api | key: "s2"}, %{list | key: "s3"}]
      {:ok, _draft} = TicketPlan.draft(ctx.repo, family.parent.issue_id, %{drafted | sub_tickets: later}, [])
      {:ok, _plan} = TicketPlan.write(ctx.repo, family.parent.issue_id, %{plan() | sub_tickets: later})
      assert owned.(child) == ["p2", "p3", "p4"]
      assert owned.(%{child | issue_identifier: "NEW-9", title: "The store"}) == []
    end

    test "a ticket that already has sub-tickets lists them, for a split to adopt", ctx do
      family = family!(ctx)
      # A list of sub-issues an older build stored on its record is not read: the tickets whose
      # record names it as parent are.
      parent = Map.put(family.parent, :sub_issues, [%{id: "untracked", identifier: "NEW-1", state: "Backlog"}])

      sub_tickets = Facts.build(parent, "grooming", token_cap: nil).sub_tickets
      assert length(sub_tickets) == 3
      assert %{identifier: family.sibling.issue_identifier, title: "The API filter", state: "Done"} in sub_tickets
      assert %{identifier: ctx.identifier, title: ctx.record.title, state: ctx.record.phase} in sub_tickets

      assert Facts.build(family.sibling, "grooming", token_cap: nil).sub_tickets == []
    end

    test "a parent Symphony does not track, or one with no plan yet, gives what there is", ctx do
      orphan = Map.put(ctx.record, :parent, %{identifier: "GONE-1"})
      assert %{parent: nil, siblings: []} = Facts.build(orphan, "grooming", token_cap: nil, records: [])

      family = family!(ctx)
      assert %{parent: %{plan: nil, notes: []}, siblings: []} = Facts.build(family.child, "grooming", token_cap: nil)
      assert {:ok, %{junction: "grooming"}} = Facts.read(ctx.identifier, "grooming", token_cap: nil)
    end
  end

  describe "the repository's architecture map" do
    setup do
      {:ok, map} = SymphonyElixir.RepoManifest.parse(File.read!(".symphony/manifest.yml"))
      %{map: map}
    end

    defp draft!(ctx, fields) do
      payload =
        Map.merge(
          %{
            version: 1,
            reason: "Grooming",
            by: "grooming",
            shape: "single",
            layers: [],
            summary: "The runner retries.",
            text: "Approach: retry in the runner.",
            checks: [%{id: "c1", kind: "outcome", statement: "It retries.", type: "test", proof: "test"}],
            size: %{tokens: 1, runs: 1},
            began_at: "2026-12-14T09:00:00Z"
          },
          fields
        )

      record!(ctx, "plan.drafted", payload)
    end

    defp traced!(ctx, draft) do
      segment = fn id -> %{id: id, name: "Part #{id}", where: "lib", exists: "yes", evidence: "Read #{id}.", owner: "c1", tested_by: nil} end
      gap = %{id: "g1", segment: "p2", missing: "Nobody retries the push.", would_cause: "x", suggested_fix: "y", severity: "major", needs_director: false}
      record!(ctx, "plan.traced", %{draft_id: draft.id, segments: [segment.("p1"), segment.("p2")], gaps: [gap], earlier: []})
    end

    test "Grooming reads the map, and the slice of its last draft's parts", ctx do
      facts = Facts.build(ctx.record, "grooming", token_cap: nil, map: ctx.map)
      assert %{id: "runner", kind: "worker", platforms: ["linux", "macos"], ships_with: "server", runs_in: ["vm-sandbox"]} = Enum.find(facts.map.parts, &(&1.id == "runner"))
      assert %{id: "runner>remote-runs", from: "runner", to: "remote-runs", protocol: "http"} in facts.map.connections
      assert %{id: "mac-home", covers: ["mac-app"], run: "xcodebuild" <> _rest} = Enum.find(facts.map.scenarios, &(&1.id == "mac-home"))
      refute Map.has_key?(facts, :slice)

      # What a check may name its window and appearance from: what the app declares, by platform.
      app = Enum.find(facts.map.parts, &(&1.id == "mac-app"))
      minimum = %{name: "minimum", width: 1440, height: 900}
      assert app.window_sizes == %{macos: [minimum, %{name: "desktop", width: 2460, height: 1360}]}
      assert app.appearances == %{macos: ["dark", "light"]}
      assert app.fixture_folders == %{macos: ["macos/Tests/Fixtures/director-app"]}
      # What a QA check may ask: the tools QA has on the platforms of the map's clients.
      assert %{macos: tools} = facts.map.qa_tools
      assert "ui_menu_bar" in tools

      draft!(ctx, %{parts: ["runner"]})
      facts = Facts.build(ctx.record, "grooming", token_cap: nil, map: ctx.map)
      assert facts.slice == Slice.build_from_parts(ctx.map, ["runner"])
      assert {:ok, _json} = Jason.encode(facts)

      # A repository with no map gives neither, nor one Symphony cannot read (the plan's write
      # refuses then) or one upgraded from an older version, which places no change.
      refute Map.has_key?(Facts.build(ctx.record, "grooming", token_cap: nil, map: nil), :map)
      refute Map.has_key?(Facts.build(ctx.record, "grooming", token_cap: nil, map: :unreadable), :map)
      upgraded = %{ctx.map | raw: Map.put(ctx.map.raw, "upgraded_from", 6)}
      refute Map.has_key?(Facts.build(ctx.record, "grooming", token_cap: nil, map: upgraded), :map)
    end

    test "every turn after Grooming on a groomed ticket reads the map's parts, to write the plan's by", ctx do
      refute Map.has_key?(Facts.build(ctx.record, "before_merge", token_cap: nil, map: ctx.map), :map)

      plan = %{version: 1, reason: "Grooming", by: "grooming", shape: "single", layers: [], summary: "It retries.", text: "Retry.", parts: ["runner"]}
      record!(ctx, "plan.written", Map.merge(plan, %{checks: [%{id: "c1", kind: "outcome", statement: "It retries.", type: "test", proof: "test"}], size: %{tokens: 1, runs: 1}}))

      for junction <- ["message", "final_check", "before_merge"] do
        facts = Facts.build(ctx.record, junction, token_cap: nil, map: ctx.map, records: [])
        assert %{id: "mac-app", kind: "client", platforms: ["macos"], uses: _uses, window_sizes: %{macos: [%{name: "minimum"} | _sizes]}} = Enum.find(facts.map.parts, &(&1.id == "mac-app")), junction
        assert %{macos: ["ui_start_app" | _tools]} = facts.map.qa_tools
        refute Map.has_key?(facts.map, :connections)
      end

      refute Map.has_key?(Facts.build(ctx.record, "message", token_cap: nil, map: nil, records: []), :map)
      upgraded = %{ctx.map | raw: Map.put(ctx.map.raw, "upgraded_from", 6)}
      refute Map.has_key?(Facts.build(ctx.record, "message", token_cap: nil, map: upgraded, records: []), :map)
    end

    test "the trace reads the slice of the draft's parts, and the earlier round's segments when the slice stayed the same", ctx do
      # A draft that names no parts cuts no slice.
      unmapped = draft!(ctx, %{})
      refute Map.has_key?(Facts.plan_trace(ctx.record, unmapped, Facts.events(ctx.issue_id), map: ctx.map), :slice)

      first = draft!(ctx, %{parts: ["runner"]})
      facts = Facts.plan_trace(ctx.record, first, Facts.events(ctx.issue_id), map: ctx.map)
      assert %{plan: %{parts: ["runner"]}, slice: %{connections: [%{id: "host-agent>infrastructure"}, %{id: "host-agent>runner"} | _rest]}} = facts
      refute Map.has_key?(facts, :earlier_round)

      traced!(ctx, first)
      # The Director asked for another trace of the same draft: a fresh read.
      refute Map.has_key?(Facts.plan_trace(ctx.record, first, Facts.events(ctx.issue_id), map: ctx.map), :earlier_round)

      checks = [
        %{id: "c1", kind: "outcome", statement: "It retries twice.", type: "test", proof: "test"},
        %{id: "c2", kind: "evidence", statement: "Logged.", type: "test", proof: "test"}
      ]

      second = draft!(ctx, %{parts: ["runner"], text: "Approach: retry the push in the runner.", checks: checks})
      facts = Facts.plan_trace(ctx.record, second, Facts.events(ctx.issue_id), map: ctx.map)

      assert %{segments: [p1, p2], changed: %{fields: ["text"], checks: ["c1", "c2"], removed_checks: []}} = facts.earlier_round
      assert %{"id" => "p1", "evidence" => "Read p1.", "flagged" => false} = p1
      assert %{"id" => "p2", "flagged" => true} = p2
      # The gap's words are the earlier gaps' reading, never the trace's.
      refute Jason.encode!(facts) =~ "Nobody retries the push."

      # A redraft that cut another slice is read whole again.
      traced!(ctx, second)
      third = draft!(ctx, %{parts: ["runner", "mac-app"]})
      refute Map.has_key?(Facts.plan_trace(ctx.record, third, Facts.events(ctx.issue_id), map: ctx.map), :earlier_round)

      # With no map there is no slice, and no earlier round is given.
      assert %{plan: _plan} = no_map = Facts.plan_trace(ctx.record, third, Facts.events(ctx.issue_id), map: nil)
      refute Map.has_key?(no_map, :slice) or Map.has_key?(no_map, :earlier_round)
    end

    test "MA-134: the trace reads the services the draft has the ticket's runs start with, which no tool shows as attached before the plan is filed", ctx do
      first = draft!(ctx, %{parts: ["runner"]})
      refute Map.has_key?(Facts.plan_trace(ctx.record, first, Facts.events(ctx.issue_id), map: ctx.map).plan, :services)
      traced!(ctx, first)

      second = draft!(ctx, %{parts: ["runner"], services: ["postgres", "redis"]})
      facts = Facts.plan_trace(ctx.record, second, Facts.events(ctx.issue_id), map: ctx.map)
      assert %{plan: %{services: ["postgres", "redis"]}, earlier_round: %{changed: %{fields: ["services"]}}} = facts
    end

    test "a trace after a redraft reads the passages that changed, of the plan's text and of each sub-ticket's ask", ctx do
      stands = "The queue holds one job. " |> String.duplicate(10) |> String.trim()
      sub = fn key, ask -> %{key: key, title: "Part #{key}", ask: ask, after: []} end
      split = %{parts: ["runner"], shape: "split", text: "Approach: retry in the runner. #{stands}"}

      first = draft!(ctx, Map.put(split, :sub_tickets, [sub.("s1", "Retry. #{stands}"), sub.("s2", "Log it."), sub.("s3", "Say so."), sub.("s4", "Count it.")]))
      traced!(ctx, first)

      now = [sub.("s1", "Retry twice. #{stands}"), sub.("s2", "Log each try with its cause."), %{sub.("s4", "Count it.") | title: "The count"}, sub.("s5", "Show it.")]
      second = draft!(ctx, Map.merge(split, %{text: "Approach: retry twice in the runner. #{stands}\n\nTests: extend runner_test.", sub_tickets: now}))
      %{earlier_round: %{changed: changed}} = facts = Facts.plan_trace(ctx.record, second, Facts.events(ctx.issue_id), map: ctx.map)

      assert %{fields: ["text", "sub_tickets"], checks: [], removed_checks: []} = changed

      # A passage that only came has nothing before it.
      assert changed.text == [
               %{was: "retry in the runner.", now: "retry twice in the runner."},
               %{was: "", now: "Tests: extend runner_test."}
             ]

      # An ask most of which is new is read whole.
      assert changed.sub_tickets == [
               %{key: "s1", fields: ["ask"], ask: [%{was: "Retry.", now: "Retry twice."}]},
               %{key: "s2", fields: ["ask"]},
               %{key: "s4", fields: ["title"]},
               %{key: "s5", new: true},
               %{key: "s3", removed: true}
             ]

      assert {:ok, _json} = Jason.encode(facts)
    end

    test "SY-96: the final check, and any turn after it, know the pull request Symphony just merged as merged", ctx do
      {:ok, _plan} = TicketPlan.write(ctx.repo, ctx.issue_id, plan())
      # The merge is a moment old: every record of the pull request still says open.
      url = "https://github.com/acme/app/pull/1254"
      :ok = SymphonyElixir.TicketPullRequest.put(ctx.repo, ctx.issue_id, %{pr_url: url})
      watched = %{phase: "Merging", pull_request: %{number: 1254, url: url, state: "open", head_sha: "abc"}}
      :ok = RunStore.update_ticket_state(ctx.issue_id, watched)
      read = fn junction -> Facts.build(RunStore.get_ticket_state(ctx.issue_id), junction, token_cap: nil) end
      assert read.("final_check").ticket.pull_request == "unmerged"

      :ok = RunStore.put_merged_wait(ctx.issue_id)
      # Not in the waiting state yet, as when a ticket started over after an earlier merge.
      assert read.("final_check").ticket.pull_request == "unmerged"

      :ok = RunStore.update_ticket_state(ctx.issue_id, %{phase: "Waiting on sub-tickets"})
      assert read.("final_check").ticket.pull_request == "merged"
      assert read.("after_coding").standing.pull_request == %{number: 1254, url: url, state: "merged"}
    end

    test "a groomed ticket's plan carries its parts and limits, and its QA checks their client", ctx do
      qa = %{id: "c2", kind: "evidence", statement: "Reads.", type: "qa_step", proof: "qa", action: "Open", expect: "Reads", part: "mac-app", platform: "macos"}
      limits = [%{statement: "The update.", because: "release"}]
      {:ok, _plan} = TicketPlan.write(ctx.repo, ctx.issue_id, %{plan() | shape: "single", sub_tickets: [], checks: [hd(plan().checks), qa]} |> Map.merge(%{parts: ["mac-app"], limits: limits}))
      facts = Facts.build(ctx.record, "after_coding", token_cap: nil)
      assert %{parts: ["mac-app"], limits: [%{statement: "The update."}]} = facts.plan
      assert %{part: "mac-app", platform: "macos"} = Enum.find(facts.checks, &(&1.id == "c2"))
    end
  end

  describe "at a turn on a ticket with sub-tickets" do
    test "the document is the tree: the plan, each sub-ticket's standing, what merged and the rounds", ctx do
      family = family!(ctx)
      parent_id = family.parent.issue_id
      {:ok, ask} = TicketPlan.record_ask(ctx.repo, parent_id, "Filter the list.")
      {:ok, written} = TicketPlan.write(ctx.repo, parent_id, plan())
      {:ok, _round} = TicketPlan.write(ctx.repo, parent_id, %{plan() | reason: "Final check: the docs are missing.", by: "recalibration"})
      {:ok, _plan} = TicketPlan.write(ctx.repo, family.sibling.issue_id, %{plan() | shape: "single", summary: "The API takes a filter."})
      {:ok, child_ask} = TicketPlan.record_ask(ctx.repo, family.sibling.issue_id, "Add it.", source: "parent", from: family.parent.issue_identifier)
      agent = agent("run-s", "implementation")
      {:ok, found} = TicketEvents.record(ctx.repo, family.sibling.issue_id, "note", %{text: "The endpoint pages by 50.", tag: "discovery"}, actor: agent)
      url = "https://github.com/acme/app/pull/77"
      :ok = SymphonyElixir.TicketPullRequest.put(ctx.repo, family.sibling.issue_id, %{pr_url: url})
      :ok = SymphonyElixir.TicketPullRequest.mark_finished(ctx.repo, url, "merged")
      parent = family.parent

      facts = Facts.build(parent, "final_check", token_cap: nil)

      assert %{schema: "symphony.conductor.facts/1", junction: "final_check", conductor: [], decisions: [], notes: [], answers: []} = facts
      assert facts.focus =~ "The last sub-ticket ended"
      assert facts.ticket == %{identifier: family.parent.issue_identifier, title: "Filters", url: nil, repo: ctx.repo, phase: "Waiting on sub-tickets", pull_request: "none"}
      assert facts.asks == [%{event_id: ask.id, source: "linear", text: "Filter the list."}]
      assert %{version: 2, shape: "split", summary: "Two sub-tickets: the API, then the list."} = facts.plan
      assert facts.plan.event_id != written.id
      assert facts.checks == [%{id: "c1", kind: "outcome", statement: "The list is filtered.", type: "test", state: "open"}]
      assert facts.rounds == %{made: 1, limit: 3, left: 2}

      # Each ticket whose record names it as parent, with what its own record and events hold.
      assert length(facts.sub_tickets) == 3

      assert Enum.find(facts.sub_tickets, &(&1.identifier == family.sibling.issue_identifier)) == %{
               identifier: family.sibling.issue_identifier,
               title: "The API filter",
               phase: "Done",
               state: "Done",
               pull_request: "merged",
               plan: "The API takes a filter.",
               checks: [%{id: "c1", kind: "outcome", statement: "The list is filtered.", type: "test", state: "open"}],
               notes: [%{event_id: found.id, tag: "discovery", text: "The endpoint pages by 50."}],
               asks: [%{event_id: child_ask.id, source: "parent", from: family.parent.issue_identifier, text: "Add it."}]
             }

      assert {:ok, _json} = Jason.encode(facts)
      assert %{junction: "sub_ticket_ended", sub_tickets: [_one, _two, _three]} = Facts.build(parent, "sub_ticket_ended", token_cap: nil)
      # A ticket with no plan reads as at any other junction.
      assert %{ticket: %{problem: _problem}} = Facts.build(ctx.record, "final_check", token_cap: nil)
    end

    # TP-1605's shape: a parent split into sub-tickets, one of which closed through its own two
    # sub-tickets, which both merged with every check proved.
    test "the tree reaches every ticket under the parent: state, merge and each check's proof, at any depth", ctx do
      n = System.unique_integer([:positive])
      ticket = fn id, phase, parent -> %{repo_key: ctx.repo, issue_id: "#{id}-#{n}", issue_identifier: "#{id}-#{n}", phase: phase, title: id, parent: parent} end
      middle = ticket.("MID", "Done", %{identifier: "ROOT-#{n}"})
      first = ticket.("ONE", "Done", %{identifier: middle.issue_identifier})
      second = ticket.("TWO", "Done", %{identifier: middle.issue_identifier})
      # ROOT's record names TWO as its parent: the records go round, and the walk does not.
      root = ticket.("ROOT", "Waiting on sub-tickets", %{identifier: second.issue_identifier})

      for record <- [root, middle, first, second], do: :ok = RunStore.put_ticket_state(record)
      for record <- [root, middle, first, second], do: {:ok, _plan} = TicketPlan.write(ctx.repo, record.issue_id, plan())

      for {record, pr} <- [{first, 1615}, {second, 1616}] do
        url = "https://github.com/acme/app/pull/#{pr}-#{n}"
        :ok = SymphonyElixir.TicketPullRequest.put(ctx.repo, record.issue_id, %{pr_url: url})
        :ok = SymphonyElixir.TicketPullRequest.mark_finished(ctx.repo, url, "merged")
      end

      {:ok, by_test} = SymphonyElixir.TicketChecks.prove(ctx.repo, first.issue_id, %{check_id: "c1", by: "test", test: "test/slot_test.exs"})
      {:ok, by_ci} = SymphonyElixir.TicketChecks.prove(ctx.repo, second.issue_id, %{check_id: "c1", by: "qa", details: "backend-ci passed."})
      details = "The final check passed on its sub-tickets #{first.issue_identifier}, #{second.issue_identifier}, which ended Done."
      {:ok, by_subs} = SymphonyElixir.TicketChecks.prove(ctx.repo, middle.issue_id, %{check_id: "c1", by: "sub_tickets", details: details})

      facts = Facts.build(TicketState.normalize(root), "final_check", token_cap: nil)
      statement = "The list is filtered."
      check = &Map.merge(%{id: "c1", kind: "outcome", statement: statement, type: "test", state: "proved"}, %{proved_by: &1})

      assert [mid] = facts.sub_tickets
      assert %{identifier: _, state: "Done", pull_request: "none", notes: [], asks: []} = mid
      assert mid.checks == [check.(%{by: "sub_tickets", details: details, event_id: by_subs.id})]

      assert [one, two] = mid.sub_tickets

      assert one == %{
               identifier: first.issue_identifier,
               title: "ONE",
               phase: "Done",
               state: "Done",
               pull_request: "merged",
               plan: "Two sub-tickets: the API, then the list.",
               checks: [check.(%{by: "test", test: "test/slot_test.exs", event_id: by_test.id})]
             }

      assert %{
               identifier: _,
               pull_request: "merged",
               checks: [%{state: "proved", proved_by: %{by: "qa", details: "backend-ci passed.", event_id: by_ci_id}}]
             } = two

      assert by_ci_id == by_ci.id
      refute Map.has_key?(two, :asks)
      # ROOT is already on the path: it is listed under TWO, and not entered again.
      assert [%{identifier: root_identifier} = again] = two.sub_tickets
      assert root_identifier == root.issue_identifier
      refute Map.has_key?(again, :sub_tickets)
      assert {:ok, _json} = Jason.encode(facts)
    end
  end

  describe "a groomed ticket at the other junctions" do
    setup ctx do
      checks = [
        %{id: "c1", kind: "outcome", statement: "The button signs in.", type: "test", proof: "test"},
        %{
          id: "c2",
          kind: "qa",
          statement: "The login works.",
          proof: "qa",
          state: "Signed out",
          action: "Click Login",
          expect: "The home screen",
          setting: %{source: "live", page: "Login", window: %{width: 1440, height: 900}, appearance: "dark"},
          walked_on: [%{path: "priv/qa_seed/symphony/seed.json", holds: "present"}]
        },
        %{id: "c3", kind: "outcome", statement: "The export matches.", proof: "test"}
      ]

      plan = %{shape: "single", layers: ["screen"], summary: "s", text: "t", checks: checks, size: %{tokens: 1, runs: 1}}
      plan = Map.merge(plan, %{reason: "Grooming", by: "grooming"})
      {:ok, _ask} = TicketPlan.record_ask(ctx.repo, ctx.issue_id, "Make the login button work.")
      {:ok, _plan} = TicketPlan.write(ctx.repo, ctx.issue_id, plan)
      :ok
    end

    test "the ticket is read through its ask and its checks, never its description", ctx do
      {:ok, proof} = SymphonyElixir.TicketChecks.prove(ctx.repo, ctx.issue_id, %{check_id: "c1", by: "test", test: "login_test › signs in"})
      {:ok, _waived} = SymphonyElixir.TicketChecks.waive(ctx.repo, ctx.issue_id, "c3", "No export exists to attach.", by: :person)
      {:ok, note} = TicketEvents.record(ctx.repo, ctx.issue_id, "note", %{text: "c3 cannot be proved: there is no export."}, actor: {:agent, "run-1", "implementation"}, run_id: "run-1")
      {:ok, _own} = TicketEvents.record(ctx.repo, ctx.issue_id, "note", %{text: "Symphony's own note.", status: true})

      facts = Facts.build(ctx.record, "after_coding", token_cap: nil)

      assert %{problem: "Make the login button work.", acceptance: "[c1] The button signs in.", walkthrough: walkthrough} = facts.ticket
      assert walkthrough =~ "[c2] The login works.\nState: Signed out\nAction: Click Login\nExpect: The home screen"
      assert facts.ticket.proved_steps == [%{step: 1, test: "login_test › signs in", event_id: proof.id}]
      assert facts.ticket.decisions == [%{title: "Scope", answer: "Only the button."}]

      assert facts.checks == [
               %{
                 id: "c1",
                 kind: "outcome",
                 statement: "The button signs in.",
                 type: "test",
                 state: "proved",
                 proved_by: %{by: "test", test: "login_test › signs in", event_id: proof.id}
               },
               # A turn that writes the checks again sees how the QA check is walked, where and on what state.
               %{
                 id: "c2",
                 kind: "qa",
                 type: "qa_step",
                 statement: "The login works.",
                 state: "open",
                 needs: "Signed out",
                 action: "Click Login",
                 expect: "The home screen",
                 setting: %{source: "live", page: "Login", window: %{width: 1440, height: 900}, appearance: "dark"},
                 walked_on: [%{path: "priv/qa_seed/symphony/seed.json", holds: "present"}]
               },
               %{id: "c3", kind: "outcome", statement: "The export matches.", type: "test", state: "waived", waived: "No export exists to attach."}
             ]

      assert [%{event_id: id, run_id: "run-1", text: "c3 cannot be proved: there is no export."}] = facts.check_notes
      assert id == note.id
      assert facts.waive =~ "waive it"
      assert facts.waive =~ "only the person can waive it"
      refute Map.has_key?(facts, :open_checks)

      # Before the merge, a check that is still open is said plainly; with none open, nothing is.
      assert %{open_checks: %{rule: rule, checks: open}} = Facts.build(ctx.record, "before_merge", token_cap: nil)
      assert rule =~ "still open, and the pull request merges next"
      assert open == [%{id: "c2", kind: "qa", statement: "The login works.", type: "qa_step"}]
      {:ok, _proved} = SymphonyElixir.TicketChecks.prove(ctx.repo, ctx.issue_id, %{check_id: "c2", by: "qa"})
      refute Map.has_key?(Facts.build(ctx.record, "before_merge", token_cap: nil), :open_checks)

      # A check whose proof Symphony found not to hold is open again, with why.
      fault = %{reason: "skipped", text: "skipped: its run skipped 2 test(s)."}
      {:ok, _reopened} = SymphonyElixir.TicketChecks.reopen(ctx.repo, ctx.issue_id, "c1", fault)
      assert [%{id: "c1", state: "open", reopened: ^fault} = reopened | _rest] = Facts.build(ctx.record, "after_coding", token_cap: nil).checks
      refute Map.has_key?(reopened, :proved_by)
    end

    test "the items recorded for later runs, with where each stands, so a turn never records one again", ctx do
      refute Map.has_key?(Facts.build(ctx.record, "after_coding", token_cap: nil), :items)
      {:ok, _events} = SymphonyElixir.TicketItems.record(ctx.repo, ctx.issue_id, [%{run_kind: "code_review", text: "Read the mapping."}, %{run_kind: "qa", text: "Walk it."}], "after_coding")
      {:ok, _answer} = TicketEvents.record(ctx.repo, ctx.issue_id, "item.answered", %{item_id: "i1", answer: "It holds.", evidence: "mix.exs:8"}, actor: {:agent, "run-1", "code_review"})

      assert [%{id: "i1", run_kind: "code_review", state: :answered, answer: "It holds."}, %{id: "i2", state: :open} = open] =
               Facts.build(ctx.record, "after_rework", token_cap: nil).items

      refute Map.has_key?(open, :answer)
    end

    test "every document names the hosts the runs reach, the ones the repository's manifest names among them", ctx do
      {:ok, map} = SymphonyElixir.RepoManifest.parse("version: 7\nstatus: empty\ntoolchain:\n  network: [data.example.gov]\n")

      for junction <- [nil, "grooming", "message", "final_check", "after_coding", "during_run"] do
        assert %{hosts: ["data.example.gov"], internet_access: "strict", always: "the model's API" <> _rest} =
                 Facts.build(ctx.record, junction, token_cap: nil, records: [], map: map).reachable_hosts
      end

      assert Facts.build(ctx.record, "after_coding", token_cap: nil, map: nil).reachable_hosts.hosts == []
    end

    test "every document names the protected paths, and the ones the person allowed this ticket to change", ctx do
      ticket = {:ticket, ctx.repo, ctx.issue_id}

      request = %{
        title: "Change the CI workflow",
        question: "May this ticket change it?",
        why: "The job seeds the data.",
        if_unanswered: "It waits.",
        recommendation_reason: "No other way.",
        options: [%{label: "Allow it", effect: "The run changes it.", recommended: true, unlocks: [".github/workflows/ci.yml"]}, %{label: "Leave it", effect: "Nothing changes."}]
      }

      {:ok, question} = SymphonyElixir.Questions.ask(ticket, request)
      junctions = [nil, "grooming", "message", "final_check", "after_coding", "during_run"]
      read = fn -> for junction <- junctions, uniq: true, do: Facts.build(ctx.record, junction, token_cap: nil, records: []).protected_paths end

      assert [%{paths: paths, unlocked: []}] = read.()
      assert ".github" in paths and "WORKFLOW.md" in paths

      {:ok, _answered} = SymphonyElixir.Questions.answer(ticket, question.id, "1")
      assert [%{paths: ^paths, unlocked: [".github/workflows/ci.yml"]}] = read.()
    end

    test "a ticket with no plan holds none of it", ctx do
      ungroomed = %{ctx.record | issue_id: ctx.issue_id <> "-plain"}
      :ok = RunStore.put_ticket_state(ungroomed)
      facts = Facts.build(ungroomed, "after_coding", token_cap: nil)
      assert facts.ticket.problem == "The login button does nothing."
      refute Map.has_key?(facts, :checks)
      refute Map.has_key?(facts, :waive)
      refute Map.has_key?(Facts.build(ungroomed, "before_merge", token_cap: nil), :open_checks)
    end

    test "at message the document is the conversation's, and a ticket with no plan reads as at any other junction", ctx do
      assert %{conversation: [%{kind: "ask", text: "Make the login button work."}], plan: %{summary: "s"}, ticket: ticket} = Facts.build(ctx.record, "message", token_cap: nil, records: [])
      refute Map.has_key?(ticket, :parent)
      assert %{ticket: %{parent: "FACT-1"}} = Facts.build(Map.put(ctx.record, :parent, %{identifier: "FACT-1"}), "child_message", token_cap: nil, records: [])

      ungroomed = %{ctx.record | issue_id: ctx.issue_id <> "-plain"}
      assert %{ticket: %{problem: _problem}} = Facts.build(ungroomed, "message", token_cap: nil)
    end
  end
end
