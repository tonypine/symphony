defmodule SymphonyElixir.Runner.RuntimesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.{ReportBuffer, Runtimes}

  setup do
    root = Path.join(System.tmp_dir!(), "rt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root, socket: Path.join(root, "agent.sock"), home: Path.join(root, "home"), workspace: root}
  end

  # A host agent on `socket` that tells the test its request and answers it with `answer`.
  defp serve(socket, answer) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    test = self()

    acceptor =
      spawn_link(fn ->
        {:ok, connection} = :gen_tcp.accept(listener)
        send(test, {:request, read_request(connection, "")})
        :ok = :gen_tcp.send(connection, answer)
        :gen_tcp.close(connection)
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
  end

  defp read_request(connection, buffer) do
    with [head, body] <- :binary.split(buffer, "\r\n\r\n"),
         [_line, length] <- Regex.run(~r/Content-Length: (\d+)/, head),
         true <- byte_size(body) >= String.to_integer(length) do
      %{line: head |> String.split("\r\n") |> hd(), body: Jason.decode!(body)}
    else
      _incomplete ->
        {:ok, data} = :gen_tcp.recv(connection, 0, 2_000)
        read_request(connection, buffer <> data)
    end
  end

  defp ok_answer, do: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}"

  defp runner(result) do
    test = self()

    fn command, workspace, timeout ->
      send(test, {:ran, command, workspace, timeout})
      result
    end
  end

  defp decode(answer), do: Jason.decode!(answer["output"])

  test "the tool has a name and a spec that requires a tool and a version" do
    assert Runtimes.tool_name() == "runtime_add"
    spec = Runtimes.tool_spec()
    assert spec["name"] == "runtime_add"
    assert spec["inputSchema"]["required"] == ["tool", "version"]
  end

  test "the env file lives in the sandbox user's config", %{home: home} do
    assert Runtimes.env_file(home) == Path.join(home, ".config/symphony/runtimes.sh")
    assert Runtimes.env_file() == Path.join(System.user_home!(), ".config/symphony/runtimes.sh")
  end

  test "activate writes every runtime added so far into the env file", %{home: home} do
    assert Runtimes.activate(%{"node" => "24"}, home) == :ok
    assert Runtimes.activate(%{"python" => "3.12", "node" => "22"}, home) == :ok

    assert File.read!(Runtimes.env_file(home)) == ~s[eval "$(mise env -s bash node@22 python@3.12 2>/dev/null)"\n]
    assert home |> Path.join(".config/symphony/runtimes.json") |> File.read!() |> Jason.decode!() == %{"node" => "22", "python" => "3.12"}
    # What every command of the run reads (`Prepare.in_runtimes/3`).
    assert Runtimes.added(home) == %{"node" => "22", "python" => "3.12"}
  end

  test "a run that added no runtime has none added", %{home: home} do
    assert Runtimes.added(home) == %{}
  end

  test "the env file exports the run's variables after its runtimes, each set in place of the last", %{home: home} do
    assert Runtimes.variables(home) == %{}
    assert Runtimes.set_variables(%{"REDIS_URL" => "redis://redis:6379", "NOTE" => "it's", "not.a.name" => "x"}, home) == :ok
    assert File.read!(Runtimes.env_file(home)) == "export NOTE='it'\\''s'\nexport REDIS_URL='redis://redis:6379'\n"
    assert Runtimes.variables(home) == %{"REDIS_URL" => "redis://redis:6379", "NOTE" => "it's", "not.a.name" => "x"}

    assert Runtimes.activate(%{"node" => "24"}, home) == :ok
    assert Runtimes.set_variables(%{"DATABASE_URL" => "postgres://postgres@postgres:5432/postgres"}, home) == :ok

    assert File.read!(Runtimes.env_file(home)) ==
             ~s[eval "$(mise env -s bash node@24 2>/dev/null)"\nexport DATABASE_URL='postgres://postgres@postgres:5432/postgres'\n]

    assert Runtimes.set_variables(%{}, home) == :ok
    assert File.read!(Runtimes.env_file(home)) == ~s[eval "$(mise env -s bash node@24 2>/dev/null)"\n]

    File.write!(Path.join(home, "blocked"), "")
    assert {:error, "the agent's variables could not be written: " <> _reason} = Runtimes.set_variables(%{}, Path.join(home, "blocked"))
  end

  test "activate starts over from a list of runtimes it cannot read", %{home: home} do
    known = Path.join(home, ".config/symphony/runtimes.json")
    File.mkdir_p!(Path.dirname(known))

    for garbage <- ["not json", "[1]"] do
      File.write!(known, garbage)
      assert Runtimes.activate(%{"go" => "1.23"}, home) == :ok
      assert known |> File.read!() |> Jason.decode!() == %{"go" => "1.23"}
    end
  end

  test "activate says when the agent's runtimes cannot be written", %{root: root} do
    blocker = Path.join(root, "file")
    File.write!(blocker, "")

    assert {:error, "the agent's runtimes could not be written: " <> _reason} = Runtimes.activate(%{"node" => "24"}, blocker)
  end

  test "an installed runtime is asked of the host, installed from its cache and activated", %{socket: socket, home: home, workspace: workspace} do
    serve(socket, ok_answer())

    answer = Runtimes.call(socket, workspace, %{"tool" => "node", "version" => "24"}, command_runner: runner({:ok, {"", 0}}), home: home)

    assert answer["success"] == true
    assert %{"installed" => "node@24", "next" => next} = decode(answer)
    assert next =~ "manifest.yml"
    assert_received {:request, %{line: "POST /run/runtime HTTP/1.1", body: %{"tool" => "node", "version" => "24"}}}
    assert_received {:ran, command, ^workspace, _timeout}
    assert command =~ "mise install node@24"
    assert File.read!(Runtimes.env_file(home)) =~ "node@24"
  end

  test "an installed runtime is reported to Symphony as runtime.added", %{socket: socket, home: home, workspace: workspace} do
    serve(socket, ok_answer())
    buffer = :"runtimes_buffer_#{System.unique_integer([:positive])}"
    start_supervised!({ReportBuffer, directory: Path.join(home, "buffer"), name: buffer}, id: buffer)

    Runtimes.call(socket, workspace, %{"tool" => "go", "version" => "1.23"}, command_runner: runner({:ok, {"", 0}}), home: home, report_buffer: buffer)

    assert [%{"type" => "runtime.added", "payload" => %{"runtime" => "go@1.23"}}] = ReportBuffer.journal(buffer)
  end

  test "the default command runs in the workspace with the sandbox user's home", %{socket: socket, home: home, workspace: workspace} do
    serve(socket, ok_answer())

    answer = Runtimes.call(socket, workspace, %{"tool" => "symphony-no-such-tool", "version" => "0"}, home: home)

    assert answer["success"] == false
    assert %{"error" => %{"code" => "runtime_not_installed", "detail" => "mise could not install symphony-no-such-tool@0 from the host's cache (exit " <> _rest}} = decode(answer)
    assert File.dir?(Runtimes.mise_cache(home))
  end

  test "mise's cache is in Library/Caches on a Mac and in .cache elsewhere" do
    assert Runtimes.mise_cache("/Users/run", {:unix, :darwin}) == "/Users/run/Library/Caches/mise"
    assert Runtimes.mise_cache("/home/run", {:unix, :linux}) == "/home/run/.cache/mise"
  end

  test "a host that does not install the runtime fails the call", %{socket: socket, home: home, workspace: workspace} do
    serve(socket, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 9\r\n\r\n no luck \n")

    answer = Runtimes.call(socket, workspace, %{"tool" => "node", "version" => "99"}, command_runner: runner({:ok, {"", 0}}), home: home)

    assert answer["success"] == false
    assert decode(answer)["error"]["detail"] == "The host did not install node@99 (502): no luck"
    refute_received {:ran, _command, _workspace, _timeout}
  end

  test "a sandbox with no host agent socket fails the call, before anything runs or is written", %{workspace: workspace} do
    answer = Runtimes.call(nil, workspace, nil)

    assert answer["success"] == false
    assert decode(answer)["error"]["detail"] =~ "The host agent could not be asked"
  end

  test "a mise that fails, times out or cannot run fails the call", %{socket: socket, home: home, workspace: workspace} do
    arguments = %{"tool" => "node", "version" => "24"}

    for {result, detail} <- [
          {{:ok, {"boom\n", 3}}, "mise could not install node@24 from the host's cache (exit 3): boom"},
          {{:timeout, "slow\n"}, "mise did not install node@24 in time: slow"},
          {{:error, :enoent}, "mise could not run: :enoent"}
        ] do
      File.rm(socket)
      serve(socket, ok_answer())
      answer = Runtimes.call(socket, workspace, arguments, command_runner: runner(result), home: home)
      assert answer["success"] == false
      assert decode(answer)["error"]["detail"] == detail
    end
  end
end
