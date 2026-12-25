defmodule SymphonyElixir.Infrastructure.HostVmTest do
  # A machine's agent owns its host VM; Symphony decides its recovery from what both report
  # (SymphonyElixir.Infrastructure.HostVm), and the machine's agent carries it out.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{AuditLog, DirectorMoves, Infrastructure, SavedEnvironments, TicketEvents}
  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, Host, HostContents, HostVm, HostVmReports}
  alias SymphonyElixir.Infrastructure.{OperatorKey, Secret, Store}
  alias SymphonyElixir.RemoteRuns.{Control, Dispatcher, Placement}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  @now ~U[2026-12-07 12:00:00Z]

  defp ago(seconds), do: @now |> DateTime.add(-seconds) |> DateTime.to_iso8601()

  defp machine!(name \\ "tony-pc") do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: machine}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.3.0", kind: "machine"})
    machine
  end

  # One whose agent said, at its last report, that nothing but runs lives on it.
  defp host_vm!(machine, projects \\ []) do
    {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine.id, making: "create")
    {:ok, _} = host |> enrolled!() |> Map.fetch!(:id) |> Infrastructure.report_host(vm_report(projects))
    get(host)
  end

  # Its agent enrolled: the token of the VM as it is now is used.
  defp enrolled!(host) do
    %{vm_made: %{"token_id" => token_id}} = get(host)
    at = DateTime.to_iso8601(DateTime.utc_now())
    {:ok, _, []} = Store.write(fn -> with {:ok, secret} <- Store.update(Secret, token_id, %{used_at: at}, DateTime.utc_now()), do: {:ok, secret, []} end)
    set!(host, %{enrolled_at: at})
  end

  defp vm_report(projects, more \\ %{}) do
    contents = if is_list(projects), do: %{"projects" => projects, "age_seconds" => 0}, else: projects
    Map.merge(%{"status" => "live", "services" => %{}, "contents" => contents}, more)
  end

  defp before_now(seconds), do: DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601()

  # Its machine has reported all the while.
  defp silent!(host, recovery, seconds \\ 900) do
    set!(%{id: host.machine_id}, %{last_reported_at: before_now(30), heard_since: before_now(7_200)})
    recovery = if recovery, do: %{"step" => recovery, "at" => before_now(481), "by" => "symphony"}
    set!(host, %{last_reported_at: before_now(seconds), recovery: recovery})
  end

  defp set!(host, changes) do
    {:ok, host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host.id, changes, DateTime.utc_now()), do: {:ok, host, []} end)
    host
  end

  defp erasure(host), do: Infrastructure.recreate_erasure(get(host))

  # By an agent that has run for two hours, unless `more` says when it started.
  defp report!(host, projects, more \\ %{}) do
    started = DateTime.utc_now() |> DateTime.add(-7_200) |> DateTime.to_iso8601()
    {:ok, _} = Infrastructure.report_host(host.id, vm_report(projects, Map.merge(%{"agent_started_at" => started}, more)))
  end

  defp get(host), do: Store.read(fn -> Store.get(Host, host.id) end)

  defp machine_report(host_vm \\ %{}) do
    %{
      "status" => "live",
      "services" => %{},
      "machine" => %{"vcpu" => 12},
      "agent_version" => "0.3.0",
      "host_vm" => Map.merge(%{"state" => "Running", "heartbeat" => "OkApplicationsUnknown", "guest_reachable" => false, "address" => "192.168.231.10"}, host_vm)
    }
  end

  defp token_in(script) do
    [_, token] = Regex.run(~r{printf '%s' '([^']+)' > /etc/symphony-agent/enrolment-token}, script)
    token
  end

  defp event_types, do: Enum.map(Infrastructure.events(), & &1.type)

  describe "a machine and its host VM" do
    test "a machine enrols as one; its host VM is its child, enrolled by cloud-init with a token of its own" do
      machine = machine!()
      assert machine.kind == "machine"

      assert {:ok, %{host: host, user_data: user_data}} = Infrastructure.enrol_host_vm(machine.id, agent_url: "http://192.168.1.20:4000/agent")
      assert %{name: "symphony-host", machine_id: machine_id, kind: "host", provider_account_id: "pac_owned", created_by: "symphony"} = host
      assert machine_id == machine.id
      assert String.starts_with?(user_data, "#cloud-config\n")
      assert user_data =~ ~s(content: "http://192.168.1.20:4000/agent")
      [_, token] = Regex.run(~r{/etc/symphony-agent/enrolment-token\n    permissions: "0600"\n    content: "([^"]+)"}, user_data)

      assert {:ok, %{host: enrolled}} = Infrastructure.enrol_host(token, %{name: "symphony-host", agent_version: "0.3.0"})
      assert enrolled.id == host.id

      # A recreate asks again: the same child, a new token.
      assert {:ok, %{host: again, user_data: other}} = Infrastructure.enrol_host_vm(machine.id, making: "create")
      assert again.id == host.id
      refute other == user_data
      assert Enum.count(Infrastructure.list_hosts()) == 2
      assert HostVm.first_host_vm(machine.id).id == host.id
      assert "infrastructure.host_vm_added" in event_types()
    end

    # A Mac's host VM is a macOS guest of tart, with no cloud-init: its machine asks for the script
    # that provisions it, run as root in the guest, which carries the same single-use token.
    test "a Mac's host VM gets the script that provisions a macOS guest, with a token of its own" do
      machine = machine!("tony-mac")

      assert {:ok, %{host: host, user_data: script}} = Infrastructure.enrol_host_vm(machine.id, platform: "macos")
      assert %{name: "symphony-host", kind: "host", created_by: "symphony"} = host
      {:ok, public_key} = OperatorKey.public_key()
      enrolment = %{agent_url: "https://symphony.test/agent", tailnet_auth_key: nil, operator_public_key: public_key, computer_name: "symphony-host"}
      assert script == Infrastructure.macos_enrolment_script(token_in(script), enrolment)
      # The VM's own name, not the image's: every VM of one copy would otherwise have the same one.
      assert script =~ "\nscutil --set ComputerName 'symphony-host'\nscutil --set LocalHostName 'symphony-host'\nscutil --set HostName 'symphony-host'\n"
      assert String.starts_with?(script, "#!/bin/sh\n")
      assert script =~ "printf '%s' 'https://symphony.test/agent' > /etc/symphony-agent/url\n"
      assert script =~ "[ -x /opt/homebrew/bin/mise ] || brew install --quiet mise\n"
      assert script =~ "\"$(cat /etc/symphony-agent/url)/binary/darwin-arm64\""
      assert script =~ "<key>KeepAlive</key>\n\t<true/>"
      # The desktop user and its auto-login are made before the machine's restart, where the daemon
      # starts: the script never starts it, so the restart cuts no enrolment short.
      assert script =~ "mv -f /opt/symphony/symphony-agent.new /opt/symphony/symphony-agent\n"
      # A person's SSH sessions, before the long steps: a host that can't have them fails at once.
      assert script =~ "\n/opt/symphony/symphony-agent provision-operator -authorized-key '#{public_key}'\n# The desktop user"
      # Then, once, what UI sessions and desktop jobs need beyond that user; a failed step fails the
      # script (set -eu).
      assert script =~ "\n/opt/symphony/symphony-agent desktop-user\n# Once: "
      assert script =~ "\n/opt/symphony/symphony-agent provision-desktop\n# Started at boot"
      assert script =~ "\nset -eu\n"
      assert script =~ "cat > /Library/LaunchDaemons/com.tonypine.symphony.agent.plist <<'PLIST'\n"
      refute script =~ "launchctl"
      refute script =~ "tailscale"

      assert {:ok, %{host: enrolled}} = Infrastructure.enrol_host(token_in(script), %{name: "symphony-host", agent_version: "0.3.0"})
      assert enrolled.id == host.id
    end

    test "the macOS script quotes what it writes, and joins the tailnet with a key it then forgets" do
      enrolment = %{agent_url: "https://mac.ts.net/agent", operator_public_key: "ssh-ed25519 AAAA it's"}
      script = Infrastructure.macos_enrolment_script("sec_1.it's", Map.put(enrolment, :tailnet_auth_key, "tskey-auth-1"))

      assert script =~ ~s[(umask 077 && printf '%s' 'sec_1.it'\\''s' > /etc/symphony-agent/enrolment-token)]
      assert script =~ "printf '%s' 'tskey-auth-1' > /etc/symphony-agent/tailnet-auth-key"
      assert script =~ ~S(provision-operator -authorized-key 'ssh-ed25519 AAAA it'\''s')
      assert script =~ "/opt/homebrew/bin/tailscale up --auth-key="
      assert script =~ "rm -f /etc/symphony-agent/tailnet-auth-key\n"
      refute script =~ "ca.pem"
    end

    test "the macOS script writes Symphony's own authority, and the agent's download trusts it" do
      ca_pem = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"
      enrolment = %{agent_url: "https://192.168.1.5:4443/agent", ca_pem: ca_pem, operator_public_key: "ssh-ed25519 AAAA"}
      script = Infrastructure.macos_enrolment_script("sec_1.x", enrolment)

      assert script =~ "cat > /etc/symphony-agent/ca.pem <<'PEM'\n-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\nPEM\n"
      assert script =~ "--retry-delay 5 --cacert /etc/symphony-agent/ca.pem -o /opt/symphony/symphony-agent.new"
    end

    test "a host's name is the macOS guest's, written as macOS takes it; a host enrolled under an account keeps the image's" do
      script = Infrastructure.macos_enrolment_script("sec_1.x", %{agent_url: "https://a/agent", operator_public_key: "k", computer_name: "Mac Lab_1."})
      assert script =~ "scutil --set ComputerName 'mac-lab-1'\n"
      assert script =~ "scutil --set LocalHostName 'mac-lab-1'\n"

      {:ok, %{user_data: unnamed}} = Infrastructure.mint_enrolment_token("pac_owned", platform: "macos")
      refute unnamed =~ "scutil"
    end

    test "only a machine has a host VM" do
      {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
      {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "lab", kind: "nonsense"})
      assert host.kind == "host"
      assert {:error, :not_a_machine} = Infrastructure.enrol_host_vm(host.id)
      assert {:error, {:unknown_host, "hst_none"}} = Infrastructure.enrol_host_vm("hst_none")
      assert HostVm.first_host_vm("hst_none") == nil
    end
  end

  describe "what a page showing machines reads again" do
    test "every infrastructure write goes out on the live channel, under the infrastructure stream" do
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_events()
      machine = machine!()
      assert_receive {:ticket_event, %{issue_id: "infrastructure", type: "infrastructure.host_enrolled", repo_key: nil}}
      assert machine.kind == "machine"
    end

    test "a machine whose host VM changes state writes an event, and one that keeps its state writes none" do
      machine = machine!()
      {:ok, _machine} = Infrastructure.report_host(machine.id, machine_report())
      assert [%{payload: %{machine_id: machine_id, state: "Running"}}] = state_changes()
      assert machine_id == machine.id

      {:ok, _machine} = Infrastructure.report_host(machine.id, machine_report())
      assert length(state_changes()) == 1

      {:ok, _machine} = Infrastructure.report_host(machine.id, machine_report(%{"state" => "Off"}))
      assert [_running, %{payload: %{state: "Off", previous_state: "Running"}}] = state_changes()
    end

    test "a host silent past the window is recorded silent once, until it reports again; one that never reported is not" do
      machine = machine!()
      _never_reported = machine!("lab-pc")
      {:ok, _machine} = Infrastructure.report_host(machine.id, machine_report())
      reported_at = get(machine).last_reported_at
      later = DateTime.add(DateTime.utc_now(), Placement.silent_after_seconds() + 1)

      assert Infrastructure.record_silent_hosts(DateTime.utc_now()) == :ok
      assert silences() == []

      assert Infrastructure.record_silent_hosts(later) == :ok
      assert Infrastructure.record_silent_hosts(later) == :ok
      assert [%{payload: %{host_id: host_id, last_reported_at: ^reported_at}}] = silences()
      assert host_id == machine.id
      assert get(machine).silent_at == DateTime.to_iso8601(later)

      {:ok, _machine} = Infrastructure.report_host(machine.id, machine_report())
      assert get(machine).silent_at == nil
      silent_at = DateTime.to_iso8601(later)
      assert [%{payload: %{host_id: ^host_id, silent_at: ^silent_at}}] = heard_again()

      # Heard once: the next report is no news.
      {:ok, _machine} = Infrastructure.report_host(machine.id, machine_report())
      assert length(heard_again()) == 1
    end

    test "a silent machine is recorded with its host VMs that still report, and heard again with why its reports did not come" do
      machine = machine!()
      {:ok, %{host: host_vm}} = Infrastructure.enrol_host_vm(machine.id)
      {:ok, _machine} = Infrastructure.report_host(machine.id, machine_report())
      {:ok, _host_vm} = Infrastructure.report_host(host_vm.id, vm_report([]))
      long_ago = DateTime.utc_now() |> DateTime.add(-Placement.silent_after_seconds() - 1) |> DateTime.to_iso8601()
      set!(machine, %{last_reported_at: long_ago})

      log = capture_log(fn -> assert Infrastructure.record_silent_hosts(DateTime.utc_now()) == :ok end)
      vm_name = host_vm.name
      assert [%{payload: %{reporting_vms: [^vm_name]}}] = silences()
      assert Infrastructure.host_status(get(machine)) == "Agent not reporting"
      assert Infrastructure.host_silence(get(machine)) == %{"state" => "agent_not_reporting", "reporting_vms" => [vm_name]}
      assert Infrastructure.host_silence(get(host_vm)) == nil
      assert log =~ "host_silent host_id=#{machine.id} last_reported_at=#{long_ago} reporting_vms=[#{inspect(vm_name)}]"

      missed = %{"count" => 3, "since" => "2026-12-25T19:43:10Z", "error" => ~s(Post "https://symphony.example/agent/report": context deadline exceeded)}
      log = capture_log(fn -> {:ok, _machine} = Infrastructure.report_host(machine.id, Map.put(machine_report(), "missed_reports", missed)) end)
      assert [%{payload: %{cause: cause}}] = heard_again()
      assert cause == ~s(Its last 3 reports since 2026-12-25T19:43:10Z got no answer: Post "https://symphony.example/agent/report": context deadline exceeded)
      assert log =~ "host_reports_missed host_id=#{machine.id}"
    end
  end

  defp state_changes, do: Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_state_changed"))
  defp heard_again, do: Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_heard_again"))
  defp silences, do: Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_silent"))

  describe "recovery decisions" do
    defp pair(machine_seconds, host_seconds, recovery \\ nil) do
      machine = %{kind: "machine", last_reported_at: machine_seconds && ago(machine_seconds), created_at: ago(3_600)}
      reported_at = host_seconds && ago(host_seconds)
      host = %{kind: "host", machine_id: "hst_m", last_reported_at: reported_at, recovery: recovery, created_at: ago(3_600)}
      {machine, host}
    end

    test "a silent host whose machine reports is restarted, once per silence" do
      {machine, host} = pair(10, 200)
      assert HostVm.decide(machine, host, @now) == :restart

      {machine, host} = pair(10, 400, %{"step" => "restart", "at" => ago(120)})
      assert HostVm.decide(machine, host, @now) == :none
    end

    test "still silent after the boot window, it is recreated once, then Symphony waits" do
      # The guest has 180 s of it to shut down, and the rest to boot.
      {machine, host} = pair(10, 900, %{"step" => "restart", "at" => ago(470)})
      assert HostVm.decide(machine, host, @now) == :none
      {machine, host} = pair(10, 900, %{"step" => "restart", "at" => ago(481)})
      assert HostVm.decide(machine, host, @now) == :recreate

      {machine, host} = pair(10, 9_000, %{"step" => "recreate", "at" => ago(3_000)})
      assert HostVm.decide(machine, host, @now) == :none
    end

    test "a host that reports, or a silent machine, takes no action" do
      {machine, host} = pair(10, 30)
      assert HostVm.decide(machine, host, @now) == :none

      {machine, host} = pair(200, 900)
      assert HostVm.decide(machine, host, @now) == :none

      {machine, host} = pair(nil, nil)
      assert HostVm.decide(machine, host, @now) == :none
    end

    test "a host VM that never reported is given its first boot, from when it was made" do
      {machine, host} = pair(10, nil)
      assert HostVm.decide(machine, host, @now) == :restart
      assert HostVm.decide(machine, %{host | created_at: ago(600)}, @now) == :none
    end

    test "a VM its machine is making is left alone, and its first boot is counted from when it was made" do
      {machine, host} = pair(10, nil)
      making = Map.put(machine, :last_report, %{"host_vms" => [%{"name" => "symphony-host", "state" => "Running", "making" => true}]})
      assert HostVm.decide(making, host, @now) == :none
      assert HostVm.decide(machine, Map.put(host, :vm_making_at, ago(600)), @now) == :none
      assert HostVm.decide(machine, Map.put(host, :vm_making_at, ago(901)), @now) == :restart
      # One made again is heard from after: its old silence is no reason.
      assert HostVm.decide(machine, Map.merge(host, %{last_reported_at: ago(4_000), vm_making_at: ago(60)}), @now) == :none
    end

    test "each report of a machine that makes a VM moves the start of the VM's first boot" do
      machine = machine!("tony-mac")
      {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine.id, platform: "macos")
      report = fn vm -> Infrastructure.report_host(machine.id, Map.put(machine_report(), "host_vms", [Map.merge(%{"name" => "symphony-host", "state" => "Running"}, vm)])) end

      {:ok, _} = report.(%{"making" => true})
      assert %{vm_making_at: at} = get(host)
      assert is_binary(at)
      {:ok, _} = report.(%{})
      assert get(host).vm_making_at == at
    end

    test "the status a person reads" do
      {machine, host} = pair(200, 900)
      assert HostVm.status(host, machine, @now) == "Machine offline"
      assert HostVm.status(machine, nil, @now) == "Machine offline"
      assert HostVm.silence(machine, nil, @now, []) == %{"state" => "machine_offline", "reporting_vms" => []}

      # Another VM of the machine reports: the machine is on, and only its agent is not heard.
      assert HostVm.status(machine, nil, @now, ["web"]) == "Agent not reporting"
      assert HostVm.silence(machine, nil, @now, ["web"]) == %{"state" => "agent_not_reporting", "reporting_vms" => ["web"]}
      assert HostVm.status(host, machine, @now, ["web"]) == "Agent not reporting"
      assert HostVm.silence(host, machine, @now, ["web"]) == %{"state" => "agent_not_reporting", "reporting_vms" => []}
      # A VM that is heard, or that a person stopped, is not silent.
      {_machine, heard} = pair(200, 10)
      assert HostVm.silence(heard, machine, @now, ["web"]) == nil
      assert HostVm.silence(Map.put(host, :stopped_by, %{"by" => "Director"}), machine, @now, ["web"]) == nil

      {machine, host} = pair(10, 900, %{"step" => "restart", "at" => ago(10)})
      assert HostVm.status(host, machine, @now) == "Restarting host"
      assert HostVm.status(machine, nil, @now) == nil

      {machine, host} = pair(10, 900, %{"step" => "recreate", "at" => ago(10)})
      assert HostVm.status(host, machine, @now) == "Recreating host"

      {machine, host} = pair(10, 900, %{"step" => "restart", "at" => ago(10), "failed" => "Start-VM failed"})
      assert HostVm.status(host, machine, @now) == "Restart failed"

      # However long ago: what failed it is no reason to erase the VM.
      {machine, host} = pair(10, 900, %{"step" => "restart", "at" => ago(900), "failed" => "Start-VM failed"})
      assert HostVm.decide(machine, host, @now) == :none

      {machine, host} = pair(10, 900, %{"step" => "recreate", "at" => ago(10), "failed" => "the cloud image: offline"})
      assert HostVm.status(host, machine, @now) == "Recreate failed"
      assert HostVm.decide(machine, host, @now) == :none

      {machine, host} = pair(10, 10)
      assert HostVm.status(host, machine, @now) == nil
      assert HostVm.status(%{kind: "host", last_reported_at: ago(10)}, nil, @now) == nil

      # A new VM's checks, as long as it says so now.
      checked = Map.put(host, :last_report, %{"vm_check" => %{"state" => "failed", "failed" => "A container can't be started"}})
      assert HostVm.status(checked, machine, @now) == "Check failed: A container can't be started"
      assert HostVm.status(%{checked | last_reported_at: ago(900)}, machine, @now) == nil

      # A desktop still held is the status of a host that says so now, with a machine or without one.
      held = %{"unclosed_passes" => [%{"pass_id" => nil, "state" => "still_running", "holds_desktop" => true, "detail" => "QA (pid 7) still running"}]}
      assert HostVm.status(Map.put(host, :last_report, held), machine, @now) == "Desktop held: QA (pid 7) still running"
      assert HostVm.status(%{kind: "host", last_reported_at: ago(10), last_report: held}, nil, @now) == "Desktop held: QA (pid 7) still running"
      assert HostVm.status(%{kind: "host", last_reported_at: ago(900), last_report: held}, nil, @now) == nil

      # A change waiting on a VM that holds no run is about to be sent.
      waiting = %{"wanted" => %{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 60}}
      assert HostVm.status(Map.merge(host, %{id: "hst_vm_without_runs", vm_size_change: waiting}), machine, @now) == "Applying settings"
    end
  end

  describe "recovery from reports" do
    test "a machine's report while its host VM is silent restarts the VM: on the ledger, on the machine's stream" do
      machine = machine!()
      host = machine |> host_vm!() |> silent!(nil, 400)
      {:ok, []} = CommandStream.connect(machine.id, nil)

      assert {:ok, reported} = Infrastructure.report_host(machine.id, machine_report())
      assert reported.last_report["host_vm"] == %{"state" => "Running", "heartbeat" => "OkApplicationsUnknown", "guest_reachable" => false, "address" => "192.168.231.10"}

      host_id = host.id
      assert_receive {CommandStream, :command, %{type: "vm.restart", host_id: ^host_id, reason: reason}}
      assert reason =~ "has not reported"
      assert %{"step" => "restart", "by" => "symphony"} = get(host).recovery
      assert Infrastructure.host_status(get(host)) == "Restarting host"

      # The next report is within the same silence: no second restart.
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      refute_receive {CommandStream, :command, %{type: "vm.restart"}}, 50

      [event] = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_recovery"))
      assert %{host_id: ^host_id, step: "restart", by: "symphony"} = event.payload

      # Past the boot window, still silent: recreated, with the runs it held recorded as lost.
      :ok = RunStore.put_run_spec("run-lost", %{run_id: "run-lost", host_id: host.id})
      ticket = %{repo_key: "default", issue_id: "issue-lost", identifier: "SY-1"}
      :ok = RunStore.put_run_spec("run-lost-ticket", %{run_id: "run-lost-ticket", host_id: host.id, kind: "implementation", ticket: ticket})
      {:ok, _event} = TicketEvents.record("default", "issue-lost", "run.dispatched", %{run_id: "run-lost-ticket", host_id: host.id, kind: "implementation"}, run_id: "run-lost-ticket")
      set!(host, %{recovery: %{"step" => "restart", "at" => DateTime.utc_now() |> DateTime.add(-481) |> DateTime.to_iso8601(), "by" => "symphony"}})
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      assert_receive {CommandStream, :command, %{type: "vm.recreate", host_id: ^host_id}}
      assert Infrastructure.host_status(get(host)) == "Recreating host"
      assert TicketEvents.query("issue-lost", types: ["run.finished"], run_id: "run-lost-ticket", limit: :all) == []

      # The runs are lost with the VM: once its machine asks to erase it.
      assert {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: get(host).recovery["id"])
      allowed = Enum.find(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_erase_allowed"))
      assert Enum.sort(allowed.payload.lost_run_ids) == ["run-lost", "run-lost-ticket"]

      assert [%{payload: %{outcome: "lost", ended_because: "host_recreated"}}] =
               TicketEvents.query("issue-lost", types: ["run.finished"], run_id: "run-lost-ticket", limit: :all)

      # The recreated VM's agent reports: the recovery is over, and so is what a replace of the erased VM stopped on.
      set!(host, %{vm_replace: %{"stage" => "save", "stopped" => "SY-1's work could not be saved"}})
      {:ok, _} = Infrastructure.report_host(host.id, %{"status" => "live", "services" => %{}, "agent_started_at" => DateTime.to_iso8601(DateTime.utc_now())})
      assert %{recovery: nil, vm_replace: nil} = get(host)
      assert "infrastructure.host_recovered" in event_types()
      assert Infrastructure.host_status(get(host)) == nil
    end

    test "a report from the agent that was running before the step does not end the recovery" do
      machine = machine!()
      host = machine |> host_vm!()
      {:ok, _} = Infrastructure.recover_host_vm(host.id, :restart, "director")
      assert %{"by" => "director"} = get(host).recovery

      before = DateTime.utc_now() |> DateTime.add(-600) |> DateTime.to_iso8601()
      {:ok, _} = Infrastructure.report_host(host.id, %{"status" => "live", "services" => %{}, "agent_started_at" => before})
      assert get(host).recovery["step"] == "restart"

      # A start time that is not a time is no proof the agent restarted.
      {:ok, _} = Infrastructure.report_host(host.id, %{"status" => "live", "services" => %{}, "agent_started_at" => "soon"})
      assert get(host).recovery["step"] == "restart"

      # An agent that does not say when it started ends it on its first report.
      {:ok, _} = Infrastructure.report_host(host.id, %{"status" => "live", "services" => %{}})
      assert get(host).recovery == nil
    end

    test "a machine with no host VM yet, or one that reports, triggers nothing" do
      machine = machine!()
      assert {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      host = machine |> host_vm!() |> set!(%{last_reported_at: DateTime.to_iso8601(DateTime.utc_now())})
      assert {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      assert get(host).recovery == nil
    end

    test "the Director restarts or recreates a host VM through the same path; a host with no machine is refused" do
      machine = machine!()
      host = host_vm!(machine)
      {:ok, []} = CommandStream.connect(machine.id, nil)
      host_id = host.id

      assert {:ok, %{recovery: %{"step" => "recreate", "by" => "director"}}} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
      assert_receive {CommandStream, :command, %{type: "vm.recreate", host_id: ^host_id, reason: "The Director asked to recreate the host."}}

      assert {:error, :no_machine} = Infrastructure.recover_host_vm(machine.id, :restart, "director")
      assert {:error, {:unknown_host, "hst_none"}} = Infrastructure.recover_host_vm("hst_none", :restart, "director")
    end

    @by_hand [
      %{"name" => "storefront-production", "containers" => 2, "volumes" => ["postgres_data", "redis_data"]},
      %{"name" => "other-app", "containers" => 5},
      %{"name" => "kept-volume", "containers" => 0, "volumes" => ["kept-volume"]}
    ]
    @holds """
    Everything on this VM is deleted, data included:
    storefront-production: 2 containers, 2 volumes
    other-app: 5 containers
    kept-volume: 1 volume\
    """
    @unknown "Symphony can't tell what is on this VM. Everything on it is deleted, data included."

    test "what a recreate erases: named, nothing, or not known, with the machine and the tickets' sandboxes" do
      machine = machine!("tonypine-m2")
      host = host_vm!(machine, @by_hand)
      assert %{holds: "something", title: "Erase symphony-host on tonypine-m2?", message: @holds, cause: nil} = held = erasure(host)

      :ok = RunStore.put_run_spec("run-there", %{run_id: "run-there", host_id: host.id})
      with_run = erasure(host)
      assert with_run.message == @holds <> "\n\nSandboxes of tickets are deleted too."
      # A run that starts or ends is no other thing to confirm.
      assert with_run.digest == held.digest

      {:ok, _} = Infrastructure.report_host(host.id, vm_report([]))
      empty = erasure(host)
      assert %{holds: "nothing", title: "Recreate symphony-host on tonypine-m2?", message: "Sandboxes of tickets are deleted."} = empty
      :ok = RunStore.delete_run_spec("run-there")
      assert erasure(host).message == ""

      # An environment Symphony has there counts, deployed or not.
      SavedEnvironments.save!("cycle", "dev", %{host_id: host.id, services: ["redis"]})
      assert erasure(host).message == "Everything on this VM is deleted, data included:\ncycle-dev"
      assert erasure(machine) == nil
    end

    test "what lives on a host VM is not known when its agent never said, could not read it, or said it long ago" do
      machine = machine!()
      host = host_vm!(machine, @by_hand)
      known = erasure(host).digest

      for {contents, cause} <- [
            {nil, "Its agent has not said."},
            {%{"error" => "docker ps: exit status 1"}, "docker ps: exit status 1"},
            {%{"projects" => [], "age_seconds" => 3_600}, "Its agent last said at "}
          ] do
        machine = machine!()
        host = host_vm!(machine, [])
        {:ok, _} = Infrastructure.report_host(host.id, vm_report(contents))
        assert %{holds: "unknown", message: @unknown <> last_known, cause: said, digest: digest} = shown = erasure(host)
        assert shown.title == "Erase symphony-host on tony-pc?"
        assert last_known =~ ~r/\A\n\nLast known, \d+ \w+ \d{4}, \d\d:\d\d UTC: nothing\.\z/
        assert said =~ cause
        assert digest != known
      end
    end

    test "what was last known of a VM that can't be told now is named, with its time, and is part of what is confirmed" do
      host = host_vm!(machine!(), @by_hand)
      %{"read_at" => read_at} = get(host).last_report["contents"]
      {:ok, read_at, 0} = DateTime.from_iso8601(read_at)
      at = Calendar.strftime(read_at, "%-d %b %Y, %H:%M UTC")
      listed = "storefront-production: 2 containers, 2 volumes\nother-app: 5 containers\nkept-volume: 1 volume"

      for contents <- [nil, %{"error" => "docker ps: exit status 1"}, nil] do
        {:ok, _} = Infrastructure.report_host(host.id, vm_report(contents))
        assert %{holds: "unknown", message: @unknown <> last_known} = erasure(host)
        assert last_known == "\n\nLast known, #{at}:\n" <> listed
      end

      shown = erasure(host)
      for contents <- [@by_hand, nil], do: {:ok, _} = Infrastructure.report_host(host.id, vm_report(contents))
      refute erasure(host).digest == shown.digest

      {:ok, _} = Infrastructure.report_host(host.id, vm_report(tl(@by_hand)))
      {:ok, _} = Infrastructure.report_host(host.id, vm_report(nil))
      refute erasure(host).digest == shown.digest

      # Never said, with an environment of Symphony's there.
      never = enrolled!(elem(Infrastructure.enrol_host_vm(machine!().id, making: "create"), 1).host)
      SavedEnvironments.save!("cycle", "dev", %{host_id: never.id, services: ["redis"]})
      assert erasure(never).message == @unknown <> "\n\nEnvironments Symphony has on it:\ncycle-dev"
    end

    test "each volume counts by its name in what is confirmed, in any order" do
      host = host_vm!(machine!(), [%{"name" => "site", "containers" => 1, "volumes" => ["pg", "redis"]}])
      shown = erasure(host)
      {:ok, _} = Infrastructure.report_host(host.id, vm_report([%{"name" => "site", "containers" => 1, "volumes" => ["redis", "pg"]}]))
      assert erasure(host).digest == shown.digest
      {:ok, _} = Infrastructure.report_host(host.id, vm_report([%{"name" => "site", "containers" => 1, "volumes" => ["pg", "mail"]}]))
      assert %{message: message, digest: digest} = erasure(host)
      assert message == shown.message and digest != shown.digest
    end

    test "a time to come is not known: the clock was wrong" do
      host = host_vm!(machine!(), [])
      set!(host, %{last_report: %{"contents" => %{"projects" => [], "read_at" => before_now(-86_400)}}})
      assert erasure(host).holds == "unknown"
    end

    test "a Mac's VM with no docker holds nothing, as long as its agent never reported a container or a volume" do
      no_docker = %{"projects" => [], "no_docker" => true}
      host = host_vm!(machine!(), no_docker)
      assert erasure(host).holds == "nothing"

      {:ok, _} = Infrastructure.report_host(host.id, vm_report(@by_hand))
      {:ok, _} = Infrastructure.report_host(host.id, vm_report([]))
      assert erasure(host).holds == "nothing"
      {:ok, _} = Infrastructure.report_host(host.id, vm_report(no_docker))
      assert %{holds: "unknown", cause: "Docker is no longer on it."} = erasure(host)
    end

    test "after Symphony was away, a VM is not silent until it has had a window to report again" do
      machine = machine!()
      host = machine |> host_vm!(@by_hand) |> silent!(nil, 240)
      {:ok, []} = CommandStream.connect(machine.id, nil)
      set!(machine, %{last_reported_at: before_now(240)})

      # The machine's report comes first.
      for _report <- 1..2, do: {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      refute_receive {CommandStream, :command, _command}, 50
      assert get(host).recovery == nil

      # Still not heard a window later: silent.
      set!(machine, %{heard_since: before_now(Placement.silent_after_seconds() + 1)})
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      assert_receive {CommandStream, :command, %{type: "vm.restart"}}

      # Away again during the boot window: it counts from when Symphony is back, too.
      set!(host, %{recovery: Map.put(get(host).recovery, "at", before_now(600))})
      set!(machine, %{heard_since: before_now(200)})
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      assert %{"step" => "restart"} = recovery = get(host).recovery
      refute is_map_key(recovery, "kept")
    end

    test "a restart Symphony decided is withdrawn by any report of the VM's agent" do
      machine = machine!()
      host = machine |> host_vm!() |> silent!(nil)
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      assert get(host).recovery["step"] == "restart"
      report!(host, [])
      assert get(host).recovery == nil
      assert {:ok, []} = CommandStream.connect(machine.id, nil)
    end

    test "a silent host VM with more than runs on it, or not known, is kept: Symphony says so, once" do
      for {contents, reason} <- [{@by_hand, @holds}, {nil, @unknown}, {%{"error" => "docker ps: exit status 1"}, "docker ps: exit status 1"}] do
        machine = machine!()
        host = machine |> host_vm!(contents) |> silent!("restart")
        {:ok, []} = CommandStream.connect(machine.id, nil)
        for _report <- 1..2, do: {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
        refute_receive {CommandStream, :command, _command}, 50

        host_id = host.id
        assert Infrastructure.host_status(get(host)) == "Silent after restart"
        kept = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_kept" and &1.payload.host_id == host_id))
        assert [%{payload: %{reason: said}, summary: %{title: "Host silent after its restart, and not recreated"}}] = kept
        assert said =~ reason
        assert Infrastructure.host_vm_summary(machine.id).recreate.holds != "nothing"

        # The same agent reports again: it is not silent any more.
        {:ok, _} = Infrastructure.report_host(host.id, vm_report([], %{"agent_started_at" => DateTime.utc_now() |> DateTime.add(-7_200) |> DateTime.to_iso8601()}))
        assert Infrastructure.host_status(get(host)) == nil
      end
    end

    test "a host VM no agent ever ran on holds nothing: it is recreated by itself" do
      machine = machine!()
      {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine.id)
      assert erasure(host).holds == "nothing"
      {:ok, []} = CommandStream.connect(machine.id, nil)
      made = before_now(3_600)
      host = %{silent!(host, "restart") | last_reported_at: nil, created_at: made}
      {:ok, _, []} = Store.write(fn -> with :ok <- :mnesia.write({Host.table(), host.id, host}), do: {:ok, host, []} end)
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      assert_receive {CommandStream, :command, %{type: "vm.recreate", step_id: step_id}}
      assert {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: step_id)
    end

    test "a Recreate of a VM that holds something is refused with what, until that is confirmed; a Restart is not" do
      machine = machine!()
      host = host_vm!(machine, [%{"name" => "scratch", "containers" => 1}])
      {:ok, []} = CommandStream.connect(machine.id, nil)
      shown = erasure(host)

      assert {:error, {:recreate_erases, ^shown} = refusal} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
      assert Infrastructure.refusal_message(refusal) == "Erase symphony-host on tony-pc?\nEverything on this VM is deleted, data included:\nscratch: 1 container"
      refute_receive {CommandStream, :command, _command}, 50
      assert get(host).recovery == nil
      assert {:ok, _} = Infrastructure.recover_host_vm(host.id, :restart, "director")

      # What lives there changed since it was shown: confirmed again.
      {:ok, _} = Infrastructure.report_host(host.id, vm_report(@by_hand))
      assert {:error, {:recreate_erases, now}} = Infrastructure.recover_host_vm(host.id, :recreate, "director", [], shown.digest)
      assert now.message == @holds

      assert {:ok, %{recovery: %{"step" => "recreate", "reason" => reason}}} = Infrastructure.recover_host_vm(host.id, :recreate, "director", [], now.digest)
      assert reason =~ "The Director asked to recreate the host. Erase symphony-host on tony-pc?"
      assert_receive {CommandStream, :command, %{type: "vm.recreate"}}
    end
  end

  # Every way Symphony can have a VM erased ends at one question, asked by the machine's agent right before it
  # erases: `Infrastructure.enrol_host_vm/2`. A new way has to be a row here: `the senders` fails for one that is not.
  describe "the yes to erase a VM" do
    test "a recreate is allowed while it is the host's step and the VM holds what was confirmed" do
      for {name, projects, change, answer} <- [
            {"nothing there", [], fn _host -> :ok end, :yes},
            {"what was confirmed", @by_hand, fn _host -> :ok end, :yes},
            {"more since it was confirmed", @by_hand, &report!(&1, @by_hand ++ [%{"name" => "new", "containers" => 1}]), "new: 1 container"},
            {"something since it was empty", [], &report!(&1, @by_hand), "other-app: 5 containers"},
            {"unreadable since", [], &report!(&1, %{"error" => "docker ps"}), "docker ps"},
            {"a Restart after it", [], &({:ok, _} = Infrastructure.recover_host_vm(&1.id, :restart, "director")), "no longer asks"},
            {"another Recreate after it", [], &({:ok, _} = Infrastructure.recover_host_vm(&1.id, :recreate, "director")), "no longer asks"},
            {"the VM's agent started since", [], &report!(&1, [], %{"agent_started_at" => DateTime.to_iso8601(DateTime.utc_now())}), "no longer asks"}
          ] do
        machine = machine!()
        host = host_vm!(machine, projects)
        {:ok, %{recovery: %{"id" => step_id}}} = Infrastructure.recover_host_vm(host.id, :recreate, "director", [], erasure(host).digest)
        change.(host)
        asked = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: step_id)

        case answer do
          :yes ->
            assert {:ok, %{user_data: _}} = asked, name

          why ->
            assert {:error, {:keep_host_vm, sentence}} = asked, name
            assert(sentence =~ why, name)
        end
      end
    end

    test "a recreate Symphony decided ends at any report of the VM's agent, taken or not" do
      machine = machine!()
      host = machine |> host_vm!() |> silent!("restart")
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      assert %{"step" => "recreate", "id" => step_id} = get(host).recovery

      report!(host, @by_hand, %{"agent_started_at" => DateTime.utc_now() |> DateTime.add(-7_200) |> DateTime.to_iso8601()})
      assert get(host).recovery == nil
      assert {:ok, []} = CommandStream.connect(machine.id, nil)
      assert {:error, {:keep_host_vm, _}} = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: step_id)
    end

    test "a newer step takes the place of one the machine has not taken" do
      machine = machine!()
      host = host_vm!(machine)
      {:ok, _} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
      {:ok, _} = Infrastructure.recover_host_vm(host.id, :restart, "director")
      assert {:ok, [%{type: "vm.restart"}]} = CommandStream.connect(machine.id, nil)
    end

    test "making a VM where there is none is always allowed; replacing one, or an agent that doesn't say, only with nothing there" do
      for {making, projects, answer} <- [
            {"create", @by_hand, :yes},
            {"replace", [], :yes},
            {"replace", @by_hand, :no},
            {nil, [], :yes},
            {nil, @by_hand, :no},
            {"something else", @by_hand, :no},
            {"recreate", [], :no}
          ] do
        machine = machine!()
        host_vm!(machine, projects)
        asked = Infrastructure.enrol_host_vm(machine.id, making: making)
        if answer == :yes, do: assert({:ok, _} = asked), else: assert({:error, {:keep_host_vm, _}} = asked)
      end

      # An agent from before the question still carries a confirmed recreate out.
      machine = machine!()
      host = host_vm!(machine, @by_hand)
      {:ok, _} = Infrastructure.recover_host_vm(host.id, :recreate, "director", [], erasure(host).digest)
      assert {:ok, _} = Infrastructure.enrol_host_vm(machine.id)
    end

    test "a recreated VM holds nothing once its machine says it was made, until its agent enrols" do
      machine = machine!()
      host = host_vm!(machine, @by_hand)
      {:ok, %{recovery: %{"id" => step_id}}} = Infrastructure.recover_host_vm(host.id, :recreate, "director", [], erasure(host).digest)
      {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: step_id)
      # Allowed is not done: the old VM may still be there.
      assert erasure(host).message == @holds

      {:ok, _} = Infrastructure.report_host(machine.id, machine_report(%{"last_command" => %{"type" => "vm.recreate", "ok" => true, "step_id" => step_id}}))
      assert erasure(host).holds == "nothing"
      enrolled!(host)
      assert %{holds: "unknown", cause: "Its agent has not said."} = erasure(host)
    end

    test "what a VM reports wins over its being new, and any report since it was made ends that" do
      machine = machine!()
      host = host_vm!(machine, @by_hand)
      {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "create")
      assert erasure(host).holds == "nothing"
      {:ok, _} = Infrastructure.report_host(host.id, vm_report(@by_hand))
      assert erasure(host).message == @holds
      assert {:error, {:keep_host_vm, _}} = Infrastructure.enrol_host_vm(machine.id, making: "replace")

      {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "create")
      {:ok, _} = Infrastructure.report_host(host.id, vm_report(nil))
      assert erasure(host).holds == "unknown"
    end

    test "only the recreate the enrolment was asked for makes the VM a new one" do
      machine = machine!()
      host = host_vm!(machine, @by_hand)
      {:ok, %{recovery: %{"id" => step_id}}} = Infrastructure.recover_host_vm(host.id, :recreate, "director", [], erasure(host).digest)
      {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: step_id)
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report(%{"last_command" => %{"type" => "vm.recreate", "ok" => true, "step_id" => "vms_another"}}))
      assert erasure(host).message == @holds
    end

    test "what a confirmed recreate left half made is replaced, until the step ends or the VM holds something else" do
      half = fn ->
        machine = machine!()
        host = host_vm!(machine, @by_hand)
        {:ok, %{recovery: %{"id" => step_id}}} = Infrastructure.recover_host_vm(host.id, :recreate, "director", [], erasure(host).digest)
        {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: step_id)
        {machine, host, step_id}
      end

      outcome = fn machine, step_id, ok ->
        command = %{"type" => "vm.recreate", "ok" => ok, "error" => "qemu-img", "step_id" => step_id}
        {:ok, _} = Infrastructure.report_host(machine.id, machine_report(%{"state" => "Unfinished", "last_command" => command}))
      end

      {machine, _host, step_id} = half.()
      outcome.(machine, step_id, false)
      assert {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "replace")

      # The VM was not removed after all: its agent reports what was confirmed, then more.
      {machine, host, step_id} = half.()
      outcome.(machine, step_id, false)
      report!(host, @by_hand)
      report!(host, @by_hand ++ [%{"name" => "new", "containers" => 1}])
      assert {:error, {:keep_host_vm, _}} = Infrastructure.enrol_host_vm(machine.id, making: "replace")

      # Carried out: the step erases nothing more.
      {machine, host, step_id} = half.()
      outcome.(machine, step_id, true)
      refute is_map_key(get(host).recovery, "allowed_at")
      {:ok, _} = Infrastructure.report_host(host.id, vm_report(@by_hand, %{"agent_started_at" => before_now(-5)}))
      assert get(host).recovery == nil
      assert {:error, {:keep_host_vm, _}} = Infrastructure.enrol_host_vm(machine.id, making: "replace")
    end

    test "Symphony's own recreate needs to know what the VM holds when its machine asks, a confirmed one what it was shown" do
      for {by, answer} <- [{"symphony", :no}, {"director", :yes}] do
        machine = machine!()
        host = host_vm!(machine, [])
        contents = %{"projects" => [], "read_at" => before_now(3_700)}
        recovery = %{"step" => "recreate", "by" => by, "id" => "vms_late", "at" => before_now(3_600)}
        set!(host, %{last_reported_at: before_now(3_700), last_report: %{"contents" => contents}, recovery: recovery})
        asked = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: "vms_late")
        if answer == :yes, do: assert({:ok, _} = asked), else: assert({:error, {:keep_host_vm, _}} = asked)
      end
    end

    test "how a step that was replaced ended is not how the host's step did" do
      machine = machine!()
      host = host_vm!(machine)
      {:ok, %{recovery: %{"id" => earlier}}} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
      {:ok, _} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
      failed = %{"last_command" => %{"type" => "vm.recreate", "ok" => false, "error" => "no longer asked", "step_id" => earlier}}
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report(failed))
      assert Infrastructure.host_status(get(host)) == "Recreating host"
    end

    # Symphony has a VM erased by a command to its machine or by answering an enrolment, nowhere else. Each
    # place is here with what stands before it: a new one is added once the question above covers it.
    test "the places that can have a VM erased" do
      # Every command any VM is sent, and the yes to erase one: each listed with what it may erase.
      places =
        for file <- Path.wildcard("lib/**/*.ex"),
            line <- file |> File.read!() |> String.split("\n"),
            not String.starts_with?(String.trim(line), "#"),
            line =~ ~r/CommandStream\.send\(|mint_enrolment_token\(host\.id|\.enrol_host_vm\(/,
            do: {Path.basename(file), String.trim(line)}

      assert Enum.sort(places) ==
               Enum.sort([
                 # data.copy: a site's data written into the receiving VM's database, the one a move put there.
                 {"data_copy.ex", "{:ok, _command_id} = CommandStream.send(host_id, %{type: @type_name, host_id: host_id, copy_id: id, side: side, project: project, services: services})"},
                 # environments.changed: the agent applies its manifest; what it removes (a deploy's old containers, a
                 # moved site's old volumes) is what a person's deploy, adoption or confirmed removal asked.
                 {"adoption.ex", "{:ok, _id} = CommandStream.send(host.id, %{type: \"environments.changed\", host_id: host.id})"},
                 # The question itself, asked by the machine's agent.
                 {"agent_channel_controller.ex", "case Infrastructure.enrol_host_vm(conn.assigns.host.id, opts) do"},
                 # agent.update, host.command (a person's command, as root: theirs to answer for) and run.stop.
                 {"agent_update.ex", "{:ok, _id} = CommandStream.send(host_id, command)"},
                 # answer, question.ended and run.steer: words for a run, which erase nothing.
                 {"control.ex", "CommandStream.send(host_id, %{type: \"answer\", run_id: run_id, question_id: question_id, delivery_id: back_delivery_id(question), answer: notice})"},
                 {"control.ex", "CommandStream.send(host_id, %{type: \"answer\", run_id: run_id, question_id: question_id, delivery_id: delivery_id(question), answer: answer})"},
                 {"control.ex", "CommandStream.send(host_id, %{type: \"question.ended\", run_id: run_id, question_id: question_id, reason: reason})"},
                 {"control.ex", "{:ok, _id} = CommandStream.send(host_id, Map.merge(%{type: \"run.steer\", run_id: run_id, steer_id: steer_id, text: steer.text}, Map.take(steer, [:failed_step])))"},
                 {"deploys.ex", "{:ok, _id} = CommandStream.send(host_id, %{type: \"environments.changed\", host_id: host_id})"},
                 {"environment_removal.ex", "{:ok, _id} = CommandStream.send(host_id, %{type: \"environments.changed\", host_id: host_id})"},
                 # run.start, run.stop and run.remove: a ticket's or pull request's sandbox, removed once its ticket ended
                 # or its run was a pull request's (SandboxRemoval decides), never the VM or a site.
                 {"dispatcher.ex", "with {:ok, _stop} <- CommandStream.send(host_id, %{type: \"run.stop\", run_id: run_id}),"},
                 {"dispatcher.ex", "{:ok, _command_id} <- CommandStream.send(host_id, Map.put(start, :run_token, token)) do"},
                 {"dispatcher.ex", "{:ok, _command_id} <- CommandStream.send(place.host_id, start) do"},
                 {"dispatcher.ex", "{:ok, _command_id} = CommandStream.send(host_id, %{type: \"run.stop\", run_id: run_id})"},
                 # A run's end told to its host, which keeps its sandbox.
                 {"dispatcher.ex", "case CommandStream.send(host_id, %{type: \"run.stop\", run_id: run_id}) do"},
                 {"dispatcher.ex", "{:ok, _remove} <- CommandStream.send(host_id, %{type: \"run.remove\", run_id: run_id}) do"},
                 {"host_command.ex", "CommandStream.send(host_id, command)"},
                 # host.read_projects and host.read_passwords, which change nothing.
                 {"host_reading.ex", "{:ok, _command_id} = CommandStream.send(host_id, Map.merge(command, %{host_id: host_id, request_id: id}))"},
                 # The yes, behind `allow_making`.
                 {"host_vm.ex", "{:ok, %{user_data: user_data, secret_id: token_id} = minted} <- Infrastructure.mint_enrolment_token(host.id, [{:valid_seconds, @token_seconds} | opts]),"},
                 # Every command for a VM, which it names: restart, stop and start keep the disk,
                 # reconfigure only grows it; recreate erases nothing before the yes to its step_id. delete erases the
                 # VM for good: a person's alone, confirmed by the digest of what they were shown (`HostVm.delete/5`),
                 # and refused while the VM holds a site or its data.
                 {"host_vm.ex", "{:ok, _id} = CommandStream.send(machine_id(host), command)"},
                 {"runner_loss.ex", ~S|{:ok, _command_id} = CommandStream.send(host_id, %{type: "run.stop", run_id: run_id}, command_stream)|},
                 # job_vm.keep: a Mac deletes a job VM no repository's jobs need. A job VM holds one repository's GitHub
                 # jobs and nothing a person put there; what is kept between jobs is its cache disk, on the Mac, which
                 # stays. It is never a host VM: the Mac's agent deletes only VMs it made as job VMs (`jobvm`).
                 {"github_runners.ex", "{:ok, _id} = CommandStream.send(mac_id, %{type: \"job_vm.keep\", host_id: mac_id, repositories: repositories})"},
                 # job_vm.delete: the same VM, once a person asks and no job is in it, by the time it was made at.
                 {"macos_vms.ex", "do: {:ok, _id} = CommandStream.send(machine_id, %{type: \"job_vm.delete\", host_id: machine_id, name: name, repository: repository, made_at: vm[\"made_at\"]})"},
                 # github_runner.start and github_runner.stop: a runner beside what the VM holds; on a Mac, a runner in
                 # the repository's job VM, which the Mac makes for it and deletes as above. A stop that says untrusted
                 # (the runner ran a fork's code) has the Mac delete that job VM once its runners are gone, whatever
                 # job_vm.keep says, and the repository's cache disk with it, which that code could write to: a job
                 # VM and its cache again, never a host VM or anything a person put there.
                 {"runners.ex", "{:ok, _id} = CommandStream.send(host_id, Map.merge(%{type: \"github_runner.stop\", host_id: host_id, runner_id: runner_id}, more))"},
                 {"runners.ex", "{:ok, _id} = CommandStream.send(host_id, command)"},
                 # session.open: a person's shell on the VM, or its desktop to watch; what they do in it is theirs.
                 {"vm_session.ex", "CommandStream.send(host_id, command)"}
               ])
    end
  end

  describe "a VM its machine's earlier pairing made" do
    defp foreign(machine_id, host_id, hardware \\ "board-1") do
      %{"state" => "Foreign", "owner_machine_id" => machine_id, "owner_host_id" => host_id}
      |> machine_report()
      |> Map.put("hardware_id", hardware)
    end

    # An earlier pairing of the hardware, silent since.
    defp gone!(machine) do
      {:ok, _} = Infrastructure.report_host(machine.id, Map.put(machine_report(), "hardware_id", "board-1"))
      set!(machine, %{last_reported_at: before_now(900), vm_settings: %{"cpu_cores" => 4}})
    end

    test "is another hardware's only once a person says so: the notes are only what the machine says" do
      old = machine!()
      host = host_vm!(old, @by_hand)
      gone!(old)

      for hardware <- ["board-2", nil] do
        new = machine!()
        {:ok, _} = Infrastructure.report_host(new.id, foreign(old.id, host.id, hardware))
        assert get(host).machine_id == old.id
      end

      new = machine!()
      assert {:error, :no_vm_to_attach} = Infrastructure.attach_host_vm(new.id)
      assert Infrastructure.refusal_message(:no_vm_to_attach) =~ "no host to give this machine"
      assert {:error, {:unknown_host, "hst_none"}} = DirectorMoves.attach_host_vm("hst_none")
      {:ok, _} = Infrastructure.report_host(new.id, foreign(old.id, host.id, "board-2"))
      assert {:ok, %{id: id, machine_id: machine_id}} = DirectorMoves.attach_host_vm(new.id)
      assert {id, machine_id} == {host.id, new.id}
      assert erasure(host).message == @holds
      assert %{payload: %{action: "attach_host_vm"}} = Enum.find(Infrastructure.events(), &(&1.type == "person.action"))
    end

    test "is the new pairing's, with its host and nothing lost, once its old machine is gone" do
      old = machine!()
      host = host_vm!(old, @by_hand)
      new = machine!()
      {:ok, _} = Infrastructure.report_host(old.id, Map.put(machine_report(), "hardware_id", "board-1"))
      {:ok, _} = Infrastructure.report_host(new.id, foreign(old.id, host.id))
      assert get(host).machine_id == old.id

      gone!(old)
      {:ok, _} = Infrastructure.report_host(new.id, foreign(old.id, host.id))
      assert get(host).machine_id == new.id
      assert get(new).vm_settings == %{"cpu_cores" => 4}
      assert erasure(host).message == @holds
      assert %{payload: %{previous_machine_id: previous}, summary: %{title: "Host VM kept through a new pairing"}} = Enum.find(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_attached"))
      assert previous == old.id
    end

    test "takes the place of a host VM that never ran, and never of one that did" do
      never_ran = &Infrastructure.enrol_host_vm(&1.id, making: "create")
      ran = &{:ok, %{host: host_vm!(&1)}}

      for {made, taken?} <- [{never_ran, true}, {ran, false}] do
        old = machine!()
        host = host_vm!(old)
        gone!(old)
        new = machine!()
        {:ok, %{host: mine}} = made.(new)
        {:ok, _} = Infrastructure.report_host(new.id, foreign(old.id, host.id))
        assert get(host).machine_id == if(taken?, do: new.id, else: old.id)
        assert get(mine) == nil == taken?
      end
    end

    test "of a Symphony this one does not know is kept, never recovered, and erased only once confirmed" do
      machine = machine!("tonypine-m2")
      assert {:error, :no_machine} = Infrastructure.recover_host_vm(machine.id, :recreate, "director")
      {:ok, _} = Infrastructure.report_host(machine.id, foreign("hst_elsewhere", "hst_unknown"))
      assert %{holds: "unknown", title: "Erase symphony-host on tonypine-m2?", cause: "It was not made for this machine's pairing."} = shown = erasure(get(machine))

      assert {:error, {:keep_host_vm, _}} = Infrastructure.enrol_host_vm(machine.id)
      assert {:error, {:recreate_erases, _}} = Infrastructure.recover_host_vm(machine.id, :recreate, "director")
      assert {:ok, %{recovery: %{"id" => step_id}} = host} = Infrastructure.recover_host_vm(machine.id, :recreate, "director", [], shown.digest)
      assert erasure(get(machine)) == nil

      # Were it never carried out, Symphony does not go on by itself.
      silent!(host, "restart")
      {:ok, _} = Infrastructure.report_host(machine.id, foreign("hst_elsewhere", "hst_unknown"))
      assert get(host).recovery["step"] == "restart"

      {:ok, %{recovery: %{"id" => step_id}}} = Infrastructure.recover_host_vm(host.id, :recreate, "director", [], shown.digest) |> tap(fn _ -> step_id end)
      assert {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: step_id)
    end
  end

  describe "more of the reports" do
    test "what lives on a host is read only whole" do
      read = &HostContents.read_report(&1, @now)
      whole = %{"projects" => [%{"name" => "a", "containers" => 1}], "read_at" => DateTime.to_iso8601(@now)}
      assert read.(%{"projects" => [%{"name" => "a", "containers" => 1, "more" => 1}]}) == whole
      # Symphony's own connector holds nothing a recreate would lose; a volume under its name would.
      assert read.(%{"projects" => [%{"name" => "a", "containers" => 1}, %{"name" => "symphony_edge", "containers" => 1}]}) == whole
      assert %{"projects" => [_kept]} = read.(%{"projects" => [%{"name" => "symphony_edge", "containers" => 0, "volumes" => ["v"]}]})
      assert %{"read_at" => "2026-12-07T11:59:00Z"} = read.(%{"projects" => [], "age_seconds" => 60})

      for odd <- [
            %{"projects" => [%{"name" => "a"}]},
            %{"projects" => [%{"name" => "a", "containers" => 1, "volumes" => "v"}]},
            %{"projects" => [], "age_seconds" => -1},
            %{"projects" => "a"},
            [],
            nil
          ],
          do: assert(read.(odd) == nil)

      assert read.(%{"projects" => [], "error" => "docker ps"}) == %{"error" => "docker ps"}
    end

    test "a step the machine could not carry out comes back with its next report: on the host, its ledger and its status, once" do
      machine = machine!()
      host = machine |> host_vm!() |> silent!(nil, 400)
      {:ok, []} = CommandStream.connect(machine.id, nil)
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      assert_receive {CommandStream, :command, %{type: "vm.restart"}}

      # An outcome of another step, or one carried out, changes nothing.
      for command <- [%{"type" => "vm.recreate", "ok" => false, "error" => "x"}, %{"type" => "vm.restart", "ok" => true}] do
        {:ok, _} = Infrastructure.report_host(machine.id, machine_report(%{"last_command" => command}))
        assert Infrastructure.host_status(get(host)) == "Restarting host"
      end

      failed = %{"last_command" => %{"type" => "vm.restart", "ok" => false, "error" => "Start-VM failed"}}
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report(failed))
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report(failed))
      assert %{"step" => "restart", "failed" => "Start-VM failed"} = get(host).recovery
      assert Infrastructure.host_status(get(host)) == "Restart failed"
      host_id = host.id

      assert [%{payload: %{host_id: ^host_id, step: "restart", error: "Start-VM failed"}, summary: %{title: "Host restart failed"}}] =
               Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_step_failed"))

      # A failed restart is followed by nothing: a recreate would erase the VM for a fault that is not its own.
      set!(host, %{recovery: Map.put(get(host).recovery, "at", DateTime.utc_now() |> DateTime.add(-481) |> DateTime.to_iso8601())})
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      refute_receive {CommandStream, :command, _command}, 50

      # The Director recreates it.
      assert {:ok, _host} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
      assert_receive {CommandStream, :command, %{type: "vm.recreate"}}
      assert Infrastructure.host_status(get(host)) == "Recreating host"

      # A failed recreate: its status says so, and Symphony waits.
      no_reason = %{"last_command" => %{"type" => "vm.recreate", "ok" => false}}
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report(no_reason))
      assert Infrastructure.host_status(get(host)) == "Recreate failed"
      assert get(host).recovery["failed"] == "The machine gave no reason."
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      refute_receive {CommandStream, :command, _command}, 50

      # The Director can act: a new step clears the failure.
      assert {:ok, %{recovery: recovery}} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
      refute Map.has_key?(recovery, "failed")
      assert Infrastructure.host_status(get(host)) == "Recreating host"
    end

    test "how the last command ended reads only when it says a command and its outcome" do
      assert HostVmReports.read_command(%{"last_command" => %{"type" => "vm.recreate", "ok" => false, "error" => "offline"}}) ==
               %{type: "vm.recreate", ok: false, error: "offline", step_id: nil}

      assert HostVmReports.read_command(%{last_command: %{type: "vm.restart", ok: true, error: " "}}) ==
               %{type: "vm.restart", ok: true, error: nil, step_id: nil}

      assert HostVmReports.read_command(%{"last_command" => %{"type" => "run.start", "ok" => false}}) == nil
      assert HostVmReports.read_command(%{"last_command" => %{"type" => "vm.restart", "ok" => "no"}}) == nil
      assert HostVmReports.read_command(%{"last_command" => "failed"}) == nil
      assert HostVmReports.read_command(%{"state" => "Running"}) == nil
      assert HostVmReports.read_command(nil) == nil
    end

    @tag :tmp_dir
    test "the Director's Restart and Recreate are Director moves: an audit record and a person.action in the step's transaction", %{tmp_dir: tmp_dir} do
      machine = machine!()
      host = host_vm!(machine)
      {:ok, []} = CommandStream.connect(machine.id, nil)
      host_id = host.id

      assert {:ok, %{recovery: %{"step" => "restart", "by" => "director"}}} = DirectorMoves.recover_host(host.id, :restart, audit_log: [dir: tmp_dir])
      assert_receive {CommandStream, :command, %{type: "vm.restart", host_id: ^host_id}}
      assert {:ok, _} = DirectorMoves.recover_host(host.id, :recreate, audit_log: [dir: tmp_dir])

      actions = Enum.filter(Infrastructure.events(), &(&1.type == "person.action"))
      assert [%{payload: %{action: "restart_host", host_id: ^host_id}, summary: %{title: "The Director asked to restart the host"}}, %{payload: %{action: "recreate_host"}}] = actions
      assert Enum.all?(actions, &(&1.actor.kind == :person))

      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "director_move")
      assert [%{"move" => "restart_host", "host_id" => ^host_id, "host" => "symphony-host"}, %{"move" => "recreate_host"}] = Enum.to_list(stream)

      # A refused step records nothing.
      assert {:error, :no_machine} = DirectorMoves.recover_host(machine.id, :restart, audit_log: [dir: tmp_dir])
      assert length(Enum.filter(Infrastructure.events(), &(&1.type == "person.action"))) == 2
      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "director_move")
      assert length(Enum.to_list(stream)) == 2

      # An audit log that cannot be written leaves the move made, with a warning.
      file = Path.join(tmp_dir, "file")
      File.write!(file, "")

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert {:ok, _} = DirectorMoves.recover_host(host.id, :restart, audit_log: [dir: file])
             end) =~ "Failed to record director_move audit event: host_id=#{host_id}"
    end

    test "a report's host_vm keeps only what it knows" do
      machine = machine!()
      {:ok, reported} = Infrastructure.report_host(machine.id, machine_report(%{"secret" => "x", "state" => 3}))
      refute Map.has_key?(reported.last_report["host_vm"], "secret")
      refute Map.has_key?(reported.last_report["host_vm"], "state")

      # The VM's cores, memory and disk: whole numbers above zero only.
      {:ok, reported} = Infrastructure.report_host(machine.id, machine_report(%{"cpu_cores" => 4, "memory_gb" => "8", "disk_gb" => 0}))
      assert %{"cpu_cores" => 4} = reported.last_report["host_vm"]
      refute Map.has_key?(reported.last_report["host_vm"], "memory_gb")
      refute Map.has_key?(reported.last_report["host_vm"], "disk_gb")

      # A Mac's image's disk, the least its VM has: a whole number too.
      {:ok, reported} = Infrastructure.report_host(machine.id, machine_report(%{"image_disk_gb" => 120}))
      assert %{"image_disk_gb" => 120} = reported.last_report["host_vm"]
      {:ok, reported} = Infrastructure.report_host(machine.id, machine_report(%{"image_disk_gb" => "120"}))
      refute Map.has_key?(reported.last_report["host_vm"], "image_disk_gb")

      {:ok, reported} = Infrastructure.report_host(machine.id, Map.put(machine_report(), "host_vm", "nonsense"))
      refute Map.has_key?(reported.last_report, "host_vm")
    end

    test "a host VM's summary for its machine: its status, last report and runs" do
      machine = machine!()
      assert Infrastructure.host_vm_summary(machine.id) == nil
      host = host_vm!(machine)
      at = DateTime.to_iso8601(DateTime.utc_now())
      set!(host, %{last_reported_at: at, last_report: %{"contents" => %{"projects" => []}, "capacity" => %{"host_kind" => "linux", "slots_total" => 4, "slots_used" => 2}}})

      assert Infrastructure.host_vm_summary(machine.id) ==
               %{host_id: host.id, name: "symphony-host", last_reported_at: at, status: nil, slots_used: 2, recreate: erasure(host)}
    end
  end

  describe "the host VM's settings" do
    @facts %{"vcpu" => 16, "ram_gb" => 32, "disk_free_gb" => 400}
    @first %{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 100}
    @bigger %{"cpu_cores" => 8, "memory_gb" => 16, "disk_gb" => 200}

    # A machine that said what it has, with its first settings and its host VM.
    defp sized_machine! do
      machine = set!(machine!(), %{last_report: @facts, last_reported_at: DateTime.to_iso8601(DateTime.utc_now())})
      {:ok, machine} = Infrastructure.change_host_vm_settings(machine.id, @first, "machine_page")
      host = host_vm!(machine) |> set!(%{last_reported_at: DateTime.to_iso8601(DateTime.utc_now())})
      {:ok, []} = CommandStream.connect(machine.id, nil)
      {machine, host}
    end

    defp settings_report(command), do: Map.merge(machine_report(%{"last_command" => command}), %{"machine" => @facts})

    test "the first settings are the VM's at once; the machine's page reads them with its limits" do
      machine = set!(machine!(), %{last_report: @facts})
      assert Infrastructure.host_vm_settings(machine.id).current == nil

      assert {:ok, %{vm_settings: @first, vm_settings_change: nil}} = Infrastructure.change_host_vm_settings(machine.id, @first, "machine_page")

      assert Infrastructure.host_vm_settings(machine.id) == %{
               current: @first,
               wanted: nil,
               failed: nil,
               limits: %{"cpu_cores" => %{"min" => 1, "max" => 14}, "memory_gb" => %{"min" => 4, "max" => 28}, "disk_gb" => %{"min" => 100, "max" => 480}},
               suggested: %{"cpu_cores" => 8, "memory_gb" => 16, "disk_gb" => 100}
             }

      assert Infrastructure.host_vm_settings("hst_none") == nil
      assert Infrastructure.host_vm_settings(machine!("bare").id) == nil
    end

    @tag :tmp_dir
    test "a change stores the wanted settings and a person.action with who asked; placement then skips the host", %{tmp_dir: tmp_dir} do
      {machine, host} = sized_machine!()
      :ok = RunStore.put_run_spec("run-busy", %{run_id: "run-busy", host_id: host.id})

      assert {:ok, changed} = DirectorMoves.change_host_vm_settings(host.id, @bigger, "mac_app", audit_log: [dir: tmp_dir])
      assert changed.id == host.id
      assert changed.vm_size == @first
      assert %{"wanted" => @bigger, "by" => "mac_app"} = changed.vm_size_change
      # Where the version before this one reads them.
      assert %{vm_settings: @first, vm_settings_change: change} = get(machine)
      assert change == changed.vm_size_change
      assert Infrastructure.host_draining?(get(host))
      refute Infrastructure.host_draining?(get(machine))

      {machine_id, host_id} = {machine.id, host.id}

      assert %{payload: %{action: "change_host_vm_settings", by: "mac_app", cpu_cores: 8, memory_gb: 16, disk_gb: 200}, summary: %{title: "The Director changed the host VM's settings"}} =
               Enum.find(Infrastructure.events(), &(&1.type == "person.action" and &1.payload.by == "mac_app"))

      assert %{payload: %{machine_id: ^machine_id, by: "mac_app", cpu_cores: 8}} =
               Enum.find(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_settings_changed" and &1.payload.by == "mac_app"))

      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "director_move")
      assert [%{"move" => "change_host_vm_settings", "host_id" => ^host_id, "machine_id" => ^machine_id}] = Enum.to_list(stream)
    end

    test "with a GitHub job on it it waits for the job's runner to be gone" do
      {machine, host} = sized_machine!()
      :ok = Runners.start(host.id, %{key: "web", github: "acme/web"}, ["symphony-linux"], DateTime.utc_now())
      [runner] = Runners.list_unended()

      {:ok, _} = Infrastructure.change_host_vm_settings(machine.id, @bigger, "mac_app")
      assert Infrastructure.host_status(get(host)) == "Applying settings · waiting for 1 run"
      refute_receive {CommandStream, :command, %{type: "vm.reconfigure"}}, 50

      :ok = Runners.declined(runner.id, "No room.", DateTime.utc_now())
      {:ok, _} = Infrastructure.report_host(machine.id, settings_report(nil))
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure"}}
    end

    test "while its GitHub runners can't be read it waits: one may have a job on it" do
      {machine, host} = sized_machine!()

      change = fn ->
        {:ok, _} = Infrastructure.change_host_vm_settings(machine.id, @bigger, "mac_app")
        assert Infrastructure.host_status(get(host)) == "Applying settings"
      end

      capture_log(fn -> run_store_table_unreadable(:symphony_infrastructure_runners, change) end)
      refute_receive {CommandStream, :command, %{type: "vm.reconfigure"}}, 50

      {:ok, _} = Infrastructure.report_host(machine.id, settings_report(nil))
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure"}}
    end

    test "with one run left it waits for it; the run's end sends vm.reconfigure" do
      {machine, host} = sized_machine!()
      :ok = RunStore.put_run_spec("run-last", %{run_id: "run-last", host_id: host.id})

      {:ok, _} = Infrastructure.change_host_vm_settings(machine.id, @bigger, "mac_app")
      assert Infrastructure.host_status(get(host)) == "Applying settings · waiting for 1 run"
      refute_receive {CommandStream, :command, %{type: "vm.reconfigure"}}, 50

      :ok = RunStore.put_run_spec("run-other", %{run_id: "run-other", host_id: host.id})
      assert Infrastructure.host_status(get(host)) == "Applying settings · waiting for 2 runs"
      :ok = Dispatcher.finish("run-other")
      {:ok, _} = Infrastructure.report_host(machine.id, settings_report(nil))
      refute_receive {CommandStream, :command, %{type: "vm.reconfigure"}}, 50

      :ok = Dispatcher.finish("run-last")
      host_id = host.id
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure", host_id: ^host_id} = command}
      assert %{cpu_cores: 8, memory_gb: 16, disk_gb: 200} = command
      assert Infrastructure.host_status(get(host)) == "Applying settings"
      # Sent, the VM is being stopped: still no new run on it until the machine says how it went.
      assert Infrastructure.host_draining?(get(host))

      # Sent once; the VM stopped for it is not recovered meanwhile, and no other change is taken.
      Infrastructure.after_run_finished(host.id)
      refute_receive {CommandStream, :command, %{type: "vm.reconfigure"}}, 50
      set!(host, %{last_reported_at: DateTime.utc_now() |> DateTime.add(-400) |> DateTime.to_iso8601()})
      {:ok, _} = Infrastructure.report_host(machine.id, settings_report(nil))
      refute_receive {CommandStream, :command, %{type: "vm.restart"}}, 50
      assert {:error, :settings_being_applied} = Infrastructure.change_host_vm_settings(machine.id, @first, "machine_page")
      assert Infrastructure.refusal_message(:settings_being_applied) =~ "applying its settings"

      # Applied: the settings are the VM's.
      {:ok, _} = Infrastructure.report_host(machine.id, settings_report(%{"type" => "vm.reconfigure", "ok" => true}))
      assert %{vm_settings: @bigger, vm_settings_change: nil} = get(machine)
      assert "infrastructure.host_vm_settings_applied" in event_types()
    end

    # A change sent at `seconds` ago, whose command and outcome were lost with a restart.
    defp sent_change!(seconds) do
      {machine, host} = sized_machine!()
      {:ok, _} = Infrastructure.change_host_vm_settings(machine.id, @bigger, "mac_app")
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure", id: id}}
      {:ok, _command} = CommandStream.ack(machine.id, id)
      sent_at = DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601()
      host = set!(host, %{vm_size_change: Map.put(get(host).vm_size_change, "sent_at", sent_at)})
      {machine, host}
    end

    defp figures_report(figures), do: Map.merge(machine_report(figures), %{"machine" => @facts})

    test "after Symphony restarts mid-change, the VM's reported cores, memory and disk settle it" do
      {machine, host} = sent_change!(60)

      # The VM still has the old ones: the change goes on.
      {:ok, _} = Infrastructure.report_host(machine.id, figures_report(@first))
      assert %{"sent_at" => _sent} = get(machine).vm_settings_change
      assert Infrastructure.host_status(get(host)) == "Applying settings"

      {:ok, _} = Infrastructure.report_host(machine.id, figures_report(@bigger))
      assert %{vm_settings: @bigger, vm_settings_change: nil} = get(machine)
      assert "infrastructure.host_vm_settings_applied" in event_types()
      refute Infrastructure.host_draining?(get(host))
    end

    test "the machine's stream reconnecting without the outcome gets the change again; a settled one is not sent" do
      {machine, host} = sent_change!(60)
      :ok = CommandStream.disconnect(machine.id)

      {:ok, _commands} = Control.connect(machine.id, nil)
      host_id = host.id
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure", host_id: ^host_id} = command}
      assert %{cpu_cores: 8, memory_gb: 16, disk_gb: 200} = command

      {:ok, _} = Infrastructure.report_host(machine.id, settings_report(%{"type" => "vm.reconfigure", "ok" => true}))
      {:ok, _commands} = Control.connect(machine.id, nil)
      refute_receive {CommandStream, :command, %{type: "vm.reconfigure"}}, 50
      assert :ok = HostVm.resend_unsettled("hst_none")
      assert :ok = HostVm.resend_unsettled(host_id)
    end

    test "an agent that declines vm.reconfigure fails the change; the old settings stay" do
      {machine, host} = sized_machine!()
      {:ok, _} = Infrastructure.change_host_vm_settings(machine.id, @bigger, "mac_app")
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure", id: id}}

      {:ok, _command} = Control.decline(machine.id, id, "This agent does not know vm.reconfigure.")
      assert %{vm_settings: @first, vm_settings_change: %{"failed" => "This agent does not know vm.reconfigure."}} = get(machine)
      assert Infrastructure.host_status(get(host)) == "Settings failed"

      # Declined twice, or for a machine with no change, nothing more.
      assert :ok = HostVm.command_declined(%{type: "vm.reconfigure", host_id: host.id}, "again")
      assert :ok = HostVm.command_declined(%{type: "vm.reconfigure", host_id: "hst_none"}, "again")
      assert get(machine).vm_settings_change["failed"] == "This agent does not know vm.reconfigure."
    end

    test "a change the machine never says how it went fails at its deadline; recovery goes on" do
      {machine, host} = sent_change!(901)

      {:ok, _} = Infrastructure.report_host(machine.id, figures_report(@first))
      assert %{vm_settings: @first, vm_settings_change: %{"failed" => "The machine never said how it went."}} = get(machine)
      assert Infrastructure.host_status(get(host)) == "Settings failed"

      silent = silent!(host, nil, 400)
      assert HostVm.decide(get(machine), silent, DateTime.utc_now()) == :restart
    end

    test "past its deadline, an unsettled change no longer refuses another" do
      {machine, _host} = sent_change!(901)
      other = %{@first | "disk_gb" => 200}
      assert {:ok, %{vm_size_change: %{"wanted" => ^other}}} = Infrastructure.change_host_vm_settings(machine.id, other, "mac_app")
    end

    test "a change with no run on the VM is sent at once" do
      {machine, host} = sized_machine!()
      {:ok, _} = Infrastructure.change_host_vm_settings(host.id, @bigger, "machine_page")
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure"}}
      assert HostVm.decide(get(machine), get(host), DateTime.utc_now()) == :none
    end

    test "a failed reconfigure reads Settings failed and keeps the old settings; another change is taken" do
      {machine, host} = sized_machine!()
      {:ok, _} = Infrastructure.change_host_vm_settings(machine.id, @bigger, "mac_app")
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure"}}

      failed = %{"type" => "vm.reconfigure", "ok" => false, "error" => "Resize-VHD failed"}
      {:ok, _} = Infrastructure.report_host(machine.id, settings_report(failed))
      assert %{vm_settings: @first, vm_settings_change: %{"failed" => "Resize-VHD failed"}} = get(machine)
      assert Infrastructure.host_status(get(host)) == "Settings failed"
      assert Infrastructure.host_vm_settings(machine.id).failed == "Resize-VHD failed"
      refute Infrastructure.host_draining?(get(host))
      machine_id = machine.id

      assert [%{payload: %{machine_id: ^machine_id, error: "Resize-VHD failed"}, summary: %{title: "Host VM settings failed"}}] =
               Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_settings_failed"))

      # Asking for the settings the VM has ends the failed change.
      assert {:ok, %{vm_size_change: nil}} = Infrastructure.change_host_vm_settings(machine.id, @first, "mac_app")
      assert Infrastructure.host_status(get(host)) == nil
    end

    test "a reconfigure that failed before a command the machine carried out after it fails the change with its error" do
      {machine, host} = sized_machine!()
      {:ok, _} = Infrastructure.change_host_vm_settings(machine.id, @bigger, "mac_app")
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure"}}

      started = %{"type" => "vm.start", "ok" => true}
      failed = %{"type" => "vm.reconfigure", "ok" => false, "error" => "Resize-VHD failed"}
      report = put_in(settings_report(started), ["host_vm", "earlier_failures"], [failed, %{"type" => "vm.restart", "ok" => true}, "nonsense"])
      {:ok, _} = Infrastructure.report_host(machine.id, report)
      assert %{vm_settings: @first, vm_settings_change: %{"failed" => "Resize-VHD failed"}} = get(machine)
      assert Infrastructure.host_status(get(host)) == "Settings failed"
      refute Map.has_key?(get(machine).last_report["host_vm"], "earlier_failures")
    end

    test "settings that do not fit, a smaller disk, a machine that has not said what it has, and no machine are refused" do
      {machine, host} = sized_machine!()

      assert {:error, {:invalid_settings, ["The disk can grow but not shrink."]}} =
               Infrastructure.change_host_vm_settings(machine.id, %{@first | "disk_gb" => 99}, "mac_app")

      assert {:error, {:invalid_settings, ["CPU cores must be from 1 to 14."]} = reason} =
               Infrastructure.change_host_vm_settings(host.id, %{@first | "cpu_cores" => 15}, "mac_app")

      assert Infrastructure.refusal_message(reason) == "CPU cores must be from 1 to 14."
      assert {:error, {:invalid_settings, [_]}} = Infrastructure.change_host_vm_settings(machine.id, %{@first | "memory_gb" => "lots"}, "mac_app")
      assert {:error, :no_machine_facts} = Infrastructure.change_host_vm_settings(machine!("bare").id, @first, "mac_app")
      assert {:error, {:unknown_host, "hst_none"}} = Infrastructure.change_host_vm_settings("hst_none", @first, "mac_app")
      {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
      {:ok, %{host: lone}} = Infrastructure.enrol_host(token, %{name: "lab"})
      assert {:error, :no_machine} = Infrastructure.change_host_vm_settings(lone.id, @first, "mac_app")
      refute Infrastructure.host_draining?(lone)

      assert get(machine).vm_settings_change == nil
      refute_receive {CommandStream, :command, %{type: "vm.reconfigure"}}, 50
    end

    test "a change before the VM is made is sent to the machine itself" do
      machine = set!(machine!(), %{last_report: @facts})
      {:ok, _} = Infrastructure.change_host_vm_settings(machine.id, @first, "machine_page")
      {:ok, []} = CommandStream.connect(machine.id, nil)
      {:ok, _} = Infrastructure.change_host_vm_settings(machine.id, @bigger, "machine_page")
      machine_id = machine.id
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure", host_id: ^machine_id}}
    end
  end

  test "the Entity keeps the new fields" do
    assert [:kind, :machine_id, :recovery, :vm_settings, :vm_settings_change, :vm_name, :vm_size, :vm_size_change, :vm_address, :stopped_by] -- Host.fields() == []
    assert %{kind: nil} = Entity.new(Host, %{}, @now)
  end
end
