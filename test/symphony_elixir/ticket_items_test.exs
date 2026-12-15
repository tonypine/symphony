defmodule SymphonyElixir.TicketItemsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{TicketEvents, TicketItems}

  @repo_key "default"

  setup do
    issue_id = "issue-items-#{System.unique_integer([:positive])}"
    on_exit(fn -> RunStore.delete_ticket_state(issue_id) end)
    %{issue_id: issue_id}
  end

  defp answer!(issue_id, item_id, run_kind) do
    payload = %{item_id: item_id, answer: "Read it.", evidence: "lib/a.ex:3"}
    {:ok, event} = TicketEvents.record(@repo_key, issue_id, "item.answered", payload, actor: {:agent, "run-#{run_kind}", run_kind}, run_id: "run-#{run_kind}")
    event
  end

  test "records items with the next free id, the junction that asked, once per id", %{issue_id: issue_id} do
    assert {:ok, [first, second]} =
             TicketItems.record(@repo_key, issue_id, [%{run_kind: "code_review", text: "Read the mapping."}, %{run_kind: "qa", text: "Walk the empty list."}], "after_coding", run_id: "c1")

    assert %{item_id: "i1", run_kind: "code_review", junction: "after_coding"} = first.payload
    assert second.payload.item_id == "i2"

    assert {:ok, [third]} = TicketItems.record(@repo_key, issue_id, [%{run_kind: "rework", text: "Keep the old column."}], nil)
    assert third.payload == %{item_id: "i3", run_kind: "rework", text: "Keep the old column."}

    assert [%{id: "i1", state: :open, answered: nil, event_id: id}, %{id: "i2"}, %{id: "i3", junction: nil}] = TicketItems.list(issue_id)
    assert id == first.id
  end

  test "a run's turn that records its items again records nothing new, and its items keep their ids", %{issue_id: issue_id} do
    items = [%{run_kind: "code_review", text: "Read the mapping."}, %{run_kind: "qa", text: "Walk the empty list."}]
    assert {:ok, [first, second]} = TicketItems.record(@repo_key, issue_id, items, "after_coding", run_id: "c1")

    # The retry of the same turn finds its items.
    assert {:ok, [again_first, again_second]} = TicketItems.record(@repo_key, issue_id, items, "after_coding", run_id: "c1")
    assert {again_first.id, again_second.id} == {first.id, second.id}

    # Another run's items take the next ids.
    assert {:ok, [other]} = TicketItems.record(@repo_key, issue_id, [hd(items)], "after_coding", run_id: "c2")
    assert other.payload.item_id == "i3"
    assert Enum.map(TicketItems.list(issue_id), & &1.id) == ~w(i1 i2 i3)
  end

  test "two turns recording at once never take the same id", %{issue_id: issue_id} do
    record = fn run_id ->
      Task.async(fn -> TicketItems.record(@repo_key, issue_id, [%{run_kind: "qa", text: "Walk #{run_id}."}, %{run_kind: "qa", text: "Again #{run_id}."}], "after_coding", run_id: run_id) end)
    end

    results = ~w(t1 t2 t3 t4) |> Enum.map(record) |> Task.await_many(30_000)
    assert Enum.all?(results, &match?({:ok, [_first, _second]}, &1))

    ids = Enum.map(TicketItems.list(issue_id), & &1.id)
    assert Enum.sort(ids) == Enum.sort(Enum.uniq(ids))
    assert length(ids) == 8
  end

  test "an item is open until a run of its kind answers it, and the first answer counts", %{issue_id: issue_id} do
    {:ok, _events} = TicketItems.record(@repo_key, issue_id, [%{run_kind: "code_review", text: "A."}, %{run_kind: "qa", text: "B."}], "after_coding")

    assert TicketItems.open_ids(issue_id, "code_review") == ["i1"]
    assert TicketItems.open_ids(issue_id, :qa) == ["i2"]
    assert TicketItems.open_ids(nil, "qa") == []
    assert TicketItems.answerable(issue_id, "i1", :code_review) == :ok

    answer = answer!(issue_id, "i1", "code_review")
    _later = answer!(issue_id, "i1", "code_review")

    assert TicketItems.open_ids(issue_id, "code_review") == []
    assert [%{id: "i1", state: :answered, answered: answered}] = TicketItems.for_run_kind(issue_id, "code_review")
    assert %{answer: "Read it.", evidence: "lib/a.ex:3", event_id: event_id, run_id: "run-code_review"} = answered
    assert event_id == answer.id

    events = RunStore.list_ticket_events(issue_id, [])
    assert TicketItems.answerable(events, "i1", "code_review") == {:error, {:already_answered, answer.id}}
    assert TicketItems.answerable(events, "i2", "code_review") == {:error, {:not_for_run_kind, "qa"}}
    assert TicketItems.answerable(events, "i9", "qa") == {:error, :unknown_item}
  end

  test "a refused record stops at the item it could not write", %{issue_id: issue_id} do
    assert {:error, _reason} = TicketItems.record(@repo_key, issue_id, [%{run_kind: "landing", text: "Not a run kind an item is for."}], "after_coding")
    assert TicketItems.list(issue_id) == []
    assert TicketItems.run_kinds() == ~w(implementation rework code_review qa)
  end
end
