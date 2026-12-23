defmodule SymphonyElixir.Infrastructure.CommandStreamTest do
  # A host's command stream (SymphonyElixir.Infrastructure.CommandStream): what Symphony sends a
  # host is kept until the host's agent acks it, and handed to its stream on connect and at once.
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.CommandStream

  setup do
    server = start_supervised!({CommandStream, name: :"command_stream_#{System.unique_integer([:positive])}"})
    %{server: server}
  end

  defp start(run_id), do: %{type: "run.start", run_id: run_id, spec: %{"run_id" => run_id}}

  test "a machine's commands name its host VM, not a run", %{server: server} do
    assert {:ok, id} = CommandStream.send("hst_m", %{type: "vm.restart", host_id: "hst_vm", reason: "silent"}, server)
    assert {:ok, [%{id: ^id, type: "vm.restart", host_id: "hst_vm"}]} = CommandStream.connect("hst_m", nil, server)
    assert {:error, :invalid_command} = CommandStream.send("hst_m", %{type: "vm.recreate", host_id: ""}, server)
    assert {:error, :invalid_command} = CommandStream.send("hst_m", %{type: "vm.recreate", run_id: "run-1"}, server)
    assert {:error, :invalid_command} = CommandStream.send("hst_m", %{type: "run.start", host_id: "hst_vm"}, server)
  end

  test "a command sent while the agent is disconnected is delivered on connect, in order", %{server: server} do
    assert {:ok, first} = CommandStream.send("hst_1", start("run-1"), server)
    assert {:ok, second} = CommandStream.send("hst_1", %{type: "run.stop", run_id: "run-1"}, server)
    assert second > first
    refute CommandStream.connected?("hst_1", server)

    assert {:ok, [%{id: ^first, type: "run.start", run_id: "run-1", spec: %{"run_id" => "run-1"}}, %{id: ^second, type: "run.stop"}]} =
             CommandStream.connect("hst_1", nil, server)

    assert CommandStream.connected?("hst_1", server)
    assert {:ok, []} = CommandStream.connect("hst_2", nil, server)
  end

  test "an acked command is not sent again; one the agent saw but did not ack waits for a connect without Last-Event-ID", %{server: server} do
    {:ok, first} = CommandStream.send("hst_1", start("run-1"), server)
    {:ok, second} = CommandStream.send("hst_1", start("run-2"), server)
    {:ok, third} = CommandStream.send("hst_1", start("run-3"), server)

    assert {:ok, %{id: ^first, run_id: "run-1"}} = CommandStream.ack("hst_1", first, server)
    assert {:error, :not_found} = CommandStream.ack("hst_1", first, server)
    assert {:error, :not_found} = CommandStream.ack("hst_9", first, server)

    assert {:ok, [%{id: ^third}]} = CommandStream.connect("hst_1", second, server)
    assert {:ok, [%{id: ^second}, %{id: ^third}]} = CommandStream.connect("hst_1", nil, server)
  end

  test "a command sent while the agent is connected reaches its stream at once", %{server: server} do
    {:ok, []} = CommandStream.connect("hst_1", nil, server)
    {:ok, id} = CommandStream.send("hst_1", %{type: "run.remove", run_id: "run-1"}, server)
    assert_receive {CommandStream, :command, %{id: ^id, type: "run.remove", run_id: "run-1"}}
  end

  test "the same command not yet acked is kept once", %{server: server} do
    {:ok, []} = CommandStream.connect("hst_1", nil, server)
    answer = %{type: "answer", run_id: "run-1", question_id: "q-1", answer: %{text: "Yes", option: 1, label: "Yes"}}

    {:ok, id} = CommandStream.send("hst_1", answer, server)
    assert_receive {CommandStream, :command, %{id: ^id}}
    assert {:ok, ^id} = CommandStream.send("hst_1", answer, server)
    refute_receive {CommandStream, :command, _command}

    {:ok, _command} = CommandStream.ack("hst_1", id, server)
    assert {:ok, again} = CommandStream.send("hst_1", answer, server)
    assert again > id
  end

  test "a run's removal waits for its ack, is acked, or is one the stream does not hold", %{server: server} do
    assert CommandStream.removal("hst_1", "run-1", server) == :lost

    {:ok, _stop} = CommandStream.send("hst_1", %{type: "run.stop", run_id: "run-1"}, server)
    {:ok, remove} = CommandStream.send("hst_1", %{type: "run.remove", run_id: "run-1"}, server)
    assert CommandStream.removal("hst_1", "run-1", server) == :pending
    # Another run's, and another host's, are their own.
    assert CommandStream.removal("hst_1", "run-2", server) == :lost
    assert CommandStream.removal("hst_2", "run-1", server) == :lost

    assert {:ok, %{type: "run.remove"}} = CommandStream.ack("hst_1", remove, server)
    assert CommandStream.removal("hst_1", "run-1", server) == {:acked, nil}

    # The first report that lists its sandbox since the ack is kept; a later one changes nothing.
    assert CommandStream.removal_listed("hst_1", "run-1", ~U[2026-12-22 10:00:00Z], server) == :ok
    assert CommandStream.removal_listed("hst_1", "run-1", ~U[2026-12-22 10:00:30Z], server) == :ok
    assert CommandStream.removal("hst_1", "run-1", server) == {:acked, ~U[2026-12-22 10:00:00Z]}
    # A removal nobody acked, and one the stream does not hold, note nothing.
    assert CommandStream.removal_listed("hst_1", "run-2", ~U[2026-12-22 10:00:00Z], server) == :ok
    assert CommandStream.removal("hst_1", "run-2", server) == :lost

    # Sent again, it waits again.
    {:ok, _again} = CommandStream.send("hst_1", %{type: "run.remove", run_id: "run-1"}, server)
    assert CommandStream.removal("hst_1", "run-1", server) == :pending
    # Acked again, it was listed by no report since that ack.
    {:ok, [_stop, %{id: again}]} = CommandStream.connect("hst_1", nil, server)
    {:ok, _command} = CommandStream.ack("hst_1", again, server)
    assert CommandStream.removal("hst_1", "run-1", server) == {:acked, nil}
  end

  test "a command of another type or without a run is refused", %{server: server} do
    for command <- [%{type: "run.dance", run_id: "run-1"}, %{type: "run.start"}, %{type: "run.start", run_id: ""}, %{run_id: "run-1"}, "run.start"] do
      assert {:error, :invalid_command} = CommandStream.send("hst_1", command, server)
    end

    assert {:ok, []} = CommandStream.connect("hst_1", nil, server)
  end

  test "a second connection replaces the first, and a stream that goes away leaves no connection", %{server: server} do
    {:ok, []} = CommandStream.connect("hst_1", nil, server)

    parent = self()

    other =
      spawn(fn ->
        {:ok, []} = CommandStream.connect("hst_1", nil, server)
        send(parent, :connected)
        receive do: (:stop -> :ok)
      end)

    assert_receive :connected
    assert_receive {CommandStream, :replaced}

    {:ok, id} = CommandStream.send("hst_1", start("run-1"), server)
    refute_receive {CommandStream, :command, %{id: ^id}}

    send(other, :stop)
    wait_until(fn -> not CommandStream.connected?("hst_1", server) end)

    {:ok, []} = CommandStream.connect("hst_1", id, server)
    :ok = CommandStream.disconnect("hst_1", server)
    refute CommandStream.connected?("hst_1", server)
    # Only the connected stream can end its connection.
    {:ok, _pending} = CommandStream.connect("hst_1", nil, server)
    spawn(fn -> send(parent, {:disconnected, CommandStream.disconnect("hst_1", server)}) end)
    assert_receive {:disconnected, :ok}
    assert CommandStream.connected?("hst_1", server)
  end

  test "ids stay above the ones a previous start gave", %{server: server} do
    {:ok, id} = CommandStream.send("hst_1", start("run-1"), server)
    assert id >= System.os_time(:microsecond) - 60_000_000
  end

  defp wait_until(fun, attempts \\ 50) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end
end
