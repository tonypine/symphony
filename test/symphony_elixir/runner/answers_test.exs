defmodule SymphonyElixir.Runner.AnswersTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.Answers

  setup do
    server = :"answers_#{System.unique_integer([:positive])}"
    start_supervised!({Answers, name: server})
    %{server: server}
  end

  test "an answer delivered while the walker waits on its question wakes it", %{server: server} do
    waiting = Task.async(fn -> Answers.await("q-1", server: server) end)
    eventually_waiting(server, "q-1")

    assert Answers.deliver("q-1", %{"text" => "Go on"}, server) == :ok
    assert Task.await(waiting) == {:ok, %{"text" => "Go on"}}
  end

  test "an answer that comes before anyone waits is kept for the wait", %{server: server} do
    Answers.deliver("q-2", "yes", server)
    assert Answers.await("q-2", server: server) == {:ok, "yes"}
  end

  test "every waiter on a question gets its answer, and another question's answer wakes none", %{server: server} do
    first = Task.async(fn -> Answers.await("q-3", server: server) end)
    second = Task.async(fn -> Answers.await("q-3", server: server) end)
    eventually_waiting(server, "q-3", 2)

    Answers.deliver("q-other", "no", server)
    refute Task.yield(first, 50)

    Answers.deliver("q-3", "yes", server)
    assert Task.await(first) == {:ok, "yes"}
    assert Task.await(second) == {:ok, "yes"}
  end

  test "a withdrawn question ends its wait, now and later; an answer given again replaces the one kept", %{server: server} do
    waiting = Task.async(fn -> Answers.await("q-5", server: server) end)
    eventually_waiting(server, "q-5")
    Answers.deliver("q-5", {:ended, "The ticket was cancelled."}, server)
    assert Task.await(waiting) == {:ended, "The ticket was cancelled."}
    assert Answers.await("q-5", server: server) == {:ended, "The ticket was cancelled."}

    Answers.deliver("q-6", "yes", server)
    Answers.deliver("q-6", "no", server)
    assert Answers.await("q-6", server: server) == {:ok, "no"}
  end

  test "an answer given before the one kept, come after it down the stream, is dropped", %{server: server} do
    changed = %{"question_id" => "q-7", "delivery_id" => "q-7:1", "text" => "no"}
    Answers.deliver("q-7", changed, server)
    Answers.deliver("q-7", %{"question_id" => "q-7", "delivery_id" => "q-7", "text" => "yes"}, server)
    assert Answers.await("q-7", server: server) == {:ok, changed}

    # Taken by the walk, then its first answer comes late: no correction is owed for it.
    Answers.deliver("q-8", %{"question_id" => "q-8", "delivery_id" => "q-8:2", "text" => "no"}, server)
    {:ok, _taken} = Answers.await("q-8", server: server)
    Answers.deliver("q-8", %{"question_id" => "q-8", "delivery_id" => "q-8:1", "text" => "maybe"}, server)
    Answers.deliver("q-8", %{"question_id" => "q-8", "delivery_id" => "q-8:x", "text" => "odd"}, server)
    assert Answers.corrections(server) == []
  end

  test "an answer taken back with none given yet drops the one kept, and is owed to the next turn when the walk went on from it", %{server: server} do
    # Kept and not taken: a wait blocks again until the new answer.
    Answers.deliver("q-9", %{"question_id" => "q-9", "delivery_id" => "q-9", "text" => "yes"}, server)
    Answers.deliver("q-9", %{"question_id" => "q-9", "delivery_id" => "q-9:1:back", "taken_back" => true}, server)
    assert Answers.await("q-9", server: server, timeout: 50) == {:error, :timeout}
    assert Answers.corrections(server) == []
    # The first answer, come late, stays dropped; the new one is kept.
    Answers.deliver("q-9", %{"question_id" => "q-9", "delivery_id" => "q-9", "text" => "yes"}, server)
    assert Answers.await("q-9", server: server, timeout: 50) == {:error, :timeout}
    Answers.deliver("q-9", %{"question_id" => "q-9", "delivery_id" => "q-9:1", "text" => "no"}, server)
    assert {:ok, %{"text" => "no"}} = Answers.await("q-9", server: server)

    # Taken: the notice is owed to the walk's next turn.
    taken = %{"question_id" => "q-10", "delivery_id" => "q-10", "text" => "yes"}
    Answers.deliver("q-10", taken, server)
    {:ok, ^taken} = Answers.await("q-10", server: server)
    notice = %{"question_id" => "q-10", "delivery_id" => "q-10:1:back", "taken_back" => true}
    Answers.deliver("q-10", notice, server)
    assert Answers.corrections(server) == [notice]
    # The new answer, before the next turn took the notice, replaces it.
    given = %{"question_id" => "q-10", "delivery_id" => "q-10:1", "text" => "no", "was" => "yes"}
    Answers.deliver("q-10", given, server)
    assert Answers.corrections(server) == [given]

    # The walk asks for the answers as they stand: q-10 has none now, only the notice; a kept one names its question.
    Answers.deliver("q-12", %{"question_id" => "q-12", "delivery_id" => "q-12", "text" => "x"}, server)
    {:ok, _taken} = Answers.await("q-12", server: server)
    Answers.deliver("q-12", %{"question_id" => "q-12", "delivery_id" => "q-12:1:back", "taken_back" => true}, server)
    assert [%{"taken_back" => true, "question_id" => "q-12"}] = Answers.current([%{"question_id" => "q-12", "text" => "x"}], server)
    Answers.deliver("q-13", %{"delivery_id" => "q-13", "text" => "y"}, server)
    assert [%{"question_id" => "q-13", "text" => "y"}] = Answers.current([%{"question_id" => "q-13"}], server)

    # A delivery id that names no order is read as the first.
    Answers.deliver("q-11", %{"question_id" => "q-11", "delivery_id" => "q-11:a:back", "taken_back" => true}, server)
    Answers.deliver("q-11", %{"question_id" => "q-11", "delivery_id" => "q-11:a:b:c", "text" => "odd"}, server)
    assert {:ok, %{"text" => "odd"}} = Answers.await("q-11", server: server)
  end

  # The run resumes on an answer its spec holds, and prepares its workspace first.
  test "an answer taken back before the walk took it from its spec is waited on again", %{server: server} do
    first = %{"question_id" => "q-1", "delivery_id" => "q-1", "text" => "Use A"}
    notice = %{"question_id" => "q-1", "delivery_id" => "q-1:1:back", "taken_back" => true}
    other = %{"question_id" => "q-2", "delivery_id" => "q-2", "text" => "Green"}

    Answers.deliver("q-1", notice, server)
    :ok = Answers.took([first, other], server)
    assert Answers.current([first, other], server) == [notice, other]
    again = %{"question_id" => "q-1", "delivery_id" => "q-1:1", "text" => "Use B"}
    waiting = Task.async(fn -> Answers.await("q-1", server: server) end)
    eventually_waiting(server, "q-1")
    Answers.deliver("q-1", again, server)
    assert Task.await(waiting) == {:ok, again}
    assert Answers.current([first, other], server) == [again, other]
    assert Answers.corrections(server) == []

    # A spec written since holds the answer given again: the older notice is not its.
    :ok = Answers.took([again], server)
    assert Answers.current([again], server) == [again]
  end

  test "a wait with a timeout gives up", %{server: server} do
    assert Answers.await("q-4", server: server, timeout: 20) == {:error, :timeout}
  end

  test "a changed answer the walk went on from is owed until a turn takes it; one the walk takes again as it stands is not", %{server: server} do
    first = %{"question_id" => "q-7", "delivery_id" => "q-7", "text" => "A"}
    changed = %{first | "delivery_id" => "q-7:1", "text" => "B"}
    :ok = Answers.took([first], server)
    :ok = Answers.deliver("q-7", first, server)
    assert Answers.corrections(server) == []

    :ok = Answers.deliver("q-7", changed, server)
    assert Answers.corrections(server) == [changed]
    # Still owed until a turn's session started with it.
    assert Answers.corrections(server) == [changed]
    :ok = Answers.took_corrections([changed], server)
    assert Answers.corrections(server) == []

    # Changed again, then taken as the answer the walk goes on from now: no correction.
    again = %{changed | "delivery_id" => "q-7:2", "text" => "C"}
    :ok = Answers.deliver("q-7", again, server)
    assert Answers.current([first, %{"question_id" => "q-none"}, "words"], server) == [again, %{"question_id" => "q-none"}, "words"]
    assert Answers.corrections(server) == []
  end

  defp eventually_waiting(server, question_id, count \\ 1) do
    if length(Map.get(:sys.get_state(server).waiting, question_id, [])) >= count,
      do: :ok,
      else: Process.sleep(5) && eventually_waiting(server, question_id, count)
  end
end
