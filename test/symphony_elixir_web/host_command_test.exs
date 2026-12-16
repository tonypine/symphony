defmodule SymphonyElixirWeb.HostCommandTest do
  # A command a person runs on a Linux host (SymphonyElixir.Infrastructure.HostCommand), through its
  # two real sides: the control API as the CLI uses it, the agent channel as the Go agent does.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{ControlToken, HostSsh, Infrastructure}
  alias SymphonyElixir.Infrastructure.{CommandStream, HostCommand}
  alias SymphonyElixir.RemoteRuns.Control

  @endpoint SymphonyElixirWeb.Endpoint
  @sessions "/api/v1/control/infrastructure/hosts/ssh_sessions"

  setup context do
    :ok = RunStore.clear()
    timings = Map.get(context, :timings, [])
    Application.put_env(:symphony_elixir, :host_command_timings, timings)
    Application.put_env(:symphony_elixir, :host_command_wait_ms, 60)

    on_exit(fn ->
      RunStore.clear()
      Application.delete_env(:symphony_elixir, :host_command_timings)
      Application.delete_env(:symphony_elixir, :host_command_wait_ms)
    end)

    endpoint_config =
      :symphony_elixir |> Application.get_env(SymphonyElixirWeb.Endpoint, []) |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
    host = host!("pc-linux")
    {:ok, []} = CommandStream.connect(host.id, nil)
    host
  end

  defp host!(name, report \\ %{}) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, enrolled} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.0"})
    %{host: %{id: id}, agent_credential: credential} = enrolled
    host = %{id: id, credential: credential, name: name}
    report!(host, report)
    host
  end

  defp report!(host, report) do
    usual = %{status: "live", services: %{}, machine: %{}, agent_version: "0.1.0", agent_arch: "amd64", host_commands: true}
    ask(:post, "/agent/report", Map.merge(usual, report), host.credential) |> json_response(200)
  end

  defp control_token do
    case :persistent_term.get(SymphonyElixirWeb.Plugs.BearerToken, :unresolved) do
      :unresolved -> ControlToken.current()
      token -> token
    end
  end

  defp ask(method, path, body, token) do
    conn = build_conn() |> put_req_header("authorization", "Bearer " <> token) |> put_req_header("content-type", "application/json")
    if method == :get, do: get(conn, path), else: post(conn, path, Jason.encode!(body))
  end

  defp cli(method, path, body \\ %{}), do: ask(method, @sessions <> path, body, control_token())
  defp agent(host, method, path, body \\ %{}), do: ask(method, "/agent/host_commands/" <> path, body, host.credential)

  defp start!(host, command, more \\ %{}) do
    answer = cli(:post, "", Map.merge(%{host: host.name, command: command, person: "tony"}, more)) |> json_response(200)
    assert_receive {CommandStream, :command, %{type: "host.command"} = sent}
    assert %{"carried" => true, "session_id" => session_id} = answer
    assert sent.session_id == session_id
    {session_id, sent}
  end

  defp refusal(conn), do: (%{"error" => %{"message" => message}} = json_response(conn, 422)) && message
  defp session(session_id), do: Enum.find(Infrastructure.list_operator_sessions(), &(&1.session_id == session_id))
  defp input(data, offset, last? \\ false), do: %{offset: offset, data: Base.encode64(data), last: last?}
  defp piece(number, data, stream \\ "stdout"), do: %{number: number, stream: stream, data: Base.encode64(data)}

  defp until(check, tries \\ 200) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("it never came")
      true -> Process.sleep(10) && until(check, tries - 1)
    end
  end

  test "a command's input, outputs and status go between the person and the host, and the ledger holds who, what and how it ended", host do
    {id, sent} = start!(host, "cat > /tmp/x; exit 7", %{time_limit_seconds: 90})
    assert %{command: "cat > /tmp/x; exit 7", time_limit_seconds: 90} = sent
    assert %{person: "tony", command: "cat > /tmp/x; exit 7", end_recorded: false} = session(id)

    log =
      capture_log(fn ->
        assert agent(host, :post, id <> "/claim", %{claim: "c1"}) |> json_response(200)
        assert {:ok, _command} = Control.acknowledge(host.id, sent.id)

        # Sent twice (an answer lost) it counts once; read by offset, with its end after the last of it.
        assert cli(:post, "/#{id}/input", input("a-secret", 0)) |> json_response(200)
        assert cli(:post, "/#{id}/input", input("a-secret", 0)) |> json_response(200)
        assert %{"data" => data, "end" => false} = agent(host, :get, id <> "/input?offset=0") |> json_response(200)
        assert Base.decode64!(data) == "a-secret"
        assert %{"data" => "", "end" => false} = agent(host, :get, id <> "/input?offset=8") |> json_response(200)
        assert cli(:post, "/#{id}/input", input("", 8, true)) |> json_response(200)
        assert %{"data" => "", "end" => true} = agent(host, :get, id <> "/input?offset=8") |> json_response(200)
        assert agent(host, :get, id <> "/input?offset=2") |> json_response(422)
        assert cli(:post, "/#{id}/input", input("x", 99)) |> json_response(422)

        assert %{"pieces" => [], "ending" => nil} = cli(:get, "/#{id}/output?after=0") |> json_response(200)
        assert agent(host, :post, id <> "/output", piece(1, "a-secret out")) |> json_response(200)
        assert agent(host, :post, id <> "/output", piece(1, "a-secret out")) |> json_response(200)
        assert agent(host, :post, id <> "/output", piece(2, "err", "stderr")) |> json_response(200)
        assert agent(host, :post, id <> "/output", piece(4, "late")) |> json_response(422)
        assert %{"stop" => false} = agent(host, :get, id <> "/stop") |> json_response(200)
        assert cli(:post, "/#{id}/keep_alive") |> json_response(200)
        assert agent(host, :post, id <> "/output", %{number: 3, stream: "stdout", data: nil}) |> json_response(200)
        for status <- [7, 9], do: assert(agent(host, :post, id <> "/end", %{exit_status: status}) |> json_response(200))
      end)

    assert %{"pieces" => [%{"number" => 1, "stream" => "stdout"}, %{"number" => 2, "stream" => "stderr"}, _empty], "ending" => %{"exit_status" => 7, "cause" => nil}} =
             cli(:get, "/#{id}/output?after=0") |> json_response(200)

    assert %{"pieces" => [], "ending" => %{"exit_status" => 7}} = cli(:get, "/#{id}/output?after=3") |> json_response(200)
    until(fn -> session(id).end_recorded end)
    assert %{exit_status: 7, cause: nil} = session(id)
    # The launcher's word of the end changes nothing; more input has nowhere to go.
    assert cli(:post, "/#{id}/end", %{exit_status: 7}) |> json_response(200)
    assert cli(:post, "/#{id}/input", input("x", 8)) |> json_response(409)

    refute log =~ "a-secret"
    refute inspect(Infrastructure.events()) =~ "a-secret"
  end

  test "each side waits for room, and large output comes in answers of a bounded size", host do
    {id, _sent} = start!(host, "cat")
    agent(host, :post, id <> "/claim", %{claim: "c1"}) |> json_response(200)
    half = String.duplicate("x", HostCommand.piece_bytes())

    for n <- 0..7, do: assert(cli(:post, "/#{id}/input", input(half, n * byte_size(half))) |> json_response(200))
    assert %{"error" => %{"code" => "full"}} = cli(:post, "/#{id}/input", input("y", 8 * byte_size(half))) |> json_response(503)
    assert %{"data" => data} = agent(host, :get, id <> "/input?offset=0") |> json_response(200)
    assert byte_size(Base.decode64!(data)) == byte_size(half)
    agent(host, :get, id <> "/input?offset=#{byte_size(half)}") |> json_response(200)
    assert cli(:post, "/#{id}/input", input("y", 8 * byte_size(half))) |> json_response(200)

    for n <- 1..8, do: assert(agent(host, :post, id <> "/output", piece(n, half)) |> json_response(200))
    assert agent(host, :post, id <> "/output", piece(9, "z")) |> json_response(503)
    assert agent(host, :post, id <> "/end", %{exit_status: 0}) |> json_response(200)
    assert %{"pieces" => [%{"number" => 1}], "ending" => nil} = cli(:get, "/#{id}/output?after=0") |> json_response(200)
  end

  test "only a person with the control token starts or reads one, and only its own host's agent carries it", host do
    other = host!("other-linux")
    body = %{host: host.name, command: "id", person: "tony"}
    assert ask(:post, @sessions, body, "wrong") |> json_response(401)
    assert ask(:post, @sessions, body, host.credential) |> json_response(401)
    refute_received {CommandStream, :command, _command}
    assert Infrastructure.list_operator_sessions() == []

    {id, _sent} = start!(host, "id")
    for path <- ["input", "keep_alive"], do: assert(ask(:post, "#{@sessions}/#{id}/#{path}", %{}, host.credential) |> json_response(401))
    assert ask(:get, "#{@sessions}/#{id}/output?after=0", %{}, host.credential) |> json_response(401)

    for {method, path} <- [post: "claim", get: "input?offset=0", post: "output", get: "stop", post: "end"] do
      body = %{claim: "c", number: 1, stream: "stdout", data: "", exit_status: 0}
      assert agent(other, method, "#{id}/#{path}", body) |> json_response(404)
      assert agent(%{host | credential: "wrong"}, method, "#{id}/#{path}", body) |> json_response(401)
    end
  end

  test "a command is claimed once, so one sent again after the agent restarted is not run twice", host do
    {id, _sent} = start!(host, "id")
    assert agent(host, :post, id <> "/claim", %{claim: "before"}) |> json_response(200)
    assert agent(host, :post, id <> "/claim", %{claim: "before"}) |> json_response(200)
    assert agent(host, :post, id <> "/claim", %{claim: "after a restart"}) |> json_response(409)
    assert agent(host, :post, "ssh_none/claim", %{claim: "x"}) |> json_response(404)
  end

  test "requests that say nothing sensible are refused", host do
    {id, _sent} = start!(host, "id")

    odd = [
      {"claim", %{}},
      {"output", %{stream: "stdin"}},
      {"output", %{stream: "stdout", number: 1}},
      {"output", %{stream: "stdout", number: -1, data: ""}},
      {"end", %{}}
    ]

    for {path, body} <- odd do
      assert agent(host, :post, "#{id}/#{path}", body) |> json_response(422)
    end

    assert agent(host, :get, id <> "/input?offset=x") |> json_response(422)
    assert cli(:post, "/#{id}/input", %{offset: 0, data: "not base64!"}) |> json_response(422)
    assert cli(:get, "/#{id}/output") |> json_response(422)
  end

  test "what can't be run says why, and nothing is recorded", host do
    ask_for = fn host, more -> cli(:post, "", Map.merge(%{host: host.name, command: "id", person: "tony"}, more)) |> refusal() end
    assert ask_for.(host, %{command: nil}) =~ "is a Linux host, which takes one command at a time, not a shell: symphony host ssh"
    assert ask_for.(host, %{command: HostSsh.screenshot_command()}) =~ "no desktop to take a picture of"
    for limit <- [0, 86_401, "1h"], do: assert(ask_for.(host, %{time_limit_seconds: limit}) == "The time limit is from 1 second to 24 hours.")

    older = host!("older-linux", %{host_commands: nil})
    assert ask_for.(older, %{}) =~ "older-linux's agent is older than host commands: update the agent."
    away = host!("away-linux")
    assert ask_for.(away, %{}) =~ ~r/^away-linux's agent is not connected to Symphony \(it last reported at .+\): try again/
    mac = host!("mac", %{agent_arch: "darwin-arm64", host_commands: nil})
    assert ask_for.(mac, %{time_limit_seconds: 5}) == "Only a command on a Linux host takes a time limit."
    windows = host!("windows", %{agent_arch: "windows-amd64", host_commands: nil})
    assert ask_for.(windows, %{}) == "windows is neither a Mac's host VM nor a Linux host: Symphony opens sessions on those only."
    assert Infrastructure.list_operator_sessions() == []
  end

  test "a command Symphony can't start is refused, its end recorded and its text in no log", host do
    down!(HostCommand.Carriers)
    ask_for = fn -> cli(:post, "", %{host: host.name, command: "echo a-secret-text", person: "tony"}) |> refusal() end
    log = capture_log(fn -> assert ask_for.() == "Symphony could not start the command, so it did not run: try again." end)
    refute log =~ "a-secret-text"

    assert [%{end_recorded: true, exit_status: 255, cause: "Symphony could not start the command, so it did not run: try again."}] =
             Infrastructure.list_operator_sessions()
  end

  test "nor is its text logged when it starts and can't be sent to its host", host do
    down!(CommandStream)
    request = %{session_id: "ssh_none", host_id: host.id, command: "echo a-secret-text", time_limit_seconds: 5}
    log = capture_log(fn -> assert {:error, "Symphony could not start the command" <> _rest} = HostCommand.start(request) end)
    refute log =~ "a-secret-text"
    assert GenServer.whereis(HostCommand.Carriers.name("ssh_none")) == nil
  end

  defp down!(child) do
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, child) end)
    :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, child)
  end

  test "Ctrl-C has the host stop the command; its output is dropped and its end recorded", host do
    {id, _sent} = start!(host, "sleep 900")
    agent(host, :post, id <> "/claim", %{claim: "c1"}) |> json_response(200)
    assert cli(:post, "/#{id}/end", %{exit_status: 130}) |> json_response(200)
    assert %{end_recorded: false} = session(id)
    assert %{"stop" => true} = agent(host, :get, id <> "/stop") |> json_response(200)
    assert agent(host, :post, id <> "/output", piece(1, "more")) |> json_response(200)
    assert agent(host, :post, id <> "/end", %{exit_status: 130, cause: "The command was interrupted, and ended on the host."}) |> json_response(200)
    until(fn -> session(id).end_recorded end)
    assert %{exit_status: 130, cause: "The command was interrupted, and ended on the host."} = session(id)

    # One no agent took is over at once, and can't be taken any more.
    {waiting, _sent} = start!(host, "id")
    assert cli(:post, "/#{waiting}/end", %{exit_status: 130}) |> json_response(200)
    until(fn -> session(waiting).end_recorded end)
    assert %{exit_status: 130, cause: "The command was interrupted before the host's agent took it" <> _rest} = session(waiting)
    assert agent(host, :post, waiting <> "/claim", %{claim: "c1"}) |> json_response(404)
    assert {:ok, []} = CommandStream.connect(host.id, nil)
  end

  @tag timings: [check_ms: 10, cli_silent_ms: 80]
  test "a CLI that is gone has the command stopped", host do
    {id, _sent} = start!(host, "sleep 900")
    agent(host, :post, id <> "/claim", %{claim: "c1"}) |> json_response(200)
    until(fn -> HostCommand.stop_asked(id, host.id) == {:ok, true} end)

    {waiting, _sent} = start!(host, "id")
    until(fn -> session(waiting).end_recorded end)
    assert %{exit_status: 130} = session(waiting)
  end

  @tag timings: [check_ms: 10, claim_ms: 60, agent_silent_ms: 60, keep_ended_ms: 100]
  test "an agent that never took it, or went silent, ends it with what is known", host do
    {id, _sent} = start!(host, "id")
    until(fn -> session(id).end_recorded end)
    assert %{exit_status: 255, cause: "The host's agent did not take the command within 0 seconds, so it did not run." <> _rest} = session(id)

    {lost, _sent} = start!(host, "id")
    agent(host, :post, lost <> "/claim", %{claim: "c1"}) |> json_response(200)
    until(fn -> session(lost).end_recorded end)
    assert %{exit_status: 255, cause: "Symphony lost the host's agent while the command ran: last heard at " <> rest} = session(lost)
    assert rest =~ "may have done part of its work. It is not run again."
    assert agent(host, :get, lost <> "/stop") |> json_response(404)
    # Its process goes once the CLI had time to read the end; its session then reads as ended.
    until(fn -> GenServer.whereis(HostCommand.Carriers.name(lost)) == nil end)
    assert cli(:post, "/#{lost}/end", %{exit_status: 255}) |> json_response(422)
  end

  @tag timings: [check_ms: 10, cli_silent_ms: 5_000, keep_ended_ms: 150]
  test "output not read yet stays after the command ended, for as long as its CLI is there", host do
    {id, _sent} = start!(host, "seq 10")
    agent(host, :post, id <> "/claim", %{claim: "c1"}) |> json_response(200)
    agent(host, :post, id <> "/output", piece(1, "the end of it")) |> json_response(200)
    agent(host, :post, id <> "/end", %{exit_status: 0}) |> json_response(200)

    # A pager: nothing read for three times as long as an ended command is kept, only a word that it is there.
    for _beat <- 1..15 do
      Process.sleep(30)
      assert cli(:post, "/#{id}/keep_alive") |> json_response(200)
    end

    assert %{"pieces" => [%{"number" => 1}], "ending" => %{"exit_status" => 0}} = cli(:get, "/#{id}/output?after=0") |> json_response(200)
    until(fn -> GenServer.whereis(HostCommand.Carriers.name(id)) == nil end)
  end

  @tag timings: [answer_ms: 50]
  test "a Symphony that is slow to answer is asked again: only a command that is gone is not found", host do
    {id, _sent} = start!(host, "id")
    agent(host, :post, id <> "/claim", %{claim: "c1"}) |> json_response(200)
    process = GenServer.whereis(HostCommand.Carriers.name(id))
    :sys.suspend(process)

    for conn <- [agent(host, :get, id <> "/stop"), agent(host, :get, id <> "/input?offset=0"), cli(:get, "/#{id}/output?after=0"), cli(:post, "/#{id}/keep_alive")] do
      assert %{"error" => %{"code" => "busy"}} = json_response(conn, 503)
    end

    # The person's end is gone: taken as soon as it can be.
    assert cli(:post, "/#{id}/end", %{exit_status: 130}) |> json_response(200)
    :sys.resume(process)
    assert %{"stop" => true} = agent(host, :get, id <> "/stop") |> json_response(200)

    # One that crashes under a request is asked again, and then is not there.
    :sys.suspend(process)
    asked = Task.async(fn -> HostCommand.keep_alive(id) end)
    Process.sleep(10)
    Process.exit(process, :kill)
    assert Task.await(asked) == :busy
    until(fn -> HostCommand.keep_alive(id) == :not_found end)
  end

  @tag timings: [answer_ms: 200]
  test "a ledger that is slow to write holds up no one", host do
    {id, _sent} = start!(host, "id")
    agent(host, :post, id <> "/claim", %{claim: "c1"}) |> json_response(200)
    test = self()

    # A transaction that holds the ledger's lock.
    writer =
      Task.async(fn ->
        Infrastructure.Store.write(fn ->
          :mnesia.write_lock_table(:symphony_run_store_ticket_events)
          send(test, :held)
          receive do: (:go_on -> {:ok, :ok, []})
        end)
      end)

    assert_receive :held, 2_000
    assert agent(host, :post, id <> "/end", %{exit_status: 0}) |> json_response(200)
    assert %{"ending" => %{"exit_status" => 0}} = cli(:get, "/#{id}/output?after=0") |> json_response(200)
    assert cli(:post, "/#{id}/end", %{exit_status: 0}) |> json_response(200)
    send(writer.pid, :go_on)
    Task.await(writer)
    until(fn -> session(id).end_recorded end)
  end

  test "an agent that declines it ends it, saying it did not run", host do
    {id, sent} = start!(host, "id")
    assert {:ok, _command} = Control.decline(host.id, sent.id, "unknown command type")

    assert %{"ending" => %{"exit_status" => 255, "cause" => "The host's agent declined the command, which did not run: unknown command type"}} =
             cli(:get, "/#{id}/output?after=0") |> json_response(200)

    assert :ok = HostCommand.declined("ssh_none", host.id, "x")
  end

  test "an end the ledger can't take is logged, and the person still reads it", host do
    {id, _sent} = start!(host, "id")
    agent(host, :post, id <> "/claim", %{claim: "c1"}) |> json_response(200)
    :ok = Infrastructure.OperatorSession.finish(id, 0, DateTime.utc_now())
    log = capture_log(fn -> agent(host, :post, id <> "/end", %{exit_status: 3}) |> json_response(200) && Process.sleep(200) end)
    assert log =~ "The end of host command #{id} was not recorded"
    assert %{"ending" => %{"exit_status" => 3}} = cli(:get, "/#{id}/output?after=0") |> json_response(200)
  end

  test "a crash's report holds none of the person's bytes" do
    state = %{request: %{session_id: "ssh_1", host_id: "hst_1"}, ending: nil, input: %{data: "a-secret"}}
    status = HostCommand.format_status(%{state: state, message: {:put_input, 0, "a-secret", false}, log: ["a-secret"], reason: :boom})
    refute inspect(status) =~ "a-secret"
    assert status.reason == :boom
  end
end
