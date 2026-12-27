defmodule SymphonyElixir.Conductor.MessageTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Conductor, Messages, Pauses, Questions, TicketChecks, TicketEvents, TicketJourney}
  alias SymphonyElixir.Conductor.{Answer, Facts, Grooming, Message, Steer}
  alias SymphonyElixir.Config.{Cache, Schema}
  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.RemoteRuns.{Control, Dispatcher}
  alias SymphonyElixir.{SubIssueWait, TicketPlan, TicketRecord, TicketState}

  @on %Schema.Conductor{enabled: true}

  setup do
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    n = System.unique_integer([:positive])
    record = ticket!("MSG-#{n}", "msg-#{n}", %{phase: "In Progress"})
    plan!(record.issue_id)
    %{record: record, issue_id: record.issue_id, n: n}
  end

  defp ticket!(identifier, issue_id, attrs) do
    record = Map.merge(%{repo_key: "default", issue_id: issue_id, issue_identifier: identifier, phase: "Todo", title: "Filters"}, attrs)
    :ok = RunStore.put_ticket_state(record)
    record
  end

  defp plan(attrs) do
    Map.merge(
      %{
        shape: "single",
        layers: ["engine"],
        summary: "The list keeps its filter.",
        text: "Approach: store the filter.",
        checks: [%{id: "c1", kind: "evidence", statement: "The filter survives a reload.", proof: "test"}],
        size: %{tokens: 1, runs: 1},
        reason: "Grooming",
        by: "grooming"
      },
      attrs
    )
  end

  defp plan!(issue_id, attrs \\ %{}) do
    {:ok, _asked} = TicketPlan.record_ask("default", issue_id, "Keep my filter.")
    {:ok, _event} = TicketPlan.write("default", issue_id, plan(attrs))
  end

  defp say!(issue_id, text \\ "Use the store the sort order uses.") do
    {:ok, message} = Messages.send_message("default", issue_id, text)
    message
  end

  defp answered_plan(attrs \\ %{}) do
    Map.merge(
      %{
        "reason" => "The person also wants the search text kept.",
        "shape" => "single",
        "layers" => ["engine"],
        "summary" => "The list keeps its filter and its search text.",
        "text" => "Approach: store both.",
        "checks" => [
          %{"id" => "c1", "kind" => "outcome", "statement" => "The filter survives a reload.", "type" => "test"},
          %{"kind" => "outcome", "statement" => "The search text survives a reload.", "type" => "test"}
        ],
        "size" => %{"tokens" => 2, "runs" => 2}
      },
      attrs
    )
  end

  defp reply(attrs \\ %{}), do: {:ok, [Jason.encode!(Map.merge(%{"update" => "I read it as a hint and passed it on."}, attrs))], 900}

  # Each junction's turn answers what the test scripts for it, and reports its prompt.
  defp turns(replies) do
    test = self()

    fn plan, _issue, _run_id, prompt ->
      send(test, {:turn, plan.junction, prompt})
      Map.fetch!(replies, plan.junction)
    end
  end

  defp opts(replies, more \\ []), do: Keyword.merge([settings: @on, turn: turns(replies), start: fn task -> task.() end, running: fn _id -> nil end], more)

  # What the ticket is owed is run now, as the orchestrator's task does.
  defp answer(record, _message, opts), do: with(_left <- Message.tend(record.issue_id, opts), do: :ok)

  # The records of the ticket's sub-tickets.
  defp sub_tickets(ctx), do: for(%{parent: %{identifier: parent}} = record when parent == ctx.record.issue_identifier <- RunStore.list_all_ticket_states(), do: record)

  defp status_notes(issue_id), do: for(%{type: "note", payload: %{status: true, text: text}} <- Facts.events(issue_id), do: text)

  defp events(issue_id, type), do: issue_id |> Facts.events() |> Enum.filter(&(&1.type == type))

  defp conductor_on! do
    path = Workflow.symphony_file_path()
    File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n  watch:\n    enabled: true\n")
    Cache.clear()
  end

  describe "whose a message is" do
    test "the Conductor's on a groomed ticket with the junction on, a run's otherwise", ctx do
      assert Message.due?(ctx.issue_id, settings: @on)
      refute Message.due?(ctx.issue_id, settings: %Schema.Conductor{enabled: false})
      refute Message.due?(ctx.issue_id, settings: %{@on | junctions: ["after_coding"]})
      refute Message.due?(ctx.issue_id)
      refute Message.due?(nil)

      # A ticket that ran without a plan keeps the old rule: its next run is given the message.
      ungroomed = ticket!("MSG-U#{ctx.n}", "msg-u-#{ctx.n}", %{})
      {:ok, _run} = TicketEvents.record("default", ungroomed.issue_id, "run.started", %{run_id: "run-u", run_kind: "implementation"}, run_id: "run-u")
      refute Message.due?(ungroomed.issue_id, settings: @on)

      message = say!(ungroomed.issue_id)
      assert Message.start(ungroomed, message, opts(%{})) == :ok
      refute_received {:turn, _junction, _prompt}
      assert [%{payload: %{run_kind: "implementation"}}] = events(ungroomed.issue_id, "run.started")
    end

    test "a run is given a groomed ticket's message only while the Conductor does not answer it", ctx do
      say!(ctx.issue_id, "Mind the empty list.")
      run_id = "run-#{ctx.n}"

      prompt = Messages.prepend_unread("The prompt.", "default", ctx.issue_id, run_id)
      assert prompt =~ "## Messages from the person"
      assert [_read] = events(ctx.issue_id, "message.read")

      later = say!(ctx.issue_id, "And the long list.")
      conductor_on!()
      assert Messages.prepend_unread("The prompt.", "default", ctx.issue_id, "run-b-#{ctx.n}") == "The prompt."
      assert [_only] = events(ctx.issue_id, "message.read")
      assert Messages.read_event(later, Facts.events(ctx.issue_id)) == nil
    end
  end

  describe "a turn that owes nothing" do
    test "a failed turn of another junction counts nothing", ctx do
      before = Facts.events(ctx.issue_id)
      assert Message.unanswered(%{junction: "child_message", issue_id: ctx.issue_id}, nil, "the turn failed") == :ok
      assert Facts.events(ctx.issue_id) == before
    end
  end

  describe "the message turn" do
    test "starts at once and replies under the message, with the conversation in its facts", ctx do
      earlier = say!(ctx.issue_id, "Is it started?")
      {:ok, _reply} = TicketEvents.record("default", ctx.issue_id, "conductor.update", %{junction: "message", text: "Yes."}, parent: earlier.id)
      {:ok, _started} = TicketEvents.record("default", ctx.issue_id, "run.started", %{run_id: "run-1", run_kind: "implementation"}, run_id: "run-1")
      {:ok, _ended} = TicketEvents.record("default", ctx.issue_id, "run.ended", %{run_id: "run-1", run_kind: "implementation", exit: "normal", tokens: 5_000}, run_id: "run-1")
      message = say!(ctx.issue_id)

      assert Message.start(ctx.record, message, opts(%{"message" => reply(%{"blocks" => [%{"type" => "budget"}]})})) == :ok

      assert_received {:turn, "message", prompt}
      assert prompt =~ "you are the medium between the person and the runs"
      assert prompt =~ "a person sent a message on the ticket; you answer it"
      facts = prompt |> String.split("carries that event's id):\n\n") |> List.last() |> Jason.decode!()
      assert facts["message"] == %{"event_id" => message.id, "by" => "the Director", "text" => "Use the store the sort order uses."}
      refute Map.has_key?(facts, "rules")

      assert [%{"kind" => "ask", "source" => "linear", "text" => "Keep my filter."}, %{"kind" => "message", "reply" => %{"text" => "Yes."}}] =
               facts["conversation"]

      assert %{"summary" => "The list keeps its filter."} = facts["plan"]
      assert [%{"id" => "c1", "state" => "open"}] = facts["checks"]
      assert facts["sub_tickets"] == []

      text = "I read it as a hint and passed it on."

      assert [_earlier, %{parent: parent, payload: payload}] = events(ctx.issue_id, "conductor.update")
      assert %{junction: "message", text: ^text, blocks: [%{type: "budget", tokens_used: 5_000}]} = payload

      assert parent == message.id
      assert [_run, %{payload: %{run_kind: "conductor", exit: "answered"}}] = events(ctx.issue_id, "run.ended")
      assert length(TicketPlan.versions(ctx.issue_id)) == 1
      assert events(ctx.issue_id, "message.read") == []
    end

    test "a message that changes the ask records the new plan, then the message as an ask", ctx do
      {:ok, _proof} = TicketChecks.prove("default", ctx.issue_id, %{check_id: "c1", by: "test", test: "list_test › keeps the filter"})
      message = say!(ctx.issue_id, "Keep the search text too.")
      answer = reply(%{"ask" => true, "plan" => answered_plan()})

      assert answer(ctx.record, message, opts(%{"message" => answer})) == :ok

      assert [_first, %{version: 2, by: "recalibration", reason: "The person also wants the search text kept.", shape: "single"} = plan] = TicketPlan.versions(ctx.issue_id)
      refute Map.has_key?(plan, :sub_tickets)
      assert [%{id: "c1", state: :proved}, %{id: "c2", state: :open}] = TicketChecks.list(ctx.issue_id)
      assert [_linear, %{source: "message", from: from, text: "Keep the search text too."}] = TicketPlan.ask(ctx.issue_id)
      assert from == message.id
      assert [%{parent: ^from}] = events(ctx.issue_id, "conductor.update")
    end

    # MA-21: a person asked for a groomed ticket to be split. Its six `add`s had no `reason`, all six
    # were left out, and the ticket was moved to wait on sub-tickets it did not have, then to Done.
    test "a message that asks for a split creates every sub-ticket and has the ticket wait on them; an answer with one it can't read goes back whole", ctx do
      parts = ["The tokens", "The charts", "The map"]
      add = fn title, extra -> Map.merge(%{"op" => "add", "title" => title, "ask" => "Build #{title}.", "key" => title}, extra) end
      chained = parts |> Enum.with_index() |> Enum.map(fn {title, n} -> add.(title, if(n == 0, do: %{}, else: %{"after" => [Enum.at(parts, n - 1)]})) end)

      answer = fn tree ->
        reply(%{"plan" => answered_plan(%{"shape" => "split"}), "tree" => tree, "move" => %{"stage" => "Waiting on sub-tickets", "reason" => "It is split."}, "update" => "I split it in three."})
      end

      {:ok, answers} = Agent.start_link(fn -> [answer.(chained), answer.(Enum.map(chained, &Map.put(&1, "reason", "One part.")))] end)
      test = self()

      turn = fn _plan, _issue, _run_id, prompt ->
        # What the ticket holds while the Conductor answers again: nothing of the refused answer.
        phase = RunStore.get_ticket_state(ctx.issue_id).phase
        send(test, {:asked, prompt, TicketPlan.current(ctx.issue_id).shape, sub_tickets(ctx), phase})
        Agent.get_and_update(answers, fn [reply | rest] -> {reply, rest} end)
      end

      message = say!(ctx.issue_id, "Split this ticket in three.")
      capture_log(fn -> assert answer(ctx.record, message, opts(%{}, turn: turn, creation: [linear: :later])) == :ok end)

      assert_received {:asked, first, "single", [], "In Progress"}
      assert first =~ "To split a ticket that has no sub-tickets"
      assert_received {:asked, second, "single", [], "In Progress"}
      for n <- 1..3, do: assert(second =~ "`tree[#{n}]`: it needs a `reason`, a non-blank string")

      created = Enum.sort_by(sub_tickets(ctx), & &1.created_at, DateTime)
      assert [tokens, charts, map] = Enum.map(created, & &1.issue_identifier)

      assert %{shape: "split", sub_tickets: [first, second, third]} = TicketPlan.current(ctx.issue_id)
      assert %{title: "The tokens", identifier: ^tokens} = first
      assert %{identifier: ^charts, after: ["The tokens"]} = second
      assert %{identifier: ^map, after: ["The charts"]} = third

      assert Enum.map(sub_tickets(ctx), & &1.phase) == ["Todo", "Todo", "Todo"]
      assert RunStore.get_ticket_state(ctx.issue_id).phase == "Waiting on sub-tickets"
      assert [%{payload: %{text: "I split it in three."}}] = events(ctx.issue_id, "conductor.update")

      # It waits on them: nothing closes it while they are open.
      {:ok, waiting} = TicketRecord.fetch(ctx.issue_id)
      refute SubIssueWait.close?(waiting, ["done", "canceled"], Config.settings!())
    end

    # MA-17: a message changed the ask of a groomed split nobody had filed yet. The Conductor wrote its
    # two sub-tickets again; the old two stayed beside them, and all four were filed.
    test "a message that changes a split not filed yet files the sub-tickets as the answer writes them, once each", ctx do
      old = [%{key: "s1", title: "Sign-in", ask: "Build sign-in.", after: []}, %{key: "s2", title: "Drafts", ask: "Build drafts and auto-publish.", after: ["s1"]}]
      add = fn key, title, ask, waits -> %{"op" => "add", "key" => key, "title" => title, "ask" => ask, "after" => waits, "reason" => "Auto-publish is dropped."} end

      for {suffix, [first, second], plan} <- [
            {"same", ["s1", "s2"], answered_plan(%{"shape" => "split"})},
            {"other", ["signin", "drafts"], answered_plan(%{"shape" => "split"})},
            {"tree", ["s1", "s2"], nil}
          ] do
        ticket = ticket!("MSG-#{suffix}-#{ctx.n}", "msg-#{suffix}-#{ctx.n}", %{})
        plan!(ticket.issue_id, %{shape: "split", sub_tickets: old})
        message = say!(ticket.issue_id, "Auto-publish is dropped.")
        tree = [add.(first, "Sign-in", "Build sign-in.", []), add.(second, "Drafts", "Build drafts only.", [first])]
        answer = reply(%{"ask" => plan != nil, "plan" => plan, "tree" => tree})

        assert answer(ticket, message, opts(%{"message" => answer}, creation: [linear: :later])) == :ok

        # The turn is told what is filed, and reads the asks it may write again.
        assert_received {:turn, "message", prompt}
        assert [%{"key" => "s1", "filed" => false, "ask" => "Build sign-in."}, %{"key" => "s2", "filed" => false}] = facts_of(prompt)["plan"]["sub_tickets"]

        filed = sub_tickets(%{record: ticket})
        assert filed |> Enum.map(&List.last(TicketPlan.ask(&1.issue_id)).text) |> Enum.sort() == ["Build drafts only.", "Build sign-in."]
        assert %{shape: "split", sub_tickets: written} = TicketPlan.current(ticket.issue_id)
        assert [%{identifier: sign_in}, %{identifier: drafts}] = written
        assert Enum.sort([sign_in, drafts]) == filed |> Enum.map(& &1.issue_identifier) |> Enum.sort()
        assert [%{filed: true, identifier: ^sign_in}, _second] = Facts.build(ticket, "message", token_cap: nil).plan.sub_tickets
        refute Enum.any?(status_notes(ticket.issue_id), &(&1 =~ "refused"))
        if plan, do: assert(RunStore.get_ticket_state(ticket.issue_id).phase == "Waiting on sub-tickets")
      end
    end

    test "a split that names no sub-ticket goes back, and one on a ticket in Backlog waits for its dispatch", ctx do
      :ok = RunStore.update_ticket_state(ctx.issue_id, %{phase: "Backlog"})
      add = %{"op" => "add", "title" => "The tokens", "ask" => "Build them.", "reason" => "One part."}
      answers = for tree <- [[], [add]], do: reply(%{"plan" => answered_plan(%{"shape" => "split"}), "tree" => tree})
      {:ok, answers} = Agent.start_link(fn -> answers end)
      test = self()

      turn = fn _plan, _issue, _run_id, prompt ->
        send(test, {:asked, prompt})
        Agent.get_and_update(answers, fn [reply | rest] -> {reply, rest} end)
      end

      message = say!(ctx.issue_id, "Split this ticket.")
      capture_log(fn -> assert answer(ctx.record, message, opts(%{}, turn: turn, creation: [linear: :later])) == :ok end)

      assert_received {:asked, _first}
      assert_received {:asked, second}
      assert second =~ "`plan.shape` is `split`, but the answer creates no sub-ticket"
      assert %{shape: "split", sub_tickets: [%{title: "The tokens"}]} = TicketPlan.current(ctx.issue_id)
      assert sub_tickets(ctx) == []
      assert RunStore.get_ticket_state(ctx.issue_id).phase == "Backlog"
      assert Grooming.split_due?("implementation", Facts.events(ctx.issue_id))
    end

    test "a split that stops half way is said, does not leave the ticket waiting on part of it, and is taken up again", ctx do
      tree = for title <- ["The tokens", "The charts"], do: %{"op" => "add", "title" => title, "ask" => "Build it.", "repo" => if(title == "The charts", do: "nowhere"), "reason" => "One part."}
      answer = reply(%{"plan" => answered_plan(%{"shape" => "split"}), "tree" => tree, "move" => %{"stage" => "Waiting on sub-tickets", "reason" => "It is split."}})
      message = say!(ctx.issue_id, "Split this ticket.")

      capture_log(fn -> assert answer(ctx.record, message, opts(%{"message" => answer}, creation: [linear: :later])) == :ok end)

      assert [%{title: "The tokens"}] = sub_tickets(ctx)
      assert RunStore.get_ticket_state(ctx.issue_id).phase == "In Progress"
      assert [%{payload: %{text: text}}] = events(ctx.issue_id, "conductor.update")
      assert text =~ "Symphony did not carry out: the split into sub-tickets (sub-ticket s2 could not be created:"
      assert Enum.any?(status_notes(ctx.issue_id), &(&1 =~ "sub-tickets that don't all exist yet, so it can't move to Waiting on sub-tickets"))
      # The ticket's next dispatch carries the split on, and starts no run.
      assert Grooming.split_due?("implementation", Facts.events(ctx.issue_id))
    end

    test "a message as long as TP-1597's new ask (5,296 characters) reaches the turn whole and becomes the ask word for word (TP-1621)", ctx do
      long = String.slice(String.duplicate("Keep the search text and the sort order too. ", 200), 0, 5_296)
      assert String.length(long) == 5_296
      message = say!(ctx.issue_id, long)

      assert answer(ctx.record, message, opts(%{"message" => reply(%{"ask" => true, "plan" => answered_plan()})})) == :ok

      assert_received {:turn, "message", prompt}
      assert facts_of(prompt)["message"]["text"] == long
      assert [_linear, %{source: "message", text: ^long}] = TicketPlan.ask(ctx.issue_id)
    end

    test "a plan the ledger refuses is said in plain words, and nothing is written", ctx do
      turn = %{issue_id: ctx.issue_id, repo_key: "default", junction: "message", message: %{event: say!(ctx.issue_id)}}
      refused = Message.write_plan(turn, issue(ctx.record), %{plan: %{summary: "No checks."}, ask: true}, "run-x")
      assert {:error, "its plan could not be recorded: " <> _why} = refused
      assert length(TicketPlan.ask(ctx.issue_id)) == 1
    end

    test "a plan written again keeps each kept QA check's setting and walked-on state; a new QA check must give them (TP-1673)", ctx do
      record = ticket!("MSG-QA-#{ctx.n}", "msg-qa-#{ctx.n}", %{phase: "In Progress"})

      setting = %{
        source: "fixture",
        fixture: "macos/Tests/Fixtures/director-app",
        page: %{view: "tickets"},
        window: %{width: 2560, height: 1440},
        appearance: "dark"
      }

      walked_on = [%{path: "macos/Tests/Fixtures/director-app", holds: "present"}]
      qa = %{id: "c2", kind: "qa", statement: "The list is filtered.", proof: "qa", action: "Reload", expect: "Filtered", setting: setting, walked_on: walked_on}
      plan!(record.issue_id, %{checks: [%{id: "c1", kind: "outcome", statement: "The filter survives a reload.", proof: "test"}, qa]})

      kept = %{"id" => "c2", "kind" => "evidence", "statement" => "The list is filtered.", "type" => "qa_step", "action" => "Reload", "expect" => "Still filtered"}
      outcome = %{"id" => "c1", "kind" => "outcome", "statement" => "The filter survives a reload.", "type" => "test"}
      turn = %{issue_id: record.issue_id, repo_key: "default", junction: "message", message: %{event: say!(record.issue_id)}}

      kept_plan = answered_plan(%{"checks" => [outcome, kept]})
      {:ok, answer} = Answer.parse(Jason.encode!(%{"update" => "Kept.", "plan" => kept_plan}), plan: true)
      assert Message.write_plan(turn, issue(record), answer, "run-qa") == :ok

      assert [_c1, %{id: "c2", expect: "Still filtered", setting: ^setting, walked_on: ^walked_on}] =
               TicketPlan.current(record.issue_id).checks

      new = Map.delete(kept, "id")
      # Named by its id alone, with the same statement, it keeps how it is walked too.
      named = Map.drop(kept, ["action", "expect"])
      named_plan = answered_plan(%{"checks" => [outcome, named]})
      {:ok, answer} = Answer.parse(Jason.encode!(%{"update" => "Kept.", "plan" => named_plan}), plan: true)
      assert Message.write_plan(turn, issue(record), answer, "run-qa-1b") == :ok
      assert [_outcome, kept_whole] = TicketPlan.current(record.issue_id).checks
      assert %{id: "c2", action: "Reload", expect: "Still filtered", setting: ^setting} = kept_whole

      # Each kept by its id and its type alone, the plan is the same.
      bare = answered_plan(%{"checks" => [%{"id" => "c1", "type" => "test"}, %{"id" => "c2", "type" => "qa_step"}]})
      {:ok, answer} = Answer.parse(Jason.encode!(%{"update" => "Kept.", "plan" => bare}), plan: true)
      before = TicketPlan.current(record.issue_id).checks
      assert Message.write_plan(turn, issue(record), answer, "run-qa-1c") == :ok
      assert TicketPlan.current(record.issue_id).checks == before

      assert {:error, refused} = Answer.parse(Jason.encode!(%{"update" => "Added.", "plan" => answered_plan(%{"checks" => [outcome, kept, new]})}), plan: true)
      assert refused =~ "`plan.checks[3].setting` is missing" and refused =~ "`plan.checks[3].walked_on` is missing"

      # An id the plan does not hold is a new check's, which Symphony names.
      unknown = answered_plan(%{"checks" => [outcome, Map.put(kept, "id", "c9")]})
      {:ok, answer} = Answer.parse(Jason.encode!(%{"update" => "Added.", "plan" => unknown}), plan: true)

      assert Message.write_plan(turn, issue(record), answer, "run-qa-2") ==
               {:error,
                "its plan was refused: QA check c3 has no setting (its `source`, its `place` (of a client that lists `places`), its `window` and `appearance`); QA check c3 has no walked_on (each seed or fixture `path` and what it `holds`)"}
    end

    test "a plan written again on a repository with a map names its parts, as Grooming's does; a version that leaves them out keeps them", ctx do
      clone = Path.join(System.tmp_dir!(), "msg-map-#{ctx.n}")
      File.mkdir_p!(Path.join(clone, ".symphony"))
      File.cp!(".symphony/manifest.yml", Path.join([clone, ".symphony", "manifest.yml"]))
      on_exit(fn -> File.rm_rf!(clone) end)

      for args <- [~w(init -q -b main), ~w(add .), ~w(-c user.name=t -c user.email=t@e commit -q -m map), ~w(update-ref refs/remotes/origin/main HEAD)] do
        {_out, 0} = System.cmd("git", ["-C", clone | args])
      end

      write_workflow_file!(Workflow.workflow_file_path(), workspace_repo: clone, workspace_fetch_before_dispatch: false)
      turn = %{issue_id: ctx.issue_id, repo_key: "default", junction: "message", message: %{event: say!(ctx.issue_id)}}
      written = fn plan, run_id -> Message.write_plan(turn, issue(ctx.record), elem(Answer.parse(Jason.encode!(%{"update" => "Done.", "plan" => plan}), plan: true), 1), run_id) end

      # The stored plan, written before plans named parts, is read as it was; written again, it names them.
      assert written.(answered_plan(), "run-map-1") == {:error, "its plan was refused: the plan names no `parts`: name the parts of the repository's map it touches"}
      assert written.(answered_plan(%{"parts" => ["the-api"]}), "run-map-2") == {:error, "its plan was refused: part the-api is not on the repository's map"}
      assert written.(answered_plan(%{"parts" => ["server"]}), "run-map-3") == :ok
      assert written.(answered_plan(%{"summary" => "Kept."}), "run-map-4") == :ok
      assert %{parts: ["server"], summary: "Kept."} = TicketPlan.current(ctx.issue_id)
    end

    test "a plan with no reason of its own is recorded with Symphony's", ctx do
      message = say!(ctx.issue_id, "Keep the search text too.")
      answer = reply(%{"ask" => true, "plan" => Map.delete(answered_plan(), "reason")})

      assert answer(ctx.record, message, opts(%{"message" => answer})) == :ok
      assert %{version: 2, reason: "A message changed what is asked."} = TicketPlan.current(ctx.issue_id)
    end

    test "a changed ask with no plan, or with a plan Symphony refuses, is an unreadable answer and gets Symphony's reply once", ctx do
      message = say!(ctx.issue_id, "Keep the search text too.")

      log =
        capture_log(fn ->
          assert answer(ctx.record, message, opts(%{"message" => reply(%{"ask" => true})})) == :ok

          twice =
            answered_plan(%{
              "checks" => [
                %{"id" => "c1", "kind" => "outcome", "statement" => "a", "type" => "test"},
                %{"id" => "c1", "kind" => "evidence", "statement" => "b", "type" => "qa_step", "action" => "c", "expect" => "d"}
              ]
            })

          assert answer(ctx.record, message, opts(%{"message" => reply(%{"ask" => true, "plan" => twice})})) == :ok

          # Two tries failed: the message is still owed its turn, and nothing answers it yet.
          assert events(ctx.issue_id, "conductor.update") == []
          assert %{messages: [%{id: owed}]} = Message.owed(ctx.issue_id)
          assert owed == message.id
          assert Message.tend(ctx.issue_id, opts(%{"message" => reply(%{"ask" => true})})) == :done
        end)

      assert log =~ "`ask` is true, so the answer must hold the new `plan`"
      assert log =~ "its plan was refused: check id c1 is used twice"

      assert [first, second] = status_notes(ctx.issue_id)
      assert first == "The Conductor could not answer a message (Symphony refused its answer: `ask` is true, so the answer must hold the new `plan`). Symphony tries again."
      assert second =~ "(its plan was refused: check id c1 is used twice)"
      assert [%{parent: parent, payload: %{junction: "message", text: text}}] = events(ctx.issue_id, "conductor.update")
      assert parent == message.id

      # The reply says in plain words that nothing was done, and what was wrong with the last answer.
      assert text ==
               "Symphony gave up on this message: the Conductor tried 3 times to answer it, and Symphony could use none of its answers. " <>
                 "Nothing was done with it: the plan, the sub-tickets and the runs stay as they were. " <>
                 "What went wrong the last time: Symphony refused its answer: `ask` is true, so the answer must hold the new `plan`. " <>
                 "It stays in the ticket's history. Send it again to have it read."

      refute text =~ "could not read this message"

      assert Message.owed(ctx.issue_id) == %{messages: [], asks: [], children: []}
      assert length(TicketPlan.versions(ctx.issue_id)) == 1
      assert length(TicketPlan.ask(ctx.issue_id)) == 1
      assert [%{payload: %{exit: "unreadable answer: " <> _}}, %{payload: %{exit: "its plan was refused: " <> _}}, _third] = events(ctx.issue_id, "run.ended")
    end

    test "a turn that fails, runs over or crashes is counted on its message, which stays owed", ctx do
      for {turn, why} <- [
            {fn _plan, _issue, _run_id, _prompt -> {:error, :boom, 0} end, "the turn failed"},
            {fn _plan, _issue, _run_id, _prompt -> raise "the harness\nis gone" end, "the turn failed (the harness is gone)"},
            {fn _plan, _issue, _run_id, _prompt -> Process.sleep(:infinity) end, "the turn ran past its time limit"}
          ] do
        message = say!(ctx.issue_id)

        capture_log(fn ->
          assert Conductor.message(issue(ctx.record), message, "default", settings: %{@on | timeout_ms: 50}, turn: turn) == :ok
        end)

        assert List.last(status_notes(ctx.issue_id)) == "The Conductor could not answer a message (#{why}). Symphony tries again."
        assert message.id in Enum.map(Message.owed(ctx.issue_id).messages, & &1.id)
      end

      message = say!(ctx.issue_id)

      log = capture_log(fn -> assert Conductor.message(issue(ctx.record), message, "default", settings: @on, facts: fn -> raise "no facts" end, turn: turns(%{})) == :ok end)
      assert log =~ "Conductor turn failed"
      assert events(ctx.issue_id, "conductor.update") == []
      assert %{run_id: nil, payload: %{text: text}, idempotency: key} = ctx.issue_id |> events("note") |> List.last()
      assert text =~ "(the turn failed (expected a map, got: "
      assert key == "message.try:#{message.id}:1"
    end

    test "a message a run already read, or one written before the plan, is owed as the rule says", ctx do
      early = ticket!("MSG-E#{ctx.n}", "msg-e-#{ctx.n}", %{})
      before = say!(early.issue_id, "Mind the empty list.")
      # With the Conductor off, or Grooming off, a ticket with no plan is owed nothing.
      assert Message.owed(early.issue_id) == %{messages: [], asks: [], children: []}
      no_grooming = %{@on | junctions: @on.junctions -- ["grooming"]}
      assert Message.owed(early.issue_id, settings: no_grooming) == %{messages: [], asks: [], children: []}
      assert Message.plan_written(early.issue_id, opts(%{}, settings: no_grooming)) == :ok
      refute_received {:turn, _junction, _prompt}

      # The plan is written: the message that waited is answered, with no new message to start it.
      plan!(early.issue_id)
      assert [%{id: owed}] = Message.owed(early.issue_id).messages
      assert owed == before.id
      assert Message.owed_tickets(settings: @on) |> Enum.member?(early.issue_id)
      assert Message.owed_tickets() == []
      assert Message.plan_written(early.issue_id, opts(%{"message" => reply()})) == :ok
      assert_received {:turn, "message", _prompt}
      assert [%{parent: parent}] = events(early.issue_id, "conductor.update")
      assert parent == before.id
      assert Message.plan_written(early.issue_id, opts(%{})) == :ok
      assert Message.tend(early.issue_id, opts(%{})) == :done

      # One a run read while the junction was off is that run's.
      read = say!(ctx.issue_id)
      {:ok, _read} = TicketEvents.record("default", ctx.issue_id, "message.read", %{message_id: read.id, run_id: "run-#{ctx.n}"})
      assert Message.owed(ctx.issue_id).messages == []

      # With no orchestrator to take it, starting what is owed is still fine.
      assert Message.start(ctx.record, say!(ctx.issue_id), settings: @on) == :ok
      assert Message.tend("no-such-ticket", settings: @on) == :done
      # With the Conductor off, as the settings file has it here, nothing is owed and nothing starts.
      assert Message.tend(ctx.issue_id) == :done
      assert Message.plan_written(ctx.issue_id) == :ok
    end

    test "nothing runs for a ticket with no plan, and a crash before any plan is only logged", ctx do
      ungroomed = ticket!("MSG-V#{ctx.n}", "msg-v-#{ctx.n}", %{})
      message = say!(ungroomed.issue_id)
      assert Conductor.message(issue(ungroomed), message, "default", settings: @on, turn: turns(%{})) == :ok
      assert events(ungroomed.issue_id, "run.started") == []
    end

    test "information for a run is queued for the working run, or kept as instructions for the next", ctx do
      steer = %{"steer" => %{"message" => "Keep the filter in the view state store.", "when" => "now"}}
      message = say!(ctx.issue_id)

      assert answer(ctx.record, message, opts(%{"message" => reply(steer)})) == :ok
      assert [%{payload: %{junction: "message", text: "Keep the filter in the view state store."}}] = events(ctx.issue_id, "conductor.instructions")

      conductor_on!()
      Steer.create_table()
      test = self()
      working = fn kind -> fn _id -> %{run_id: "run-w-#{kind}-#{ctx.n}", issue_id: ctx.issue_id, run_profile: %{harness: kind}} end end

      Steer.during_turn("run-w-claude-#{ctx.n}", fn ->
        assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(steer)}, running: working.("claude"))) == :ok
        assert_received {:conductor_interrupt, _run_id, _sent_ms}
        send(test, :turned)
      end)

      assert_received :turned
      assert Steer.turn_prompt("run-w-claude-#{ctx.n}", true, fn -> "own" end) =~ "Keep the filter in the view state store."
      assert [%{payload: %{trigger: "message", when: "now"}}] = events(ctx.issue_id, "conductor.steer")

      later = %{"steer" => %{"message" => "And test it.", "when" => "now"}}
      assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(later)}, running: fn _id -> %{run_id: "run-w-codex-#{ctx.n}", issue_id: ctx.issue_id} end)) == :ok
      assert Steer.interrupt("run-w-codex-#{ctx.n}") == :no_turn
      assert Steer.turn_prompt("run-w-codex-#{ctx.n}", false, fn -> "own" end) =~ "And test it."
      assert length(events(ctx.issue_id, "conductor.instructions")) == 1
    end

    test "a plan the turn writes while a coding run works is delivered to that run on its host, with or without a steer", ctx do
      conductor_on!()
      Steer.create_table()
      run_id = "run-coding-#{ctx.n}"
      host_id = "hst_message_#{ctx.n}"
      put_dispatch("default", ctx.issue_id, kind: :implementation, run_id: run_id)
      ticket = %{repo_key: "default", issue_id: ctx.issue_id}
      :ok = RunStore.put_run_spec(run_id, %{run_id: run_id, host_id: host_id, ticket: ticket})
      {:ok, []} = Control.connect(host_id, nil)
      on_exit(fn -> RunStore.delete_run_spec(run_id) end)
      profile = fn kind -> %{harness: "codex", kind: kind} end
      working = fn kind -> fn _id -> %{run_id: run_id, issue_id: ctx.issue_id, run_profile: profile.(kind)} end end
      turn = fn replies, more -> answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => replies}, more)) end

      # The plan alone steers the run: the new version, its checks and a line saying to work from it,
      # recorded as delivered once the host's agent acks it.
      rewrite = reply(%{"plan" => answered_plan()})
      assert turn.(rewrite, running: working.(:implementation)) == :ok
      assert %{version: 2} = TicketPlan.current(ctx.issue_id)
      assert_receive {CommandStream, :command, %{id: first, type: "run.steer", run_id: ^run_id, text: text}}
      assert text =~ "The search text survives a reload."
      assert text =~ "work from this version"
      assert events(ctx.issue_id, "conductor.steer") == []
      assert {:ok, _command} = Control.acknowledge(host_id, first)
      assert [%{payload: %{plan_version: 2, delivered: %{how: "next_turn"}}}] = events(ctx.issue_id, "conductor.steer")
      assert TicketJourney.outdated(ctx.issue_id) == nil

      # A steer the answer carries goes with the plan.
      steer = %{"steer" => %{"message" => "Keep the filter in the view state store.", "when" => "next_turn"}}
      later = answered_plan(%{"summary" => "The list keeps its filter, search text and sort."})
      assert turn.(reply(Map.merge(steer, %{"plan" => later})), running: working.(:rework)) == :ok
      assert_receive {CommandStream, :command, %{id: second, type: "run.steer", text: "Keep the filter in the view state store." <> _plan}}
      assert {:ok, _command} = Control.acknowledge(host_id, second)
      assert [%{payload: %{plan_version: 2}}, %{payload: %{plan_version: 3}}] = events(ctx.issue_id, "conductor.steer")
      assert TicketJourney.outdated(ctx.issue_id) == nil

      # So is the plan written for a new ask from the parent, which no person's message made.
      {:ok, ask} = TicketPlan.record_ask("default", ctx.issue_id, "Keep the sort too.", source: "parent", from: "MSG-P")
      asked = {:ok, [Jason.encode!(%{"plan" => answered_plan(%{"summary" => "The list keeps all of it."}), "update" => nil})], 100}
      assert Message.recalibrate(ctx.issue_id, ask, opts(%{"message" => asked}, running: working.(:rework))) == :ok
      assert_receive {CommandStream, :command, %{id: from_parent, type: "run.steer", text: text}}
      assert text =~ "Plan version 4: The list keeps all of it."
      assert {:ok, _command} = Control.acknowledge(host_id, from_parent)
      assert %{payload: %{plan_version: 4, delivered: %{how: "next_turn"}}} = List.last(events(ctx.issue_id, "conductor.steer"))
      assert TicketJourney.outdated(ctx.issue_id) == nil

      # The host's agent declines the next one (its runner is gone): recorded undelivered with the
      # agent's reason, said on the ticket, and the plan is a rewrite of the code.
      assert turn.(rewrite, running: working.(:implementation)) == :ok
      assert_receive {CommandStream, :command, %{id: third, type: "run.steer"} = command}
      refute Map.has_key?(command, :steer)
      assert {:ok, _command} = Control.decline(host_id, third, "the run's sandbox is stopped")
      assert [_first, _second, _from_parent, %{payload: declined}] = events(ctx.issue_id, "conductor.steer")
      assert %{plan_version: _version, undelivered: "the run's sandbox is stopped"} = declined
      refute Map.has_key?(declined, :delivered)
      assert Enum.any?(status_notes(ctx.issue_id), &(&1 =~ "`steer` was not delivered: the run's sandbox is stopped"))
      assert TicketJourney.outdated(ctx.issue_id) == :rewritten

      # One still pending when the run ends is recorded undelivered as it ends.
      assert turn.(rewrite, running: working.(:implementation)) == :ok
      assert_receive {CommandStream, :command, %{type: "run.steer"}}
      assert :ok = Dispatcher.finish(run_id)
      assert %{payload: %{undelivered: "the run ended before its runner took it"}} = List.last(events(ctx.issue_id, "conductor.steer"))
      assert Enum.any?(status_notes(ctx.issue_id), &(&1 =~ "`steer` was not delivered: the run ended before its runner took it"))
      assert TicketJourney.outdated(ctx.issue_id) == :rewritten

      # The run ended on its host: the steer is refused, the ticket says so, and the plan is a
      # rewrite of the code.
      assert turn.(rewrite, running: working.(:implementation)) == :ok
      refute_receive {CommandStream, :command, _command}
      assert length(events(ctx.issue_id, "conductor.steer")) == 5
      assert Enum.any?(status_notes(ctx.issue_id), &(&1 =~ "`steer` was not delivered: run #{run_id} has ended on its host"))
      assert TicketJourney.outdated(ctx.issue_id) == :rewritten

      # A run that writes no code gets no plan, and neither does a ticket with no run.
      assert turn.(rewrite, running: working.(:code_review)) == :ok
      assert turn.(rewrite, []) == :ok
      assert Steer.turn_prompt(run_id, false, fn -> "own" end) == "own"
      assert length(events(ctx.issue_id, "conductor.steer")) == 5
    end

    test "a stop ends the working run and says why; one that stops nothing is only logged", ctx do
      stop = %{"stop" => %{"reason" => "The person no longer wants the filter stored."}}
      test = self()
      stopped = fn name -> send(test, {:stopped, name}) && {:ok, %{stopped: true}} end

      assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(stop)}, stop: stopped)) == :ok
      identifier = ctx.record.issue_identifier
      assert_received {:stopped, ^identifier}

      assert [%{payload: %{action: "stopped", reason: "The person no longer wants the filter stored.", by: ^identifier, target: ^identifier}}] =
               events(ctx.issue_id, "conductor.intervention")

      assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(stop)}, stop: fn _name -> {:ok, %{stopped: false}} end)) == :ok
      assert length(events(ctx.issue_id, "conductor.intervention")) == 1

      # A record the ledger refuses is logged, and the reply is still written.
      long = %{ctx.record | issue_identifier: String.duplicate("X", 300)}
      :ok = RunStore.put_ticket_state(long)
      refused = opts(%{"message" => reply(stop)}, stop: stopped)
      log = capture_log(fn -> assert answer(long, say!(ctx.issue_id), refused) == :ok end)
      assert log =~ "Conductor could not record conductor.intervention"
      assert length(events(ctx.issue_id, "conductor.update")) == 3
    end

    test "the answer may waive a check nobody can prove; an id the plan does not hold is dropped", ctx do
      waive = %{"waive" => [%{"check_id" => "c1", "reason" => "No test can reach a reload."}, %{"check_id" => "c9", "reason" => "x"}, %{"check_id" => "c1"}]}

      log = capture_log(fn -> assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(waive)})) == :ok end)

      assert log =~ "Conductor's waiver of c9 was dropped"
      assert log =~ "`waive[3]` was dropped"
      assert [%{id: "c1", state: :waived, waived: %{reason: "No test can reach a reload."}}] = TicketChecks.list(ctx.issue_id)
    end
  end

  test "a message that changes what is asked may change an outcome, and no other answer may", ctx do
    changed = answered_plan(%{"checks" => [%{"id" => "c1", "kind" => "outcome", "statement" => "The filter survives a restart of the app.", "type" => "test"}]})
    say!(ctx.issue_id, "It must survive a restart of the app, not only a reload.")

    assert Message.tend(ctx.issue_id, opts(%{"message" => reply(%{"ask" => true, "plan" => changed})})) == :done
    assert %{version: 2, checks: [%{statement: "The filter survives a restart of the app."}]} = TicketPlan.current(ctx.issue_id)
    assert length(TicketPlan.ask(ctx.issue_id)) == 2
  end

  test "a turn before the merge may waive a check that is not an outcome", ctx do
    checks = [
      %{id: "c1", kind: "outcome", statement: "The filter survives a reload.", proof: "test"},
      %{id: "c2", kind: "evidence", statement: "A screenshot of the list.", proof: "test"}
    ]

    {:ok, _event} = TicketPlan.write("default", ctx.issue_id, plan(%{checks: checks, reason: "More checks", by: "recalibration"}))
    waive = %{"instructions" => "Merge.", "waive" => [%{"check_id" => "c2", "reason" => "No screen changed."}, %{"check_id" => "c1", "reason" => "Hard."}]}
    turn = fn _plan, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(waive)], 1} end
    run_profile = %{model: "m", effort: nil, provider: "p"}
    plan = %{junction: "before_merge", issue_id: ctx.issue_id, repo_key: "default", timeout_ms: 5_000, run_profile: run_profile}

    log = capture_log(fn -> assert Conductor.run(plan, issue(ctx.record), turn: turn) == :ok end)

    assert log =~ "Conductor's waiver of c1 was dropped"
    assert [%{id: "c1", state: :open}, %{id: "c2", state: :waived}] = TicketChecks.list(ctx.issue_id)
  end

  describe "one turn at a time" do
    defp facts_of(prompt), do: prompt |> String.split("carries that event's id):\n\n") |> List.last() |> Jason.decode!()

    # Another process holds the ticket's lock, as a turn in flight does, until it is told to let go.
    defp held!(issue_id) do
      test = self()

      holder =
        spawn_link(fn ->
          Conductor.exclusive(issue_id, :wait, fn ->
            send(test, :held)
            receive(do: (:release -> :ok))
          end)
        end)

      assert_receive :held
      holder
    end

    test "one turn answers every message that waits: the reply under the newest, a pointer under each earlier", ctx do
      first = say!(ctx.issue_id, "Keep the search text too.")
      second = say!(ctx.issue_id, "And the sort order.")
      answer = reply(%{"ask" => true, "plan" => answered_plan()})

      assert Message.tend(ctx.issue_id, opts(%{"message" => answer})) == :done

      assert_received {:turn, "message", prompt}
      refute_received {:turn, _junction, _prompt}
      facts = facts_of(prompt)
      assert %{"event_id" => newest, "text" => "And the sort order."} = facts["message"]
      assert newest == second.id
      assert [%{"event_id" => earlier, "text" => "Keep the search text too."}] = facts["earlier_messages"]
      assert earlier == first.id

      assert [pointer, reply] = events(ctx.issue_id, "conductor.update")
      assert %{parent: ^earlier, payload: %{text: "Answered together with your later message, below.", refs: [^newest]}} = pointer
      assert %{parent: ^newest, payload: %{text: "I read it as a hint and passed it on."}} = reply
      # Both messages are what is asked now, in the order they were written.
      assert [_linear, %{from: ^earlier, text: "Keep the search text too."}, %{from: ^newest}] = TicketPlan.ask(ctx.issue_id)
      assert Message.owed(ctx.issue_id) == %{messages: [], asks: [], children: []}
    end

    test "a failed turn is counted on every message it was to answer", ctx do
      first = say!(ctx.issue_id)
      second = say!(ctx.issue_id)

      capture_log(fn -> assert Message.tend(ctx.issue_id, opts(%{"message" => {:error, :boom, 0}})) == :owed end)

      keys = for %{type: "note", idempotency: "message.try:" <> key} <- Facts.events(ctx.issue_id), do: key
      assert keys == ["#{first.id}:1", "#{second.id}:1"]
    end

    test "nothing runs while another turn works on the ticket, and everything stays owed", ctx do
      say!(ctx.issue_id)
      holder = held!(ctx.issue_id)
      no_turn = fn _plan, _issue, _run_id, _prompt -> flunk("no turn runs") end

      assert Conductor.exclusive(ctx.issue_id, :skip, fn -> :ran end) == :busy
      assert Message.tend(ctx.issue_id, opts(%{}, turn: no_turn)) == :owed
      # A tree turn skips too, and asks again at the next poll.
      assert Conductor.tend(issue(ctx.record), "final_check", "default", settings: @on, turn: no_turn) == :ok
      assert events(ctx.issue_id, "run.started") == []

      # A turn that belongs to a dispatch waits for the lock.
      test = self()
      turn = fn _plan, _issue, _run_id, _prompt -> send(test, :dispatch_turn) && {:ok, [~s({"instructions": "Go on."})], 1} end
      run_profile = %{model: "m", effort: nil, provider: "p"}
      plan = %{junction: "after_coding", issue_id: ctx.issue_id, repo_key: "default", timeout_ms: 5_000, run_profile: run_profile}
      waiting = Task.async(fn -> Conductor.run(plan, issue(ctx.record), turn: turn) end)
      refute_receive :dispatch_turn, 100

      send(holder, :release)
      assert Task.await(waiting) == :ok
      assert_received :dispatch_turn
      assert Message.tend(ctx.issue_id, opts(%{"message" => reply()})) == :done
    end

    test "a turn no provider can take, or that a pause stops, waits and is not a failed try", ctx do
      message = say!(ctx.issue_id)
      no_turn = fn _plan, _issue, _run_id, _prompt -> flunk("no turn runs") end

      assert Message.tend(ctx.issue_id, opts(%{}, turn: no_turn, available?: fn _profile -> false end)) == :owed
      assert Message.tend(ctx.issue_id, opts(%{}, turn: no_turn, paused?: &(&1 == :symphony))) == :owed
      assert Conductor.message(issue(ctx.record), message, "default", settings: @on, turn: no_turn, paused?: &(&1 == {:repository, "default"})) == :waiting
      assert status_notes(ctx.issue_id) == []
      assert [%{id: owed}] = Message.owed(ctx.issue_id).messages
      assert owed == message.id
    end

    # c8 (TP-1590): an update's pause holds ticket runs alone; a person's own pause still holds the Conductor.
    test "a pause for an app update does not hold the Conductor: the message is answered; a person's pause holds it", ctx do
      message = say!(ctx.issue_id)
      no_turn = fn _plan, _issue, _run_id, _prompt -> flunk("no turn runs") end

      on_exit(fn -> SymphonyElixir.Pauses.clear(:symphony) end)
      {:ok, _pause} = SymphonyElixir.Pauses.set(:symphony, SymphonyElixir.Pauses.dispatch_reason("paused from menu bar"))
      assert Conductor.message(issue(ctx.record), message, "default", settings: @on, turn: no_turn) == :waiting

      {:ok, _pause} = SymphonyElixir.Pauses.clear(:symphony)
      {:ok, _pause} = SymphonyElixir.Pauses.set(:symphony, SymphonyElixir.Pauses.dispatch_reason("updating to v0.0.1.1057"))
      assert SymphonyElixir.Pauses.paused?(:symphony)
      assert Message.tend(ctx.issue_id, Keyword.delete(opts(%{"message" => reply()}), :paused?)) == :done
      assert_received {:turn, "message", _prompt}
    end

    # c9 (TP-1590): once Symphony gave the handover for its stop, a message waits, still owed, for the new build.
    test "a turn the Conductor gate refuses runs nothing and leaves the message owed", ctx do
      message = say!(ctx.issue_id)
      no_turn = fn _plan, _issue, _run_id, _prompt -> flunk("no turn runs") end
      gate = start_supervised!({SymphonyElixir.ConductorGate, name: :"gate-#{ctx.n}"})
      assert SymphonyElixir.ConductorGate.handover(gate) == :ok

      assert Conductor.message(issue(ctx.record), message, "default", settings: @on, turn: no_turn, gate: gate) == :waiting
      assert Message.tend(ctx.issue_id, opts(%{}, turn: no_turn, gate: gate)) == :owed
      assert status_notes(ctx.issue_id) == []
      assert events(ctx.issue_id, "run.started") == []

      :ok = SymphonyElixir.ConductorGate.reopen(gate)
      assert Message.tend(ctx.issue_id, opts(%{"message" => reply()}, gate: gate)) == :done
    end

    test "the turn is given every ask and the newest 20 messages", ctx do
      for n <- 1..22 do
        message = say!(ctx.issue_id, "Message #{n}.")
        {:ok, _reply} = TicketEvents.record("default", ctx.issue_id, "conductor.update", %{junction: "message", text: "Reply #{n}.", refs: []}, parent: message.id)
      end

      {:ok, _ask} = TicketPlan.record_ask("default", ctx.issue_id, "And one more thing.", source: "message")
      say!(ctx.issue_id, "The newest.")
      assert Message.tend(ctx.issue_id, opts(%{"message" => reply()})) == :done

      assert_received {:turn, "message", prompt}
      said = facts_of(prompt)["conversation"]
      assert [%{"text" => "Keep my filter."}, %{"text" => "And one more thing."}] = Enum.filter(said, &(&1["kind"] == "ask"))
      messages = Enum.filter(said, &(&1["kind"] == "message"))
      assert length(messages) == 20
      assert %{"text" => "Message 3.", "reply" => %{"text" => "Reply 3."}} = hd(messages)
      assert %{"text" => "Message 22."} = List.last(messages)
      assert %{"text" => "The newest."} = facts_of(prompt)["message"]
      # Facts that hold no conversation are left as they are.
      assert Message.facts(%{ticket: %{}}, %{}) == %{ticket: %{}}
    end
  end

  # TP-1641: a message on a ticket that was never groomed and never ran does not wait for its first run.
  describe "a ticket that has no plan yet" do
    setup ctx do
      fresh = ticket!("MSG-N#{ctx.n}", "msg-n-#{ctx.n}", %{phase: "Todo", description: "Keep my filter when I reload."})
      %{fresh: fresh, fresh_id: fresh.issue_id}
    end

    defp grooming_plan do
      %{
        "shape" => "single",
        "layers" => ["logic"],
        "summary" => "The list keeps its filter.",
        "text" => "Approach: store the filter.",
        "checks" => [%{"kind" => "outcome", "statement" => "The filter survives a reload.", "type" => "test"}],
        "size" => %{"tokens" => 1, "runs" => 1}
      }
    end

    defp groomed, do: {:ok, [Jason.encode!(%{"plan" => grooming_plan(), "update" => "I read this as one small change."})], 9_000}

    # The reviewer finds no gap in the draft.
    defp traced do
      segment = %{"id" => "p1", "name" => "The list", "where" => "the app", "exists" => "yes", "evidence" => "read", "owner" => "c1", "tested_by" => "a test"}
      {:ok, [Jason.encode!(%{"segments" => [segment], "gaps" => []})], 500}
    end

    # Every step of the ticket's Grooming, as the orchestrator starts each once the one before ended.
    defp tend_through(id, opts) do
      with :again <- Message.tend(id, opts), do: tend_through(id, opts)
    end

    defp folded, do: reply(%{"update" => "I added the search text to the plan.", "ask" => true, "plan" => answered_plan()})

    defp fresh_opts(replies, more \\ []), do: opts(replies, [worker_host: "elsewhere"] ++ more)

    defp replies_to(issue_id, message_id), do: for(%{parent: ^message_id} = reply <- events(issue_id, "conductor.update"), do: reply)

    defp runs_started(issue_id), do: for(%{payload: %{run_kind: kind}} <- events(issue_id, "run.started"), do: kind)

    # c1, c3, c5
    test "a message on a never-run ticket in Todo is answered at once: Grooming writes the plan, the reply folds the message in, and no run starts",
         %{fresh: fresh, fresh_id: id} do
      conductor_on!()
      assert Message.due?(id, settings: @on)
      message = say!(id, "Keep the search text too.")

      answers = fresh_opts(%{"grooming" => groomed(), "plan_trace" => traced(), "message" => folded()})
      assert Message.start(fresh, message, answers) == :ok

      # The draft is not the plan: the message stays owed, and none of its tries is used.
      refute TicketPlan.groomed?(id)
      assert Message.owed(id, settings: @on).messages == [message]
      assert tend_through(id, answers) == :done
      assert status_notes(id) == []

      assert_received {:turn, "plan_trace", _prompt}
      assert_received {:turn, "grooming", _prompt}
      assert_received {:turn, "message", prompt}
      assert facts_of(prompt)["message"]["text"] == "Keep the search text too."

      message_id = message.id
      assert [%{payload: %{junction: "message", text: "I added the search text to the plan."}}] = replies_to(id, message_id)
      assert [%{source: "linear", text: "Keep my filter when I reload."}, %{source: "message", from: ^message_id, text: "Keep the search text too."}] = TicketPlan.ask(id)
      assert [%{version: 1, by: "grooming"}, %{version: 2, by: "recalibration"}] = TicketPlan.versions(id)

      # c3: only the Conductor's turns ran, and the ticket stays where it was.
      assert runs_started(id) == ["conductor", "conductor", "conductor"]
      assert RunStore.get_ticket_state(id).phase == "Todo"
      assert Message.owed(id, settings: @on) == %{messages: [], asks: [], children: []}

      # c5: the first run is not given the message, and its dispatch grooms nothing: it works from version 2.
      assert Messages.prepend_unread("The prompt.", "default", id, "run-first-#{id}") == "The prompt."
      assert events(id, "message.read") == []
      assert Conductor.dispatch_junction(:implementation, Facts.events(id)) == nil
      assert %{version: 2, summary: "The list keeps its filter and its search text."} = TicketPlan.current(id)
    end

    test "a dispatch that waited for the lock finds the plan written and grooms nothing", %{fresh: fresh, fresh_id: id} do
      message = say!(id)
      assert tend_through(id, fresh_opts(%{"grooming" => groomed(), "plan_trace" => traced(), "message" => reply()})) == :done
      assert [_reply] = replies_to(id, message.id)

      no_turn = fn _plan, _issue, _run_id, _prompt -> flunk("no second Grooming") end
      plan = %{junction: "grooming", issue_id: id, repo_key: "default", run_profile: Config.run(Config.settings_for_repo!("default"), :conductor), timeout_ms: 5_000}
      assert Conductor.run(plan, issue(fresh), turn: no_turn, settings: @on) == :ok
      assert length(TicketPlan.versions(id)) == 1
    end

    test "after a restart the ticket is found owed, and a Grooming that writes no plan uses no try of the message: the Director is asked",
         %{fresh_id: id} do
      conductor_on!()
      message = say!(id)
      assert id in Message.owed_tickets(settings: @on)
      failing = fresh_opts(%{"grooming" => {:error, :boom, 0}})

      capture_log(fn -> assert Message.tend(id, failing) == :again end)
      assert Message.owed(id, settings: @on).messages == [message]
      capture_log(fn -> assert Message.tend(id, failing) == :again end)
      assert [first, _second] = status_notes(id)
      assert first =~ "Grooming did not finish"
      assert Message.owed(id, settings: @on).messages == [message]

      # No third try: the Director is asked, and the message waits for the plan, not given up on.
      assert Message.tend(id, failing) == :done
      assert [%{id: question, title: "The plan could not be finished"}] = Questions.open({:ticket, "default", id})
      assert replies_to(id, message.id) == []
      refute Message.due?(id, settings: @on)

      # Answered, it goes on from there, and the message is answered once the plan is written.
      {:ok, _answered} = Questions.answer({:ticket, "default", id}, question, "1")
      assert id in Message.owed_tickets(settings: @on)
      assert tend_through(id, fresh_opts(%{"grooming" => groomed(), "plan_trace" => traced(), "message" => reply()})) == :done
      assert [_reply] = replies_to(id, message.id)
    end

    test "a Grooming that failed leaves the first run to be groomed", %{fresh_id: id} do
      say!(id)
      capture_log(fn -> assert Message.tend(id, fresh_opts(%{"grooming" => {:error, :boom, 0}})) == :again end)
      assert Grooming.tries(Facts.events(id)) == 1
      assert Conductor.dispatch_junction(:implementation, Facts.events(id)) == "grooming"
    end

    test "nothing runs and no try is counted while no provider can take the turn, another turn holds the lock, Symphony is paused or the gate is shut",
         %{fresh_id: id, n: n} do
      say!(id)
      no_turn = fn _plan, _issue, _run_id, _prompt -> flunk("no turn runs") end

      assert Message.tend(id, fresh_opts(%{}, turn: no_turn, available?: fn _profile -> false end)) == :owed
      assert Message.tend(id, fresh_opts(%{}, turn: no_turn, paused?: fn _subject -> true end)) == :owed

      gate = start_supervised!({SymphonyElixir.ConductorGate, name: :"gate-fresh-#{n}"})
      assert SymphonyElixir.ConductorGate.handover(gate) == :ok
      assert Message.tend(id, fresh_opts(%{}, turn: no_turn, gate: gate)) == :owed

      holder = held!(id)
      assert Message.tend(id, fresh_opts(%{}, turn: no_turn)) == :owed
      send(holder, :release)

      assert status_notes(id) == []
      assert events(id, "run.started") == []
      refute TicketPlan.groomed?(id)
    end

    test "a traced draft is published while no provider can take a turn, and only the reply waits", %{fresh: fresh, fresh_id: id} do
      conductor_on!()
      message = say!(id)
      answers = %{"grooming" => groomed(), "plan_trace" => traced()}
      for _step <- 1..2, do: assert(Message.tend(id, fresh_opts(answers)) == :again)

      assert Message.tend(id, fresh_opts(%{}, available?: fn _profile -> false end)) == :owed
      assert TicketPlan.groomed?(fresh.issue_id)
      assert replies_to(id, message.id) == []
    end

    test "a model API a Grooming cannot reach is held as a run's is, so no turn runs again until the hold is over", %{fresh_id: id} do
      conductor_on!()
      say!(id)
      info = %{provider: Config.run(Config.settings_for_repo!("default"), :conductor).provider, source: :api_unreachable, error: "ENOTFOUND"}
      orchestrator = start_supervised!({Orchestrator, name: :"unreachable-#{id}"})
      seen = &Orchestrator.usage_limit_seen(orchestrator, &1, &2)

      assert Message.tend(id, fresh_opts(%{"grooming" => {:error, {:model_api_unreachable, info}, 0}}, usage_limit_seen: seen)) == :owed
      assert_received {:turn, "grooming", _prompt}
      assert [%{reason: "model_api_unreachable", retry_seconds: 60}] = Map.values(:sys.get_state(orchestrator).usage_limits)

      # What is owed is taken up again, and no turn runs.
      held = :sys.get_state(orchestrator)
      free? = &is_nil(Map.get(held.usage_limits, {&1.provider, :all}))
      assert Message.tend(id, fresh_opts(%{}, available?: free?)) == :owed
      refute_received {:turn, _junction, _prompt}
      assert status_notes(id) == []
    end

    test "a Grooming turn that asks the person holds the message until the answer, and one that crashes is tried again", %{fresh_id: id} do
      say!(id)

      question = %{
        "title" => "Which list?",
        "question" => "Is it the ticket list or the run list?",
        "why" => "The ask names no list.",
        "if_unanswered" => "The ticket stays paused.",
        "recommendation_reason" => "The ticket list has the filter.",
        "options" => [
          %{"label" => "The ticket list", "effect" => "Grooming runs again with this answer.", "recommended" => true, "action" => "continue"},
          %{"label" => "Cancel it", "effect" => "The ticket is cancelled.", "action" => "cancel"}
        ]
      }

      asks = {:ok, [Jason.encode!(%{"plan" => grooming_plan(), "ask_person" => question})], 4}
      assert Message.tend(id, fresh_opts(%{"grooming" => asks})) == :done
      assert [%{title: "Which list?"}] = Questions.open({:ticket, "default", id})
      refute TicketPlan.groomed?(id)
      # The person's answer comes first: the message waits for the plan the dispatch writes.
      refute Message.due?(id, settings: @on)
      assert status_notes(id) == []

      crash = fn _plan, _issue, _run_id, _prompt -> raise "the harness crashed" end
      other = ticket!("MSG-C#{id}", "msg-c-#{id}", %{description: "Keep it."})
      say!(other.issue_id)
      capture_log(fn -> assert Message.tend(other.issue_id, fresh_opts(%{}, turn: crash)) == :again end)
      assert Message.owed(other.issue_id, settings: @on).messages != []
      assert [_try] = status_notes(other.issue_id)
      assert Grooming.tries(Facts.events(other.issue_id)) == 1

      # Grooming that raises before its turn is logged and is a failed step.
      broken = fresh_opts(%{}, paused?: fn _subject -> raise "no pauses" end)
      assert capture_log(fn -> assert Conductor.groom_now(issue(other), "default", broken) == :ok end) =~ "Grooming failed"
      assert Grooming.tries(Facts.events(other.issue_id)) == 2
    end

    test "an ask too long to record is no failed try: the ticket runs without a plan and its run is given the message", ctx do
      long = ticket!("MSG-L#{ctx.n}", "msg-l-#{ctx.n}", %{description: String.duplicate("x", TicketPlan.ask_max() + 1)})
      say!(long.issue_id)
      no_turn = fn _plan, _issue, _run_id, _prompt -> flunk("no turn runs") end

      assert Conductor.groom_now(issue(long), "default", fresh_opts(%{}, turn: no_turn)) == :ok
      refute TicketPlan.groomed?(long.issue_id)
      assert [text] = status_notes(long.issue_id)
      assert text =~ "starts without a plan"
      refute Message.due?(long.issue_id, settings: @on)
    end

    test "a ticket that waits on another is not groomed for a message until that one is done", ctx do
      first = ticket!("MSG-F#{ctx.n}", "msg-f-#{ctx.n}", %{description: "Store the sources."})
      waits = ticket!("MSG-W#{ctx.n}", "msg-w-#{ctx.n}", %{description: "Write from the sources."})
      :ok = RunStore.add_dependency(waits.issue_id, first.issue_id, :done)
      say!(waits.issue_id)
      refute Message.due?(waits.issue_id, settings: @on)

      # The message is kept: it is owed as soon as the ticket can be planned.
      ticket!(first.issue_identifier, first.issue_id, %{phase: "Done"})
      assert Message.due?(waits.issue_id, settings: @on)
      assert [%{type: "message.sent"}] = Message.owed(waits.issue_id, settings: @on).messages
    end

    test "a finished ticket and one that ran without a plan are not groomed for a message", ctx do
      done = ticket!("MSG-D#{ctx.n}", "msg-d-#{ctx.n}", %{phase: "Done", description: "Keep it."})
      say!(done.issue_id)
      refute Message.due?(done.issue_id, settings: @on)
      assert Message.owed(done.issue_id, settings: @on) == %{messages: [], asks: [], children: []}
      refute Message.groomable?(done.issue_id, %{@on | junctions: ["message"]})
      refute Message.groomable?("msg-none-#{ctx.n}", @on)
    end
  end

  # TP-1641 c2: a groomed ticket's message is answered at once whatever the ticket waits on, and no run starts.
  describe "a groomed ticket in any state" do
    # A groomed ticket in `attrs`, made to wait as `prepare` says, gets a message that changes its ask:
    # the reply is under it, the ask and the plan hold it, and no run but the Conductor's started.
    defp answered_in_state!(ctx, attrs, prepare, more \\ []) do
      k = System.unique_integer([:positive])
      record = ticket!("MSG-S#{ctx.n}-#{k}", "msg-s-#{ctx.n}-#{k}", attrs)
      plan!(record.issue_id)
      prepare.(record)
      before = length(events(record.issue_id, "run.started"))
      message = say!(record.issue_id, "Keep the search text too.")

      assert Message.start(record, message, opts(%{"message" => reply(%{"ask" => true, "plan" => answered_plan()})}, more)) == :ok

      message_id = message.id
      assert [%{parent: ^message_id}] = events(record.issue_id, "conductor.update")
      assert [_linear, %{from: ^message_id, text: "Keep the search text too."}] = TicketPlan.ask(record.issue_id)
      assert %{version: 2} = TicketPlan.current(record.issue_id)
      assert record.issue_id |> events("run.started") |> Enum.drop(before) |> Enum.map(& &1.payload.run_kind) == ["conductor"]
      assert RunStore.get_ticket_state(record.issue_id).phase == attrs.phase
    end

    test "waiting in the queue", ctx do
      answered_in_state!(ctx, %{phase: "Todo"}, fn _record -> :ok end)
    end

    test "waiting on a dependency", ctx do
      answered_in_state!(ctx, %{phase: "Todo"}, fn record ->
        {:ok, _pause} = Pauses.set({:ticket, "default", record.issue_id}, Pauses.ticket_reason(:dependency, "TP-1"))
        assert Pauses.paused?({:ticket, "default", record.issue_id})
      end)
    end

    test "with a run in progress", ctx do
      started = fn record ->
        {:ok, _run} = TicketEvents.record("default", record.issue_id, "run.started", %{run_id: "run-working", run_kind: "implementation"}, run_id: "run-working")
      end

      running = fn id -> %{run_id: "run-working", issue_id: id, run_profile: %{harness: "codex"}} end
      answered_in_state!(ctx, %{phase: "In Progress"}, started, running: running)
    end

    # TP-1700 c6: a message through the control API is how a filed ticket's ask changes: it is
    # recorded, reaches the Conductor, and its answer records the message as the ask.
    test "a message through the control API reaches the Conductor, whose answer makes it the ask", ctx do
      text = "Keep the search text too."
      params = %{"repo_key" => "default", "issue_identifier" => ctx.record.issue_identifier, "text" => text}
      answer = reply(%{"ask" => true, "plan" => answered_plan()})
      more = [settings: @on, turn: turns(%{"message" => answer}), start: fn task -> task.() end]

      conn =
        Plug.Test.conn(:post, "/api/v1/control/message", Jason.encode!(params))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.assign(:conductor_message, Keyword.put(more, :running, fn _id -> nil end))
        |> Map.put(:body_params, params)
        |> SymphonyElixirWeb.ControlApiController.message(params)

      assert %{"event" => %{"id" => message_id, "type" => "message.sent"}} = Jason.decode!(conn.resp_body)
      assert_received {:turn, "message", _prompt}
      assert [%{parent: ^message_id}] = events(ctx.issue_id, "conductor.update")
      assert [_linear, %{source: "message", from: ^message_id, text: "Keep the search text too."}] = TicketPlan.ask(ctx.issue_id)
    end

    test "waiting on sub-tickets", ctx do
      ticket!("MSG-SUB-#{ctx.n}", "msg-sub-#{ctx.n}", %{parent: %{identifier: ctx.record.issue_identifier}})
      answered_in_state!(ctx, %{phase: "Waiting on sub-tickets"}, fn _record -> :ok end)
    end
  end

  describe "a turn whose task stopped" do
    test "counts a parent's new ask before the messages, and nothing on a ticket that is owed nothing", ctx do
      assert Message.stopped(ctx.issue_id, nil, "killed", settings: @on) == :done
      assert Message.stopped("no-such-ticket", nil, "killed", settings: @on) == :done

      {:ok, _ask} = TicketEvents.record("default", ctx.issue_id, "ask.recorded", %{source: "parent", from: "TP-1", text: "Only the list."})
      say!(ctx.issue_id)
      for _try <- 1..2, do: assert(Message.stopped(ctx.issue_id, nil, "killed", settings: @on) == :owed)
      assert [%{type: "ask.recorded"}] = Message.owed(ctx.issue_id, settings: @on).asks
      assert Message.stopped(ctx.issue_id, nil, "killed", settings: @on) == :owed
      assert %{asks: [], messages: [_message]} = Message.owed(ctx.issue_id, settings: @on)
      assert ctx.issue_id |> status_notes() |> List.last() == "The Conductor could not write the plan again for the new ask (killed), 3 times. The plan stays as it is."
    end

    test "counts a sub-ticket's message, which is read no more after the third", ctx do
      child = ticket!("MSG-C#{ctx.n}", "msg-c-#{ctx.n}", %{parent: %{identifier: ctx.record.issue_identifier}})
      plan!(child.issue_id)
      message = say!(child.issue_id)
      {:ok, _reply} = TicketEvents.record("default", child.issue_id, "conductor.update", %{junction: "message", text: "Read.", refs: []}, parent: message.id)

      assert for(_try <- 1..3, do: Message.stopped(ctx.issue_id, nil, "killed", settings: @on)) == [:owed, :owed, :done]
      assert [first, _second, last] = status_notes(ctx.issue_id)
      assert first == "The Conductor could not read a message a person wrote on #{child.issue_identifier} (killed). Symphony tries again."
      assert last == "The Conductor could not read a message a person wrote on #{child.issue_identifier} (killed). Symphony tried 3 times and tries no more."
    end

    test "at the final check is counted as one that did not finish, and at another junction only its run ends", ctx do
      since = DateTime.utc_now()
      {:ok, _run} = TicketEvents.record("default", ctx.issue_id, "run.started", %{run_id: "conductor-x", run_kind: "conductor", junction: "sub_ticket_ended"}, run_id: "conductor-x")
      error = {%RuntimeError{message: "the store\n  went away."}, [{Message, :tend, 2, []}]}
      assert Conductor.record_stopped_turn(ctx.issue_id, "sub_ticket_ended", error, since) == :done
      assert [%{payload: %{exit: "failed (the store went away)"}}] = events(ctx.issue_id, "run.ended")
      assert status_notes(ctx.issue_id) == []

      assert Conductor.record_stopped_turn(ctx.issue_id, "final_check", :killed, since) == :done
      assert status_notes(ctx.issue_id) == ["The final check did not finish (the turn stopped before it ended: killed). Symphony tries once more."]
      assert Conductor.record_stopped_turn(ctx.issue_id, "final_check", :killed, since) == :done
      assert [_question] = Questions.open({:ticket, "default", ctx.issue_id})
      # The run is ended once.
      assert [_ended] = events(ctx.issue_id, "run.ended")
    end
  end

  describe "a turn whose task stopped, on a store that takes no write" do
    setup do
      writes = fn mode -> :mnesia.change_table_access_mode(:symphony_run_store_ticket_events, mode) end
      on_exit(fn -> writes.(:read_write) end)
      %{writes: writes}
    end

    test "is not counted, which is said: the ticket stays owed, and the next poll counts it before another turn", ctx do
      conductor_on!()
      fresh = ticket!("MSG-F#{ctx.n}", "msg-f-#{ctx.n}", %{})
      issue_id = fresh.issue_id
      say!(issue_id)
      since = DateTime.utc_now()
      {:ok, _run} = TicketEvents.record("default", issue_id, "run.started", %{run_id: "conductor-f", run_kind: "conductor", junction: "grooming"}, run_id: "conductor-f")

      {:atomic, :ok} = ctx.writes.(:read_only)
      assert {:error, _reason} = Message.stopped(issue_id, nil, "killed", settings: @on)

      capture_log(fn ->
        assert {:error, _reason} = left = Conductor.record_stopped_turn(issue_id, nil, :killed, since)
        counting = make_ref()

        state =
          paused(%{
            conductor_owed_read: true,
            stopped_turns: %{issue_id => %{junction: nil, reason: :killed, since: since}},
            tracker_tasks: %{counting => %{kind: :tree_turn, issue_ids: [issue_id], counts_stopped: true}}
          })

        {:noreply, state} = Orchestrator.handle_info({counting, {:tracker_task_result, {:ok, left}}}, state)
        assert state.tracker_tasks == %{}
        assert state.conductor_owed == MapSet.new([issue_id])
        assert is_map_key(state.stopped_turns, issue_id)
      end)

      assert {status_notes(issue_id), events(issue_id, "run.ended")} == {[], []}

      # The store takes writes again: the same count is made, and the run ends.
      {:atomic, :ok} = ctx.writes.(:read_write)
      capture_log(fn -> assert Conductor.record_stopped_turn(issue_id, nil, :killed, since) == :owed end)
      assert status_notes(issue_id) == ["Grooming did not finish: the turn stopped before it ended: killed."]
      assert [%{payload: %{exit: "failed (killed)"}}] = events(issue_id, "run.ended")
    end
  end

  describe "the orchestrator" do
    defp state(attrs) do
      struct!(%Orchestrator.State{max_concurrent_agents: 1, running: %{}, claimed: MapSet.new(), retry_attempts: %{}}, attrs)
    end

    # No provider can take the Conductor's turn, so what is owed stays owed and no harness starts.
    defp paused(attrs \\ %{}) do
      providers = for profile <- Config.runs(Config.settings!(), :conductor), into: MapSet.new(), do: profile.provider
      state(Map.put(attrs, :paused_providers, providers))
    end

    test "reads the tickets owed a turn on its first poll, and keeps one still owed for the next", ctx do
      conductor_on!()
      message = say!(ctx.issue_id)

      state = Orchestrator.tend_owed_turns_for_test(paused())
      assert state.conductor_owed_read
      assert state.tracker_tasks == %{}
      assert MapSet.member?(state.conductor_owed, ctx.issue_id)
      assert events(ctx.issue_id, "run.started") == []

      # The next poll asks again, and a ticket that is owed nothing any more leaves the list.
      assert Orchestrator.tend_owed_turns_for_test(state).conductor_owed == state.conductor_owed
      {:ok, _reply} = TicketEvents.record("default", ctx.issue_id, "conductor.update", %{junction: "message", text: "Read.", refs: []}, parent: message.id)
      assert Orchestrator.tend_owed_turns_for_test(state).conductor_owed == MapSet.new()
    end

    test "starts what a message owes at once, or once the turn in flight on the ticket ended", ctx do
      conductor_on!()
      say!(ctx.issue_id)
      assert Orchestrator.conductor_owed(self(), ctx.issue_id) == :ok
      assert_received {:"$gen_cast", {:conductor_owed, issue_id}}
      assert issue_id == ctx.issue_id
      assert Orchestrator.conductor_owed(:no_such_orchestrator, ctx.issue_id) == :unavailable

      read = %{conductor_owed_read: true}
      {:noreply, started} = Orchestrator.handle_cast({:conductor_owed, ctx.issue_id}, paused(read))
      assert [%{kind: :tree_turn, issue_ids: [^issue_id]}] = Map.values(started.tracker_tasks)
      assert MapSet.member?(Orchestrator.tend_owed_turns_for_test(started).conductor_owed, ctx.issue_id)

      # A turn works on the ticket: the message waits for it, then its own turn starts.
      in_flight = make_ref()
      busy = paused(Map.put(read, :tracker_tasks, %{in_flight => %{kind: :tree_turn, issue_ids: [ctx.issue_id]}}))
      {:noreply, waiting} = Orchestrator.handle_cast({:conductor_owed, ctx.issue_id}, busy)
      assert Map.keys(waiting.tracker_tasks) == [in_flight]
      assert MapSet.member?(waiting.conductor_owed, ctx.issue_id)

      {:noreply, next} = Orchestrator.handle_info({in_flight, {:tracker_task_result, :ok}}, waiting)
      assert [%{kind: :tree_turn}] = Map.values(next.tracker_tasks)
      assert next.conductor_owed == MapSet.new()

      # A step of the ticket's Grooming ended, and its next one starts at once, with no poll.
      {:noreply, stepped} = Orchestrator.handle_info({in_flight, {:tracker_task_result, {:ok, :again}}}, busy)
      assert [%{kind: :tree_turn, issue_ids: [^issue_id]}] = Map.values(stepped.tracker_tasks)

      # A turn that ends with nothing asked for meanwhile starts nothing.
      {:noreply, idle} = Orchestrator.handle_info({in_flight, {:tracker_task_result, :ok}}, busy)
      assert idle.tracker_tasks == %{}
      assert Orchestrator.tend_owed_turns_for_test(next).tracker_tasks == %{}
    end
  end

  describe "a finished ticket" do
    setup ctx do
      record = ticket!(ctx.record.issue_identifier, ctx.issue_id, %{phase: "Done", team: %{key: "MT", name: "Team"}, project: %{id: "p1", name: "App"}, assignee: "user-1"})
      %{record: record}
    end

    test "only the reply and a new ticket are read: the ticket is created on its own, linked and asked", ctx do
      assert Message.finished?(ctx.record)
      refute Message.finished?(%{ctx.record | phase: "In Progress"})
      refute Message.finished?(%{ctx.record | repo_key: "no-such-repo"})
      refute Message.finished?(%{phase: nil})

      message = say!(ctx.issue_id, "Also keep the search text.")

      answer =
        reply(%{
          "ask" => true,
          "plan" => answered_plan(),
          "stop" => %{"reason" => "x"},
          "steer" => %{"message" => "x", "when" => "now"},
          "waive" => [%{"check_id" => "c1", "reason" => "x"}],
          "instructions" => "x",
          "new_ticket" => %{"title" => "Keep the search text", "ask" => "Also keep the search text."}
        })

      stop = fn _name -> flunk("a finished ticket has no run") end
      assert answer(ctx.record, message, opts(%{"message" => answer}, stop: stop, creation: [linear: :sync])) == :ok

      assert_received {:turn, "message", prompt}
      assert prompt =~ "This ticket is finished, so nothing on it changes any more."

      # The new ticket is in Symphony's record first, then its Linear issue is created from it.
      assert [%{payload: %{text: text}}] = events(ctx.issue_id, "conductor.update")
      assert [_all, new_identifier] = Regex.run(~r/\AI read it as a hint and passed it on\.\n\nNew ticket: (\S+)\.\z/, text)
      {:ok, %Issue{id: new_id}} = SymphonyElixir.TicketRecord.fetch(new_identifier)
      record = new_id |> RunStore.get_ticket_state() |> TicketState.normalize()
      assert %{phase: "Todo", parent: nil, observed_from: :created} = record

      assert_received {:memory_tracker_issue_created, new_linear, created}
      title = "#{new_identifier} Keep the search text"
      assert %{title: ^title, description: "Also keep the search text.", priority: 1, state: "Todo", team: "MT", project: "p1", assignee_id: "user-1"} = created
      assert created.parent_id == nil
      identifier = ctx.record.issue_identifier
      # The Linear copy links it to the finished ticket, which reaches Linear as its linear reference's id.
      linear_id = TicketState.linear_id(ctx.record)
      assert_received {:memory_tracker_related_added, ^new_linear, ^linear_id}

      assert [%{source: "message", from: from, text: "Also keep the search text."}] = TicketPlan.ask(new_id)
      assert from == message.id
      assert [%{payload: %{from: ^identifier, by: "conductor", kind: "follow_up"}}] = events(new_id, "ticket.filed_from")
      assert [%{parent: ^from}] = events(ctx.issue_id, "conductor.update")
      assert length(TicketPlan.versions(ctx.issue_id)) == 1
      assert length(TicketPlan.ask(ctx.issue_id)) == 1
      assert events(ctx.issue_id, "conductor.instructions") == []
      assert [%{state: :open}] = TicketChecks.list(ctx.issue_id)
    end

    test "a ticket that can't be created is said in the reply, and a malformed one is dropped", ctx do
      new = %{"new_ticket" => %{"title" => "Keep the search text", "ask" => "Also keep the search text.", "repo" => "no-such-repo"}}

      log =
        capture_log(fn ->
          assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(new)})) == :ok
          assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(%{"new_ticket" => %{"title" => "No ask"}})})) == :ok
          assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(%{"new_ticket" => "x"})})) == :ok
          filed = %{"new_ticket" => %{"title" => "Keep the search text", "ask" => "Also keep the search text."}}
          assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(filed)}, creation: [linear: :later])) == :ok
        end)

      assert log =~ "Conductor's new ticket was not created"
      assert log =~ "`new_ticket` was dropped"

      assert [refused, plain, plain, filed] = ctx.issue_id |> events("conductor.update") |> Enum.map(& &1.payload.text)
      assert refused =~ "Symphony could not create the new ticket: the repo \"no-such-repo\" has no team Symphony can file in."
      assert plain == "I read it as a hint and passed it on."
      assert filed =~ "New ticket: "
    end
  end

  describe "a message on a sub-ticket" do
    setup ctx do
      parent = ticket!("MSG-P#{ctx.n}", "msg-p-#{ctx.n}", %{phase: "Waiting on sub-tickets"})
      plan!(parent.issue_id)
      record = ticket!(ctx.record.issue_identifier, ctx.issue_id, %{phase: "In Progress", parent: %{id: parent.issue_id, identifier: parent.issue_identifier}})
      %{record: record, parent: parent}
    end

    test "also reaches the parent's Conductor, which records nothing unless it acts", ctx do
      message = say!(ctx.issue_id)
      silent = {:ok, [Jason.encode!(%{"update" => "Noted.", "tree" => []})], 100}

      assert answer(ctx.record, message, opts(%{"message" => reply(), "child_message" => silent})) == :ok

      assert_received {:turn, "message", _prompt}
      assert_received {:turn, "child_message", prompt}
      facts = prompt |> String.split("carries that event's id):\n\n") |> List.last() |> Jason.decode!()

      assert facts["child"] == %{
               "identifier" => ctx.record.issue_identifier,
               "event_id" => message.id,
               "message" => "Use the store the sort order uses.",
               "reply" => "I read it as a hint and passed it on."
             }

      assert facts["rules"] =~ "You owe no reply."
      assert [%{"identifier" => _child, "plan" => "The list keeps its filter."}] = facts["sub_tickets"]
      assert events(ctx.parent.issue_id, "conductor.update") == []
      assert [%{payload: %{exit: "answered"}}] = events(ctx.parent.issue_id, "run.ended")
    end

    test "one turn of the parent reads every unread message of its sub-tickets, once each", ctx do
      other = ticket!("MSG-O#{ctx.n}", "msg-o-#{ctx.n}", %{phase: "In Progress", parent: %{id: ctx.parent.issue_id, identifier: ctx.parent.issue_identifier}})
      plan!(other.issue_id)
      silent = {:ok, [Jason.encode!(%{"update" => nil, "tree" => []})], 100}
      replies = %{"message" => reply(), "child_message" => silent}

      # Neither is the parent's while its own Conductor has not replied, or with the junction off.
      first = say!(ctx.issue_id, "Use the store.")
      assert Message.owed(ctx.parent.issue_id, settings: @on).children == []
      second = say!(other.issue_id, "Mind the empty list.")
      parent_only = fn task -> if Process.get(:parent_turns), do: task.() end
      assert Message.tend(ctx.issue_id, opts(replies, start: parent_only)) == :done
      assert Message.tend(other.issue_id, opts(replies, start: parent_only)) == :done
      assert Message.owed(ctx.parent.issue_id, settings: %{@on | junctions: ["message"]}).children == []
      identifiers = [ctx.record.issue_identifier, other.issue_identifier]
      assert Enum.map(Message.owed(ctx.parent.issue_id, settings: @on).children, & &1.child) == identifiers
      assert ctx.parent.issue_id in Message.owed_tickets(settings: @on)
      for _child <- identifiers, do: assert_received({:turn, "message", _prompt})

      # The parent waits while no provider can take its turn, and reads nothing.
      assert Message.tend(ctx.parent.issue_id, opts(replies, available?: fn _profile -> false end)) == :owed
      refute_received {:turn, _junction, _prompt}

      assert Message.tend(ctx.parent.issue_id, opts(replies)) == :done
      assert_received {:turn, "child_message", prompt}
      refute_received {:turn, _junction, _prompt}
      facts = prompt |> String.split("carries that event's id):\n\n") |> List.last() |> Jason.decode!()
      assert %{"identifier" => newest, "event_id" => newest_id, "message" => "Mind the empty list."} = facts["child"]
      assert [%{"identifier" => older, "event_id" => older_id, "message" => "Use the store.", "reply" => _reply}] = facts["other_children"]
      assert {[older, newest], [older_id, newest_id]} == {identifiers, [first.id, second.id]}

      assert status_notes(ctx.parent.issue_id) == Enum.map(identifiers, &"The Conductor read a message a person wrote on #{&1}.")
      assert Message.owed(ctx.parent.issue_id, settings: @on).children == []
      assert Message.tend(ctx.parent.issue_id, opts(replies)) == :done
      refute_received {:turn, _junction, _prompt}
    end

    test "the parent's answer may change the tree and its plan, and then it says so", ctx do
      test = self()
      identifier = ctx.record.issue_identifier
      acts = %{"update" => "I stopped the sub-ticket.", "tree" => [%{"op" => "stop", "ticket" => identifier, "reason" => "The person changed course."}], "plan" => answered_plan(%{"reason" => nil})}
      stop = fn name -> send(test, {:stopped, name}) && {:ok, %{stopped: true}} end

      assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(), "child_message" => {:ok, [Jason.encode!(acts)], 100}}, stop: stop)) == :ok

      assert_received {:stopped, ^identifier}
      assert [%{parent: nil, payload: %{junction: "child_message", text: "I stopped the sub-ticket."}}] = events(ctx.parent.issue_id, "conductor.update")
      assert [%{payload: %{action: "stopped", by: by}}] = events(ctx.issue_id, "conductor.intervention")
      assert by == ctx.parent.issue_identifier
      assert [_first, %{by: "recalibration", reason: reason}, %{by: "recalibration", reason: "Recalibration: The person changed course."}] = TicketPlan.versions(ctx.parent.issue_id)
      assert reason == "A message on #{identifier} changed the plan."
    end

    test "a parent's turn that fails leaves no reply, since none is owed", ctx do
      capture_log(fn ->
        assert answer(ctx.record, say!(ctx.issue_id), opts(%{"message" => reply(), "child_message" => {:error, :boom, 0}})) == :ok
      end)

      assert events(ctx.parent.issue_id, "conductor.update") == []
    end

    test "a new ask from the parent makes a ticket with a plan write it again", ctx do
      asked = String.duplicate("Read the renamed field. ", 300) <> "Keep the old one."
      {:ok, ask} = TicketPlan.record_ask("default", ctx.issue_id, asked, source: "parent", from: ctx.parent.issue_identifier)
      written = {:ok, [Jason.encode!(%{"plan" => Map.delete(answered_plan(), "reason"), "update" => nil})], 100}

      assert Message.recalibrate(ctx.issue_id, ask, opts(%{"message" => written})) == :ok

      assert_received {:turn, "message", prompt}
      facts = prompt |> String.split("carries that event's id):\n\n") |> List.last() |> Jason.decode!()
      assert %{"event_id" => _id, "source" => "parent", "from" => _from, "text" => ^asked} = facts["new_ask"]
      # The new ask is in the facts once, and what the person filed still stands beside it.
      assert [%{"kind" => "ask", "source" => "linear"}] = facts["conversation"]
      assert facts["rules"] =~ "Write the plan again"
      refute Map.has_key?(facts, "message")
      assert %{version: 2, by: "recalibration", reason: reason} = TicketPlan.current(ctx.issue_id)
      assert reason == "The ask changed: #{ctx.parent.issue_identifier} asked for something else."
      assert events(ctx.issue_id, "conductor.update") == []
      assert length(TicketPlan.ask(ctx.issue_id)) == 2

      # The plan answers the ask now: it is owed no turn.
      assert Message.recalibrate(ctx.issue_id, ask, opts(%{})) == :ok
      refute_received {:turn, _junction, _prompt}

      # A turn that fails is tried again, 3 times in all, and then the plan stays as it is.
      {:ok, again} = TicketPlan.record_ask("default", ctx.issue_id, "Read the other field.", source: "parent", from: ctx.parent.issue_identifier)
      failing = opts(%{"message" => {:error, :boom, 0}})

      capture_log(fn ->
        assert Message.recalibrate(ctx.issue_id, again, failing) == :ok
        assert Message.tend(ctx.issue_id, failing) == :owed
        assert Message.tend(ctx.issue_id, failing) == :done
        assert Message.tend(ctx.issue_id, failing) == :done
      end)

      assert events(ctx.issue_id, "conductor.update") == []
      assert [_first, _second, third] = status_notes(ctx.issue_id)
      assert third == "The Conductor could not write the plan again for the new ask (the turn failed), 3 times. The plan stays as it is."
      assert %{version: 2} = TicketPlan.current(ctx.issue_id)
      for _try <- 1..3, do: assert_received({:turn, "message", _failed})

      ungroomed = ticket!("MSG-W#{ctx.n}", "msg-w-#{ctx.n}", %{})
      assert Message.recalibrate(ungroomed.issue_id, ask, opts(%{})) == :ok
      assert Message.recalibrate("no-such-ticket", ask, opts(%{})) == :ok
      refute_received {:turn, _junction, _prompt}
    end
  end

  defp issue(record), do: %Issue{id: record.issue_id, identifier: record.issue_identifier, title: record.title, state: record.phase, repo_key: "default"}
end
