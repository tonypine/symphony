defmodule SymphonyElixir.Infrastructure.TunnelsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.Tunnels

  setup do
    dir = Path.join(System.tmp_dir!(), "tunnels-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    # A cloudflared that writes its arguments and its token, then runs until it is killed, or, while
    # `exit` exists, writes an error line naming its token and exits at once.
    bin = Path.join(dir, "cloudflared")

    File.write!(
      bin,
      ~s(#!/bin/sh\nprintf '%s ' "$@" > "#{dir}/args"\nprintf '%s' "$TUNNEL_TOKEN" > "#{dir}/token"\necho $$ > "#{dir}/pid"\necho "INF Starting tunnel"\nif [ -e "#{dir}/exit" ]; then echo "ERR Unauthorized: token $TUNNEL_TOKEN refused"; echo "INF bye"; exit 3; fi\nexec sleep 30\n)
    )

    File.chmod!(bin, 0o755)
    %{dir: dir, bin: bin}
  end

  defp start(extra \\ []) do
    test = self()
    extra = Keyword.put_new(extra, :pid_dir, Path.join(System.tmp_dir!(), "tunnels-pids-#{System.unique_integer([:positive])}"))
    name = Module.concat(__MODULE__, "T#{System.unique_integer([:positive])}")

    opts =
      [
        name: name,
        on_stop: fn tunnel_id, sentence -> send(test, {:stopped, tunnel_id, sentence}) end,
        timer: fn ms, message -> send(test, {:timer, ms, message}) && make_ref() end
      ] ++ extra

    start_supervised!({Tunnels, opts}, id: name)
    name
  end

  # The pid the fake connector wrote once it has written it whole.
  defp read_pid!(dir) do
    path = Path.join(dir, "pid")
    Enum.find_value(1..300, fn _ -> whole_pid(File.read(path)) || (Process.sleep(10) && nil) end) || flunk("the connector wrote no pid")
  end

  defp whole_pid({:ok, text}), do: if(String.ends_with?(text, "\n"), do: String.trim(text))
  defp whole_pid({:error, _absent}), do: nil

  defp wait_for(path), do: Enum.find_value(1..300, fn _ -> File.exists?(path) || (Process.sleep(10) && nil) end)

  test "a connector's pid is kept while it runs; one left running by a Symphony that stopped hard is stopped at start", %{dir: dir, bin: bin} do
    pids = Path.join(dir, "pids")
    tunnels = start(dir: pids)
    :ok = Tunnels.run(tunnels, "t1", "tok", bin)
    assert wait_for(Path.join(dir, "pid"))
    Process.sleep(50)
    os_pid = dir |> Path.join("pid") |> File.read!() |> String.trim()
    assert File.read!(Path.join(pids, "t1.pid")) == os_pid
    :ok = Tunnels.stop(tunnels, "t1")
    refute File.exists?(Path.join(pids, "t1.pid"))

    # An orphan: a `cloudflared tunnel` no Symphony owns, named by a pid file left behind; and a pid
    # file whose process is something else now, left alone.
    orphan_bin = Path.join(File.mkdir_p!(Path.join(dir, "old")) && Path.join(dir, "old"), "cloudflared")
    File.write!(orphan_bin, "#!/bin/sh\nsleep 30\n")
    File.chmod!(orphan_bin, 0o755)
    orphan = Port.open({:spawn_executable, orphan_bin}, [:binary, args: ["tunnel", "--no-autoupdate", "run"]])
    {:os_pid, orphan_pid} = Port.info(orphan, :os_pid)
    File.write!(Path.join(pids, "old.pid"), Integer.to_string(orphan_pid))
    other = Port.open({:spawn_executable, System.find_executable("sleep")}, [:binary, args: ["30"]])
    {:os_pid, other_pid} = Port.info(other, :os_pid)
    File.write!(Path.join(pids, "reused.pid"), Integer.to_string(other_pid))
    File.write!(Path.join(pids, "junk.pid"), "not a pid")

    _again = start(dir: pids)
    assert Enum.find_value(1..100, fn _ -> if alive?(orphan_pid), do: Process.sleep(10) && nil, else: true end)
    assert alive?(other_pid)
    assert Path.wildcard(Path.join(pids, "*.pid")) == []
    System.cmd("kill", [Integer.to_string(other_pid)])
  end

  defp alive?(os_pid) do
    case System.cmd("ps", ["-p", Integer.to_string(os_pid), "-o", "stat="], stderr_to_stdout: true) do
      {stat, 0} -> not String.starts_with?(String.trim(stat), "Z")
      _gone -> false
    end
  end

  test "a connector runs with its token in the environment, never on its command line", %{dir: dir, bin: bin} do
    tunnels = start()
    assert Tunnels.run(tunnels, "t1", "secret-token", bin) == :ok
    assert wait_for(Path.join(dir, "token"))
    Process.sleep(50)
    assert File.read!(Path.join(dir, "token")) == "secret-token"
    # Symphony's own config file, empty: no cloudflared config of the machine's is read.
    assert [config] = Regex.run(~r{^tunnel --config (\S+) --no-autoupdate run $}, File.read!(Path.join(dir, "args")), capture: :all_but_first)
    assert File.read!(config) == "{}\n"
    # Running it again changes nothing.
    assert Tunnels.run(tunnels, "t1", "secret-token", bin) == :ok
    assert Tunnels.running(tunnels) == ["t1"]

    pid = dir |> Path.join("pid") |> File.read!() |> String.trim()
    assert Tunnels.stop(tunnels, "t1") == :ok
    assert Tunnels.running(tunnels) == []
    assert Tunnels.stop(tunnels, "t1") == :ok
    Process.sleep(100)
    assert {_output, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert status != 0
  end

  test "a connector that stops is told, and starts again after its wait", %{dir: dir, bin: bin} do
    File.write!(Path.join(dir, "exit"), "")
    clock = start_supervised!({Agent, fn -> 0 end})
    tunnels = start(clock: fn -> Agent.get(clock, & &1) end)

    :ok = Tunnels.run(tunnels, "t1", "secret-9", bin)
    assert_receive {:stopped, "t1", "cloudflared stopped (exit status 3): ERR Unauthorized: token … refused"}, 2_000
    assert_receive {:timer, 1_000, {:start, "t1"}}
    assert Tunnels.running(tunnels) == ["t1"]

    send(tunnels, {:start, "t1"})
    assert_receive {:stopped, "t1", _sentence}, 2_000
    assert_receive {:timer, 2_000, {:start, "t1"}}

    # One that ran a minute starts the wait over. The minute counts from the start Tunnels handled, and the pid
    # is the new connector's, not the one that exited.
    File.rm!(Path.join(dir, "exit"))
    File.rm!(Path.join(dir, "pid"))
    send(tunnels, {:start, "t1"})
    _state = :sys.get_state(tunnels)
    pid = read_pid!(dir)
    Agent.update(clock, &(&1 + 60_000))
    System.cmd("kill", ["-9", pid])
    assert_receive {:stopped, "t1", "cloudflared was killed by signal 9: INF Starting tunnel"}, 2_000
    assert_receive {:timer, 1_000, {:start, "t1"}}

    # A start for a tunnel stopped meanwhile, and other messages, change nothing.
    :ok = Tunnels.stop(tunnels, "t1")
    send(tunnels, {:start, "t1"})
    send(tunnels, :other)
    assert Tunnels.running(tunnels) == []
  end

  test "a cloudflared that can't start is told", %{dir: dir} do
    tunnels = start()
    not_executable = Path.join(dir, "plain")
    File.write!(not_executable, "")
    assert Tunnels.run(tunnels, "t1", "tok", not_executable) == :ok
    assert_receive {:stopped, "t1", "cloudflared didn't start."}
  end

  test "a connector waiting to start again starts at once on a network change, its wait starting over", %{dir: dir, bin: bin} do
    File.write!(Path.join(dir, "exit"), "")
    tunnels = start()
    :ok = Tunnels.run(tunnels, "t1", "tok", bin)
    assert_receive {:stopped, "t1", _sentence}, 2_000
    assert_receive {:timer, 1_000, {:start, "t1"}}
    send(tunnels, {:start, "t1"})
    assert_receive {:stopped, "t1", _sentence}, 2_000
    assert_receive {:timer, 2_000, {:start, "t1"}}

    # Asked to run again, it keeps waiting: one failing for its own reason isn't started sooner.
    File.rm!(Path.join(dir, "pid"))
    :ok = Tunnels.run(tunnels, "t1", "tok", bin)
    Process.sleep(100)
    refute File.exists?(Path.join(dir, "pid"))

    # The network changed: it starts now, not when its 2 s wait ends.
    File.rm!(Path.join(dir, "exit"))
    :ok = Tunnels.network_changed(tunnels)
    assert wait_for(Path.join(dir, "pid"))
    first = dir |> Path.join("pid") |> File.read!() |> String.trim()
    # The wait it cut short ends later and finds it running.
    send(tunnels, {:start, "t1"})
    Process.sleep(100)
    assert dir |> Path.join("pid") |> File.read!() |> String.trim() == first

    # A stop now waits 1 s again.
    System.cmd("kill", ["-9", first])
    assert_receive {:timer, 1_000, {:start, "t1"}}, 2_000
    :ok = Tunnels.stop(tunnels, "t1")

    # No connectors' process (it restarts): nothing waits, nothing to do.
    assert Tunnels.network_changed(Module.concat(__MODULE__, "None")) == :ok
  end

  test "a connector given another token is started again with it", %{dir: dir, bin: bin} do
    tunnels = start()
    :ok = Tunnels.run(tunnels, "t1", "old-token", bin)
    assert wait_for(Path.join(dir, "pid"))
    Process.sleep(50)
    File.rm!(Path.join(dir, "pid"))
    :ok = Tunnels.run(tunnels, "t1", "new-token", bin)
    assert wait_for(Path.join(dir, "pid"))
    Process.sleep(50)
    assert File.read!(Path.join(dir, "token")) == "new-token"
    :ok = Tunnels.stop(tunnels, "t1")
  end

  test "a connector running another cloudflared is started again on the one given", %{dir: dir, bin: bin} do
    tunnels = start()
    :ok = Tunnels.run(tunnels, "t1", "tok", bin)
    assert wait_for(Path.join(dir, "pid"))
    first = dir |> Path.join("pid") |> File.read!() |> String.trim()

    newer = Path.join(dir, "cloudflared-newer")
    File.cp!(bin, newer)
    File.rm!(Path.join(dir, "pid"))
    assert Tunnels.run(tunnels, "t1", "tok", newer) == :ok
    assert wait_for(Path.join(dir, "pid"))
    refute dir |> Path.join("pid") |> File.read!() |> String.trim() == first
    assert Tunnels.running(tunnels) == ["t1"]
    :ok = Tunnels.stop(tunnels, "t1")
  end

  test "a stop with no error line says the last line, cut to one line", %{dir: dir} do
    tunnels = start()
    script = Path.join(dir, "chatty")
    File.write!(script, "#!/bin/sh\necho 'INF #{String.duplicate("x", 300)}'\nexit 2\n")
    File.chmod!(script, 0o755)
    :ok = Tunnels.run(tunnels, "t1", "tok", script)
    assert_receive {:stopped, "t1", "cloudflared stopped (exit status 2): INF " <> rest}, 2_000
    assert String.ends_with?(rest, "…")
    assert String.length(rest) == 156
  end

  test "by default a stop is told to no one and the start waits on a real timer", %{dir: dir, bin: bin} do
    File.write!(Path.join(dir, "exit"), "")
    name = Module.concat(__MODULE__, "Plain#{System.unique_integer([:positive])}")
    start_supervised!({Tunnels, name: name, dir: Path.join(dir, "pids")}, id: name)
    :ok = Tunnels.run(name, "t1", "tok", bin)
    Process.sleep(200)
    assert Tunnels.running(name) == ["t1"]
  end

  test "an exit or output of a port that runs no connector changes nothing" do
    tunnels = start()
    port = Port.open({:spawn, "true"}, [:exit_status])
    send(tunnels, {port, {:exit_status, 1}})
    send(tunnels, {port, {:data, "INF hello\n"}})
    assert Tunnels.running(tunnels) == []
  end

  test "the backoff doubles up to five minutes" do
    assert Enum.map([1, 2, 3, 10, 30], &Tunnels.backoff_ms/1) == [1_000, 2_000, 4_000, 300_000, 300_000]
  end
end
