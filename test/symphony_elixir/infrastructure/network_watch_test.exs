defmodule SymphonyElixir.Infrastructure.NetworkWatchTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.NetworkWatch

  @fixtures Path.expand("../../fixtures/network_watch", __DIR__)

  defp recorded(file), do: @fixtures |> Path.join(file) |> File.read!() |> String.split("\n") |> Enum.reject(&String.starts_with?(&1, "#"))

  # The lines of `lines` that are a change, read in order.
  defp changes(kind, lines) do
    {changed, _seen} =
      Enum.reduce(lines, {[], NetworkWatch.unseen()}, fn line, {changed, seen} ->
        {change?, seen} = NetworkWatch.change?(kind, line, seen)
        {if(change?, do: changed ++ [line], else: changed), seen}
      end)

    changed
  end

  # A stand-in for the OS's monitor: prints what the test appends to a file, line by line.
  defp monitor(lines_file) do
    script = Path.join(System.tmp_dir!(), "ip-monitor-#{System.unique_integer([:positive])}")
    File.write!(script, "#!/bin/sh\nexec tail -f #{lines_file}\n")
    File.chmod!(script, 0o755)
    on_exit(fn -> File.rm(script) end)
    {script, []}
  end

  test "each OS's own monitor: route on a Mac, ip on Linux" do
    assert NetworkWatch.command({:unix, :darwin}) == {"route", ["-n", "monitor"]}
    assert NetworkWatch.command({:unix, :linux}) == {"ip", ["monitor", "address", "route"]}
    assert NetworkWatch.command() in [{"route", ["-n", "monitor"]}, {"ip", ["monitor", "address", "route"]}]
  end

  test "on a Mac only an address of its own interfaces or the default route is a change, never a lookup that missed" do
    assert changes(:mac, recorded("route_monitor.txt")) == [
             " 255.255.255.0 en0:a4.83.e7.0.0.1 192.168.50.20 192.168.50.255",
             " default 192.168.50.1 default",
             " default 192.168.50.1 default"
           ]
  end

  test "on Linux only a global address or the default route coming or going is a change, once; any going is" do
    assert changes(:linux, recorded("ip_monitor.txt")) == [
             "2: eth0    inet 10.0.0.5/24 brd 10.0.0.255 scope global dynamic eth0",
             "default via 10.0.0.1 dev eth0 proto dhcp src 10.0.0.5 metric 100",
             "2: eth0    inet6 2001:db8::5/64 scope global dynamic mngtmpaddr",
             "Deleted default via 10.0.0.1 dev eth0 proto dhcp src 10.0.0.5 metric 100",
             "Deleted 2: eth0    inet 10.0.0.5/24 brd 10.0.0.255 scope global dynamic eth0",
             "Deleted default via 192.168.1.1 dev wlan0 proto dhcp metric 600",
             "Deleted 3: wlan0    inet 192.168.1.9/24 brd 192.168.1.255 scope global dynamic wlan0"
           ]
  end

  test "changes close together are one; each change after a pause is another; noise is none" do
    lines = Path.join(System.tmp_dir!(), "ip-lines-#{System.unique_integer([:positive])}")
    File.write!(lines, "")
    on_exit(fn -> File.rm(lines) end)
    test = self()
    name = Module.concat(__MODULE__, "W#{System.unique_integer([:positive])}")
    notify = fn -> send(test, :changed) end
    start_supervised!({NetworkWatch, name: name, command: monitor(lines), kind: :linux, settle_ms: 100, notify: notify})

    File.write!(lines, "2: eth0    inet 10.0.0.5/24 scope global eth0\ndefault via 10.0.0.1 dev eth0\n", [:append])
    assert_receive :changed, 2_000
    refute_receive :changed, 300

    File.write!(lines, "local 10.0.0.5 dev eth0 table local\n10.0.0.0/24 dev eth0 scope link\n", [:append])
    refute_receive :changed, 300

    File.write!(lines, "Deleted 2: eth0    inet 10.0.0.5/24 scope global eth0\n", [:append])
    assert_receive :changed, 2_000
  end

  test "a monitor that ends is started again knowing nothing; a program not on the machine runs nothing" do
    test = self()
    name = Module.concat(__MODULE__, "W#{System.unique_integer([:positive])}")
    script = Path.join(System.tmp_dir!(), "ip-once-#{System.unique_integer([:positive])}")
    File.write!(script, "#!/bin/sh\necho 'default via 10.0.0.1 dev eth0'\n")
    File.chmod!(script, 0o755)
    on_exit(fn -> File.rm(script) end)
    notify = fn -> send(test, :changed) end
    start_supervised!({NetworkWatch, name: name, command: {script, []}, kind: :linux, settle_ms: 50, notify: notify})
    # Each start prints the same route and ends: each is a change, so it was started again afresh.
    assert_receive :changed, 2_000
    assert_receive :changed, 2_000

    assert NetworkWatch.start_link(name: Module.concat(__MODULE__, "None"), command: {"no-such-ip-#{System.unique_integer([:positive])}", []}) == :ignore
  end

  test "the monitor is killed when the watch stops: it reads no input, so a closed pipe wouldn't end it" do
    dir = Path.join(System.tmp_dir!(), "watch-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    script = Path.join(dir, "monitor")
    File.write!(script, "#!/bin/sh\necho $$ > #{dir}/pid\ntrap '' PIPE\nwhile true; do sleep 1; done\n")
    File.chmod!(script, 0o755)
    name = Module.concat(__MODULE__, "W#{System.unique_integer([:positive])}")
    start_supervised!({NetworkWatch, name: name, command: {script, []}, notify: fn -> :ok end}, id: name)
    pid_file = Path.join(dir, "pid")
    assert Enum.find_value(1..300, fn _ -> File.exists?(pid_file) || (Process.sleep(10) && nil) end)
    os_pid = pid_file |> File.read!() |> String.trim()

    stop_supervised!(name)
    gone? = fn -> match?({_out, status} when status != 0, System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true)) end
    assert Enum.find_value(1..200, fn _ -> gone?.() || (Process.sleep(10) && nil) end)
  end
end
