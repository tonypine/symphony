defmodule SymphonyElixir.TicketDescriptionTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.TicketDescription

  setup do
    :ok = RunStore.clear()
    :ok
  end

  test "a write starts from what Symphony last wrote, else the description at filing, else nothing" do
    :ok = RunStore.put_ticket_state(%{repo_key: "repo-a", issue_id: "issue-1", issue_identifier: "TD-1", description: "Filed."})
    assert TicketDescription.read("issue-1") == "Filed."
    refute TicketDescription.written?(RunStore.get_ticket_state("issue-1"), "Filed.")

    assert TicketDescription.remember("issue-1", "Filed.\n\nSymphony's block.") == :ok
    assert TicketDescription.read("issue-1") == "Filed.\n\nSymphony's block."
    assert TicketDescription.written?(RunStore.get_ticket_state("issue-1"), "Filed.\n\nSymphony's block.")

    assert TicketDescription.base(%{issue_id: "issue-2"}) == ""
    assert TicketDescription.base(nil) == ""
    assert TicketDescription.base({:error, :down}) == ""
    assert TicketDescription.read("no-record") == ""
    refute TicketDescription.written?(nil, "")
    assert {:error, _reason} = TicketDescription.remember("no-record", "Text.")
  end
end
