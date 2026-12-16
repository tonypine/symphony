defmodule SymphonyElixir.HostCommandStreamsTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.HostCommandStreams

  setup do
    Application.put_env(:symphony_elixir, :host_command_give_up_ms, 20)
    on_exit(fn -> Application.delete_env(:symphony_elixir, :host_command_give_up_ms) end)
  end

  # Symphony answering each read of the output with the next of `answers`.
  defp deps(answers, overrides \\ %{}) do
    test = self()
    {:ok, left} = Agent.start_link(fn -> answers end)

    Map.merge(
      %{
        read: fn -> :eof end,
        write: fn stream, data -> send(test, {:wrote, stream, data}) && :ok end,
        put_input: fn "ssh_1", input -> send(test, {:input, input}) && {:ok, %{ok: true}} end,
        read_output: fn "ssh_1", number ->
          send(test, {:after, number})
          Agent.get_and_update(left, fn [answer | rest] -> {answer, if(rest == [], do: [answer], else: rest)} end)
        end,
        keep_alive: fn "ssh_1" -> send(test, :kept_alive) && {:ok, %{}} end
      },
      overrides
    )
  end

  defp output(pieces, ending \\ nil), do: {:ok, %{pieces: for({number, stream, data} <- pieces, do: %{number: number, stream: stream, data: Base.encode64(data)}), ending: ending}}
  defp refused, do: {:error, {:connection_failed, %{reason: :econnrefused}}}

  test "the output goes to its own stream in order, each piece asked for once, and the status is the command's" do
    answers = [
      output([{1, "stdout", <<255, 0>>}, {2, "stderr", "warn"}]),
      refused(),
      :unavailable,
      output([]),
      output([{3, "stdout", "end"}], %{exit_status: 7, cause: nil})
    ]

    assert HostCommandStreams.carry("ssh_1", deps(answers)) == {:ended, 7}
    assert for({:wrote, stream, data} <- flush(), do: {stream, data}) == [{"stdout", <<255, 0>>}, {"stderr", "warn"}, {"stdout", "end"}]
  end

  test "the input goes by offsets until its end, sent again when Symphony has no room, and the CLI says it is there" do
    {:ok, left} = Agent.start_link(fn -> [{:ok, "abc"}, {:ok, "de"}, :eof] end)
    {:ok, refusals} = Agent.start_link(fn -> [:unavailable, refused()] end)
    test = self()

    put_input = fn "ssh_1", input ->
      case Agent.get_and_update(refusals, &Enum.split(&1, 1)) do
        [refusal] -> refusal
        [] -> send(test, {:input, input}) && {:ok, %{}}
      end
    end

    read = fn -> Agent.get_and_update(left, fn [next | rest] -> {next, rest} end) end
    read_output = fn "ssh_1", _number -> if Agent.get(left, &(&1 == [])) and Process.sleep(80), do: output([], %{exit_status: 0, cause: nil}), else: output([]) end
    assert HostCommandStreams.carry("ssh_1", deps([], %{read: read, put_input: put_input, read_output: read_output})) == {:ended, 0}

    messages = flush()

    assert for({:input, input} <- messages, do: input) == [
             %{offset: 0, data: Base.encode64("abc"), last: false},
             %{offset: 3, data: Base.encode64("de"), last: false},
             %{offset: 5, data: "", last: true}
           ]

    assert Enum.count(messages, &(&1 == :kept_alive)) > 1
  end

  test "an end that is not the command's own says why; a lost Symphony says what is known" do
    assert HostCommandStreams.carry("ssh_1", deps([output([], %{exit_status: 124, cause: "The command was stopped at its time limit of 1m0s."})])) ==
             {:failed, "The command was stopped at its time limit of 1m0s.", 124}

    assert {:failed, "Symphony restarted while the command ran" <> rest, 255} = HostCommandStreams.carry("ssh_1", deps([{:error, {:http_status, 404, %{}}}]))
    assert rest =~ "may have done part of its work. It is not run again."
    assert {:failed, "Symphony stopped answering while the command ran (:econnrefused)" <> _rest, 255} = HostCommandStreams.carry("ssh_1", deps([refused()]))

    assert {:failed, "Symphony stopped answering while the command ran ({:error, :control_token_unavailable})" <> _rest, 255} =
             HostCommandStreams.carry("ssh_1", deps([{:error, :control_token_unavailable}]))
  end

  test "a reader that went away ends it, as SIGPIPE does" do
    assert HostCommandStreams.carry("ssh_1", deps([output([{1, "stdout", "x"}])], %{write: fn _stream, _data -> :closed end})) == {:ended, 141}
  end

  test "streams read a file to its end and write to their ports, until one is closed" do
    path = Path.join(System.tmp_dir!(), "host-command-input-#{System.unique_integer([:positive])}")
    File.write!(path, <<0, 255>>)
    on_exit(fn -> File.rm(path) end)
    port = Port.open({:spawn_executable, "/bin/cat"}, [:binary])
    streams = HostCommandStreams.streams(path, %{"stdout" => port})
    assert {:ok, <<0, 255>>} = streams.read.()
    assert :eof = streams.read.()
    assert :ok = streams.write.("stdout", <<255, 1>>)
    assert_receive {^port, {:data, <<255, 1>>}}, 5_000
    Port.close(port)
    assert :closed = streams.write.("stdout", "x")

    none = HostCommandStreams.streams(path <> ".none", %{})
    assert Task.await(Task.async(fn -> none.read.() end)) == :eof
  end

  # The real descriptors, in a BEAM of its own as the launcher starts it: every byte, both ways.
  test "the process's own streams carry any bytes, and a closed or empty input ends nothing but itself" do
    script = """
    ports = Map.new([{"stdout", 1}, {"stderr", 2}], fn {name, descriptor} -> {name, Port.open({:fd, descriptor, descriptor}, [:out, :binary])} end)
    streams = SymphonyElixir.HostCommandStreams.streams("/dev/stdin", ports)
    copy = fn copy -> case streams.read.() do {:ok, data} -> :ok = streams.write.("stdout", data); copy.(copy); :eof -> :eof end end
    :eof = copy.(copy)
    :ok = streams.write.("stderr", <<254, 10>>)
    System.halt(3)
    """

    folder = Path.join(System.tmp_dir!(), "host-command-streams-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf(folder) end)
    [input, output, errors] = for name <- ~w(in out err), do: Path.join(folder, name)
    bytes = :crypto.strong_rand_bytes(1_500_000)
    File.write!(input, bytes)
    beams = Application.app_dir(:symphony_elixir, "ebin")
    run = fn redirect -> System.cmd("sh", ["-c", ~s(elixir --erl "-noinput +Bd" -pa "$1" -e "$2" #{redirect}), "sh", beams, script, input, output, errors]) end

    assert {"", 3} = run.(~s(< "$3" > "$4" 2> "$5"))
    assert File.read!(output) == bytes
    assert File.read!(errors) == <<254, 10>>
    assert {"", 3} = run.(~s(<&- 2> "$5"))
  end

  defp flush do
    receive do
      message -> [message | flush()]
    after
      0 -> []
    end
  end
end
