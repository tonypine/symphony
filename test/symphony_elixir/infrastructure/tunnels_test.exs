defmodule SymphonyElixir.Infrastructure.TunnelsTest do
  # `cloudflared`'s path is in the app's environment.
  use ExUnit.Case, async: false

  alias SymphonyElixir.Infrastructure.Tunnels

  setup do
    dir = Path.join(System.tmp_dir!(), "tunnels-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    previous = Application.get_env(:symphony_elixir, :address)

    on_exit(fn ->
      File.rm_rf(dir)
      SymphonyElixir.TestSupport.restore_app_env(:address, previous)
    end)

    # A cloudflared that writes its arguments and its token, then runs until it is killed, or exits
    # at once while `exit` exists.
    bin = Path.join(dir, "cloudflared")

    File.write!(
      bin,
      ~s(#!/bin/sh\nprintf '%s ' "$@" > "#{dir}/args"\nprintf '%s' "$TUNNEL_TOKEN" > "#{dir}/token"\necho $$ > "#{dir}/pid"\nif [ -e "#{dir}/exit" ]; then exit 3; fi\nexec sleep 30\n)
    )

    File.chmod!(bin, 0o755)
    %{dir: dir, bin: bin}
  end

  defp start(bin, extra \\ []) do
    test = self()
    name = Module.concat(__MODULE__, "T#{System.unique_integer([:positive])}")

    opts =
      [
        name: name,
        executable: bin,
        on_stop: fn tunnel_id, sentence -> send(test, {:stopped, tunnel_id, sentence}) end,
        timer: fn ms, message -> send(test, {:timer, ms, message}) && make_ref() end
      ] ++ extra

    start_supervised!({Tunnels, opts}, id: name)
    name
  end

  defp wait_for(path), do: Enum.find_value(1..300, fn _ -> File.exists?(path) || (Process.sleep(10) && nil) end)

  test "a connector runs with its token in the environment, never on its command line", %{dir: dir, bin: bin} do
    tunnels = start(bin)
    assert Tunnels.run(tunnels, "t1", "secret-token") == :ok
    assert wait_for(Path.join(dir, "token"))
    Process.sleep(50)
    assert File.read!(Path.join(dir, "token")) == "secret-token"
    assert File.read!(Path.join(dir, "args")) == "tunnel --no-autoupdate run "
    # Running it again changes nothing.
    assert Tunnels.run(tunnels, "t1", "secret-token") == :ok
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
    tunnels = start(bin, clock: fn -> Agent.get(clock, & &1) end)

    :ok = Tunnels.run(tunnels, "t1", "tok")
    assert_receive {:stopped, "t1", "cloudflared stopped (exit status 3)."}, 2_000
    assert_receive {:timer, 1_000, {:start, "t1"}}
    assert Tunnels.running(tunnels) == ["t1"]

    send(tunnels, {:start, "t1"})
    assert_receive {:stopped, "t1", _sentence}, 2_000
    assert_receive {:timer, 2_000, {:start, "t1"}}

    # One that ran a minute starts the wait over.
    File.rm!(Path.join(dir, "exit"))
    send(tunnels, {:start, "t1"})
    Process.sleep(100)
    Agent.update(clock, &(&1 + 60_000))
    pid = dir |> Path.join("pid") |> File.read!() |> String.trim()
    System.cmd("kill", ["-9", pid])
    assert_receive {:stopped, "t1", "cloudflared was killed by signal 9."}, 2_000
    assert_receive {:timer, 1_000, {:start, "t1"}}

    # A start for a tunnel stopped meanwhile, and other messages, change nothing.
    :ok = Tunnels.stop(tunnels, "t1")
    send(tunnels, {:start, "t1"})
    send(tunnels, :other)
    assert Tunnels.running(tunnels) == []
  end

  test "no cloudflared, or one that can't start", %{dir: dir} do
    tunnels = start(nil)
    assert Tunnels.run(tunnels, "t1", "tok") == {:error, "cloudflared isn't installed on this Mac."}

    not_executable = Path.join(dir, "plain")
    File.write!(not_executable, "")
    tunnels = start(not_executable)
    assert Tunnels.run(tunnels, "t1", "tok") == :ok
    assert_receive {:stopped, "t1", "cloudflared didn't start."}
  end

  test "by default a stop is told to no one and the start waits on a real timer", %{dir: dir, bin: bin} do
    File.write!(Path.join(dir, "exit"), "")
    name = Module.concat(__MODULE__, "Plain#{System.unique_integer([:positive])}")
    start_supervised!({Tunnels, name: name, executable: bin}, id: name)
    :ok = Tunnels.run(name, "t1", "tok")
    Process.sleep(200)
    assert Tunnels.running(name) == ["t1"]
  end

  test "an exit of a port that runs no connector changes nothing" do
    tunnels = start(nil)
    port = Port.open({:spawn, "true"}, [:exit_status])
    send(tunnels, {port, {:exit_status, 1}})
    assert Tunnels.running(tunnels) == []
  end

  test "the backoff doubles up to five minutes" do
    assert Enum.map([1, 2, 3, 10, 30], &Tunnels.backoff_ms/1) == [1_000, 2_000, 4_000, 300_000, 300_000]
  end

  test "cloudflared is found as configured, and installed with Homebrew when missing", %{dir: dir, bin: bin} do
    Application.put_env(:symphony_elixir, :address, cloudflared: bin)
    assert Tunnels.executable() == bin
    assert Tunnels.install() == {:ok, bin}
    assert Tunnels.install(runner: fn _brew, _args -> flunk("nothing to install") end) == {:ok, bin}

    Application.put_env(:symphony_elixir, :address, cloudflared: Path.join(dir, "missing"))
    assert Tunnels.executable() == nil
    brew = Path.join(dir, "brew")
    File.write!(brew, "")
    test = self()

    installs = fn path, args ->
      send(test, {:brew, path, args})
      File.write!(Path.join(dir, "missing"), "")
      {"", 0}
    end

    assert Tunnels.install(runner: installs, brews: [brew]) == {:ok, Path.join(dir, "missing")}
    assert_received {:brew, ^brew, ["install", "--quiet", "cloudflared"]}

    File.rm!(Path.join(dir, "missing"))
    assert Tunnels.install(runner: fn _brew, _args -> {"", 0} end, brews: [brew]) == {:error, "Homebrew installed cloudflared, but Symphony can't find it."}
    assert Tunnels.install(runner: fn _brew, _args -> {"Error", 1} end, brews: [brew]) == {:error, "Homebrew couldn't install cloudflared."}
    assert Tunnels.install(runner: fn _brew, _args -> {"", 0} end, brews: [Path.join(dir, "no-brew")]) == {:error, "cloudflared isn't installed on this Mac, and Homebrew isn't there to install it."}
  end
end
