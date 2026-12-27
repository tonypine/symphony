defmodule SymphonyElixir.Conductor.GroomingTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Conductor, Questions, SubIssueWait, TicketChecks, TicketEvents, TicketPlan, Workspace}
  alias SymphonyElixir.Conductor.{Facts, Grooming, PlanTrace}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Dispatch.DependsOn
  alias SymphonyElixir.TicketFiles
  alias SymphonyElixir.TicketFiles.Uploads
  alias SymphonyElixir.TicketIssuer
  alias SymphonyElixir.TicketRecord
  alias SymphonyElixir.TicketState

  @on %Schema.Conductor{enabled: true}

  @description """
  The ticket list forgets my filter when I reload. Keep it.

  <!-- symphony:decisions:start -->
  ## Decisions
  - **D1** · 2026-11-18 · Only the list <!-- symphony:decision:k1 -->
  <!-- symphony:decisions:end -->
  """

  defmodule FakeAgent do
    @moduledoc false
    def start_session(workspace, opts) do
      send(Application.fetch_env!(:symphony_elixir, :grooming_fake_agent).pid, {:session, workspace, opts})
      {:ok, %{workspace: workspace}}
    end

    def run_turn(_session, prompt, _issue, _opts) do
      %{pid: pid, turn: turn} = Application.fetch_env!(:symphony_elixir, :grooming_fake_agent)
      send(pid, {:turn, prompt})
      send(pid, {:attached, attached(prompt)})
      if turn == :hang, do: Process.sleep(:infinity), else: turn
    end

    def stop_session(_session), do: :ok

    # What the session reads in the folder its prompt says the ticket's files are in.
    defp attached(prompt) do
      with [_section, folder] <- Regex.run(~r/## Files attached to this ticket\n\nThey are in `(.+)\/`/, prompt),
           do: {folder, File.read(Path.join(folder, "prototype/index.html"))}
    end
  end

  defmodule NoWaitingState do
    @moduledoc false
    def workflow_state_exists?(_state, _teams), do: {:ok, false}
  end

  # A tracker that takes a label off, or refuses to.
  defmodule Labels do
    @moduledoc false
    def remove_issue_label(issue_id, "breakdown"), do: {:error, {:refused, issue_id}}

    def remove_issue_label(issue_id, label) do
      send(self(), {:label_removed, issue_id, label})
      :ok
    end
  end

  setup do
    n = System.unique_integer([:positive])
    issue_id = "issue-grooming-#{n}"
    identifier = "GROOM-#{n}"
    ticket = %{repo_key: "default", issue_id: issue_id, issue_identifier: identifier, phase: "Todo"}
    record = Map.merge(ticket, %{title: "Keep the list's filter", description: @description})
    :ok = RunStore.put_ticket_state(record)
    issue = %Issue{id: issue_id, identifier: identifier, title: record.title, description: @description, state: "Todo", repo_key: "default", labels: []}
    %{issue: issue, record: record, issue_id: issue_id}
  end

  defp record!(issue_id, type, payload, run_id) do
    {:ok, event} = TicketEvents.record("default", issue_id, type, payload, run_id: run_id)
    event
  end

  defp events(issue_id, type), do: issue_id |> Facts.events() |> Enum.filter(&(&1.type == type))
  defp status_notes(issue_id), do: for(%{payload: %{status: true, text: text}} <- events(issue_id, "note"), do: text)

  defp plan(ctx, attrs \\ %{}) do
    Map.merge(
      %{junction: "grooming", issue_id: ctx.issue_id, repo_key: "default", run_profile: Config.run(Config.settings_for_repo!("default"), :conductor), timeout_ms: 5_000},
      attrs
    )
  end

  defp written(attrs \\ %{}) do
    Map.merge(
      %{
        "shape" => "single",
        "layers" => ["screen"],
        "summary" => "The ticket list remembers its filter.",
        "text" => "Approach: store the filter with the view state.",
        "checks" => [
          %{"kind" => "outcome", "statement" => "The filter is applied after a reload.", "type" => "test"},
          %{
            "kind" => "evidence",
            "statement" => "The list is still filtered.",
            "type" => "qa_step",
            "needs" => "2 states",
            "action" => "Reload",
            "expect" => "Filtered",
            "setting" => %{
              "source" => "fixture",
              "fixture" => "macos/Tests/Fixtures/director-app",
              "page" => %{"view" => "tickets"},
              "window" => %{"width" => 2560, "height" => 1440},
              "appearance" => "dark"
            },
            "walked_on" => [%{"path" => "macos/Tests/Fixtures/director-app", "holds" => "present"}]
          }
        ],
        "size" => %{"tokens" => 3_000_000, "runs" => 3}
      },
      attrs
    )
  end

  defp subs, do: [%{"title" => "The API", "ask" => "Add the filter."}, %{"title" => "The list", "ask" => "Read it.", "after" => ["s1"]}]

  defp answer(attrs), do: Jason.encode!(attrs)
  defp planned(attrs \\ %{}), do: {:ok, [answer(%{"plan" => written(attrs), "update" => "I read this as one small change.\n\nNext: one coding run."})], 9_000}

  # The reviewer finds no gap in any draft; every other turn gives `reply`.
  defp turn(reply) do
    fn
      %{junction: "plan_trace"}, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(trace())], 500}
      _plan, _issue, _run_id, _prompt -> reply
    end
  end

  defp trace(gaps \\ []) do
    segment = %{"id" => "p1", "name" => "The list", "where" => "the app", "exists" => "yes", "evidence" => "read", "owner" => "c1", "tested_by" => "a test"}
    %{"segments" => [segment], "gaps" => gaps}
  end

  # No checkout: these turns plan from the facts.
  defp groom(ctx, reply, opts \\ []), do: Conductor.run(plan(ctx), ctx.issue, [turn: turn(reply), worker_host: "elsewhere"] ++ opts)

  # The three steps of a plan no trace finds a gap in: its draft, its trace, its publishing.
  defp groom_through(ctx, reply, opts \\ []) do
    assert groom(ctx, reply, opts) == :again
    assert groom(ctx, reply, opts) == :again
    groom(ctx, reply, opts)
  end

  defp question(action) do
    %{
      "title" => "Which list?",
      "question" => "Is it the ticket list or the run list?",
      "why" => "The ask names no list.",
      "if_unanswered" => "The ticket stays paused.",
      "recommendation_reason" => "The ticket list has the filter.",
      "options" => [
        %{"label" => "The ticket list", "effect" => "Grooming runs again with this answer.", "recommended" => true, "action" => action},
        %{"label" => "Cancel it", "effect" => "The ticket is cancelled.", "action" => "cancel"}
      ]
    }
  end

  describe "the junction" do
    test "is due before a ticket's first run, while it has no plan and no run of its own", ctx do
      assert Grooming.due?(:implementation, [])
      # A ticket labelled plan starts with an implementation run like any other: no breakdown run is a first run.
      refute Grooming.due?("breakdown", [])
      refute Grooming.due?(:code_review, [])
      refute Grooming.due?(:rework, [])
      assert Conductor.dispatch_junction(:implementation, []) == "grooming"
      assert Conductor.dispatch_junction(:qa, []) == nil

      # The Conductor's own turn is no run of the ticket's.
      record!(ctx.issue_id, "run.started", %{run_id: "conductor-1", run_kind: "conductor"}, "conductor-1")
      record!(ctx.issue_id, "run.ended", %{run_id: "conductor-1", run_kind: "conductor", exit: "failed"}, "conductor-1")
      assert Conductor.dispatch_junction(:implementation, Facts.events(ctx.issue_id)) == "grooming"
    end

    test "a ticket with runs but no plan is never groomed", ctx do
      started = record!(ctx.issue_id, "run.started", %{run_id: "run-1", run_kind: "implementation"}, "run-1")
      refute Grooming.due?(:implementation, [started])

      ended = record!(ctx.issue_id, "run.ended", %{run_id: "run-1", exit: "normal"}, "run-1")
      refute Grooming.due?(:implementation, [ended])
      assert Conductor.dispatch_junction(:implementation, Facts.events(ctx.issue_id)) == nil
      assert Conductor.plan(ctx.issue, :implementation, "default", settings: @on) == nil
    end

    test "a ticket with a plan is not groomed again", ctx do
      assert groom_through(ctx, planned()) == :ok
      refute Grooming.due?(:implementation, Facts.events(ctx.issue_id))
      assert Conductor.plan(ctx.issue, :implementation, "default", settings: @on) == nil
    end

    test "is planned for ten minutes, and not at all with the Conductor or the junction off", ctx do
      assert %{junction: "grooming", timeout_ms: 600_000, run_profile: %{kind: :conductor}} = Conductor.plan(ctx.issue, :implementation, "default", settings: @on)
      assert %{timeout_ms: 1_000} = Conductor.plan(ctx.issue, :implementation, "default", settings: %{@on | grooming_timeout_ms: 1_000})

      assert Conductor.plan(ctx.issue, :implementation, "default", settings: %Schema.Conductor{}, events: :never_read) == nil
      assert Conductor.plan(ctx.issue, :implementation, "default") == nil
      assert Conductor.plan(ctx.issue, :implementation, "default", settings: %{@on | junctions: Schema.Conductor.junctions() -- ["grooming"]}) == nil
      assert Facts.events(ctx.issue_id) == []
    end

    test "a ledger that can't be read grooms nothing, and counts no try" do
      # No issue id is a read the store refuses.
      assert {:error, :invalid_issue_id} = Facts.read_events(nil)
      assert Facts.events(nil) == []
      refute Grooming.due?(:implementation, Facts.read_events(nil))
      assert Grooming.due?(:implementation, {:ok, []})
      assert {:error, :invalid_issue_id} = Grooming.failed("default", nil, "the turn failed")
    end

    test "a turn no provider can take is planned as one that waits", ctx do
      log = capture_log(fn -> send(self(), Conductor.plan(ctx.issue, :implementation, "default", settings: @on, available?: fn _run -> false end)) end)
      assert_received %{junction: "grooming", unavailable: provider} = plan
      assert is_binary(provider)
      refute Map.has_key?(plan, :run_profile)
      assert log =~ "Conductor skipped issue_id=#{ctx.issue_id}"
    end
  end

  describe "a turn that writes a plan" do
    test "records the ask once, the plan and the update, and the run goes on", ctx do
      test = self()

      turn = fn %{junction: junction} = plan, issue, run_id, prompt ->
        send(test, {:prompt, junction, run_id, prompt})
        turn(planned()).(plan, issue, run_id, prompt)
      end

      step = fn -> Conductor.run(plan(ctx), ctx.issue, turn: turn, worker_host: "elsewhere") end

      # The draft is no plan: nothing is planned, and nothing is said to the person.
      assert step.() == :again
      refute TicketPlan.groomed?(ctx.issue_id)
      assert TicketChecks.list(ctx.issue_id) == []
      assert events(ctx.issue_id, "conductor.update") == []
      assert [%{run_id: run_id, payload: %{version: 1, by: "grooming", summary: "The ticket list remembers its filter."}} = draft] = events(ctx.issue_id, "plan.drafted")
      assert draft.payload.update =~ "I read this as one small change."

      assert step.() == :again
      draft_id = draft.id
      assert [%{payload: %{draft_id: ^draft_id} = traced}] = events(ctx.issue_id, "plan.traced")
      assert %{segments: [_segment], gaps: [], earlier: []} = traced
      refute TicketPlan.groomed?(ctx.issue_id)

      # Publishing asks no model.
      assert step.() == :ok
      assert [%{payload: %{junction: "grooming"}}, %{payload: %{junction: "plan_trace"}}] = events(ctx.issue_id, "run.started")

      assert [%{text: "The ticket list forgets my filter when I reload. Keep it.", source: "linear"}] = TicketPlan.ask(ctx.issue_id)
      assert_received {:prompt, "grooming", ^run_id, prompt}
      assert prompt =~ "this turn is Grooming"
      assert prompt =~ "The ticket list forgets my filter when I reload. Keep it."
      refute prompt =~ "symphony:decisions"
      refute prompt =~ "{{"
      assert prompt =~ "No checkout of the repository is available to this turn."

      current = TicketPlan.current(ctx.issue_id)
      assert %{version: 1, by: "grooming", reason: "Grooming", shape: "single", layers: ["screen"]} = current
      assert current.size == %{tokens: 3_000_000, runs: 3}
      assert [%{run_id: ^run_id}] = events(ctx.issue_id, "plan.written")
      assert [%{id: "c1", kind: "outcome", state: :open}, %{id: "c2", kind: "evidence", type: "qa_step", needs: "2 states", state: :open}] = TicketChecks.list(ctx.issue_id)

      # Where the QA check is walked and on what state, stored as data on the check.
      assert [_outcome, %{setting: setting, walked_on: walked_on}] = current.checks

      assert setting == %{
               source: "fixture",
               fixture: "macos/Tests/Fixtures/director-app",
               page: %{view: "tickets"},
               window: %{width: 2560, height: 1440},
               appearance: "dark"
             }

      assert walked_on == [%{path: "macos/Tests/Fixtures/director-app", holds: "present"}]
      assert [%{payload: %{junction: "grooming", text: "I read this as one small change." <> _rest}}] = events(ctx.issue_id, "conductor.update")
      assert events(ctx.issue_id, "conductor.instructions") == []
      assert [%{payload: %{run_kind: "conductor", state: "Todo"}}, _trace] = events(ctx.issue_id, "run.started")
      assert [drafted, traced] = for(%{payload: payload} <- events(ctx.issue_id, "run.ended"), do: payload)
      assert %{run_kind: "conductor", exit: "answered", tokens: 9_000, counted: false} = drafted
      assert %{run_kind: "conductor", exit: "answered", tokens: 500, counted: false} = traced

      # The reviewer reads the draft and the ask, and nothing that says which round it is.
      assert_received {:prompt, "plan_trace", _run_id, review}
      assert review =~ "The ticket list forgets my filter when I reload. Keep it."
      assert review =~ "Approach: store the filter with the view state."
      refute review =~ "I read this as one small change."
      refute review =~ ~s("version")
      refute review =~ "round 1"
      refute review =~ "{{"
      refute_received {:prompt, _junction, _run_id, _prompt}
      assert status_notes(ctx.issue_id) == []

      # The ask is never recorded twice.
      assert Grooming.record_ask("default", ctx.issue, ctx.record, Facts.events(ctx.issue_id)) == :ok
      assert length(TicketPlan.ask(ctx.issue_id)) == 1
    end

    test "a plan whose layers Symphony does not know, or that names none, is recorded with its checks", ctx do
      assert groom_through(ctx, planned(%{"layers" => ["android", "tests", "unit-tests"]})) == :ok
      assert %{layers: ["tests"]} = TicketPlan.current(ctx.issue_id)
      assert [%{id: "c1", kind: "outcome"}, %{id: "c2"}] = TicketChecks.list(ctx.issue_id)
      assert status_notes(ctx.issue_id) == []
    end

    test "a plan written with a move moves the ticket as the Conductor's, and the run it came before does not start (TP-1656)", ctx do
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [ctx.issue])
      Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
      move = %{"stage" => "In Progress", "reason" => "The plan is written; the first run starts."}
      reply = {:ok, [answer(%{"plan" => written(), "update" => "I read this as one small change.", "move" => move})], 9_000}

      assert groom(ctx, reply) == :again

      assert [%{payload: %{version: 1}}] = events(ctx.issue_id, "plan.drafted")
      assert_received {:memory_tracker_state_update, issue_id, "In Progress"}
      assert issue_id == ctx.issue_id
      assert %{phase: "In Progress"} = RunStore.get_ticket_state(ctx.issue_id)
      assert [%{actor: %{kind: :agent, run_kind: "conductor"}, payload: payload}] = events(ctx.issue_id, "ticket.moved")
      assert %{from: "Todo", to: "In Progress", note: "The plan is written; the first run starts."} = payload
    end

    test "a ticket that needs what open tickets deliver waits for them, asks nobody and is planned once they are done", ctx do
      ticket! = fn name, phase ->
        n = System.unique_integer([:positive])
        :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: "issue-#{name}-#{n}", issue_identifier: "#{name}-#{n}", title: name, phase: phase})
        %{issue_id: "issue-#{name}-#{n}", identifier: "#{name}-#{n}"}
      end

      articles = ticket!.("ARTICLES", "Todo")
      admin = ticket!.("ADMIN", "QA")
      parked = ticket!.("PARKED", "Backlog")
      done = ticket!.("DONE", "Done")
      names = [articles.identifier, parked.identifier, "NONE-1", admin.identifier]
      wait = %{"wait_for" => %{"tickets" => names, "reason" => "It writes drafts into their tables."}, "plan" => nil, "update" => "I wait for the articles."}

      # The turn runs in a task of its own.
      test = self()

      turn = fn _plan, _issue, _run_id, prompt ->
        send(test, {:asked_with, prompt})
        {:ok, [answer(wait)], 9}
      end

      assert Conductor.run(plan(ctx), ctx.issue, turn: turn, worker_host: "elsewhere") == :again
      assert_received {:asked_with, prompt}
      [_text, open] = String.split(prompt, "\"open_tickets\"", parts: 2)
      assert open =~ articles.identifier and open =~ admin.identifier
      for hidden <- [parked, done, %{identifier: ctx.issue.identifier}], do: refute(open |> String.split("]") |> hd() =~ hidden.identifier)

      assert DependsOn.open_identifiers(ctx.issue_id) == [articles.identifier, admin.identifier]
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []
      assert events(ctx.issue_id, "plan.drafted") == []
      assert [%{payload: %{text: "I wait for the articles."}}] = events(ctx.issue_id, "conductor.update")
      notes = status_notes(ctx.issue_id)
      assert "This ticket waits for #{articles.identifier}, #{admin.identifier}: It writes drafts into their tables." in notes
      assert Enum.any?(notes, &(&1 =~ "the wait for #{parked.identifier} was not set: it is in Backlog"))
      assert Enum.any?(notes, &(&1 =~ "the wait for NONE-1 was not set: Symphony holds no such ticket"))

      # A message meanwhile plans nothing; once both are done, Grooming is due and plans.
      assert Conductor.groom_now(ctx.issue, "default", turn: fn _plan, _issue, _run_id, _prompt -> flunk("planned too early") end, settings: @on) == :ok

      for %{issue_id: id, identifier: identifier} <- [articles, admin] do
        :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: id, issue_identifier: identifier, phase: "Done"})
      end

      assert DependsOn.open_for(ctx.issue_id) == []
      assert groom_through(ctx, planned()) == :ok
    end

    test "a wait nothing can be made of is a step that failed, and one beside a question is the person's", ctx do
      own = %{"wait_for" => %{"tickets" => [ctx.issue.identifier], "reason" => "It needs itself."}, "update" => "I wait."}
      capture_log(fn -> assert groom(ctx, {:ok, [answer(own)], 9}) == :again end)
      assert Enum.any?(status_notes(ctx.issue_id), &(&1 =~ "it is this ticket"))
      assert Grooming.tries(Facts.events(ctx.issue_id)) == 1

      fresh = fresh!(ctx)
      asked = %{"wait_for" => %{"tickets" => [ctx.issue.identifier], "reason" => "It needs it."}, "ask_person" => question("continue")}
      assert groom(fresh, {:ok, [answer(asked)], 9}) == :held
      assert DependsOn.open_for(fresh.issue_id) == []
    end

    test "a plan with an empty list of layers is recorded with its checks", ctx do
      assert groom_through(ctx, planned(%{"layers" => []})) == :ok
      assert %{layers: []} = TicketPlan.current(ctx.issue_id)
      assert [%{id: "c1", kind: "outcome"}, %{id: "c2"}] = TicketChecks.list(ctx.issue_id)
    end

    test "a ticket with no description asks its title, and an ask that can't be recorded is logged", ctx do
      bare = %{ctx.issue | description: nil}
      assert Grooming.record_ask("default", bare, %{ctx.record | description: "  "}, []) == :ok
      assert [%{text: "Keep the list's filter"}] = TicketPlan.ask(ctx.issue_id)

      other = "issue-grooming-other-#{System.unique_integer([:positive])}"
      assert Grooming.record_ask("default", %Issue{id: other}, %{}, []) == :ok
      assert TicketPlan.ask(other) == []

      # A store that refuses the ask stops the turn: its plan would overwrite words nobody holds.
      unasked = %{bare | id: other}
      log = capture_log(fn -> assert {:error, :invalid_repo_key} = Grooming.record_ask(nil, unasked, %{}, []) end)
      assert log =~ "Grooming could not record the ask issue_id=#{other}"
    end

    test "an ask too long to record is never cut: the ticket starts without a plan, with one note", ctx do
      long = %{ctx.issue | description: String.duplicate("x", TicketPlan.ask_max() + 1)}
      assert Grooming.record_ask("default", long, ctx.record, []) == {:error, :ask_too_long}
      assert Grooming.record_ask("default", long, ctx.record, []) == {:error, :ask_too_long}
      assert TicketPlan.ask(ctx.issue_id) == []
      assert [note] = status_notes(ctx.issue_id)
      assert note =~ "longer than 100000 characters"

      refute Grooming.due?(:implementation, Facts.read_events(ctx.issue_id))

      at_the_limit = %{ctx.issue | description: String.duplicate("x", TicketPlan.ask_max())}
      assert Grooming.record_ask("default", at_the_limit, ctx.record, []) == :ok
    end

    test "where the waiting state is off, a split is recorded as a single ticket's plan", ctx do
      settings = Config.settings!()
      capture_log(fn -> assert :disabled = SubIssueWait.check_tracker_state(settings, [], tracker: NoWaitingState) end)
      on_exit(fn -> SubIssueWait.reset_for_test("Waiting on sub-tickets") end)

      log = capture_log(fn -> assert groom_through(ctx, planned(%{"shape" => "split", "sub_tickets" => subs()})) == :ok end)

      assert log =~ "Grooming planned a split issue_id=#{ctx.issue_id}"
      assert log =~ "sub_tickets=2"
      plan = TicketPlan.current(ctx.issue_id)
      assert plan.shape == "single"
      refute Map.has_key?(plan, :sub_tickets)
      refute Grooming.split_due?(:implementation, Facts.events(ctx.issue_id))
    end

    test "a ticket labelled plan is groomed like any other: it loses the label and its first coding run follows", ctx do
      labelled = %{ctx.issue | labels: ["Plan", "type:bug", "breakdown"]}
      :ok = RunStore.put_ticket_state(Map.put(ctx.record, :labels, labelled.labels))
      assert Grooming.due?(SymphonyElixir.RunKind.classify(labelled), [])

      log = capture_log(fn -> assert groom_through(%{ctx | issue: labelled}, planned(), tracker: Labels) == :ok end)

      assert_received {:label_removed, _issue_id, "Plan"}
      assert log =~ "Grooming could not take the label off issue_id=#{ctx.issue_id}"
      assert log =~ "label=breakdown"
      assert RunStore.get_ticket_state(ctx.issue_id).labels == ["type:bug"]
      assert [note] = status_notes(ctx.issue_id)
      assert note =~ "took the Plan and breakdown label off"
      assert TicketPlan.groomed?(ctx.issue_id)
      assert Grooming.take_over("default", ctx.issue) == :unchanged
    end
  end

  describe "a turn that writes a split" do
    setup ctx do
      SubIssueWait.reset_for_test("Waiting on sub-tickets")
      Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
      issue = %{ctx.issue | team: %{key: "MT"}, assignee_id: "user-1"}
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_create_issue_result) end)
      %{issue: issue}
    end

    defp no_turn, do: fn _plan, _issue, _run_id, _prompt -> flunk("a split runs no turn") end

    # The record Symphony holds of the ticket `identifier` names.
    defp record_of(identifier) do
      {:ok, %{id: id}} = TicketRecord.fetch(identifier)
      id |> RunStore.get_ticket_state() |> TicketState.normalize()
    end

    test "creates the sub-tickets in the record and parks the ticket, whose run does not start, with Linear down", ctx do
      # Linear refuses every create: the split is made in Symphony's record and its copies come later.
      Application.put_env(:symphony_elixir, :memory_tracker_create_issue_result, {:error, :linear_down})
      # As long as the ask a real draft lost the end of.
      long = String.pad_trailing("Add the filter.", 4_830, " It keeps the sort.") <> "!"
      entries = List.update_at(subs(), 0, &Map.put(&1, "ask", long))
      capture_log(fn -> assert groom_through(ctx, planned(%{"shape" => "split", "sub_tickets" => entries})) == :again end)

      assert_received {:memory_tracker_state_update, parent_id, "Waiting on sub-tickets"}
      assert parent_id == ctx.issue_id
      current = TicketPlan.current(ctx.issue_id)
      assert %{version: 2, shape: "split", sub_tickets: [%{identifier: api}, %{identifier: list}]} = current
      {:ok, prefix} = TicketIssuer.prefix("default")
      assert String.starts_with?(api, prefix <> "-") and String.starts_with?(list, prefix <> "-")

      # Both in Todo under the ticket, the list's dependency on the API stored with it.
      parent_identifier = ctx.issue.identifier
      api_record = record_of(api)
      assert %{phase: "Todo", title: "The API", depends_on: [], parent: %{identifier: ^parent_identifier}} = api_record
      assert [%{source: "parent", text: ^long}] = TicketPlan.ask(api_record.issue_id)
      assert %{phase: "Todo", title: "The list", depends_on: [%{issue_id: api_id}]} = list_record = record_of(list)
      assert api_id == api_record.issue_id
      assert TicketState.linear_behind?(api_record) and TicketState.linear_behind?(list_record)
      assert [%{payload: %{junction: "grooming"}}] = events(ctx.issue_id, "conductor.update")

      # A first run about to start on it again (a person moved it back) meets the split, never a turn.
      events = Facts.events(ctx.issue_id)
      refute Grooming.due?(:implementation, events)
      assert Grooming.split_due?(:implementation, events)
      refute Grooming.split_due?(:qa, events)
      assert Conductor.dispatch_junction(:implementation, events) == "grooming"
      assert Conductor.run(plan(ctx), ctx.issue, turn: no_turn()) == :again
      assert Conductor.run(plan(ctx, %{unavailable: "anthropic"}), ctx.issue, turn: no_turn()) == :again
      assert [%{identifier: ^api}, %{identifier: ^list}] = TicketPlan.current(ctx.issue_id).sub_tickets
    end

    test "a sub-ticket whose plan the split wrote starts with its trace, and a message to it has its own Conductor change that plan first", ctx do
      Application.put_env(:symphony_elixir, :memory_tracker_create_issue_result, {:error, :linear_down})
      own = Map.update!(written(), "checks", &Enum.take(&1, 1))
      entries = Enum.map(subs(), &Map.put(&1, "plan", own))
      split = planned(%{"shape" => "split", "sub_tickets" => entries})
      capture_log(fn -> assert groom_through(ctx, split) == :again end)

      [api, list] = Enum.map(TicketPlan.current(ctx.issue_id).sub_tickets, &record_of(&1.identifier))
      child = fn record -> %{ctx | issue_id: record.issue_id, issue: %{ctx.issue | id: record.issue_id, identifier: record.issue_identifier, title: record.title}} end
      assert PlanTrace.next_step(Facts.events(api.issue_id), []) == :trace
      only_traced = fn %{junction: "plan_trace"}, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(trace())], 500} end
      assert Conductor.run(plan(child.(api)), child.(api).issue, turn: only_traced, worker_host: "elsewhere") == :again
      assert Conductor.run(plan(child.(api)), child.(api).issue, turn: no_turn(), worker_host: "elsewhere") == :ok
      assert %{version: 1, text: "Approach: store the filter with the view state."} = TicketPlan.current(api.issue_id)

      # The second has not started: a person's message to it is newer than the plan it was given.
      {:ok, _message} = TicketEvents.record("default", list.issue_id, "message.sent", %{text: "Per window, please."}, actor: {:person, "Tony"})
      assert PlanTrace.next_step(Facts.events(list.issue_id), []) == :draft
      test = self()

      redraft = fn %{junction: "grooming"}, _issue, _run_id, prompt ->
        [_instructions, facts] = String.split(prompt, ~r/The facts \(JSON[^\n]*\n/, parts: 2)
        send(test, {:facts, Jason.decode!(facts)})
        change = %{"text_edits" => [%{"find" => "the view state", "replace" => "each window's view state"}]}
        {:ok, [answer(%{"plan_change" => change, "update" => "Per window.\n\nNext: one run."})], 1}
      end

      assert Conductor.run(plan(child.(list)), child.(list).issue, turn: redraft, worker_host: "elsewhere") == :again
      assert_received {:facts, %{"last_draft" => %{"text" => "Approach: store the filter with the view state."}, "messages" => [%{"text" => "Per window, please."}]}}
      assert %{payload: %{text: "Approach: store the filter with each window's view state."}} = PlanTrace.draft(Facts.events(list.issue_id))
      assert PlanTrace.next_step(Facts.events(list.issue_id), []) == :trace
    end

    test "a split a limit cut is asked for again without its sub-tickets' plans, and each sub-ticket is then groomed on its own", ctx do
      own = Map.update!(written(), "checks", &Enum.take(&1, 1))
      whole = planned(%{"shape" => "split", "sub_tickets" => Enum.map(subs(), &Map.put(&1, "plan", own))})
      # A first draft with the plans, which its trace finds a gap in: the redraft is the turn that is cut.
      gap = %{"id" => "x", "segment" => "p1", "missing" => "Who sorts?", "would_cause" => "No sort.", "suggested_fix" => "Say it.", "severity" => "major", "needs_director" => false}
      assert groom(ctx, whole) == :again
      found = fn %{junction: "plan_trace"}, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(trace([gap]))], 1} end
      assert Conductor.run(plan(ctx), ctx.issue, turn: found, worker_host: "elsewhere") == :again

      test = self()

      reads = fn answered ->
        fn _plan, _issue, _run_id, prompt ->
          send(test, {:facts, prompt |> String.split(~r/The facts \(JSON[^\n]*\n/) |> List.last() |> Jason.decode!()})
          answered.()
        end
      end

      never = reads.(fn -> Process.sleep(:infinity) end)
      capture_log(fn -> assert Conductor.run(plan(ctx, %{timeout_ms: 300}), ctx.issue, turn: never, worker_host: "elsewhere") == :again end)
      assert_received {:facts, %{"last_draft" => %{"sub_tickets" => [%{"plan" => _api}, _list]}} = facts}
      refute Map.has_key?(facts, "leave_sub_ticket_plans_out")
      assert %{payload: %{exit: "timed out", signal_details: %{cut_by: "time_limit"}}} = List.last(events(ctx.issue_id, "run.ended"))

      # The shorter one cut too is the first failure that counts, so the person is not asked yet.
      cut = reads.(fn -> {:error, :answer_cut, 5} end)
      capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, turn: cut, worker_host: "elsewhere") == :again end)
      assert_received {:facts, %{"leave_sub_ticket_plans_out" => true, "earlier_tries" => [%{"reason" => reason}], "last_draft" => %{"sub_tickets" => [api, _list]}}}
      assert reason =~ "the turn ran past its time limit. The next try leaves the plan of each sub-ticket of a split to that sub-ticket's own Grooming"
      refute Map.has_key?(api, "plan")
      assert %{payload: %{signal_details: %{cut_by: "answer_length"}}} = List.last(events(ctx.issue_id, "run.ended"))

      shorter = reads.(fn -> planned(%{"shape" => "split", "sub_tickets" => subs()}) end)
      assert Conductor.run(plan(ctx), ctx.issue, turn: shorter, worker_host: "elsewhere") == :again
      assert_received {:facts, %{"earlier_tries" => [_cut, %{"reason" => "Grooming did not finish: its answer ran past the model's length limit."}]}}

      closes = fn
        _plan, _issue, _run_id, "You check" <> _rest -> {:ok, [Jason.encode!(%{"earlier" => [%{"id" => "g1", "state" => "closed", "proof" => "It says it."}]})], 1}
        _plan, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(trace())], 1}
      end

      assert Conductor.run(plan(ctx), ctx.issue, turn: closes, worker_host: "elsewhere") == :again
      capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, turn: no_turn(), worker_host: "elsewhere") == :again end)
      records = Enum.map(TicketPlan.current(ctx.issue_id).sub_tickets, &record_of(&1.identifier))
      assert [:draft, :draft] = for(record <- records, do: PlanTrace.next_step(Facts.events(record.issue_id), []))
    end

    test "a sub-ticket an interrupted split left with no ask is given its ask and its plan", ctx do
      own = Map.update!(written(), "checks", &Enum.take(&1, 1))
      [entry | _rest] = subs()
      split = planned(%{"shape" => "split", "sub_tickets" => [Map.put(entry, "plan", own)]})
      no_team = [routed_teams: fn _repo -> [] end]
      capture_log(fn -> assert groom_through(%{ctx | issue: %{ctx.issue | team: nil}}, split, no_team) == :again end)

      # Created under the ticket, and the process stopped before anything more was written.
      left = "left-behind-#{System.unique_integer([:positive])}"
      :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: left, issue_identifier: "LEFT-1", phase: "Todo", title: "The API", parent: %{identifier: ctx.issue.identifier}})
      {:ok, _filed} = TicketEvents.record("default", ctx.issue_id, "ticket.filed", %{identifier: "LEFT-1", title: "The API", kind: "split_off", by: "conductor"}, [])

      capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, turn: no_turn()) == :again end)
      assert [%{identifier: "LEFT-1"}] = TicketPlan.current(ctx.issue_id).sub_tickets
      assert [%{text: "Add the filter."}] = TicketPlan.ask(left)
      assert PlanTrace.next_step(Facts.events(left), []) == :trace
    end

    test "a ticket labelled plan is split too, and its label is taken off", ctx do
      labelled = %{ctx.issue | labels: ["plan"]}
      :ok = RunStore.put_ticket_state(Map.put(ctx.record, :labels, labelled.labels))

      assert groom_through(%{ctx | issue: labelled}, planned(%{"shape" => "split", "sub_tickets" => subs()})) == :again

      assert RunStore.get_ticket_state(ctx.issue_id).labels == []
      assert_received {:memory_tracker_state_update, _parent, "Waiting on sub-tickets"}
    end

    test "a split that keeps failing is tried again, then the person is asked", ctx do
      # A ticket with no team, in a repo with no routed team, gets no sub-ticket: there is no team to file in.
      teamless = %{ctx.issue | team: nil}
      split = planned(%{"shape" => "split", "sub_tickets" => subs()})
      no_team = [routed_teams: fn _repo -> [] end]

      log = capture_log(fn -> assert groom_through(%{ctx | issue: teamless}, split, no_team) == :again end)
      assert log =~ "Grooming could not split the ticket issue_id=#{ctx.issue_id}"
      assert log =~ "sub-ticket s1 could not be created: the repo \"default\" has no team Symphony can file in"
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []

      capture_log(fn -> assert Conductor.run(plan(ctx), teamless, [turn: no_turn()] ++ no_team) == :again end)
      capture_log(fn -> assert Conductor.run(plan(ctx), teamless, [turn: no_turn()] ++ no_team) == :held end)

      assert [%{title: "The sub-tickets could not be created"}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert length(status_notes(ctx.issue_id)) == 3
      refute_received {:memory_tracker_state_update, _parent, "Waiting on sub-tickets"}

      # Once its team is known, the next dispatch finishes the split.
      assert Conductor.run(plan(ctx), ctx.issue, turn: no_turn()) == :again
      assert_received {:memory_tracker_state_update, _parent, "Waiting on sub-tickets"}
      assert [%{identifier: api}, %{identifier: _list}] = TicketPlan.current(ctx.issue_id).sub_tickets
      assert %{phase: "Todo"} = record_of(api)
    end

    test "a split Symphony refuses is an answer it can't read, and the try is counted", ctx do
      adopt = [%{"title" => "The API", "ask" => "Add the filter.", "identifier" => "MT-404"}]
      log = capture_log(fn -> assert groom(ctx, planned(%{"shape" => "split", "sub_tickets" => adopt})) == :again end)

      assert log =~ "sub-ticket s1 names MT-404, which is not a sub-ticket of this ticket"
      refute TicketPlan.groomed?(ctx.issue_id)
      assert Grooming.tries(Facts.events(ctx.issue_id)) == 1
    end
  end

  describe "a ticket that already has sub-tickets" do
    setup ctx do
      SubIssueWait.reset_for_test("Waiting on sub-tickets")
      by_hand = [%{id: "h1", identifier: "MT-51", state: "Todo"}, %{id: "h2", identifier: "MT-52", state: "Done"}, %{id: "h3", identifier: "MT-53"}]
      # One more was filed under it since the issue was read: its record names the ticket as parent.
      :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: "h4", issue_identifier: "MT-54", phase: "Backlog", parent: %{identifier: ctx.issue.identifier}})
      %{issue: %{ctx.issue | sub_issues: by_hand}}
    end

    test "a split names every one that has not ended, or it is refused with the ones it left out", ctx do
      checks = [%{kind: "outcome", statement: "x", proof: "test"}]
      base = %{shape: "split", layers: ["api"], summary: "s", text: "t", checks: checks, size: %{tokens: 1, runs: 1}}
      plan = fn entries -> Map.put(base, :sub_tickets, entries) end
      entry = fn key, identifier -> %{key: key, title: "Part #{key}", ask: "Build it.", after: [], identifier: identifier} end
      new = %{key: "s9", title: "The rest", ask: "Build it.", after: []}

      assert {:error, why} = Grooming.write_plan("default", ctx.issue, plan.([new, entry.("s1", "MT-51")]))
      assert why =~ "its plan was refused: its split leaves out MT-53, MT-54, which the ticket already has as sub-tickets"
      refute TicketPlan.groomed?(ctx.issue_id)

      # The one that ended needs no entry, and a single plan names none.
      named = [new, entry.("s1", "MT-51"), entry.("s2", "MT-53"), entry.("s3", "MT-54")]
      assert {:ok, _event} = Grooming.write_plan("default", ctx.issue, plan.(named))
      assert {:ok, _event} = Grooming.write_plan("default", ctx.issue, %{base | shape: "single"}, new_ask: true)
    end
  end

  # What a run used, by kind, on its `run.ended`: each prompt's last report, one cut at the time limit too.
  test "a run's tokens are recorded by kind over every prompt of it", ctx do
    test = self()

    said = fn
      %{resume_session_id: "s1", report_usage: report}, _issue, _run_id, _prompt ->
        report.(%{new_input_tokens: 5, cached_input_tokens: 50, output_tokens: 7})
        send(test, :asked_again)
        Process.sleep(:infinity)

      %{report_usage: report}, _issue, _run_id, _prompt ->
        report.(%{new_input_tokens: 10, cached_input_tokens: 0, output_tokens: 1})
        report.(%{new_input_tokens: 30, cached_input_tokens: 100, output_tokens: 20})
        {:ok, ["no plan"], 150, "s1"}
    end

    capture_log(fn -> assert Conductor.run(plan(ctx, %{timeout_ms: 500}), ctx.issue, turn: said, worker_host: "elsewhere") == :again end)
    assert_received :asked_again
    assert [%{run_id: run_id, payload: %{tokens: 212, signal_details: details}}] = events(ctx.issue_id, "run.ended")
    assert %{usage: usage, cut_by: "time_limit"} = details
    assert usage == %{new_input_tokens: 35, cached_input_tokens: 150, output_tokens: 27}
    assert %{tokens: %{total_tokens: 212}} = Enum.find(RunStore.list_runs(), &(&1.run_id == run_id))
    # The answer given back and the limit that cut the second one are both why the try failed.
    assert [note] = status_notes(ctx.issue_id)
    assert note =~ "unreadable answer: "
    assert note =~ "; asked again, the turn ran past its time limit. The next try leaves the plan of each sub-ticket"
  end

  # The loop of drafts and traces, through the same entry as a dispatch takes (`Conductor.run/3`).
  describe "the plan's loop of drafts and traces" do
    # One step: a reviewer who finds `majors` major gaps in the draft and says every earlier one is closed.
    # `{:for_director, majors}` are gaps only the Director can settle.
    defp step(ctx, majors, plan_attrs \\ %{})
    defp step(ctx, {:for_director, majors}, plan_attrs), do: step(ctx, for(n <- 1..majors, do: %{major(n) | "needs_director" => true}), plan_attrs)
    defp step(ctx, majors, plan_attrs) when is_integer(majors), do: step(ctx, for(n <- 1..majors//1, do: major(n)), plan_attrs)

    defp step(ctx, gaps_found, plan_attrs) do
      test = self()

      script = fn
        %{junction: "plan_trace"}, _issue, _run_id, "You check" <> _rest = prompt ->
          %{"earlier_gaps" => gaps} = facts = prompt_facts(prompt)
          send(test, {:earlier, facts})
          {:ok, [Jason.encode!(%{"earlier" => for(%{"id" => id} <- gaps, do: %{"id" => id, "state" => "closed", "proof" => "The plan says it."})})], 1}

        %{junction: "plan_trace"}, _issue, _run_id, prompt ->
          send(test, {:review, prompt_facts(prompt)})
          {:ok, [Jason.encode!(trace(gaps_found))], 1}

        %{junction: "grooming"}, _issue, _run_id, prompt ->
          send(test, {:drafting, prompt_facts(prompt)})
          planned(plan_attrs)
      end

      Conductor.run(plan(ctx), ctx.issue, turn: script, worker_host: "elsewhere", surroundings: fn -> %{} end)
    end

    @events_table :symphony_run_store_ticket_events

    defp major(n),
      do: %{
        "id" => "x#{n}",
        "segment" => "p1",
        "missing" => "Nobody stores part #{n}.",
        "would_cause" => "It is lost.",
        "suggested_fix" => "Store it.",
        "severity" => "major",
        "needs_director" => false
      }

    defp prompt_facts(prompt) do
      [_instructions, facts] = String.split(prompt, ~r/The facts \(JSON[^\n]*\n/, parts: 2)
      Jason.decode!(facts)
    end

    # Each trace's round: the draft and the trace, whose step asks nothing yet.
    defp rounds(ctx, counts) do
      for majors <- counts do
        assert step(ctx, majors) == :again
        assert step(ctx, majors) == :again
      end
    end

    defp open_question(ctx) do
      assert [question] = Questions.open({:ticket, "default", ctx.issue_id})
      question
    end

    defp answer!(ctx, question, answer), do: assert({:ok, _answered} = Questions.answer({:ticket, "default", ctx.issue_id}, question.id, answer))

    test "a draft reads the gaps of the one before it, and its reviewer nothing of them until its trace is written", ctx do
      rounds(ctx, [2])
      assert_received {:drafting, first}
      refute Map.has_key?(first, "open_gaps")
      assert_received {:review, _facts}
      refute_received {:earlier, _facts}

      assert step(ctx, 0) == :again
      assert_received {:drafting, %{"open_gaps" => [%{"id" => "g1"}, %{"id" => "g2"}], "last_draft" => %{"text" => _text}, "last_trace" => %{"segments" => [_segment]}}}

      assert step(ctx, 0) == :again
      assert_received {:review, review}
      refute Enum.any?(~w(trace earlier_gaps open_gaps last_draft round version answers_to_gaps), &Map.has_key?(review, &1))
      refute Jason.encode!(review) =~ "Nobody stores"
      assert_received {:earlier, %{"trace" => %{"gaps" => []}, "earlier_gaps" => [%{"id" => "g1"}, %{"id" => "g2"}]}}
      assert [_first, %{payload: %{earlier: [%{id: "g1", state: "closed"}, %{id: "g2", state: "closed"}]}}] = events(ctx.issue_id, "plan.traced")

      assert step(ctx, 0) == :ok
      refute_received {:drafting, _facts}
      assert TicketPlan.groomed?(ctx.issue_id)
    end

    # One gap raised, answered by a redraft given as a change, and closed by the one turn that traces it.
    # `sessions` says what a prompt of the reviewer's may be asked in: `:resumed` or `:lost`, a session
    # its provider no longer has.
    defp redrafted_and_traced(ctx, change, sessions) do
      test = self()
      assert groom(ctx, planned()) == :again
      assert step(ctx, 1) == :again
      flush()

      script = fn
        %{junction: "grooming"}, _issue, _run_id, _prompt ->
          {:ok, [answer(%{"plan" => nil, "plan_change" => change, "update" => "One change.", "answers" => [%{"gap" => "g1", "answer" => "Named."}]})], 1}

        %{resume_session_id: "sess-trace"} = plan, _issue, run_id, prompt ->
          send(test, {:asked_in_session, run_id, prompt, plan.timeout_ms})
          marks = %{"earlier" => [%{"id" => "g1", "state" => "closed", "proof" => "Named."}]}
          if sessions == :resumed, do: {:ok, [Jason.encode!(marks)], 20, "sess-trace"}, else: {:error, {:resume_not_found, %{}}, 0}

        _plan, _issue, run_id, "You check" <> _rest = prompt ->
          send(test, {:asked_whole, run_id, prompt_facts(prompt)})
          {:ok, [Jason.encode!(%{"earlier" => [%{"id" => "g1", "state" => "partly", "proof" => "Half."}]})], 3}

        _plan, _issue, run_id, prompt ->
          send(test, {:traced, run_id, prompt})
          {:ok, [Jason.encode!(trace())], 100, "sess-trace"}
      end

      step = fn -> Conductor.run(plan(ctx), ctx.issue, turn: script, worker_host: "elsewhere", surroundings: fn -> %{} end) end
      assert step.() == :again
      runs = length(events(ctx.issue_id, "run.started"))
      assert step.() == :again
      assert length(events(ctx.issue_id, "run.started")) == runs + 1
      step
    end

    @named %{"text_edits" => [%{"find" => "the view state", "replace" => "the view state, in ViewState.swift"}]}

    test "a gap is answered by a change of the draft and closed in the turn that traces it, in its own session", ctx do
      publish = redrafted_and_traced(ctx, @named, :resumed)

      # The draft is stored whole, as one written whole is: every reader sees a plan, its checks under their ids.
      assert [%{payload: whole}, %{payload: changed}] = events(ctx.issue_id, "plan.drafted")
      assert changed.text == "Approach: store the filter with the view state, in ViewState.swift."
      assert Map.drop(changed, [:text, :version, :began_at, :answers, :update]) == Map.drop(whole, [:text, :version, :began_at, :answers, :update])
      assert Map.keys(changed) -- Map.keys(whole) == [:answers]

      # One run traced and marked: the gap reached it only after its trace, without the facts it already had.
      assert_received {:traced, run_id, review}
      refute review =~ "Nobody stores"
      assert_received {:asked_in_session, ^run_id, marking, timeout_ms}
      assert marking =~ "Nobody stores part 1."
      refute marking =~ "ViewState.swift"
      assert timeout_ms <= 5_000
      assert [_first, %{run_id: ^run_id, payload: traced}] = events(ctx.issue_id, "plan.traced")
      assert [%{run_id: ^run_id, payload: %{earlier: []}}] = events(ctx.issue_id, "plan.trace_read")
      assert %{gaps: [], earlier: [%{id: "g1", state: "closed"}]} = traced
      assert %{payload: %{tokens: 120}} = List.last(events(ctx.issue_id, "run.ended"))

      assert publish.() == :ok
      assert TicketPlan.current(ctx.issue_id).text == changed.text
    end

    test "the marks are asked of a fresh session, with all the facts, when the one that traced is gone", ctx do
      _publish = redrafted_and_traced(ctx, @named, :lost)
      assert_received {:asked_in_session, run_id, _prompt, _timeout_ms}
      assert_received {:asked_whole, ^run_id, %{"plan" => %{"text" => "Approach: " <> _rest}} = facts}
      assert %{"trace" => %{"segments" => [_segment]}, "earlier_gaps" => [%{"id" => "g1"}]} = facts
      assert [_first, %{payload: %{earlier: [%{id: "g1", state: "partly"}]}}] = events(ctx.issue_id, "plan.traced")
    end

    test "a change that cannot be made goes back in the same turn, with why", ctx do
      rounds(ctx, [1])
      test = self()

      script = fn _plan, _issue, _run_id, prompt ->
        send(test, {:asked, prompt})
        edit = if prompt =~ "Symphony refused your answer", do: @named, else: %{"text_edits" => [%{"find" => "the store", "replace" => "x"}]}
        {:ok, [answer(%{"plan_change" => edit, "update" => "One change."})], 1}
      end

      assert Conductor.run(plan(ctx), ctx.issue, turn: script, worker_host: "elsewhere") == :again
      assert_received {:asked, _first}
      assert_received {:asked, again}
      assert again =~ ~s(`plan_change.text_edits[1]` finds "the store" nowhere)
      assert [_first, %{payload: %{text: "Approach: store the filter with the view state, in ViewState.swift."}}] = events(ctx.issue_id, "plan.drafted")
      assert status_notes(ctx.issue_id) == []
    end

    test "traces that stop converging close the loop: the gaps go into one more draft, published with no trace and no question", ctx do
      rounds(ctx, [2, 3, 3])
      flush()
      assert step(ctx, 0) == :again
      assert_received {:drafting, %{"open_gaps" => [_first, _second, _third]}}
      refute TicketPlan.groomed?(ctx.issue_id)

      assert step(ctx, 0) == :ok
      refute_received {:review, _facts}
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []
      assert length(events(ctx.issue_id, "plan.traced")) == 3
      assert length(events(ctx.issue_id, "plan.drafted")) == 4
      assert [_written] = events(ctx.issue_id, "plan.written")

      assert [%{payload: %{text: update}}] = events(ctx.issue_id, "conductor.update")

      assert update ==
               "I read this as one small change.\n\nThe gaps the last check found were worked into this plan; code review checks them before anything merges.\n\nNext: one coding run."
    end

    test "traces that stop converging ask the Director about a gap only they can settle, and their pick publishes the draft as it stands", ctx do
      rounds(ctx, [2, 2, {:for_director, 2}])
      assert step(ctx, 0) == :held
      question = open_question(ctx)
      assert question.title == "The plan still has gaps"
      assert question.question =~ "2, 2, 2"
      refute TicketPlan.groomed?(ctx.issue_id)

      # The answer starts what the ticket is owed at once, with no poll.
      Process.register(self(), Orchestrator)
      answer!(ctx, question, "1")
      Process.unregister(Orchestrator)
      id = ctx.issue_id
      assert_received {:"$gen_cast", {:conductor_owed, ^id}}

      assert step(ctx, 0) == :ok
      assert TicketPlan.groomed?(ctx.issue_id)
      assert length(events(ctx.issue_id, "plan.traced")) == 3
      assert [%{payload: %{text: update}}] = events(ctx.issue_id, "conductor.update")
      refute update =~ "code review checks them"
    end

    test "five traces ask about such a gap too, and Trace again traces the same draft once more", ctx do
      rounds(ctx, [6, 5, 4, 3, {:for_director, 2}])
      assert step(ctx, 0) == :held
      answer!(ctx, open_question(ctx), "2")
      assert step(ctx, 1) == :again
      assert [draft, _later] = events(ctx.issue_id, "plan.traced") |> Enum.take(-2) |> Enum.map(& &1.payload.draft_id) |> then(fn [a, b] -> [a, a == b] end)
      assert is_binary(draft)
      assert length(events(ctx.issue_id, "plan.drafted")) == 5
      # One gap is open: the loop goes on with a new draft, its count begun again.
      assert step(ctx, 0) == :again
      assert length(events(ctx.issue_id, "plan.drafted")) == 6
    end

    test "words of the Director's own go whole to the next draft and to its reviewer, as what is asked", ctx do
      rounds(ctx, [2, 2, {:for_director, 2}])
      assert step(ctx, 0) == :held
      words = String.duplicate("Mind the empty list. ", 100) <> "Keep the sort order too."
      answer!(ctx, open_question(ctx), words)
      flush()

      assert step(ctx, 0) == :again
      assert_received {:drafting, facts}
      assert Jason.encode!(facts) =~ "Keep the sort order too."
      assert step(ctx, 0) == :again
      assert_received {:review, %{"messages" => [^words]}}
      assert step(ctx, 0) == :ok
    end

    test "an ask or a message that comes mid-loop is in the next draft, and nothing older is published", ctx do
      rounds(ctx, [0])
      flush()
      {:ok, _ask} = TicketPlan.record_ask("default", ctx.issue_id, "And keep the sort.", source: "message")
      assert step(ctx, 0) == :again
      assert_received {:drafting, %{"asks" => [_linear, %{"text" => "And keep the sort."}]}}

      {:ok, _message} = TicketEvents.record("default", ctx.issue_id, "message.sent", %{text: "Only on the list."}, actor: %{kind: :person, name: "Tony"})
      assert step(ctx, 0) == :again
      assert_received {:drafting, %{"messages" => [%{"text" => "Only on the list."}]}}
      assert step(ctx, 0) == :again
      assert_received {:review, %{"messages" => ["Only on the list."]}}
      refute TicketPlan.groomed?(ctx.issue_id)
      assert step(ctx, 0) == :ok
      assert length(events(ctx.issue_id, "plan.drafted")) == 3
    end

    test "a draft refused by the time it is published is drafted again with why, and a second one asks", ctx do
      split = %{"shape" => "split", "sub_tickets" => subs()}

      publish_refused = fn name ->
        assert step(ctx, 0, split) == :again
        assert step(ctx, 0, split) == :again
        # A sub-ticket filed meanwhile, which the draft does not name.
        :ok =
          RunStore.put_ticket_state(%{
            repo_key: "default",
            issue_id: "sub-#{ctx.issue_id}-#{name}",
            issue_identifier: "SUB-#{name}",
            phase: "Todo",
            title: name,
            parent: %{id: ctx.issue_id, identifier: ctx.issue.identifier}
          })

        capture_log(fn -> assert step(ctx, 0, split) == :again end)
        :ok = RunStore.delete_ticket_state("sub-#{ctx.issue_id}-#{name}")
      end

      publish_refused.("one")
      assert [%{payload: %{reason: reason}}] = events(ctx.issue_id, "plan.publish_refused")
      assert reason =~ "SUB-one"
      refute TicketPlan.groomed?(ctx.issue_id)
      flush()

      publish_refused.("two")
      assert_received {:drafting, %{"publish_refused" => ^reason}}
      assert step(ctx, 0, split) == :held
      assert %{title: "The plan could not be finished"} = question = open_question(ctx)
      answer!(ctx, question, "1")
      assert step(ctx, 0) == :again
    end

    test "a step the store will not write waits, and is taken again once it will", ctx do
      assert groom(ctx, planned()) == :again

      refusing = fn plan, issue, run_id, prompt ->
        {:atomic, :ok} = :mnesia.change_table_access_mode(@events_table, :read_only)
        turn(planned()).(plan, issue, run_id, prompt)
      end

      on_exit(fn -> :mnesia.change_table_access_mode(@events_table, :read_write) end)
      traced = fn -> Conductor.run(plan(ctx), ctx.issue, turn: refusing, worker_host: "elsewhere") end
      log = capture_log(fn -> assert {:wait, "a failed step of Grooming could not be counted" <> _why} = traced.() end)
      assert log =~ "the trace of its plan could not be recorded"

      {:atomic, :ok} = :mnesia.change_table_access_mode(@events_table, :read_write)
      assert events(ctx.issue_id, "plan.traced") == []
      assert groom(ctx, planned()) == :again

      {:atomic, :ok} = :mnesia.change_table_access_mode(@events_table, :read_only)
      assert {:wait, "its plan could not be recorded" <> _why} = groom(ctx, planned())
      {:atomic, :ok} = :mnesia.change_table_access_mode(@events_table, :read_write)
      assert events(ctx.issue_id, "plan.publish_refused") == []
      assert groom(ctx, planned()) == :ok
    end

    test "a refused draft whose refusal the store will not write waits", ctx do
      split = planned(%{"shape" => "split", "sub_tickets" => subs()})
      for _step <- 1..2, do: assert(groom(ctx, split) == :again)
      sub = "sub-#{ctx.issue_id}"
      parent = %{id: ctx.issue_id, identifier: ctx.issue.identifier}
      ticket = %{repo_key: "default", issue_id: sub, issue_identifier: "SUB-1", phase: "Todo", title: "One"}
      :ok = RunStore.put_ticket_state(Map.put(ticket, :parent, parent))

      on_exit(fn -> :mnesia.change_table_access_mode(@events_table, :read_write) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(@events_table, :read_only)
      capture_log(fn -> assert {:wait, "the ticket's record could not be written" <> _why} = groom(ctx, split) end)
    end

    # MA-33: a plan 1,515 characters over the limit came back 206 over, both written from nothing, and the run was lost.
    test "a plan whose text is too long is put right in the session that wrote it, told by how much, and twice when it still is", ctx do
      test = self()
      text = fn length -> String.duplicate("a", length) end

      turn = fn plan, _issue, run_id, prompt ->
        send(test, {:asked, run_id, plan[:resume_session_id], prompt})
        lengths = %{nil => 21_515, "session-1" => 20_206, "session-2" => 20_000}
        {:ok, [answer], tokens} = planned(%{"text" => text.(lengths[plan[:resume_session_id]])})
        {:ok, [answer], tokens, %{nil => "session-1", "session-1" => "session-2", "session-2" => "session-3"}[plan[:resume_session_id]]}
      end

      capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, turn: turn, worker_host: "elsewhere") == :again end)
      assert_received {:asked, run_id, nil, first}
      assert_received {:asked, ^run_id, "session-1", second}
      assert_received {:asked, ^run_id, "session-2", third}
      assert first =~ "this turn is Grooming"
      # The session holds its prompt and its answer: it is told the refusal alone.
      refute second =~ "this turn is Grooming"
      assert second =~ "`plan.text` holds 21515 characters, and it may hold at most 20000 (1515 too many): nothing of it is cut"
      assert third =~ "(206 too many)"

      assert [%{payload: %{text: written}}] = events(ctx.issue_id, "plan.drafted")
      assert String.length(written) == 20_000
      assert [%{payload: %{exit: "answered", tokens: 27_000}}] = events(ctx.issue_id, "run.ended")
      assert status_notes(ctx.issue_id) == []
    end

    test "a refused answer whose session can't be resumed goes back with the whole prompt and the answer in it", ctx do
      test = self()

      turn = fn plan, _issue, _run_id, prompt ->
        send(test, {:asked, plan[:resume_session_id], prompt})

        cond do
          plan[:resume_session_id] -> {:error, {:resume_not_found, %{session_id: "session-1", message: "No conversation found"}}, 0}
          prompt =~ "Symphony refused your answer" -> planned()
          true -> planned(%{"shape" => "both"}) |> Tuple.insert_at(3, "session-1")
        end
      end

      capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, turn: turn, worker_host: "elsewhere") == :again end)
      assert_received {:asked, nil, first}
      assert_received {:asked, "session-1", _refusal}
      assert_received {:asked, nil, whole}
      assert String.starts_with?(whole, first <> "\n\n## Your answer")
      assert whole =~ ~s("shape":"both")
      assert whole =~ "`plan.shape` must be one of"
      assert [_draft] = events(ctx.issue_id, "plan.drafted")
    end

    test "a draft with a check that is too long goes back to its turn with the field and the limit, and nothing of it is cut", ctx do
      test = self()
      removed = %{"kind" => "evidence", "statement" => "The old call is gone.", "type" => "removed", "search" => String.duplicate("x", 201)}
      checks = written()["checks"]

      turn = fn _plan, _issue, run_id, prompt ->
        send(test, {:asked, run_id, prompt})
        planned(%{"checks" => if(prompt =~ "Symphony refused your answer", do: checks, else: checks ++ [removed])})
      end

      capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, turn: turn, worker_host: "elsewhere") == :again end)
      assert_received {:asked, run_id, _prompt}
      assert_received {:asked, ^run_id, given_back}
      assert given_back =~ "`plan.checks[3].search` holds 201 characters, and it may hold at most 200"
      assert [%{payload: %{checks: [_outcome, _evidence]}}] = events(ctx.issue_id, "plan.drafted")
      assert status_notes(ctx.issue_id) == []
    end

    test "a trace whose gap is too long is a step that failed, with the field and the limit", ctx do
      assert step(ctx, 0) == :again
      long = trace([%{major(1) | "missing" => String.duplicate("x", 5_001)}])
      review = fn _plan, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(long)], 1} end
      capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, turn: review, worker_host: "elsewhere") == :again end)
      assert events(ctx.issue_id, "plan.traced") == []
      assert [note] = status_notes(ctx.issue_id)
      assert note =~ "an entry of `gaps` holds 5001 characters in `missing`, which may hold at most 5000"

      # One as long as a trace holds is kept whole, and the next draft reads it.
      whole = trace([%{major(1) | "missing" => String.duplicate("x", 5_000)}])
      assert Conductor.run(plan(ctx), ctx.issue, turn: fn _plan, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(whole)], 1} end, worker_host: "elsewhere") == :again
      flush()
      assert step(ctx, 0) == :again
      assert_received {:drafting, %{"open_gaps" => [%{"missing" => missing}]}}
      assert String.length(missing) == 5_000
    end

    test "marks that fail lose no trace: it is stored before they are asked for, and they are asked again alone", ctx do
      rounds(ctx, [1])
      assert step(ctx, 0) == :again
      flush()
      # The reviewer's own answer again, which marks nothing.
      log = capture_log(fn -> assert groom(ctx, planned()) == :again end)
      assert log =~ "the answer holds no `earlier`"
      assert [_first] = events(ctx.issue_id, "plan.traced")
      assert [%{run_id: traced_by, payload: read}] = events(ctx.issue_id, "plan.trace_read")
      assert [note] = status_notes(ctx.issue_id)
      assert note =~ "the gaps found in its plan before were not marked: unreadable answer: the answer holds no `earlier`"

      # The next step reads no plan again: a fresh session gives the marks, beside the trace that was stored.
      assert step(ctx, 1) == :again
      refute_received {:review, _facts}
      assert_received {:earlier, %{"trace" => %{"segments" => [_segment], "gaps" => []}, "earlier_gaps" => [%{"id" => "g1"}], "plan" => _plan}}
      assert [_first, %{run_id: marked_by, payload: marked}] = events(ctx.issue_id, "plan.traced")
      assert marked_by != traced_by
      assert Map.delete(marked, :earlier) == Map.delete(read, :earlier)
      assert [%{id: "g1", state: "closed"}] = marked.earlier
      assert groom(ctx, planned()) == :ok
    end

    test "a redraft a message asks for before the marks are given answers what the stored trace found too", ctx do
      rounds(ctx, [1])
      assert step(ctx, 0) == :again
      flush()
      unmarked = {:ok, [Jason.encode!(trace([major(1)]))], 1}
      capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, turn: fn _plan, _issue, _run_id, _prompt -> unmarked end, worker_host: "elsewhere") == :again end)
      assert [%{payload: %{gaps: [%{id: "g2"}]}}] = events(ctx.issue_id, "plan.trace_read")

      {:ok, _message} = TicketEvents.record("default", ctx.issue_id, "message.sent", %{text: "Only on the list."}, actor: %{kind: :person, name: "Tony"})
      assert step(ctx, 0) == :again
      assert_received {:drafting, facts}
      assert %{"messages" => [%{"text" => "Only on the list."}], "last_trace" => %{"segments" => [_segment], "gaps" => [%{"id" => "g2"}]}} = facts
      assert ["g1", "g2"] = Enum.map(facts["open_gaps"], & &1["id"])

      # The new draft's reviewer marks both, and its own gap takes the next number.
      assert step(ctx, 1) == :again
      assert_received {:earlier, %{"earlier_gaps" => [%{"id" => "g1"}, %{"id" => "g2"}], "trace" => %{"gaps" => [%{"id" => "g3"}]}}}
      assert %{payload: %{gaps: [%{id: "g3"}], earlier: [%{id: "g1"}, %{id: "g2"}]}} = List.last(events(ctx.issue_id, "plan.traced"))
      assert ["g3"] = ctx.issue_id |> Facts.events() |> PlanTrace.open_majors() |> Enum.map(& &1.id)
    end

    test "marks their provider cannot give now wait, and the trace waits with them", ctx do
      rounds(ctx, [1])
      assert step(ctx, 0) == :again

      limited = fn
        _plan, _issue, _run_id, "You check" <> _rest -> {:error, {:usage_limited, %{}}, 0}
        _plan, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(trace())], 7}
      end

      assert {:wait, "the Conductor's provider is at its usage limit"} =
               Conductor.run(plan(ctx), ctx.issue, turn: limited, worker_host: "elsewhere", usage_limit_seen: fn _info, _identifier -> :ok end)

      assert status_notes(ctx.issue_id) == []
      assert %{payload: %{tokens: 7}} = List.last(events(ctx.issue_id, "run.ended"))
      assert [_read] = events(ctx.issue_id, "plan.trace_read")
      assert step(ctx, 1) == :again
      assert [_first, %{payload: %{gaps: [], earlier: [%{state: "closed"}]}}] = events(ctx.issue_id, "plan.traced")
    end

    test "a trace that cannot be stored asks for no marks, and its turn's tokens still count", ctx do
      rounds(ctx, [1])
      assert step(ctx, 0) == :again
      test = self()

      refusing = fn _plan, _issue, _run_id, prompt ->
        send(test, {:asked, prompt})
        {:atomic, :ok} = :mnesia.change_table_access_mode(@events_table, :read_only)
        {:ok, [Jason.encode!(trace())], 7}
      end

      on_exit(fn -> :mnesia.change_table_access_mode(@events_table, :read_write) end)
      traced = fn -> Conductor.run(plan(ctx), ctx.issue, turn: refusing, worker_host: "elsewhere") end
      log = capture_log(fn -> assert {:wait, "a failed step of Grooming could not be counted" <> _why} = traced.() end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(@events_table, :read_write)
      assert log =~ "its plan was not traced: the trace of its plan could not be recorded"
      assert_received {:asked, _review}
      refute_received {:asked, _marks}
      assert events(ctx.issue_id, "plan.trace_read") == []
    end

    # One trace of a first draft whose answers are `answers`, one per prompt: what each prompt was asked with.
    defp traced_with(ctx, answers) do
      assert step(ctx, 0) == :again
      test = self()
      {:ok, left} = Agent.start_link(fn -> answers end)

      script = fn plan, _issue, run_id, prompt ->
        send(test, {:asked, run_id, plan[:resume_session_id], prompt})
        Agent.get_and_update(left, fn [answer | rest] -> {answer, rest} end)
      end

      capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, turn: script, worker_host: "elsewhere") == :again end)
      assert Agent.get(left, & &1) == []
    end

    test "a trace that cannot be read goes back to its session once, with why, in the same run", ctx do
      unread = Jason.encode!(%{trace() | "segments" => []})
      traced_with(ctx, [{:ok, [unread], 5, "sess-trace"}, {:ok, [Jason.encode!(trace())], 6, "sess-trace"}])

      assert_received {:asked, run_id, nil, _review}
      assert_received {:asked, ^run_id, "sess-trace", given_back}
      assert given_back =~ "Symphony refused your answer to this turn, and nothing of it was recorded or sent: `segments` must hold at least one entry"
      assert [%{run_id: ^run_id, payload: %{segments: [%{id: "p1"}]}}] = events(ctx.issue_id, "plan.traced")
      assert %{payload: %{tokens: 11}} = List.last(events(ctx.issue_id, "run.ended"))
      assert status_notes(ctx.issue_id) == []
    end

    test "a second trace that cannot be read is a step that failed, with why on the ticket", ctx do
      # A harness that resumes no session is asked with the whole prompt and the answer it gave.
      traced_with(ctx, [{:ok, ["I read it all."], 5}, {:ok, [Jason.encode!(%{trace() | "segments" => []})], 6}])
      assert_received {:asked, run_id, nil, review}
      assert_received {:asked, ^run_id, nil, again}
      assert String.starts_with?(again, review)
      assert again =~ "I read it all."
      assert again =~ "the answer holds no JSON object"
      assert events(ctx.issue_id, "plan.traced") == []
      assert [note] = status_notes(ctx.issue_id)
      assert note =~ "its plan was not traced: unreadable answer: `segments` must hold at least one entry"
      assert %{payload: %{tokens: 11}} = List.last(events(ctx.issue_id, "run.ended"))
    end

    test "a second try that ends with no answer tells both: what could not be read, and how it ended", ctx do
      traced_with(ctx, [{:ok, ["I read it all."], 5}, {:error, :timeout, 0}])
      assert [note] = status_notes(ctx.issue_id)
      assert note =~ "the answer holds no JSON object; asked again, the turn ran past its time limit"
    end

    test "a second try its provider cannot take now waits", ctx do
      assert step(ctx, 0) == :again

      limited = fn _plan, _issue, _run_id, prompt ->
        if prompt =~ "Symphony refused your answer", do: {:error, {:usage_limited, %{}}, 0}, else: {:ok, ["I read it all."], 5}
      end

      assert {:wait, "the Conductor's provider is at its usage limit"} =
               Conductor.run(plan(ctx), ctx.issue, turn: limited, worker_host: "elsewhere", usage_limit_seen: fn _info, _identifier -> :ok end)
    end

    test "a trace that leaves a segment's evidence out is read, as what could not be read", ctx do
      assert step(ctx, 0) == :again
      unread = put_in(trace(), ["segments", Access.at(0), "evidence"], " ")
      assert Conductor.run(plan(ctx), ctx.issue, turn: fn _plan, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(unread)], 1} end, worker_host: "elsewhere") == :again
      assert [%{payload: %{segments: [%{evidence: "The reviewer could not read it."}]}}] = events(ctx.issue_id, "plan.traced")
      assert status_notes(ctx.issue_id) == []
    end

    test "a later draft reads the app state a check needs under the name its answer gives it", ctx do
      plan = %{shape: "single", layers: [], summary: "s", text: "t", size: %{tokens: 1, runs: 1}, reason: "Grooming", by: "grooming"}
      check = %{kind: "outcome", statement: "It reads.", type: "qa_step", proof: "qa", action: "Look", expect: "Text"}
      drafted = Map.merge(plan, %{began_at: "2026-12-16T05:00:00Z", checks: [Map.put(check, :state, "Signed out")]})
      {:ok, _draft} = TicketPlan.draft("default", ctx.issue_id, drafted, [])

      facts = Facts.build(RunStore.get_ticket_state(ctx.issue_id), "grooming", token_cap: nil)
      assert [%{needs: "Signed out", action: "Look"} = shown] = facts.last_draft.checks
      refute Map.has_key?(shown, :state)
    end

    test "a later draft answers its gaps by their ids", ctx do
      rounds(ctx, [1])
      answers = [%{"gap" => " g1 ", "answer" => "The plan names the store."}, %{"gap" => "g2"}, "nothing"]
      reply = {:ok, [answer(%{"plan" => written(), "update" => "One change.", "answers" => answers})], 1}
      assert groom(ctx, reply) == :again
      assert [_first, %{payload: %{answers: [%{gap: "g1", answer: "The plan names the store."}]}}] = events(ctx.issue_id, "plan.drafted")
      assert [%{gap: "g1"}] = Facts.build(RunStore.get_ticket_state(ctx.issue_id), "grooming", token_cap: nil).last_draft.answers
    end

    test "the reviewer is told what the Director answered before the loop, and the loop's own questions are not answers", ctx do
      request = PlanTrace.question(:failing, [])
      {:ok, %{id: id}} = Questions.ask({:ticket, "default", ctx.issue_id}, %{request | title: "Which list?"}, asked_by: %{kind: :run, name: "Conductor", run_id: "conductor-1"})
      {:ok, _answered} = Questions.answer({:ticket, "default", ctx.issue_id}, id, "The ticket list.")
      rounds(ctx, [2, 2, {:for_director, 2}])
      flush()
      assert step(ctx, 0) == :held
      answer!(ctx, open_question(ctx), "2")
      assert step(ctx, 0) == :again
      assert_received {:review, %{"answers" => [%{"question" => "Which list?", "answer" => "The ticket list."}], "messages" => []}}
    end

    defp flush do
      receive do
        {tag, _facts} when tag in [:drafting, :review, :earlier] -> flush()
      after
        0 -> :ok
      end
    end
  end

  describe "a turn that writes no plan" do
    test "is tried once more at the next dispatch, then the Director is asked, and no run starts without a plan", ctx do
      log = capture_log(fn -> assert groom(ctx, {:ok, ["no answer here"], 7}) == :again end)
      assert log =~ "Grooming's step failed"
      assert [first] = status_notes(ctx.issue_id)
      assert first == "Grooming did not finish: unreadable answer: the answer holds no JSON object."
      assert Grooming.tries(Facts.events(ctx.issue_id)) == 1
      assert %{junction: "grooming"} = Conductor.plan(ctx.issue, :implementation, "default", settings: @on)

      capture_log(fn -> assert groom(ctx, {:error, {:turn_failed, "broken"}, 5}) == :again end)
      assert [^first, "Grooming did not finish: the turn failed."] = status_notes(ctx.issue_id)

      # No model is asked to say that it could not be done.
      assert groom(ctx, :never_asked) == :held
      assert [%{id: id, title: "The plan could not be finished"}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert %{junction: "grooming"} = Conductor.plan(ctx.issue, :implementation, "default", settings: @on)

      # A dispatch that still finds it open waits: there is no hold a run's end could be read as.
      assert {:wait, _why} = groom(ctx, :never_asked)

      # "Try again" starts the count again.
      assert {:ok, _question} = Questions.answer({:ticket, "default", ctx.issue_id}, id, "1")
      assert groom_through(ctx, planned()) == :ok
      assert TicketPlan.groomed?(ctx.issue_id)
    end

    test "a reviewer's answer that is no trace is a step that failed, and the draft stays", ctx do
      assert groom(ctx, planned()) == :again

      # A plan, a move or a question in it does nothing.
      other = %{"plan" => written(), "move" => %{"stage" => "Done", "reason" => "It is done."}, "ask_person" => question("continue"), "update" => "Done."}
      reply = fn _plan, _issue, _run_id, _prompt -> {:ok, [answer(other)], 3} end
      review = fn turn -> capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, turn: turn, worker_host: "elsewhere") == :again end) end
      review.(reply)

      assert [note] = status_notes(ctx.issue_id)
      assert note =~ "its plan was not traced: unreadable answer"
      assert length(events(ctx.issue_id, "plan.drafted")) == 1
      assert events(ctx.issue_id, "plan.traced") == []
      assert RunStore.get_ticket_state(ctx.issue_id).phase == "Todo"
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []
      assert events(ctx.issue_id, "conductor.update") == []

      # The same beside a trace: only the trace is read.
      review.(fn _plan, _issue, _run_id, _prompt -> {:ok, ["I looked.", answer(Map.merge(other, trace()))], 3} end)
      assert [%{payload: %{gaps: []}}] = events(ctx.issue_id, "plan.traced")
      assert RunStore.get_ticket_state(ctx.issue_id).phase == "Todo"
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []

      # No JSON at all, and a turn that ran over.
      fresh = fresh!(ctx)
      assert groom(fresh, planned()) == :again
      capture_log(fn -> assert Conductor.run(plan(fresh), fresh.issue, turn: fn _plan, _issue, _run_id, _prompt -> {:ok, ["none"], 3} end, worker_host: "elsewhere") == :again end)
      assert [none] = status_notes(fresh.issue_id)
      assert none =~ "the answer holds no JSON object"
    end

    test "what cannot run now waits, and is no try", ctx do
      limit = {:usage_limited, %{provider: "anthropic"}}
      seen = [usage_limit_seen: fn info, identifier -> send(self(), {:limit_seen, info, identifier}) end]

      assert {:wait, "the Conductor's provider is at its usage limit"} = groom(ctx, {:error, limit, 0}, seen)
      assert_received {:limit_seen, _info, _identifier}
      assert {:wait, "the Conductor's model API could not be reached"} = groom(ctx, {:error, {:session_failed, {:model_api_unreachable, %{}}}, 0})

      # Symphony is about to stop, at the draft and at its trace.
      gate = start_supervised!({SymphonyElixir.ConductorGate, name: :"gate-#{ctx.issue_id}"})
      assert SymphonyElixir.ConductorGate.handover(gate) == :ok
      assert {:wait, "Symphony is about to restart"} = groom(ctx, planned(), gate: gate)
      assert groom(ctx, planned()) == :again
      limited = fn _plan, _issue, _run_id, _prompt -> {:error, limit, 0} end
      assert {:wait, "the Conductor's provider is at its usage limit"} = Conductor.run(plan(ctx), ctx.issue, [turn: limited, worker_host: "elsewhere"] ++ seen)
      assert {:wait, "Symphony is about to restart"} = groom(ctx, planned(), gate: gate)

      assert Grooming.tries(Facts.events(ctx.issue_id)) == 0
      assert status_notes(ctx.issue_id) == []
      assert Grooming.due?(:implementation, Facts.events(ctx.issue_id))
    end

    test "the next try reads in its facts why the earlier answer was refused", ctx do
      refused = answer(%{"plan" => written(%{"checks" => [%{"kind" => "evidence", "statement" => "A screenshot.", "type" => "test"}]})})
      capture_log(fn -> assert groom(ctx, {:ok, [refused], 7}) == :again end)

      test = self()

      turn = fn _plan, _issue, _run_id, prompt ->
        send(test, {:prompt, prompt})
        planned()
      end

      assert Conductor.run(plan(ctx), ctx.issue, turn: turn, worker_host: "elsewhere") == :again
      assert_received {:prompt, prompt}
      assert prompt =~ "earlier_tries"
      assert prompt =~ "`plan.checks` holds no check of kind `outcome`"
      assert [_draft] = events(ctx.issue_id, "plan.drafted")
    end

    test "a provider that can take no run waits, counts no try, and runs no turn", ctx do
      unavailable = plan(ctx, %{unavailable: "anthropic"}) |> Map.delete(:run_profile)
      for _dispatch <- 1..3, do: assert(Conductor.run(unavailable, ctx.issue, []) == {:wait, "anthropic"})

      assert status_notes(ctx.issue_id) == []
      assert events(ctx.issue_id, "run.started") == []
      assert Grooming.due?(:implementation, Facts.events(ctx.issue_id))

      # A draft that only has to be published needs no provider.
      assert groom(ctx, planned()) == :again
      assert Conductor.run(unavailable, ctx.issue, []) == {:wait, "anthropic"}
      assert groom(ctx, planned()) == :again
      assert Conductor.run(unavailable, ctx.issue, []) == :ok
      assert TicketPlan.groomed?(ctx.issue_id)
    end

    test "a turn that runs over, a plan Symphony refuses and a question that can't be asked are tries that failed", ctx do
      refused = written(%{"shape" => "split", "sub_tickets" => [%{"title" => "The API", "ask" => "Add the filter.", "after" => ["s9"]}]})
      [outcome, qa] = written()["checks"]
      unplaced = written(%{"checks" => [outcome, Map.delete(qa, "setting")]})

      cases = [
        {fn _plan, _issue, _run_id, _prompt -> Process.sleep(1_000) end, %{timeout_ms: 20}, "the turn ran past its time limit"},
        {turn({:ok, [answer(%{"plan" => refused, "update" => "Planned."})], 3}), %{}, "its plan was refused: sub-ticket s1 waits after s9"},
        {turn({:ok, [answer(%{"plan" => unplaced, "update" => "Planned."})], 3}), %{}, "`plan.checks[2].setting` is missing"},
        {turn({:ok, [answer(%{"ask_person" => question("accept_without_qa")})], 3}), %{}, "accepts the change without QA, but the ticket is in Todo, not QA"}
      ]

      for {turn, attrs, why} <- cases do
        fresh = fresh!(ctx)
        capture_log(fn -> assert Conductor.run(plan(fresh, attrs), fresh.issue, turn: turn, worker_host: "elsewhere") == :again end)
        assert fresh.issue_id |> status_notes() |> Enum.join("\n") =~ why
        assert events(fresh.issue_id, "plan.written") == []
        refute Enum.any?(events(fresh.issue_id, "conductor.update"), &(&1.payload.text =~ "Planned."))
      end
    end

    test "a turn Symphony itself fails is counted and waits, and a try it can't count says so", ctx do
      log = capture_log(fn -> assert {:wait, _why} = Conductor.run(plan(ctx), ctx.issue, turn: turn(planned()), facts: %{bad: {:not, :json}}, worker_host: "elsewhere") end)
      assert log =~ "Grooming failed issue_id=#{ctx.issue_id}"
      assert [note] = status_notes(ctx.issue_id)
      assert note =~ "Symphony could not run the turn"

      assert {:error, _reason} = Grooming.failed(nil, "issue-grooming-nowhere", "the turn failed")
    end

    test "a draft the ledger refuses is refused, not published later", ctx do
      draft = %TicketEvents.Event{id: "d1", type: "plan.drafted", payload: %{shape: "single", summary: 1}}
      assert {:error, {:refused, "its plan could not be recorded: invalid payload: " <> _fields}} = Grooming.publish("default", ctx.issue, draft, [])
    end

    test "a plan that can't be recorded says so" do
      issue = %Issue{id: "issue-grooming-unrecorded", identifier: "GROOM-0"}
      checks = [%{id: "c1", kind: "outcome", statement: "x", proof: "test"}]
      plan = %{shape: "single", layers: ["docs"], summary: "s", text: "t", checks: checks, size: %{tokens: 1, runs: 1}}
      assert {:error, "its plan could not be recorded: " <> _why} = Grooming.write_plan(nil, issue, plan)
    end
  end

  test "work only a protected path can do is asked once: the pick unlocks it, and the next draft and its reviewer read that it did", ctx do
    test = self()

    allow = %{
      "label" => "Allow this ticket to change the CI workflow",
      "effect" => "The plan has the job seed the data.",
      "recommended" => true,
      "action" => "continue",
      "unlocks" => [".github/workflows/ci.yml"]
    }

    ask = Map.update!(question("continue"), "options", fn [_first, cancel] -> [allow, cancel] end)

    draft = fn reply ->
      turn = fn %{junction: junction}, _issue, _run_id, prompt ->
        [_instructions, facts] = String.split(prompt, ~r/The facts \(JSON[^\n]*\n/, parts: 2)
        send(test, {junction, prompt, Jason.decode!(facts)["protected_paths"]})
        if junction == "plan_trace", do: {:ok, [Jason.encode!(trace())], 1}, else: reply
      end

      Conductor.run(plan(ctx), ctx.issue, turn: turn, worker_host: "elsewhere", surroundings: fn -> %{} end)
    end

    assert draft.({:ok, [answer(%{"plan" => nil, "ask_person" => ask})], 1}) == :held
    assert_received {"grooming", prompt, %{"paths" => paths, "unlocked" => []}}
    assert ".github" in paths
    assert prompt =~ "names each path it needs in `unlocks`"

    assert [%{id: id, why: why}] = Questions.open({:ticket, "default", ctx.issue_id})
    assert why =~ "lets this ticket change a CI workflow or GitHub setting"
    refute why =~ "ci.yml"
    {:ok, _answered} = Questions.answer({:ticket, "default", ctx.issue_id}, id, "1")

    assert draft.(planned()) == :again
    assert_received {"grooming", _prompt, %{"paths" => ^paths, "unlocked" => [".github/workflows/ci.yml"]}}
    assert draft.(planned()) == :again
    assert_received {"plan_trace", _prompt, %{"paths" => ^paths, "unlocked" => [".github/workflows/ci.yml"]}}
  end

  test "a question holds the ticket, writes no plan and counts no try", ctx do
    reply = {:ok, [answer(%{"plan" => written(), "ask_person" => question("continue")})], 4}

    assert groom(ctx, reply) == :held

    assert [%{title: "Which list?"}] = Questions.open({:ticket, "default", ctx.issue_id})
    refute TicketPlan.groomed?(ctx.issue_id)
    assert Grooming.tries(Facts.events(ctx.issue_id)) == 0
    assert status_notes(ctx.issue_id) == []
    # Once answered, the ticket is groomed again, at once though nothing dispatches it: the junction is still due.
    assert Grooming.due?(:implementation, Facts.events(ctx.issue_id))
    id = ctx.issue_id
    [%{id: question}] = Questions.open({:ticket, "default", id})
    Process.register(self(), Orchestrator)
    {:ok, _answered} = Questions.answer({:ticket, "default", id}, question, "1")
    assert_received {:"$gen_cast", {:conductor_owed, ^id}}

    # One a later turn of the Conductor's asked, on a ticket with its plan, wakes nothing.
    assert groom_through(ctx, planned()) == :ok
    {:ok, %{id: later}} = Questions.ask({:ticket, "default", id}, PlanTrace.question(:failing, []), asked_by: %{kind: :run, name: "Conductor", run_id: "conductor-1"})
    {:ok, _answered} = Questions.answer({:ticket, "default", id}, later, "1")
    Process.unregister(Orchestrator)
    refute_received {:"$gen_cast", {:conductor_owed, ^id}}
  end

  describe "the turn's session" do
    setup do
      on_exit(fn -> Application.delete_env(:symphony_elixir, :grooming_fake_agent) end)
      reply = {:ok, %{result: answer(Map.merge(%{"plan" => written()}, trace()))}}
      Application.put_env(:symphony_elixir, :grooming_fake_agent, %{pid: self(), turn: reply})
    end

    test "runs in the ticket's workspace, which is kept, with read-only tools and more than one model turn", ctx do
      test = self()
      {:ok, workspace} = Workspace.local_path_for_issue(ctx.issue.identifier, "default")
      on_exit(fn -> File.rm_rf(workspace) end)

      create = fn issue, host, repo_key, opts ->
        send(test, {:created, issue.identifier, host, repo_key, opts})
        File.mkdir_p!(workspace)
        {:ok, workspace}
      end

      step = fn -> Conductor.run(plan(ctx, %{timeout_ms: 4_321}), ctx.issue, agent_module: FakeAgent, create_workspace: create, active_workspace_identifiers: ["GROOM-0"]) end
      assert step.() == :again

      assert_received {:created, identifier, nil, "default", [active_workspace_identifiers: ["GROOM-0"]]}
      assert identifier == ctx.issue.identifier
      assert_received {:session, ^workspace, session_opts}
      assert session_opts[:tool_scope] == :conductor and session_opts[:read_only] == true
      assert session_opts[:builtin_tools] == true
      assert session_opts[:settings].execution.max_turns > 1
      assert session_opts[:settings].execution.turn_timeout_ms == 4_321
      assert File.dir?(workspace)
      assert_received {:turn, prompt}
      assert prompt =~ "The repository is checked out in your working directory."

      # The reviewer's session is the same, in its own tool scope.
      assert step.() == :again
      assert_received {:session, ^workspace, session_opts}
      assert session_opts[:tool_scope] == :plan_trace and session_opts[:read_only] == true
      assert session_opts[:builtin_tools] == true
      assert session_opts[:settings].execution.max_turns > 1
      assert session_opts[:settings].execution.turn_timeout_ms == 4_321
      assert_received {:turn, review}
      assert review =~ "The repository is checked out in your working directory."
      assert step.() == :ok
      assert TicketPlan.groomed?(ctx.issue_id)
    end

    test "Grooming and the plan's reviewer read the files attached to the ticket and to its parent, in a folder removed after each", ctx do
      attach!("parent-#{ctx.issue_id}", "<h1>Design</h1>")
      parent = %{identifier: "PARENT-1", id: "parent-#{ctx.issue_id}", title: "Parent"}
      :ok = RunStore.put_ticket_state(TicketState.new("default", parent.id, %{issue_identifier: parent.identifier, phase: "Todo"}))
      :ok = RunStore.put_ticket_state(Map.put(ctx.record, :parent, parent))

      root = Path.join(System.tmp_dir!(), "plan-files-#{ctx.issue_id}")
      on_exit(fn -> File.rm_rf(root) end)
      create = fn _issue, _host, _repo_key, _opts -> {File.mkdir_p!(root), root} end
      step = fn -> Conductor.run(plan(ctx), ctx.issue, agent_module: FakeAgent, create_workspace: create) end

      for _grooming_then_review <- 1..2 do
        assert step.() == :again
        assert_received {:attached, {folder, {:ok, "<h1>Design</h1>"}}}
        assert_received {:turn, prompt}
        assert prompt =~ "- `prototype` (from PARENT-1)"
        # Never in the clone, and gone with the turn.
        refute String.starts_with?(folder, root)
        refute File.exists?(Path.dirname(folder))
      end
    end

    test "a turn that runs over leaves no copy of the ticket's files", ctx do
      attach!(ctx.issue_id, "<h1>Design</h1>")
      Application.put_env(:symphony_elixir, :grooming_fake_agent, %{pid: self(), turn: :hang})
      create = fn _issue, _host, _repo_key, _opts -> {:error, :disk_full} end

      capture_log(fn -> assert Conductor.run(plan(ctx, %{timeout_ms: 500}), ctx.issue, agent_module: FakeAgent, create_workspace: create) == :again end)

      assert_received {:attached, {folder, {:ok, "<h1>Design</h1>"}}}
      refute File.exists?(Path.dirname(folder))
    end

    test "plans without the code when the workspace can't be made, in a folder that is removed", ctx do
      create = fn _issue, _host, _repo_key, _opts -> {:error, :disk_full} end

      log = capture_log(fn -> assert Conductor.run(plan(ctx), ctx.issue, agent_module: FakeAgent, create_workspace: create) == :again end)

      assert log =~ "Grooming has no workspace issue_id=#{ctx.issue_id}"
      assert_received {:session, folder, _session_opts}
      assert folder =~ ".conductor"
      refute File.exists?(folder)
      assert Grooming.workspace(ctx.issue, "default", worker_host: "elsewhere") == {:error, {:remote_worker, "elsewhere"}}
    end
  end

  defp attach!(issue_id, html) do
    sha256 = :sha256 |> :crypto.hash(html) |> Base.encode16(case: :lower)
    received = Uploads.receiving_file()
    File.write!(received, html)
    {:ok, _bytes} = Uploads.keep(received, sha256)
    {:ok, attachments} = TicketFiles.check([%{"name" => "prototype", "files" => [%{"path" => "index.html", "sha256" => sha256}]}])
    :ok = TicketFiles.attach("default", issue_id, attachments)
  end

  defp fresh!(ctx) do
    n = System.unique_integer([:positive])
    record = %{ctx.record | issue_id: "issue-grooming-#{n}", issue_identifier: "GROOM-#{n}"}
    :ok = RunStore.put_ticket_state(record)
    %{issue_id: record.issue_id, record: record, issue: %{ctx.issue | id: record.issue_id, identifier: record.issue_identifier}}
  end

  describe "what the turn needs before it runs" do
    test "a read of the ticket's events that failed plans a turn that waits: Grooming before a first run, and the read of a failed run before any other", ctx do
      failed = fn _issue_id -> {:error, :store_down} end
      assert %{junction: "grooming", unavailable: why} = waiting = Conductor.plan(ctx.issue, :implementation, "default", settings: @on, read: failed)
      assert why =~ "could not be read"
      assert Conductor.run(waiting, ctx.issue, turn: no_turn()) == {:wait, why}

      raising = fn _issue_id -> raise "broken" end
      capture_log(fn -> assert %{unavailable: "Symphony could not plan the turn"} = Conductor.plan(ctx.issue, :implementation, "default", settings: @on, read: raising) end)

      assert %{junction: "after_run_failed", unavailable: ^why} = Conductor.plan(ctx.issue, :qa, "default", settings: @on, read: failed)
      assert Conductor.plan(ctx.issue, :qa, "default", settings: %{@on | junctions: ["message"]}, read: failed) == nil
      assert Conductor.plan(ctx.issue, :implementation, "default", settings: %{@on | junctions: ["message"]}, read: failed) == nil
      assert Conductor.plan(ctx.issue, :implementation, "default", settings: %Schema.Conductor{}, read: failed) == nil
      assert %{junction: "grooming"} = Conductor.plan(ctx.issue, :implementation, "default", settings: @on, read: &Facts.read_events/1)
    end

    test "an ask too long to record starts the run without a plan, and one the store refuses waits", ctx do
      long = %{ctx.issue | description: String.duplicate("x", TicketPlan.ask_max() + 1)}
      assert Conductor.run(plan(ctx), long, turn: no_turn()) == :ok
      assert TicketPlan.ask(ctx.issue_id) == []
      refute TicketPlan.groomed?(ctx.issue_id)

      other = %{ctx.issue | id: "groom-unasked-#{System.unique_integer([:positive])}"}
      unrecorded = %{plan(ctx) | issue_id: other.id, repo_key: nil}
      capture_log(fn -> assert {:wait, "the ticket's record could not be read or written" <> _reason} = Conductor.run(unrecorded, other, turn: no_turn(), record: %{}) end)
    end
  end
end
