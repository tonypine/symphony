defmodule SymphonyElixir.Runner.ControlSocketTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.Runner.ControlSocket

  # A Unix socket path is limited to about 100 bytes, so it sits at the top of the temp dir.
  setup do
    path = Path.join(System.tmp_dir!(), "symphony-control-#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> File.rm(path) end)
    test = self()

    options = [
      path: path,
      name: :"control_#{System.unique_integer([:positive])}",
      on_stop: fn -> send(test, :stop) end,
      on_cancel: fn -> send(test, :cancel) end,
      on_answer: fn question_id, answer -> send(test, {:answer, question_id, answer}) end,
      on_steer: fn text, failed_step -> send(test, {:steer, text, failed_step}) end
    ]

    %{path: path, options: options}
  end

  defp connect(path) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
    socket
  end

  test "a stop line calls the runner's stop callback", %{path: path, options: options} do
    start_supervised!({ControlSocket, options})
    socket = connect(path)

    :ok = :gen_tcp.send(socket, ~s({"type":"stop"}\n))
    assert_receive :stop
  end

  test "cancel and answer lines reach their callbacks, several to a connection and split across writes", %{path: path, options: options} do
    start_supervised!({ControlSocket, options})
    socket = connect(path)

    :ok = :gen_tcp.send(socket, ~s({"type":"answer","question_id":"q-1","answer":{"option":1,"label":"Go on"}}\n{"type":"can))
    :ok = :gen_tcp.send(socket, ~s(cel"}\n))

    assert_receive {:answer, "q-1", %{"option" => 1, "label" => "Go on"}}
    assert_receive :cancel
  end

  test "a question_ended line hands the question's end, with why, to the answer callback", %{path: path, options: options} do
    start_supervised!({ControlSocket, options})
    socket = connect(path)

    :ok = :gen_tcp.send(socket, ~s({"type":"question_ended","question_id":"q-1","text":"The ticket was cancelled."}\n{"type":"question_ended","question_id":"q-2"}\n))
    assert_receive {:answer, "q-1", {:ended, "The ticket was cancelled."}}
    assert_receive {:answer, "q-2", {:ended, "The question was withdrawn."}}
  end

  # The contract the Go host agent's tests hold to (`test/support/fixtures/host_agent/question_commands.json`):
  # the lines it writes for an answer and a question's end are the ones the runner reads.
  test "the host agent's answer and question_ended lines, as the contract fixture has them, reach the run's question", %{path: path, options: options} do
    contract = Path.expand("../../support/fixtures/host_agent/question_commands.json", __DIR__) |> File.read!() |> Jason.decode!()
    start_supervised!({ControlSocket, options})
    socket = connect(path)

    :ok = :gen_tcp.send(socket, Jason.encode!(contract["answer_socket_line"]) <> "\n" <> Jason.encode!(contract["question_ended_socket_line"]) <> "\n")
    assert_receive {:answer, "q-contract", %{"delivery_id" => "q-contract:1", "was" => "Replace it now", "text" => "Run both for a week"}}
    assert_receive {:answer, "q-contract", {:ended, "The ticket was cancelled."}}
  end

  # The contract the Go host agent's tests hold to (`test/support/fixtures/host_agent/steer_command.json`);
  # an older host agent's line has the text alone.
  test "a steer line hands the Conductor's text, and the failed step it answers when it has one, to the steer callback", %{path: path, options: options} do
    contract = Path.expand("../../support/fixtures/host_agent/steer_command.json", __DIR__) |> File.read!() |> Jason.decode!()
    start_supervised!({ControlSocket, options})
    socket = connect(path)

    :ok = :gen_tcp.send(socket, ~s({"type":"steer","text":"Run the failing test first."}\n))
    assert_receive {:steer, "Run the failing test first.", nil}
    :ok = :gen_tcp.send(socket, Jason.encode!(contract["steer_socket_line"]) <> "\n")
    assert_receive {:steer, "Run the failing test first.", "tests"}
  end

  test "malformed lines are logged and ignored, and the socket keeps serving", %{path: path, options: options} do
    start_supervised!({ControlSocket, options})
    socket = connect(path)

    log =
      capture_log(fn ->
        :ok = :gen_tcp.send(socket, "not json\n")
        :ok = :gen_tcp.send(socket, ~s({"type":"reboot"}\n))
        :ok = :gen_tcp.send(socket, ~s({"type":"answer","question_id":7}\n))
        :ok = :gen_tcp.send(socket, ~s({"type":"steer"}\n))
        :ok = :gen_tcp.send(socket, ~s([1,2]\n))
        :ok = :gen_tcp.send(socket, ~s({"type":"stop"}\n))
        assert_receive :stop
      end)

    assert length(String.split(log, "Runner control socket ignored a line")) == 6
    refute_received {:answer, _question_id, _answer}
    refute_received {:steer, _text}
  end

  test "a line over 1 MB is dropped and the next line is read", %{path: path, options: options} do
    start_supervised!({ControlSocket, options})
    socket = connect(path)

    log =
      capture_log(fn ->
        :ok = :gen_tcp.send(socket, :binary.copy("x", 1_100_000))
        :ok = :gen_tcp.send(socket, ~s(\n{"type":"stop"}\n))
        assert_receive :stop, 1_000
      end)

    assert log =~ "a line over 1048576 bytes"
  end

  test "an exit of a linked process it does not watch leaves it serving", %{path: path, options: options} do
    pid = start_supervised!({ControlSocket, options})
    send(pid, {:EXIT, self(), :normal})

    :ok = :gen_tcp.send(connect(path), ~s({"type":"stop"}\n))
    assert_receive :stop
  end

  test "a client that disconnects leaves the socket serving the next one", %{path: path, options: options} do
    start_supervised!({ControlSocket, options})

    path |> connect() |> :gen_tcp.close()
    socket = connect(path)
    :ok = :gen_tcp.send(socket, ~s({"type":"cancel"}\n))
    assert_receive :cancel
  end

  test "the socket replaces a stale file, is readable only by its owner, and is removed when it stops", %{path: path, options: options} do
    File.write!(path, "stale")
    start_supervised!({ControlSocket, options})

    assert %File.Stat{type: :other, mode: mode} = File.stat!(path)
    assert Bitwise.band(mode, 0o777) == 0o600

    assert path |> Path.dirname() |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "." <> Path.basename(path))) == []

    stop_supervised!(ControlSocket)
    refute File.exists?(path)
  end

  test "an acceptor that fails stops the socket, and the restarted one serves again", %{path: path, options: options} do
    pid = start_supervised!({ControlSocket, options})
    reference = Process.monitor(pid)

    log =
      capture_log(fn ->
        Process.exit(:sys.get_state(pid).acceptor, :kill)
        assert_receive {:DOWN, ^reference, :process, ^pid, {:acceptor_failed, :killed}}
      end)

    assert log =~ "stopped accepting connections"
    wait_for(fn -> ((restarted = Process.whereis(options[:name])) && restarted != pid) and File.exists?(path) end)

    :ok = :gen_tcp.send(connect(path), ~s({"type":"stop"}\n))
    assert_receive :stop
  end

  test "a connection that cannot be handed to its reader is closed and logged", %{path: path, options: options} do
    start_supervised!({ControlSocket, options})
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listen)
    {:ok, client} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])
    {:ok, accepted} = :gen_tcp.accept(listen)
    reader = spawn(fn -> :ok end)
    Process.sleep(10)

    assert capture_log(fn -> assert ControlSocket.hand_over(accepted, reader) == :ok end) =~ "could not hand over"
    assert :gen_tcp.recv(client, 0, 1_000) == {:error, :closed}

    :ok = :gen_tcp.send(connect(path), ~s({"type":"cancel"}\n))
    assert_receive :cancel
  end

  defp wait_for(check, tries \\ 300) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_for(check, tries - 1)
    end
  end
end
