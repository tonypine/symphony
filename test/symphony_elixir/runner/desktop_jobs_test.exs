defmodule SymphonyElixir.Runner.DesktopJobsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.DesktopJobs

  # The host agent's desktop socket: each request goes to the test's `answer`, which gives the
  # status and JSON body the agent would.
  defmodule FakeAgent do
    @behaviour Plug

    def init(answer), do: answer

    def call(conn, answer) do
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      {status, body} = answer.(conn.method, conn.request_path, Jason.decode!(raw))

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(body))
    end
  end

  setup do
    dir = Path.join("/tmp", "sy-desktop-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, control: Path.join(dir, "control.sock"), workspace: Path.join(dir, "workspace")}
  end

  defp serve(context, answer) do
    socket = DesktopJobs.socket_path(context.control)
    start_supervised!({Bandit, plug: {FakeAgent, answer}, ip: {:local, socket}, port: 0, startup_log: false})
    socket
  end

  defp test_entry(name, run), do: %{script: "macos/Tests/#{name}", title: "#{name} test", run: run}
  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  test "the socket is beside the runner's control socket" do
    assert DesktopJobs.socket_path("/var/run/symphony/SY-1/control.sock") == "/var/run/symphony/SY-1/desktop.sock"
  end

  test "runs each test as a desktop job from macos/, with its words and what is left of the step's time, and passes when all pass", context do
    test = self()

    socket =
      serve(context, fn "POST", "/run/desktop", request ->
        send(test, {:job, request})
        {200, %{"output" => "ran #{List.last(request["argv"])}", "status" => 0}}
      end)

    tests = [test_entry("ui.sh", "xcodebuild -scheme 'Symphony Bar' test"), test_entry("sim.sh", "xcrun simctl list")]
    assert {:ok, [{ui, 0, "ran test\n"}, {sim, 0, "ran list\n"}], output} = DesktopJobs.run(socket, %{workspace: context.workspace}, tests, deadline(120_000))
    assert [ui, sim] == tests

    assert_received {:job, %{"argv" => ["xcodebuild", "-scheme", "Symphony Bar", "test"], "cwd" => cwd, "timeout" => timeout}}
    assert cwd == Path.join(context.workspace, "macos")
    assert timeout in 100..120
    assert_received {:job, %{"argv" => ["xcrun", "simctl", "list"]}}

    assert output ==
             "Window tests as desktop jobs of this host, from macos/\n" <>
               "\n== macos/Tests/ui.sh (in macos/: xcodebuild -scheme 'Symphony Bar' test)\nran test\n(passed)\n" <>
               "\n== macos/Tests/sim.sh (in macos/: xcrun simctl list)\nran list\n(passed)\n"
  end

  test "every test runs, each with its own status and what it printed; a long output keeps its end", context do
    long = String.duplicate("x", 20_000) <> "end\n"

    socket =
      serve(context, fn "POST", "/run/desktop", %{"argv" => [_tool, name | _rest]} ->
        case name do
          "first" -> {200, %{"output" => long, "status" => 65}}
          "second" -> {200, %{"output" => "", "status" => 1}}
          "third" -> {200, %{"status" => 0}}
        end
      end)

    tests = [test_entry("a", "swift first"), test_entry("b", "swift second"), test_entry("c", "swift third")]
    assert {:ok, [{_a, 65, printed}, {_b, 1, ""}, {_c, 0, ""}], output} = DesktopJobs.run(socket, %{workspace: context.workspace}, tests, deadline(60_000))
    assert printed =~ ~r/^…x+end\n$/
    assert output =~ "…" <> String.duplicate("x", 100)
    assert output =~ "end\n(failed: exit status 65)\n"
    assert output =~ "(in macos/: swift second)\n(failed: exit status 1)\n"
    assert output =~ "(in macos/: swift third)\n(passed)\n"
    refute output =~ String.duplicate("x", 16_001)
  end

  test "a job past its time gives no result", context do
    socket = serve(context, fn "POST", "/run/desktop", _request -> {200, %{"output" => "started", "status" => 124, "timed_out" => true}} end)

    assert {:timeout, output} = DesktopJobs.run(socket, %{workspace: context.workspace}, [test_entry("slow.sh", "xcodebuild test")], deadline(0))
    assert output =~ "started\n(macos/Tests/slow.sh gave no result before the step's timeout)\n"
  end

  test "a test whose line the host refuses, an agent that fails and no socket could not run, naming the test", context do
    socket =
      serve(context, fn "POST", "/run/desktop", %{"argv" => [tool | _rest]} ->
        case tool do
          "python3" -> {422, %{"error" => "\"python3 -I Tests/qa-key-test.py\" is not a command a desktop job runs"}}
          "xcodebuild" -> {503, "busy"}
        end
      end)

    entry = test_entry("qa-key-test.py", "python3 -I Tests/qa-key-test.py")
    assert {:could_not_run, why, output} = DesktopJobs.run(socket, %{workspace: context.workspace}, [entry], deadline(60_000))
    assert why == ~s(the host does not run the qa-key-test.py test as a desktop job: "python3 -I Tests/qa-key-test.py" is not a command a desktop job runs)
    assert output =~ "== macos/Tests/qa-key-test.py (in macos/: python3 -I Tests/qa-key-test.py)\n"

    assert {:could_not_run, why, _output} = DesktopJobs.run(socket, %{workspace: context.workspace}, [test_entry("ui.sh", "xcodebuild test")], deadline(60_000))
    assert why == ~s(the host's desktop jobs could not run the ui.sh test \(HTTP 503\): "busy")

    missing = Path.join(context.dir, "none.sock")
    assert {:could_not_run, why, _output} = DesktopJobs.run(missing, %{workspace: context.workspace}, [test_entry("ui.sh", "xcodebuild test")], deadline(60_000))
    assert why =~ "the host's desktop jobs could not be reached to run the ui.sh test: "
  end
end
