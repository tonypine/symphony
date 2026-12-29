defmodule SymphonyElixir.SituationTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.CiWait
  alias SymphonyElixir.EpicReview.MainCi
  alias SymphonyElixir.Inbox.{FromRecord, Item}
  alias SymphonyElixir.{Infrastructure, Pauses, Questions, Situation, TicketEvents}
  alias SymphonyElixir.PrDecision.Facts
  alias SymphonyElixir.TicketEvents.{Event, Types}
  alias SymphonyElixir.{TicketPullRequest, TicketState, TransitionGuard}

  @repo "default"
  @id "issue-1"
  @at ~U[2026-10-30 09:00:00Z]
  @later ~U[2026-10-30 10:00:00Z]

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  defp live(overrides \\ %{}) do
    Map.merge(
      %{
        running: %{},
        retrying: %{},
        slot_waiting: %{},
        skipped: %{},
        limit: 4,
        symphony_pause: nil,
        max_tries: 3,
        terminal_states: ["Done", "Canceled", "Duplicate"]
      },
      overrides
    )
  end

  defp record(overrides \\ %{}) do
    TicketState.normalize(Map.merge(%{repo_key: @repo, issue_id: @id, issue_identifier: "TP-1", phase: "In Progress", phase_at: @at}, overrides))
  end

  defp watch(facts, overrides \\ %{}) do
    Map.merge(%{facts: struct(Facts, Map.merge(%{phase: :merging, ci: :pending, pr: :open, pr_number: 741}, facts)), head_sha: "abc1234", read_at: @later}, overrides)
  end

  defp event(type, payload, overrides \\ %{}), do: struct(Event, Map.merge(%{type: type, payload: payload, at: @at}, overrides))

  defp pause(reasons) do
    %{subject: {:ticket, @repo, @id}, reasons: Enum.map(reasons, &Map.put_new(&1, :set_at, @at))}
  end

  defp question(overrides \\ %{}) do
    Map.merge(%{id: "q-1", state: :open, title: "How should the times read", asked_at: @at, asked_by: %{kind: :run, name: "Claude", run_id: "run-3"}}, overrides)
  end

  defp started(number \\ 2, kind \\ "rework"), do: event("run.started", %{run_id: "run-3", run_kind: kind, run_number: number})

  defp compute(record, events \\ [], live \\ live(), tickets \\ []), do: Situation.compute(record, events, live, tickets)

  # The records of the ticket's sub-tickets: each names it as parent and holds its own phase.
  defp sub_records(subs) do
    for sub <- subs, do: TicketState.new(@repo, sub.id, %{issue_identifier: sub.identifier, phase: sub.state, parent: %{identifier: "TP-1"}})
  end

  # What makes each kind hold on the ticket in the store; what it arranges only in memory it returns.
  defp arrange("waiting_on_you") do
    {:ok, _question} = Questions.ask({:ticket, @repo, @id}, TransitionGuard.block_report_question("TP-1"), asked_by: %{kind: :run, name: "Claude", run_id: "run-1"}, at: @at)
    %{}
  end

  defp arrange("retrying"), do: %{retrying: %{@id => %{attempt: 1, error: "the agent hit its usage limit", delay_type: :usage_limit, due_at: @later}}}

  defp arrange("blocked_by_ticket") do
    {:ok, _pause} = Pauses.set({:ticket, @repo, @id}, Pauses.ticket_reason(:dependency, "TP-9"), at: @at)
    %{}
  end

  defp arrange("waiting_on_sub_tickets") do
    subs = [%{id: "a", identifier: "TP-2", state: "Done"}, %{id: "b", identifier: "TP-3", state: "QA"}]
    for record <- sub_records(subs), do: :ok = RunStore.put_ticket_state(record)
    :ok = RunStore.update_ticket_state(@id, %{phase: "Waiting on sub-tickets", phase_at: @at})
    %{}
  end

  defp arrange("waiting_for_provider") do
    skip = %{since: @at, reason: "you paused Anthropic, and no fallback of its run can take it", rule: :provider_pause, provider: "anthropic"}
    %{skipped: %{@id => skip}}
  end

  defp arrange("paused_by_rule") do
    reason = %{kind: :person, waits_on: %{action: "unblock"}, text: "Deploy freeze", releasable: true}
    {:ok, _pause} = Pauses.set({:ticket, @repo, @id}, reason, at: @at)
    %{}
  end

  defp arrange("waiting_for_ci") do
    :ok = RunStore.put_ticket_pr_watch(@repo, @id, "TP-1", watch(%{}))
    %{}
  end

  defp arrange("waiting_for_build") do
    reason = %{kind: :build, waits_on: %{commit: "cedfe01"}, text: "Holding for the build of cedfe01"}
    {:ok, _pause} = Pauses.set({:ticket, @repo, @id}, reason, at: @at)
    %{}
  end

  defp arrange("waiting_for_slot"), do: %{slot_waiting: %{@id => %{since: @at, reason: "work slots full"}}}
  defp arrange("working"), do: %{running: %{@id => %{run_kind: "implementation", started_at: @at}}}

  defp arrange("done") do
    :ok = RunStore.update_ticket_state(@id, %{phase: "Done", phase_at: @at})
    %{}
  end

  defp arrange("cancelled") do
    :ok = RunStore.update_ticket_state(@id, %{phase: "Canceled", phase_at: @at})
    %{}
  end

  # A phase Symphony has no run or wait for.
  defp arrange("unknown") do
    :ok = RunStore.update_ticket_state(@id, %{phase: "Human Review", phase_at: @at})
    %{}
  end

  defp stored_record, do: @id |> RunStore.get_ticket_state() |> TicketState.normalize()

  test "the catalog's kinds are the vocabulary's" do
    assert Types.catalog()["situation.changed"].required[:to] == {:enum, Situation.kinds()}
    assert Types.catalog()["situation.changed"].writers == [:machine]
    assert Types.agent_types("implementation") |> Enum.member?("situation.changed") == false
  end

  describe "the precedence" do
    test "each kind holds alone" do
      for kind <- Situation.kinds() do
        :ok = RunStore.clear()
        :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: @id, issue_identifier: "TP-1", phase: "In Progress"})
        facts = arrange(kind)

        assert Situation.read(stored_record(), live(facts)).kind == kind
      end
    end

    # `test/fixtures/api/situations.json` is what the Mac app's Situation line decodes: one ticket per
    # kind, each with the fields the API serves for that kind.
    test "the app's fixture holds every kind once, in the payload's shape" do
      fixture = Path.expand("../fixtures/api/situations.json", __DIR__) |> File.read!() |> Jason.decode!()
      samples = Map.new(fixture["issues"], &{&1["situation"]["kind"], &1["situation"]})

      assert Enum.sort(Map.keys(samples)) == Enum.sort(Situation.kinds())
      assert length(fixture["issues"]) == length(Situation.kinds())

      for kind <- Situation.kinds() do
        :ok = RunStore.clear()
        :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: @id, issue_identifier: "TP-1", phase: "In Progress"})
        facts = arrange(kind)
        served = Situation.read(stored_record(), live(facts)) |> Situation.payload() |> Jason.encode!() |> Jason.decode!()

        assert Enum.sort(Map.keys(samples[kind])) == Enum.sort(Map.keys(served)), kind
        assert served["kind"] == kind
      end
    end

    # One case per pair: the kind listed first wins, whichever was arranged last.
    # A live run reads as working over a wait on a ticket or a build, and an ended ticket as ended over any wait
    # (each its own test).
    for {first, index} <- Enum.with_index(Situation.kinds()),
        second <- Enum.drop(Situation.kinds(), index + 1),
        {first, second} not in [{"blocked_by_ticket", "working"}, {"waiting_for_build", "working"}],
        first == "working" or second not in ["done", "cancelled"] do
      test "#{first} goes before #{second}" do
        :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: @id, issue_identifier: "TP-1", phase: "In Progress"})
        low = arrange(unquote(second))
        high = arrange(unquote(first))

        assert Situation.read(stored_record(), live(Map.merge(low, high))).kind == unquote(first)
      end
    end

    test "SY-54: a ticket that ended reads its end, whatever it still waited on" do
      for {phase, ended} <- [{"Done", "done"}, {"Canceled", "cancelled"}, {"Duplicate", "cancelled"}],
          wait <- Situation.kinds() -- ["working", "done", "cancelled", "unknown", "waiting_on_sub_tickets"] do
        :ok = RunStore.clear()
        :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: @id, issue_identifier: "TP-1", phase: "In Progress"})
        facts = live(arrange(wait))
        :ok = RunStore.update_ticket_state(@id, %{phase: phase, phase_at: @at})

        assert {wait, Situation.read(stored_record(), facts).kind} == {wait, ended}
        assert {wait, Situation.headline(stored_record(), facts).kind} == {wait, ended}
        assert Situation.read(stored_record(), facts).and_more == 0
      end

      # The dependency its record names is still open.
      depending = record(%{phase: "Canceled", depends_on: [%{issue_id: "i-7", identifier: "TP-7", kind: :done}]})
      assert %{word: "Cancelled"} = Situation.compute(depending, [], live(), [%{issue_identifier: "TP-7", phase: "Todo"}])
    end

    test "a ticket paused on a Question and blocked by a ticket waits on you, and one more" do
      :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: @id, issue_identifier: "TP-1", phase: "In Progress"})
      arrange("blocked_by_ticket")
      arrange("waiting_on_you")

      assert %{kind: "waiting_on_you", and_more: 1} = Situation.read(stored_record(), live())
    end

    test "a reason the headline does not name is counted whole" do
      reasons = [%{kind: :ticket, waits_on: %{identifier: "TP-9"}}]
      retrying = live(arrange("retrying"))

      assert %{kind: "retrying", and_more: 1} = compute(record(%{pause: pause(reasons)}), [], retrying)
    end
  end

  describe "waits_for_slot?/2 (TP-1649)" do
    test "a ticket held for a slot, in line, or with every slot in use waits for one; a wait for CI or a free slot is none" do
      refute Situation.waits_for_slot?(live(), @id)
      assert Situation.waits_for_slot?(live(%{slot_waiting: %{@id => %{since: @at, reason: "no worker host is free"}}}), @id)
      refute Situation.waits_for_slot?(live(%{slot_waiting: %{@id => %{since: @at, ci_wait: true}}}), @id)
      assert Situation.waits_for_slot?(live(%{order: %{@id => %{position: 2, wait: nil, behind: "TP-9"}}}), @id)
      assert Situation.waits_for_slot?(live(%{limit: 1, running: %{"other" => %{run_kind: "implementation", started_at: @at}}}), @id)
      refute Situation.waits_for_slot?(live(%{limit: 2, running: %{"other" => %{run_kind: "implementation", started_at: @at}}}), @id)
    end
  end

  describe "names_wait?/3 (TP-1675)" do
    test "every wait kind names a wait; working, done, cancelled and not known name none" do
      for kind <- Situation.kinds() do
        :ok = RunStore.clear()
        :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: @id, issue_identifier: "TP-1", phase: "In Progress"})
        facts = live(arrange(kind))

        assert Situation.read(stored_record(), facts).kind == kind
        names_wait? = kind not in ~w(working done cancelled unknown)
        assert Situation.names_wait?(stored_record(), facts) == names_wait?, kind
      end
    end

    test "a provider at its reserve, or one no agent can sign in to, names a wait; so does a slot in line" do
      reserve = %{since: @at, reason: "Anthropic at its 70% reserve", rule: :usage_limit, provider: "anthropic", reserve: 70}
      assert Situation.names_wait?(record(), live(%{skipped: %{@id => reserve}}))

      sign_in = %{provider: "anthropic", cause: :sign_in, error: "Invalid API key", sign_in_since: @at}
      retry = %{attempt: 2, error: "the agent could not sign in", delay_type: :usage_limit, due_at: @later, sign_in: sign_in}
      assert Situation.names_wait?(record(), live(%{retrying: %{@id => retry}}))

      assert Situation.names_wait?(record(), live(%{order: %{@id => %{position: 2, wait: nil, behind: "TP-9"}}}))
    end

    test "a ticket nothing holds names no wait, even once the watcher found it silent: Not started is no wait" do
      decision = %{kind: :dispatch, rule: "R26", reason: "The rework run is next", decided_at: @at, outcome: :none}
      silent = %{since: @at, ticks: 3, bound: nil, reason: "R26 decided `dispatch`, but no run started and no wait is recorded"}
      pr_watch = watch(%{phase: :rework, ci: :green}, %{decision: decision, silent: silent})
      quiet = record(%{phase: "Rework", pr_watch: pr_watch})

      refute Situation.names_wait?(record(), live())
      refute Situation.names_wait?(quiet, live())
      refute Situation.names_wait?(nil, live())
    end
  end

  describe "headline/3" do
    # The events whose time is a kind's since: a run's end, the step a run works on, a push, a cancel.
    defp ledger! do
      events = [
        {"run.started", %{run_id: "run-3", run_kind: "implementation", run_number: 1}, [run_id: "run-3"]},
        {"step.started", %{step_id: "code", title: "Write the code", mode: "delegated"}, [run_id: "run-3"]},
        {"attempt.pushed", %{head: "abc1234", pr_url: "https://github.com/o/r/pull/741"}, [run_id: "run-3"]},
        {"run.ended", %{run_id: "run-3", exit: "normal"}, [run_id: "run-3"]},
        {"ticket.cancelled", %{from: "QA", to: "Canceled"}, [actor: %{kind: :person, name: "Director"}]}
      ]

      for {type, payload, opts} <- events do
        {:ok, _event} = TicketEvents.record(@repo, @id, type, payload, opts)
      end
    end

    defp headline_of_read(record, live), do: record |> Situation.read(live) |> Map.take([:kind, :since])

    test "gives every kind and its since as read/3 does, with a ledger" do
      for kind <- Situation.kinds() do
        :ok = RunStore.clear()
        :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: @id, issue_identifier: "TP-1", phase: "In Progress"})
        ledger!()
        facts = arrange(kind)

        assert Situation.headline(stored_record(), live(facts)) == headline_of_read(stored_record(), live(facts)), kind
        assert Situation.headline(stored_record(), live(facts)).kind == kind
      end
    end

    test "a ticket nothing holds reads its ledger only when its watcher waits on a run that ended" do
      ledger!()
      decision = %{kind: :wait, rule: "R9", owner: :agent, reason: "A run is working on the ticket", clears_when: "the run ends", since: @at}
      agent = record(%{phase: "QA", pr_watch: watch(%{phase: :qa, ci: :green}, %{decision: decision})})
      todo = record(%{phase: "Todo"})

      assert %{kind: "waiting_for_ci", since: since} = Situation.headline(agent, live())
      assert since == Situation.read(agent, live()).since
      refute since == @at

      assert Situation.headline(todo, live()) == headline_of_read(todo, live())
      assert Situation.headline(nil, live()) == headline_of_read(nil, live())
    end
  end

  test "what a dispatch pass said of a ticket before it ended never reads over its end" do
    paused = %{since: @at, reason: "Dispatch is paused by the operator", rule: :symphony_pause}
    provider = %{since: @at, reason: "you paused OpenRouter", rule: :provider_pause, provider: "openrouter"}
    pause = %{reason: "fixing", paused_at: @at}
    slot = %{@id => %{since: @at, reason: "work slots full"}}

    for skip <- [paused, provider], {phase, kind} <- [{"Done", "done"}, {"Canceled", "cancelled"}] do
      facts = live(%{skipped: %{@id => skip}, slot_waiting: slot, symphony_pause: pause})
      assert %{kind: ^kind} = compute(record(%{phase: phase}), [], facts)
      assert %{kind: waiting} = compute(record(), [], facts)
      assert waiting in ["paused_by_rule", "waiting_for_provider"]
    end
  end

  describe "waiting_for_provider (TP-1532)" do
    test "names the provider the Director paused, never a slot's or a rule's words" do
      skipped = %{@id => %{since: @at, reason: "you paused OpenRouter, and no fallback of its run can take it", rule: :provider_pause, provider: "openrouter"}}
      slot = %{@id => %{since: @at, reason: "work slots full"}}

      assert %{
               kind: "waiting_for_provider",
               word: "Waiting: you paused OpenRouter",
               cause: "The rework run runs on OpenRouter, and none of its fallbacks can take it.",
               next: "Starts when you resume OpenRouter.",
               since: @at,
               waits_on: %{provider: "openrouter"}
             } = compute(record(%{phase: "Rework"}), [], live(%{skipped: skipped, slot_waiting: slot}))
    end

    test "a ticket held because no agent can sign in says so, with the provider's message and since when (TP-1515)" do
      message = "Failed to authenticate. API Error: 403 Attention Required! | Cloudflare"

      skip = %{
        since: @later,
        reason: "The agent can't sign in to Claude",
        rule: :usage_limit,
        provider: "anthropic",
        cause: :sign_in,
        error: message,
        sign_in_since: @at
      }

      assert %{
               kind: "waiting_for_provider",
               word: "Waiting: the agent can't sign in to Anthropic",
               cause: cause,
               next: "Starts by itself once a sign-in to Anthropic works again.",
               since: @at,
               waits_on: %{provider: "anthropic"}
             } = compute(record(%{phase: "QA"}), [], live(%{skipped: %{@id => skip}}))

      assert cause =~ "no agent has been able to sign in to it since #{Situation.clock(@at)}. It answered: #{message}"

      # Without a message or a since it still reads in words, since the skip's own time.
      bare = %{skip | error: nil, sign_in_since: nil}
      assert %{cause: cause, since: @later} = compute(record(), [], live(%{skipped: %{@id => bare}}))
      assert cause == "The implementation run runs on Anthropic, and no agent has been able to sign in to it."
    end

    test "a retry held because no agent can sign in waits for the provider, never reads Retrying" do
      sign_in = %{provider: "anthropic", cause: :sign_in, error: "Invalid API key", sign_in_since: @at}
      retry = %{attempt: 2, error: "the agent could not sign in to Claude (Invalid API key)", delay_type: :usage_limit, due_at: @later, sign_in: sign_in}
      facts = live(%{retrying: %{@id => retry}})

      assert %{kind: "waiting_for_provider", word: "Waiting: the agent can't sign in to Anthropic", since: @at} = compute(record(), [], facts)
      assert %{@id => {false, false, false, nil, nil, nil}} = Situation.live_signature(facts)
    end

    test "a skip of another rule is no provider's" do
      skipped = %{@id => %{since: @at, reason: "Claude 5-hour limit reached", rule: :usage_limit}}
      assert %{kind: "paused_by_rule"} = compute(record(), [], live(%{skipped: skipped}))
    end
  end

  describe "waiting_on_you" do
    test "says who asked what, by the run's name in the ledger" do
      assert %{
               word: "Waiting on you",
               cause: "Code #3 asked: How should the times read.",
               next: "Answer below; the next run starts at once.",
               since: @at,
               waits_on: %{question_id: "q-1"}
             } = compute(record(%{questions: [question()]}), [started(3, "implementation")])
    end

    test "names any other asker" do
      assert compute(record(%{questions: [question()]})).cause =~ "A run asked:"
      assert compute(record(%{questions: [question(%{asked_by: %{kind: :person, name: "Director"}})]})).cause =~ "You asked:"
      assert compute(record(%{questions: [question(%{asked_by: %{kind: :rule, name: "The loop guard"}})]})).cause =~ "The loop guard asked:"
      assert compute(record(%{questions: [question(%{asked_by: nil, title: nil, question: nil})]})).cause == "Symphony asked: a question."
    end

    test "a question reason with no open question reads its line" do
      reasons = [%{kind: :question, waits_on: %{question_id: "q-9"}, text: "Waiting for your answer"}]

      situation = compute(record(%{pause: pause(reasons)}))

      assert %{kind: "waiting_on_you", cause: "Waiting for your answer.", waits_on: %{question_id: "q-9"}, and_more: 0} = situation
    end

    test "a ticket left in the retired Plan Review waits on nobody by its state: Symphony can't tell, and the Inbox lists it" do
      assert %{kind: "unknown", word: "Not known"} = compute(record(%{phase: "Plan Review"}))
    end
  end

  describe "retrying" do
    test "says why, which try and when" do
      due = @later
      facts = live(%{retrying: %{@id => %{attempt: 1, error: "the agent hit its usage limit\nmore", delay_type: :usage_limit, due_at: due}}})

      assert %{
               kind: "retrying",
               word: "Retrying",
               cause: "The run stopped: the agent hit its usage limit.",
               next: next,
               since: @later,
               retry: %{try: 2, of: 3, at: ^due}
             } = compute(record(), [event("run.ended", %{run_id: "run-3", exit: "failed"}, %{at: @later})], facts)

      assert next == "Try 2 of 3 starts at #{Situation.clock(due)}."
    end

    test "past the limit, with no time and no cause" do
      facts = live(%{retrying: %{@id => %{attempt: 3, error: nil, delay_type: nil, due_at: nil}}})

      assert %{cause: "The run stopped.", next: "Try 4 starts soon.", since: @at, retry: %{try: 4, of: nil, at: nil}} = compute(record(), [], facts)
    end

    test "a continuation or a wait is no retry" do
      for delay_type <- [:continuation, :linear_wait, :ci_wait] do
        facts = live(%{retrying: %{@id => %{attempt: 1, error: nil, delay_type: delay_type, due_at: nil}}})
        refute compute(record(), [], facts).kind == "retrying"
      end
    end
  end

  describe "blocked_by_ticket" do
    @reasons [%{kind: :ticket, waits_on: %{identifier: "TP-1251"}, text: "Waiting for TP-1251 to finish"}]

    test "names the blocker's phase from its own record" do
      situation = Situation.compute(record(%{pause: pause(@reasons)}), [], live(), [%{issue_identifier: "TP-1251", phase: "Code Review"}])

      assert %{word: "Blocked by TP-1251", cause: "It is in Code Review.", next: "Starts when TP-1251 lands.", since: @at, waits_on: %{ticket: "TP-1251"}, and_more: 0} = situation
    end

    test "a blocker that ended Canceled is never said to land" do
      situation = Situation.compute(record(%{pause: pause(@reasons)}), [], live(), [%{issue_identifier: "TP-1251", phase: "Canceled"}])

      assert %{cause: "It is in Canceled.", next: "Starts when the wait on TP-1251 lifts."} = situation
    end

    test "a ticket a run works on reads as working, whatever hold is still on it" do
      blocker = [%{issue_identifier: "TP-1251", phase: "Canceled"}]
      situation = Situation.compute(record(%{pause: pause(@reasons)}), [], live(arrange("working")), blocker)

      assert situation.kind == "working"
    end

    test "falls back on the reason's line, never on a blocker link an older build observed" do
      linked = record(%{pause: pause(@reasons), blockers: [%{id: "b", identifier: "TP-1251", state: "QA"}]})

      assert compute(linked).cause == "Waiting for TP-1251 to finish."
      assert compute(record(%{pause: pause(@reasons)})).cause == "Waiting for TP-1251 to finish."
    end

    test "read takes the blocker's phase from the records given, else from the store" do
      paused = record(%{pause: pause(@reasons)})
      blocker = record(%{issue_id: "issue-2", issue_identifier: "TP-1251", phase: "Merging"})

      assert Situation.read(paused, live(), [blocker]).cause == "It is in Merging."

      :ok = RunStore.put_ticket_state(blocker)
      assert Situation.read(paused, live()).cause == "It is in Merging."
    end
  end

  describe "blocked_by_ticket from a stored dependency" do
    @held %{since: @later, reason: "waiting for TP-7 to be done", rule: nil, gate: :depends_on}

    defp depending(dependencies), do: record(%{phase: "Todo", depends_on: dependencies})

    test "a ticket the dependency gate holds reads as blocked by the ticket it depends on, as a blocker does, never Not started" do
      held = live(%{skipped: %{@id => @held}})
      dependencies = [%{issue_id: "i-6", identifier: "TP-6", kind: :done}, %{issue_id: "i-7", identifier: "TP-7", kind: :done}]
      others = [%{issue_identifier: "TP-6", phase: "Done"}, %{issue_identifier: "TP-7", phase: "Code Review"}]

      assert %{
               kind: "blocked_by_ticket",
               word: "Blocked by TP-7",
               cause: "It is in Code Review.",
               next: "Starts when TP-7 lands.",
               since: @later,
               waits_on: %{ticket: "TP-7"}
             } = Situation.compute(depending(dependencies), [], held, others)

      # The same shape as a ticket paused on a blocker.
      paused = record(%{pause: pause([%{kind: :ticket, waits_on: %{identifier: "TP-7"}, text: "Waiting for TP-7 to finish"}])})
      blocker = Situation.compute(paused, [], live(), others)

      assert Map.take(blocker, [:kind, :word, :cause, :next, :waits_on]) ==
               Map.take(Situation.compute(depending(dependencies), [], held, others), [:kind, :word, :cause, :next, :waits_on])

      refute Situation.not_known?(depending(dependencies), held)
    end

    test "a ticket depended on that Symphony holds no record of reads as the gate's line" do
      held = live(%{skipped: %{@id => @held}})

      assert %{word: "Blocked by TP-7", cause: "Waiting for TP-7 to be done.", waits_on: %{ticket: "TP-7"}} =
               compute(depending([%{issue_id: "i-7", identifier: "TP-7", kind: :done}]), [], held)
    end

    test "a released dependency whose ticket is Done waits for a Symphony update that includes it" do
      held = live(%{skipped: %{@id => %{@held | reason: "waiting for a Symphony update that includes TP-7"}}})

      assert %{
               kind: "blocked_by_ticket",
               word: "Blocked by TP-7",
               cause: "Waiting for a Symphony update that includes TP-7.",
               next: "Starts when a Symphony update includes TP-7.",
               waits_on: %{ticket: "TP-7"}
             } =
               [%{issue_id: "i-7", identifier: "TP-7", kind: :released}]
               |> depending()
               |> Situation.compute([], held, [%{issue_identifier: "TP-7", phase: "Done"}])
    end

    test "SY-109: a hold no pass took back ends once every ticket it depends on is Done, and the ticket reads what it waits on now" do
      full = live(%{skipped: %{@id => @held}, slot_waiting: %{@id => %{since: @at, reason: "work slots full"}}})
      dependencies = for n <- [6, 7], do: %{issue_id: "i-#{n}", identifier: "TP-#{n}", kind: :done}
      others = fn phase -> [%{issue_identifier: "TP-6", phase: "Done"}, %{issue_identifier: "TP-7", phase: phase}] end

      assert %{word: "Blocked by TP-7"} = Situation.compute(depending(dependencies), [], full, others.("Merging"))
      assert %{kind: "waiting_for_slot"} = Situation.compute(depending(dependencies), [], full, others.("Done"))
      # A dependency removed since holds nothing either.
      assert %{kind: "waiting_for_slot"} = compute(depending([]), [], full)

      # Read from the store, as the ticket's page reads it.
      :ok = RunStore.put_ticket_state(record(%{issue_id: "i-6", issue_identifier: "TP-6", phase: "Done"}))
      :ok = RunStore.put_ticket_state(record(%{issue_id: "i-7", issue_identifier: "TP-7", phase: "Done"}))
      assert Situation.read(depending(dependencies), full).kind == "waiting_for_slot"
    end

    test "a hold on a dependency with no identifier names another ticket" do
      held = live(%{skipped: %{@id => @held}})
      assert %{word: "Blocked by another ticket"} = compute(depending([%{issue_id: "i-8", identifier: nil, kind: :done}]), [], held)
    end

    test "Home and the dispatch order read a held ticket as blocked by the ticket it depends on" do
      dependency = record(%{issue_id: "i-7", issue_identifier: "TP-7", phase: "In Progress"})
      held = depending([%{issue_id: "i-7", identifier: "TP-7", kind: :done}])
      :ok = RunStore.put_ticket_state(dependency)
      :ok = RunStore.put_ticket_state(held)
      live = live(%{skipped: %{@id => @held}})

      assert %{kind: "blocked_by_ticket", word: "Blocked by TP-7", cause: "It is in In Progress.", waits_on: %{ticket: "TP-7"}} =
               Situation.read(held, live, [held, dependency])
    end
  end

  describe "waiting_on_sub_tickets" do
    @subs [
      %{id: "a", identifier: "TP-2", state: "Done"},
      %{id: "b", identifier: "TP-3", state: "QA"},
      %{id: "c", identifier: "TP-4", state: "Canceled"},
      %{id: "d", identifier: "TP-5", state: "Todo"},
      %{id: "e", identifier: "TP-6", state: nil}
    ]

    test "MOT-70: a parent waiting on its sub-tickets says so, how many are done and which are open" do
      assert %{
               kind: "waiting_on_sub_tickets",
               word: "Waiting on its sub-tickets",
               cause: "2 of 5 done.",
               next: "It moves on when every sub-ticket has ended.",
               since: @at,
               waits_on: %{sub_tickets: ["TP-3", "TP-5", "TP-6"]}
             } = compute(record(%{phase: "Waiting on sub-tickets"}), [], live(), sub_records(@subs))
    end

    test "a list of sub-issues an older build stored on the record is not read: the sub-tickets' own records say their state" do
      stale = record(%{phase: "Waiting on sub-tickets", sub_issues: [%{id: "a", identifier: "TP-2", state: "Todo"}]})
      :ok = RunStore.put_ticket_state(stale)
      subs = [%{id: "a", identifier: "TP-2", state: "Done"}, %{id: "b", identifier: "TP-3", state: "QA"}]
      for sub <- sub_records(subs), do: :ok = RunStore.put_ticket_state(sub)

      # With the records the caller read, and with the store's when it read none.
      assert %{kind: "waiting_on_sub_tickets", cause: "1 of 2 done.", waits_on: %{sub_tickets: ["TP-3"]}} = Situation.read(stale, live(), RunStore.list_all_ticket_states())
      assert %{kind: "waiting_on_sub_tickets", cause: "1 of 2 done.", waits_on: %{sub_tickets: ["TP-3"]}} = Situation.read(stale, live())
      refute Situation.not_known?(stale, live())

      :ok = SymphonyElixir.TicketSignals.record_phase(@repo, "b", "Done")
      refute Situation.read(stale, live()).kind == "waiting_on_sub_tickets"
    end

    test "the dispatch pass's hold for its sub-tickets is the wait, whatever the record knows of them" do
      held = live(%{skipped: %{@id => %{since: @later, reason: "waiting on its sub-tickets", rule: nil, gate: :sub_tickets}}})

      assert %{kind: "waiting_on_sub_tickets", cause: "Its sub-tickets are still open.", since: @later, waits_on: %{sub_tickets: []}} =
               compute(record(%{phase: "Waiting on sub-tickets"}), [], held)

      assert %{kind: "waiting_on_sub_tickets", cause: "2 of 5 done."} = compute(record(%{phase: "In Progress"}), [], held, sub_records(@subs))
    end

    test "a ticket the pass holds for its sub-tickets reads them from the store when the caller read no records" do
      held = live(%{skipped: %{@id => %{since: @later, reason: "waiting on its sub-tickets", rule: nil, gate: :sub_tickets}}})
      parent = record(%{phase: "In Progress"})
      :ok = RunStore.put_ticket_state(parent)
      for sub <- sub_records(@subs), do: :ok = RunStore.put_ticket_state(sub)

      assert %{kind: "waiting_on_sub_tickets", cause: "2 of 5 done."} = Situation.read(parent, held)
    end

    test "a ticket blocked by a ticket reads that first" do
      reasons = [%{kind: :ticket, waits_on: %{identifier: "TP-9"}, text: "Waiting for TP-9 to finish"}]

      assert compute(record(%{phase: "Waiting on sub-tickets", pause: pause(reasons)}), [], live(), sub_records(@subs)).kind == "blocked_by_ticket"
    end

    test "a plan whose sub-tickets all ended has its epic review next" do
      ended = %{phase: "Waiting on sub-tickets", labels: ["plan"]}
      subs = sub_records([%{id: "a", identifier: "TP-2", state: "Done"}])

      assert %{kind: "waiting_for_slot", word: "Starting", cause: "The epic review is next and a slot is free."} = compute(record(ended), [], live(), subs)
      assert %{word: "Starting", cause: "The epic review is next and a slot is free."} = compute(record(%{phase: "Epic Review"}))
    end

    test "MOT-93: a merged ticket that is no plan, whose sub-tickets all ended, is closing, never has its epic review next" do
      ended = %{phase: "Waiting on sub-tickets", labels: ["improvement"]}
      subs = sub_records([%{id: "a", identifier: "TP-2", state: "Canceled"}])
      :ok = RunStore.put_merged_wait(@id)
      held = live(%{skipped: %{@id => %{since: @later, reason: "waiting on its sub-tickets", rule: nil, gate: :sub_tickets}}})

      closing = %{
        kind: "waiting_for_ci",
        word: "Closing",
        cause: "Every sub-ticket has ended, so Symphony moves it to Done; no run is needed.",
        next: "It moves to Done on the next poll.",
        since: @at
      }

      for live <- [live(), held] do
        situation = compute(record(ended), [], live, subs)
        assert Map.take(situation, Map.keys(closing)) == closing
        refute situation.cause =~ "epic review"
      end

      # One still open keeps it waiting on it.
      open = sub_records([%{id: "a", identifier: "TP-2", state: "In Progress"}])
      assert %{kind: "waiting_on_sub_tickets", waits_on: %{sub_tickets: ["TP-2"]}} = compute(record(ended), [], live(), open)
    end

    test "a ticket that is no plan a person moved to Waiting on sub-tickets has no run next and is not closing" do
      ended = %{phase: "Waiting on sub-tickets", labels: []}

      subs = sub_records([%{id: "a", identifier: "TP-2", state: "Done"}])

      assert %{kind: "unknown", word: "Not known"} = compute(record(ended), [], live(), subs)
    end
  end

  describe "paused_by_rule" do
    test "reads the reason and what lifts it" do
      reasons = [%{kind: :person, waits_on: %{action: "unblock"}, text: "Deploy freeze"}]

      situation = compute(record(%{pause: pause(reasons)}))

      assert %{word: "Paused", cause: "Deploy freeze.", next: "Starts when you unblock it.", since: @at, waits_on: %{action: "unblock"}} = situation
    end

    test "an environment's reason clears by itself" do
      reasons = [%{kind: :environment, waits_on: %{condition: "usage_limit"}, text: "The usage limit is reached."}]

      assert %{cause: "The usage limit is reached.", next: "Starts when that clears."} = compute(record(%{pause: pause(reasons)}))
    end

    test "a ticket held for its repository's WORKFLOW.md names what is unknown in it, and what starts it" do
      text = "The WORKFLOW.md of web can't be rendered: unknown variable `run.phase`"
      reasons = [%{kind: :environment, waits_on: %{condition: "workflow_render:ab12"}, text: text}]

      assert %{
               kind: "paused_by_rule",
               word: "Invalid WORKFLOW.md",
               cause: "The WORKFLOW.md of web can't be rendered: unknown variable `run.phase`.",
               next: "It starts once a push to its repository's base branch fixes it, or a Symphony update does."
             } = compute(record(%{pause: pause(reasons)}))
    end

    test "Backlog waits for a person's move" do
      assert %{kind: "paused_by_rule", cause: "It is in Backlog.", next: "Starts when you move it to Todo."} = compute(record(%{phase: "Backlog"}))
    end

    defp skip(reason, rule, gate \\ nil), do: live(%{skipped: %{@id => %{since: @later, reason: reason, rule: rule, gate: gate}}})

    test "a rule's skip says what passed it over and what lifts it" do
      assert %{kind: "paused_by_rule", cause: "Dispatch is paused: Deploy freeze.", next: "Starts when you resume dispatch.", since: @later} =
               compute(record(), [], skip("Dispatch is paused: Deploy freeze", :symphony_pause))

      assert compute(record(), [], skip("the repository is paused by you", :repository_pause)).next == "Starts when you resume the repository."

      budgets = [:usage_limit, :token_budget, :workspace_quota, :daily_budget]
      settings = [:priority, :reviewer_off, :no_repo_key, :not_assigned]

      for rule <- budgets ++ settings do
        assert %{kind: "paused_by_rule", next: "Starts when that clears."} = compute(record(), [], skip("a rule", rule))
      end

      assert compute(record(), [], live(%{skipped: %{@id => %{rule: :priority}}})).cause == "Dispatch passed over it."
    end

    test "a skip no rule is behind is told by what the ticket waits on" do
      running = %{running: %{@id => %{run_kind: "implementation", started_at: @at}}}

      assert compute(record(), [], Map.merge(skip("already running", nil, :running), running)).kind == "working"

      assert %{kind: "working", word: "Starting", cause: "The implementation run is starting.", since: @later} =
               compute(record(), [], skip("claimed by a retry or a Linear update in flight", nil, :claimed))

      pending = record(%{phase: "Code Review", pr_watch: watch(%{})})
      assert compute(pending, [], skip("the PR watcher (R27): The head is not green", nil, :watch)).kind == "waiting_for_ci"
      assert compute(record(%{phase: "Done"}), [], skip("Done is a terminal state", nil, :not_candidate)).kind == "done"
      assert compute(record(%{phase: "Canceled"}), [], skip("Canceled is a terminal state", nil, :not_candidate)).kind == "cancelled"
    end

    test "a rule stops dispatch and nothing else: a ticket a run works on is working" do
      facts = Map.merge(skip("the repository is paused by you", :repository_pause), %{running: %{@id => %{run_kind: "implementation", started_at: @at}}})

      assert compute(record(), [], facts).kind == "working"
    end

    test "a rule's skip goes before the ticket's wait for a build, which it counts" do
      reasons = [%{kind: :build, waits_on: %{commit: "cedfe01"}, text: "Holding for a build"}]

      assert %{kind: "paused_by_rule", and_more: 1} = compute(record(%{pause: pause(reasons)}), [], skip("the repository is paused by you", :repository_pause))
      assert compute(record(%{pause: pause(reasons)}), [], skip("Holding for a build", nil, :paused)).kind == "waiting_for_build"
    end

    test "a slot wait under Symphony's pause is paused: no slot starts it" do
      slot = %{slot_waiting: %{@id => %{since: @at, reason: "work slots full"}}}

      assert %{kind: "paused_by_rule", cause: "Dispatch is paused: Deploy freeze.", next: "Starts when you resume dispatch.", since: @later} =
               compute(record(), [], live(Map.put(slot, :symphony_pause, %{reason: "Deploy freeze", paused_at: @later})))

      assert compute(record(), [], live(Map.put(slot, :symphony_pause, %{}))).cause == "Dispatch is paused."
    end
  end

  describe "a ticket the dispatch pass passed over" do
    defp gate_skip(gate, reason), do: live(%{skipped: %{@id => %{since: @later, reason: reason, rule: nil, gate: gate}}})

    # Every gate no rule is behind, as `SymphonyElixir.Orchestrator` names it, with the kind and word
    # a ticket nothing else holds reads from it.
    @gates [
      {:sub_tickets, "waiting on its sub-tickets", "waiting_on_sub_tickets", "Waiting on its sub-tickets"},
      {:instructions_hold, "Holding for the build of d1dffa9: the instructions on main need it", "waiting_for_build", "Waiting for a build"},
      {:update_hold, "Waiting for a Symphony update that includes MT-5's fix", "waiting_for_build", "Waiting for a build"},
      {:merging_ci, "held in Merging until CI settles on abc1234", "waiting_for_ci", "Waiting for CI"},
      {:watch, "the PR watcher (R27): The head is not green", "waiting_for_ci", "Reading the PR"},
      {:running, "already running", "working", "Working"},
      {:claimed, "claimed by a retry or a Linear update in flight", "working", "Starting"},
      {:not_candidate, "\"Human Review\" is not an active state", "paused_by_rule", "Paused"},
      {:dropped, "not started: the issue read again before dispatch was no longer dispatchable, or no worker was free", "unknown", "Not started"},
      {:settle, "waiting for its relations: Linear created it a moment ago", "waiting_for_ci", "Waiting on Linear"},
      {:no_clone, "its repository names no clone on this Mac for runs on hosts (workspace.source or workspace.repo)", "paused_by_rule", "No clone"},
      {:clone_missing, "its repository's clone /Users/me/web is not on this Mac: it is not a git checkout", "paused_by_rule", "Clone missing"},
      {:no_manifest, "its repository has no .symphony/manifest.yml", "paused_by_rule", "No manifest"},
      {:invalid_manifest, "Symphony does not take the .symphony/manifest.yml on its repository's base branch: #/apps: Schema does not allow additional properties.", "paused_by_rule",
       "Invalid manifest"},
      {:start_refused, "host linux-vm refuses its runs: this host has no runner cache", "paused_by_rule", "Host refuses runs"},
      {:host_stopped, "host linux-vm is stopped, by Tony", "paused_by_rule", "Host stopped"},
      {:host_updating, "host linux-vm is updating its agent to the build Symphony serves", "waiting_for_build", "Host updating"},
      {:no_linux_host, "no enrolled host takes linux runs", "paused_by_rule", "No host for linux"},
      {:no_macos_host, "no enrolled host takes macos runs", "paused_by_rule", "No host for macos"},
      {:no_platform, "its host reports no platform to fetch the runner for", "paused_by_rule", "No host platform"},
      {:runner_building, "Symphony is building the Linux runner for this version · since 09:12", "waiting_for_build", "Building the runner"},
      {:runner_build_failed, "Symphony couldn't build the Linux runner: docker: cannot connect. It tries again at 09:22", "waiting_for_build", "Runner build failed"},
      {:no_runner, "This Symphony build has no runner for Linux. Update Symphony", "waiting_for_build", "No runner in this build"},
      {:no_claude_code, "its host is fetching Claude Code #{SymphonyElixir.ClaudeCode.Release.version()}", "waiting_for_build", "No Claude Code"},
      {:claude_code_mismatch, "Claude Code 2.1.337 from Anthropic does not match the checksum Symphony pins", "paused_by_rule", "Claude Code checksum mismatch"},
      {:no_pull_credential, "Symphony can't pull the run image", "paused_by_rule", "No image pull credential"},
      {:pull_credential_refused, "ghcr.io refused the image pull credential; replace it in Settings › Infrastructure › Run image", "paused_by_rule", "Image pull credential refused"},
      {:pull_credential_unreadable, "Symphony can't pull the run image: Symphony can't read its saved secrets.", "paused_by_rule", "Saved secrets unreadable"},
      {:symphony_not_https, "Symphony's configured address for hosts, http://mac.example:4000, is not https; a sandbox reaches Symphony only over HTTPS", "paused_by_rule", "Symphony not on HTTPS"},
      {:claude_not_connected, "Claude is not connected, so Symphony has no token to hand to runs on hosts", "paused_by_rule", "Claude not connected"},
      {:claude_connection_expired, "Symphony's Claude connection has expired, so runs on hosts get no token", "paused_by_rule", "Claude connection expired"},
      {nil, "a reason from an older Symphony", "unknown", "Not started"}
    ]

    test "no skip reads as waiting for a slot, with a slot free or every slot in use" do
      # The watcher's record names a run, so only the gate says it is held.
      decided = %{kind: :dispatch, rule: "R27", args: %{phase: :qa}, reason: "The head is green", since: @at}

      for {gate, reason, kind, word} <- @gates,
          phase <- ["Todo", "In Progress", "QA"],
          running <- [%{}, %{"a" => %{}, "b" => %{}, "c" => %{}, "d" => %{}}] do
        record =
          if phase == "QA",
            do: record(%{phase: phase, pr_watch: watch(%{ci: :green}, %{decision: decided})}),
            else: record(%{phase: phase})

        situation = compute(record, [], %{gate_skip(gate, reason) | running: running})
        state = inspect({gate, phase, map_size(running)})

        refute situation.kind == "waiting_for_slot", state
        refute situation.word == "Waiting for a slot", state

        assert %{kind: ^kind, word: ^word} = situation, state
      end
    end

    test "each says the skip's reason, from when it began" do
      for {gate, reason, _kind, _word} <- @gates, gate not in [:sub_tickets, :running, :claimed, :settle] do
        situation = compute(record(), [], gate_skip(gate, reason))

        assert situation.since == @later, inspect(gate)
        assert situation.cause =~ String.slice(reason, 1..20), inspect(gate)
      end
    end

    test "a run held for its runner reads in plain words, the reason line whole, and nothing after it" do
      assert %{kind: "waiting_for_build", word: "Building the runner", cause: "Symphony is building the Linux runner for this version · since 09:12.", next: nil} =
               compute(record(), [], gate_skip(:runner_building, "Symphony is building the Linux runner for this version · since 09:12"))

      assert %{word: "Runner build failed", cause: "Symphony couldn't build the Linux runner: docker: cannot connect. It tries again at 09:22.", next: nil} =
               compute(record(), [], gate_skip(:runner_build_failed, "Symphony couldn't build the Linux runner: docker: cannot connect. It tries again at 09:22"))

      assert %{word: "No runner in this build", cause: "This Symphony build has no runner for Linux. Update Symphony.", next: nil} =
               compute(record(), [], gate_skip(:no_runner, "This Symphony build has no runner for Linux. Update Symphony"))
    end

    test "a ticket whose plan is drafted and traced reads so, with the round, until its first run" do
      running = live(arrange("working"))
      conducting = event("run.started", %{run_id: "conductor-1", run_kind: "conductor", junction: "grooming"})
      draft = event("plan.drafted", %{began_at: "2026-11-01T00:00:00Z", summary: "One change.", checks: []}, %{id: "e1"})
      gap = %{id: "g1", segment: "p1", missing: "The store.", would_cause: "Lost.", suggested_fix: "Add.", severity: "major", needs_director: false}
      traced = event("plan.traced", %{draft_id: "e1", segments: [], gaps: [gap], earlier: []}, %{id: "e2"})

      assert %{kind: "working", word: "Tracing the plan", cause: "Round 1 of the plan's trace.", next: "The first run starts once the plan is written."} =
               compute(record(), [conducting], running)

      assert %{word: "Tracing the plan", cause: "Round 2 of the plan's trace."} = compute(record(), [draft, traced], running)
      # Planned, or working: the words of a run.
      refute compute(record(), [draft, traced, event("plan.written", %{version: 1})], running).word == "Tracing the plan"
      refute compute(record(), [started(1, "implementation")], running).word == "Tracing the plan"
    end

    test "a ticket its Conductor works on outside any dispatch says so, over what the last pass said of its next run" do
      turn = &live(Map.merge(%{conductor_turns: %{@id => %{started_at: @at, junction: nil, continues: false}}}, &1))
      conducting = &event("run.started", %{run_id: "conductor-#{&1}", run_kind: "conductor", junction: &1})
      planned = event("plan.written", %{version: 1})

      for {junction, cause} <- [
            {"message", "The Conductor is answering what was written to it."},
            {"child_message", "The Conductor is reading a message on one of its sub-tickets."},
            {"sub_ticket_ended", "The Conductor is reading the sub-ticket that ended."},
            {"final_check", "The Conductor is making the final check of its plan."},
            {"before_merge", "The Conductor is reading the result before it merges."},
            {"another", "The Conductor is working on it."}
          ] do
        assert %{kind: "working", word: "With the Conductor", cause: ^cause, next: "It goes on once the Conductor is done.", since: @at} =
                 compute(record(), [planned, conducting.(junction)], turn.(%{}))
      end

      # Grooming and its trace, in the words of a dispatch's.
      for junction <- ["grooming", "plan_trace"] do
        assert %{word: "Tracing the plan", next: "The Conductor answers the message once the plan is written."} = compute(record(), [conducting.(junction)], turn.(%{}))
      end

      held = [
        %{skipped: %{@id => %{since: @later, reason: "the Conductor reads it", rule: nil, gate: :conductor_turn}}},
        %{skipped: %{@id => %{since: @later, reason: "low is not in tickets.priorities", rule: :priority, gate: nil}}},
        %{skipped: %{@id => %{since: @later, reason: "paused", rule: :provider_pause, gate: nil, provider: "anthropic"}}},
        %{slot_waiting: %{@id => %{since: @later, reason: "every slot is taken"}}}
      ]

      for facts <- held, do: assert(%{kind: "working"} = compute(record(), [conducting.("grooming")], turn.(facts)))
      # A ticket's run says what is true of it, whoever else reads its messages.
      assert compute(record(), [started(1, "implementation"), conducting.("message")], turn.(arrange("working"))).word != "With the Conductor"
    end

    test "a Conductor turn that lifts no hold of the ticket never reads over it" do
      turn = %{conductor_turns: %{@id => %{started_at: @at, junction: nil, continues: true}}}
      skip = &Map.put(turn, :skipped, %{@id => %{since: @later, reason: "held", rule: nil, gate: &1}})

      # Backlog is no wait of the turn: the ticket reads what works on it, and Backlog again after.
      assert compute(record(%{phase: "Backlog"}), [], live(turn)).kind == "working"
      assert %{kind: "paused_by_rule", cause: "It is in Backlog."} = compute(record(%{phase: "Backlog"}), [], live())
      assert compute(record(%{questions: [question()]}), [], live(turn)).kind == "waiting_on_you"
      assert compute(record(), [], live(skip.(:sub_tickets))).kind == "waiting_on_sub_tickets"
      assert compute(record(%{phase: "Merging"}), [], live(Map.put(turn, :slot_waiting, %{@id => %{since: @later, ci_wait: true}}))).kind == "waiting_for_ci"
      assert compute(record(%{phase: "Done"}), [], live(turn)).kind == "done"
    end

    test "a Conductor turn counts once a run of it started, or when it goes on from the turn before" do
      facts = &live(%{conductor_turns: %{@id => %{started_at: @later, junction: nil, continues: &1}}})
      # A run an earlier turn left on the ledger is not this one's.
      earlier = event("run.started", %{run_id: "conductor-1", run_kind: "conductor", junction: "message"})

      assert compute(record(), [earlier], facts.(false)).kind == "waiting_for_slot"
      assert %{kind: "working", since: @later} = compute(record(), [earlier], facts.(true))
    end

    test "a list's headline and the watcher's read know a Conductor turn from the ticket's ledger" do
      :ok = RunStore.put_ticket_state(record())
      facts = live(%{conductor_turns: %{@id => %{started_at: @at, junction: nil, continues: false}}})
      refute Situation.names_wait?(record(), facts)
      {:ok, _started} = TicketEvents.record(@repo, @id, "run.started", %{run_id: "conductor-1", run_kind: "conductor", junction: "message"}, run_id: "conductor-1", at: @later)

      assert Situation.headline(record(), facts) == %{kind: "working", since: @later}
      # Its next run waits for the turn, so it is no silent wait.
      assert Situation.names_wait?(record(), facts)
      refute Situation.not_known?(record(), facts)
    end

    test "a run whose plan's checks step waits for the Conductor says so, and which checks" do
      check = &%{id: &1, kind: "outcome", statement: "#{&1} holds.", proof: "test", type: "test"}
      plan = event("plan.written", %{version: 1, checks: [check.("c1"), check.("c2")]}, %{id: "p1"})
      started = started(1, "implementation")
      run_id = started.payload.run_id
      ask = &event("check.waiver_requested", %{check_id: &1, reason: "Only a real build shows it."}, %{id: "ask-#{&1}", run_id: run_id})
      step = event("step.started", %{step_id: "plan_checks", title: "The plan's checks are proved", mode: "machine"}, %{id: "s1", run_id: run_id})
      running = live(arrange("working"))

      assert %{kind: "working", word: "Waiting on the Conductor to decide on a check", cause: cause, next: "The run goes on once the Conductor answers.", step: %{id: "plan_checks"}} =
               compute(record(), [plan, started, ask.("c1"), step], running)

      assert cause =~ "says nothing can prove check c1 of the plan, and asked the Conductor to waive it."
      assert compute(record(), [plan, started, ask.("c1"), ask.("c2"), step], running).cause =~ "checks c1, c2 of the plan, and asked the Conductor to waive them."

      waived = event("check.waived", %{check_id: "c1", reason: "Fine."}, %{id: "w1"})
      assert compute(record(), [plan, started, ask.("c1"), step, waived], running).word == "Working on the plan_checks step"
    end

    test "a run held for want of an image pull credential says where to add it" do
      assert %{word: "No image pull credential", cause: "Symphony can't pull the run image.", next: "Add the pull credential in Settings › Infrastructure."} =
               compute(record(), [], gate_skip(:no_pull_credential, "Symphony can't pull the run image"))
    end

    test "a run held for want of a Claude connection says where to connect it" do
      assert %{kind: "paused_by_rule", word: "Claude not connected", next: "Connect Claude on the Providers page"} =
               compute(record(), [], gate_skip(:claude_not_connected, "Claude is not connected"))

      assert %{kind: "paused_by_rule", word: "Claude connection expired", next: "Reconnect Claude on the Providers page"} =
               compute(record(), [], gate_skip(:claude_connection_expired, "Symphony's Claude connection has expired"))
    end

    test "a run whose host has no place for it but for GitHub, or too little memory, waits for a slot and says which" do
      for {gate, reason, word, cause} <- [
            {:place_kept_for_github, "linux-1 keeps its free room for GitHub jobs", "Room kept for GitHub jobs", "Linux-1 keeps its free room for GitHub jobs."},
            {:mac_full, "mac runs as many macOS VMs as macOS allows at once", "Mac full", "Mac runs as many macOS VMs as macOS allows at once."},
            {:mac_place_for_github, "GitHub jobs before it in the queue take mac's next place", "GitHub jobs first", "GitHub jobs before it in the queue take mac's next place."},
            {:low_memory, "linux-1 is low on memory (1.8 GB free, a run needs 3)", "Host low on memory", "Linux-1 is low on memory (1.8 GB free, a run needs 3)."},
            {:host_resizing, "host linux-1 takes no new run until it has its new size, once the runs on it end", "Host resizing",
             "Host linux-1 takes no new run until it has its new size, once the runs on it end."}
          ] do
        assert %{kind: "waiting_for_slot", word: ^word, cause: ^cause, since: @later} = compute(record(), [], gate_skip(gate, reason))
      end
    end

    test "a run whose hosts are all full waits for a slot: Host full" do
      assert %{kind: "waiting_for_slot", word: "Host full", cause: "Every host that takes its runs is full.", since: @later} =
               compute(record(), [], gate_skip(:no_free_slot, "every host that takes its runs is full"))
    end

    test "a run that needs a capability no host has is paused, its word naming the capability" do
      assert %{kind: "paused_by_rule", word: "No host with android-emulator", cause: "No enrolled host has what its run needs.", since: @later} =
               compute(record(), [], gate_skip(:no_capable_host, "No host with android-emulator"))

      assert %{word: "No host with what it needs"} = compute(record(), [], gate_skip(:no_capable_host, nil))
    end

    test "a ticket whose run lives on a host works there; one whose run's end waits waits on GitHub" do
      assert %{kind: "working", word: "Working on a host", cause: "Its run works on host h1.", since: @later} =
               compute(record(), [], gate_skip(:host_run, "its run works on host h1"))

      assert %{kind: "waiting_for_ci", word: "Waiting on GitHub", cause: "Its run's end waits on GitHub: CI runs on the run's head."} =
               compute(record(), [], gate_skip(:host_run_awaiting, "its run's end waits on GitHub: CI runs on the run's head"))
    end

    test "a claim on a retry that waits on Linear says so, and when it starts again" do
      facts = gate_skip(:claimed, "claimed by a retry or a Linear update in flight")
      waiting = %{facts | retrying: %{@id => %{attempt: 1, error: "waiting for Linear: :timeout\nmore", delay_type: :linear_wait, due_at: @later}}}

      assert %{kind: "waiting_for_ci", word: "Waiting on Linear", cause: "Waiting for Linear: :timeout.", next: next} = compute(record(), [], waiting)
      assert next == "It starts again at #{Situation.clock(@later)}."

      silent = %{facts | retrying: %{@id => %{attempt: 1, error: nil, delay_type: :linear_wait, due_at: nil}}}
      assert %{cause: "Linear did not answer.", next: "It starts again soon."} = compute(record(), [], silent)

      # A claim on a ticket whose phase has no run of its own names none.
      assert %{word: "Starting", cause: "A run is starting."} = compute(record(%{phase: "Human Review"}), [], facts)
    end

    test "a skip with no reason says dispatch passed over it" do
      assert compute(record(), [], live(%{skipped: %{@id => %{gate: :dropped}}})).cause == "Dispatch passed over it."
    end

    test "the watcher's gate under Symphony's pause is the pause" do
      decided = %{kind: :dispatch, rule: "R27", args: %{phase: :qa}, reason: "The head is green", since: @at}
      paused = %{gate_skip(:watch, "the PR watcher (R27): x") | symphony_pause: %{reason: "Deploy freeze"}}

      held = record(%{phase: "QA", pr_watch: watch(%{phase: :qa, ci: :green}, %{decision: decided})})

      assert %{kind: "paused_by_rule", word: "Paused"} = compute(held, [], paused)
    end

    test "a skipped ticket is not listed as one Symphony can tell nothing of, but the watcher's gate is read from its record" do
      refute Situation.not_known?(record(%{phase: "Human Review"}), gate_skip(:not_candidate, "\"Human Review\" is not an active state"))
      assert Situation.not_known?(record(%{phase: "Human Review"}), gate_skip(:watch, "the PR watcher: x"))
    end
  end

  test "a ticket whose pause was lifted no longer reads paused, though no dispatch pass went by it since" do
    skipped = live(%{skipped: %{@id => %{since: @later, reason: "stopped by you at 11:04", rule: nil, gate: :paused}}})
    lifted = record(%{phase: "In Progress", pause: nil})
    assert compute(lifted, [], skipped) == compute(lifted, [], live(%{}))
    refute compute(lifted, [], skipped).kind in ["paused_by_rule", "not_known"]
  end

  describe "a wait for CI on a commit" do
    test "TP-1381: an epic review held for CI on main names the commit and the workflows still running" do
      workflows = [%{workflow_name: "backend-ci"}, %{workflow_name: "macos"}]
      reason = MainCi.reason("main", "b98572e58594deadbeef", workflows)
      held = record(%{phase: "Epic Review", pause: pause([reason])})
      skipped = live(%{skipped: %{@id => %{since: @later, reason: reason.text, rule: nil, gate: :paused}}})

      assert %{
               kind: "waiting_for_ci",
               word: "Waiting for CI",
               cause: "Waiting for CI on main at b98572e58594: backend-ci, macos still running.",
               next: "The epic review starts when CI finishes.",
               since: @at,
               waits_on: %{condition: "ci_wait:b98572e58594", head: "b98572e58594deadbeef"},
               and_more: 0
             } = compute(held, [], skipped)
    end

    test "a wait past its limit reads as the wait for CI, never as a rule's pause" do
      held = record(%{phase: "In Progress", pause: pause([CiWait.reason("abc1234def5678")])})

      assert %{kind: "waiting_for_ci", cause: "Waiting for CI on abc1234def56 to finish.", next: "The implementation run starts when CI finishes."} = compute(held)
      assert compute(%{held | phase: "Human Review"}).next == "The next run starts when CI finishes."
    end

    test "TP-1381: a run that ended on CI still running waits for CI, and says when it starts again" do
      error = "waiting for CI on b98572e58594: backend-ci still running"
      facts = live(%{retrying: %{@id => %{attempt: 1, error: error, delay_type: :ci_wait, due_at: @later}}})
      ended = event("run.ended", %{run_id: "run-3", exit: "waiting_for_ci"}, %{at: @later})

      assert %{kind: "waiting_for_ci", word: "Waiting for CI", cause: "Waiting for CI on b98572e58594: backend-ci still running.", next: next, since: @later} =
               compute(record(%{phase: "Epic Review"}), [ended], facts)

      assert next == "The epic review starts again at #{Situation.clock(@later)}."

      quiet = live(%{retrying: %{@id => %{attempt: 1, error: nil, delay_type: :ci_wait, due_at: nil}}})
      assert %{cause: "CI is still running on its commit.", next: "The epic review starts again soon.", since: @at} = compute(record(%{phase: "Epic Review"}), [], quiet)
    end
  end

  describe "waiting_for_ci" do
    test "names the PR, the phase that starts and when the head was pushed" do
      pushed = event("attempt.pushed", %{head: "abc1234"}, %{at: @later})

      assert %{
               word: "Waiting for CI",
               cause: "Checks are running on PR #741.",
               next: "Merging starts when they pass.",
               since: @later,
               waits_on: %{pr: 741, check: "Tests"}
             } = compute(record(%{phase: "Merging", pr_watch: watch(%{missing_checks: ["Tests"]})}), [pushed])
    end

    test "TP-1196: a failed check in a run still going reads as waiting for CI" do
      still_going = watch(%{ci: :red, red_kind: :run_in_progress, failing_check: "coverage (4/4)", running_checks: ["coverage (1/4)"]})

      assert %{kind: "waiting_for_ci", waits_on: %{pr: 741, check: "coverage (1/4)"}} = compute(record(%{phase: "Merging", pr_watch: still_going}))
    end

    test "a check that failed for Symphony's runner says that it is run again" do
      reason = "The `images` check on PR #741 failed for the runner, not for the code, and Symphony has GitHub run it again. The job's Docker disk was full: 17.0 of 17.0 GB."
      failure = %{checks: ["images"], reason: "The job's Docker disk was full: 17.0 of 17.0 GB.", no_rerun: nil}
      decision = %{since: @at, owner: :ci, reason: reason}
      awaited = watch(%{runner_failure: failure, running_checks: ["images"]}, %{decision: decision})
      situation = compute(record(%{phase: "Merging", pr_watch: awaited}))
      assert %{kind: "waiting_for_ci", cause: ^reason, waits_on: %{pr: 741, check: "images"}} = situation
    end

    test "reads from the watcher when no push names the head" do
      decided = watch(%{}, %{decision: %{since: @at}})

      assert compute(record(%{pr_watch: decided})).since == @at
      assert compute(record(%{pr_watch: watch(%{})})).since == @later
    end

    test "a fix run at work is working, whatever the checks of the head it replaces or just pushed" do
      fixing = live(%{running: %{@id => %{run_kind: "ci_fix", started_at: @at}}})

      for ci <- [%{ci: :pending}, %{ci: :red, red_kind: :run_in_progress}] do
        record = record(%{phase: "CI Fix", ci_fix_origin: "QA", pr_watch: watch(Map.merge(%{phase: :ci_fix}, ci))})

        assert compute(record, [], fixing).kind == "working"
        assert compute(record).kind == "waiting_for_ci"
      end

      # A head on its way to the merge still waits for its checks beside whatever runs.
      landing = live(%{running: %{@id => %{run_kind: "land", started_at: @at}}})
      assert compute(record(%{phase: "Merging", pr_watch: watch(%{phase: :merging})}), [], landing).kind == "waiting_for_ci"
    end

    test "the phase that starts follows the ticket" do
      assert compute(record(%{phase: "Merging", pr_watch: watch(%{phase: :merging})})).next == "Merging starts when they pass."
      assert compute(record(%{phase: "CI Fix", ci_fix_origin: "Merging", pr_watch: watch(%{phase: :ci_fix})})).next == "Merging starts when they pass."
      assert compute(record(%{phase: "CI Fix", pr_watch: watch(%{phase: :ci_fix})})).next == "Code Review starts when they pass."
      assert compute(record(%{pr_watch: watch(%{phase: :in_progress})})).next == "Code Review starts when they pass."
    end

    test "a Merging hold until CI settles reads as it, from the hold when the watcher has no read" do
      own_hold = %{since: @later, reason: "waiting for CI on abc1234", ci_wait: true}
      hold = live(%{slot_waiting: %{@id => own_hold, "other" => %{since: @at, ci_wait: true}}})

      assert %{
               kind: "waiting_for_ci",
               cause: "Checks are running on its PR.",
               next: "Merging starts when they pass.",
               since: @later,
               waits_on: %{pr: nil, check: nil}
             } = compute(record(%{phase: "Merging"}), [], hold)

      pushed = event("attempt.pushed", %{head: "abc1234", pr_url: "https://github.com/o/r/pull/12"})
      assert %{cause: "Checks are running on PR #12.", waits_on: %{pr: 12}} = compute(record(%{phase: "Merging"}), [pushed], hold)

      read = record(%{phase: "Merging", pr_watch: watch(%{phase: :merging, ci: :green})})
      assert %{kind: "waiting_for_ci", next: "Merging starts when they pass.", since: @later} = compute(read, [], hold)

      paused = %{hold | symphony_pause: %{reason: "Deploy freeze"}}
      assert compute(record(%{phase: "Merging"}), [], paused).kind == "waiting_for_ci"
    end

    test "a PR with no number yet is its PR" do
      assert compute(record(%{pr_watch: watch(%{pr_number: nil})})).cause == "Checks are running on its PR."
    end

    test "a run writing the next head is working, not waiting" do
      facts = live(arrange("working"))

      assert compute(record(%{pr_watch: watch(%{phase: :in_progress})}), [], facts).kind == "working"
      assert compute(record(%{pr_watch: watch(%{phase: :merging})}), [], facts).kind == "waiting_for_ci"
    end

    test "a ticket in Code Review or QA waits for no check: the reviewer and QA work beside CI" do
      working = live(%{running: %{@id => %{run_kind: "qa", started_at: @at}}})

      for facts <- [%{phase: :code_review}, %{phase: :code_review, review: :approved}, %{phase: :qa}],
          ci <- [%{ci: :pending}, %{ci: :red, red_kind: :run_in_progress}] do
        phase = if facts.phase == :qa, do: "QA", else: "Code Review"
        decision = %{kind: :dispatch, rule: "R27", args: %{phase: facts.phase}, reason: "CI runs beside it", since: @at}
        beside_ci = record(%{phase: phase, pr_watch: watch(Map.merge(facts, ci), %{decision: decision})})
        assert compute(beside_ci).kind == "waiting_for_slot"
        assert compute(beside_ci, [], working).kind == "working"
      end
    end

    test "a ticket that passed QA and waits only for CI says so; one whose newest QA verdict is no pass does not" do
      merging = record(%{phase: "Merging", pr_watch: watch(%{phase: :merging})})
      by_machine = %{actor: %{kind: :machine}, head_sha: "abc1234"}
      qa = fn outcome -> event("verdict.recorded", %{kind: "qa", outcome: outcome, head: "abc1234"}, by_machine) end

      assert %{kind: "waiting_for_ci", cause: "QA passed. Checks are still running on PR #741.", next: "Merging starts when they pass."} = compute(merging, [qa.("pass")])
      assert compute(merging, [qa.("pass"), qa.("skip")]).cause == "Checks are running on PR #741."
      assert compute(merging).cause == "Checks are running on PR #741."
    end

    test "TP-1204: a Rework head a changes verdict stands on, or whose merge the plan holds, waits for no check; any other still waits" do
      refute compute(record(%{pr_watch: watch(%{phase: :rework, review: :changes_requested})})).kind == "waiting_for_ci"
      refute compute(record(%{pr_watch: watch(%{phase: :rework, merge_guard: :held})})).kind == "waiting_for_ci"
      assert compute(record(%{pr_watch: watch(%{phase: :rework})})).kind == "waiting_for_ci"
    end

    test "a head that is not pending, or a PR that is not open, waits for nothing" do
      assert compute(record(%{pr_watch: watch(%{ci: :green})})).kind == "waiting_for_slot"
      assert compute(record(%{pr_watch: watch(%{pr: :closed})})).kind == "waiting_for_slot"
    end
  end

  describe "waiting_for_build" do
    @build [%{kind: :build, waits_on: %{commit: "cedfe01"}, text: "Holding for the build of cedfe01"}]

    test "in QA it follows the design's words" do
      assert %{
               word: "Waiting for a build",
               cause: "The app for this commit is being built for QA.",
               next: "QA starts when the build is ready.",
               since: @at,
               waits_on: %{commit: "cedfe01"}
             } = compute(record(%{phase: "QA", pause: pause(@build)}))
    end

    test "a run that works on the ticket reads as working: the hold is its next run's" do
      record = record(%{phase: "In Progress", pause: pause(@build)})
      assert %{kind: "working"} = compute(record, [], live(%{running: %{@id => %{run_kind: "implementation", started_at: @at}}}))
      assert %{kind: "waiting_for_build"} = compute(record)
    end

    test "elsewhere it says what it holds for, since QA is not next" do
      assert %{cause: "Holding for the build of cedfe01.", next: "It starts when the build is ready."} = compute(record(%{phase: "Todo", pause: pause(@build)}))
    end
  end

  describe "waiting_for_slot" do
    defp slot_facts(overrides) do
      live(Map.merge(%{slot_waiting: %{@id => %{since: @later, reason: "work slots full"}}}, overrides))
    end

    test "counts the runs ahead in words" do
      running = Map.new(1..3, &{"run-#{&1}", %{}})

      assert %{
               word: "Waiting for a slot",
               cause: "The implementation run is next. Three runs are ahead of it; Symphony runs four at a time.",
               next: "Starts when a slot frees.",
               since: @later,
               waits_on: %{slot: "work slots full"}
             } = compute(record(), [], slot_facts(%{running: running}))
    end

    test "names the tickets that hold a slot while they wait, with no run" do
      holder = fn id, running, slot -> %{issue_id: id, identifier: String.upcase(id), running: running, slot: slot} end
      at = DateTime.utc_now()

      cause = fn total, holders, running ->
        snapshot = %{
          slot_waiting: [%{issue_id: @id, since: at, reason: "work slots full"}],
          running: Enum.map(running, &%{issue_id: &1, run_kind: :work, started_at: at}),
          concurrency: %{max_total: total},
          dispatch_order: %{entries: [], slots: %{free: total - length(holders), holders: holders}}
        }

        compute(record(), [], Situation.live_facts(snapshot, at)).cause
      end

      assert cause.(1, [holder.("tm-1", false, 1)], []) == "The implementation run is next. TM-1 holds a slot while it waits; Symphony runs one at a time."

      assert cause.(2, [holder.("tm-1", false, 1), holder.("tm-2", false, 2)], []) ==
               "The implementation run is next. TM-1 and TM-2 hold slots while they wait; Symphony runs two at a time."

      assert cause.(2, [holder.("tm-1", false, 1), holder.("tm-2", true, 2)], ["tm-2"]) ==
               "The implementation run is next. One run is ahead of it and TM-1 holds a slot while it waits; Symphony runs two at a time."

      # A parent's slot its sub-ticket's run works through is that run's, and with a slot free no holder is the wait.
      assert cause.(1, [holder.("tm-1", false, 1), holder.("tm-2", true, 1)], ["tm-2"]) =~ "One run is ahead of it; Symphony"
      assert cause.(3, [holder.("tm-1", false, 1)], []) =~ "No runs are ahead of it; Symphony"

      # Next in line, before the dispatch pass held it for the slot.
      in_line = %{issue_id: @id, outcome: :waits, position: 1, wait: "work slots full", behind: nil}
      order = %{entries: [in_line], slots: %{free: 0, holders: [holder.("tm-1", false, 1), holder.(@id, false, nil)]}}
      live = Situation.live_facts(%{concurrency: %{max_total: 1}, dispatch_order: order}, at)
      assert compute(record(), [], live).cause == "The implementation run is next. It is next in line: TM-1 holds a slot while it waits."
    end

    test "a Merging hold is no run ahead" do
      waiting = %{@id => %{since: @later}, "landing" => %{since: @at, ci_wait: true}}

      assert compute(record(), [], slot_facts(%{slot_waiting: waiting})).cause == "The implementation run is next. No runs are ahead of it; Symphony runs four at a time."
    end

    test "a ticket that waited longer is not ahead for it: the dispatch order says the place" do
      waiting = %{@id => %{since: @later}, "other" => %{since: @at}}
      assert compute(record(), [], slot_facts(%{slot_waiting: waiting})).cause =~ "No runs are ahead of it"

      place = %{position: 2, wait: "work slots full", behind: "TP-9"}
      assert compute(record(), [], slot_facts(%{slot_waiting: waiting, order: %{@id => place}})).cause == "The implementation run is next. It is 2nd in line, behind TP-9."
    end

    test "a slot held with no run is not free, but for the ticket that holds it" do
      held = %{free_slots: 0, holders: %{"other" => true}}
      assert %{word: "Waiting for a slot"} = compute(record(), [], live(held))
      assert Situation.waits_for_slot?(live(held), @id)

      own = live(%{free_slots: 0, holders: %{@id => true}})
      assert %{word: "Starting", cause: "The implementation run is next, in the slot it holds."} = compute(record(), [], own)
      refute Situation.waits_for_slot?(own, @id)
    end

    test "with a slot free, a ticket the last walk did not have is not said to start" do
      assert %{word: "Not started", cause: "The implementation run is next. It has no place in line yet.", next: "The next dispatch pass gives it one."} =
               compute(record(), [], live(%{free_slots: 1, outcomes: %{}}))

      assert %{word: "Starting"} = compute(record(), [], live(%{free_slots: 1, outcomes: %{@id => :starts}}))
    end

    test "says none, a large count and no limit" do
      assert compute(record(), [], slot_facts(%{})).cause == "The implementation run is next. No runs are ahead of it; Symphony runs four at a time."
      assert compute(record(), [], slot_facts(%{limit: nil})).cause == "The implementation run is next. No runs are ahead of it."
      assert compute(record(), [], slot_facts(%{limit: 20})).cause == "The implementation run is next. No runs are ahead of it; Symphony runs 20 at a time."

      # A decision that waits on something else names no run.
      wait = %{kind: :wait, rule: "R28", owner: :symphony, reason: "Behind main", clears_when: "it is updated"}
      waits = record(%{phase: "QA", pr_watch: watch(%{ci: :green}, %{decision: wait})})
      assert compute(waits, [], slot_facts(%{})).cause == "No runs are ahead of it; Symphony runs four at a time."
    end

    test "a ticket nothing holds names the run it waits for, which starts on the next pass while a slot is free" do
      assert %{kind: "waiting_for_slot", word: "Starting", cause: "The implementation run is next and a slot is free.", next: "It starts on the next dispatch pass.", since: @at} =
               compute(record())

      dispatch = %{kind: :dispatch, rule: "R27", args: %{phase: :qa}, reason: "The head is green", since: @later}
      decided = record(%{phase: "QA", pr_watch: watch(%{phase: :qa, ci: :green}, %{decision: dispatch})})
      assert %{word: "Starting", cause: "The QA run is next and a slot is free: The head is green.", since: @later} = compute(decided)
    end
  end

  describe "TP-1518: the status is always true" do
    @conflict_fix %{kind: :ci_fix, rule: "R14", args: %{origin: :qa, cause: :conflict}, reason: "PR #915 conflicts with main: conflict fix run 1 of 3", outcome: :recorded}
    @silent %{since: @at, ticks: 2, bound: nil, reason: "R14 decided `ci_fix`, but no run started and no wait is recorded"}
    @stalled_reason %{
      kind: :environment,
      waits_on: %{condition: "run_not_started", head: "abc1234"},
      text: "No run started: R14 decided a conflict fix run (PR #915 conflicts with main: conflict fix run 1 of 3), and no run started on it for two poll cycles",
      releasable: true
    }

    defp conflicted(phase, decision, overrides \\ %{}) do
      phase_key = phase |> String.downcase() |> String.replace(" ", "_") |> String.to_atom()
      facts = %{phase: phase_key, ci: :green, mergeable: :dirty, pr_number: 915}
      record(%{phase: phase, pr_watch: watch(facts, Map.merge(%{decision: Map.put(decision, :since, @later)}, overrides))})
    end

    test "TP-1508, 05:44 and 18:02: a conflict fix decided while dispatch is paused names the pause and the run, never a run sent" do
      paused = live(%{symphony_pause: %{reason: "close to limit", paused_at: @at}})
      situation = compute(conflicted("CI Fix", @conflict_fix), [], paused)

      assert %{kind: "paused_by_rule", word: "Paused", next: "Starts when you resume dispatch.", since: @at} = situation
      assert situation.cause == "Dispatch is paused: close to limit. The conflict fix run is next: PR #915 conflicts with main: conflict fix run 1 of 3."
      refute situation.cause =~ "sent"

      assert compute(conflicted("CI Fix", @conflict_fix), [], live(%{symphony_pause: %{}})).cause =~ "Dispatch is paused. The conflict fix run is next"
    end

    test "TP-1508, 19:11: the decision made while a run worked never says a run works once it ended" do
      decision = %{kind: :wait, rule: "R9", owner: :agent, reason: "A run is working on the ticket", clears_when: "the run ends"}
      ended = event("run.ended", %{run_id: "run-3", exit: "blocked"}, %{at: @later})

      situation = compute(conflicted("QA", decision), [started(2, "qa"), ended])
      assert %{kind: "waiting_for_ci", word: "Reading the PR", next: "The next step follows that read.", since: @later} = situation
      assert situation.cause == "The last run ended at #{Situation.clock(@later)}; Symphony reads the PR again next."

      assert compute(conflicted("QA", decision)).cause == "No run is working on it; Symphony reads the PR again next."
    end

    test "TP-1508, 19:11 onward: a conflict fix decided with two slots free is never Waiting for a slot" do
      two_free = live(%{limit: 2})
      situation = compute(conflicted("CI Fix", @conflict_fix), [], two_free)
      assert %{kind: "waiting_for_slot", word: "Starting", next: "It starts on the next dispatch pass."} = situation
      assert situation.cause == "The conflict fix run is next and a slot is free: PR #915 conflicts with main: conflict fix run 1 of 3."

      # The watcher found it never started: it says so, and that Symphony tries again. No Inbox row
      # stands yet, so the words claim none.
      silent = conflicted("CI Fix", @conflict_fix, %{silent: @silent})
      stalled = compute(silent, [], two_free)
      assert %{kind: "waiting_for_slot", word: "Not started", next: "Symphony tries to start it again on its next poll."} = stalled
      assert stalled.cause == "The conflict fix run is due and a slot is free, but no run started yet: PR #915 conflicts with main: conflict fix run 1 of 3."
      assert FromRecord.items([silent], %{}) == []

      # The dispatch pass paused it for that: the words come from that pause, and the Inbox lists it
      # from the same pause.
      held = %{silent | pause: pause([@stalled_reason, %{kind: :person, text: "Held by hand", releasable: true}])}
      assert %{kind: "waiting_on_you", word: "Not started", next: "It is listed in the Inbox; Unblock starts the run.", and_more: 1, since: @at} = compute(held, [], two_free)
      assert compute(held, [], two_free).cause == @stalled_reason.text <> "."
      assert [%{kind: :blocked, issue_id: @id, ask: "No run started: R14" <> _rest}] = FromRecord.items([held], %{})

      # Every slot in use: the slot is what it waits for, and the status names the run.
      full = live(%{limit: 2, running: %{"a" => %{}, "b" => %{}}})
      assert %{kind: "waiting_for_slot", word: "Waiting for a slot", cause: cause} = compute(conflicted("CI Fix", @conflict_fix), [], full)
      assert cause == "The conflict fix run is next: PR #915 conflicts with main: conflict fix run 1 of 3. Two runs are ahead of it; Symphony runs two at a time."
    end

    test "each run a decision needs is named, and a decision that waits says on what in its own words" do
      runs = [
        {%{kind: :ci_fix, args: %{cause: :red}, reason: "The `test` check failed"}, "The CI Fix run"},
        {%{kind: :land_agent, reason: "Branch protection held it"}, "The landing run"},
        {%{kind: :dispatch, args: %{phase: :code_review}, reason: "The reviewer reads it"}, "The review"},
        {%{kind: :dispatch, args: %{phase: :rework}, reason: "The rework run continues"}, "The rework run"},
        {%{kind: :dispatch, args: %{phase: :in_progress}, reason: "The agent continues"}, "The implementation run"},
        {%{kind: :dispatch, args: %{phase: :merging}, reason: "x"}, "The next run"},
        {%{kind: :dispatch, reason: "The head is green"}, "The QA run"}
      ]

      for {decision, label} <- runs do
        assert compute(conflicted("QA", Map.put(decision, :rule, "R")), [], live(%{limit: 1, running: %{"a" => %{}}})).cause =~ "#{label} is next", label
      end

      waits = [
        {%{owner: :ci, reason: "Checks are running", clears_when: "the checks finish"}, "waiting_for_ci", "Waiting for CI", "It moves on when the checks finish."},
        {%{owner: :github, reason: "GitHub is still computing whether PR #915 can merge", clears_when: "GitHub reports whether the PR can merge"}, "waiting_for_ci", "Waiting on GitHub",
         "It moves on when GitHub reports whether the PR can merge."},
        {%{owner: :person, reason: "A person marked PR #915 as a draft", clears_when: "the PR is marked ready for review."}, "waiting_on_you", "Waiting on you",
         "It moves on when the PR is marked ready for review."},
        {%{owner: :symphony, reason: "PR #915 is behind main", clears_when: nil}, "waiting_for_ci", "Waiting on Symphony", nil},
        # What Symphony did itself waits on nobody (`owner`), but on the checks it had run again.
        {%{kind: :rerun_failed, owner: nil, reason: "The `lint` check failed on PR #915: rerunning it once before CI Fix"}, "waiting_for_ci", "Waiting for CI", "It moves on when the checks finish."},
        {%{kind: :update_branch, owner: nil, reason: "PR #915 is behind main: updating its branch"}, "waiting_for_ci", "Waiting for CI", "It moves on when the checks finish."}
      ]

      for {wait, kind, word, next} <- waits do
        decision = Map.merge(%{kind: :wait, rule: "R"}, wait)
        assert %{kind: ^kind, word: ^word, cause: cause, next: ^next, since: @later} = compute(conflicted("QA", decision))
        assert cause == wait.reason <> "."
      end
    end

    test "MA-46: a fix run the watcher holds back for a slot reads as the wait for the slot, in its rule's words, once the hold is off" do
      hold = %{kind: :wait, rule: "R4", owner: :symphony, reason: "A Blocked hold pauses the ticket", clears_when: "what it waits on is done and the hold clears", args: %{}}
      reason = "Waits for a slot before R21 acts (a CI Fix run starts): The `checks` check failed on PR #36: CI Fix run 2 of 3"
      withheld = %{kind: :wait, rule: "R21", owner: :symphony, reason: reason, clears_when: "the ticket takes a slot", args: %{withheld: :ci_fix}}
      red = fn decision -> put_in(conflicted("CI Fix", decision).pr_watch.facts.ci, :red) end
      watched = live(%{skipped: %{@id => %{gate: :watch, since: @at, reason: "the PR watcher (R21): " <> reason}}})

      # A person unblocked it, and the watcher has not read the PR since: the hold is no cause any more.
      for live <- [live(), watched] do
        assert %{kind: "waiting_for_ci", word: "Reading the PR", cause: "The PR watcher reads its PR next."} = compute(red.(hold), [], live)
      end

      host_gone = %{kind: :environment, text: "Its host is gone", waits_on: %{condition: "host"}, releasable: true}
      held = %{red.(hold) | pause: pause([host_gone])}
      assert %{kind: "paused_by_rule", cause: "Its host is gone."} = compute(held)

      # Another ticket holds the only slot.
      assert %{kind: "waiting_for_slot", word: "Waiting for a slot", next: "Starts when a slot frees.", since: @later} = situation = compute(red.(withheld), [], watched)
      assert situation.cause == reason <> "."

      paused = Map.put(watched, :symphony_pause, %{reason: "close to limit", paused_at: @at})
      assert %{kind: "paused_by_rule", word: "Paused", cause: cause, since: @at} = compute(red.(withheld), [], paused)
      assert cause == "Dispatch is paused: close to limit. " <> reason <> "."
    end

    test "a check that turns red after auto-merge was turned on reads as the PR's next read, never as not known" do
      arm = %{kind: :arm, rule: "R30", owner: nil, reason: "PR #915 is waiting on checks or branch protection: GitHub auto-merge lands it"}
      with_checks = fn ci -> put_in(conflicted("Merging", arm).pr_watch.facts.ci, ci) end

      assert %{kind: "waiting_for_ci", word: "Waiting for CI"} = compute(with_checks.(:pending))

      for ci <- [:red, :green] do
        assert %{kind: "waiting_for_ci", word: "Reading the PR", cause: "The PR watcher reads its PR next."} = compute(with_checks.(ci))
        refute Situation.not_known?(with_checks.(ci), live())
      end
    end

    test "when Symphony can't tell what the ticket waits on, it says exactly that, and the Inbox lists it" do
      to_rework = conflicted("QA", %{kind: :to_rework, rule: "R15a", owner: nil, reason: "x"})
      unknowns = [to_rework, record(%{phase: "Human Review"})]

      for record <- unknowns do
        assert %{kind: "unknown", word: "Not known", cause: "Symphony can't tell what it waits on.", next: "It is listed in the Inbox; check it now from its page.", since: @at} =
                 compute(record)

        assert Situation.not_known?(record, live())
        assert [%{kind: :blocked, ask: "Symphony can't tell what it waits on", waiting_since: @at, review: %{clearing_condition: clears}}] = FromRecord.items([record], %{})
        assert clears =~ "when Symphony can tell what it waits on"
      end

      # A record of no phase is no ticket Symphony tracks: it lists nothing and claims no row.
      assert %{word: "Not known", next: "Check it now from its page."} = compute(record(%{phase: nil}))
      refute Situation.not_known?(record(%{phase: nil}), live())

      # A run working on it, or a known wait, is no unknown.
      refute Situation.not_known?(to_rework, live(%{running: %{@id => %{run_kind: "qa"}}}))
      assert FromRecord.items([to_rework], %{running: [%{issue_id: @id, run_kind: "qa"}]}) == []
      refute Situation.not_known?(record(), live())
    end

    test "a ticket in a phase whose run waits on the watcher, which has not decided on its PR yet, reads the PR next" do
      merging = record(%{phase: "Merging", pr_watch: watch(%{phase: :merging, ci: :green}, %{decision: nil})})
      unread = [record(%{phase: "QA"}), record(%{phase: "Code Review"}), merging]

      for record <- unread do
        assert %{kind: "waiting_for_ci", word: "Reading the PR", cause: "The PR watcher reads its PR next.", next: "The next step follows that read.", since: @at} = compute(record)
        refute Situation.not_known?(record, live())
        assert FromRecord.items([record], %{}) == []
      end

      # A decision made in the phase the ticket has left (R25 moved it from CI Fix to QA) is done: the
      # watcher reads the PR in its new phase next, and the Inbox lists nothing.
      returned = %{conflicted("CI Fix", %{kind: :return_to_origin, rule: "R25", args: %{origin: :qa}, reason: "x"}) | phase: "QA"}
      assert %{word: "Reading the PR", cause: "The PR watcher reads its PR next."} = compute(returned)
      refute Situation.not_known?(returned, live())
      assert FromRecord.items([returned], %{}) == []

      # A decision whose facts name no phase it was made in stands in the ticket's phase.
      unread_facts = record(%{phase: "CI Fix", pr_watch: watch(%{phase: nil, ci: :green, mergeable: :dirty}, %{decision: Map.put(@conflict_fix, :since, @later)})})
      assert %{word: "Starting", cause: "The conflict fix run is next and a slot is free: PR #915 conflicts with main: conflict fix run 1 of 3."} = compute(unread_facts)

      # CI Fix runs with no decision: its run is next.
      assert %{word: "Starting", cause: "The CI Fix run is next and a slot is free."} = compute(record(%{phase: "CI Fix"}))
    end

    test "a decision that waits says what it waits on with or without what clears it" do
      decision = %{kind: :wait, rule: "R", owner: :person, reason: "A person marked PR #915 as a draft"}
      assert %{word: "Waiting on you", next: nil} = compute(conflicted("QA", decision))
    end

    # Each status the Director can show, and the states where its words would be false: none of them shows it.
    test "no status is shown in a state where its words are false" do
      decisions = [
        nil,
        @conflict_fix,
        %{kind: :dispatch, rule: "R27", args: %{phase: :qa}, reason: "The head is green"},
        %{kind: :wait, rule: "R9", owner: :agent, reason: "A run is working on the ticket", clears_when: "the run ends"},
        %{kind: :wait, rule: "R16", owner: :github, reason: "GitHub is still computing", clears_when: "GitHub reports"},
        %{kind: :wait, rule: "R24", owner: :ci, reason: "Checks are running", clears_when: "the checks finish"}
      ]

      lives = [
        live(%{limit: 2}),
        live(%{limit: 2, running: %{"a" => %{}, "b" => %{}}}),
        live(%{limit: 2, symphony_pause: %{reason: "close to limit"}}),
        live(%{limit: 2, slot_waiting: %{@id => %{since: @at}}, running: %{"a" => %{}, "b" => %{}}}),
        live(%{limit: 2, running: %{@id => %{run_kind: "ci_fix", started_at: @at}}})
      ]

      pauses = [nil, pause([@stalled_reason])]

      phases = ["Todo", "In Progress", "QA", "CI Fix", "Merging", "Human Review"]

      for phase <- phases, decision <- decisions, silent <- [nil, @silent], live <- lives, held <- pauses do
        # The silence is the watcher's record of its decision: a ticket with no decision has none.
        silent = if decision, do: silent
        record = if decision, do: conflicted(phase, decision, %{silent: silent}), else: record(%{phase: phase})
        record = %{record | pause: held}
        situation = compute(record, [], live)
        state = inspect({phase, decision && decision.rule, silent != nil, live})
        free? = map_size(live.running) < live.limit
        running? = Map.has_key?(live.running, @id)

        if situation.word == "Waiting for a slot", do: assert(not free? or Map.has_key?(live.slot_waiting, @id), state)
        if situation.kind == "working", do: assert(running?, state)
        if situation.word == "Paused", do: assert(live.symphony_pause != nil, state)
        if situation.word == "Starting", do: assert(free? and live.symphony_pause == nil and silent == nil, state)
        if situation.word == "Not started", do: assert((free? and silent != nil) or held != nil, state)
        if situation.word == "Not known", do: assert(Situation.not_known?(record, live), state)
        if situation.word == "Reading the PR", do: assert(match?(%{owner: :agent}, decision) or is_nil(decision), state)

        # A status that says the Inbox lists the ticket is shown only where the Inbox has its row.
        if situation.next =~ "listed in the Inbox",
          do: assert(Situation.not_known?(record, live) or Item.from_pause(record, record.pause) != nil, state)

        if situation.word == "Waiting for CI", do: assert(match?(%{owner: :ci}, decision), state)
        refute situation.cause =~ "already sent", state
        refute situation.cause =~ "A run is working" and not running?, state
        if running?, do: assert(situation.kind == "working", state)
      end
    end
  end

  describe "working" do
    test "names the step, the run and what hands it off" do
      events = [
        started(),
        event("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"}, %{run_id: "run-3"}),
        event("step.completed", %{step_id: "code", title: "Write the code", mode: "delegated", outcome: "passed"}, %{run_id: "run-3"}),
        event("step.started", %{step_id: "tests", title: "Tests and coverage", mode: "machine"}, %{run_id: "run-3", at: @later})
      ]

      assert %{
               kind: "working",
               word: "Working on the tests step",
               cause: "Rework #2 is answering the review's findings.",
               next: "It hands off to Code Review when it pushes.",
               since: @later,
               waits_on: %{step: "tests", run_id: "run-3"},
               step: %{id: "tests", title: "Tests and coverage"},
               run: %{id: "run-3", kind: "rework", number: 2, label: "Rework #2"}
             } = compute(record(), events, live(%{running: %{@id => %{run_kind: "rework", started_at: @at}}}))
    end

    test "a step paused on several questions waits on the run to pick up your answers once every one is answered, and got them once it took each" do
      running = live(%{running: %{@id => %{run_kind: "rework", started_at: @at}}})
      code = %{step_id: "code", title: "Write the code", mode: "delegated"}
      asked = fn id -> event("question.asked", %{question_id: id, step: "code", asked_by: %{kind: :run, run_id: "run-3"}}, %{run_id: "run-3"}) end
      paused = event("step.completed", Map.merge(code, %{outcome: "paused", question_id: "q-2"}), %{run_id: "run-3"})
      # Another run's question at the same step is no question of this pause.
      other = event("question.asked", %{question_id: "q-9", step: "code", asked_by: %{kind: :run, run_id: "run-2"}}, %{run_id: "run-2"})
      # Nor is one no run asked (a backfilled question names no asker).
      backfilled = event("question.asked", %{question_id: "q-8", step: "code"}, %{})
      events = [started(), event("step.started", code, %{run_id: "run-3"}), asked.("q-1"), asked.("q-2"), other, backfilled, paused]
      answer = fn id -> event("question.answered", %{question_id: id, answer: "Go on"}, %{at: @later}) end
      took = fn id -> event("question.answer_delivered", %{question_id: id, run_id: "run-3"}, %{run_id: "run-3", at: @later}) end

      # q-1 still open: nothing is on its way yet.
      refute compute(record(), events ++ [answer.("q-2")], running).word == "Waiting on the run to pick up your answer"

      both = events ++ [answer.("q-2"), answer.("q-1")]
      assert %{word: "Waiting on the run to pick up your answer", cause: "Your answer is on its way to the run."} = compute(record(), both, running)
      assert %{cause: "Your answer is on its way to the run."} = compute(record(), both ++ [took.("q-2")], running)
      assert %{cause: "Rework #2 got your answer at " <> _rest} = compute(record(), both ++ [took.("q-2"), took.("q-1")], running)

      # q-1 taken back (Undo): the pause waits on it again.
      reopened = event("question.reopened", %{question_id: "q-1"}, %{at: @later})
      refute compute(record(), both ++ [reopened], running).word == "Waiting on the run to pick up your answer"
    end

    test "a step paused on a question you answered reads as waiting on the run to pick up your answer until the step starts again" do
      running = live(%{running: %{@id => %{run_kind: "rework", started_at: @at}}})
      code = %{step_id: "code", title: "Write the code", mode: "delegated"}
      paused = event("step.completed", Map.merge(code, %{outcome: "paused", question_id: "q-1"}), %{run_id: "run-3"})
      answered = event("question.answered", %{question_id: "q-1", answer: "Go on"}, %{at: @later})
      delivered = event("question.answer_delivered", %{question_id: "q-1", run_id: "run-3"}, %{run_id: "run-3", at: @later})
      events = [started(), event("step.started", code, %{run_id: "run-3"}), paused]

      # Not answered yet: the open question reads first, so nothing here waits on the run.
      assert %{word: "Working"} = compute(record(), events, running)

      assert %{
               kind: "working",
               word: "Waiting on the run to pick up your answer",
               cause: "Your answer is on its way to the run.",
               next: "It goes on with the code step once it has your answer.",
               since: @later,
               step: %{id: "code"},
               run: %{id: "run-3", label: "Rework #2"}
             } = compute(record(), events ++ [answered], running)

      assert %{word: "Waiting on the run to pick up your answer", cause: "Rework #2 got your answer at " <> _rest} =
               compute(record(), events ++ [answered, delivered], running)

      # Taken back (Undo) after it reached the run: the question is open again, nothing is on its way.
      reopened = event("question.reopened", %{question_id: "q-1"}, %{at: @later})
      refute compute(record(), events ++ [answered, delivered, reopened], running).word == "Waiting on the run to pick up your answer"

      # Answered again: on its way again.
      again_answered = event("question.answered", %{question_id: "q-1", answer: "Stop"}, %{at: @later})
      assert %{cause: "Your answer is on its way to the run."} = compute(record(), events ++ [answered, delivered, reopened, again_answered], running)

      # The step runs again: working.
      again = event("step.started", code, %{run_id: "run-3", at: @later})
      assert %{word: "Working on the code step"} = compute(record(), events ++ [answered, delivered, again], running)
    end

    test "with no step open it reads the run" do
      running = live(%{running: %{@id => %{run_kind: :qa, started_at: @at}}})

      assert %{word: "Working", cause: "QA is walking the user journeys.", next: "It hands off to Merging when it passes.", since: @at, step: nil, waits_on: nil} = compute(record(), [], running)

      completed = event("step.completed", %{step_id: "code", title: "Write", mode: "delegated", outcome: "passed"}, %{run_id: "run-3"})
      assert compute(record(), [started(), completed], running).step == nil
    end

    test "takes the step the orchestrator holds when the ledger names none" do
      step = %{id: "build", title: "Build", started_at: @later}
      running = live(%{running: %{@id => %{run_kind: "implementation", started_at: @at, step: step}}})

      assert %{word: "Working on the build step", since: @later, step: %{id: "build", title: "Build"}} = compute(record(), [], running)
    end

    test "a host run that sets up its sandbox says so until its agent works" do
      running = live(%{running: %{@id => %{run_kind: "implementation", started_at: @at, setting_up: true}}})
      assert %{word: "Setting up sandbox"} = compute(record(), [], running)
    end

    test "a run that takes its place on a host is under way once its start is recorded, not before" do
      running = live(%{running: %{@id => %{run_kind: "implementation", started_at: @at, takes_host_place: true}}})
      refute compute(record(), [], running).kind == "working"

      started = event("run.started", %{run_id: "run-4", run_kind: "implementation", run_number: 1})
      assert %{kind: "working", run: %{id: "run-4", number: 1}} = compute(record(), [started], running)
    end

    test "a run whose host stopped reporting waits for it, by its name, since it last reported" do
      host = %{name: "symphony-host (living-room-pc)", last_reported_at: @at}
      running = live(%{running: %{@id => %{run_kind: "implementation", started_at: @at, silent_host: host}}})

      assert %{kind: "working", word: "Waiting for symphony-host (living-room-pc)", cause: cause, next: next, since: @at} = compute(record(), [], running)
      assert cause == "symphony-host (living-room-pc) has not reported since #{Situation.clock(@at)}: its power or its network is out."
      assert next == "The run goes on from where it stopped once symphony-host (living-room-pc) reports again."
      assert {{:silent_host, ^host}, false, false, nil, nil, nil} = Situation.live_signature(running)[@id]
    end

    test "a run the ledger ended is not the run now" do
      ended = event("run.ended", %{run_id: "run-3", exit: "normal"})
      running = live(%{running: %{@id => %{run_kind: nil, started_at: @at}}})

      situation = compute(record(), [started(), ended], running)

      assert %{cause: "Run is working on it.", next: "It hands off when it ends.", run: %{id: nil, number: nil, label: "Run"}} = situation
    end

    test "a CI Fix sent for a merge conflict alone says what it merges" do
      running = live(%{running: %{@id => %{run_kind: "ci_fix", started_at: @at}}})
      watch = &watch(%{phase: :ci_fix}, %{fix: &1})
      cause = &compute(record(%{pr_watch: watch.(&1)}), [started(1, "ci_fix")], running).cause

      assert cause.(%{pr_conflict: %{base_ref: "main"}, ci_failure: nil}) == "CI fix #1 is merging main into its PR."
      assert cause.(%{pr_conflict: %{base_ref: nil}, ci_failure: nil}) == "CI fix #1 is merging the base branch into its PR."
      assert cause.(%{pr_conflict: %{base_ref: "main"}, ci_failure: %{}}) == "CI fix #1 is repairing the checks."
      assert cause.(%{pr_conflict: nil, ci_failure: %{}}) == "CI fix #1 is repairing the checks."
    end

    test "a CI Fix hands back where it came from" do
      running = live(%{running: %{@id => %{run_kind: "ci_fix", started_at: @at}}})

      assert compute(record(), [], running).next == "It hands back to Code Review when it pushes."
      assert compute(record(%{ci_fix_origin: "QA"}), [], running).next == "It hands back to QA when it pushes."
    end
  end

  describe "done" do
    test "says the PR and the time" do
      expected = "Merged as PR #741 at #{Situation.clock(@at)}."

      done = record(%{phase: "Done", pr_watch: watch(%{pr: :merged})})

      assert %{word: "Shipped", cause: ^expected, next: nil, since: @at} = compute(done)
    end

    test "a merged PR is done before the phase says so" do
      assert compute(record(%{phase: "Merging", pr_watch: watch(%{pr: :merged})})).kind == "done"
    end

    test "before the phase says so, the merge's time is the watcher's read of it, not when it entered Merging" do
      expected = "Merged as PR #741 at #{Situation.clock(@later)}."

      merging = %{phase: "Merging", phase_at: @at}

      assert %{cause: ^expected, since: @later} = compute(record(Map.put(merging, :pr_watch, watch(%{pr: :merged}))))
      assert %{since: @at} = compute(record(Map.put(merging, :pr_watch, watch(%{pr: :merged}, %{read_at: nil}))))
    end

    test "reads the PR from the ledger, else from the ticket's pull request" do
      pushed = event("attempt.pushed", %{head: "abc1234", pr_url: "https://github.com/o/r/pull/12"})
      done = record(%{phase: "Done"})

      assert compute(done, [pushed]).cause =~ "PR #12 "

      :ok = TicketPullRequest.put(@repo, @id, %{pr_url: "https://github.com/o/r/pull/13", branch: "auto/TP-1", source: "created"})
      assert compute(done).cause =~ "PR #13 "
    end

    test "without a PR or a time it says what it knows" do
      assert compute(record(%{phase: "Done"})).cause == "It is done."
      assert compute(record(%{phase: "Done"}), [event("attempt.pushed", %{head: "abc1234"})]).cause == "It is done."
      assert compute(record(%{phase: "Done", phase_at: nil, pr_watch: watch(%{pr: :merged})})).cause == "Merged as PR #741."
      assert compute(record(%{phase: "Done", issue_id: nil})).cause == "It is done."
    end
  end

  describe "cancelled" do
    test "says who cancelled it and the PR it closed" do
      payload = %{from: "QA", to: "Canceled", pull_requests_closed: ["https://github.com/o/r/pull/812"]}
      cancel = event("ticket.cancelled", payload, %{actor: %{kind: :person, name: "Director"}, at: @later})

      assert %{word: "Cancelled", cause: "You cancelled it; PR #812 was closed.", next: nil, since: @later} = compute(record(%{phase: "Canceled"}), [cancel])
    end

    test "without a person's move or a PR" do
      plain = event("ticket.cancelled", %{from: "QA", to: "Canceled"}, %{actor: %{kind: :machine}})

      assert compute(record(%{phase: "Canceled"}), [plain]).cause == "It was cancelled."
      assert %{cause: "It was cancelled.", since: @at} = compute(record(%{phase: "Duplicate"}))

      with_note = event("ticket.cancelled", %{from: "Todo", to: "Canceled", note: "Its test is fixed."}, %{actor: %{kind: :machine}})
      assert compute(record(%{phase: "Canceled"}), [with_note]).cause == "Symphony cancelled it. Its test is fixed."
    end

    test "by the Conductor of its parent, says so and why" do
      note = "The Conductor of MA-115 cancelled this sub-ticket: MA-131's plan already holds this fix."
      cancel = event("ticket.cancelled", %{from: "Todo", to: "Canceled", note: note}, %{actor: %{kind: :agent, run_id: "run-1", run_kind: "conductor"}})

      assert compute(record(%{phase: "Canceled"}), [cancel]).cause == note
    end

    test "a closed PR with no number in its link names none" do
      odd = event("ticket.cancelled", %{from: "QA", to: "Canceled", pull_requests_closed: ["not a link"]}, %{actor: %{kind: :person, name: "Director"}})

      assert compute(record(%{phase: "Canceled"}), [odd]).cause == "You cancelled it."
    end
  end

  test "a cause stays within what the event keeps" do
    long = String.duplicate("a", 400)
    facts = live(%{retrying: %{@id => %{attempt: 0, error: long, delay_type: nil, due_at: nil}}})

    cause = compute(record(), [], facts).cause

    assert String.length(cause) == 300
    assert String.ends_with?(cause, "…")
  end

  test "the payload gives the times in ISO 8601" do
    facts = live(%{retrying: %{@id => %{attempt: 0, error: nil, delay_type: nil, due_at: @later}}})

    assert %{since: "2026-10-30T09:00:00Z", retry: %{at: "2026-10-30T10:00:00Z"}} = record() |> compute([], facts) |> Situation.payload()
    assert %{since: nil, retry: nil} = record(%{phase_at: nil}) |> compute() |> Situation.payload()
    no_time = live(%{retrying: %{@id => %{attempt: 0, error: nil, delay_type: nil, due_at: nil}}})
    assert %{retry: %{at: nil}} = record() |> compute([], no_time) |> Situation.payload()
  end

  test "clock says the hour and minute on this host's clock" do
    {_date, {hour, minute, _second}} = :calendar.universal_time_to_local_time({{2026, 10, 30}, {9, 5, 0}})
    expected = :io_lib.format("~2..0B:~2..0B", [hour, minute]) |> IO.iodata_to_binary()

    assert Situation.clock(~U[2026-10-30 09:05:00Z]) == expected
  end

  describe "live_facts/2" do
    test "keeps what situations read of a snapshot" do
      snapshot = %{
        running: [%{issue_id: "a", run_kind: "qa", started_at: @at, step: nil, transcript_buffer: ["large"]}],
        retrying: [%{issue_id: "b", attempt: 2, due_in_ms: 60_000, error: "boom", delay_type: nil}, %{issue_id: "c"}],
        slot_waiting: [%{issue_id: "d", since: @at, reason: "work slots full"}],
        dispatch_skipped: [%{issue_id: "e", since: @at, reason: "gate", rule: :priority, repo_key: @repo}],
        concurrency: %{max_total: 4},
        pause: %{paused: true, reason: "Deploy freeze", paused_at: @at, reasons: []}
      }

      facts = Situation.live_facts(snapshot, @at)

      assert facts.running == %{"a" => %{run_kind: "qa", started_at: @at, step: nil}}
      placing = %{snapshot | running: [%{issue_id: "p", run_kind: "qa", started_at: @at, takes_host_place: true}]}
      assert Situation.live_facts(placing, @at).running["p"].takes_host_place

      setting_up = %{issue_id: "s", run_kind: "implementation", started_at: @at, host_run: %{setup: %{phase: "setting_up"}}}
      facts_setting_up = Situation.live_facts(%{snapshot | running: [setting_up]}, @at)
      assert facts_setting_up.running["s"].setting_up == true
      assert {:setting_up, false, false, nil, nil, nil} = Situation.live_signature(facts_setting_up)["s"]

      {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
      {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "facts-host", agent_version: "0.1.4"})
      {:ok, _host} = Infrastructure.report_host(host.id, %{status: "live", services: %{}, machine: %{}})
      on_host = %{snapshot | running: [%{issue_id: "h", run_kind: "implementation", started_at: @at, host_run: %{host_id: host.id}}]}
      refute Map.has_key?(Situation.live_facts(on_host, @at).running["h"], :silent_host)
      :ok = Infrastructure.record_silent_hosts(DateTime.add(DateTime.utc_now(), 1, :hour))
      assert %{name: "facts-host", last_reported_at: %DateTime{}} = Situation.live_facts(on_host, @at).running["h"].silent_host

      assert facts.retrying["b"] == %{attempt: 2, error: "boom", delay_type: nil, sign_in: nil, due_at: ~U[2026-10-30 09:01:00.000Z]}
      assert facts.retrying["c"].due_at == nil
      assert facts.slot_waiting["d"].reason == "work slots full"
      assert facts.skipped["e"] == %{since: @at, reason: "gate", rule: :priority}
      assert %{limit: 4, symphony_pause: %{reason: "Deploy freeze", paused_at: @at}} = facts
      assert facts.max_tries == 4
      assert "Done" in facts.terminal_states
    end

    test "a snapshot with the lists left out reads as nothing" do
      assert %{running: map, limit: nil, symphony_pause: nil} = Situation.live_facts(%{})
      assert map == %{}
      assert %{symphony_pause: nil} = Situation.live_facts(%{pause: %{paused: false, reason: nil}})
    end

    test "the signature says what decides a kind" do
      retrying = %{"b" => %{delay_type: :continuation}, "c" => %{delay_type: nil}, "h" => %{delay_type: :ci_wait}}
      slots = %{"d" => %{}, "f" => %{ci_wait: true}}
      skipped = %{"e" => %{rule: :priority}, "g" => %{rule: nil, gate: :claimed}}
      facts = live(%{running: %{"a" => %{}}, retrying: retrying, slot_waiting: slots, skipped: skipped})

      assert Situation.live_signature(facts) == %{
               "a" => {true, false, false, nil, nil, nil},
               "b" => {false, false, false, nil, nil, nil},
               "c" => {false, true, false, nil, nil, nil},
               "d" => {false, false, false, :slot, nil, nil},
               "e" => {false, false, false, nil, :priority, nil},
               "f" => {false, false, false, :ci, nil, nil},
               "g" => {false, false, false, nil, nil, :claimed},
               "h" => {false, false, true, nil, nil, nil}
             }

      assert Situation.live_signature(%{facts | symphony_pause: %{}})["d"] == {false, false, false, :paused, nil, nil}
    end
  end

  describe "sync/3" do
    setup do
      :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: @id, issue_identifier: "TP-1", phase: "Todo"})
    end

    defp changes, do: TicketEvents.query(@id, types: ["situation.changed"], limit: :all)

    test "writes one event per change, with the old and the new kind and the cause" do
      assert {:ok, %Event{payload: first}} = Situation.sync(stored_record(), live(arrange("waiting_for_slot")))

      assert first == %{
               to: "waiting_for_slot",
               word: "Waiting for a slot",
               cause: "The implementation run is next. No runs are ahead of it; Symphony runs four at a time.",
               since: "2026-10-30T09:00:00Z"
             }

      assert Situation.sync(stored_record(), live(arrange("waiting_for_slot"))) == :unchanged

      assert {:ok, %Event{payload: second, phase: "Todo"} = event} = Situation.sync(stored_record(), live(arrange("working")))
      assert %{from: "waiting_for_slot", to: "working", cause: "Code is writing the code."} = second
      assert event.actor == %{kind: :machine}
      assert %{title: "Working", detail: "Code is writing the code."} = event.summary

      assert [_first, _second] = changes()
    end

    test "a ticket that read Starting and now waits for a slot has that written, once" do
      assert {:ok, %Event{payload: %{word: "Starting"}}} = Situation.sync(stored_record(), live())
      taken = live(%{free_slots: 0})
      assert {:ok, %Event{payload: %{from: "waiting_for_slot", to: "waiting_for_slot", word: "Waiting for a slot"}}} = Situation.sync(stored_record(), taken)
      assert Situation.sync(stored_record(), taken) == :unchanged
      assert [_starting, _waiting] = changes()
    end

    test "a ticket coming to a situation Symphony can tell nothing of logs a warning with the ticket and its phase, once" do
      :ok = RunStore.update_ticket_state(@id, %{phase: "Human Review"})

      log = ExUnit.CaptureLog.capture_log(fn -> assert {:ok, %Event{payload: %{to: "unknown"}}} = Situation.sync(stored_record(), live()) end)
      assert log =~ ~s(Situation not known: issue_id=#{@id} issue_identifier=TP-1 repo_key=#{@repo} phase="Human Review"; Symphony can't tell what it waits on.)

      refute ExUnit.CaptureLog.capture_log(fn -> assert Situation.sync(stored_record(), live()) == :unchanged end) =~ "Situation not known"
    end

    test "a read never writes" do
      for _read <- 1..3, do: Situation.read(stored_record(), live(arrange("working")))

      assert changes() == []
    end

    test "a record with no ticket writes nothing" do
      assert Situation.sync(%{}, live()) == {:error, :invalid_issue_id}
    end
  end

  test "a read of a record with no ticket reads an empty ledger" do
    assert %{kind: "unknown", word: "Not known"} = Situation.read(nil, live())
  end
end
