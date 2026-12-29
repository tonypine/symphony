defmodule SymphonyElixir.Conductor.TreeTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{
    Conductor,
    LinearCopy,
    Pauses,
    Questions,
    SubIssueWait,
    TicketChecks,
    TicketEvents,
    TicketIssuer,
    TicketPlan,
    TicketRecord,
    UsageLimit
  }

  alias SymphonyElixir.Conductor.{Answer, Facts, Filing, Grooming, Tree}
  alias SymphonyElixir.Config.{Cache, Schema}
  alias SymphonyElixir.Dispatch.{Candidates, DependsOn}
  alias SymphonyElixir.TicketPullRequest
  alias SymphonyElixir.TicketSignals
  alias SymphonyElixir.TicketState
  alias SymphonyElixir.Tracker.Memory

  @waiting "Waiting on sub-tickets"
  # Each filing's Linear copy is left to the test, so no create races the assertions.
  @later [creation: [linear: :later]]

  # The memory tracker, but for the calls a test scripts: `:pass` lets one through, anything else
  # is that call's answer.
  defmodule Scripted do
    @moduledoc false
    for {name, arity} <- [create_issue: 1, update_issue_state: 2] do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)) do
        case Process.get({:scripted, unquote(name)}, []) do
          [reply | rest] when reply != :pass ->
            Process.put({:scripted, unquote(name)}, rest)
            reply

          script ->
            Process.put({:scripted, unquote(name)}, Enum.drop(script, 1))
            apply(Memory, unquote(name), unquote(args))
        end
      end
    end
  end

  # Symphony's records, but those of the tickets the test lists under `:records_down` can't be read,
  # and those it lists under `:records_missing` are not there.
  defmodule RecordsDown do
    @moduledoc false
    def get_ticket_state(issue_id) do
      cond do
        issue_id in Process.get(:records_down, []) -> {:error, :timeout}
        issue_id in Process.get(:records_missing, []) -> nil
        true -> SymphonyElixir.RunStore.get_ticket_state(issue_id)
      end
    end

    def list_all_ticket_states, do: SymphonyElixir.RunStore.list_all_ticket_states()
  end

  # Symphony's store, but the creates the test lists under `:refuse_creates` are refused with that
  # reason (`:pass` lets one through).
  defmodule RefuseSome do
    @moduledoc false
    def create_ticket(repo_key, identity, build, opts) do
      case Process.get(:refuse_creates, []) do
        [reason | rest] when reason != :pass ->
          Process.put(:refuse_creates, rest)
          {:error, reason}

        script ->
          Process.put(:refuse_creates, Enum.drop(script, 1))
          SymphonyElixir.RunStore.create_ticket(repo_key, identity, build, opts)
      end
    end
  end

  # A store that holds no record.
  defmodule NoRecords do
    @moduledoc false
    def get_ticket_state(_issue_id), do: nil
    def list_all_ticket_states, do: []
  end

  defmodule NoWaitingState do
    @moduledoc false
    def workflow_state_exists?(_state, _teams), do: {:ok, false}
  end

  setup do
    SubIssueWait.reset_for_test(@waiting)
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    n = System.unique_integer([:positive])
    record = %{repo_key: "default", issue_id: "tree-#{n}", issue_identifier: "TREE-#{n}", phase: "Todo", title: "Filters"}
    :ok = RunStore.put_ticket_state(record)

    issue = %Issue{
      id: record.issue_id,
      identifier: record.issue_identifier,
      title: "Filters",
      state: "Todo",
      repo_key: "default",
      team: %{key: "MT", name: "Team"},
      project: %{id: "p1", name: "App"},
      assignee_id: "user-1"
    }

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_create_issue_result)
    end)

    {:ok, prefix} = TicketIssuer.prefix("default")
    %{issue: issue, issue_id: issue.id, prefix: prefix}
  end

  # The writes to the tracker that create an issue or move one.
  defp tracker_writes, do: Enum.filter(mailbox(), &(elem(&1, 0) in [:memory_tracker_issue_created, :memory_tracker_state_update]))

  # The id of the ticket Symphony's records hold under `identifier`.
  defp id_of(identifier) do
    {:ok, %Issue{id: id}} = TicketRecord.fetch(identifier)
    id
  end

  defp number(identifier), do: identifier |> String.split("-") |> List.last()

  defp script(call, replies), do: Process.put({:scripted, call}, replies)

  # Symphony's records take every ticket the tracker holds, as its deliveries and polls put them there.
  defp observe_tracked do
    for issue <- Application.get_env(:symphony_elixir, :memory_tracker_issues),
        do: {:ok, _outcome} = observe_existing("default", issue)

    :ok
  end

  defp append_symphony_yml!(yaml) do
    path = Workflow.symphony_file_path()
    File.write!(path, File.read!(path) <> yaml)
    Cache.clear()
  end

  defp plan(sub_tickets) do
    %{
      shape: "split",
      layers: ["api", "screen"],
      summary: "The API, then the list.",
      text: "Approach: the API first.",
      checks: [%{id: "c1", kind: "outcome", statement: "The list is filtered.", proof: "test"}],
      size: %{tokens: 1, runs: 2},
      sub_tickets: sub_tickets
    }
  end

  # The record of a sub-ticket of the test's ticket: it names its parent and holds its own phase.
  # Filed in the order of `at` (seconds after a fixed time), which is the order its parent lists them in.
  defp sub!(ctx, sub, at) do
    attrs = %{issue_identifier: sub.identifier, phase: sub.state, parent: %{identifier: ctx.issue.identifier}, created_at: DateTime.add(~U[2026-10-01 00:00:00Z], at)}
    :ok = RunStore.put_ticket_state(TicketState.new("default", sub.id, attrs))
  end

  # The ticket's sub-tickets are `subs` and no other: the records that named it before are gone.
  defp subs!(ctx, subs) do
    for %{id: id} <- sub_tickets(ctx), do: :ok = RunStore.delete_ticket_state(id)
    subs |> Enum.with_index() |> Enum.each(fn {sub, at} -> sub!(ctx, sub, at) end)
  end

  # The ticket's sub-tickets, as the records that name it as parent give them.
  defp sub_tickets(ctx), do: TicketState.sub_tickets(RunStore.list_all_ticket_states(), ctx.issue.identifier)

  defp two do
    [%{key: "s1", title: "The API filter", ask: "Add the filter to the API.", after: []}, %{key: "s2", title: "The list", ask: "Read it in the list.", after: ["s1"]}]
  end

  defp write!(ctx, sub_tickets \\ two()) do
    {:ok, _event} = Grooming.write_plan("default", ctx.issue, plan(sub_tickets))
    :ok
  end

  defp mailbox(acc \\ []) do
    receive do
      message -> mailbox([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp events(issue_id, type), do: issue_id |> Facts.events() |> Enum.filter(&(&1.type == type))

  # The ticket's stored dependencies, as its record holds them.
  defp depends_on(issue_id), do: issue_id |> RunStore.get_ticket_state() |> TicketState.normalize() |> Map.get(:depends_on)

  defp status_notes(issue_id), do: for(%{type: "note", payload: %{status: true, text: text}} <- Facts.events(issue_id), do: text)

  # What a turn said on the ticket, but for the sub-tickets that ended, which it records as it starts.
  defp check_notes(issue_id), do: Enum.reject(status_notes(issue_id), &String.starts_with?(&1, "Sub-ticket "))

  describe "split/3" do
    test "creates each sub-ticket in the record, in Todo, the one that waits with its dependency stored, then parks the parent", ctx do
      write!(ctx)

      assert Grooming.split("default", ctx.issue, @later) == :ok

      # No issue is created in Linear before the record, and nothing is moved there but the parent:
      # the sub-ticket that waits starts in Todo with its dependency, never in Backlog.
      assert [{:memory_tracker_state_update, parent_id, @waiting}] = tracker_writes()
      assert parent_id == ctx.issue_id

      current = TicketPlan.current(ctx.issue_id)
      assert %{version: 2, by: "grooming", reason: "Sub-tickets created", shape: "split"} = current
      assert [%{key: "s1", identifier: first}, %{key: "s2", identifier: second, after: ["s1"]}] = current.sub_tickets
      assert first == "#{ctx.prefix}-#{number(first)}" and second == "#{ctx.prefix}-#{number(second)}"
      first_id = id_of(first)
      second_id = id_of(second)

      from = ctx.issue.identifier
      assert [%{source: "parent", from: ^from, text: "Add the filter to the API."}] = TicketPlan.ask(first_id)
      assert [%{source: "parent", text: "Read it in the list."}] = TicketPlan.ask(second_id)

      # Symphony's records hold the tree at once: the parent lists its sub-tickets, and each names it.
      parent = RunStore.get_ticket_state(ctx.issue_id)
      assert %{phase: @waiting, phase_owner: :symphony} = parent
      assert [%{identifier: ^first}, %{identifier: ^second}] = sub_tickets(ctx)
      assert TicketPlan.parent_id(first_id) == ctx.issue_id
      filed = first_id |> RunStore.get_ticket_state() |> TicketState.normalize()
      assert %{title: "The API filter", priority: 1, assignee: "user-1", observed_from: :created, phase: "Todo"} = filed
      assert %{team: %{key: "MT"}, project: %{id: "p1"}, parent: %{identifier: ^from}} = filed
      assert TicketState.linear_behind?(filed)
      assert %{repo_key: "default", phase: "Todo"} = RunStore.get_ticket_state(second_id)
      assert [%{issue_id: ^first_id, kind: :done}] = depends_on(second_id)
      assert depends_on(first_id) == []
      assert [%{payload: %{from: ^from, by: "conductor", kind: "split_off"}}] = events(first_id, "ticket.filed_from")
      assert [note] = status_notes(ctx.issue_id)
      assert note =~ "split this ticket into #{first}, #{second}"
    end

    test "Linear failing during a split stops nothing: the sub-tickets are on the record and dispatchable, and their issues come later", ctx do
      write!(ctx)
      Application.put_env(:symphony_elixir, :memory_tracker_create_issue_result, {:error, :linear_down})

      log = capture_log(fn -> assert Grooming.split("default", ctx.issue, creation: [linear: :sync]) == :ok end)
      assert log =~ "Linear copy not created yet"

      assert [%{identifier: first}, %{identifier: second}] = TicketPlan.current(ctx.issue_id).sub_tickets
      record = RunStore.get_ticket_state(id_of(first))
      assert TicketState.linear_behind?(record)
      assert TicketState.linear_behind?(RunStore.get_ticket_state(id_of(second)))
      candidates = Candidates.from_records("default", [record], Config.settings!())
      assert %{candidates: [%Issue{identifier: ^first, state: "Todo"}]} = candidates

      # Once Linear answers, the next try creates the issue from the record.
      Application.delete_env(:symphony_elixir, :memory_tracker_create_issue_result)
      assert :ok = LinearCopy.create(id_of(first))
      assert_received {:memory_tracker_issue_created, _linear_id, attrs}
      assert %{title: title, team: "MT", project: "p1", priority: 1, state: "Todo", assignee_id: "user-1"} = attrs
      assert title == "#{first} The API filter"
      refute TicketState.linear_behind?(RunStore.get_ticket_state(id_of(first)))
    end

    test "a split with after stores dependencies on the siblings and holds the sub-ticket until they are done", ctx do
      three = two() ++ [%{key: "s3", title: "The export", ask: "Export the list.", after: ["s1", "s2"]}]
      write!(ctx, three)

      assert Grooming.split("default", ctx.issue, @later) == :ok
      refute Enum.any?(mailbox(), &match?({:memory_tracker_blocked_by_added, _blocker, _issue}, &1))
      [s1, s2, s3] = Enum.map(TicketPlan.current(ctx.issue_id).sub_tickets, &id_of(&1.identifier))

      assert depends_on(s1) == []
      assert [%{issue_id: ^s1, kind: :done}] = depends_on(s2)
      assert [%{issue_id: ^s1, kind: :done}, %{issue_id: ^s2, kind: :done}] = depends_on(s3)
      assert %{phase: "Todo"} = RunStore.get_ticket_state(s3)

      unmet = fn issue_id ->
        dependencies = RunStore.dependencies(issue_id)
        records = for {entry, %{} = record} <- dependencies, into: %{}, do: {entry.issue_id, record}
        DependsOn.unmet(Enum.map(dependencies, &elem(&1, 0)), records, %{sha: nil, repo: nil}, %{blockers: %{}, included: %{}})
      end

      # Held while a sibling it follows is not done, and free once both are.
      assert [_s1, _s2] = unmet.(s3)
      :ok = RunStore.update_ticket_state(s1, %{phase: "Done"})
      assert [%{issue_id: ^s2}] = unmet.(s3)
      assert unmet.(s2) == []
      :ok = RunStore.update_ticket_state(s2, %{phase: "Done"})
      assert unmet.(s3) == []
    end

    test "a split that stops half way keeps what it created, and the next one creates only the rest", ctx do
      write!(ctx)
      Process.put(:refuse_creates, [:pass, :disk_full])
      refusing = [creation: [linear: :later, store: RefuseSome]]

      assert Grooming.split("default", ctx.issue, refusing) ==
               {:error, "sub-ticket s2 could not be created: Symphony couldn't store the ticket. The disk is full."}

      assert [%{identifier: first}, second] = TicketPlan.current(ctx.issue_id).sub_tickets
      refute Map.has_key?(second, :identifier)
      refute Enum.any?(mailbox(), &match?({:memory_tracker_state_update, _id, _state}, &1))
      assert RunStore.get_ticket_state(ctx.issue_id).phase == "Todo"

      assert Grooming.split("default", ctx.issue, @later) == :ok

      current = TicketPlan.current(ctx.issue_id)
      assert %{version: 3, sub_tickets: [%{identifier: ^first}, %{identifier: second}]} = current
      assert [%{identifier: ^first}, %{identifier: ^second}] = sub_tickets(ctx)
      assert RunStore.get_ticket_state(ctx.issue_id).phase == @waiting

      # Run again on a parent a person moved back, it creates nothing and stores no dependency twice.
      assert Grooming.split("default", ctx.issue, @later) == :ok
      refute Enum.any?(mailbox(), &(elem(&1, 0) in [:memory_tracker_issue_created, :memory_tracker_blocked_by_added]))
      assert [_first, _second] = sub_tickets(ctx)
      first_id = id_of(first)
      assert [%{issue_id: ^first_id}] = depends_on(id_of(second))
      assert TicketPlan.current(ctx.issue_id).version == 3
    end

    test "a split interrupted before the plan took the identifiers creates no sub-ticket twice", ctx do
      write!(ctx)
      [first, second] = two()

      # The first sub-ticket exists and is on the parent's record; the plan never got its identifier.
      assert {:ok, %{identifier: first_identifier, id: first_id}} = Tree.create("default", ctx.issue, first, @later)
      assert [%{payload: filed}] = events(ctx.issue_id, "ticket.filed")
      assert %{identifier: ^first_identifier, kind: "split_off", title: "The API filter", repo: "default"} = filed
      refute Map.has_key?(filed, :by)

      # The second is one an older build created in Linear's Backlog and never recorded, and a person renamed the first.
      by_hand = Map.merge(%{description: second.ask, state: "Backlog", team: "MT", parent_id: ctx.issue_id}, Map.take(second, [:title]))
      {:ok, %{identifier: legacy}} = Memory.create_issue(by_hand)
      :ok = observe_tracked()
      :ok = RunStore.update_ticket_state(first_id, %{title: "The API filter, renamed"})
      mailbox()

      assert capture_log([level: :info], fn -> assert Grooming.split("default", ctx.issue, @later) == :ok end) =~ "Took the sub-ticket #{legacy} an earlier split left for s2"

      writes = mailbox()
      refute Enum.any?(writes, &(elem(&1, 0) == :memory_tracker_issue_created))
      sub_tickets = TicketPlan.current(ctx.issue_id).sub_tickets
      assert [%{key: "s1", identifier: ^first_identifier}, %{key: "s2", identifier: ^legacy}] = sub_tickets
      assert RunStore.get_ticket_state(ctx.issue_id).phase == @waiting
      # The one Symphony never recorded is asked and given its dependency; the older build left it in
      # Backlog, so it is started as that build would have.
      legacy_id = id_of(legacy)
      assert [%{source: "parent", text: "Read it in the list."}] = TicketPlan.ask(legacy_id)
      assert [%{issue_id: ^first_id, kind: :done}] = depends_on(legacy_id)
      assert Enum.any?(writes, &match?({:memory_tracker_state_update, ^legacy_id, "Todo"}, &1))
    end

    test "a split that can't read what an earlier one left creates nothing", ctx do
      write!(ctx)
      assert {:ok, child} = Tree.create("default", ctx.issue, hd(two()), @later)
      mailbox()
      Process.put(:records_down, [child.id])

      assert Tree.split("default", ctx.issue, [store: RecordsDown] ++ @later) == {:error, "the ticket's sub-tickets could not be read: it took longer than its time limit"}
      assert [_only] = sub_tickets(ctx)
    end

    test "adopts a sub-ticket the ticket already has, and leaves one a person keeps in Backlog there", ctx do
      existing = %Issue{id: "by-hand", identifier: "MT-50", title: "The API filter", state: "Backlog", parent: %{identifier: ctx.issue.identifier}}
      parent = %{ctx.issue | sub_issues: [%{id: "by-hand", identifier: "MT-50", state: "Backlog"}]}
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [parent, existing])
      # The person's sub-ticket is on Symphony's records, as the delivery of its creation put it.
      {:ok, _outcome} = observe_existing("default", existing)
      entries = [%{key: "s1", title: "The API filter", ask: "Add it.", after: [], identifier: "MT-50"}, %{key: "s2", title: "The list", ask: "Read it.", after: []}]

      assert {:error, "its plan was refused: sub-ticket s1 names MT-50" <> _rest} =
               Grooming.write_plan("default", %Issue{id: "tree-no-record", sub_issues: :unknown}, plan(entries))

      {:ok, _event} = Grooming.write_plan("default", parent, plan(entries))
      assert Grooming.split("default", parent, @later) == :ok

      # The person's sub-ticket stays where they keep it; only the parent moves.
      assert [{:memory_tracker_state_update, _parent, @waiting}] = tracker_writes()

      assert [%{identifier: "MT-50"}, %{identifier: created}] = TicketPlan.current(ctx.issue_id).sub_tickets
      assert %{title: "The list", phase: "Todo"} = RunStore.get_ticket_state(id_of(created))
      assert TicketPlan.ask("by-hand") == []
      assert %{phase: "Backlog"} = RunStore.get_ticket_state("by-hand")
    end

    test "a sub-ticket for another repo goes to that repo's team and project", ctx do
      repo = fn
        "web" -> {:ok, %{name: "web", projects: ["web-project"]}}
        _other -> {:error, :unknown_repo}
      end

      opts = [repo: repo, routed_teams: fn %{name: "web"} -> ["WEB"] end]
      entries = [%{key: "s1", title: "The page", ask: "Show it.", after: [], repo: "web"}]

      assert {:error, "its plan was refused: sub-ticket s1 names the repo \"web\", which Symphony does not manage"} =
               Grooming.write_plan("default", ctx.issue, plan(entries))

      {:ok, _event} = Grooming.write_plan("default", ctx.issue, plan(entries), repo: repo)
      # The sub-ticket is created in the web repo's own record, so that repo is configured.
      path = Workflow.workflow_file_path()
      repos = [[key: "default", workflow: path, team: "MT"], [key: "web", workflow: path, team: "WEB", prefix: "WBX"]]
      write_workflow_file!(path, repos: repos)
      assert Tree.split("default", ctx.issue, opts ++ @later) == :ok
      assert [%{identifier: identifier}] = TicketPlan.current(ctx.issue_id).sub_tickets
      child = RunStore.get_ticket_state(id_of(identifier))
      assert %{repo_key: "web", team: %{key: "WEB"}, project: %{slug_id: "web-project"}} = TicketState.normalize(child)
      assert [%{source: "parent"}] = TicketPlan.ask(child.issue_id)

      assert {:error, "the repo \"web\" has no team Symphony can file in"} =
               Tree.create("default", ctx.issue, hd(entries), Keyword.put(opts, :routed_teams, fn _repo -> [] end))
    end

    test "says what failed, in plain words, and leaves the parent where it is", ctx do
      opts = [tracker: Scripted] ++ @later
      assert Tree.split("default", ctx.issue, opts) == {:error, "the ticket holds no split plan"}
      assert Tree.split("default", %Issue{id: "tree-no-record"}) == {:error, "the ticket holds no split plan"}
      write!(ctx)

      # The store refuses the record: nothing is created, in the record or in Linear.
      Process.put(:refuse_creates, [:refused])
      refusing = [tracker: Scripted, creation: [linear: :later, store: RefuseSome]]
      assert Tree.split("default", ctx.issue, refusing) == {:error, "sub-ticket s1 could not be created: Symphony couldn't store the ticket. Its log has the details."}

      # The repo's prefix can't be found (a bare reason): a plain error, and nothing is created.
      unavailable = fn _repo, _opts -> {:error, :unavailable} end
      unnumbered = [tracker: Scripted, creation: [linear: :later, prefix: unavailable]]
      assert Tree.split("default", ctx.issue, unnumbered) == {:error, "sub-ticket s1 could not be created: Symphony can't number a ticket of default. The Symphony service it called was not running."}

      # The ticket's own record can't be read, or is not there: nothing is created.
      assert Tree.split("default", ctx.issue, Keyword.put(opts, :store, NoRecords)) == {:error, "the ticket has no record"}
      Process.put(:records_down, [ctx.issue_id])
      assert Tree.split("default", ctx.issue, Keyword.put(opts, :store, RecordsDown)) == {:error, "the ticket could not be read: it took longer than its time limit"}
      Process.put(:records_down, [])
      refute Enum.any?(mailbox(), &(elem(&1, 0) == :memory_tracker_issue_created))
      assert RunStore.get_ticket_state(ctx.issue_id) |> Map.get(:sub_issues, []) |> List.wrap() == []

      # The split goes through; a parent a person moved back runs it again.
      assert Tree.split("default", ctx.issue, opts) == :ok
      [%{identifier: first}, %{identifier: second}] = TicketPlan.current(ctx.issue_id).sub_tickets
      [first_id, second_id] = [id_of(first), id_of(second)]
      :ok = TicketSignals.record_phase("default", ctx.issue_id, "Todo")
      mailbox()

      # A dependency the store refuses (the first already depends on the second: a cycle) stops it.
      :ok = RunStore.remove_dependency(second_id, first_id)
      :ok = RunStore.add_dependency(first_id, second_id, :done)
      assert Tree.split("default", ctx.issue, opts) == {:error, "#{second} could not be made to depend on #{first}: dependency cycle"}
      :ok = RunStore.remove_dependency(first_id, second_id)

      # The parent lists the sub-tickets it filed; their own records can't be read, or are not there.
      Process.put(:records_down, [first_id])
      assert Tree.split("default", ctx.issue, Keyword.put(opts, :store, RecordsDown)) == {:error, "the sub-tickets could not be read: it took longer than its time limit"}
      Process.put(:records_down, [])
      Process.put(:records_missing, [second_id])
      assert Tree.split("default", ctx.issue, Keyword.put(opts, :store, RecordsDown)) == {:error, "Symphony's records do not list #{second} under the ticket yet"}
      Process.put(:records_missing, [])

      # One an older build left in Backlog is moved to Todo; a move or the park that was refused says so.
      for {call, replies, why} <- [
            {:update_issue_state, [{:error, :state_not_found}], "#{second} could not be moved to Todo: state not found"},
            {:update_issue_state, [:pass, {:error, :state_not_found}], "the ticket could not be moved to the waiting state: state not found"}
          ] do
        :ok = RunStore.update_ticket_state(second_id, %{phase: "Backlog"})
        script(call, replies)
        assert capture_log(fn -> assert Tree.split("default", ctx.issue, opts) == {:error, why} end)
        script(call, [])
      end

      refute Enum.any?(mailbox(), &match?({:memory_tracker_state_update, _parent, @waiting}, &1))
      assert Tree.split("default", ctx.issue, opts) == :ok
      assert_received {:memory_tracker_state_update, _parent, @waiting}
    end

    test "SY-10: a ticket whose record holds no team splits into the repo's first routed team and project", ctx do
      # A ticket filed through the control API before filing stored its team (SY-7).
      :ok = RunStore.update_ticket_state(ctx.issue_id, %{team: nil, project: nil})
      teamless = %{ctx.issue | team: nil, project: nil}
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [teamless])
      write!(ctx)
      repo = fn _key -> {:ok, %{name: "default", projects: ["board"]}} end
      opts = [repo: repo, routed_teams: fn %{name: "default"} -> ["ROUTED"] end]
      parent = ctx.issue.identifier

      assert Tree.split("default", teamless, opts ++ @later) == :ok
      assert [%{identifier: first}, %{identifier: second}] = TicketPlan.current(ctx.issue_id).sub_tickets

      for identifier <- [first, second] do
        child = TicketState.normalize(RunStore.get_ticket_state(id_of(identifier)))
        assert %{team: %{key: "ROUTED"}, project: %{slug_id: "board"}, parent: %{identifier: ^parent}} = child
      end

      # A project the parent holds is kept.
      kept = %{teamless | project: %{id: "p1"}}
      assert {:ok, child} = Tree.create("default", kept, %{key: "s3", title: "The rest", ask: "Do it.", after: []}, opts ++ @later)
      assert %{team: %{key: "ROUTED"}, project: %{id: "p1"}} = TicketState.normalize(RunStore.get_ticket_state(child.id))
    end

    test "a ticket with no team in a repo with none, and a plan that can't take the identifiers, fail the split" do
      teamless = %Issue{id: "tree-teamless", identifier: "TREE-0", title: "No team", state: "Todo"}
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [teamless])
      {:ok, _event} = TicketPlan.write("default", teamless.id, Map.merge(plan(two()), %{reason: "Grooming", by: "grooming"}))

      assert Tree.split("default", teamless, routed_teams: fn _repo -> [] end) ==
               {:error, "sub-ticket s1 could not be created: the repo \"default\" has no team Symphony can file in"}

      # With no repo key no sub-ticket can be created; one that names its own repo is, but its
      # identifier can't be written on the plan.
      keyless = %{teamless | team: %{key: "MT"}}
      assert Tree.create(nil, keyless, hd(two()), @later) == {:error, "the ticket has no repository"}
      own = Enum.map(two(), &Map.put(&1, :repo, "default"))
      {:ok, _event} = TicketPlan.write("default", teamless.id, Map.merge(plan(own), %{reason: "Grooming", by: "grooming"}))
      assert {:error, "the sub-tickets' identifiers could not be written on the plan: " <> _why} = Tree.split(nil, keyless, [routed_teams: fn _repo -> ["MT"] end] ++ @later)
    end
  end

  test "a split needs the waiting state" do
    assert Tree.supported?("default")
    refute Tree.supported?("no-such-repo")
    refute Tree.supported?(nil)
    settings = Config.settings!()
    capture_log(fn -> assert :disabled = SubIssueWait.check_tracker_state(settings, [], tracker: NoWaitingState) end)
    on_exit(fn -> SubIssueWait.reset_for_test(@waiting) end)
    refute Tree.supported?("default")
  end

  test "a failed split is retried twice by itself, then the person is asked each time", ctx do
    assert Tree.failed("default", ctx.issue_id, "Linear is down") == :retry
    assert Tree.failed("default", ctx.issue_id, "Linear is down") == :retry
    assert Tree.failed("default", ctx.issue_id, "Linear is down") == :ask
    assert Tree.failed("default", ctx.issue_id, "Linear is down") == :ask
    assert [note | _rest] = status_notes(ctx.issue_id)
    assert note == "Symphony could not split this ticket into its sub-tickets: Linear is down."

    assert %{title: "The sub-tickets could not be created", options: [%{action: "continue", recommended: true}, %{action: "cancel"}]} = Tree.question("Linear is down")
    assert capture_log(fn -> assert Tree.failed(nil, "tree-unrecorded", "why") == :retry end) =~ "Could not record a note"
  end

  describe "the close of a groomed ticket" do
    @on %Schema.Conductor{enabled: true}
    @off %Schema.Conductor{enabled: false}
    @terminal ["Done", "Canceled"]

    # The two sub-tickets of the plan, filed as the first of `sub_issues`.
    defp filed_as(sub_issues) do
      for {entry, place} <- Enum.with_index(two()) do
        case Enum.at(sub_issues, place) do
          nil -> entry
          %{identifier: identifier} -> Map.put(entry, :identifier, identifier)
        end
      end
    end

    defp waiting!(ctx, sub_issues, sub_tickets \\ nil) do
      sub_tickets = sub_tickets || filed_as(sub_issues)
      {:ok, _event} = TicketPlan.write("default", ctx.issue_id, Map.merge(plan(sub_tickets), %{reason: "Grooming", by: "grooming"}))
      :ok = TicketSignals.record_phase("default", ctx.issue_id, @waiting)
      # Filed, as the poll files a ticket: the orchestrator reads a filed ticket from its record.
      :ok = RunStore.update_ticket_state(ctx.issue_id, %{team: ctx.issue.team, assignee: "user-1", observed_at: DateTime.utc_now()})
      subs!(ctx, sub_issues)
      parent = %{ctx.issue | state: @waiting, sub_issues: sub_issues}
      children = for sub <- sub_issues, do: %Issue{id: sub.id, identifier: sub.identifier, state: sub.state}
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [parent | children])
      parent
    end

    defp ended, do: [%{id: "c1", identifier: "MT-1", state: "Done"}, %{id: "c2", identifier: "MT-2", state: "Canceled"}]

    defp merged!(issue_id, state \\ "merged") do
      url = "https://github.com/acme/app/pull/#{System.unique_integer([:positive])}"
      :ok = TicketPullRequest.put("default", issue_id, %{pr_url: url})
      if state != "open", do: :ok = TicketPullRequest.mark_finished("default", url, state)
      :ok
    end

    test "waits while a sub-ticket is open, one in Backlog included, then owes the final check", ctx do
      parent = waiting!(ctx, ended())
      backlog = %{parent | sub_issues: ended() ++ [%{id: "c3", identifier: "MT-3", state: "Backlog"}]}

      # Sub-tickets ended while one is open: a look at the plan is owed, once.
      assert Tree.due(backlog, @terminal, conductor: @on) == :sub_ticket_ended
      assert Tree.due(backlog, @terminal, conductor: @off) == nil
      assert Tree.due(backlog, @terminal, conductor: %{@on | junctions: ["final_check"]}) == nil
      assert Tree.seen("default", backlog, @terminal) == :ok
      assert ["Sub-ticket MT-1 ended: Done.", "Sub-ticket MT-2 ended: Canceled."] = status_notes(ctx.issue_id)
      assert Tree.due(backlog, @terminal, conductor: @on) == nil
      assert Tree.due(%{parent | sub_issues: :unknown}, @terminal, conductor: @on) == nil
      # A read of the ticket's events that failed owes nothing: every ended sub-ticket would look unseen.
      assert Tree.due(backlog, @terminal, conductor: @on, read: fn _id -> {:error, :store_down} end) == nil
      assert Tree.due(nil, @terminal) == nil
      assert Tree.due(parent, @terminal, conductor: @on) == :final_check
      # With the Conductor or its junction off, the ticket closes on its sub-tickets alone.
      assert Tree.due(parent, @terminal, conductor: @off) == :close
      assert Tree.due(parent, @terminal, conductor: %{@on | junctions: ["grooming"]}) == :close
      assert Tree.due(parent, @terminal) == :close
      # With no sub-ticket at all and nothing merged, nothing was delivered: it never closes by itself.
      none = %{parent | sub_issues: []}
      assert Tree.due(none, @terminal, conductor: @on) == :final_check
      assert Tree.due(none, @terminal, conductor: @off) == nil
      refute SubIssueWait.close?(none, @terminal, Config.settings!())

      settings = Config.settings!()
      assert SubIssueWait.close?(parent, @terminal, settings)
      refute SubIssueWait.close?(backlog, @terminal, settings)
      refute SubIssueWait.close?(%{parent | state: "Todo"}, @terminal, settings)
    end

    test "with a pull request of its own, closes only once that merged", ctx do
      parent = waiting!(ctx, ended())
      merged!(ctx.issue_id, "open")
      # What ended is looked at once, and the ticket never closes on it (TP-1692).
      assert Tree.due(parent, @terminal, conductor: @on) == :sub_ticket_ended
      assert Tree.due(parent, @terminal, conductor: @on, read: fn _id -> {:error, :store_down} end) == nil
      assert Tree.seen("default", parent, @terminal) == :ok
      assert Tree.due(parent, @terminal, conductor: @on) == nil
      assert Tree.due(parent, @terminal, conductor: @off) == nil

      # The merge's own mark counts, as the record's merged pull request does.
      :ok = RunStore.put_merged_wait(ctx.issue_id)
      assert Tree.due(parent, @terminal, conductor: @off) == :close
      :ok = RunStore.delete_merged_wait(ctx.issue_id)
      merged!(ctx.issue_id)
      assert Tree.due(parent, @terminal, conductor: @on) == :final_check
      assert Tree.due(%{parent | sub_issues: []}, @terminal, conductor: @on) == :close
      merged!(ctx.issue_id, "closed")
      assert Tree.due(parent, @terminal, conductor: @on) == nil
    end

    test "the orchestrator closes it by the rule when no final check is owed, and tends it when one is", ctx do
      parent = waiting!(ctx, ended())
      state = %Orchestrator.State{max_concurrent_agents: 1, running: %{}, claimed: MapSet.new(), retry_attempts: %{}}

      Orchestrator.close_finished_parents_for_test([parent], state)
      assert_received {:memory_tracker_state_update, parent_id, "Done"}
      assert parent_id == ctx.issue_id
      assert %{phase: "Done"} = RunStore.get_ticket_state(ctx.issue_id)

      # With the Conductor on, the final check comes first: the poll reads the ticket again for it.
      :ok = TicketSignals.record_phase("default", ctx.issue_id, @waiting)
      append_symphony_yml!("conductor:\n  enabled: true\n")
      Orchestrator.close_finished_parents_for_test([parent], state)
      refute_received {:memory_tracker_state_update, _parent, "Done"}

      candidates = [parent, nil, %{parent | state: "Todo"}]
      record = RunStore.get_ticket_state(ctx.issue_id)
      tend = fn -> capture_log(fn -> Orchestrator.tend_groomed_parents_for_test(candidates, state) end) end
      log = ticket_records_unreadable(tend)
      assert log =~ "Failed to refresh a ticket before its Conductor turn; retrying next poll: issue_id=#{ctx.issue_id}"
      :ok = RunStore.put_ticket_state(record)

      # A sub-ticket filed since the cached poll, on the ticket's record: no turn is owed any more.
      sub!(ctx, %{id: "c3", identifier: "MT-3", state: "Todo"}, 3)
      assert capture_log(fn -> Orchestrator.tend_groomed_parents_for_test([parent], state) end) == ""
      assert Facts.events(ctx.issue_id) |> Enum.filter(&(&1.type == "run.started")) == []
    end
  end

  describe "the final check" do
    defp final(ctx, reply, opts \\ []) do
      turn = fn _plan, _issue, _run_id, _prompt -> reply end
      Conductor.tend(ctx.parent, "final_check", "default", [settings: @on, turn: turn] ++ opts)
    end

    defp answered(attrs), do: {:ok, [Jason.encode!(Map.merge(%{"update" => "I checked the whole ticket.\n\nNext: it closes."}, attrs))], 7}
    defp add(title, extra \\ %{}), do: Map.merge(%{"op" => "add", "title" => title, "ask" => "Build #{title}.", "reason" => "#{title} is missing."}, extra)

    setup ctx do
      %{parent: waiting!(ctx, ended())}
    end

    test "done moves the ticket to Done through its own edge, with a note", ctx do
      :ok = RunStore.put_merged_wait(ctx.issue_id)
      held = sandbox_and_saved_work!("default", ctx.issue_id)
      test = self()

      turn = fn _plan, _issue, _run_id, prompt ->
        send(test, {:prompt, prompt})
        answered(%{"done" => true, "tree" => []})
      end

      assert Conductor.tend(ctx.parent, "final_check", "default", settings: @on, turn: turn) == :ok

      assert_received {:prompt, prompt}
      assert prompt =~ "This turn's junction is `final_check`: the last sub-ticket ended"
      assert prompt =~ ~s("rounds": {)
      refute prompt =~ "{{"
      # The merge and proof of every ticket under it are in its facts, and never asked of the person.
      assert prompt =~ "every ticket under this one is there, with its state, whether its pull request"
      assert prompt =~ "These merge and proof facts are Symphony's own record: never ask the person whether a sub-ticket,"
      assert prompt =~ "never add a sub-ticket to verify or complete one"
      assert_received {:memory_tracker_state_update, parent_id, "Done"}
      assert parent_id == ctx.issue_id
      assert %{phase: "Done", phase_owner: :symphony} = RunStore.get_ticket_state(ctx.issue_id)
      # The ticket ended: its sandbox on its host and its saved work go with the move.
      assert sandbox_and_saved_work(held) == :removed
      refute RunStore.merged_wait?(ctx.issue_id)
      assert [note] = check_notes(ctx.issue_id)
      assert note =~ "The final check passed"
      # The check is the look at what ended, which is recorded before it reads the tree.
      assert ["Sub-ticket MT-1 ended: Done.", "Sub-ticket MT-2 ended: Canceled.", ^note] = status_notes(ctx.issue_id)
      assert [%{payload: %{junction: "final_check"}}] = Enum.filter(Facts.events(ctx.issue_id), &(&1.type == "conductor.update"))

      # It finished through its sub-tickets: its open check is proved by the one that ended Done, named.
      assert [%{id: "c1", state: :proved, proved_by: %{by: "sub_tickets", details: details}}] = TicketChecks.list(ctx.issue_id)
      assert details == "The final check passed on its sub-tickets MT-1, which ended Done."
    end

    test "a proof the passing check rests on a sub-ticket's own record is not said to be refused: closing the ticket proves the check", ctx do
      prove = [%{"check_id" => "c1", "evidence" => "an-event-of-MT-1", "details" => "MT-1's QA pass walked it."}]

      log = capture_log(fn -> assert final(ctx, answered(%{"done" => true, "tree" => [], "prove" => prove})) == :ok end)

      assert log =~ "Conductor's proof of c1 was dropped"
      assert [%{id: "c1", state: :proved, proved_by: %{by: "sub_tickets"}}] = TicketChecks.list(ctx.issue_id)
      refute Enum.any?(Facts.events(ctx.issue_id), &(&1.type == "note" and &1.payload.text =~ "did not carry out"))
    end

    test "a refused proof is said when the check does not pass", ctx do
      prove = [%{"check_id" => "c1", "evidence" => "an-event-of-MT-1"}]

      capture_log(fn -> assert final(ctx, answered(%{"done" => false, "tree" => [add("The docs")], "prove" => prove})) == :ok end)

      assert Enum.any?(Facts.events(ctx.issue_id), &(&1.type == "note" and &1.payload.text =~ "the proof of check c1 was not recorded"))
    end

    test "TP-1699: done closes the ticket when every sub-ticket's own record ended, whatever list an older build stored on the parent's record", ctx do
      stale = [%{id: "c1", identifier: "MT-1", state: "Todo"}, %{id: "c2", identifier: "MT-2", state: "Todo"}]
      :ok = RunStore.update_ticket_state(ctx.issue_id, %{sub_issues: stale})

      assert final(ctx, answered(%{"done" => true, "tree" => []})) == :ok

      assert_received {:memory_tracker_state_update, _parent, "Done"}
      assert check_notes(ctx.issue_id) == ["The final check passed: every sub-ticket ended and the plan's outcomes hold. This ticket is Done."]
    end

    test "done closes the ticket when the sub-tickets left were removed or are no longer found in Linear: they are counted, and hold nothing", ctx do
      sub!(ctx, %{id: "c3", identifier: "MT-3", state: "In Progress"}, 3)
      sub!(ctx, %{id: "c4", identifier: "MT-4", state: "Todo"}, 4)
      :ok = RunStore.update_ticket_state("c3", %{removed_at: DateTime.utc_now()})
      :ok = RunStore.update_ticket_state("c4", %{not_found_at: DateTime.utc_now()})
      assert [_c1, _c2, %{identifier: "MT-3", state: "Canceled"}, %{identifier: "MT-4", state: "Canceled"}] = sub_tickets(ctx)

      assert final(ctx, answered(%{"done" => true, "tree" => []})) == :ok

      assert_received {:memory_tracker_state_update, _parent, "Done"}
    end

    test "done on sub-tickets that were all canceled proves none of the ticket's checks", ctx do
      canceled = waiting!(ctx, [%{id: "c2", identifier: "MT-2", state: "Canceled"}])
      turn = fn _plan, _issue, _run_id, _prompt -> answered(%{"done" => true, "tree" => []}) end

      assert Conductor.tend(canceled, "final_check", "default", settings: @on, turn: turn) == :ok

      assert_received {:memory_tracker_state_update, _parent, "Done"}
      assert [%{id: "c1", state: :open}] = TicketChecks.list(ctx.issue_id)
    end

    test "done reads the sub-tickets again: one added meanwhile keeps the ticket waiting", ctx do
      # A sub-ticket filed after the turn read the tree: its record names the parent, the turn's facts did not.
      added = %{id: "c9", identifier: "MT-9", state: "Todo"}

      turn = fn _plan, _issue, _run_id, _prompt ->
        sub!(ctx, added, 9)
        answered(%{"done" => true, "tree" => []})
      end

      assert Conductor.tend(ctx.parent, "final_check", "default", settings: @on, turn: turn) == :ok

      refute_received {:memory_tracker_state_update, _parent, "Done"}
      assert %{phase: @waiting} = RunStore.get_ticket_state(ctx.issue_id)
      assert ["The final check passed, but MT-9 was added meanwhile and has not ended. This ticket waits for it."] = check_notes(ctx.issue_id)
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []

      # A read that fails closes nothing either: the person is asked.
      Process.put(:records_down, [ctx.issue_id])
      answer = %{done: true, tree: []}
      apply_ctx = %{junction: "final_check", issue: ctx.parent, repo_key: "default", run_id: "run-1", conductor: @on}
      log = capture_log(fn -> assert {:ask, :stuck, _question} = Tree.apply(answer, apply_ctx, store: RecordsDown) end)
      assert log =~ "the ticket's sub-tickets could not be read again"
      refute_received {:memory_tracker_state_update, _parent, "Done"}
    end

    test "sub-tickets it adds are a round: created, recorded on them and written on a new plan version", ctx do
      adds = [add("The docs"), add("The export", %{"after" => ["MT-1", "MT-404"]})]

      assert final(ctx, answered(%{"done" => false, "tree" => adds})) == :ok

      current = TicketPlan.current(ctx.issue_id)
      assert %{version: 2, by: "recalibration", reason: "Final check: The docs is missing. The export is missing."} = current
      assert [_s1, _s2, %{key: "s3", identifier: docs, after: []}, %{key: "s4", identifier: export}] = current.sub_tickets
      [docs_id, export_id] = [id_of(docs), id_of(export)]

      # Both are in the record in Todo; the export depends on MT-1 from the start (MT-404 is no
      # sub-ticket), with no tracker link and no move.
      docs_record = TicketState.normalize(RunStore.get_ticket_state(docs_id))
      assert %{title: "The docs", phase: "Todo", priority: 1, assignee: "user-1", team: %{key: "MT"}} = docs_record
      assert %{title: "The export", phase: "Todo"} = RunStore.get_ticket_state(export_id)
      assert [%{issue_id: "c1", kind: :done}] = depends_on(export_id)
      refute_received {:memory_tracker_blocked_by_added, _blocker, _issue}
      refute_received {:memory_tracker_state_update, _parent, "Done"}

      # Each Linear issue is created from the record afterwards, under the parent.
      docs_title = "#{docs} The docs"
      assert_receive {:memory_tracker_issue_created, _linear_id, %{title: ^docs_title} = attrs}, 2_000
      assert %{state: "Todo", priority: 1, team: "MT", assignee_id: "user-1", parent_id: parent_linear} = attrs
      assert parent_linear == ctx.issue_id

      events = Facts.events(ctx.issue_id)
      assert Tree.rounds(events) == 1
      assert Tree.round_limit(events, @on) == 3

      by = ctx.issue.identifier

      assert [%{payload: %{action: "added", reason: "The docs is missing.", by: ^by, target: ^docs}}] =
               Enum.filter(Facts.events(docs_id), &(&1.type == "conductor.intervention"))

      assert [%{source: "parent", text: "Build The docs."}] = TicketPlan.ask(docs_id)
      sub_issues = sub_tickets(ctx)
      assert [_c1, _c2, %{identifier: ^docs}, %{identifier: ^export}] = sub_issues
      assert check_notes(ctx.issue_id) == []
    end

    test "a 4th round is refused, and Symphony asks the person, whose answer lets one more through", ctx do
      for round <- 1..3 do
        {:ok, _event} = TicketPlan.write("default", ctx.issue_id, Map.merge(plan(two()), %{reason: "Final check: round #{round}", by: "recalibration"}))
      end

      assert final(ctx, answered(%{"done" => false, "tree" => [add("One more")]})) == :ok

      refute_received {:memory_tracker_issue_created, _id, _attrs}
      assert [%{title: "The final check still finds work after 3 rounds", options: options}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert [%{label: "Allow one more round"}, %{label: "Close it as it is", move: %{to: "Done"}}] = options
      events = Facts.events(ctx.issue_id)
      assert Tree.rounds(events) == 3
      assert Tree.round_limit(events, @on) == 4
      assert [asked] = check_notes(ctx.issue_id)
      assert asked =~ "After 3 rounds the final check still wanted to add sub-tickets"

      # The person let it go on: the next final check may add once more.
      assert final(ctx, answered(%{"done" => false, "tree" => [add("One more")]})) == :ok
      assert [%{identifier: one_more}] = Enum.filter(TicketPlan.current(ctx.issue_id).sub_tickets, &(&1.title == "One more"))
      assert %{title: "One more", phase: "Todo"} = RunStore.get_ticket_state(id_of(one_more))
      assert Tree.rounds(Facts.events(ctx.issue_id)) == 4
    end

    test "a check that did not finish is tried once more, then the person is asked and the ticket never closes", ctx do
      assert Tree.due(ctx.parent, @terminal, conductor: @on) == :final_check

      log = capture_log(fn -> assert final(ctx, {:error, :boom, 3}) == :ok end)
      assert log =~ "Conductor turn wrote nothing"
      assert ["The final check did not finish (failed). Symphony tries once more."] = check_notes(ctx.issue_id)
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []

      capture_log(fn -> assert final(ctx, {:ok, ["not json"], 3}) == :ok end)
      assert [_first, second, asked] = check_notes(ctx.issue_id)
      assert second =~ "The final check did not finish, 2 times in a row (unreadable answer"
      assert asked == "The final check could not close this ticket, so Symphony asked the person."

      assert [%{title: "The final check could not close this ticket", question: question, options: options}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert question =~ "the turn failed or its answer could not be read, 2 times in a row"
      assert question =~ "Still open: c1 The list is filtered."
      assert [%{label: "Check again"}, %{label: "Close it as it is", move: %{to: "Done"}}] = options

      # It never closes on its sub-tickets alone while the check can run, and its tries count from zero again.
      assert Tree.due(ctx.parent, @terminal, conductor: @on) == :final_check
      refute_received {:memory_tracker_state_update, _parent, "Done"}
      capture_log(fn -> assert final(ctx, {:error, :boom, 3}) == :ok end)
      assert List.last(status_notes(ctx.issue_id)) == "The final check did not finish (failed). Symphony tries once more."
    end

    test "done on a ticket with no sub-tickets and nothing merged asks the person, and never closes it (MA-21)", ctx do
      subs!(ctx, [])
      {:ok, parent} = TicketRecord.fetch(ctx.issue_id)

      assert final(%{ctx | parent: parent}, answered(%{"done" => true, "tree" => []})) == :ok

      assert [%{question: question}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert question =~ "it has no sub-tickets and no merged pull request, so nothing was delivered"
      refute_received {:memory_tracker_state_update, _parent, "Done"}
      assert %{phase: @waiting} = RunStore.get_ticket_state(ctx.issue_id)
    end

    test "not done with nothing to add asks the person at once", ctx do
      assert final(ctx, answered(%{"done" => false, "tree" => []})) == :ok

      assert [%{question: question}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert question =~ "it answered that the ticket is not done, and added no sub-ticket"
      assert ["The final check could not close this ticket, so Symphony asked the person."] = check_notes(ctx.issue_id)
      refute_received {:memory_tracker_state_update, _parent, "Done"}
      assert %{phase: @waiting} = RunStore.get_ticket_state(ctx.issue_id)
    end

    test "not done with a move to a working stage sends the ticket on, asks nothing, and is the only turn its last sub-ticket owes (MA-64)", ctx do
      filed = %{identifier: "MT-1", kind: "split_off", by: "conductor", title: "The fault on main"}
      {:ok, _filed} = TicketEvents.record("default", ctx.issue_id, "ticket.filed", filed, phase: "In Progress")
      in_progress = %{ctx.parent | state: "In Progress"}
      assert Tree.due(ctx.parent, @terminal, conductor: @on) == :final_check
      assert Tree.blocker_ended?(in_progress, @terminal, conductor: @on)

      move = %{"stage" => "In Progress", "reason" => "MT-1 fixed the fault; the ticket's own work goes on."}
      answer = %{"done" => false, "tree" => [], "move" => move, "instructions" => "Merge main, then run the tests."}
      assert final(ctx, answered(answer)) == :ok

      assert %{phase: "In Progress"} = RunStore.get_ticket_state(ctx.issue_id)
      assert events(ctx.issue_id, "question.asked") == []
      assert Pauses.why({:ticket, "default", ctx.issue_id}) == []
      assert check_notes(ctx.issue_id) == []
      assert Conductor.prompt_section(ctx.issue_id, settings: @on) =~ "Merge main, then run the tests."
      refute Tree.blocker_ended?(in_progress, @terminal, conductor: @on)
    end

    for stage <- ["No such stage", @waiting] do
      test "not done with a move to #{stage}, which leaves the ticket where it is, asks the person", ctx do
        move = %{"stage" => unquote(stage), "reason" => "Go on."}
        capture_log(fn -> assert final(ctx, answered(%{"done" => false, "tree" => [], "move" => move})) == :ok end)

        assert [%{question: question}] = Questions.open({:ticket, "default", ctx.issue_id})
        assert question =~ "it answered that the ticket is not done, and its move to #{unquote(stage)} moved nothing"
        assert %{phase: @waiting} = RunStore.get_ticket_state(ctx.issue_id)
        refute_received {:memory_tracker_state_update, _parent, "Done"}
      end
    end

    test "apply/3 leaves a check that is not done to its move, and asks when the answer holds none", ctx do
      apply_ctx = %{junction: "final_check", issue: ctx.parent, repo_key: "default", run_id: "run-1", conductor: @on}
      answer = %{done: false, tree: [], move: nil}
      assert {:ask, :stuck, %{question: question}} = Tree.apply(answer, apply_ctx, [])
      assert question =~ "it answered that the ticket is not done, and added no sub-ticket"
      assert Tree.apply(%{answer | move: %{stage: "In Progress", reason: "Go on."}}, apply_ctx, []) == :ok
    end

    # A turn that answers each prompt it is given in turn, and tells the test each prompt and run id.
    defp answering_in_turn(replies) do
      test = self()
      {:ok, script} = Agent.start_link(fn -> replies end)

      fn _plan, _issue, run_id, prompt ->
        send(test, {:prompt, run_id, prompt})
        Agent.get_and_update(script, fn [reply | rest] -> {reply, rest} end)
      end
    end

    defp question_for_the_person do
      %{
        "title" => "Which export format?",
        "question" => "The ask names two formats.",
        "why" => "Only the person knows which one they meant.",
        "if_unanswered" => "The ticket stays paused.",
        "recommendation_reason" => "It was asked for first.",
        "options" => [
          %{"label" => "CSV", "effect" => "The check runs again.", "recommended" => true, "action" => "continue"},
          %{"label" => "Cancel", "effect" => "The ticket is cancelled.", "action" => "cancel"}
        ]
      }
    end

    test "an answer that concludes nothing goes back to the Conductor in the same turn, and its question is asked at once", ctx do
      announced = %{"done" => false, "tree" => [], "update" => "I am asking you one question before I close the ticket.\n\nNext: you answer."}
      asked = answered(%{"done" => false, "tree" => [], "ask_person" => question_for_the_person()})
      turn = answering_in_turn([answered(announced), asked])

      assert Conductor.tend(ctx.parent, "final_check", "default", settings: @on, turn: turn) == :ok

      assert_received {:prompt, run_id, first}
      assert_received {:prompt, ^run_id, second}
      refute_received {:prompt, _run_id, _prompt}
      refute first =~ "Your answer was given back to you"
      assert String.starts_with?(second, first)
      assert second =~ "Symphony gave it back to you: your answer closes nothing, changes nothing and asks nothing."
      assert second =~ "I am asking you one question before I close the ticket."
      refute second =~ "{{"

      assert [%{title: "Which export format?"}] = Questions.open({:ticket, "default", ctx.issue_id})
      refute Enum.any?(status_notes(ctx.issue_id), &(&1 =~ "The final check did not finish"))
      assert [%{payload: %{tokens: 14, exit: "answered", run_id: ^run_id}}] = Enum.filter(Facts.events(ctx.issue_id), &(&1.type == "run.ended"))
      refute_received {:memory_tracker_state_update, _parent, "Done"}
    end

    test "a corrected answer that closes the ticket closes it, with no question", ctx do
      empty = answered(%{"done" => false, "tree" => []})
      assert Conductor.tend(ctx.parent, "final_check", "default", settings: @on, turn: answering_in_turn([empty, answered(%{"done" => true, "tree" => []})])) == :ok

      assert_received {:memory_tracker_state_update, parent_id, "Done"}
      assert parent_id == ctx.issue_id
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []
      refute Enum.any?(status_notes(ctx.issue_id), &(&1 =~ "The final check did not finish"))
    end

    test "a second try that fails keeps the first answer, which takes the path of a check that concluded nothing", ctx do
      turn = answering_in_turn([answered(%{"done" => false, "tree" => []}), {:error, :boom, 5}])
      assert Conductor.tend(ctx.parent, "final_check", "default", settings: @on, turn: turn) == :ok

      assert [%{question: question}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert question =~ "it answered that the ticket is not done, and added no sub-ticket"
      assert [%{payload: %{tokens: 12}}] = Enum.filter(Facts.events(ctx.issue_id), &(&1.type == "run.ended"))
    end

    test "an answer that changes something is not given back", ctx do
      turn = answering_in_turn([answered(%{"done" => false, "tree" => [add("The docs")]})])
      assert Conductor.tend(ctx.parent, "final_check", "default", settings: @on, turn: turn) == :ok
      assert_received {:prompt, _run_id, _prompt}
      refute_received {:prompt, _run_id, _prompt}
      assert [%{title: "The docs", identifier: docs}] = Enum.filter(TicketPlan.current(ctx.issue_id).sub_tickets, &(&1.title == "The docs"))
      assert %{phase: "Todo"} = RunStore.get_ticket_state(id_of(docs))
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []
    end

    # The parent's plan with a second outcome, which no sub-ticket delivered and nothing explains.
    defp with_undelivered_outcome!(ctx) do
      checks = [%{id: "c1", kind: "outcome", statement: "The list is filtered.", proof: "test"}, %{id: "c2", kind: "outcome", statement: "The list is exported.", proof: "test"}]
      {:ok, _event} = TicketPlan.write("default", ctx.issue_id, Map.merge(plan(two()), %{checks: checks, reason: "The export joined the ask.", by: "recalibration"}))
      :ok
    end

    defp without_c2(reason) do
      %{
        "reason" => reason,
        "shape" => "split",
        "summary" => "The API, then the list.",
        "text" => "Approach: the API first.",
        "checks" => [%{"id" => "c1", "kind" => "outcome", "statement" => "The list is filtered.", "type" => "test"}],
        "size" => %{"tokens" => 1, "runs" => 2}
      }
    end

    test "a final check that drops an outcome nothing delivers, with its reason, closes the ticket and asks nothing", ctx do
      :ok = with_undelivered_outcome!(ctx)
      prompt = Conductor.prompt("final_check", %{}, nil, nil)
      assert prompt =~ "act within the plan, by adding\nthe sub-ticket that delivers it or by dropping it with the reason. That is your decision, never a\nquestion to the person."

      reason = "Nothing inside this ticket's life can export the list: the export service does not exist."
      answer = answered(%{"done" => true, "tree" => [], "plan" => without_c2(reason)})
      assert final(ctx, answer) == :ok

      assert %{reason: ^reason, checks: [%{id: "c1"}]} = TicketPlan.current(ctx.issue_id)
      assert_received {:memory_tracker_state_update, parent_id, "Done"}
      assert parent_id == ctx.issue_id
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []
    end

    test "an outcome dropped with no reason of the turn's own is refused, and the ticket stays open", ctx do
      :ok = with_undelivered_outcome!(ctx)
      before = length(TicketPlan.versions(ctx.issue_id))

      capture_log(fn -> assert final(ctx, answered(%{"done" => true, "tree" => [], "plan" => Map.delete(without_c2(nil), "reason")})) == :ok end)

      assert length(TicketPlan.versions(ctx.issue_id)) == before
      assert %{checks: [_, %{id: "c2"}]} = TicketPlan.current(ctx.issue_id)
      refute_received {:memory_tracker_state_update, _parent, "Done"}
    end

    test "the final check judges the plan's delivery from the ticket's own work, closes without asking, and treats a waiver as settled" do
      prompt = Conductor.prompt("final_check", %{}, nil, nil)

      assert prompt =~ "The final check has one job: was the plan delivered."
      assert prompt =~ "what this ticket's own\nwork produced"
      assert prompt =~ "A waived check is\nsettled: its reason stands, and a waiver is never a reason to ask the person."
      assert prompt =~ "is not the ticket's business: never ask about it and never wait for it."
      assert prompt =~ "Close it: never ask whether you\n  may."
      assert prompt =~ "Never ask for permission to close, nor whether something worked\nonce it shipped."
      assert prompt =~ "saying in your `update` that you ask a question does\n  not ask it"
    end

    test "every turn that may waive a check is told it is never waived for the person to verify later" do
      rule = Facts.waive_rule()
      assert rule =~ "Never waive a check for the person to verify later"
      assert rule =~ "it is proved another way now (a test, or what the record shows) or the plan no longer holds it"

      for junction <- ~w(message after_coding after_rework after_run_failed before_merge sub_ticket_ended final_check during_run) do
        prompt = Conductor.prompt(junction, %{}, nil, nil)
        assert prompt =~ rule, "#{junction}'s prompt lacks the waiver rule"
        refute prompt =~ "{{waive_rule}}"
      end

      assert rule =~ "An outcome that rested on such a check is settled the same way in this turn: proved another way, or dropped"
      assert rule =~ "It is never carried to the final check."
      refute Conductor.prompt("grooming", %{}, nil, nil) =~ rule
    end

    test "every turn that writes a plan or its checks is told each outcome is proved inside the ticket's life" do
      rule = Facts.plan_rule()
      assert rule =~ "Write every outcome and every check so that it can be proved inside the ticket's life"
      assert rule =~ "never one that only use of the installed app after the merge can settle"

      family = %{sub_tickets: [%{identifier: "MT-2", state: "Todo"}]}

      for {junction, facts} <- [{"grooming", %{}}, {"message", %{}}, {"sub_ticket_ended", %{}}, {"final_check", %{}}, {"after_coding", family}, {"during_run", family}] do
        prompt = Conductor.prompt(junction, facts, nil, nil)
        assert prompt =~ rule, "#{junction}'s prompt lacks the plan rule"
        refute prompt =~ "{{plan_rule}}"
      end
    end

    test "sub-tickets it wanted that could not be created ask the person at once", ctx do
      # The ticket's team is not known and its repo routes none, so no sub-ticket can be filed.
      :ok = RunStore.update_ticket_state(ctx.issue_id, %{team: nil})
      ctx = %{ctx | parent: %{ctx.parent | team: nil}}
      no_team = [routed_teams: fn _repo -> [] end]
      log = capture_log(fn -> assert final(ctx, answered(%{"done" => false, "tree" => [add("The docs")]}), no_team) == :ok end)
      assert log =~ "The Conductor's add was not carried out"

      assert [%{question: question}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert question =~ "none of the sub-tickets it wanted to add could be created (The docs)"
      assert Tree.rounds(Facts.events(ctx.issue_id)) == 0
    end

    test "a question holds the ticket and carries nothing out, and a turn Symphony can't plan runs nothing", ctx do
      ask = %{
        "title" => "Is the export needed?",
        "question" => "The ask does not say.",
        "why" => "Nothing settles it.",
        "if_unanswered" => "The ticket stays paused.",
        "recommendation_reason" => "It was asked for.",
        "options" => [
          %{"label" => "Yes", "effect" => "The check runs again.", "recommended" => true, "action" => "continue"},
          %{"label" => "Cancel", "effect" => "The ticket is cancelled.", "action" => "cancel"}
        ]
      }

      assert final(ctx, answered(%{"done" => true, "tree" => [add("The docs")], "ask_person" => ask})) == :ok
      assert [%{title: "Is the export needed?"}] = Questions.open({:ticket, "default", ctx.issue_id})
      refute_received {:memory_tracker_issue_created, _id, _attrs}
      refute_received {:memory_tracker_state_update, _parent, "Done"}
      assert check_notes(ctx.issue_id) == []

      no_turn = fn _plan, _issue, _run_id, _prompt -> flunk("no turn runs") end
      assert Conductor.tend(ctx.parent, "final_check", "default", settings: @off, turn: no_turn) == :ok
      assert Conductor.tend(ctx.parent, "final_check", "default", settings: @on, turn: no_turn, available?: fn _profile -> false end) == :ok
      assert capture_log(fn -> assert Conductor.tend(ctx.parent, "final_check", "default", settings: @on, turn: :not_a_function) == :ok end) =~ "wrote nothing"
      log = capture_log(fn -> assert Conductor.tend(ctx.parent, "final_check", "default", settings: @on, turn: no_turn, record: %{}) == :ok end)
      assert log =~ "Conductor turn failed issue_id=#{ctx.issue_id}"
      assert log =~ "junction=final_check"
    end

    test "a pass that could not move the ticket asks the person, and takes nothing of the ticket's", ctx do
      held = sandbox_and_saved_work!("default", ctx.issue_id)
      Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :state_not_found}])
      log = capture_log(fn -> assert final(ctx, answered(%{"done" => true})) == :ok end)
      assert log =~ "The final check passed, but the ticket could not be moved to Done"
      assert %{phase: @waiting} = RunStore.get_ticket_state(ctx.issue_id)
      # The ticket is open: the move was not made, so its sandbox and its saved work stay.
      assert sandbox_and_saved_work(held) == :kept
      assert [%{question: question}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert question =~ "it passed, but the ticket could not be moved to Done"
      assert [_asked] = check_notes(ctx.issue_id)
    end

    test "what can't be recorded is logged, and the sub-ticket stays added", ctx do
      answer = %{done: false, tree: [%{op: "add", title: "The docs", ask: "Write them.", after: [], reason: "Missing."}]}
      ctx_of = &%{junction: "final_check", issue: &1, repo_key: &2, run_id: "run-1", conductor: @on}

      # The added sub-ticket is on Symphony's records from its filing, under its parent: nothing reads it back.
      assert Tree.apply(answer, ctx_of.(ctx.parent, "default"), tracker: Scripted) == :ok
      assert Tree.rounds(Facts.events(ctx.issue_id)) == 1
      refute Enum.any?(mailbox(), &(elem(&1, 0) == :memory_tracker_fetch_issue_states_by_ids))
      assert %{identifier: added} = List.last(TicketPlan.current(ctx.issue_id).sub_tickets)
      assert Enum.any?(sub_tickets(ctx), &(&1.identifier == added))

      # Under no repo key, with a reason past what an event holds: nothing can be written.
      bare = %Issue{id: "tree-bare-#{System.unique_integer([:positive])}", identifier: "BARE-1", team: %{key: "MT"}, sub_issues: []}
      :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: bare.id, issue_identifier: "BARE-1"})
      child = %{repo_key: "default", issue_id: "bare-child-#{System.unique_integer([:positive])}", issue_identifier: "BARE-2", phase: "Todo", parent: %{identifier: "BARE-1"}}
      :ok = RunStore.put_ticket_state(child)
      {:ok, _event} = TicketPlan.write("default", bare.id, Map.merge(plan(two()), %{reason: "Grooming", by: "grooming"}))
      stop = %{done: false, tree: [%{op: "stop", ticket: "BARE-2", reason: String.duplicate("Stop it. ", 200)}]}
      log = capture_log(fn -> assert Tree.apply(stop, ctx_of.(bare, nil), stop: fn _name -> {:ok, %{stopped: true}} end) == :ok end)
      assert log =~ "Could not record conductor.intervention on BARE-2"
      assert log =~ "The plan's new version could not be written issue_id=#{bare.id}"
      assert Tree.rounds(Facts.events(bare.id)) == 0
    end

    test "while no provider can take it, the ticket says that it waits, once, and after 30 minutes asks the person once", ctx do
      no_turn = fn _plan, _issue, _run_id, _prompt -> flunk("no turn runs") end
      held = [settings: @on, turn: no_turn, available?: fn _profile -> false end]
      [%{provider: provider} | _fallbacks] = Config.runs(Config.settings!(), :conductor)
      why = "#{UsageLimit.provider_name(provider)} is paused or at its usage limit"

      assert Conductor.unavailable("default", fn _profile -> false end, settings: @on) == why
      # A line given for the held list stands in for the names; a nil one leaves them.
      assert Conductor.unavailable("default", fn _profile -> false end, settings: @on, held_line: fn [_ | _] -> "All held" end) == "All held"
      assert Conductor.unavailable("default", fn _profile -> false end, settings: @on, held_line: fn _runs -> nil end) == why
      assert Conductor.unavailable("default", fn _profile -> true end, settings: @on) == nil
      assert Conductor.unavailable("default", fn _profile -> false end, settings: @off) == nil
      assert Conductor.unavailable(nil, fn _profile -> false end, settings: @on) == nil
      assert Conductor.unavailable("no-such-repo", fn _profile -> false end, settings: @on) == nil

      for _poll <- 1..2, do: assert(Conductor.tend(ctx.parent, "final_check", "default", held) == :ok)
      assert ["Waiting for the Conductor: #{why}."] == status_notes(ctx.issue_id)
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []

      # A look at the plan waits as long as it must, and asks nothing.
      later = DateTime.add(DateTime.utc_now(), 31, :minute)
      assert Conductor.wait(ctx.parent, "sub_ticket_ended", "default", "OpenAI is paused or at its usage limit", now: later) == :ok
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []

      assert Conductor.wait(ctx.parent, "final_check", "default", "OpenAI is paused or at its usage limit", now: later) == :ok
      assert [%{title: "The final check waits for the Conductor", options: options}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert [%{label: "Keep waiting"}, %{label: "Close it on its sub-tickets", move: %{to: "Done"}}] = options
      assert [_waiting, "The final check still waits for the Conductor, so Symphony asked the person."] = status_notes(ctx.issue_id)
      assert Tree.waiting("default", ctx.issue_id, "final_check", "OpenAI is paused or at its usage limit", later) == :ok

      # A turn ran: the next time the provider is away is a wait of its own.
      capture_log(fn -> assert final(ctx, {:error, :boom, 1}) == :ok end)
      assert Tree.waiting("default", ctx.issue_id, "final_check", "OpenAI is paused or at its usage limit") == :ok
      assert List.last(status_notes(ctx.issue_id)) == "Waiting for the Conductor: OpenAI is paused or at its usage limit."
      assert {:ask, {:waiting, 2}, _question} = Tree.waiting("default", ctx.issue_id, "final_check", "OpenAI is paused or at its usage limit", DateTime.add(later, 31, :minute))
    end

    test "the poll reads no waiting ticket from the tracker for a turn no provider can take", ctx do
      append_symphony_yml!("conductor:\n  enabled: true\n")
      providers = for profile <- Config.runs(Config.settings!(), :conductor), into: MapSet.new(), do: profile.provider
      state = %Orchestrator.State{max_concurrent_agents: 1, running: %{}, claimed: MapSet.new(), retry_attempts: %{}, paused_providers: providers}
      mailbox()

      Orchestrator.tend_groomed_parents_for_test([ctx.parent], state)

      # The end of the turn asks for a dispatch pass, whose tick may be here already: no read of the tracker is.
      assert Enum.reject(mailbox(), &match?({:tick, _token}, &1)) == []
      assert ["Waiting for the Conductor: " <> _provider] = status_notes(ctx.issue_id)
    end

    test "with every provider of runs.conductor at its usage limit, the wait names each one and the earliest reset", ctx do
      write_workflow_file!(Workflow.workflow_file_path(),
        agent_kind: "claude",
        agent_run_profiles: %{"conductor" => %{"fallbacks" => [%{"provider" => "opencode-go", "model" => "deepseek-v4.1-flash"}]}}
      )

      append_symphony_yml!("conductor:\n  enabled: true\n")
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      held = fn provider, resume_at ->
        %{provider: provider, scope: :all, reason: "usage_limit", window: "seven_day", phase: :paused, since: now, resume_at: resume_at}
      end

      claude_reset = DateTime.add(now, 3720)
      go_reset = DateTime.add(now, 15 * 3600)
      usage_limits = %{{"anthropic", :all} => held.("anthropic", claude_reset), {"opencode-go", :all} => held.("opencode-go", go_reset)}
      clock = fn -> now end

      state = %Orchestrator.State{
        max_concurrent_agents: 1,
        running: %{},
        claimed: MapSet.new(),
        retry_attempts: %{},
        usage_limits: usage_limits,
        clock: clock
      }

      mailbox()
      Orchestrator.tend_groomed_parents_for_test([ctx.parent], state)

      earliest = "#{UsageLimit.local_time(claude_reset, now, [])} #{UsageLimit.zone_label(claude_reset, [])}"
      line = "Waiting for the Conductor: Claude and OpenCode Go are at their usage limits; the earliest reset is #{earliest}."
      assert [^line] = status_notes(ctx.issue_id)

      # One provider of the list only paused by the Director is not at a limit: the wait names the list.
      paused = %{state | usage_limits: Map.delete(usage_limits, {"opencode-go", :all}), paused_providers: MapSet.new(["opencode-go"])}

      assert Conductor.unavailable("default", fn _profile -> false end, Orchestrator.conductor_opts_for_test(paused, ctx.parent)) ==
               "Claude and OpenCode Go are paused or at their usage limits"
    end
  end

  describe "a sub-ticket an older build left in Backlog" do
    # The parent's plan: MT-1, then MT-3 after it.
    defp planned!(issue_id) do
      first = %{key: "s1", title: "The API filter", ask: "a", after: [], identifier: "MT-1"}
      entries = [first, %{key: "s2", title: "The list", ask: "b", after: ["s1"], identifier: "MT-3"}]
      {:ok, _event} = TicketPlan.write("default", issue_id, Map.merge(plan(entries), %{reason: "Sub-tickets created", by: "grooming"}))
    end

    @left %{id: "c3", identifier: "MT-3", state: "Backlog"}

    setup ctx do
      parent = waiting!(ctx, [hd(ended()), @left], two())
      # MT-3 is on Symphony's records since an older build filed it in Backlog and could not start it,
      # which it said on the parent.
      failed = "Symphony created MT-3 but could not make its dependency on MT-1 (dependency cycle). It stays in Backlog, where it holds this ticket, and Symphony tries again."
      {:ok, _event} = TicketEvents.record("default", ctx.issue_id, "note", %{text: failed, status: true}, idempotency: "tree.start_failed:c3")
      # MT-1 and the parent already depend on MT-3, so MT-3 can't depend on MT-1: a cycle.
      :ok = RunStore.add_dependency("c1", "c3", :done)
      :ok = RunStore.add_dependency(ctx.issue_id, "c3", :done)
      mailbox()
      %{parent: parent}
    end

    test "is tried again while its parent waits, and after 3 failed tries the person is asked", ctx do
      assert Tree.due(ctx.parent, @terminal, conductor: @off) == :start
      # One a person keeps in Backlog, which Symphony never failed to start, owes nothing.
      by_hand = %{ctx.parent | sub_issues: [hd(ended()), %{id: "c4", identifier: "MT-4", state: "Backlog"}]}
      assert Tree.due(by_hand, @terminal, conductor: @off) == nil
      # Its plan entry waits after MT-1.
      planned!(ctx.issue_id)

      for _try <- 1..2, do: assert(Conductor.tend(ctx.parent, "start", "default") == :ok)
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []
      refute_received {:memory_tracker_state_update, "c3", "Todo"}

      # Its record is gone too: it is a try like any other, the third.
      record = RunStore.get_ticket_state("c3")
      :ok = RunStore.delete_ticket_state("c3")
      assert Conductor.tend(ctx.parent, "start", "default") == :ok
      :ok = RunStore.put_ticket_state(record)

      assert [_failed, first, _second, third, asked] = status_notes(ctx.issue_id)
      assert first == "Symphony could not start MT-3 again: its dependency on MT-1 (dependency cycle)."
      assert third == "Symphony could not start MT-3 again: it has no record."
      assert asked == "A sub-ticket could not be started, 3 times, so Symphony asked the person."
      assert [%{title: "A sub-ticket could not be started", question: question, options: options}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert [%{label: "Try again"}, %{label: "Cancel this ticket"}] = options
      assert question =~ "Symphony created MT-3 under this ticket and could not start it, 3 times"

      # Asked to try again, it counts from zero.
      Process.put(:records_down, ["c3"])
      assert Tree.start_left("default", ctx.parent, store: RecordsDown) == :ok
      assert List.last(status_notes(ctx.issue_id)) == "Symphony could not start MT-3 again: it could not be read (it took longer than its time limit)."
    end

    test "SY-20: one the plan does not list is started by the poll with no dependency on its parent, and then owes nothing", ctx do
      :ok = RunStore.remove_dependency("c1", "c3")
      :ok = RunStore.remove_dependency(ctx.issue_id, "c3")
      state = %Orchestrator.State{max_concurrent_agents: 1, running: %{}, claimed: MapSet.new(), retry_attempts: %{}}

      Orchestrator.tend_groomed_parents_for_test([ctx.parent], state)

      assert depends_on("c3") == []
      refute_received {:memory_tracker_blocked_by_added, _blocker, "c3"}
      assert_received {:memory_tracker_state_update, "c3", "Todo"}
      assert List.last(status_notes(ctx.issue_id)) == "Symphony started MT-3, which it had left in Backlog, once its dependencies were stored."
      assert Tree.due(ctx.parent, @terminal, conductor: @off) == nil
      assert Tree.start_left("default", ctx.parent) == :ok
    end

    test "takes its blockers from the plan, keeps a dependency it has, and leaves one a person moved", ctx do
      :ok = RunStore.remove_dependency("c1", "c3")
      :ok = RunStore.remove_dependency(ctx.issue_id, "c3")
      # Its record already depends on MT-1, the sibling its plan entry waits after.
      :ok = RunStore.add_dependency("c3", "c1", :done)
      planned!(ctx.issue_id)

      # A person moved it on: nothing is done, and nothing is said.
      :ok = RunStore.update_ticket_state("c3", %{phase: "Todo"})
      notes = status_notes(ctx.issue_id)
      assert Tree.start_left("default", ctx.parent) == :ok
      assert status_notes(ctx.issue_id) == notes
      refute_received {:memory_tracker_state_update, "c3", _state}

      :ok = RunStore.update_ticket_state("c3", %{phase: "Backlog"})
      script(:update_issue_state, [{:error, :state_not_found}])
      capture_log(fn -> assert Tree.start_left("default", ctx.parent, tracker: Scripted) == :ok end)
      script(:update_issue_state, [])
      assert List.last(status_notes(ctx.issue_id)) == "Symphony could not start MT-3 again: its move to Todo (state not found)."

      :ok = RunStore.update_ticket_state("c3", %{phase: "Backlog"})
      assert Tree.start_left("default", ctx.parent) == :ok
      assert [%{issue_id: "c1", kind: :done}] = depends_on("c3")
      assert_received {:memory_tracker_state_update, "c3", "Todo"}
    end

    test "with no record of its own, is not started, and the try is counted", ctx do
      :ok = RunStore.remove_dependency("c1", "c3")
      :ok = RunStore.remove_dependency(ctx.issue_id, "c3")
      :ok = RunStore.delete_ticket_state("c3")

      assert Tree.start_left("default", ctx.parent) == :ok
      assert List.last(status_notes(ctx.issue_id)) == "Symphony could not start MT-3 again: it has no record."
      refute_received {:memory_tracker_state_update, "c3", "Todo"}
    end
  end

  describe "the bounds" do
    setup ctx do
      %{parent: waiting!(ctx, ended(), two())}
    end

    defp filed!(issue_id, count) do
      for n <- 1..count do
        {:ok, _event} = TicketEvents.record("default", issue_id, "ticket.filed", %{identifier: "MT-#{500 + n}", kind: "split_off", title: "Part #{n}"})
      end
    end

    # A chain of records, each the sub-ticket of the one before: the last is `levels` below the first.
    defp deep!(ctx, levels) do
      Enum.reduce(1..levels, %{issue_id: ctx.issue_id, issue_identifier: ctx.issue.identifier}, fn level, parent ->
        n = System.unique_integer([:positive])
        record = %{repo_key: "default", issue_id: "deep-#{n}", issue_identifier: "DEEP-#{n}", phase: "Todo", title: "Level #{level}"}
        :ok = RunStore.put_ticket_state(Map.put(record, :parent, %{id: parent.issue_id, identifier: parent.issue_identifier}))
        record
      end)
    end

    test "a ticket gets at most 20 sub-tickets over its life: one more is refused, said in the facts, and asked about once", ctx do
      filed!(ctx.issue_id, 18)
      # A sub-ticket a plan names counts with the ones filed, once each.
      assert Tree.created(ctx.issue_id) == 18
      entry = &%{key: &1, title: &2, ask: "a", after: [], identifier: &3}
      entries = [entry.("s1", "Part 1", "MT-501"), entry.("s2", "Other", "MT-1")]
      {:ok, _event} = TicketPlan.write("default", ctx.issue_id, Map.merge(plan(entries), %{reason: "Sub-tickets created", by: "grooming"}))
      assert Tree.created(ctx.issue_id) == 19
      assert Tree.room(ctx.issue_id) == :ok

      test = self()

      turn = fn _plan, _issue, _run_id, prompt ->
        send(test, {:prompt, prompt})
        answered(%{"done" => false, "tree" => [add("The docs"), add("The export")]})
      end

      log = capture_log(fn -> assert Conductor.tend(ctx.parent, "final_check", "default", settings: @on, turn: turn) == :ok end)
      assert log =~ "The Conductor's add was not carried out"
      assert log =~ "this ticket already got 20 sub-tickets, the most one ticket may get"

      assert_received {:prompt, first}
      assert first =~ ~s("limits": {)
      assert first =~ ~s("created": 19)

      # The 20th was created, the 21st refused.
      assert [%{identifier: docs}] = Enum.filter(TicketPlan.current(ctx.issue_id).sub_tickets, &(&1.title == "The docs"))
      assert %{phase: "Todo"} = RunStore.get_ticket_state(id_of(docs))
      assert Tree.created(ctx.issue_id) == 20
      assert {:error, "already got 20 sub-tickets, the most one ticket may get"} = Tree.room(ctx.issue_id)
      refused = ~s(Symphony did not create the sub-ticket "The export": this ticket already got 20 sub-tickets, the most one ticket may get.)
      # The turn is told too, in the note the next turn reads.
      assert [^refused, not_done, "Symphony refused a sub-ticket this ticket may not get, and asked the person."] = check_notes(ctx.issue_id)
      assert not_done =~ "Symphony did not carry out part of the Conductor's answer: its add of The export ("

      assert [%{title: "This ticket may get no more sub-tickets", question: question, options: [%{label: "Go on without it"}, %{label: "Cancel the ticket"}]}] =
               Questions.open({:ticket, "default", ctx.issue_id})

      assert question =~ refused

      # The next turn reads what was refused, and a second refusal asks nothing more about the bound.
      assert Tree.limit_ask(ctx.issue_id) == :ok
      facts = Tree.facts(%{}, ctx.issue_id)
      assert %{sub_tickets: %{created: 20, max: 20}, depth: %{level: 0, max: 3}, refused: [^refused], rule: rule} = facts.limits
      assert rule =~ "at most 20 sub-tickets"
      apply_ctx = %{junction: "final_check", issue: ctx.parent, repo_key: "default", run_id: "run-2", conductor: @on}
      again = %{done: false, tree: [%{op: "add", title: "The export", ask: "Build it.", after: [], reason: "Missing."}]}

      capture_log(fn ->
        assert {:ask, :stuck, %{question: stuck}} = Tree.apply(again, apply_ctx, [])
        assert stuck =~ "none of the sub-tickets it wanted to add could be created (The export)"
        # Its move settles it in place of the question.
        assert Tree.apply(Map.put(again, :move, %{stage: "In Progress", reason: "Go on."}), apply_ctx, []) == :ok
      end)
    end

    test "a ticket 3 levels below its root gets no sub-tickets, and its plan is never a split", ctx do
      second = deep!(ctx, 2)
      third = deep!(%{issue_id: second.issue_id, issue: %{identifier: second.issue_identifier}}, 1)
      assert Tree.depth(ctx.issue_id) == 0
      assert Tree.depth(second.issue_id) == 2
      assert Tree.depth(third.issue_id) == 3
      assert Tree.room(second.issue_id) == :ok
      assert {:error, "is 3 levels below its root ticket, and a ticket that deep gets no sub-tickets"} = Tree.room(third.issue_id)
      # Records that name each other end the walk at the bound.
      assert Tree.depth(deep!(%{issue_id: third.issue_id, issue: %{identifier: third.issue_identifier}}, 3).issue_id) == 3

      split = plan(two())
      assert Tree.fit("default", second.issue_id, split) == split
      single = Tree.fit("default", third.issue_id, split)
      assert %{shape: "single"} = single
      # A split written after Grooming is refused there, for the Conductor to correct.
      assert {:error, why} = Tree.split_plan(%{plan: split, tree: []}, third.issue_id)
      assert why =~ "the ticket can't be split: it is 3 levels below its root ticket"
      refute Map.has_key?(single, :sub_tickets)
      assert ["The plan split this ticket into sub-tickets, but it is 3 levels below its root ticket, so it is built as one ticket."] = status_notes(third.issue_id)
      assert Tree.fit("default", third.issue_id, single) == single

      # Its Grooming is told before it plans; a ticket with no plan higher up reads nothing new.
      assert %{limits: %{depth: %{level: 3, max: 3}, refused: []}} = Tree.facts(%{}, third.issue_id)
      assert Tree.facts(%{a: 1}, second.issue_id) == %{a: 1}

      deep = %Issue{id: third.issue_id, identifier: third.issue_identifier, team: %{key: "MT"}}
      log = capture_log(fn -> assert {:error, "this ticket is 3 levels below its root ticket" <> _rest} = Tree.create("default", deep, hd(two()), []) end)
      assert log == ""
      refute_received {:memory_tracker_issue_created, _id, _attrs}
      assert {:ask, :limit, %{question: question}} = Tree.limit_ask(third.issue_id)
      assert question =~ ~s(Symphony did not create the sub-ticket "The API filter")
    end

    test "a sub-ticket Symphony creates carries where it came from, so it files no ticket of its own", ctx do
      assert {:ok, child} = Tree.create("default", ctx.issue, hd(two()), @later)
      from = ctx.issue.identifier
      assert [%{payload: %{from: ^from, by: "conductor", kind: "split_off"}}] = events(child.id, "ticket.filed_from")
      # Its parent is on its own record at once, with no read of Linear for it.
      assert %{parent: %{identifier: ^from}} = RunStore.get_ticket_state(child.id)
      assert %{open: false, closed: closed} = Filing.facts(Facts.events(child.id), @on, repos: ["default"])
      assert closed =~ "this ticket was itself filed by the Conductor (from #{from})"

      # A ticket of its own, for a finished ticket's message, is no sub-ticket and is not recorded as one.
      assert {:ok, own} = Tree.create("default", ctx.issue, hd(two()), [standalone: true] ++ @later)
      assert events(own.id, "ticket.filed_from") == []
      assert length(events(ctx.issue_id, "ticket.filed")) == 1
      assert %{parent: nil} = TicketState.normalize(RunStore.get_ticket_state(own.id))

      # One that names where it came from has it recorded as it is created.
      follow_up = {%{from: from, by: "conductor", kind: "follow_up"}, []}
      assert {:ok, named} = Tree.create("default", ctx.issue, hd(two()), [standalone: true, filed_from: follow_up] ++ @later)
      assert [%{payload: %{from: ^from, kind: "follow_up"}}] = events(named.id, "ticket.filed_from")
    end
  end

  describe "a blocker filed from the ticket ended (TP-1692)" do
    @blocker %{id: "b1", identifier: "MT-93", state: "Done"}

    setup ctx do
      parent = waiting!(ctx, [@blocker])
      merged!(ctx.issue_id, "open")
      # QA stopped on a harness fault; the Conductor filed it as a blocker and parked the ticket.
      {:ok, _verdict} = TicketEvents.record("default", ctx.issue_id, "verdict.recorded", %{kind: "qa", outcome: "blocked"}, phase: "QA")
      filed = %{identifier: "MT-93", kind: "split_off", by: "conductor", title: "The QA harness fault"}
      {:ok, _filed} = TicketEvents.record("default", ctx.issue_id, "ticket.filed", filed, phase: "QA")
      {:ok, question} = Questions.ask({:ticket, "default", ctx.issue_id}, qa_question())
      %{parent: parent, question: question}
    end

    defp qa_question do
      %{
        title: "QA could not finish its check",
        question: "QA could not finish its check of this ticket. What should happen next?",
        why: "A fault in QA's own tools stopped the check twice.",
        if_unanswered: "The ticket waits and nothing is checked.",
        recommendation_reason: "The fault is QA's, not the change's.",
        options: [
          %{label: "Run QA again", effect: "QA checks the change again.", recommended: true},
          %{label: "Send it back to Rework", effect: "A rework run changes the code.", recommended: false}
        ]
      }
    end

    defp went_on(question, more \\ %{}) do
      Map.merge(
        %{
          "tree" => [],
          "update" => nil,
          "settle" => [%{"question_id" => question.id, "reason" => "MT-93 fixed the fault QA stopped on."}],
          "move" => %{"stage" => "QA", "reason" => "MT-93 fixed the QA harness fault; QA checks the same change again."},
          "instructions" => "MT-93 fixed the QA harness fault this ticket stopped on. Walk every check again on the same head."
        },
        more
      )
    end

    test "the turn is owed whatever holds the ticket and wherever it is, and no run starts before it", ctx do
      terminal = ["Done", "Canceled"]
      assert Tree.blocker_ended?(ctx.parent, terminal, conductor: @on)
      # Its own pull request has not merged: the last sub-ticket's end owes the look, never the close.
      assert Tree.due(ctx.parent, terminal, conductor: @on) == :sub_ticket_ended
      refute SubIssueWait.close?(ctx.parent, terminal, Config.settings!())

      in_rework = %{ctx.parent | state: "Rework"}
      assert Tree.blocker_ended?(in_rework, terminal, conductor: @on)
      refute Tree.blocker_ended?(in_rework, terminal, conductor: @off)
      refute Tree.blocker_ended?(in_rework, terminal, conductor: @on, read: fn _id -> {:error, :store_down} end)
      refute Tree.blocker_ended?(%{in_rework | sub_issues: [%{@blocker | state: "In Progress"}]}, terminal, conductor: @on)
      refute Tree.blocker_ended?(%{in_rework | sub_issues: :unknown}, terminal, conductor: @on)
      refute Tree.blocker_ended?(nil, terminal, [])

      # A sub-ticket that is no blocker owes nothing outside the waiting state.
      other = %{in_rework | sub_issues: [%{id: "o1", identifier: "MT-94", state: "Done"}]}
      refute Tree.blocker_ended?(other, terminal, conductor: @on)

      # The orchestrator takes the turn while the question holds the ticket, in Rework as in the
      # waiting state: with no provider free, the ticket says that it waits for the Conductor.
      append_symphony_yml!("conductor:\n  enabled: true\n")
      providers = for profile <- Config.runs(Config.settings!(), :conductor), into: MapSet.new(), do: profile.provider
      state = %Orchestrator.State{max_concurrent_agents: 1, running: %{}, claimed: MapSet.new(), retry_attempts: %{}, paused_providers: providers}
      :ok = TicketSignals.record_phase("default", ctx.issue_id, "Rework")
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [in_rework])

      Orchestrator.tend_groomed_parents_for_test([in_rework, %{in_rework | id: nil}, %{in_rework | state: "Done"}], state)
      assert ["Waiting for the Conductor: " <> _provider] = status_notes(ctx.issue_id)
      refute Orchestrator.should_dispatch_issue_for_test(in_rework, state)
    end

    test "the turn settles the question it answered, moves the ticket to the stage its wait named and tells the next run why", ctx do
      test = self()

      turn = fn _plan, _issue, _run_id, prompt ->
        send(test, {:prompt, prompt})
        {:ok, [Jason.encode!(went_on(ctx.question))], 5}
      end

      log = capture_log(fn -> assert Conductor.tend(ctx.parent, "sub_ticket_ended", "default", turn: turn, settings: @on) == :ok end)

      # The facts named what ended, the stage the ticket goes on to and the question to settle.
      assert_received {:prompt, prompt}
      assert prompt =~ ~s("ended_sub_tickets": [)
      assert prompt =~ ~s("resumes_in": "QA")
      assert prompt =~ ~s("filed_in": "QA")
      assert prompt =~ ctx.question.id

      # Nobody answers the question: it was settled with the reason, and holds the ticket no more.
      assert log =~ "Conductor settled question #{ctx.question.id}"
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []
      assert [%{payload: %{cause: "settled", reason: "MT-93 fixed the fault QA stopped on."}}] = events(ctx.issue_id, "question.withdrawn")
      assert Pauses.why({:ticket, "default", ctx.issue_id}) == []

      # The ticket went on to QA on the same pull request, never to Done.
      assert_received {:memory_tracker_state_update, _id, "QA"}
      refute_received {:memory_tracker_state_update, _id, "Done"}
      assert %{phase: "QA"} = RunStore.get_ticket_state(ctx.issue_id)
      assert SubIssueWait.pull_request(ctx.issue_id) == :unmerged

      # The next run reads why, and the blocker owes no second turn.
      assert Conductor.prompt_section(ctx.issue_id, settings: @on) =~ "MT-93 fixed the QA harness fault this ticket stopped on."
      refute Tree.blocker_ended?(%{ctx.parent | state: "QA"}, ["Done", "Canceled"], conductor: @on)
    end

    test "a settlement that misses its shape or names no open question is dropped, and the rest of the answer stands", ctx do
      settle = [%{"question_id" => "no-such-question", "reason" => "It was fixed."}, %{"reason" => "No id."}, "nope"]
      turn = fn _plan, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(went_on(ctx.question, %{"settle" => settle, "move" => nil}))], 5} end

      log = capture_log(fn -> assert Conductor.tend(ctx.parent, "sub_ticket_ended", "default", turn: turn, settings: @on) == :ok end)

      assert log =~ "Conductor's settlement of question no-such-question was dropped"
      assert log =~ "Conductor answer's `settle[2]` was dropped"
      assert [%{id: id}] = Questions.open({:ticket, "default", ctx.issue_id})
      assert id == ctx.question.id
      assert Answer.parse(Jason.encode!(%{"instructions" => "Go.", "settle" => "all"}), settle: true) |> elem(1) |> Map.get(:settle) == []
      assert {:ok, %{settle: []}} = Answer.parse(Jason.encode!(%{"instructions" => "Go.", "settle" => settle}))
    end

    test "the stage the wait names is QA's when QA stopped on the fault, else the phase the blocker was filed in", ctx do
      events = Facts.events(ctx.issue_id)
      filed = Enum.find(events, &(&1.type == "ticket.filed"))
      assert Tree.resume_stage(filed, events) == "QA"

      # Filed in Rework after QA failed: the rework hand-off names QA.
      assert Tree.resume_stage(%{filed | phase: "Rework"}, events) == "QA"
      # Filed after a review's verdict, or with no verdict at all: the phase it was filed in.
      {:ok, review} = TicketEvents.record("default", ctx.issue_id, "verdict.recorded", %{kind: "code_review", outcome: "rework"}, phase: "Code Review")
      later = %{filed | id: "zzzz", phase: "Rework"}
      assert Tree.resume_stage(later, Facts.events(ctx.issue_id) ++ [later]) == "Rework"
      assert Tree.resume_stage(%{filed | phase: "In Progress"}, [filed]) == "In Progress"
      assert review.type == "verdict.recorded"

      # A sub-ticket that is no blocker names neither.
      other = %{ctx.parent | sub_issues: [@blocker, %{id: "o1", identifier: "MT-94", state: "Canceled"}]}
      assert [%{identifier: "MT-93", blocked: true, resumes_in: "QA"}, %{identifier: "MT-94", blocked: false} = plain] = Tree.ended(other, ["Done", "Canceled"])
      refute Map.has_key?(plain, :resumes_in)
      assert Tree.ended(nil, ["Done"]) == []
    end
  end

  describe "recalibration, when a sub-ticket ended and others are open" do
    setup ctx do
      subs = [
        %{id: "c1", identifier: "MT-1", state: "Done"},
        %{id: "c2", identifier: "MT-2", state: "In Progress"},
        %{id: "c3", identifier: "MT-3", state: "Todo"}
      ]

      entries = [
        %{key: "s1", title: "The API", ask: "Add the filter.", after: [], identifier: "MT-1"},
        %{key: "s2", title: "The list", ask: "Read the filter.", after: ["s1"], identifier: "MT-2"},
        %{key: "s3", title: "The export", ask: "Export it.", after: [], identifier: "MT-3"}
      ]

      parent = waiting!(ctx, subs, entries)
      test = self()

      cancel = fn identifier, note, by ->
        send(test, {:cancelled, identifier, note, by})
        {:ok, %{}}
      end

      stop = fn identifier ->
        send(test, {:stopped, identifier})
        {:ok, %{stopped: true}}
      end

      %{parent: parent, opts: [settings: @on, cancel: cancel, stop: stop]}
    end

    defp recalibrate(ctx, operations, opts \\ []) do
      turn = fn _plan, _issue, _run_id, _prompt -> {:ok, [Jason.encode!(%{"tree" => operations, "update" => nil})], 5} end
      Conductor.tend(ctx.parent, "sub_ticket_ended", "default", [turn: turn] ++ Keyword.merge(ctx.opts, opts))
    end

    defp interventions(issue_id), do: for(%{type: "conductor.intervention", payload: payload} <- Facts.events(issue_id), do: payload)

    test "each operation is carried out, recorded on the sub-ticket it touched, and written on a new plan version", ctx do
      assert Tree.due(ctx.parent, @terminal, conductor: @on) == :sub_ticket_ended

      operations = [
        %{"op" => "cancel", "ticket" => "MT-3", "reason" => "The API exports already."},
        %{"op" => "rewrite", "ticket" => "MT-2", "ask" => "Read the renamed field.", "stop" => true, "reason" => "The field was renamed."},
        %{"op" => "stop", "ticket" => "MT-2", "reason" => "It builds on the old name."},
        %{"op" => "add", "title" => "The docs", "ask" => "Describe the filter.", "after" => ["MT-1"], "reason" => "Nobody holds the docs."}
      ]

      assert recalibrate(ctx, operations) == :ok

      by = ctx.issue.identifier
      assert_received {:cancelled, "MT-3", note, {:conductor, _run_id}}
      assert note == "The Conductor of #{by} cancelled this sub-ticket: The API exports already."
      assert_received {:stopped, "MT-2"}
      assert [_s1, _s2, %{key: "s4", identifier: docs}] = TicketPlan.current(ctx.issue_id).sub_tickets
      docs_id = id_of(docs)
      # Created in Todo with its dependency on MT-1 from the start.
      assert %{title: "The docs", phase: "Todo"} = RunStore.get_ticket_state(docs_id)
      assert [%{issue_id: "c1", kind: :done}] = depends_on(docs_id)

      assert [%{action: "canceled", reason: "The API exports already.", by: ^by, target: "MT-3"}] = interventions("c3")
      assert [%{action: "stopped", reason: "The field was renamed."}, %{action: "replanned", target: "MT-2"}] = interventions("c2")
      assert [%{action: "added", target: ^docs}] = interventions(docs_id)
      assert [%{source: "parent", from: ^by, text: "Read the renamed field."}] = TicketPlan.ask("c2")

      current = TicketPlan.current(ctx.issue_id)
      assert %{version: 2, by: "recalibration", shape: "split"} = current
      assert current.reason == "Recalibration: The API exports already. The field was renamed. It builds on the old name. Nobody holds the docs."

      assert [
               %{key: "s1", identifier: "MT-1"},
               %{key: "s2", identifier: "MT-2", ask: "Read the renamed field."},
               %{key: "s4", identifier: ^docs, after: ["s1"], title: "The docs"}
             ] = current.sub_tickets

      # The turn was owed once for the sub-ticket that ended, and no round of the final check was made.
      assert ["Sub-ticket MT-1 ended: Done."] = status_notes(ctx.issue_id)
      assert Tree.due(ctx.parent, @terminal, conductor: @on) == nil
      assert Tree.rounds(Facts.events(ctx.issue_id)) == 0
    end

    test "an operation that can't be carried out is logged and left out, and nothing is written for none", ctx do
      refused = [
        %{"op" => "cancel", "ticket" => "MT-1", "reason" => "It is done."},
        %{"op" => "cancel", "ticket" => "MT-404", "reason" => "Not ours."},
        %{"op" => "cancel", "ticket" => "MT-3", "reason" => "The move fails."},
        %{"op" => "stop", "ticket" => "MT-2", "reason" => "No run works on it."},
        %{"op" => "rewrite", "ticket" => "MT-2", "ask" => "Something else.", "stop" => true, "reason" => "Its run can't be stopped."}
      ]

      cancel = fn _identifier, _note, _by -> {:error, :pr_close_failed} end
      opts = [cancel: cancel, stop: fn _identifier -> {:ok, %{stopped: false}} end]
      log = capture_log(fn -> assert recalibrate(ctx, refused, opts) == :ok end)

      assert log =~ "The Conductor's cancel was not carried out"
      assert log =~ "on=MT-1: MT-1 already ended (Done)"
      assert log =~ "on=MT-404: MT-404 is not a sub-ticket of this ticket"
      assert log =~ "on=MT-3: pr close failed"
      assert log =~ "on=MT-2: its run was not stopped (no run works on it)"

      down = Keyword.put(opts, :stop, fn _identifier -> :unavailable end)
      assert capture_log(fn -> recalibrate(ctx, Enum.slice(refused, 3, 1), down) end) =~ "its run was not stopped (the Symphony service it called was not running)"
      assert TicketPlan.current(ctx.issue_id).version == 1
      assert interventions("c2") == []
      assert TicketPlan.ask("c2") == []

      assert recalibrate(ctx, []) == :ok
      assert TicketPlan.current(ctx.issue_id).version == 1
    end

    test "a rewrite with no stop leaves the run going, and an ask that can't be recorded is left out", ctx do
      rewrite = %{op: "rewrite", ticket: "MT-3", ask: "Export as CSV.", stop: false, reason: "CSV was asked."}
      tree_ctx = %{junction: "sub_ticket_ended", issue: ctx.parent, repo_key: "default", run_id: "run-1", conductor: @on}

      test = self()
      recalibrate = fn issue_id, ask -> send(test, {:recalibrate, issue_id, ask.type, ask.payload.text}) end

      assert Tree.apply(%{done: false, tree: [rewrite]}, tree_ctx, Keyword.put(ctx.opts, :recalibrate, recalibrate)) == :ok
      refute_received {:stopped, _identifier}
      # The sub-ticket writes its plan again for the new ask, in a turn of its own.
      assert_received {:recalibrate, "c3", "ask.recorded", "Export as CSV."}
      # A sub-ticket Symphony keeps no record of is written under its parent's repo.
      assert [%{text: "Export as CSV.", source: "parent"}] = TicketPlan.ask("c3")
      assert [%{action: "replanned"}] = interventions("c3")
      assert %{version: 2, reason: "Recalibration: CSV was asked."} = TicketPlan.current(ctx.issue_id)

      long = %{rewrite | ask: String.duplicate("x", 100_001)}
      log = capture_log(fn -> assert Tree.apply(%{done: false, tree: [long]}, tree_ctx, ctx.opts) == :ok end)
      assert log =~ "The Conductor's rewrite was not carried out"
      assert TicketPlan.current(ctx.issue_id).version == 2

      # Under a repo Symphony can't read, no state counts as ended.
      stop = %{op: "stop", ticket: "MT-1", reason: "Stop it."}
      capture_log(fn -> assert Tree.apply(%{done: false, tree: [stop]}, %{tree_ctx | repo_key: "no-such-repo"}, ctx.opts) == :ok end)
      assert_received {:stopped, "MT-1"}
    end
  end

  describe "split_plan/2" do
    defp split_answer(plan, tree \\ []), do: %{plan: plan, tree: tree}
    defp new_part(title, extra \\ %{}), do: Map.merge(%{op: "add", title: title, ask: "Build #{title}.", after: [], reason: "One part."}, extra)

    test "takes the sub-tickets the plan lists and the ones the tree adds, each in its place", ctx do
      adds = [new_part("The list", %{key: "list", after: ["base"], repo: "web"}), new_part("The engine", %{before: "list"}), new_part("The docs")]
      listed = [%{key: "base", title: "The base", ask: "Build it."}]
      answer = split_answer(%{shape: "split", sub_tickets: listed}, adds)
      assert {:ok, %{tree: [], plan: plan}} = Tree.split_plan(answer, ctx.issue_id)

      assert plan.sub_tickets == [
               %{key: "base", title: "The base", ask: "Build it."},
               %{key: "s3", title: "The engine", ask: "Build The engine.", after: []},
               %{key: "list", title: "The list", ask: "Build The list.", after: ["base"], repo: "web"},
               %{key: "s4", title: "The docs", ask: "Build The docs.", after: []}
             ]
    end

    test "of a split not carried out yet, keeps the sub-tickets an answer adds nothing to, and takes the answer's in place of them otherwise", ctx do
      [first, second] = two()
      write!(ctx)
      refute Tree.split_made?(ctx.issue_id)

      split = fn tree ->
        answer = split_answer(%{shape: "split"}, tree)
        assert {:ok, %{tree: [], plan: %{sub_tickets: listed}}} = Tree.split_plan(answer, ctx.issue_id)
        listed
      end

      assert split.([]) == [first, second]

      # One under the same key is that one written again; one the answer leaves out is dropped.
      again = [new_part("The API", %{key: "s1"}), new_part("The view", %{key: "s2", after: ["s1"]})]
      assert [%{key: "s1", title: "The API", ask: "Build The API."}, %{key: "s2", title: "The view", after: ["s1"]}] = split.(again)
      assert [%{key: "signin", title: "The API"}] = split.([new_part("The API", %{key: "signin"})])

      # A `rewrite` or a `cancel` names one by its key; a new one takes a key none of them has.
      rewrite = %{op: "rewrite", ticket: "s2", ask: "Read it anew.", stop: false, reason: "Changed."}
      assert split.([rewrite]) == [first, %{second | ask: "Read it anew."}]
      assert split.([%{op: "cancel", ticket: "s2", reason: "Not needed."}]) == [first]
      assert [%{key: "s2", ask: "Read it anew."}, %{key: "s3", title: "The docs"}] = split.([rewrite, new_part("The docs")])

      # A list is the split too, whatever keys it gives.
      listed = [%{key: "s1", title: "The API", ask: "Build it."}, %{title: "The docs", ask: "Describe it."}]
      answer = split_answer(%{shape: "split", sub_tickets: listed})
      assert {:ok, %{plan: %{sub_tickets: entries}}} = Tree.split_plan(answer, ctx.issue_id)
      assert [%{key: "s1", title: "The API"}, %{key: "s2", title: "The docs"}] = entries
    end

    test "leaves an answer that splits nothing as it is, and refuses a single plan that lists sub-tickets", ctx do
      for answer <- [split_answer(nil), split_answer(%{shape: "single"}, [new_part("The docs")])],
          do: assert(Tree.split_plan(answer, ctx.issue_id) == {:ok, answer})

      assert {:error, "`plan.shape` is `single`" <> _} = Tree.split_plan(split_answer(%{shape: "single", sub_tickets: [%{key: "s1"}]}), ctx.issue_id)
      assert Tree.split_made?(ctx.issue_id)
    end

    test "says what is wrong with a split that can't be made", ctx do
      split = fn plan, tree -> Tree.split_plan(split_answer(Map.put(plan, :shape, "split"), tree), ctx.issue_id) end
      assert {:error, "`plan.shape` is `split`, but the answer creates no sub-ticket: give an `add`" <> _} = split.(%{}, [])

      assert {:error, "the ticket has no sub-tickets, so MT-8, MT-9 can't be changed or kept" <> _} =
               split.(%{sub_tickets: [%{key: "s1", identifier: "MT-8"}]}, [%{op: "stop", ticket: "MT-9", reason: "Stop."}])

      merged!(ctx.issue_id, "open")
      assert {:error, "the ticket has a pull request, so it can't be split" <> _} = split.(%{}, [new_part("The docs")])
    end
  end

  describe "one form on every turn on a ticket with sub-tickets (TP-1621)" do
    @form "../../../priv/conductor/sub_tickets_form.md" |> Path.expand(__DIR__) |> File.read!() |> String.replace("{{plan_rule}}", Facts.plan_rule())

    setup ctx do
      subs = [
        %{id: "c1", identifier: "MT-1", state: "Done"},
        %{id: "c2", identifier: "MT-2", state: "In Progress"},
        %{id: "c3", identifier: "MT-3", state: "Todo"},
        %{id: "c4", identifier: "MT-4", state: "Todo"}
      ]

      entries = [
        %{key: "s1", title: "The API", ask: "Add the filter.", after: [], identifier: "MT-1"},
        %{key: "s2", title: "The list", ask: "Read the filter.", after: [], identifier: "MT-2"},
        %{key: "s3", title: "The export", ask: "Export it.", after: [], identifier: "MT-3"},
        %{key: "s4", title: "The docs", ask: "Describe it.", after: [], identifier: "MT-4"}
      ]

      parent = waiting!(ctx, subs, entries)

      for %{id: id, identifier: identifier} <- tl(subs) do
        :ok = RunStore.update_ticket_state(id, %{title: identifier})

        ask = "The first ask of #{identifier}."
        {:ok, _ask} = TicketPlan.record_ask("default", id, ask, source: "parent", from: ctx.issue.identifier)
      end

      test = self()
      stop = fn identifier -> send(test, {:stopped, identifier}) && {:ok, %{stopped: true}} end
      cancel = fn identifier, _note, _by -> send(test, {:cancelled, identifier}) && {:ok, %{}} end
      recalibrate = fn issue_id, ask -> send(test, {:recalibrate, issue_id, ask.payload.text}) end

      # The Director's queue move, but for a move to the top, which it refuses as it would for a dependency.
      reorder = fn identifier, target ->
        send(test, {:reordered, identifier, target})
        if target == :top, do: {:error, {:conflict, "#{identifier} depends on MT-2 and must stay below it."}}, else: {:ok, %{}}
      end

      %{parent: parent, opts: [settings: @on, stop: stop, cancel: cancel, recalibrate: recalibrate, reorder: reorder]}
    end

    defp facts_of(prompt), do: prompt |> String.split("carries that event's id):\n\n") |> List.last() |> Jason.decode!()
    defp intervened(issue_id), do: for(%{type: "conductor.intervention", payload: %{action: action}} <- Facts.events(issue_id), do: action)
    defp op(op, ticket, extra), do: Map.merge(%{"op" => op, "ticket" => ticket, "reason" => "#{op} #{ticket}."}, extra)

    defp plan_json(reason) do
      %{
        "reason" => reason,
        "shape" => "split",
        "layers" => ["api"],
        "summary" => "The API, then the list.",
        "text" => "Approach: the API first, then the list.",
        "checks" => [%{"id" => "c1", "kind" => "outcome", "statement" => "The list is filtered.", "type" => "test"}],
        "size" => %{"tokens" => 1, "runs" => 2}
      }
    end

    defp turn_answering(answer) do
      test = self()

      fn plan, _issue, _run_id, prompt ->
        send(test, {:turn, plan.junction, prompt})
        {:ok, [Jason.encode!(answer)], 5}
      end
    end

    defp junction_plan(ctx, junction),
      do: %{junction: junction, issue_id: ctx.issue_id, repo_key: "default", run_profile: Config.run(Config.settings_for_repo!("default"), :conductor), timeout_ms: 5_000}

    test "rewrite, reorder and depend are carried out on the open sub-tickets; one that can't be is said, and the next turn reads why", ctx do
      operations = [
        op("rewrite", "MT-2", %{"ask" => "Read the queue."}),
        op("reorder", "MT-4", %{"before" => "MT-3"}),
        op("depend", "MT-3", %{"after" => ["MT-2"]}),
        op("depend", "MT-4", %{"after" => ["MT-3"]}),
        op("depend", "MT-3", %{"after" => ["MT-4"]}),
        op("reorder", "MT-1", %{"to" => "first"}),
        op("depend", "MT-2", %{"after" => ["MT-2"]}),
        op("depend", "MT-2", %{"after" => ["MT-404"]}),
        op("reorder", "MT-3", %{"to" => "first"})
      ]

      log = capture_log(fn -> assert Conductor.tend(ctx.parent, "sub_ticket_ended", "default", [turn: turn_answering(%{"tree" => operations, "update" => nil})] ++ ctx.opts) == :ok end)
      assert log =~ "The Conductor's depend was not carried out"

      # A sub-ticket that already had an ask is asked for something else, and writes its plan again.
      assert [%{text: "The first ask of MT-2."}, %{text: "Read the queue.", source: "parent"}] = TicketPlan.ask("c2")
      assert_received {:recalibrate, "c2", "Read the queue."}
      # Each is put in its place through the queue move, and waits on what it was told to.
      assert_received {:reordered, "MT-4", {:before, "MT-3"}}
      assert_received {:reordered, "MT-3", :top}
      refute_received {:reordered, "MT-1", _target}
      assert [%{issue_id: "c2", kind: :done}] = depends_on("c3")
      assert [%{issue_id: "c3", kind: :done}] = depends_on("c4")
      assert depends_on("c2") == []
      assert intervened("c2") == ["replanned"]
      assert intervened("c3") == ["rewired"]
      assert intervened("c4") == ["reordered", "rewired"]
      assert intervened("c1") == []

      current = TicketPlan.current(ctx.issue_id)
      assert %{version: 2, by: "recalibration", reason: "Recalibration: rewrite MT-2. reorder MT-4. depend MT-3. depend MT-4."} = current

      assert [
               %{key: "s1", identifier: "MT-1"},
               %{key: "s2", identifier: "MT-2", ask: "Read the queue."},
               %{key: "s4", identifier: "MT-4", after: ["s3"]},
               %{key: "s3", identifier: "MT-3", after: ["s2"]}
             ] = current.sub_tickets

      # What was not carried out is said on the ticket and in the turn's reply, in plain words.
      not_done = [
        "its depend of MT-3 (waiting on MT-4 would make a cycle: MT-4 already waits on it)",
        "its reorder of MT-1 (MT-1 already ended (Done))",
        "its depend of MT-2 (MT-2 can't wait on itself)",
        "its depend of MT-2 (MT-404 is not a sub-ticket of this ticket)",
        "its reorder of MT-3 (MT-3 depends on MT-2 and must stay below it.)"
      ]

      notes = status_notes(ctx.issue_id)
      for why <- not_done, do: assert("Symphony did not carry out part of the Conductor's answer: #{why}." in notes)
      assert [%{payload: %{junction: "sub_ticket_ended", text: text}}] = events(ctx.issue_id, "conductor.update")
      assert text == "Symphony did not carry out: " <> Enum.join(not_done, "; ") <> "."

      # The next turn is given the exact reasons in its facts, and the one form in its prompt.
      assert_received {:turn, "sub_ticket_ended", _first}
      capture_log(fn -> Conductor.tend(ctx.parent, "sub_ticket_ended", "default", [turn: turn_answering(%{"tree" => [], "update" => nil})] ++ ctx.opts) end)
      assert_received {:turn, "sub_ticket_ended", prompt}
      assert prompt =~ @form
      reasons = Enum.map(facts_of(prompt)["earlier_tries"], & &1["reason"])
      assert Enum.any?(reasons, &(&1 =~ "MT-404 is not a sub-ticket of this ticket"))
      assert Enum.any?(reasons, &(&1 =~ "MT-3 depends on MT-2 and must stay below it."))
    end

    test "every other turn on such a ticket reads the same form: its tree is carried out and its plan is the next version", ctx do
      watch = %{run: %{run_id: "run-w", issue_id: ctx.issue_id}, trigger: "tokens", allow_stop: false, stop: fn _id -> :ok end}

      for {junction, plan} <- [
            {"after_coding", junction_plan(ctx, "after_coding")},
            {"before_merge", junction_plan(ctx, "before_merge")},
            {"during_run", Map.put(junction_plan(ctx, "during_run"), :watch, watch)}
          ] do
        # A plan with no reason of its own is recorded with Symphony's.
        written = if junction == "during_run", do: Map.delete(plan_json(nil), "reason"), else: plan_json("Written again at #{junction}.")
        answer = %{"instructions" => "Go on.", "update" => nil, "tree" => [op("stop", "MT-2", %{})], "plan" => written}
        assert Conductor.run(plan, ctx.parent, [turn: turn_answering(answer)] ++ ctx.opts) == :ok

        assert_received {:turn, ^junction, prompt}
        assert prompt =~ @form
        assert [_ | _] = facts_of(prompt)["sub_tickets"]
        assert_received {:stopped, "MT-2"}
        reason = if junction == "during_run", do: "The Conductor wrote the plan again at during_run.", else: "Written again at #{junction}."
        assert [%{reason: ^reason, shape: "split", sub_tickets: [_, _, _, _]}, %{reason: "Recalibration: stop MT-2."}] = Enum.take(TicketPlan.versions(ctx.issue_id), -2)
      end

      assert length(TicketPlan.versions(ctx.issue_id)) == 7
      assert intervened("c2") == ["stopped", "stopped", "stopped"]

      # A ticket whose sub-tickets are gone is told the form too: it has none to stop, which is said.
      subs!(ctx, [])
      assert Conductor.run(junction_plan(ctx, "after_coding"), ctx.parent, [turn: turn_answering(%{"instructions" => "Go on.", "tree" => [op("stop", "MT-2", %{})]})] ++ ctx.opts) == :ok
      assert_received {:turn, "after_coding", prompt}
      assert prompt =~ @form
      refute_received {:stopped, "MT-2"}
      assert length(TicketPlan.versions(ctx.issue_id)) == 7
    end

    test "the prompt of every turn on such a ticket states the form, in the same words, and so does a ticket's without them; Grooming's does not" do
      junctions = ~w(message child_message sub_ticket_ended final_check after_coding after_qa_fail after_qa_blocked after_rework after_run_failed before_merge during_run)
      family = %{sub_tickets: [%{identifier: "MT-2", state: "Todo"}]}

      for junction <- junctions do
        prompt = Conductor.prompt(junction, family, nil, nil)
        assert prompt =~ @form
        assert prompt |> String.split(@form) |> length() == 2
        refute prompt =~ "{{"
      end

      # A ticket is split on this form, so it is told before it has any sub-ticket (MA-21).
      for junction <- ~w(message after_coding during_run), do: assert(Conductor.prompt(junction, %{sub_tickets: []}, nil, nil) =~ @form)
      refute Conductor.prompt("grooming", family, nil, nil) =~ "Changing the sub-tickets"
      assert @form =~ ~s({"op": "reorder", "ticket": <identifier>, "before": <identifier>, "reason": ...})
      assert @form =~ ~s({"op": "depend", "ticket": <identifier>, "after": [<identifiers>], "reason": ...})
      assert @form =~ "It never lists the\nsub-tickets"
    end

    test "the answer drafted on TP-1597 is accepted and applied on the first try: a new plan, one added in front, three rewritten, one added at the end", ctx do
      # The message is longer than a note used to hold, and reaches the turn whole.
      ask = String.duplicate("A slot belongs to one ticket until it is done, and Home is the window to the queue. ", 64) |> String.slice(0, 5_296)
      assert String.length(ask) == 5_296
      {:ok, message} = SymphonyElixir.Messages.send_message("default", ctx.issue_id, ask)

      sub_tickets = [
        %{"key" => "engine", "title" => "Engine: the queue", "ask" => "Build the queue in the engine."},
        %{"identifier" => "MT-1"},
        %{"identifier" => "MT-2", "ask" => "Home reads the slots.", "after" => ["engine"]},
        %{"identifier" => "MT-3", "ask" => "Home pages the queue."},
        %{"identifier" => "MT-4", "ask" => "Drag and drop reorders the queue.", "title" => "The docs"},
        %{"title" => "Recently done", "ask" => "Home shows what was recently done.", "repo" => "default"}
      ]

      answer = %{
        "update" => "I reshaped the plan for the new design.\n\nNext: the engine sub-ticket goes first.",
        "ask" => true,
        "plan" => Map.put(plan_json("The person changed the design."), "sub_tickets", sub_tickets)
      }

      log = capture_log(fn -> assert Conductor.message(ctx.parent, message, "default", [turn: turn_answering(answer), running: fn _id -> nil end] ++ ctx.opts) == :ok end)
      refute log =~ "was not carried out"

      assert_received {:turn, "message", prompt}
      assert prompt =~ @form
      assert facts_of(prompt)["message"]["text"] == ask

      # One turn, answered: the reply hangs under the message and names nothing left undone.
      assert [%{payload: %{exit: "answered"}}] = events(ctx.issue_id, "run.ended")
      assert [%{parent: parent, payload: %{text: reply}}] = events(ctx.issue_id, "conductor.update")
      assert parent == message.id
      refute reply =~ "did not carry out"

      # The message is the new ask, word for word, and the plan its next version, sub-tickets kept.
      assert %{source: "message", text: ^ask} = List.last(TicketPlan.ask(ctx.issue_id))
      assert [_grooming, written, changed] = TicketPlan.versions(ctx.issue_id)
      assert %{reason: "The person changed the design.", shape: "split", sub_tickets: [_, _, _, _]} = written

      # The two new ones exist, and the three open ones carry their new asks.
      front = Enum.find(changed.sub_tickets, &(&1.title == "Engine: the queue")).identifier
      last = Enum.find(changed.sub_tickets, &(&1.title == "Recently done")).identifier
      {front_id, end_id} = {id_of(front), id_of(last)}
      for id <- [front_id, end_id], do: assert(%{phase: "Todo"} = TicketState.normalize(RunStore.get_ticket_state(id)))
      for {id, text} <- [{"c2", "Home reads the slots."}, {"c3", "Home pages the queue."}, {"c4", "Drag and drop reorders the queue."}], do: assert(%{text: ^text} = List.last(TicketPlan.ask(id)))
      assert TicketPlan.ask("c1") == []
      assert [%{issue_id: ^front_id}] = depends_on("c2")

      # They take the order the plan lists, through the queue move: each in front of the next.
      assert_received {:reordered, "MT-4", {:before, ^last}}
      assert_received {:reordered, "MT-3", {:before, "MT-4"}}
      assert_received {:reordered, "MT-2", {:before, "MT-3"}}
      assert_received {:reordered, ^front, {:before, "MT-2"}}
      assert Enum.map(changed.sub_tickets, & &1.identifier) == ["MT-1", front, "MT-2", "MT-3", "MT-4", last]
      assert %{by: "recalibration", reason: "Recalibration: " <> _reasons} = changed
      assert end_id != front_id
    end

    test "a plan entry for a new sub-ticket without a title is refused with what to write, and the retry reads why", ctx do
      {:ok, message} = SymphonyElixir.Messages.send_message("default", ctx.issue_id, "Add the export too.")
      bad = %{"update" => "Done.", "ask" => true, "plan" => Map.put(plan_json("More."), "sub_tickets", [%{"identifier" => "MT-2"}, %{"ask" => "Export it."}])}
      opts = [running: fn _id -> nil end] ++ ctx.opts

      capture_log(fn -> assert Conductor.message(ctx.parent, message, "default", [turn: turn_answering(bad)] ++ opts) == :ok end)
      assert [note] = for(text <- status_notes(ctx.issue_id), text =~ "could not answer", do: text)
      assert note =~ "Symphony refused its answer: `plan.sub_tickets[2]` names no `identifier`"
      assert TicketPlan.current(ctx.issue_id).version == 1

      good = %{"update" => "Done.", "ask" => true, "plan" => plan_json("More."), "tree" => [%{"op" => "add", "title" => "The export", "ask" => "Export it.", "reason" => "Asked."}]}
      # The refused answer went back twice in the same turn, with why; refused again, the try is counted.
      assert_received {:turn, "message", first}
      assert_received {:turn, "message", given_back}
      assert_received {:turn, "message", _given_back_again}
      assert String.starts_with?(given_back, first)
      assert given_back =~ "## Symphony refused your answer"
      assert given_back =~ "nothing of it was recorded or sent: `plan.sub_tickets[2]` names no `identifier`"

      assert Conductor.message(ctx.parent, message, "default", [turn: turn_answering(good)] ++ opts) == :ok
      assert_received {:turn, "message", prompt}
      assert [%{"reason" => reason}] = facts_of(prompt)["earlier_tries"]
      assert reason =~ "`plan.sub_tickets[2]` names no `identifier`, so it would be a new sub-ticket"
      assert [%{identifier: export}] = Enum.filter(TicketPlan.current(ctx.issue_id).sub_tickets, &(&1.title == "The export" and not String.starts_with?(&1.identifier, "MT-")))
      assert %{phase: "Todo", title: "The export"} = export |> id_of() |> RunStore.get_ticket_state() |> TicketState.normalize()
    end

    test "an added sub-ticket goes in front of the one it names, later operations name it by its key, and a place that can't be taken is said", ctx do
      subs = for(sub <- ctx.parent.sub_issues, do: sub) ++ [%{id: "c5", identifier: "MT-5", state: "Todo"}]
      sub!(ctx, List.last(subs), 5)
      :ok = RunStore.add_dependency("c2", "c3", :done)
      test = self()

      reorder = fn identifier, target ->
        send(test, {:reordered, identifier, target})
        # A move in front of a sub-ticket added in this answer (its identifier is Symphony's, not MT-n) fails.
        added? = match?({:before, _}, target) and not String.starts_with?(elem(target, 1), "MT-")
        if added?, do: {:error, :store_down}, else: {:ok, %{}}
      end

      operations = [
        %{op: "add", title: "The front", ask: "Build it first.", after: [], before: "MT-2", key: "front", reason: "It goes first."},
        %{op: "add", title: "The tail", ask: "Build it last.", after: ["front"], before: "MT-404", reason: "It goes last."},
        %{op: "reorder", ticket: "MT-4", before: "front", reason: "After the front."},
        %{op: "reorder", ticket: "MT-3", to: "first", reason: "It is needed first."},
        %{op: "reorder", ticket: "MT-2", to: "last", reason: "It can wait."},
        %{op: "reorder", ticket: "MT-5", to: "last", reason: "Not in the plan."},
        %{op: "depend", ticket: "MT-2", after: [], reason: "It waits on nothing now."}
      ]

      tree_ctx = %{junction: "sub_ticket_ended", issue: %{ctx.parent | sub_issues: subs}, repo_key: "default", run_id: "run-place", conductor: @on}
      log = capture_log(fn -> assert Tree.apply(%{done: false, tree: operations}, tree_ctx, Keyword.put(ctx.opts, :reorder, reorder)) == :ok end)
      assert log =~ "The Conductor's reorder was not carried out"

      # Both are on the record, in Todo: the front placed in front of MT-2 from the start, with no
      # queue move, and the tail, whose place can't be taken, at the end.
      plan = TicketPlan.current(ctx.issue_id)
      front = Enum.find(plan.sub_tickets, &(&1.title == "The front"))
      tail = Enum.find(plan.sub_tickets, &(&1.title == "The tail"))
      {front_id, tail_id} = {id_of(front.identifier), id_of(tail.identifier)}
      parent_identifier = ctx.parent.identifier
      front_record = TicketState.normalize(RunStore.get_ticket_state(front_id))
      assert %{phase: "Todo", parent: %{identifier: ^parent_identifier}} = front_record
      assert %{phase: "Todo"} = tail_id |> RunStore.get_ticket_state() |> TicketState.normalize()
      refute_received {:reordered, _front, {:before, "MT-2"}}
      assert_received {:reordered, "MT-4", {:before, before}}
      assert before == front.identifier
      assert_received {:reordered, "MT-3", :top}
      assert_received {:reordered, "MT-2", :end}
      assert_received {:reordered, "MT-5", :end}

      # The tail waits on the front, by the key the answer gave it; MT-2 waits on nothing now.
      assert [%{issue_id: ^front_id}] = depends_on(tail_id)
      assert tail.after == [front.key]
      assert depends_on("c2") == []
      assert Enum.map(plan.sub_tickets, & &1.identifier) == ["MT-3", "MT-1", front.identifier, "MT-4", tail.identifier, "MT-2"]

      assert Tree.not_done(ctx.issue_id, "run-place") == [
               "the place of #{tail.identifier} in front of MT-404 (MT-404 is not a sub-ticket of this ticket)",
               "its reorder of MT-4 (store down)"
             ]

      assert intervened("c5") == ["reordered"]
    end

    test "a turn refused at a junction other than a message's is said, and its retry reads why", ctx do
      malformed = %{"tree" => [], "update" => nil, "move" => "QA"}
      capture_log(fn -> Conductor.tend(ctx.parent, "sub_ticket_ended", "default", [turn: turn_answering(malformed)] ++ ctx.opts) end)
      assert Enum.any?(status_notes(ctx.issue_id), &(&1 =~ "Symphony used nothing of the Conductor's turn at sub_ticket_ended: Symphony refused its answer: `move` must be null"))

      capture_log(fn -> Conductor.tend(ctx.parent, "sub_ticket_ended", "default", [turn: turn_answering(%{"tree" => [], "update" => nil})] ++ ctx.opts) end)
      assert_received {:turn, "sub_ticket_ended", _first}
      assert_received {:turn, "sub_ticket_ended", _given_back}
      assert_received {:turn, "sub_ticket_ended", _given_back_again}
      assert_received {:turn, "sub_ticket_ended", prompt}
      assert [%{"reason" => reason}] = facts_of(prompt)["earlier_tries"]
      assert reason =~ "`move` must be null"
    end

    test "the final check carries out its other operations too, and that check concluded", ctx do
      rewrite = op("rewrite", "MT-3", %{"ask" => "Export as CSV."})
      assert Conductor.tend(ctx.parent, "final_check", "default", [turn: turn_answering(%{"done" => false, "tree" => [rewrite], "update" => "I asked MT-3 for CSV."})] ++ ctx.opts) == :ok

      assert %{text: "Export as CSV."} = List.last(TicketPlan.ask("c3"))
      assert %{version: 2, reason: "Recalibration: rewrite MT-3."} = TicketPlan.current(ctx.issue_id)
      assert Tree.rounds(Facts.events(ctx.issue_id)) == 0
      refute Enum.any?(status_notes(ctx.issue_id), &(&1 =~ "The final check did not finish"))
      assert Questions.open({:ticket, "default", ctx.issue_id}) == []
    end

    test "a sub-ticket given under the key of a filed one changes that one, and never becomes a second ticket", ctx do
      tree = fn operations -> Tree.intent(%{tree: operations, plan: nil}, ctx.issue_id) end
      add = &Map.merge(%{op: "add", title: "The list", ask: "Read the queue.", after: [], key: "s2", reason: "Changed."}, &1)
      rewrite = %{op: "rewrite", ticket: "MT-2", ask: "Read the queue.", stop: false, reason: "Changed."}

      assert {:ok, %{tree: [^rewrite]}} = tree.([add.(%{})])
      assert {:ok, %{tree: [^rewrite, depend, reorder]}} = tree.([add.(%{after: ["s3"], before: "MT-4"})])
      assert depend == %{op: "depend", ticket: "MT-2", after: ["MT-3"], reason: "Changed."}
      assert reorder == %{op: "reorder", ticket: "MT-2", before: "MT-4", reason: "Changed."}
      # With the ask it has, it stays as it is.
      assert {:ok, %{tree: []}} = tree.([add.(%{ask: "The first ask of MT-2."})])
      # So it does once a person's message on it became part of its ask, which is no new ask of its parent's.
      {:ok, _ask} =
        TicketPlan.record_ask("default", RunStore.list_all_ticket_states() |> Enum.find(&(&1.issue_identifier == "MT-2")) |> Map.fetch!(:issue_id), "And by date.", source: "message", from: "m1")

      assert {:ok, %{tree: []}} = tree.([add.(%{ask: "The first ask of MT-2."})])
      # One of a key the plan does not have is a new one.
      docs = add.(%{key: "docs"})
      assert {:ok, %{tree: [^docs]}} = tree.([docs])

      # MT-1 is Done: it can't change, and the Conductor is told what to write instead.
      assert {:error, why} = tree.([add.(%{key: "s1"})])
      assert why == "`s1` is the key of MT-1, which can't change any more: give a new sub-ticket a `key` no sub-ticket of the plan has"

      assert tree.([docs, docs]) == {:error, "the answer gives the sub-ticket `docs` twice: give it once"}

      # The plan's list reads the same; an entry that gives no key stands for no filed one, whatever its place.
      listed = [%{title: "The docs", ask: "Describe it."}, %{key: "s2", title: "The list", ask: "Read the queue."}]
      assert {:ok, %{tree: tree}} = Tree.intent(%{tree: [], plan: %{reason: "Changed.", sub_tickets: listed}}, ctx.issue_id)
      assert [%{op: "add", key: "new1", title: "The docs"}, ^rewrite, %{op: "reorder", ticket: "new1", before: "MT-2"}] = tree
    end

    test "of a split that stopped half way, an answer's sub-tickets take the place of the ones not filed yet", ctx do
      # MT-2 is filed; s3 and s4 are not.
      write = fn ->
        entries = [
          %{key: "s2", title: "The list", ask: "Read the filter.", after: [], identifier: "MT-2"},
          %{key: "s3", title: "The export", ask: "Export it.", after: ["s2"]},
          %{key: "s4", title: "The docs", ask: "Describe it.", after: ["s3"]}
        ]

        {:ok, _event} = TicketPlan.write("default", ctx.issue_id, Map.merge(plan(entries), %{reason: "Sub-tickets created", by: "grooming"}))
      end

      tree_ctx = %{junction: "message", issue: ctx.parent, repo_key: "default", run_id: "run-1", conductor: @on}
      carry = fn tree, opts -> assert Tree.apply(%{done: false, tree: tree}, tree_ctx, Keyword.merge(ctx.opts ++ @later, opts)) == :ok end
      now = fn -> TicketPlan.current(ctx.issue_id).sub_tickets end
      add = %{op: "add", title: "The CSV export", ask: "Export it as CSV.", after: ["s2"], key: "s3", reason: "CSV was asked."}
      count = length(sub_tickets(ctx))

      # A change to a filed one leaves the others as they are.
      write.()
      carry.([%{op: "stop", ticket: "s2", reason: "Stop it."}], [])
      assert_received {:stopped, "MT-2"}
      assert [%{identifier: "MT-2"}, %{key: "s3", ask: "Export it."}, %{key: "s4"}] = now.()

      # A rewrite or a cancel of one not filed changes the plan and files nothing.
      carry.([%{op: "rewrite", ticket: "s4", ask: "Describe the CSV.", stop: false, reason: "CSV."}, %{op: "cancel", ticket: "s3", reason: "Not needed."}], [])
      assert [%{identifier: "MT-2"}, %{key: "s4", ask: "Describe the CSV.", after: []} = docs] = now.()
      refute Map.has_key?(docs, :identifier)
      assert length(sub_tickets(ctx)) == count

      # One that can't be created now is still the one the next split creates.
      write.()
      capture_log(fn -> carry.([Map.put(add, :repo, "nowhere")], []) end)
      assert [%{identifier: "MT-2"}, %{key: "s3", title: "The CSV export", ask: "Export it as CSV.", after: ["s2"]} = export] = now.()
      refute Map.has_key?(export, :identifier)
      assert TicketPlan.current(ctx.issue_id).reason == "Recalibration: the sub-tickets not created yet were written again."
      assert length(sub_tickets(ctx)) == count

      # Created, it keeps its key and place, and the one the answer left out is dropped.
      write.()
      carry.([add], [])
      assert [%{identifier: "MT-2"}, %{key: "s3", title: "The CSV export", identifier: export, after: ["s2"]}] = now.()
      assert [%{text: "Export it as CSV."}] = TicketPlan.ask(id_of(export))
      assert [%{issue_id: "c2"}] = depends_on(id_of(export))
      assert length(sub_tickets(ctx)) == count + 1
      assert Tree.split_made?(ctx.issue_id)
    end

    test "a sub-ticket a split filed and stopped before the plan took it is known as filed", ctx do
      {:ok, _event} = TicketPlan.write("default", ctx.issue_id, Map.merge(plan(two()), %{reason: "Grooming", by: "grooming"}))
      {:ok, %{identifier: filed}} = Tree.create("default", ctx.issue, hd(two()), @later)

      add = %{op: "add", title: "The API", ask: "Add another filter.", after: [], key: "s1", reason: "Changed."}
      assert {:ok, %{tree: [%{op: "rewrite", ticket: ^filed, ask: "Add another filter."}]}} = Tree.intent(%{tree: [add], plan: nil}, ctx.issue_id)
    end

    test "a cancelled sub-ticket leaves the plan with nothing that waits after it", ctx do
      entries = [
        %{key: "s2", title: "The list", ask: "a", after: [], identifier: "MT-2"},
        %{key: "s3", title: "The export", ask: "b", after: ["s2"], identifier: "MT-3"}
      ]

      {:ok, _event} = TicketPlan.write("default", ctx.issue_id, Map.merge(plan(entries), %{reason: "Sub-tickets created", by: "grooming"}))
      tree_ctx = %{junction: "message", issue: ctx.parent, repo_key: "default", run_id: "run-1", conductor: @on}
      cancel = %{op: "cancel", ticket: "MT-2", reason: "Not needed."}
      assert Tree.apply(%{done: false, tree: [cancel]}, tree_ctx, ctx.opts) == :ok
      assert_received {:cancelled, "MT-2"}
      assert [%{key: "s3", identifier: "MT-3", after: []}] = TicketPlan.current(ctx.issue_id).sub_tickets
    end

    test "a plan whose list says nothing new adds no operation, and an answer without a plan is left as it is", ctx do
      sub_tickets = [
        %{key: "s1", identifier: "MT-2", ask: "The first ask of MT-2.", after: []},
        %{key: "s2", identifier: "MT-1", after: ["MT-2"]}
      ]

      answer = %{tree: [], plan: %{reason: "Same.", sub_tickets: sub_tickets}}
      assert {:ok, %{tree: [], plan: plan}} = Tree.intent(answer, ctx.issue_id)
      refute Map.has_key?(plan, :sub_tickets)
      assert Tree.intent(%{tree: [], plan: %{reason: "Same."}}, ctx.issue_id) == {:ok, %{tree: [], plan: %{reason: "Same."}}}
      assert Tree.intent(%{tree: [], plan: nil}, ctx.issue_id) == {:ok, %{tree: [], plan: nil}}
      assert Tree.family?(ctx.issue_id)
      refute Tree.family?("no-such-ticket")

      # An unknown sub-ticket's new ask is still asked for, so that it is said as not carried out.
      {:ok, unknown} = Tree.intent(%{tree: [], plan: %{sub_tickets: [%{key: "s1", identifier: "MT-404", ask: "x", after: []}]}}, ctx.issue_id)
      assert [%{op: "rewrite", ticket: "MT-404", reason: "The plan's sub-tickets say so."}] = unknown.tree
    end
  end
end
