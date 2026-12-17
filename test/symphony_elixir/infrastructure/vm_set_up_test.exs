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
    assert [%{"path" => "/etc/symphony-agent/url", "content" => "https://it's.symphony.test/agent"}, %{"path" => "/etc/symphony-agent/ca.pem"}] = cloud_config["write_files"]
    assert ["sh", "-c", "/usr/local/bin/symphony-agent set-up"] = List.last(cloud_config["runcmd"])
    # Off once the set-up left its mark: a VM that stays on is one that is not whole.
    assert cloud_config["power_state"] == %{"mode" => "poweroff", "condition" => "test -f /etc/symphony-agent/set-up"}
    assert {:ok, %{"write_files" => [_url]}} = %{source | ca_pem: nil} |> then(&VmSetUp.script(nil, &1)) |> YamlElixir.read_from_string()
  end
end
