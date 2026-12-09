defmodule SymphonyElixir.Infrastructure.ThisMacTest do
  # The Mac Symphony runs on is a machine like a Windows PC, enrolled by Symphony itself with no
  # pairing (SymphonyElixir.Infrastructure.ThisMac). launchctl is a fake script that records what it
  # was asked; nothing is loaded into the real launchd and nothing is written under the real HOME.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Host, Store, ThisMac}

  @moduletag :tmp_dir

  @label "com.tonypine.symphony.machine-agent"

  setup %{tmp_dir: tmp_dir} do
    binary = Path.join(tmp_dir, "built/symphony-agent-darwin-arm64")
    File.mkdir_p!(Path.dirname(binary))
    File.write!(binary, "Mach-O the served build")

    launchctl = Path.join(tmp_dir, "launchctl")

    File.write!(launchctl, """
    #!/bin/sh
    echo "$@" >> "#{tmp_dir}/launchctl.log"
    if [ "$1" = print ]; then exit "$(cat "#{tmp_dir}/loaded" 2>/dev/null || echo 113)"; fi
    if [ "$1" = bootstrap ] && [ -e "#{tmp_dir}/refuse" ]; then echo "Bootstrap failed: 5"; exit 5; fi
    exit 0
    """)

    File.chmod!(launchctl, 0o755)

    mac = [
      os_type: {:unix, :darwin},
      tart: "/opt/homebrew/bin/tart",
      agent_binary: {:ok, binary},
      port: 4123,
      dir: Path.join(tmp_dir, "machine-agent"),
      launch_agents: Path.join(tmp_dir, "LaunchAgents"),
      uid: "501",
      name: "tony-mac",
      launchctl: launchctl
    ]

    %{mac: mac, tmp_dir: tmp_dir}
  end

  defp asked(tmp_dir) do
    case File.read(Path.join(tmp_dir, "launchctl.log")) do
      {:ok, log} -> String.split(log, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp loaded!(tmp_dir), do: File.write!(Path.join(tmp_dir, "loaded"), "0")
  defp forget!(tmp_dir), do: File.rm!(Path.join(tmp_dir, "launchctl.log"))

  test "the Mac is enrolled as a machine by Symphony, and its agent's job loaded with its identity and address", %{mac: mac, tmp_dir: tmp_dir} do
    assert {:ok, host_id} = ThisMac.ensure(mac)

    assert [%{id: ^host_id, kind: "machine", name: "tony-mac", created_by: "symphony", provider_account_id: "pac_owned"}] = Infrastructure.list_hosts()

    dir = mac[:dir]
    credential_path = Path.join(dir, "state/credential.json")
    assert %{"host_id" => ^host_id, "agent_credential" => credential} = credential_path |> File.read!() |> Jason.decode!()
    assert {:ok, %{id: ^host_id}} = Infrastructure.authenticate_agent(credential)
    assert File.stat!(credential_path).mode |> Bitwise.band(0o777) == 0o600
    assert File.stat!(dir).mode |> Bitwise.band(0o777) == 0o700
    assert File.read!(Path.join(dir, "config/url")) == "http://127.0.0.1:4123/agent"
    assert File.read!(Path.join(dir, "symphony-agent")) == "Mach-O the served build"
    assert File.dir?(Path.join(dir, "vm"))

    plist = Path.join(mac[:launch_agents], @label <> ".plist")
    assert File.read!(plist) == ThisMac.job(Path.join(dir, "symphony-agent"), dir, "/opt/homebrew/bin/tart")
    assert asked(tmp_dir) == ["print gui/501/#{@label}", "bootstrap gui/501 #{plist}"]
  end

  test "the next start keeps the machine; it starts the job again only when what it runs changed", %{mac: mac, tmp_dir: tmp_dir} do
    {:ok, host_id} = ThisMac.ensure(mac)
    loaded!(tmp_dir)
    forget!(tmp_dir)

    assert {:ok, ^host_id} = ThisMac.ensure(mac)
    assert asked(tmp_dir) == ["print gui/501/#{@label}"]

    # Another port: the address changed, the job starts again.
    assert {:ok, ^host_id} = ThisMac.ensure(Keyword.put(mac, :port, 4200))
    assert File.read!(Path.join(mac[:dir], "config/url")) == "http://127.0.0.1:4200/agent"
    assert asked(tmp_dir) |> Enum.take(-1) == ["kickstart -k gui/501/#{@label}"]

    # The agent updated its program since: the copy is not replaced.
    File.write!(Path.join(mac[:dir], "symphony-agent"), "a newer build")
    assert {:ok, ^host_id} = ThisMac.ensure(Keyword.put(mac, :port, 4200))
    assert File.read!(Path.join(mac[:dir], "symphony-agent")) == "a newer build"
    assert length(Infrastructure.list_hosts()) == 1
  end

  test "a credential that no longer authenticates a machine enrols the Mac again", %{mac: mac, tmp_dir: tmp_dir} do
    {:ok, first} = ThisMac.ensure(mac)
    loaded!(tmp_dir)
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.delete(Host, first), []} end)

    assert {:ok, second} = ThisMac.ensure(mac)
    refute second == first
    assert asked(tmp_dir) |> Enum.take(-1) == ["kickstart -k gui/501/#{@label}"]

    File.write!(Path.join(mac[:dir], "state/credential.json"), "not json")
    assert {:ok, third} = ThisMac.ensure(mac)
    refute third == second
  end

  test "launchd refusing the job, a folder that cannot be made, and an unknown owner are failures", %{mac: mac, tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "refuse"), "")
    assert {:error, {:launchctl, "Bootstrap failed: 5"}} = ThisMac.ensure(mac)

    File.write!(Path.join(tmp_dir, "file"), "")
    assert {:error, message} = ThisMac.ensure(Keyword.put(mac, :dir, Path.join(tmp_dir, "file/agent")))
    assert message =~ "could not make directory"

    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.delete(Infrastructure.ProviderAccount, "pac_owned"), []} end)
    assert {:error, {:unknown_owner, "pac_owned"}} = ThisMac.ensure(Keyword.put(mac, :dir, Path.join(tmp_dir, "other")))
  end

  test "anything missing skips it, saying why", %{mac: mac} do
    assert ThisMac.ensure(Keyword.put(mac, :os_type, {:unix, :linux})) == {:skipped, "not a Mac"}
    assert ThisMac.ensure(Keyword.put(mac, :tart, nil)) == {:skipped, "tart is not installed"}
    assert ThisMac.ensure(Keyword.put(mac, :agent_binary, {:error, :not_built})) == {:skipped, "the darwin-arm64 agent is not built"}
    assert ThisMac.ensure(Keyword.put(mac, :port, nil)) == {:skipped, "the HTTP server has no port"}
    assert Infrastructure.list_hosts() == []
  end

  test "it starts as a task that logs how it went; the surroundings are this Mac's", %{mac: mac, tmp_dir: tmp_dir} do
    surroundings = ThisMac.surroundings()
    assert Keyword.keys(surroundings) == Keyword.keys(mac)
    assert surroundings[:launchctl] == "/bin/launchctl"
    assert surroundings[:dir] =~ "machine-agent"

    for {mac, logged} <- [
          {Keyword.put(mac, :os_type, {:unix, :linux}), "this_mac.skipped"},
          {mac, "this_mac.machine host_id=hst_"},
          {Keyword.put(mac, :dir, Path.join(tmp_dir, "launchctl")), "this_mac.failed"}
        ] do
      log =
        capture_log(fn ->
          %{start: {Task, :start_link, [run]}, restart: :temporary} = ThisMac.child_spec(mac)
          run.()
        end)

      assert log =~ logged
    end
  end

  test "the job escapes what it names" do
    assert ThisMac.job("/a&b/agent", "/d", "<tart>") =~ "<string>/a&amp;b/agent</string>"
    assert ThisMac.job("/a&b/agent", "/d", "<tart>") =~ "<string>&lt;tart&gt;</string>"
  end
end
