defmodule SymphonyElixirWeb.VmSessionTest do
  # A person's live session on a VM (SymphonyElixir.Infrastructure.VmSession), through its two real sides over a
  # real server: the control API as the app's windows and `symphony vm shell` use it, the agent channel as the Go
  # agent does. Both long answers are read off the socket as they come.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{ControlToken, Infrastructure, TicketEvents}
  alias SymphonyElixir.Infrastructure.{CommandStream, Host, Store, VmSession}
  alias SymphonyElixir.Infrastructure.HostCommand.Carriers
  alias SymphonyElixir.RemoteRuns.Control
  alias SymphonyElixirWeb.VmSessionStream

  @endpoint SymphonyElixirWeb.Endpoint
  @server [plug: @endpoint, scheme: :http, ip: :loopback, port: 0, thousand_island_options: [shutdown_timeout: 10]]
  @sessions "/api/v1/control/infrastructure/sessions"

  setup context do
    :ok = RunStore.clear()
    Application.put_env(:symphony_elixir, :vm_session_timings, Map.get(context, :timings, []))
    Application.put_env(:symphony_elixir, :vm_session_keep_alive_ms, Map.get(context, :keep_alive_ms, 10_000))

    on_exit(fn ->
      RunStore.clear()
      Application.delete_env(:symphony_elixir, :vm_session_timings)
      Application.delete_env(:symphony_elixir, :vm_session_keep_alive_ms)
    end)

    endpoint_config =
      :symphony_elixir |> Application.get_env(SymphonyElixirWeb.Endpoint, []) |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
    server = start_supervised!({Bandit, @server})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    linux = host!("linux-1", %{agent_arch: "amd64"})
    mac = host!("mac-1", %{agent_arch: "darwin-arm64"})
    {:ok, []} = CommandStream.connect(linux.id, nil)
    {:ok, []} = CommandStream.connect(mac.id, nil)
    %{port: port, linux: linux, mac: mac}
  end

  defp host!(name, report) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, enrolled} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.0"})
    %{host: %{id: id}, agent_credential: credential} = enrolled
    host = %{id: id, credential: credential, name: name}
    usual = %{status: "live", services: %{}, machine: %{}, agent_version: "0.1.0", vm_sessions: true}
    ask(:post, "/agent/report", Map.merge(usual, report), credential) |> json_response(200)
    host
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

  defp person(path, body \\ %{}), do: ask(:post, @sessions <> path, body, control_token())
  defp agent_output(host, id, frames), do: ask(:post, "/agent/sessions/#{id}/output", %{frames: frames}, host.credential)

  defp open!(host, kind, more \\ %{}) do
    asked = Map.merge(%{vm: host.name, kind: kind, cols: 120, rows: 30, person: "tony"}, more)
    assert %{"session_id" => id, "host_id" => host_id, "name" => name} = person("", asked) |> json_response(200)
    assert {host_id, name} == {host.id, host.name}
    assert_receive {CommandStream, :command, %{type: "session.open", session_id: ^id} = sent}
    assert %{kind: ^kind, cols: 120, rows: 30} = sent
    {id, sent}
  end

  defp refusal(conn), do: (%{"error" => %{"message" => message}} = json_response(conn, 422)) && message

  # A long answer, read off the socket: {socket, what came so far}.
  defp stream!(port, path, token) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, "GET #{path} HTTP/1.1\r\nhost: 127.0.0.1\r\nauthorization: Bearer #{token}\r\n\r\n")
    [headers, body] = socket |> recv_until!("\r\n\r\n", "") |> String.split("\r\n\r\n", parts: 2)
    assert headers =~ "HTTP/1.1 200"
    assert headers =~ ~r/content-type: application\/x-ndjson/i
    {socket, body}
  end

  defp person_stream!(port, id, after_number \\ 0), do: stream!(port, "#{@sessions}/#{id}/output?after=#{after_number}", control_token())
  defp agent_stream!(port, host, id), do: stream!(port, "/agent/sessions/#{id}/input", host.credential)

  # The frames on the stream once `pattern` came, and the stream with them read.
  defp frames_until!({socket, buffer}, pattern) do
    buffer = recv_until!(socket, pattern, buffer)
    frames = ~r/^\{.*\}$/m |> Regex.scan(buffer) |> Enum.map(fn [json] -> Jason.decode!(json) end)
    {frames, {socket, ""}}
  end

  # Up to the end of a chunk: no frame is cut in two.
  defp recv_until!(socket, pattern, buffer) do
    if String.contains?(buffer, pattern) and String.ends_with?(buffer, "\r\n") do
      buffer
    else
      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, data} -> recv_until!(socket, pattern, buffer <> data)
        {:error, reason} -> flunk("no #{inspect(pattern)} on the stream (#{inspect(reason)}), got: #{inspect(buffer)}")
      end
    end
  end

  defp control_released?(id), do: :sys.get_state(GenServer.whereis(Carriers.name(id))).controlled == false

  defp session(id), do: Enum.find(Infrastructure.list_operator_sessions(), &(&1.session_id == id))

  defp until(check, tries \\ 300) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("it never came")
      true -> Process.sleep(10) && until(check, tries - 1)
    end
  end

  defp down!(child) do
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, child) end)
    :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, child)
  end

  test "a shell: sized at open and on each resize, what is typed reaches the VM, what it prints the person, and the ledger holds who and how it ended",
       %{port: port, linux: linux} do
    log =
      capture_log(fn ->
        {id, sent} = open!(linux, "shell")
        assert %{person: "tony", command: "shell", end_recorded: false} = session(id)

        # Typed before the agent attached: it waits, behind the size.
        assert person("/#{id}/input", %{input: Base.encode64("a-secret\r")}) |> json_response(200)
        {[size, typed], agent} = linux |> then(&agent_stream!(port, &1, id)) |> frames_until!("input")
        assert size == %{"size" => %{"cols" => 120, "rows" => 30}}
        assert Base.decode64!(typed["input"]) == "a-secret\r"
        # The agent's attach is its word that it has the command.
        assert {:ok, []} = CommandStream.connect(linux.id, nil)
        assert Control.acknowledge(linux.id, sent.id) == {:error, :not_found}

        reader = person_stream!(port, id)
        assert person("/#{id}/input", %{size: %{cols: 100, rows: 40}}) |> json_response(200)
        {[%{"size" => %{"cols" => 100, "rows" => 40}}], agent} = frames_until!(agent, "\"rows\":40")

        assert agent_output(linux, id, [%{output: Base.encode64("a-secret out")}]) |> json_response(200)
        {[%{"number" => 1, "output" => out}], reader} = frames_until!(reader, "\"number\":1")
        assert Base.decode64!(out) == "a-secret out"

        # One that comes back later reads only what it missed.
        late = person_stream!(port, id, 0)
        {[%{"number" => 1}], late} = frames_until!(late, "\"number\":1")
        # What comes after the end in the same send is dropped, a second end too.
        after_end = [%{output: Base.encode64("dropped")}, %{exit: 4}]
        assert agent_output(linux, id, [%{output: Base.encode64("more")}, %{exit: 3} | after_end]) |> json_response(200)
        {[%{"number" => 2}, %{"ended" => %{"exit_status" => 3, "cause" => nil}}], _reader} = frames_until!(reader, "ended")
        {[%{"number" => 2}, %{"ended" => _ending}], _late} = frames_until!(late, "ended")
        {[%{"end" => true}], _agent} = frames_until!(agent, "\"end\"")

        until(fn -> session(id).end_recorded end)
        assert %{exit_status: 3, cause: nil} = session(id)
        # Ended: what is kept is still read, and nothing more goes in.
        {frames, _after} = id |> then(&person_stream!(port, &1, 1)) |> frames_until!("ended")
        assert [%{"number" => 2}, %{"ended" => %{"exit_status" => 3}}] = frames
        assert %{"error" => %{"code" => "ended"}} = person("/#{id}/input", %{input: Base.encode64("x")}) |> json_response(409)
        assert person("/#{id}/end") |> json_response(200)
        assert %{"error" => %{"code" => "not_found"}} = agent_output(linux, id, [%{output: ""}]) |> json_response(404)
      end)

    refute log =~ "a-secret"
    refute inspect(Infrastructure.events()) =~ "a-secret"
  end

  test "what can't be opened says why, and what makes no sense is refused", %{linux: linux, mac: mac} do
    assert person("", %{vm: "nowhere", kind: "shell", cols: 80, rows: 24, person: "tony"}) |> refusal() =~ "nowhere"
    assert person("", %{vm: linux.name, kind: "watch", cols: 80, rows: 24, person: "tony"}) |> refusal() =~ "is not a Mac's VM"
    assert person("", %{vm: linux.name, kind: "desktop", cols: 80, rows: 24, person: "tony"}) |> refusal() == "A session is a shell or a watch."
    assert person("", %{vm: linux.name, kind: "shell", cols: 0, rows: 24, person: "tony"}) |> refusal() =~ "1 to 1000"
    assert person("", %{vm: linux.name, kind: "shell", cols: "80", rows: 24, person: "tony"}) |> refusal() =~ "1 to 1000"
    assert %{"error" => %{"code" => "invalid"}} = person("", %{vm: linux.name, kind: "shell"}) |> json_response(422)

    older = host!("linux-old", %{agent_arch: "amd64", vm_sessions: nil})
    assert person("", %{vm: older.name, kind: "shell", cols: 80, rows: 24, person: "tony"}) |> refusal() =~ "older than live sessions"
    :ok = CommandStream.disconnect(mac.id)
    assert person("", %{vm: mac.name, kind: "shell", cols: 80, rows: 24, person: "tony"}) |> refusal() =~ "is not connected to Symphony"
    assert Infrastructure.list_operator_sessions() == []

    assert %{"error" => %{"code" => "not_found"}} = person("/vms_unknown/input", %{input: ""}) |> json_response(404)
    assert %{"error" => %{"code" => "not_found"}} = person("/vms_unknown/end") |> json_response(404)
    assert %{"error" => %{"code" => "invalid"}} = ask(:get, "#{@sessions}/vms_unknown/output?after=x", nil, control_token()) |> json_response(422)
    assert %{"error" => %{"code" => "invalid"}} = ask(:get, "#{@sessions}/vms_unknown/output?after=-1", nil, control_token()) |> json_response(422)
    assert %{"error" => %{"code" => "not_found"}} = ask(:get, "#{@sessions}/vms_unknown/output", nil, control_token()) |> json_response(404)
    assert %{"error" => %{"code" => "not_found"}} = ask(:get, "/agent/sessions/vms_unknown/input", nil, linux.credential) |> json_response(404)
    assert %{"error" => %{"code" => "invalid"}} = ask(:post, "/agent/sessions/vms_unknown/output", %{}, linux.credential) |> json_response(422)
  end

  test "only the session's own VM carries it, and frames that make no sense are refused", %{port: port, linux: linux, mac: mac} do
    {id, _sent} = open!(linux, "shell")
    assert %{"error" => %{"code" => "not_found"}} = ask(:get, "/agent/sessions/#{id}/input", nil, mac.credential) |> json_response(404)
    assert %{"error" => %{"code" => "not_found"}} = agent_output(mac, id, [%{output: ""}]) |> json_response(404)
    assert %{"error" => %{"code" => "invalid"}} = agent_output(linux, id, [%{output: 1}]) |> json_response(422)
    assert %{"error" => %{"code" => "invalid"}} = agent_output(linux, id, [%{desktop: %{busy: true}}]) |> json_response(422)
    assert %{"error" => %{"code" => "invalid"}} = agent_output(linux, id, [%{exit: -1}]) |> json_response(422)

    refused = [%{input: "not base64!"}, %{input: "", more: 1}, %{size: %{cols: 0, rows: 1}}]
    not_a_shells = [%{control: "take", confirmed: true}, %{control: "release"}, %{nothing: 1}]

    for frame <- refused ++ not_a_shells do
      assert %{"error" => %{"code" => "invalid"}} = person("/#{id}/input", frame) |> json_response(422)
    end

    # A second stream of the agent takes the first one's place.
    {[%{"size" => _size}], _first} = linux |> then(&agent_stream!(port, &1, id)) |> frames_until!("size")
    {[%{"size" => _size}], second} = linux |> then(&agent_stream!(port, &1, id)) |> frames_until!("size")
    assert person("/#{id}/input", %{input: Base.encode64("ls")}) |> json_response(200)
    {[%{"input" => _typed}], _second} = frames_until!(second, "input")
    assert person("/#{id}/end") |> json_response(200)
    until(fn -> session(id).end_recorded end)
    assert %{exit_status: 0, cause: "The person closed the session."} = session(id)
  end

  test "watch: pictures and the desktop's state reach the window; control needs the person's word, and is recorded on the run's ticket until given back",
       %{port: port, mac: mac} do
    :ok = RunStore.put_run_spec("run-qa", %{run_id: "run-qa", host_id: mac.id, ticket: %{repo_key: "web", issue_id: "issue-qa"}})
    {id, _sent} = open!(mac, "watch", %{run_id: "run-qa"})
    reader = person_stream!(port, id)
    # A watch's stream is told who holds the desktop after its size: no one yet.
    {[_size, %{"control" => "release"}], agent} = mac |> then(&agent_stream!(port, &1, id)) |> frames_until!("release")

    event = %{event: %{type: "down", x: 0.5, y: 0.5}}
    assert %{"error" => %{"code" => "invalid"}} = person("/#{id}/input", event) |> json_response(422)
    assert %{"error" => %{"code" => "invalid"}} = person("/#{id}/input", %{control: "take"}) |> json_response(422)
    assert %{"error" => %{"code" => "invalid"}} = person("/#{id}/input", %{input: Base.encode64("x")}) |> json_response(422)
    assert person("/#{id}/input", %{control: "take", confirmed: true}) |> json_response(200)
    assert person("/#{id}/input", %{control: "take", confirmed: true}) |> json_response(200)
    assert person("/#{id}/input", event) |> json_response(200)
    assert %{"error" => %{"code" => "invalid"}} = person("/#{id}/input", %{event: %{type: "teleport"}}) |> json_response(422)
    # A take while held goes again (the window asks when it shows no control); the agent takes it once.
    {[%{"control" => "take"}, %{"control" => "take"}, %{"event" => %{"type" => "down"}}], agent} = frames_until!(agent, "\"down\"")

    desktop = %{desktop: %{run_waiting: true, controlled: true}}
    frames = [%{picture: Base.encode64("jpeg-1")}, desktop, %{picture: Base.encode64("jpeg-2")}]
    assert agent_output(mac, id, frames) |> json_response(200)
    # Woken by the first, the window reads what is kept: of pictures, only the newest.
    {[%{"number" => 2, "desktop" => %{"run_waiting" => true}}, %{"number" => 3}], reader} = frames_until!(reader, "\"number\":3")
    # Of pictures only the last is kept for a window that comes back.
    {kept, late} = id |> then(&person_stream!(port, &1)) |> frames_until!("\"number\":3")
    assert [%{"number" => 2}, %{"number" => 3, "picture" => _jpeg}] = kept

    assert person("/#{id}/input", %{control: "release"}) |> json_response(200)
    assert person("/#{id}/input", %{control: "release"}) |> json_response(200)
    {[%{"control" => "release"}], agent} = frames_until!(agent, "release")

    # The window's connection lost: control is let go as soon as a frame to it finds it gone.
    assert person("/#{id}/input", %{control: "take", confirmed: true}) |> json_response(200)
    {[%{"control" => "take"}], agent} = frames_until!(agent, "take")
    :gen_tcp.close(elem(reader, 0))
    :gen_tcp.close(elem(late, 0))
    picture = [%{picture: Base.encode64("jpeg-3")}]
    until(fn -> (agent_output(mac, id, picture) |> json_response(200) && false) || control_released?(id) end)
    {[%{"control" => "release"}], agent} = frames_until!(agent, "release")

    # Closing the window while holding it.
    assert person("/#{id}/input", %{control: "take", confirmed: true}) |> json_response(200)
    assert person("/#{id}/end") |> json_response(200)
    {[%{"control" => "take"}, %{"control" => "release"}, %{"end" => true}], _agent} = frames_until!(agent, "\"end\"")

    events = TicketEvents.query("issue-qa", types: ["desktop.control_taken", "desktop.control_released"])

    assert Enum.map(events, &{&1.type, &1.payload[:why]}) == [
             {"desktop.control_taken", nil},
             {"desktop.control_released", "person"},
             {"desktop.control_taken", nil},
             {"desktop.control_released", "connection"},
             {"desktop.control_taken", nil},
             {"desktop.control_released", "closed"}
           ]

    assert Enum.all?(events, &(&1.payload.run_id == "run-qa" and &1.payload.session_id == id and &1.payload.host_id == mac.id))
    assert %{actor: %{kind: :person, name: "tony"}} = hd(events)
  end

  test "on a Mac that gives each ticket a VM, a session opens from a run that is on it, by the run or by its ticket's name", %{mac: vm} do
    {:ok, _host, []} =
      Store.write(fn ->
        {:ok, host} = Store.update(Host, vm.id, %{kind: "machine"}, DateTime.utc_now())
        {:ok, host, []}
      end)

    ticket = %{repo_key: "web", issue_id: "issue-qa", identifier: "WEB-7"}
    :ok = RunStore.put_run_spec("run-qa", %{run_id: "run-qa", host_id: vm.id, ticket: ticket})
    :ok = RunStore.put_run_spec("run-away", %{run_id: "run-away", host_id: "hst_other", ticket: %{ticket | identifier: "WEB-8"}})

    assert {_id, %{run_id: "run-qa"}} = open!(vm, "watch", %{run_id: "run-qa"})
    assert %{"host_id" => host_id} = person("", %{vm: "WEB-7", kind: "shell", cols: 120, rows: 30, person: "tony"}) |> json_response(200)
    assert host_id == vm.id
    assert_receive {CommandStream, :command, %{type: "session.open", kind: "shell", run_id: "run-qa"}}

    for more <- [%{}, %{run_id: "run-away"}, %{run_id: "run-ended"}] do
      asked = Map.merge(%{vm: vm.name, kind: "shell", cols: 80, rows: 24, person: "tony"}, more)
      assert person("", asked) |> refusal() =~ "gives each ticket a VM of its own: open the session with the ticket's name"
    end
  end

  test "a session that ends while a person holds control gives it back; one opened from no run records nothing on a ticket", %{port: port, mac: mac} do
    :ok = RunStore.put_run_spec("run-elsewhere", %{run_id: "run-elsewhere", host_id: "hst_other", ticket: %{repo_key: "web", issue_id: "issue-elsewhere"}})
    {id, _sent} = open!(mac, "watch", %{run_id: "run-elsewhere"})
    assert person("/#{id}/input", %{control: "take", confirmed: true}) |> json_response(200)
    {[_size, %{"control" => "take"}], _agent} = mac |> then(&agent_stream!(port, &1, id)) |> frames_until!("take")
    assert agent_output(mac, id, [%{exit: 255, cause: String.duplicate("c", 600)}]) |> json_response(200)
    until(fn -> session(id).end_recorded end)
    assert String.length(session(id).cause) == 500
    assert TicketEvents.query("issue-elsewhere", types: ["desktop.control_taken", "desktop.control_released"]) == []

    :ok = RunStore.put_run_spec("run-qa", %{run_id: "run-qa", host_id: mac.id, ticket: %{repo_key: "web", issue_id: "issue-qa"}})
    {ended, _sent} = open!(mac, "watch", %{run_id: "run-qa"})
    assert person("/#{ended}/input", %{control: "take", confirmed: true}) |> json_response(200)
    assert agent_output(mac, ended, [%{exit: 0}]) |> json_response(200)
    until(fn -> TicketEvents.query("issue-qa", types: ["desktop.control_released"]) != [] end)
    assert [%{payload: %{why: "ended"}}] = TicketEvents.query("issue-qa", types: ["desktop.control_released"])
  end

  test "the window picks the whole desktop or the app's window; control the VM can't give is told and recorded as given back",
       %{port: port, mac: mac} do
    :ok = RunStore.put_run_spec("run-qa", %{run_id: "run-qa", host_id: mac.id, ticket: %{repo_key: "web", issue_id: "issue-qa"}})
    {id, _sent} = open!(mac, "watch", %{run_id: "run-qa"})
    assert person("/#{id}/input", %{view: "app"}) |> json_response(200)
    assert %{"error" => %{"code" => "invalid"}} = person("/#{id}/input", %{view: "window"}) |> json_response(422)
    assert person("/#{id}/input", %{control: "take", confirmed: true}) |> json_response(200)
    {[_size, %{"view" => "app"}, %{"control" => "take"}], _agent} = mac |> then(&agent_stream!(port, &1, id)) |> frames_until!("take")

    refused = %{desktop: %{run_waiting: false, controlled: false, refusal: "this VM has no input helper"}}
    assert %{"error" => %{"code" => "invalid"}} = agent_output(mac, id, [%{desktop: %{refusal: 1}}]) |> json_response(422)
    assert agent_output(mac, id, [refused]) |> json_response(200)
    {[%{"desktop" => %{"refusal" => "this VM has no input helper"}}], _reader} = id |> then(&person_stream!(port, &1)) |> frames_until!("refusal")
    events = TicketEvents.query("issue-qa", types: ["desktop.control_taken", "desktop.control_released"])
    assert Enum.map(events, &{&1.type, &1.payload[:why]}) == [{"desktop.control_taken", nil}, {"desktop.control_released", "refused"}]
    # Told again, nothing more is recorded.
    assert agent_output(mac, id, [refused]) |> json_response(200)
    assert length(TicketEvents.query("issue-qa", types: ["desktop.control_released"])) == 1
  end

  test "a note while the person holds the desktop leaves control theirs: the window shows it, their events still go, and they can give it back",
       %{port: port, mac: mac} do
    :ok = RunStore.put_run_spec("run-qa", %{run_id: "run-qa", host_id: mac.id, ticket: %{repo_key: "web", issue_id: "issue-qa"}})
    {id, _sent} = open!(mac, "watch", %{run_id: "run-qa"})
    reader = person_stream!(port, id)
    assert person("/#{id}/input", %{control: "take", confirmed: true}) |> json_response(200)
    {[_size, %{"control" => "take"}], agent} = mac |> then(&agent_stream!(port, &1, id)) |> frames_until!("take")

    note = %{desktop: %{run_waiting: false, controlled: true, notice: "While you control the desktop, the window shows all of it."}}
    assert %{"error" => %{"code" => "invalid"}} = agent_output(mac, id, [%{desktop: %{notice: 1}}]) |> json_response(422)
    assert agent_output(mac, id, [note]) |> json_response(200)
    {[%{"desktop" => %{"notice" => "While you control" <> _rest}}], _reader} = frames_until!(reader, "notice")
    refute control_released?(id)
    assert person("/#{id}/input", %{event: %{type: "down", x: 0.5, y: 0.5}}) |> json_response(200)
    assert person("/#{id}/input", %{control: "release"}) |> json_response(200)
    {[%{"event" => _event}, %{"control" => "release"}], _agent} = frames_until!(agent, "release")

    events = TicketEvents.query("issue-qa", types: ["desktop.control_taken", "desktop.control_released"])
    assert Enum.map(events, &{&1.type, &1.payload[:why]}) == [{"desktop.control_taken", nil}, {"desktop.control_released", "person"}]
  end

  # The desktop frames as the agent writes them (its own contract test reads the same file): what each does to control.
  test "the agent's desktop frames are read as the agent means them", %{port: port, mac: mac} do
    contract = "test/fixtures/vm_session/desktop_frames.json" |> File.read!() |> Jason.decode!()

    for %{"what" => what, "desktop" => desktop, "controlled_after" => controlled_after} <- contract do
      {id, _sent} = open!(mac, "watch")
      assert person("/#{id}/input", %{control: "take", confirmed: true}) |> json_response(200)
      {[_size, %{"control" => "take"}], _agent} = mac |> then(&agent_stream!(port, &1, id)) |> frames_until!("take")
      assert agent_output(mac, id, [%{desktop: desktop}]) |> json_response(200), what
      assert control_released?(id) == not controlled_after, what
      assert person("/#{id}/end") |> json_response(200)
    end
  end

  test "an agent's stream that comes back is told who holds the desktop, as the one it replaces may have lost it",
       %{port: port, mac: mac} do
    {id, _sent} = open!(mac, "watch")
    {[_size, %{"control" => "release"}], first} = mac |> then(&agent_stream!(port, &1, id)) |> frames_until!("release")
    assert person("/#{id}/input", %{control: "take", confirmed: true}) |> json_response(200)
    {[%{"control" => "take"}], first} = frames_until!(first, "take")
    {[_size, %{"control" => "take"}], _again} = mac |> then(&agent_stream!(port, &1, id)) |> frames_until!("take")
    :gen_tcp.close(elem(first, 0))
  end

  test "both streams end with a session whose process went: the window is told it was lost, the agent to end it",
       %{port: port, linux: linux} do
    {id, _sent} = open!(linux, "shell")
    reader = person_stream!(port, id)
    {_size, agent} = linux |> then(&agent_stream!(port, &1, id)) |> frames_until!("size")
    process = GenServer.whereis(Carriers.name(id))
    Process.exit(process, :kill)
    {[%{"end" => true}], _agent} = frames_until!(agent, "\"end\"")
    {[%{"ended" => %{"exit_status" => 255, "cause" => "Symphony lost the session."}}], _reader} = frames_until!(reader, "ended")
  end

  test "a control the ticket's record can't take is logged, and control still goes", %{mac: mac} do
    :ok = RunStore.put_run_spec("run-qa", %{run_id: "run-qa", host_id: mac.id, ticket: %{repo_key: " ", issue_id: "issue-qa"}})
    {id, _sent} = open!(mac, "watch", %{run_id: "run-qa"})
    log = capture_log(fn -> assert person("/#{id}/input", %{control: "take", confirmed: true}) |> json_response(200) end)
    assert log =~ "Desktop control was not recorded session_id=#{id}"
  end

  @tag keep_alive_ms: 20
  test "a quiet stream says it is there", %{port: port, linux: linux} do
    {id, _sent} = open!(linux, "shell")
    {[%{} = empty], _reader} = id |> then(&person_stream!(port, &1)) |> frames_until!("{}\n")
    assert empty == %{}
    # One whose reader went is over at its next word.
    {socket, _body} = person_stream!(port, id)
    :gen_tcp.close(socket)
    Process.sleep(60)
    assert person("/#{id}/end") |> json_response(200)
  end

  test "output nobody read yet waits up to a megabyte, the oldest dropped first", %{port: port, linux: linux} do
    {id, _sent} = open!(linux, "shell")
    piece = Base.encode64(String.duplicate("x", 400_000))
    assert agent_output(linux, id, for(_n <- 1..4, do: %{output: piece})) |> json_response(200)
    {frames, _reader} = id |> then(&person_stream!(port, &1)) |> frames_until!("\"number\":4")
    assert Enum.map(frames, & &1["number"]) == [3, 4]
  end

  test "a reader that is slow is woken once, not sent every frame: its mailbox stays one message however much comes",
       %{port: port, linux: linux} do
    {id, _sent} = open!(linux, "shell")
    assert {:ok, []} = VmSession.follow(id, 0)
    frames = for n <- 1..50, do: %{output: Base.encode64("line #{n}")}
    assert agent_output(linux, id, frames) |> json_response(200)
    assert agent_output(linux, id, frames) |> json_response(200)
    {:messages, messages} = Process.info(self(), :messages)
    assert Enum.filter(messages, &match?({:vm_session, _frame}, &1)) == [{:vm_session, :more}]
    # Woken, it reads what is kept after its last frame, and is woken again by the next.
    assert {:ok, kept} = VmSession.follow(id, 99)
    assert [%{"number" => 100}] = kept
    assert_received {:vm_session, :more}
    assert agent_output(linux, id, [%{exit: 0}]) |> json_response(200)
    assert_receive {:vm_session, :more}
    assert {:ok, [%{"ended" => %{exit_status: 0}}]} = VmSession.follow(id, 100)

    # Through the real stream, a reader reads them all, in order.
    {read, _reader} = id |> then(&person_stream!(port, &1)) |> frames_until!("ended")
    assert Enum.map(read, & &1["number"]) == Enum.to_list(1..100) ++ [nil]
  end

  test "a window that reconnects after the last frame it read is sent only what came after it", %{port: port, linux: linux} do
    {id, _sent} = open!(linux, "shell")
    assert agent_output(linux, id, [%{output: Base.encode64("one")}, %{output: Base.encode64("two")}]) |> json_response(200)
    # Nothing newer than frame 2 is kept, so the stream starts empty and is woken by the next frame.
    reader = person_stream!(port, id, 2)
    assert agent_output(linux, id, [%{output: Base.encode64("three")}]) |> json_response(200)
    {read, _reader} = frames_until!(reader, "\"number\":3")
    assert Enum.map(read, & &1["number"]) == [3]
  end

  @tag timings: [check_ms: 10, attach_ms: 60, person_silent_ms: 60_000, keep_ended_ms: 100]
  test "an agent that never opened it ends it with what is known", %{linux: linux} do
    {id, _sent} = open!(linux, "shell")
    until(fn -> session(id).end_recorded end)
    assert %{exit_status: 255, cause: "The VM's agent did not open the session within 0 seconds."} = session(id)
    until(fn -> GenServer.whereis(Carriers.name(id)) == nil end)
  end

  @tag timings: [check_ms: 10, person_silent_ms: 60_000]
  @tag keep_alive_ms: 20
  test "an agent that went silent ends it with what is known", %{port: port, linux: linux} do
    {lost, _sent} = open!(linux, "shell")
    {socket, _body} = agent_stream!(port, linux, lost)
    # Only once it is open: a session not open yet is silent too.
    :sys.replace_state(Carriers.name(lost), &put_in(&1.timings.agent_silent_ms, 60))
    Process.sleep(100)
    :gen_tcp.close(socket)
    assert agent_output(linux, lost, []) |> json_response(200)
    until(fn -> session(lost).end_recorded end)
    assert %{exit_status: 255, cause: "Symphony lost the VM's agent: its connection for the session was gone for 0 seconds."} = session(lost)
  end

  @tag timings: [check_ms: 10, person_silent_ms: 60]
  test "a window that is gone ends it", %{linux: linux} do
    {id, _sent} = open!(linux, "shell")
    until(fn -> session(id).end_recorded end)
    assert %{exit_status: 0, cause: "The connection to the person's window was lost."} = session(id)
  end

  test "an agent that declines it ends it, saying why", %{linux: linux} do
    {id, sent} = open!(linux, "shell")
    assert {:ok, _command} = Control.decline(linux.id, sent.id, "unknown command type")
    until(fn -> session(id).end_recorded end)
    assert %{exit_status: 255, cause: "The VM's agent declined the session: unknown command type"} = session(id)
    assert VmSession.end_with_decline("vms_none", linux.id, "x") == :ok
  end

  @tag timings: [answer_ms: 50]
  test "a session that is slow to answer is busy", %{linux: linux} do
    {id, _sent} = open!(linux, "shell")
    process = GenServer.whereis(Carriers.name(id))
    :sys.suspend(process)
    assert %{"error" => %{"code" => "busy"}} = person("/#{id}/input", %{input: ""}) |> json_response(503)
    :sys.resume(process)
  end

  test "one Symphony can't start is refused, its end recorded", %{linux: linux} do
    down!(Carriers)

    log =
      capture_log(fn ->
        assert person("", %{vm: linux.name, kind: "shell", cols: 80, rows: 24, person: "tony"}) |> refusal() =~ "could not send the session"
      end)

    assert log =~ "The VM session did not start"
    assert log =~ "reason=:down"
    assert [%{end_recorded: true, exit_status: 255}] = Infrastructure.list_operator_sessions()
  end

  test "nor does it start without the command stream", %{linux: linux} do
    down!(CommandStream)
    state = %{session_id: "vms_no_stream", host_id: linux.id, kind: "shell", person: "tony", cols: 80, rows: 24, run: nil}
    assert {:error, _reason} = Carriers.start_child({VmSession, state})
  end

  test "a session ends all the same with its command stream gone; a stream of a session already gone says so at once",
       %{linux: linux} do
    {id, _sent} = open!(linux, "shell")
    down!(CommandStream)
    assert person("/#{id}/end") |> json_response(200)
    until(fn -> session(id).end_recorded end)

    gone = %{"ended" => %{"exit_status" => VmSession.lost_status(), "cause" => "Symphony lost the session."}}
    conn = VmSessionStream.stream(build_conn(), [], :vm_session, &Map.has_key?(&1, "ended"), {VmSession.find_process("vms_gone"), gone})
    assert Phoenix.ConnTest.response(conn, 200) == Jason.encode!(gone) <> "\n"
  end

  test "a woken stream asks again while its session is busy, and says it was lost once the session is gone" do
    session = spawn(fn -> Process.sleep(:infinity) end)
    gone = %{"ended" => %{"exit_status" => 255, "cause" => "Symphony lost the session."}}
    {:ok, answers} = Agent.start_link(fn -> [:busy, {:ok, [%{"number" => 4, "output" => "eA=="}]}, :not_found] end)
    read_after = fn _sent -> Agent.get_and_update(answers, fn [answer | rest] -> {answer, rest} end) end
    send(self(), {:more_test, :more})
    send(self(), {:more_test, :more})
    conn = VmSessionStream.stream(build_conn(), [], :more_test, &Map.has_key?(&1, "ended"), {session, gone}, read_after)
    assert Phoenix.ConnTest.response(conn, 200) == ~s({"number":4,"output":"eA=="}\n) <> Jason.encode!(gone) <> "\n"
    Process.exit(session, :kill)
  end

  test "an end the ledger can't take is logged" do
    log =
      capture_log(fn ->
        state = %{session_id: "vms_no_ledger", host_id: "hst_none", kind: "shell", person: "tony", cols: 80, rows: 24, run: nil}
        {:ok, []} = CommandStream.connect("hst_none", nil)
        {:ok, _pid} = Carriers.start_child({VmSession, state})
        assert VmSession.finish("vms_no_ledger") == :ok
        Process.sleep(200)
      end)

    assert log =~ "The end of VM session vms_no_ledger was not recorded"
  end

  test "a crash's report holds none of the person's bytes" do
    state = %{session_id: "vms_1", host_id: "hst_1", kind: "shell", ending: nil, waiting: [%{"input" => "a-secret"}]}
    status = VmSession.format_status(%{state: state, message: {:put_input, %{"input" => "a-secret"}}, log: ["a-secret"], reason: :boom})
    refute inspect(status) =~ "a-secret"
    assert status.reason == :boom
    assert VmSession.kinds() == ["shell", "watch"]
  end
end
