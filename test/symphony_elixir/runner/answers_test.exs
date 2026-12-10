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

  test "a wait with a timeout gives up", %{server: server} do
    assert Answers.await("q-4", server: server, timeout: 20) == {:error, :timeout}
  end

  defp eventually_waiting(server, question_id, count \\ 1) do
    if length(Map.get(:sys.get_state(server).waiting, question_id, [])) >= count,
      do: :ok,
      else: Process.sleep(5) && eventually_waiting(server, question_id, count)
  end
end
