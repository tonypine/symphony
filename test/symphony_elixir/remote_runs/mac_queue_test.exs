defmodule SymphonyElixir.RemoteRuns.MacQueueTest do
  # Whose turn a Mac's next place is, among the tickets and GitHub's jobs (SymphonyElixir.RemoteRuns.MacQueue).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.RemoteRuns.MacQueue
  alias SymphonyElixir.TicketState

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    for id <- ["first", "second", "third"], do: :ok = RunStore.put_ticket_state(TicketState.new("web", id, %{issue_identifier: identifier(id), phase: "Todo"}))
    :ok
  end

  defp identifier(id), do: "SY-#{String.upcase(id)}"
  defp ticket(id), do: %{issue_id: id, identifier: identifier(id)}
  defp job(branch, facts), do: %{repository_id: "web", place: MacQueue.get_place_of_branch(branch, facts)}

  test "a job stands where its branch's ticket does, and one of no queued ticket before them all" do
    facts = MacQueue.read()
    assert MacQueue.get_place_of_branch("auto/SY-SECOND", facts) == facts.places["second"]
    for branch <- ["main", "auto/SY-GONE", nil], do: assert(MacQueue.get_place_of_branch(branch, facts) == [])
  end

  test "of a job and a ticket that wait for one place, exactly one yields to the other" do
    facts = MacQueue.read()

    for branch <- ["main", "auto/SY-FIRST", "auto/SY-SECOND", "auto/SY-THIRD"], id <- ["first", "second", "third"] do
      job = job(branch, facts)
      ticket_yields? = MacQueue.find_job_before([job], id) != nil
      job_yields? = MacQueue.find_ticket_before([ticket(id)], job.place, facts) != nil
      assert ticket_yields? != job_yields?, "#{branch} and #{id}"
    end
  end

  test "the first of several is named; a ticket out of the queue neither yields nor has a job yield" do
    facts = MacQueue.read()
    jobs = [job("auto/SY-THIRD", facts), job("auto/SY-FIRST", facts)]
    assert MacQueue.find_job_before(jobs, "second") == job("auto/SY-FIRST", facts)
    assert MacQueue.find_job_before([], "second") == nil
    assert MacQueue.find_job_before(jobs, "gone") == nil

    third = job("auto/SY-THIRD", facts).place
    assert MacQueue.find_ticket_before([ticket("second"), ticket("first"), ticket("gone")], third, facts) == ticket("first")
    assert MacQueue.find_ticket_before([], third, facts) == nil
  end

  test "a queue that can't be read orders nothing: the jobs go first, and no ticket yields" do
    assert ticket_records_unreadable(fn -> MacQueue.read() end) == %{places: %{}, ids: %{}}
  end
end
