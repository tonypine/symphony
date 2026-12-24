defmodule SymphonyElixir.TicketDescriptionTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.TicketDescription

  setup do
    :ok = RunStore.clear()
    :ok
  end

  test "a write starts from what Symphony last wrote, else the description at filing; no record or a failed read gives none" do
    :ok = RunStore.put_ticket_state(%{repo_key: "repo-a", issue_id: "issue-1", issue_identifier: "TD-1", description: "Filed."})
    assert TicketDescription.base(RunStore.get_ticket_state("issue-1")) == {:ok, "Filed."}
    refute TicketDescription.written?(RunStore.get_ticket_state("issue-1"), "Filed.")

    assert TicketDescription.remember("issue-1", "Filed.\n\nSymphony's block.") == :ok
    assert TicketDescription.base(RunStore.get_ticket_state("issue-1")) == {:ok, "Filed.\n\nSymphony's block."}
    assert TicketDescription.written?(RunStore.get_ticket_state("issue-1"), "Filed.\n\nSymphony's block.")

    # A record filed with no description is an empty base; no record, or a failed read, is none.
    assert TicketDescription.base(%{issue_id: "issue-2"}) == {:ok, ""}
    assert TicketDescription.base(nil) == {:error, :no_ticket_record}
    assert TicketDescription.base({:error, :down}) == {:error, :down}
    assert TicketDescription.base(RunStore.get_ticket_state("no-record")) == {:error, :no_ticket_record}
    refute TicketDescription.written?(nil, "")
    assert {:error, _reason} = TicketDescription.remember("no-record", "Text.")
  end
end
