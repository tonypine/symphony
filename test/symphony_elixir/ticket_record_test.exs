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

  test "a parent's sub-issues are the tickets whose record names it as parent, each in its own record's phase" do
    # A record an older build wrote still holds the list Linear gave, with the state the sub-ticket
    # was filed in: nothing reads it.
    record!("rec-parent", "TP-920", %{phase: "Waiting on sub-tickets", sub_issues: [%{id: "rec-child", identifier: "TP-921", state: "Todo"}]})
    record!("rec-child", "TP-921", %{phase: "Done", parent: %{identifier: "TP-920"}, created_at: ~U[2026-10-01 09:00:00Z]})
    record!("rec-later", "TP-922", %{phase: "In Progress", parent: %{identifier: "TP-920"}, created_at: ~U[2026-10-02 09:00:00Z]})

    expected = [%{id: "rec-child", identifier: "TP-921", state: "Done"}, %{id: "rec-later", identifier: "TP-922", state: "In Progress"}]
    assert {:ok, %Issue{sub_issues: ^expected}} = TicketRecord.fetch("rec-parent")
    assert {:ok, [%Issue{sub_issues: ^expected}, %Issue{id: "rec-child", sub_issues: []}]} = TicketRecord.fetch_many(["rec-parent", "rec-child"])
  end

  test "a parent whose sub-tickets are all Done reads as having no open sub-ticket, and a sub-ticket's move is seen at once" do
    record!("rec-parent", "TP-920", %{phase: "Waiting on sub-tickets"})
    record!("rec-a", "TP-921", %{phase: "Done", parent: %{identifier: "TP-920"}})
    record!("rec-b", "TP-922", %{phase: "Todo", parent: %{identifier: "TP-920"}})

    assert {:ok, parent} = TicketRecord.fetch("rec-parent")
    assert [%{identifier: "TP-922"}] = Issue.open_sub_issues(parent, ["Done", "Canceled"])

    # The sub-ticket's own record is the only thing written.
    :ok = SymphonyElixir.TicketSignals.record_phase("default", "rec-b", "Done")
    assert {:ok, parent} = TicketRecord.fetch("TP-920")
    assert Issue.open_sub_issues(parent, ["Done", "Canceled"]) == []
    assert RunStore.get_ticket_state("rec-parent").sub_issues == []

    :ok = SymphonyElixir.TicketSignals.record_phase("default", "rec-a", "Rework")
    assert {:ok, %Issue{sub_issues: sub_issues}} = TicketRecord.fetch("rec-parent")
    assert Enum.sort(Enum.map(sub_issues, &{&1.identifier, &1.state})) == [{"TP-921", "Rework"}, {"TP-922", "Done"}]
  end

  test "a removed, a not-found and a cancelled sub-ticket stay listed and counted under the parent, and none holds it open" do
    record!("rec-parent", "TP-920", %{phase: "Waiting on sub-tickets"})
    record!("rec-a", "TP-921", %{phase: "In Progress", parent: %{identifier: "TP-920"}, removed_at: DateTime.utc_now()})
    record!("rec-b", "TP-922", %{phase: "Todo", parent: %{identifier: "TP-920"}, not_found_at: DateTime.utc_now()})
    record!("rec-c", "TP-923", %{phase: "Canceled", parent: %{identifier: "TP-920"}})
    record!("rec-d", "TP-924", %{phase: "Done", parent: %{identifier: "TP-920"}})

    assert {:ok, %Issue{sub_issues: sub_issues} = parent} = TicketRecord.fetch("rec-parent")
    assert Enum.map(sub_issues, &{&1.identifier, &1.state}) == [{"TP-921", "Canceled"}, {"TP-922", "Canceled"}, {"TP-923", "Canceled"}, {"TP-924", "Done"}]
    assert Issue.open_sub_issues(parent, ["Done", "Canceled"]) == []
  end

  test "record_and_sub_tickets/2 gives a ticket's stored record and its sub-tickets from one read of the store" do
    record!("rec-parent", "TP-920", %{phase: "Waiting on sub-tickets"})
    record!("rec-a", "TP-921", %{phase: "Done", parent: %{identifier: "TP-920"}})

    assert {%{issue_id: "rec-parent", phase: "Waiting on sub-tickets"}, [%{id: "rec-a", identifier: "TP-921", state: "Done"}]} =
             TicketRecord.record_and_sub_tickets("rec-parent")

    assert {%{issue_id: "rec-a"}, []} = TicketRecord.record_and_sub_tickets("rec-a")
    assert TicketRecord.record_and_sub_tickets("rec-none") == {nil, []}
    assert TicketRecord.record_and_sub_tickets("rec-parent", store: FailingStore) == {nil, []}
  end

  defmodule HalfFailingStore do
    def get_ticket_state("rec-1"), do: SymphonyElixir.TicketState.new("default", "rec-1", %{issue_identifier: "TP-901", phase: "Todo"})
    def list_all_ticket_states, do: {:error, :store_down}
  end

  test "returns the store's error when the records can't be read" do
    # The ticket's own record was read, but its sub-issues' records could not be.
    assert {:error, :store_down} = TicketRecord.fetch("rec-1", store: HalfFailingStore)
    assert {:error, :store_down} = TicketRecord.fetch_many(["rec-1"], store: HalfFailingStore)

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
      # By its own identifier too, as `fetch/2` resolves a key.
      assert TicketRecord.linear_id("QA-104") == {:ok, "lin-uuid-7"}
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
