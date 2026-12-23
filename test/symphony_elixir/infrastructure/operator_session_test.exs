defmodule SymphonyElixir.Infrastructure.OperatorSessionTest do
  # A person's SSH session on a Mac's host VM: who may be reached, with what, and its two records.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Entity, Host, OperatorKey, OperatorSession, Store}

  @host_key "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMU+Gr58Apto+3nx5U71UD4jaUFqcQNfogu4cjPB8oPJ"

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    machine = machine!("tony-mac")
    %{host: host_vm, user_data: script} = host_vm!(machine)
    enrol_agent!(script)
    report_machine!(machine)
    {:ok, public_key} = OperatorKey.ensure_public_key()
    %{machine: machine, host_vm: host_vm, script: script, public_key: public_key}
  end

  defp machine!(name) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: machine}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.3.0", kind: "machine"})
    machine
  end

  defp host_vm!(machine, platform \\ "macos") do
    {:ok, enrolled} = Infrastructure.enrol_host_vm(machine.id, platform: platform, making: "create")
    enrolled
  end

  # A person's recreate, confirmed as shown.
  defp recreate!(context) do
    %{digest: shown} = Infrastructure.recreate_erasure(host!(context))
    {:ok, host} = Infrastructure.recover_host_vm(context.host_vm.id, :recreate, "director", [], shown)
    host
  end

  # What the VM's agent does first: it trades the script's token for its credential.
  defp enrol_agent!(script) do
    [_, token] = Regex.run(~r{printf '%s' '([^']+)' > /etc/symphony-agent/enrolment-token}, script)
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "symphony-host", agent_version: "0.3.0"})
    host.agent_credential_id
  end

  defp report!(host, fields) do
    {:ok, _host} = Infrastructure.report_host(host.id, Map.merge(%{"status" => "live", "services" => %{}, "machine" => %{}, "agent_version" => "0.3.0"}, fields))
  end

  defp report_machine!(machine, host_vm \\ %{}), do: report!(machine, %{"host_vm" => Map.merge(%{"state" => "Running", "address" => "192.168.64.5"}, host_vm)})

  defp report_vm!(host_vm, access), do: report!(host_vm, %{"agent_arch" => "darwin-arm64", "operator_access" => access})

  defp access(public_key, changes \\ %{}), do: Map.merge(%{"provisioned" => true, "authorized_key" => public_key, "host_key" => @host_key}, changes)

  defp refusal(wanted, command \\ nil) do
    assert {:error, reason} = Infrastructure.start_operator_session(wanted, command, "tony")
    assert {:operator_session_refused, sentence} = reason
    assert Infrastructure.refusal_message(reason) == sentence
    assert sessions() == []
    sentence
  end

  defp sessions, do: Enum.filter(Infrastructure.events(), &String.starts_with?(&1.type, "infrastructure.operator_session_"))

  test "a session is answered with the VM's address and its pinned host key, and is on the ledger from start to end", context do
    %{host_vm: %{id: host_id}, public_key: public_key} = context
    report_vm!(context.host_vm, access(public_key))

    assert {:ok, connection} = Infrastructure.start_operator_session("symphony-host", "sudo -n id -u", "tony")

    assert %{
             session_id: "ssh_" <> _rest = session_id,
             host_id: ^host_id,
             name: "symphony-host (tony-mac)",
             address: "192.168.64.5",
             user: "symphony-operator",
             host_key: @host_key
           } = connection

    assert connection.key_file == OperatorKey.private_key_file()

    assert [%{type: "infrastructure.operator_session_started", payload: %{host_id: ^host_id, session_id: ^session_id, person: "tony", command: "sudo -n id -u"}}] = sessions()

    assert Infrastructure.finish_operator_session(session_id, 3) == :ok
    assert [_started, %{type: "infrastructure.operator_session_ended", payload: %{host_id: ^host_id, session_id: ^session_id, exit_status: 3}}] = sessions()

    assert {:error, {:operator_session_refused, "That session's end is already recorded."}} = Infrastructure.finish_operator_session(session_id, 0)
    assert {:error, {:not_found, "ssh_none"}} = Infrastructure.finish_operator_session("ssh_none", 0)

    # By its id and by its full name, with no command.
    for wanted <- [host_id, "symphony-host (tony-mac)"] do
      assert {:ok, %{host_id: ^host_id}} = Infrastructure.start_operator_session(wanted, nil, "tony")
    end

    assert [latest, _by_id, first] = Infrastructure.list_operator_sessions()
    assert %{command: "interactive", end_recorded: false, ended_at: nil, exit_status: nil} = latest
    assert %{session_id: ^session_id, exit_status: 3, end_recorded: true, ended_at: at} = first
    assert %DateTime{} = at
  end

  # The person diagnoses a VM that went silent: its last report is what is known of it.
  test "a VM under restart or silent is still reached", context do
    report_vm!(context.host_vm, access(context.public_key))
    {:ok, _host} = Infrastructure.recover_host_vm(context.host_vm.id, :restart, "director")
    assert {:ok, _connection} = Infrastructure.start_operator_session("symphony-host", nil, "tony")
  end

  test "a host that isn't there, is named twice or is not a Mac's host VM is refused by name", context do
    id = context.host_vm.id
    assert refusal("lab") == ~s|Symphony knows no host "lab". Its host VMs are symphony-host (tony-mac) [#{id}].|
    assert refusal("tony-mac") == "tony-mac is a machine: a session opens on its host VM, symphony-host (tony-mac) [#{id}]."

    add_vm = fn -> Store.insert(Host, Entity.new(Host, %{name: "android", machine_id: context.machine.id, vm_name: "android"}, DateTime.utc_now())) end
    {:ok, :ok, []} = Store.write(fn -> {:ok, add_vm.(), []} end)
    assert refusal("tony-mac") =~ "a session opens on one of its host VMs, symphony-host (tony-mac) [#{id}], android (tony-mac) ["

    other = machine!("tony-pc")
    assert refusal("tony-pc") == "tony-pc is a machine with no host VM: a session opens on a host VM."
    %{host: linux} = host_vm!(other, nil)
    report!(linux, %{"agent_arch" => "amd64"})

    assert refusal("symphony-host") ==
             ~s|More than one host is named "symphony-host": use the id of one of symphony-host (tony-mac) [#{id}], symphony-host (tony-pc) [#{linux.id}].|

    assert refusal("symphony-host (tony-pc)") =~ "symphony-host (tony-pc) is a Linux host, which takes one command at a time, not a shell"

    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: lab}} = Infrastructure.enrol_host(token, %{name: "lab"})
    assert refusal(lab.id) == "lab runs on no machine Symphony knows, so Symphony has no address for it."

    :ok = RunStore.clear()
    assert refusal("lab") == ~s(Symphony knows no host "lab". It has no host VM yet.)
  end

  test "a VM that is off, has no address or is being recreated is refused with why", context do
    report_vm!(context.host_vm, access(context.public_key))
    report_machine!(context.machine, %{"state" => "Off"})
    assert refusal("symphony-host") == ~s|symphony-host (tony-mac) is not running: its machine says the VM is "Off".|

    for address <- ["", "-oProxyCommand=x"] do
      report_machine!(context.machine, %{"address" => address})
      assert refusal("symphony-host") == "symphony-host (tony-mac) has no address yet: its machine has reported none for the VM."
    end

    report_machine!(context.machine)
    recreate!(context)
    assert refusal("symphony-host") == "symphony-host (tony-mac) is being recreated: try again once it reports."
  end

  test "a VM whose SSH access Symphony can't use is refused with why", context do
    name = "symphony-host (tony-mac)"
    not_yet = "#{name} has not reported its SSH host key yet: try again once its agent reports."
    assert refusal("symphony-host") == not_yet

    # An agent that updated itself on a VM provisioned before the access, and one from before it.
    for access <- [nil, %{"provisioned" => false}] do
      report_vm!(context.host_vm, access)
      assert refusal("symphony-host") == "#{name} was made before Symphony gave its host VMs SSH access: recreate it."
    end

    report_vm!(context.host_vm, access(context.public_key, %{"error" => "the SSH host key: permission denied"}))
    assert refusal("symphony-host") == "#{name} could not read its own SSH access: the SSH host key: permission denied"

    report_vm!(context.host_vm, access(context.public_key, %{"host_key" => "ssh-rsa AAAA\nevil"}))
    assert refusal("symphony-host") == "#{name} reported no SSH host key Symphony can pin: recreate it."

    for key <- [nil, "ssh-ed25519 AAAAother symphony-operator"] do
      report_vm!(context.host_vm, access(key))
      assert refusal("symphony-host") == "#{name} lets in another key than this Symphony's: recreate it."
    end

    # Its machine asks for a new VM's script: the old VM's host key is not the new one's.
    report_vm!(context.host_vm, access(context.public_key))
    %{user_data: script} = host_vm!(context.machine)
    assert refusal("symphony-host") == not_yet
    enrol_agent!(script)
    assert refusal("symphony-host") == not_yet
    report_vm!(context.host_vm, access(context.public_key))
    assert {:ok, _connection} = Infrastructure.start_operator_session("symphony-host", nil, "tony")
  end

  # The old VM runs, and its agent reports, until the machine replaces it: no heartbeat of it, whatever
  # its time, gives its host key to the new VM.
  test "while a VM is replaced, only the agent its last script enrols says its SSH access", context do
    not_yet = "symphony-host (tony-mac) has not reported its SSH host key yet: try again once its agent reports."
    old_credential = host!(context).agent_credential_id
    old_access = access(context.public_key, %{"host_key" => "ssh-ed25519 AAAAold"})
    new_access = access(context.public_key)
    report = fn access, credential -> Infrastructure.report_host(context.host_vm.id, %{"status" => "live", "agent_arch" => "darwin-arm64", "operator_access" => access}, credential) end

    # Two scripts: the first VM's making failed, and the machine asked again.
    %{user_data: first} = host_vm!(context.machine)
    %{user_data: last} = host_vm!(context.machine)
    assert {:ok, _host} = report.(old_access, old_credential)
    assert refusal("symphony-host") == not_yet

    first_credential = enrol_agent!(first)
    assert {:ok, _host} = report.(old_access, first_credential)
    assert refusal("symphony-host") == not_yet

    # A report on its way as the new agent enrols is the old agent's still.
    new_credential = enrol_agent!(last)
    assert report.(old_access, first_credential) == {:error, :unauthorized}
    assert refusal("symphony-host") == not_yet

    assert {:ok, _host} = report.(new_access, new_credential)
    assert {:ok, %{host_key: @host_key}} = Infrastructure.start_operator_session("symphony-host", nil, "tony")
  end

  # The machine asked for a script and then failed to delete the old VM, which it stopped: the VM
  # starts again, and its agent with it.
  test "a VM kept by a recreate that failed gets its SSH access back once its agent starts again", context do
    not_yet = "symphony-host (tony-mac) has not reported its SSH host key yet: try again once its agent reports."
    credential = host!(context).agent_credential_id
    old_access = access(context.public_key, %{"host_key" => "ssh-ed25519 AAAAold"})
    report = &report_started!(context.host_vm, &1, &2, credential)
    report.(old_access, seconds_from_now(-600))

    %{recovery: %{"id" => step_id}} = recreate!(context)
    asked = [platform: "macos", making: "recreate", step_id: step_id]
    {:ok, %{user_data: script}} = Infrastructure.enrol_host_vm(context.machine.id, asked)
    report_machine!(context.machine, %{"last_command" => %{"type" => "vm.recreate", "ok" => false, "error" => "removing the host VM: busy"}})
    # Still the agent from before, or one that does not say when it started.
    for started_at <- [seconds_from_now(-600), "soon", nil] do
      report.(old_access, started_at)
      assert refusal("symphony-host") == not_yet
    end

    report.(old_access, seconds_from_now(5))
    assert {:ok, %{host_key: "ssh-ed25519 AAAAold"}} = Infrastructure.start_operator_session("symphony-host", nil, "tony")

    # The script is used after all: the old VM's host key is not the new one's, from the enrolment on.
    new_credential = enrol_agent!(script)
    assert {:error, {:operator_session_refused, ^not_yet}} = Infrastructure.start_operator_session("symphony-host", nil, "tony")
    report_started!(context.host_vm, access(context.public_key), seconds_from_now(10), new_credential)
    assert {:ok, %{host_key: @host_key}} = Infrastructure.start_operator_session("symphony-host", nil, "tony")
  end

  # Two requests at once: the older one's wait is written last, over the newer one's.
  test "a VM made with the newer of two scripts is reached though the older was stored last", context do
    %{user_data: older} = host_vm!(context.machine)
    awaited = Map.take(host!(context), [:operator_access_token_id, :operator_access_minted_at])
    assert older =~ awaited.operator_access_token_id
    %{user_data: newer} = host_vm!(context.machine)
    assert host!(context).operator_access_minted_at > awaited.operator_access_minted_at
    credential = enrol_agent!(newer)
    {:ok, _host, _events} = Store.write(fn -> with {:ok, host} <- Store.update(Host, context.host_vm.id, awaited, DateTime.utc_now()), do: {:ok, host, []} end)

    report_started!(context.host_vm, access(context.public_key), seconds_from_now(5), credential)
    assert {:ok, %{host_key: @host_key}} = Infrastructure.start_operator_session("symphony-host", nil, "tony")
  end

  defp seconds_from_now(seconds), do: DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.to_iso8601()

  defp report_started!(host_vm, access, started_at, credential) do
    report = %{"status" => "live", "agent_arch" => "darwin-arm64", "operator_access" => access, "agent_started_at" => started_at}
    {:ok, _host} = Infrastructure.report_host(host_vm.id, report, credential)
  end

  # A script that could not be minted replaces no VM.
  test "a refused script leaves the VM its SSH access", context do
    report_vm!(context.host_vm, access(context.public_key))
    assert {:error, _reason} = Infrastructure.enrol_host_vm(context.machine.id, platform: "macos", agent_url: "ftp://x/agent")
    assert {:ok, _connection} = Infrastructure.start_operator_session("symphony-host", nil, "tony")
  end

  defp host!(%{host_vm: %{id: id}}), do: Enum.find(Infrastructure.list_hosts(), &(&1.id == id))

  test "what the ledger could not hold opens no session", context do
    report_vm!(context.host_vm, access(context.public_key))
    assert refusal("symphony-host", "  ") == "The command is empty."
    assert refusal("symphony-host", String.duplicate("x", 10_001)) == "The command is longer than the 10000 characters the ledger records."
    assert refusal("symphony-host", <<"ls ", 0xFF>>) == "The command is not UTF-8 text, so it can't be recorded."
    assert {:error, {:operator_session_refused, "The person is empty."}} = Infrastructure.start_operator_session("symphony-host", nil, "")
  end

  test "the script carries the public key only, and nothing of the private one is in a record", context do
    private_key = File.read!(OperatorKey.private_key_file())
    secret_lines = private_key |> String.split("\n", trim: true) |> Enum.reject(&String.starts_with?(&1, "-----"))
    assert context.script =~ "\n/opt/symphony/symphony-agent provision-operator -authorized-key '#{context.public_key}'\n"

    report_vm!(context.host_vm, access(context.public_key))
    {:ok, connection} = Infrastructure.start_operator_session("symphony-host", nil, "tony")
    kept = inspect([context.script, connection, Infrastructure.events(), Store.read(fn -> Store.all(Host) end)], limit: :infinity, printable_limit: :infinity)
    for line <- ["PRIVATE KEY" | secret_lines], do: refute(kept =~ line)
  end

  test "a report's access keeps what it knows, and a host with no report has none to forget" do
    assert OperatorSession.read_report("no") == nil
    assert OperatorSession.read_report(%{"provisioned" => "yes", "host_key" => "", "error" => 3, "other" => "x"}) == %{"provisioned" => false}
    assert OperatorSession.forget_access(nil) == nil
  end

  test "a live session opens on a VM only: a machine is refused, and the person is recorded", context do
    now = DateTime.utc_now()

    assert {:error, {:operator_session_refused, "tony-mac is a machine: a session opens on one of its VMs."}} =
             OperatorSession.start_vm_session("tony-mac", "shell", "tony", nil, now)

    assert {:error, {:operator_session_refused, "The person is empty."}} = OperatorSession.start_vm_session("symphony-host", "shell", "", nil, now)
    assert {:error, {:operator_session_refused, _no_such}} = OperatorSession.start_vm_session("nowhere", "shell", "tony", nil, now)
    assert context.machine.kind == "machine"
  end
end
