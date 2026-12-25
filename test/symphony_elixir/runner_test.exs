defmodule SymphonyElixir.RunnerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias SymphonyElixir.Artifacts.Transcript
  alias SymphonyElixir.PhaseSteps.RemoteSink
  alias SymphonyElixir.RemoteRuns.TicketContext
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.App
  alias SymphonyElixir.Runner
  alias SymphonyElixir.Runner.{Answers, AppEnvironment, ControlSocket, Runtimes}
  alias SymphonyElixir.Runner.{ReportBuffer, RunApiClient, SecretRedaction, Steers}
  alias SymphonyElixir.Runner.{UiSessions, Walk}

  @fake_run_token "run-token-test-not-a-real-token"
  @fake_claude_token "sk-ant-oat-test-not-a-real-token"

  setup do
    unique = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "runner-#{unique}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    socket = Path.join(System.tmp_dir!(), "symphony-runner-#{unique}.sock")
    on_exit(fn -> File.rm(socket) end)

    spec = Path.join(root, "spec.json")
    write_spec(spec)

    env = %{"SYMPHONY_RUN_TOKEN" => @fake_run_token, "CLAUDE_CODE_OAUTH_TOKEN" => @fake_claude_token}
    %{root: root, socket: socket, spec: spec, env: env}
  end

  defp write_spec(path, fields \\ %{}) do
    spec = Map.merge(%{"protocol" => 1, "run_id" => "run-1", "api_url" => "https://symphony.test/run-api/run-1", "credentials" => ["CLAUDE_CODE_OAUTH_TOKEN"]}, fields)
    File.write!(path, Jason.encode!(spec))
  end

  defp options(context, plug \\ fn conn -> Req.Test.json(conn, %{"applied_through" => 0}) end) do
    [directory: context.root, env: &Map.get(context.env, &1), req_options: [plug: plug], walk: &walk_until_stopped/1, set_tool_homes: fn -> :ok end, write_agent_env: fn -> :ok end]
  end

  # A walk at its code step until the host agent stops it.
  defp walk_until_stopped(_spec) do
    receive do
      {Walk, :stop} -> {:stopped, "code"}
    end
  end

  defp argv(context), do: ["start", "--spec", context.spec, "--control", context.socket]

  defp start_run(context, plug \\ nil) do
    options = if plug, do: options(context, plug), else: options(context)
    task = Task.async(fn -> Runner.run(argv(context), options) end)
    wait_for(fn -> File.exists?(context.socket) end)
    task
  end

  defp send_line(path, line) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
    :ok = :gen_tcp.send(socket, line <> "\n")
  end

  test "a runner reads its spec, deletes it, and ends when the host agent stops it", context do
    task = start_run(context)

    refute File.exists?(context.spec)
    assert File.dir?(Path.join(context.root, "run-1"))

    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}
    refute File.exists?(context.socket)
    refute Process.whereis(ReportBuffer)
  end

  test "a runner points the tools' homes at the sandbox user's before its walk runs a command", context do
    test = self()
    {:ok, homes} = Agent.start_link(fn -> :unset end)
    walk = fn _spec -> send(test, {:walked, Agent.get(homes, & &1)}) && walk_until_stopped(nil) end
    options = Keyword.merge(options(context), walk: walk, set_tool_homes: fn -> Agent.update(homes, fn _unset -> :set end) end)
    task = Task.async(fn -> Runner.run(argv(context), options) end)

    assert_receive {:walked, :set}

    wait_for(fn -> File.exists?(context.socket) end)
    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}
  end

  test "the agent's env file is written before the walk starts, and a run without it does not start", context do
    home = Path.join(context.root, "home")
    walk = fn _spec -> {:failed, "code", File.read!(Runtimes.env_file(home))} end
    options = Keyword.merge(options(context), walk: walk, write_agent_env: fn -> Runtimes.write_env_file(home) end)
    assert Runner.run(argv(context), options) == {:ended, {:walked, {:failed, "code", Runtimes.env_script(%{}, %{})}}}

    write_spec(context.spec)
    no_folder = Path.join(context.root, "file")
    File.write!(no_folder, "")
    unwritten = Keyword.put(options, :write_agent_env, fn -> Runtimes.write_env_file(no_folder) end)
    assert {:error, "the agent's runtimes could not be written: " <> _reason} = Runner.run(argv(context), unwritten)
  end

  test "a walk that ends ends the run, once its reports reached Symphony", context do
    test = self()

    acknowledging = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"reports" => reports} = Jason.decode!(raw)
      send(test, {:reports, Enum.map(reports, & &1["type"])})
      Req.Test.json(conn, %{"applied_through" => List.last(reports)["seq"]})
    end

    walk = fn spec ->
      ReportBuffer.append("run.finished", %{run_id: spec["run_id"], outcome: "passed"}, nil)
      {:done, :handed_off}
    end

    task = Task.async(fn -> Runner.run(argv(context), Keyword.put(options(context, acknowledging), :walk, walk)) end)
    assert Task.await(task) == {:ended, {:walked, {:done, :handed_off}}}
    assert_received {:reports, ["run.finished"]}
  end

  test "nothing the run reports carries a secret its manifest names: a step's output, what the agent says, why the walk ended", context do
    test = self()
    name = "RUNNER_TEST_SECRET_#{System.unique_integer([:positive])}"
    System.put_env(name, "tok-123456")

    on_exit(fn ->
      System.delete_env(name)
      SecretRedaction.hold([])
    end)

    write_spec(context.spec, %{"manifest" => %{"version" => 5, "toolchain" => %{"secrets" => [name]}}})

    taking = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"reports" => reports} = Jason.decode!(raw)
      send(test, {:reports, reports})
      Req.Test.json(conn, %{"applied_through" => List.last(reports)["seq"]})
    end

    walk = fn spec ->
      sink = %{run_id: spec["run_id"], report_buffer: ReportBuffer, ticket_context: TicketContext.empty(), answer_dir: Path.dirname(context.spec)}
      [output] = RemoteSink.keep_artifact(sink, "token=tok-123456\n", %{kind: "step_output", label: "Tests output", extension: ".log"})
      failed = %{step_id: "tests", title: "Tests", mode: "machine", outcome: "failed", reason: "bad tok-123456"}
      RemoteSink.record_event(sink, "step.completed", failed, artifacts: [output])
      say = &Walk.report_agent_message(%{event: &1, payload: %{params: &2}}, sink)
      say.(:agent_text, %{msg: %{content: "It printed tok-123456"}})
      say.(:tool_use, %{tool: "Bash", summary: "curl -H tok-123456"})
      # The value starts in what is kept of the text and ends in what is cut.
      say.(:tool_result, %{text: String.duplicate("x", 3_995) <> "tok-123456"})
      exit({:bad_token, "tok-123456"})
    end

    capture_log(fn -> assert {:ended, {:crashed, _reason}} = Runner.run(argv(context), Keyword.put(options(context, taking), :walk, walk)) end)
    reports = received_reports()
    assert Enum.map(reports, & &1["type"]) == ["step.completed", "agent.activity", "agent.activity", "agent.activity", "run.finished"]
    assert Base.decode64!(hd(reports)["artifact"]) == "token=[redacted]\n"
    payloads = Enum.map(reports, & &1["payload"])
    assert [%{"reason" => "bad [redacted]"}, %{"text" => "It printed [redacted]"}, %{"summary" => "curl -H [redacted]"}, %{"text" => cut}, %{"error" => error}] = payloads
    assert cut == String.duplicate("x", 3_995)
    assert error =~ "[redacted]" and not (error =~ "tok-123456")
  end

  defp received_reports do
    receive do
      {:reports, reports} -> reports ++ received_reports()
    after
      0 -> []
    end
  end

  test "a walk that ends while Symphony is down waits for it to come back, and its end reaches it", context do
    test = self()
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    # Symphony restarts for an update: its first answers are refused connections, then it takes them.
    restarting = fn conn ->
      case Agent.get_and_update(calls, &{&1, &1 + 1}) do
        call when call < 2 ->
          conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"error" => %{"code" => "unavailable"}})

        _back ->
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          %{"reports" => reports} = Jason.decode!(raw)
          send(test, {:reports, Enum.map(reports, & &1["type"])})
          Req.Test.json(conn, %{"applied_through" => List.last(reports)["seq"]})
      end
    end

    walk = fn spec ->
      ReportBuffer.append("run.finished", %{run_id: spec["run_id"], outcome: "passed"}, nil)
      {:done, :handed_off}
    end

    capture_log(fn -> assert Runner.run(argv(context), Keyword.put(options(context, restarting), :walk, walk)) == {:ended, {:walked, {:done, :handed_off}}} end)
    assert_received {:reports, ["run.finished"]}
  end

  test "a walk whose last reports Symphony does not take in time ends the run all the same", context do
    unavailable = fn conn -> conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"error" => %{"code" => "unavailable"}}) end

    walk = fn spec ->
      ReportBuffer.append("run.finished", %{run_id: spec["run_id"], outcome: "passed"}, nil)
      {:done, :handed_off}
    end

    runner_options = Keyword.merge(options(context, unavailable), walk: walk, delivery_wait_ms: 50)
    capture_log(fn -> assert Runner.run(argv(context), runner_options) == {:ended, {:walked, {:done, :handed_off}}} end)
  end

  test "a stopped walk has the time its pass's close may take, its harness's exit (10 s) and its services' removal (30 s)" do
    assert Runner.waits([]).stop_ms >= UiSessions.longest_close_ms() + 10_000 + 30_000
    assert Runner.waits(stop_wait_ms: 50) == %{stop_ms: 50, stop_delivery_ms: 50, delivery_ms: :infinity}
  end

  for {line, waits} <- [{~s({"type":"stop"}), [stop_wait_ms: 50]}, {~s({"type":"cancel"}), []}] do
    test "a walk whose last reports Symphony keeps refusing still ends at the host agent's #{line}", context do
      test = self()

      refusing = fn conn ->
        send(test, :refused)
        conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"error" => %{"code" => "unavailable"}})
      end

      walk = fn spec ->
        ReportBuffer.append("run.finished", %{run_id: spec["run_id"], outcome: "passed"}, nil)
        {:done, :handed_off}
      end

      # No delivery_wait_ms: the delivery wait has no bound of its own.
      runner_options = options(context, refusing) |> Keyword.merge(walk: walk) |> Keyword.merge(unquote(waits))

      capture_log(fn ->
        task = Task.async(fn -> Runner.run(argv(context), runner_options) end)
        assert_receive :refused, 2_000
        await_walk_ended()
        send_line(context.socket, unquote(line))
        assert Task.await(task, 2_000) == {:ended, {:walked, {:done, :handed_off}}}
      end)
    end
  end

  test "a walk whose report client dies while its last reports wait ends the run", context do
    test = self()

    refusing = fn conn ->
      send(test, :refused)
      conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"error" => %{"code" => "unavailable"}})
    end

    walk = fn spec ->
      ReportBuffer.append("run.finished", %{run_id: spec["run_id"], outcome: "passed"}, nil)
      {:done, :handed_off}
    end

    capture_log(fn ->
      task = Task.async(fn -> Runner.run(argv(context), Keyword.put(options(context, refusing), :walk, walk)) end)
      assert_receive :refused, 2_000
      await_walk_ended()
      Process.exit(Process.whereis(RunApiClient), :kill)
      assert Task.await(task, 2_000) == {:ended, {:walked, {:done, :handed_off}}}
    end)
  end

  # The runner asks for the delivery of the last reports only once its walk has ended: what a test
  # does to it "after the walk" waits for that, not for the first report Symphony refused.
  defp await_walk_ended, do: SymphonyElixir.TestSupport.eventually(fn -> :sys.get_state(RunApiClient).waiting != [] end)

  test "a walk that failed exits 1 and names its step; a walk that crashed ends the run as crashed", context do
    test = self()
    halt = fn status -> send(test, {:halt, status}) end
    failed = Keyword.put(options(context), :walk, fn _spec -> {:failed, "types", "red"} end)

    assert capture_io(:stderr, fn -> Runner.main(argv(context), halt, failed) end) =~ "the run failed at its types step"
    assert_received {:halt, 1}

    write_spec(context.spec)
    crashing = options(context) |> Keyword.put(:walk, fn _spec -> exit(:boom) end) |> Keyword.put(:delivery_wait_ms, 50)
    capture_log(fn -> assert Runner.run(argv(context), crashing) == {:ended, {:crashed, :boom}} end)
  end

  test "a walk that crashed reports the run failed, with why, before the runner exits", context do
    test = self()

    acknowledging = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"reports" => reports} = Jason.decode!(raw)
      send(test, {:reports, Enum.map(reports, &{&1["type"], &1["payload"]})})
      Req.Test.json(conn, %{"applied_through" => List.last(reports)["seq"]})
    end

    crashing = Keyword.put(options(context, acknowledging), :walk, fn _spec -> exit(:boom) end)
    assert Runner.run(argv(context), crashing) == {:ended, {:crashed, :boom}}

    assert_received {:reports, [{"run.finished", %{"run_id" => "run-1", "outcome" => "failed", "error" => error}}]}
    assert error =~ "The runner's walk crashed: :boom"
  end

  test "a walk that reported its end and then crashed is not reported a second time", context do
    test = self()

    acknowledging = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"reports" => reports} = Jason.decode!(raw)
      send(test, {:reports, Enum.map(reports, &{&1["type"], &1["payload"]["outcome"]})})
      Req.Test.json(conn, %{"applied_through" => List.last(reports)["seq"]})
    end

    walk = fn spec ->
      ReportBuffer.append("run.finished", %{run_id: spec["run_id"], outcome: "passed"}, nil)
      exit(:boom)
    end

    assert Runner.run(argv(context), Keyword.put(options(context, acknowledging), :walk, walk)) == {:ended, {:crashed, :boom}}
    assert_received {:reports, [{"run.finished", "passed"}]}
    refute_received {:reports, _more}
  end

  test "a walk that crashes with what it was given prints its reason without the run token", context do
    test = self()
    halt = fn status -> send(test, {:halt, status}) end

    # The crash carries the options the walk got, as a stack's arguments would.
    manifest = %{"version" => 5, "status" => "mapped", "facts_hash" => "0000000000000000", "products" => [], "toolchain" => %{"host" => "linux"}}
    write_spec(context.spec, %{"steps" => [], "manifest" => manifest})
    crashing_prepare = fn spec, walk_options -> :erlang.error(:function_clause, [spec, walk_options]) end
    walk_options = [prepare: crashing_prepare, workspace: Path.join(context.root, "workspace"), report_buffer: ReportBuffer, run_api: RunApiClient]
    runner_options = options(context) |> Keyword.delete(:walk) |> Keyword.merge(walk_options: walk_options, delivery_wait_ms: 50)

    printed = capture_io(:stderr, fn -> capture_log(fn -> Runner.main(argv(context), halt, runner_options) end) end)

    assert printed =~ "the runner's processes failed"
    assert printed =~ "#Function<"
    refute printed =~ @fake_run_token
    assert_received {:halt, 1}
  end

  test "a stop the walk does not answer in time ends the run all the same, reported stopped to Symphony", context do
    test = self()

    acknowledging = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"reports" => reports} = Jason.decode!(raw)
      send(test, {:reports, Enum.map(reports, &{&1["type"], &1["payload"]})})
      Req.Test.json(conn, %{"applied_through" => List.last(reports)["seq"]})
    end

    deaf = options(context, acknowledging) |> Keyword.put(:walk, fn _spec -> Process.sleep(:infinity) end) |> Keyword.put(:stop_wait_ms, 50)
    task = Task.async(fn -> Runner.run(argv(context), deaf) end)
    wait_for(fn -> File.exists?(context.socket) end)
    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}
    assert_received {:reports, [{"run.finished", %{"run_id" => "run-1", "outcome" => "stopped"}}]}
  end

  test "a walk that crashed, or did not stop in time, has its agent's session sent before its end is reported", context do
    test = self()
    workspace = Path.join(context.root, "workspace")
    Application.put_env(:symphony_elixir, :claude_projects_dir, Path.join(context.root, "projects"))
    on_exit(fn -> Application.delete_env(:symphony_elixir, :claude_projects_dir) end)
    session_file = Transcript.session_path(:claude, workspace, "s-1")
    File.mkdir_p!(Path.dirname(session_file))
    File.write!(session_file, ~s({"type":"user"}\n))

    acknowledging = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"reports" => reports} = Jason.decode!(raw)
      send(test, {:reports, reports})
      Req.Test.json(conn, %{"applied_through" => List.last(reports)["seq"]})
    end

    in_session = fn ending ->
      fn _spec ->
        ReportBuffer.append("agent.event", %{run_id: "run-1", kind: "session", data: %{session_id: "s-1"}}, nil)
        send(test, :in_session)
        ending.()
      end
    end

    options = options(context, acknowledging) |> Keyword.merge(stop_wait_ms: 50, walk_options: [workspace: workspace])
    crashing = Keyword.put(options, :walk, in_session.(fn -> exit(:boom) end))
    capture_log(fn -> assert Runner.run(argv(context), crashing) == {:ended, {:crashed, :boom}} end)
    assert_received :in_session
    assert ["session", "transcript", "failed"] = Enum.map(received_reports(), &(&1["payload"]["kind"] || &1["payload"]["outcome"]))

    write_spec(context.spec)
    File.rm_rf!(Path.join(context.root, "run-1"))
    task = Task.async(fn -> Runner.run(argv(context), Keyword.put(options, :walk, in_session.(fn -> Process.sleep(:infinity) end))) end)
    assert_receive :in_session
    wait_for(fn -> File.exists?(context.socket) end)
    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}
    reports = received_reports()
    assert ["session", "transcript", "stopped"] = Enum.map(reports, &(&1["payload"]["kind"] || &1["payload"]["outcome"]))
    assert reports |> Enum.at(1) |> Map.fetch!("artifact") |> Base.decode64!() == ~s({"type":"user"}\n)
  end

  test "a walk that reported its end but is slow to stop is not reported stopped a second time", context do
    test = self()

    acknowledging = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"reports" => reports} = Jason.decode!(raw)
      send(test, {:reports, Enum.map(reports, &{&1["type"], &1["payload"]["outcome"]})})
      Req.Test.json(conn, %{"applied_through" => List.last(reports)["seq"]})
    end

    slow = fn spec ->
      receive do
        {Walk, :stop} ->
          ReportBuffer.append("run.finished", %{run_id: spec["run_id"], outcome: "stopped"}, nil)
          Process.sleep(:infinity)
      end
    end

    options = options(context, acknowledging) |> Keyword.put(:walk, slow) |> Keyword.put(:stop_wait_ms, 50)
    task = Task.async(fn -> Runner.run(argv(context), options) end)
    wait_for(fn -> File.exists?(context.socket) end)
    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}

    assert_received {:reports, [{"run.finished", "stopped"}]}
    refute_received {:reports, _more}
  end

  test "a stopped walk's run.finished reaches Symphony before the runner exits", context do
    test = self()

    acknowledging = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"reports" => reports} = Jason.decode!(raw)
      send(test, {:reports, Enum.map(reports, & &1["type"])})
      Req.Test.json(conn, %{"applied_through" => List.last(reports)["seq"]})
    end

    walk = fn spec ->
      receive do
        {Walk, :stop} ->
          ReportBuffer.append("run.finished", %{run_id: spec["run_id"], outcome: "stopped"}, nil)
          {:stopped, "code"}
      end
    end

    task = Task.async(fn -> Runner.run(argv(context), Keyword.put(options(context, acknowledging), :walk, walk)) end)
    wait_for(fn -> File.exists?(context.socket) end)
    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}
    assert_received {:reports, ["run.finished"]}
  end

  test "a cancel ends the run as cancelled", context do
    task = start_run(context)
    send_line(context.socket, ~s({"type":"cancel"}))
    assert Task.await(task) == {:ended, :cancelled}
  end

  test "a cancelled run stops the apps its killed walk left running before it ends", context do
    records = Path.join(context.root, "records")
    workspace = Path.join(context.root, "workspace")
    File.mkdir_p!(workspace)
    test = self()
    # A server that takes a second to go once told to: the end waits for it, then kills what is left.
    start = %{"run" => "echo $$ > server.pid; trap 'sleep 1; exit 0' TERM; while :; do sleep 0.1; done", "source" => "test"}
    app = %App{start: start, foreground: true, ready: "test -f server.pid"}
    server = %Product{name: "Server", kind: :frontend, platform: :web, app: app}

    walk = fn _spec ->
      # No runtime the host added wraps the start: `$$` is then the group the test signals.
      app_options = [workspace: workspace, log_directory: Path.join(context.root, "logs"), records_dir: records, added_runtimes: %{}]
      {:ok, _environment} = AppEnvironment.start([server], app_options)
      send(test, :serving)
      Process.sleep(:infinity)
    end

    options = Keyword.merge(options(context), walk: walk, close_apps: fn -> AppEnvironment.close_owned(records_dir: records) end)
    task = Task.async(fn -> Runner.run(argv(context), options) end)
    assert_receive :serving, 10_000
    pid = workspace |> Path.join("server.pid") |> File.read!() |> String.trim()
    assert AppEnvironment.signal("-0", "-#{pid}") == :ok

    send_line(context.socket, ~s({"type":"cancel"}))
    assert Task.await(task, 15_000) == {:ended, :cancelled}
    assert AppEnvironment.signal("-0", "-#{pid}") == {:error, :esrch}
    assert File.ls!(records) == []
  end

  test "an answer on the socket reaches the run's question", context do
    task = start_run(context)
    send_line(context.socket, ~s({"type":"answer","question_id":"q-1","answer":"Go on"}))

    assert Answers.await("q-1", timeout: 1_000) == {:ok, "Go on"}
    send_line(context.socket, ~s({"type":"stop"}))
    Task.await(task)
  end

  test "reports Symphony refuses end the run with why, and the token is never logged", context do
    test = self()

    refusing = fn conn ->
      send(test, {:authorization, Plug.Conn.get_req_header(conn, "authorization")})
      conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => %{"code" => "not_found"}})
    end

    log =
      capture_log(fn ->
        task = start_run(context, refusing)
        ReportBuffer.append("agent.event", %{run_id: "run-1", kind: "message"}, nil)
        assert Task.await(task) == {:ended, {:reports_refused, :unknown_run}}
      end)

    assert_received {:authorization, ["Bearer " <> @fake_run_token]}
    refute log =~ @fake_run_token
    refute log =~ @fake_claude_token
  end

  test "a runner whose processes fail beyond restarts ends as crashed, and main says so", context do
    test = self()
    halt = fn status -> send(test, {:halt, status}) end

    stderr =
      capture_io(:stderr, fn ->
        # The socket is there before its processes have all started; the walk runs once they have.
        walk = fn spec -> send(test, :walking) && walk_until_stopped(spec) end
        task = Task.async(fn -> Runner.main(argv(context), halt, Keyword.put(options(context), :walk, walk)) end)
        assert_receive :walking, 5_000
        Process.exit(Process.whereis(SymphonyElixir.Runner.Application), :kill)
        Task.await(task)
      end)

    assert stderr =~ "the runner's processes failed (:killed)"
    assert_received {:halt, 1}

    # The killed supervisor's children end on their own; the next test starts the same names.
    children = [Answers, Steers, ReportBuffer, RunApiClient, ControlSocket]
    wait_for(fn -> Enum.all?(children, &is_nil(Process.whereis(&1))) end)
  end

  test "version prints the runner tree this build records, and fails for a build that records none" do
    previous = Application.fetch_env(:symphony_elixir, :build)
    on_exit(fn -> restore_env(:build, previous) end)
    tree = String.duplicate("ab", 20)
    Application.put_env(:symphony_elixir, :build, runner_tree: tree)

    test = self()
    halt = fn status -> send(test, {:halt, status}) end

    assert Runner.run(["version"], []) == {:version, tree}
    assert capture_io(fn -> Runner.main(["version"], halt) end) == tree <> "\n"
    assert_received {:halt, 0}

    assert capture_io(:stderr, fn -> Runner.main(["version"], halt, runner_tree: fn -> nil end) end) =~ "symphony_runner: this build records no runner tree"
    assert_received {:halt, 1}
  end

  test "a missing argument is a usage error" do
    assert {:usage, message} = Runner.run(["start", "--spec", "/nowhere"], [])
    assert message =~ "symphony_runner start --spec <path> --control <unix socket path>"
    assert {:usage, _message} = Runner.run([], [])
  end

  test "a spec that cannot be read or lacks the run is refused, and the file is deleted all the same", context do
    assert {:error, "could not read the spec" <> _rest} = Runner.run(["start", "--spec", Path.join(context.root, "none.json"), "--control", context.socket], options(context))

    File.write!(context.spec, "not json")
    assert {:error, "the spec is not JSON"} = Runner.run(argv(context), options(context))
    refute File.exists?(context.spec)

    write_spec(context.spec, %{"api_url" => nil})
    assert {:error, "the spec names no run_id or api_url"} = Runner.run(argv(context), options(context))
  end

  test "missing credentials are refused by name, never by value", context do
    assert {:error, "SYMPHONY_RUN_TOKEN is not set"} = Runner.run(argv(context), [env: fn _name -> nil end] ++ options(context))

    write_spec(context.spec)
    env = fn name -> if name == "SYMPHONY_RUN_TOKEN", do: @fake_run_token end
    assert {:error, "credentials named in the spec are not set: CLAUDE_CODE_OAUTH_TOKEN"} = Runner.run(argv(context), [env: env] ++ options(context))
  end

  test "behind its sandbox's egress proxy a runner calls Symphony through it, and only over HTTPS", context do
    context = %{context | env: Map.put(context.env, "https_proxy", "http://10.0.0.1:3128")}
    task = start_run(context)

    assert %{req_options: [connect_options: [proxy: {:http, "10.0.0.1", 3128, []}], plug: _plug]} = :sys.get_state(RunApiClient)

    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}

    write_spec(context.spec, %{"api_url" => "http://symphony.test/run-api/run-1"})

    assert Runner.run(argv(context), options(context)) == {:error, "Symphony's address is not HTTPS; a sandbox reaches Symphony only over HTTPS"}
    refute File.exists?(context.socket)
  end

  test "a proxy variable the runner cannot use stops it at once, rather than call Symphony directly", context do
    for address <- ["socks5://10.0.0.1:1080", "http://fake-user:fake-pass@10.0.0.1:3128"] do
      write_spec(context.spec)
      context = %{context | env: Map.put(context.env, "HTTPS_PROXY", address)}

      assert {:error, "the egress proxy in HTTPS_PROXY is not an http://<host>:<port> address" <> _rest} = Runner.run(argv(context), options(context))
      refute File.exists?(context.socket)
    end
  end

  # A macOS sandbox reaches no keychain: OTP finds no system certificate there, and every call to
  # Symphony raised until the runner read the bundle the host agent names.
  test "a runner trusts the CA bundle SSL_CERT_FILE names, through the proxy too", context do
    bundle = Path.join(context.root, "cert.pem")
    File.write!(bundle, "")
    context = %{context | env: Map.merge(context.env, %{"https_proxy" => "http://127.0.0.1:3128", "SSL_CERT_FILE" => bundle})}
    task = start_run(context)

    assert %{req_options: req_options} = :sys.get_state(RunApiClient)
    assert req_options[:connect_options] == [proxy: {:http, "127.0.0.1", 3128, []}, transport_opts: [cacertfile: bundle]]

    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}

    write_spec(context.spec)
    context = %{context | env: context.env |> Map.delete("https_proxy") |> Map.put("SSL_CERT_FILE", bundle)}
    task = start_run(context)

    assert %{req_options: req_options} = :sys.get_state(RunApiClient)
    assert req_options[:connect_options] == [transport_opts: [cacertfile: bundle]]

    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}
  end

  test "a runner whose SSL_CERT_FILE names no file does not start, and one with an empty variable trusts what OTP finds", context do
    missing = %{context | env: Map.put(context.env, "SSL_CERT_FILE", Path.join(context.root, "absent.pem"))}

    assert {:error, "the CA bundle SSL_CERT_FILE names is not a file" <> _rest} = Runner.run(argv(missing), options(missing))
    refute File.exists?(context.socket)

    write_spec(context.spec)
    task = start_run(%{context | env: Map.put(context.env, "SSL_CERT_FILE", "")})

    assert %{req_options: [plug: _plug]} = :sys.get_state(RunApiClient)

    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}
  end

  test "without a proxy a runner calls Symphony directly, at whatever address it is given", context do
    write_spec(context.spec, %{"api_url" => "http://symphony.test/run-api/run-1"})
    task = start_run(context)

    assert %{req_options: [plug: _plug]} = :sys.get_state(RunApiClient)

    send_line(context.socket, ~s({"type":"stop"}))
    assert Task.await(task) == {:ended, :stopped}
  end

  test "a runner whose tree cannot start is refused with why", context do
    argv = ["start", "--spec", context.spec, "--control", Path.join([context.root, "missing", "control.sock"])]

    capture_log(fn ->
      assert {:error, "the runner could not start: " <> _reason} = Runner.run(argv, options(context))
    end)

    refute Process.whereis(SymphonyElixir.Runner.Application)
  end

  test "the runner's tree tracks its agent's processes, unless the BEAM already does", context do
    tracker = :"runner_agent_processes_#{System.unique_integer([:positive])}"

    options = [
      directory: context.root,
      control_path: context.socket,
      api_url: "https://symphony.test/run-api/run-1",
      run_token: fn -> @fake_run_token end,
      on_end: fn _outcome -> :ok end
    ]

    {:ok, supervisor} = Runner.Application.start(:normal, [agent_processes: tracker] ++ options)
    assert is_pid(Process.whereis(tracker))
    :ok = Supervisor.stop(supervisor)
    refute Process.whereis(tracker)

    # Symphony's own tracker, as in these tests, is the one the runner's agent is tracked by.
    {:ok, supervisor} = Runner.Application.start(:normal, options)
    refute Enum.any?(Supervisor.which_children(supervisor), fn {id, _pid, _type, _modules} -> id == SymphonyElixir.AgentProcesses end)
    :ok = Supervisor.stop(supervisor)
  end

  test "main ends the BEAM with the run's status and says why on stderr", context do
    test = self()
    halt = fn status -> send(test, {:halt, status}) end

    assert capture_io(:stderr, fn -> Runner.main([], halt) end) =~ "usage"
    assert_received {:halt, 2}

    assert capture_io(:stderr, fn -> Runner.main(["start", "--spec", "/nowhere", "--control", context.socket], halt) end) =~ "symphony_runner: could not read the spec"
    assert_received {:halt, 1}

    task = Task.async(fn -> Runner.main(argv(context), halt, options(context)) end)
    wait_for(fn -> File.exists?(context.socket) end)
    send_line(context.socket, ~s({"type":"stop"}))
    Task.await(task)
    assert_received {:halt, 0}

    write_spec(context.spec)
    refusing = fn conn -> conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => %{"code" => "invalid_reports"}}) end

    stderr =
      capture_io(:stderr, fn ->
        capture_log(fn ->
          task = Task.async(fn -> Runner.main(argv(context), halt, options(context, refusing)) end)
          wait_for(fn -> Process.whereis(ReportBuffer) && File.exists?(context.socket) end)
          ReportBuffer.append("agent.event", %{run_id: "run-1", kind: "message"}, nil)
          Task.await(task)
        end)
      end)

    assert stderr =~ "Symphony refused the run's reports"
    assert_received {:halt, 1}
  end

  defp wait_for(check, tries \\ 300) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_for(check, tries - 1)
    end
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:symphony_elixir, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:symphony_elixir, key)
end
