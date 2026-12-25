defmodule SymphonyElixir.UiDriver.SessionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.UiDriver.{Adapter, Capabilities, FakeAdapter, Protocol, Session}

  @status_ok {"status", {:result, %{"state" => "running"}}}

  defp hello(protocol \\ Protocol.version()), do: {"hello", {:result, FakeAdapter.hello(FakeAdapter.capabilities(), protocol)}}

  defp open!(script) do
    fake = FakeAdapter.scripted([hello() | script])
    {:ok, session} = Session.open(fake.connect)
    on_exit(fn -> Session.close(session) end)
    {fake, session}
  end

  # A connect whose stream the far side has closed, with `buffered` already read from it (what a
  # relay's 101 answer brought after its headers).
  defp closed_stream_with(buffered) do
    fn ->
      {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, stream} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, far} = :gen_tcp.accept(listener)
      :gen_tcp.close(far)
      :gen_tcp.close(listener)
      {:ok, stream, buffered}
    end
  end

  describe "open/2" do
    test "says hello and keeps what the adapter said" do
      {fake, session} = open!([])
      assert %{protocol: 8, adapter: "web-fake", version: "0.0.0", capabilities: %Capabilities{adapter: "web-fake"}} = Session.hello(session)
      assert [{"hello", %{"protocol" => 8}}] = FakeAdapter.calls(fake)
    end

    test "refuses at hello an adapter speaking protocol 1, whose finds have no limit, naming the protocol needed" do
      fake = FakeAdapter.scripted([hello(1)])
      assert {:error, {:protocol_mismatch, "the adapter speaks protocol 1; Symphony needs protocol 8: update the adapter"}} = Session.open(fake.connect)
      assert [{"hello", _params}] = FakeAdapter.calls(fake)
    end

    test "closes the session when the adapter speaks a later protocol" do
      fake = FakeAdapter.scripted([hello(9)])
      assert {:error, {:protocol_mismatch, "the adapter speaks protocol 9; " <> _needed}} = Session.open(fake.connect)
      assert [{"hello", _params}] = FakeAdapter.calls(fake)
    end

    test "fails when hello fails or brings invalid capabilities" do
      refused = FakeAdapter.scripted([{"hello", {:error, :environment_fault, "no Accessibility grant", "accessibility-grant"}}])

      assert {:error, {:hello_failed, %{code: :environment_fault, detail: "no Accessibility grant", grant: "accessibility-grant"}}} =
               Session.open(refused.connect)

      core_missing = FakeAdapter.capabilities(%{"ui_find" => %{"status" => "unsupported", "reason" => "no"}})
      invalid = FakeAdapter.scripted([{"hello", {:result, FakeAdapter.hello(core_missing)}}])
      assert {:error, {:invalid_capabilities, ["ui_find is a core tool and must be supported"]}} = Session.open(invalid.connect)

      other = {"hello", {:result, Map.put(FakeAdapter.hello(), "adapter", "macos-appium")}}

      assert {:error, {:invalid_capabilities, ["the capabilities are web-fake's, the adapter says it is macos-appium"]}} =
               Session.open(FakeAdapter.scripted([other]).connect)
    end

    test "fails when the adapter does not answer hello in time, or cannot be reached" do
      fake = FakeAdapter.scripted([{"hello", :no_answer}])
      assert {:error, {:hello_failed, %{code: :timeout}}} = Session.open(fake.connect, hello_timeout_ms: 50)
      assert {:error, :refused} = Session.open(fn -> {:error, :refused} end)
    end
  end

  describe "call/4" do
    test "returns the result" do
      {_fake, session} = open!([@status_ok])
      assert {:ok, %{"state" => "running"}} = Session.call(session, "status", %{}, 1_000)
    end

    test "returns a stale error once and never repeats the call" do
      {fake, session} = open!([{"click", {:error, :stale, "the view changed"}}, @status_ok])
      assert {:error, %{code: :stale, detail: "the view changed"}} = Session.call(session, "click", %{"target" => %{"handle" => "1:save"}}, 1_000)
      assert {:ok, _status} = Session.call(session, "status", %{}, 1_000)
      assert Enum.count(FakeAdapter.calls(fake), &match?({"click", _params}, &1)) == 1
    end

    test "refuses params that don't match the method, without sending them" do
      {fake, session} = open!([])
      assert {:error, %{code: :invalid_params, detail: detail}} = Session.call(session, "click", %{"target" => %{"css" => "#save"}}, 1_000)
      assert detail =~ "#"
      assert {:error, %{code: :invalid_params}} = Session.call(session, "ui_wait_for", %{}, 1_000)
      assert [{"hello", _params}] = FakeAdapter.calls(fake)
    end

    test "makes a result outside the protocol an adapter fault" do
      {_fake, session} = open!([{"find", {:result, %{"elements" => [%{"role" => "AXButton"}]}}}])
      assert {:error, %{code: :adapter_fault, detail: "the find result does not match the protocol: " <> _}} = Session.call(session, "find", %{"text" => "Save"}, 1_000)
    end

    test "bounds a call, drops its late answer and goes on" do
      {fake, session} = open!([{"look", {:later, 300, {:result, %{}}}}, @status_ok])
      assert {:error, %{code: :timeout, detail: "the adapter did not answer look within 100 ms"}} = Session.call(session, "look", %{"target" => "window"}, 100)
      Process.sleep(300)
      assert {:ok, %{"state" => "running"}} = Session.call(session, "status", %{}, 1_000)
      assert FakeAdapter.cancels(fake) == [2], "the adapter is told to run no more of the call it was given up on"
    end

    test "logs and drops a line that is not an answer" do
      {_fake, session} = open!([{"status", {:raw, "debug: warming up"}}])

      log =
        capture_log(fn ->
          assert {:error, %{code: :timeout}} = Session.call(session, "status", %{}, 200)
        end)

      assert log =~ "UI adapter sent a line that is not a protocol answer: not JSON: debug: warming up"
    end

    test "ignores stray messages" do
      {_fake, session} = open!([@status_ok])
      send(session, {:call_timeout, 999})
      send(session, :stray)
      assert {:ok, _status} = Session.call(session, "status", %{}, 1_000)
    end
  end

  describe "framing" do
    test "reads a line that arrives in pieces, and several lines in one piece" do
      first = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 2, "result" => %{"state" => "running"}})
      second = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 3, "result" => %{"state" => "stopped"}})
      {middle, last} = String.split_at(first, 10)
      {_fake, session} = open!([{"status", :no_answer}, {"status", :no_answer}])
      stream = :sys.get_state(session).stream
      reply = Task.async(fn -> Session.call(session, "status", %{}, 1_000) end)
      Process.sleep(50)
      send(session, {:tcp, stream, middle})
      send(session, {:tcp, stream, last <> "\n\n"})
      assert {:ok, %{"state" => "running"}} = Task.await(reply)

      both = Task.async(fn -> Session.call(session, "status", %{}, 1_000) end)
      Process.sleep(50)
      send(session, {:tcp, stream, second <> "\n" <> first <> "\n"})
      assert {:ok, %{"state" => "stopped"}} = Task.await(both)
    end

    test "a line longer than the limit ends the session as an adapter fault naming it" do
      fake = FakeAdapter.scripted([hello(), {"status", {:raw, String.duplicate("x", 3_000)}}])
      {:ok, session} = Session.open(fake.connect, max_line_bytes: 2_048)
      fault = %{code: :adapter_fault, detail: "the adapter sent a line longer than 2048 bytes"}
      assert {:error, ^fault} = Session.call(session, "status", %{}, 1_000)
      assert {:error, ^fault} = Session.call(session, "status", %{}, 1_000)
    end

    test "an unfinished line past the limit ends the session too" do
      fake = FakeAdapter.scripted([hello()])
      {:ok, session} = Session.open(fake.connect, max_line_bytes: 2_048)
      stream = :sys.get_state(session).stream
      send(session, {:tcp, stream, String.duplicate("x", 1_500)})
      send(session, {:tcp, stream, String.duplicate("x", 1_500)})
      assert {:error, %{code: :adapter_fault, detail: "the adapter sent a line longer than 2048 bytes"}} = Session.call(session, "status", %{}, 1_000)
    end
  end

  describe "the stream's end" do
    test "answers the call in flight and every later call with how it ended, until it is closed" do
      {_fake, session} = open!([{"status", :close}])
      gone = %{code: :adapter_gone, detail: "the adapter closed its stream"}
      assert {:error, ^gone} = Session.call(session, "status", %{}, 1_000)
      assert {:error, ^gone} = Session.call(session, "status", %{}, 1_000)
      assert {:error, ^gone} = Session.call(session, "screenshot", %{}, 1_000)
      assert Session.ended?(session)
      monitor = Process.monitor(session)
      Session.close(session)
      assert_receive {:DOWN, ^monitor, :process, ^session, :normal}
      assert Session.ended?(session), "a closed session has ended too"
      assert {:error, %{code: :adapter_gone, detail: "the adapter's session has ended"}} = Session.call(session, "status", %{}, 1_000)
    end

    test "says how a relayed adapter ended, as its host agent's last line says, in the call in flight" do
      ended = ~s({"jsonrpc":"2.0","method":"$/ended","params":{"status":"exited with status 1","stderr":"Error: EACCES: permission denied"}})
      {_fake, session} = open!([{"status", {:raw, "\n" <> ended}}, {"status", :close}])
      # The line answers no call: the first times out.
      assert {:error, %{code: :timeout}} = Session.call(session, "status", %{}, 100)
      detail = "the adapter exited with status 1: Error: EACCES: permission denied"
      assert {:error, %{code: :adapter_gone, detail: ^detail}} = Session.call(session, "status", %{}, 1_000)
      assert {:error, %{code: :adapter_gone, detail: ^detail}} = Session.call(session, "status", %{}, 1_000)
    end

    test "an adapter that died before hello fails it with how it ended, its stderr's end at most 1,200 characters" do
      stderr = String.duplicate("a", 100) <> String.duplicate("b", 1_200)
      ended = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "$/ended", "params" => %{"status" => "exited with status 1", "stderr" => stderr}})
      connect = closed_stream_with("\n" <> ended <> "\n")
      detail = "the adapter exited with status 1: …" <> String.duplicate("b", 1_200)
      assert {:error, {:hello_failed, %{code: :adapter_gone, detail: ^detail}}} = Session.open(connect)

      silent = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "$/ended", "params" => %{"status" => "exited with status 2", "stderr" => ""}})
      detail = "the adapter exited with status 2, and wrote nothing on its stderr"
      assert {:error, {:hello_failed, %{code: :adapter_gone, detail: ^detail}}} = Session.open(closed_stream_with(silent <> "\n"))

      # An older host agent writes nothing of the end.
      assert {:error, {:hello_failed, %{code: :adapter_gone, detail: "the adapter closed its stream"}}} = Session.open(closed_stream_with(""))
    end

    test "an adapter that ends with nothing on its stderr says whether its input ended first and the last lines of its log" do
      ended = fn params -> "\n" <> Jason.encode!(%{"jsonrpc" => "2.0", "method" => "$/ended", "params" => params}) <> "\n" end
      tail = "request open id=3 ok 41ms | input ended"
      silent = %{"status" => "exited with status 0", "stderr" => ""}

      detail = "the adapter exited with status 0, and wrote nothing on its stderr; its input had ended first; the last lines of its log: " <> tail
      opened = Session.open(closed_stream_with(ended.(Map.put(silent, "input_ended", true))), log_tail: fn -> {:ok, tail} end)
      assert {:error, {:hello_failed, %{code: :adapter_gone, detail: ^detail}}} = opened

      detail = "the adapter exited with status 0, and wrote nothing on its stderr; its input was still open; its log could not be read: no adapter.log"
      opened = Session.open(closed_stream_with(ended.(Map.put(silent, "input_ended", false))), log_tail: fn -> {:error, "no adapter.log"} end)
      assert {:error, {:hello_failed, %{code: :adapter_gone, detail: ^detail}}} = opened

      detail = "the adapter was killed by signal 9 (killed): Error: boom; its input was still open; its log is empty"
      killed = %{"status" => "was killed by signal 9 (killed)", "stderr" => "Error: boom", "input_ended" => false}
      assert {:error, {:hello_failed, %{detail: ^detail}}} = Session.open(closed_stream_with(ended.(killed)), log_tail: fn -> {:ok, ""} end)

      # An older agent says nothing of the input; the log is said all the same, and a stream with no end line too.
      detail = "the adapter exited with status 0, and wrote nothing on its stderr; the last lines of its log: " <> tail
      assert {:error, {:hello_failed, %{detail: ^detail}}} = Session.open(closed_stream_with(ended.(silent)), log_tail: fn -> {:ok, tail} end)
      detail = "the adapter closed its stream; the last lines of its log: " <> tail
      assert {:error, {:hello_failed, %{detail: ^detail}}} = Session.open(closed_stream_with(""), log_tail: fn -> {:ok, tail} end)
    end

    test "a call in flight when the adapter ends is answered with the whole detail" do
      tail = "request status id=2 ok 3ms"

      fake =
        FakeAdapter.scripted([
          hello(),
          {"status", {:raw, "\n" <> ~s({"jsonrpc":"2.0","method":"$/ended","params":{"status":"exited with status 0","stderr":"","input_ended":false}})}},
          {"status", :close}
        ])

      {:ok, session} = Session.open(fake.connect, log_tail: fn -> {:ok, tail} end)
      on_exit(fn -> Session.close(session) end)
      assert {:error, %{code: :timeout}} = Session.call(session, "status", %{}, 100)
      detail = "the adapter exited with status 0, and wrote nothing on its stderr; its input was still open; the last lines of its log: " <> tail
      assert {:error, %{code: :adapter_gone, detail: ^detail}} = Session.call(session, "status", %{}, 1_000)
    end

    test "a stream that ends before hello is asked answers hello with its first end, whatever ends come after" do
      fake = FakeAdapter.scripted([])
      {:ok, session} = GenServer.start(Session, {fake.connect, self(), 1_024})
      stream = :sys.get_state(session).stream
      send(session, {:tcp_closed, stream})
      send(session, {:EXIT, stream, :normal})
      assert {:error, %{code: :adapter_gone, detail: "the adapter closed its stream"}} = Session.call(session, "hello", %{"protocol" => 3}, 1_000)
      assert {:error, %{code: :adapter_gone, detail: "the adapter closed its stream"}} = Session.call(session, "status", %{}, 1_000)
      Session.close(session)
    end

    test "ends the session when its owner ends" do
      fake = FakeAdapter.scripted([hello()])
      test = self()

      owner =
        spawn(fn ->
          send(test, Session.open(fake.connect))
          receive do: (:stop -> :ok)
        end)

      assert_receive {:ok, session}
      monitor = Process.monitor(session)
      send(owner, :stop)
      assert_receive {:DOWN, ^monitor, :process, ^session, :normal}
    end
  end

  describe "an adapter process" do
    setup do
      folder = Path.join(System.tmp_dir!(), "ui-adapter-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(folder, "bin"))
      on_exit(fn -> File.rm_rf(folder) end)
      %{folder: folder}
    end

    defp write_adapter(folder, body) do
      hello = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "result" => FakeAdapter.hello()})
      script = "#!/bin/sh\nread line\nprintf '%s\\n' '#{hello}'\n" <> body
      path = Adapter.executable(folder)
      File.write!(path, script)
      File.chmod!(path, 0o755)
    end

    test "talks over the adapter's stdio and ends when it exits", %{folder: folder} do
      write_adapter(folder, "read line\nprintf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"state\":\"running\"}}'\nread line\nexit 3\n")
      assert {:ok, session} = Session.open(Adapter.connect(folder, folder))
      assert {:ok, %{"state" => "running"}} = Session.call(session, "status", %{}, 5_000)
      assert {:error, %{code: :adapter_gone, detail: "the adapter exited with status 3 (its stderr is not read here)"}} = Session.call(session, "status", %{}, 5_000)
    end

    # The adapter exits after the call is asked and before it is written, its launcher's notice
    # already sent: the write, which an ended adapter's pipe would refuse (losing its exit status),
    # goes to the launcher, and the notice, which comes after the call, answers it. The shell may
    # write the notice's two lines apart, so it comes in one message or two.
    test "a call written after the adapter exited is answered with how it ended", %{folder: folder} do
      go = Path.join(folder, "go")
      write_adapter(folder, "while [ ! -e '#{go}' ]; do sleep 0.01; done\nexit 3\n")
      assert {:ok, session} = Session.open(Adapter.connect(folder, folder))
      :ok = :sys.suspend(session)
      call = Task.async(fn -> Session.call(session, "status", %{}, 5_000) end)
      wait_until(fn -> Process.info(session, :message_queue_len) == {:message_queue_len, 1} end)
      File.write!(go, "")
      wait_until(fn -> match?({:message_queue_len, waiting} when waiting >= 2, Process.info(session, :message_queue_len)) end)
      :ok = :sys.resume(session)
      assert {:error, %{code: :adapter_gone, detail: "the adapter exited with status 3 (its stderr is not read here)"}} = Task.await(call)
    end

    test "a signal's end, or a status above 128, says both", %{folder: folder} do
      write_adapter(folder, "read line\nkill -9 $$\n")
      assert {:ok, session} = Session.open(Adapter.connect(folder, folder))
      detail = "the adapter was killed by signal 9, or exited with status 137 (its stderr is not read here)"
      assert {:error, %{code: :adapter_gone, detail: ^detail}} = Session.call(session, "status", %{}, 5_000)
    end

    # The launcher's notice starts a line of its own: a line the adapter left unfinished does not
    # swallow it.
    test "an adapter that dies mid-line, in a folder whose path has spaces, still says how it ended", %{folder: folder} do
      spaced = Path.join(folder, "with spaces 'quoted'")
      File.mkdir_p!(Path.join(spaced, "bin"))
      write_adapter(spaced, "read line\nprintf 'half a line'\nexit 4\n")
      assert {:ok, session} = Session.open(Adapter.connect(spaced, spaced))
      assert {:error, %{code: :adapter_gone, detail: "the adapter exited with status 4 (its stderr is not read here)"}} = Session.call(session, "status", %{}, 5_000)
    end

    # The launcher reads what the session writes after the adapter ended, until the session closes:
    # it never outlives the session.
    test "closing the session ends the launcher", %{folder: folder} do
      write_adapter(folder, "read line\nexit 0\n")
      assert {:ok, session} = Session.open(Adapter.connect(folder, folder))
      %{stream: port} = :sys.get_state(session)
      {:os_pid, launcher} = Port.info(port, :os_pid)
      assert {:error, %{code: :adapter_gone, detail: "the adapter exited with status 0 (its stderr is not read here)"}} = Session.call(session, "status", %{}, 5_000)
      wait_until(fn -> System.cmd("/bin/kill", ["-0", "#{launcher}"], stderr_to_stdout: true) |> elem(1) != 0 end)
    end

    defp wait_until(condition) do
      if condition.() do
        :ok
      else
        Process.sleep(10)
        wait_until(condition)
      end
    end

    # A port whose process ended before it said how (a launcher killed, here a bare adapter): its
    # exit status ends the session, and a call written after the port closed is answered by that
    # end, which comes after it.
    test "a port that ends without the launcher's notice ends on its exit status, a later write answered by it", %{folder: folder} do
      go = Path.join(folder, "go")
      write_adapter(folder, "while [ ! -e '#{go}' ]; do sleep 0.01; done\nexit 3\n")
      connect = fn -> {:ok, Port.open({:spawn_executable, Adapter.executable(folder)}, [:binary, :exit_status, :use_stdio])} end
      assert {:ok, session} = Session.open(connect)
      %{stream: port} = :sys.get_state(session)
      :ok = :sys.suspend(session)
      call = Task.async(fn -> Session.call(session, "status", %{}, 5_000) end)
      wait_until(fn -> Process.info(session, :message_queue_len) == {:message_queue_len, 1} end)
      File.write!(go, "")
      wait_until(fn -> Port.info(port) == nil end)
      :ok = :sys.resume(session)
      assert {:error, %{code: :adapter_gone, detail: "the adapter's launcher ended with status 3"}} = Task.await(call)
    end

    test "a launcher killed while its adapter runs reads as the launcher's end", %{folder: folder} do
      write_adapter(folder, "exec >&-\nexec sleep 30\n")
      assert {:ok, session} = Session.open(Adapter.connect(folder, folder))
      %{stream: port} = :sys.get_state(session)
      {:os_pid, launcher} = Port.info(port, :os_pid)
      wait_until(fn -> match?({_, 0}, System.cmd("/usr/bin/pgrep", ["-P", "#{launcher}"])) end)
      {adapter, 0} = System.cmd("/usr/bin/pgrep", ["-P", "#{launcher}"])
      on_exit(fn -> System.cmd("/bin/kill", ["-9", String.trim(adapter)], stderr_to_stdout: true) end)
      System.cmd("/bin/kill", ["-9", "#{launcher}"])
      gone = %{code: :adapter_gone, detail: "the adapter's launcher ended with status 137"}
      # Whether this call is in flight at the end or comes after it, it is answered with the end.
      assert {:error, ^gone} = Session.call(session, "status", %{}, 5_000)
      wait_until(fn -> :sys.get_state(session).gone != nil end)
      assert {:error, ^gone} = Session.call(session, "status", %{}, 5_000)
    end

    test "an adapter the launcher cannot run or find is named so", %{folder: folder} do
      write_adapter(folder, "")
      File.chmod!(Adapter.executable(folder), 0o644)
      detail = "the adapter could not be run (not executable) (its stderr is not read here)"
      assert {:error, {:hello_failed, %{code: :adapter_gone, detail: ^detail}}} = Session.open(Adapter.connect(folder, folder))

      # 127, the shell's for a command it did not find (here what an adapter running one says).
      File.write!(Adapter.executable(folder), "#!/bin/sh\nexit 127\n")
      File.chmod!(Adapter.executable(folder), 0o755)
      detail = "the adapter was not found (its stderr is not read here)"
      assert {:error, {:hello_failed, %{code: :adapter_gone, detail: ^detail}}} = Session.open(Adapter.connect(folder, folder))
    end

    test "ends when a stream opened without an exit status closes", %{folder: folder} do
      write_adapter(folder, "read line\nexit 0\n")
      connect = fn -> {:ok, Port.open({:spawn_executable, Adapter.executable(folder)}, [:binary, :use_stdio])} end
      assert {:ok, session} = Session.open(connect)
      assert {:error, %{code: :adapter_gone, detail: "the adapter's stream ended: " <> _}} = Session.call(session, "status", %{}, 5_000)
    end

    test "the adapter gets the evidence folder and PATH, never Symphony's secrets", %{folder: folder} do
      assert System.get_env("SYMPHONY_SECRET_KEY_BASE") not in [nil, ""]
      report = "${SYMPHONY_SECRET_KEY_BASE:-no-secret}-${PATH:+path}"
      write_adapter(folder, "read line\nprintf '%s\\n' \"{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":2,\\\"result\\\":{\\\"report\\\":\\\"#{report}\\\"}}\"\n")
      assert {:ok, session} = Session.open(Adapter.connect(folder, folder))
      assert {:ok, %{"report" => "no-secret-path"}} = Session.call(session, "sample", %{"seconds" => 1}, 5_000)
      Session.close(session)
    end

    test "the adapter's evidence folder is in its environment", %{folder: folder} do
      write_adapter(folder, "read line\nprintf '%s\\n' \"{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":2,\\\"result\\\":{\\\"report\\\":\\\"$UI_EVIDENCE_DIR\\\"}}\"\n")
      assert {:ok, session} = Session.open(Adapter.connect(folder, "evidence/here"))
      assert {:ok, %{"report" => "evidence/here"}} = Session.call(session, "sample", %{"seconds" => 1}, 5_000)
      Session.close(session)
    end
  end
end
