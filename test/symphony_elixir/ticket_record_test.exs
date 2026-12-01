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

  describe "external references" do
    @linear_ref %{system: "linear", id: "lin-uuid-7", key: "LIN-7", url: "https://linear.app/acme/issue/LIN-7"}
    @jira_ref %{system: "jira", id: "10007", key: "JIRA-7", url: "https://jira.example/browse/JIRA-7"}

    test "a record with none, one or several references is stored and read back unchanged" do
      for {id, references} <- [{"ref-none", []}, {"ref-one", [@linear_ref]}, {"ref-two", [@linear_ref, @jira_ref]}] do
        record!(id, "QA-#{id}", %{references: references})
        assert TicketState.normalize(RunStore.get_ticket_state(id)).references == references
      end
    end

    test "a record stored before this change reads back with its linear reference, id and identifier" do
      record!("lin-old", "TP-1722", %{url: "https://linear.app/t/issue/TP-1722"})

      assert %{issue_id: "lin-old", issue_identifier: "TP-1722", references: [reference]} =
               TicketState.normalize(RunStore.get_ticket_state("lin-old"))

      assert reference == %{system: "linear", id: "lin-old", key: "TP-1722", url: "https://linear.app/t/issue/TP-1722"}
    end

    test "a ticket is found by an external key, and its own identifier wins over another's external key" do
      record!("sym-104", "QA-104", %{references: [@linear_ref]})
      record!("sym-105", "QA-105", %{references: [%{@jira_ref | key: "QA-106"}]})
      record!("sym-106", "QA-106")

      assert {:ok, %Issue{id: "sym-104", identifier: "QA-104"}} = TicketRecord.fetch("LIN-7")
      assert {:ok, %Issue{id: "sym-106"}} = TicketRecord.fetch("QA-106")
      assert {:error, :ticket_record_not_found} = TicketRecord.fetch("LIN-8")

      assert TicketRecord.canonical_identifier("LIN-7") == "QA-104"
      assert TicketRecord.canonical_identifier("QA-104") == "QA-104"
      assert TicketRecord.canonical_identifier("QA-106") == "QA-106"
      assert TicketRecord.canonical_identifier("sym-104") == "sym-104"
      assert TicketRecord.canonical_identifier("LIN-8") == "LIN-8"
      assert TicketRecord.canonical_identifier("LIN-7", store: FailingStore) == "LIN-7"
    end

    test "a removed ticket's external key resolves to nothing" do
      record!("sym-gone", "QA-200", %{references: [%{@linear_ref | key: "LIN-200"}], removed_at: DateTime.utc_now()})

      assert TicketRecord.canonical_identifier("LIN-200") == "LIN-200"
      assert {:error, :ticket_record_not_found} = TicketRecord.fetch("LIN-200")
    end

    test "the Linear id of a ticket is its linear reference's; none without one; an unknown id passes as it is" do
      record!("sym-104", "QA-104", %{references: [@jira_ref, @linear_ref]})
      record!("sym-local", "QA-300", %{references: [@jira_ref]})

      assert TicketRecord.linear_id("sym-104") == {:ok, "lin-uuid-7"}
      assert TicketRecord.linear_id("sym-local") == :none
      assert TicketRecord.linear_id("lin-unfiled") == {:ok, "lin-unfiled"}
      assert TicketRecord.linear_id("sym-104", store: FailingStore) == {:ok, "sym-104"}
    end

    test "incoming Linear data finds its ticket by the linear reference's id" do
      record!("sym-104", "QA-104", %{references: [@linear_ref]})
      record!("lin-same", "TP-1")
      record!("lin-uuid-9", "QA-9", %{references: [%{@linear_ref | id: "lin-other"}]})

      assert TicketRecord.ticket_id_for_linear("lin-uuid-7") == "sym-104"
      assert TicketRecord.ticket_id_for_linear("lin-same") == "lin-same"
      assert TicketRecord.ticket_id_for_linear("lin-new") == "lin-new"
      assert TicketRecord.ticket_id_for_linear("lin-other") == "lin-uuid-9"
      assert TicketRecord.ticket_id_for_linear("lin-uuid-7", store: FailingStore) == "lin-uuid-7"
    end
  end
end
