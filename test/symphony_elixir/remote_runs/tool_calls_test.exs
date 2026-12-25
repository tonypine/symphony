defmodule SymphonyElixir.RemoteRuns.ToolCallsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.RemoteRuns.ToolCalls

  setup do
    server = start_supervised!({ToolCalls, name: Module.concat(__MODULE__, "S#{System.unique_integer([:positive])}"), keep_ms: 50})
    %{server: server}
  end

  # A call that waits for the test's go, telling the test its process.
  defp held_call do
    test = self()

    fn ->
      send(test, {:call, self()})
      receive(do: (:go -> {:ok, :done}))
    end
  end

  test "a call done within the wait is answered at once", %{server: server} do
    assert ToolCalls.run("run-1", fn -> {:ok, :quick} end, 1_000, server) == {:ok, {:ok, :quick}}
  end

  test "a call past the wait goes on; waiting again gives its result, kept a while for a lost answer", %{server: server} do
    assert {:pending, id} = ToolCalls.run("run-1", held_call(), 10, server)
    assert_receive {:call, call}
    assert ToolCalls.await("run-1", id, 10, server) == {:pending, id}

    waiter = Task.async(fn -> ToolCalls.await("run-1", id, 5_000, server) end)
    _state = :sys.get_state(server)
    send(call, :go)
    assert Task.await(waiter) == {:ok, {:ok, :done}}

    # The answer may have been lost on the way: asked again, it is there until it is dropped.
    assert ToolCalls.await("run-1", id, 10, server) == {:ok, {:ok, :done}}
    Process.sleep(100)
    assert ToolCalls.await("run-1", id, 10, server) == :unknown
  end

  test "only the run that made a call gets it; an unknown call is unknown", %{server: server} do
    assert {:pending, id} = ToolCalls.run("run-1", held_call(), 0, server)
    assert ToolCalls.await("run-2", id, 10, server) == :unknown
    assert ToolCalls.await("run-1", "nope", 10, server) == :unknown
  end

  test "a call sent again with its key is the call already made, to its own run only", %{server: server} do
    assert ToolCalls.run("run-1", held_call(), 0, server, "key-1") == {:pending, "key-1"}
    assert_receive {:call, call}
    assert ToolCalls.run("run-1", held_call(), 0, server, "key-1") == {:pending, "key-1"}
    refute_receive {:call, _second}, 20

    assert {:pending, other} = ToolCalls.run("run-2", held_call(), 0, server, "key-1")
    assert other != "key-1"

    send(call, :go)
    assert ToolCalls.run("run-1", held_call(), 5_000, server, "key-1") == {:ok, {:ok, :done}}
  end

  test "a call refused as unavailable did nothing, so its key runs it again", %{server: server} do
    assert ToolCalls.run("run-1", fn -> {:error, :unavailable} end, 1_000, server, "key-1") == {:ok, {:error, :unavailable}}
    assert ToolCalls.run("run-1", fn -> {:ok, :done} end, 1_000, server, "key-1") == {:ok, {:ok, :done}}
  end

  test "a call that crashes is answered as crashed", %{server: server} do
    capture_log(fn ->
      assert {:ok, {:error, {:crashed, _reason}}} = ToolCalls.run("run-1", fn -> exit(:boom) end, 1_000, server)
    end)
  end

  test "a wait whose time ran out just as the call finished gets the result once", %{server: server} do
    assert {:pending, id} = ToolCalls.run("run-1", held_call(), 0, server)
    assert_receive {:call, call}
    # A wait's timer still in the server's mailbox after its waiter was answered changes nothing.
    send(server, {:waited, id, {self(), make_ref()}})
    send(call, :go)
    assert ToolCalls.await("run-1", id, 1_000, server) == {:ok, {:ok, :done}}
    send(server, {:waited, "gone", {self(), make_ref()}})
    assert ToolCalls.await("run-1", id, 10, server) == {:ok, {:ok, :done}}
  end
end
