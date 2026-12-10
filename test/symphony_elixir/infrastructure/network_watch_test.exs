defmodule SymphonyElixir.Infrastructure.NetworkWatchTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.NetworkWatch

  # A stand-in for `ip monitor address route`: prints what the test sends, line by line.
  defp monitor(lines_file) do
    script = Path.join(System.tmp_dir!(), "ip-monitor-#{System.unique_integer([:positive])}")
    File.write!(script, "#!/bin/sh\ntail -f #{lines_file}\n")
    File.chmod!(script, 0o755)
    on_exit(fn -> File.rm(script) end)
    {script, []}
  end

  test "each OS's own monitor: route on a Mac, ip on Linux" do
    assert NetworkWatch.command({:unix, :darwin}) == {"route", ["-n", "monitor"]}
    assert NetworkWatch.command({:unix, :linux}) == {"ip", ["monitor", "address", "route"]}
    assert NetworkWatch.command() in [{"route", ["-n", "monitor"]}, {"ip", ["monitor", "address", "route"]}]
  end

  test "lines close together are one change; each change after a pause is another" do
    lines = Path.join(System.tmp_dir!(), "ip-lines-#{System.unique_integer([:positive])}")
    File.write!(lines, "")
    on_exit(fn -> File.rm(lines) end)
    test = self()
    name = Module.concat(__MODULE__, "W#{System.unique_integer([:positive])}")
    notify = fn -> send(test, :changed) end
    start_supervised!({NetworkWatch, name: name, command: monitor(lines), settle_ms: 100, notify: notify})

    File.write!(lines, "2: eth0 inet 10.0.0.5/24\n3: default via 10.0.0.1\n", [:append])
    assert_receive :changed, 2_000
    refute_receive :changed, 300

    File.write!(lines, "Deleted 2: eth0 inet 10.0.0.5/24\n", [:append])
    assert_receive :changed, 2_000
  end

  test "a monitor that ends is started again; a program not on the machine runs nothing" do
    test = self()
    name = Module.concat(__MODULE__, "W#{System.unique_integer([:positive])}")
    script = Path.join(System.tmp_dir!(), "ip-once-#{System.unique_integer([:positive])}")
    File.write!(script, "#!/bin/sh\necho 'eth0 changed'\n")
    File.chmod!(script, 0o755)
    on_exit(fn -> File.rm(script) end)
    notify = fn -> send(test, :changed) end
    start_supervised!({NetworkWatch, name: name, command: {script, []}, settle_ms: 50, notify: notify})
    # Each start prints a line and ends: changes keep coming, so it was started again.
    assert_receive :changed, 2_000
    assert_receive :changed, 2_000

    assert NetworkWatch.start_link(name: Module.concat(__MODULE__, "None"), command: {"no-such-ip-#{System.unique_integer([:positive])}", []}) == :ignore
  end
end
