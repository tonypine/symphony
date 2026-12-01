defmodule SymphonyElixir.TicketRecordTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{RunStore, TicketRecord, TicketState}

  defmodule FailingStore do
    def get_ticket_state(_issue_id), do: {:error, :store_down}
    def list_all_ticket_states, do: {:error, :store_down}
  end

  defmodule ListFailingStore do
    def get_ticket_state(_issue_id), do: nil
    def list_all_ticket_states, do: {:error, :store_down}
  end

  defp record!(issue_id, identifier, attrs \\ %{}) do
    attrs = Map.merge(%{issue_identifier: identifier, title: identifier, phase: "In Progress"}, attrs)
    :ok = RunStore.put_ticket_state(TicketState.new("default", issue_id, attrs))
  end

  test "reads a ticket by its id or its identifier from its record" do
    record!("rec-1", "TP-901", %{phase: "Done"})

    assert {:ok, %Issue{id: "rec-1", identifier: "TP-901", state: "Done", repo_key: "default"}} = TicketRecord.fetch("rec-1")
    assert {:ok, %Issue{id: "rec-1", state: "Done"}} = TicketRecord.fetch("TP-901")
  end

  test "a ticket with no record, or one Linear removed or no longer finds, is not found" do
    record!("rec-removed", "TP-902", %{removed_at: DateTime.utc_now()})
    record!("rec-gone", "TP-903", %{not_found_at: DateTime.utc_now()})

    for key <- ["rec-none", "TP-999", "rec-removed", "TP-902", "rec-gone", "TP-903"] do
      assert {:error, reason} = TicketRecord.fetch(key)
      assert TicketRecord.not_found?(reason)
    end

    refute TicketRecord.not_found?(:store_down)
  end

  test "reads several tickets by id, in order, leaving out those with no record" do
    record!("rec-a", "TP-911")
    record!("rec-b", "TP-912", %{phase: "Todo"})

    assert {:ok, [%Issue{id: "rec-b", state: "Todo"}, %Issue{id: "rec-a"}]} =
             TicketRecord.fetch_many(["rec-b", "rec-none", "rec-a"])

    assert {:ok, []} = TicketRecord.fetch_many([])
  end

  test "returns the store's error when the records can't be read" do
    assert {:error, :store_down} = TicketRecord.fetch("rec-1", store: FailingStore)
    assert {:error, :store_down} = TicketRecord.fetch("TP-901", store: ListFailingStore)
    assert {:error, :store_down} = TicketRecord.fetch_many(["rec-1"], store: FailingStore)
  end
end
