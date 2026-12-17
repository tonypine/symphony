defmodule SymphonyElixir.Infrastructure.VmSetUpTest do
  # The part of a new VM's making that its copy holds (SymphonyElixir.Infrastructure.VmSetUp).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{OperatorKey, Secret, Store, VmSetUp}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: machine}} = Infrastructure.enrol_host(token, %{name: "tony-mac", agent_version: "0.3.0", kind: "machine"})
    %{machine: machine}
  end

  test "the set-up holds no token, key or machine id; the identity after it holds them", %{machine: machine} do
    for platform <- ["macos", nil] do
      {:ok, %{host: host, set_up: set_up, user_data: user_data}} = Infrastructure.enrol_host_vm(machine.id, platform: platform, making: "create")
      %{vm_made: %{"token_id" => token_id}} = host
      {:ok, public_key} = OperatorKey.ensure_public_key()

      assert user_data =~ token_id
      for secret <- [token_id, "enrolment-token", "tailnet", public_key, "authorized-key", machine.id, host.id, "tony-mac"], do: refute(set_up =~ secret, "#{platform}: #{secret}")
      assert set_up =~ "symphony-agent set-up"
      # It starts no agent: a copy has none running, and none enrols from it.
      refute set_up =~ "symphony-agent.service"
      refute set_up =~ "LaunchDaemons"
    end
  end

  test "a new VM has three hours to enrol: its set-up comes first", %{machine: machine} do
    {:ok, %{host: %{vm_made: %{"token_id" => token_id}}}} = Infrastructure.enrol_host_vm(machine.id, platform: "macos", making: "create")
    {:ok, expires_at, _offset} = Store.read(fn -> Store.get(Secret, token_id) end).expires_at |> DateTime.from_iso8601()
    assert_in_delta DateTime.diff(expires_at, DateTime.utc_now()), 3 * 3_600, 60
  end

  @tag :tmp_dir
  test "a Linux VM says how its set-up went on the seed disk: done, or the step that failed and what it printed", %{tmp_dir: dir} do
    {:ok, %{"write_files" => files}} = %{agent_url: "http://symphony.test"} |> then(&VmSetUp.script(nil, &1)) |> YamlElixir.read_from_string()
    script = Enum.find(files, &(&1["path"] =~ "set-up.sh"))["content"]
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(dir, "url"), "http://symphony.test")
    script = script |> String.replace("/etc/symphony-agent", dir) |> String.replace("/usr/local/bin", bin)

    stand_in = fn name, text ->
      File.write!(Path.join(bin, name), "#!/bin/sh\n" <> text)
      File.chmod!(Path.join(bin, name), 0o755)
    end

    stand_in.("dpkg", "echo amd64")
    stand_in.("mount", "echo \"$2 $3\" > #{dir}/mounted")
    stand_in.("umount", "cp \"$1/set-up.txt\" #{dir}/said")

    said = fn ->
      {_printed, 0} = System.cmd("sh", ["-c", script], env: [{"PATH", bin <> ":/usr/bin:/bin"}], stderr_to_stdout: true)
      File.read!(Path.join(dir, "said"))
    end

    stand_in.("curl", "echo 'curl: (6) no such host' >&2; exit 6")
    assert said.() == "downloading the host agent\ncurl: (6) no such host"
    assert File.read!(Path.join(dir, "mounted")) =~ "CIDATA "

    agent = fn text -> stand_in.("curl", "while [ \"$1\" != -o ]; do shift; done; printf '#!/bin/sh\\n#{text}' > \"$2\"") end
    agent.("echo error: Sysbox: no room >&2; exit 1")
    assert said.() =~ "error: Sysbox: no room"
    agent.("exit 0")
    assert said.() == "done"
  end

  test "both platforms download the agent from Symphony, trusting its own authority when it has one" do
    source = %{agent_url: "https://it's.symphony.test/agent", ca_pem: "-----BEGIN-----\nabc\n-----END-----\n"}

    script = VmSetUp.script("macos", source)
    assert String.starts_with?(script, "#!/bin/sh\n")
    assert script =~ "printf '%s' 'https://it'\\''s.symphony.test/agent' > /etc/symphony-agent/url\n"
    assert script =~ "cat > /etc/symphony-agent/ca.pem <<'PEM'\n-----BEGIN-----\nabc\n-----END-----\nPEM\n"
    assert script =~ "--cacert /etc/symphony-agent/ca.pem -o /opt/symphony/symphony-agent.new"
    assert {_said, 0} = System.cmd("sh", ["-n", "-c", script])
    refute VmSetUp.script("macos", %{source | ca_pem: nil}) =~ "ca.pem"

    assert {:ok, cloud_config} = source |> then(&VmSetUp.script(nil, &1)) |> YamlElixir.read_from_string()

    assert [%{"path" => "/etc/symphony-agent/url", "content" => "https://it's.symphony.test/agent"}, %{"path" => "/etc/symphony-agent/ca.pem"}, %{"path" => "/etc/symphony-agent/set-up.sh"}] =
             cloud_config["write_files"]

    assert cloud_config["runcmd"] == [["sh", "/etc/symphony-agent/set-up.sh"]]
    # Off however it went: the machine waits for that, and reads what it says.
    assert cloud_config["power_state"] == %{"mode" => "poweroff"}
    assert {:ok, %{"write_files" => [_url, _script]}} = %{source | ca_pem: nil} |> then(&VmSetUp.script(nil, &1)) |> YamlElixir.read_from_string()
  end
end
