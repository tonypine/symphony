defmodule SymphonyElixir.Infrastructure.HostVmTest do
  # A machine's agent owns its host VM; Symphony decides its recovery from what both report
  # (SymphonyElixir.Infrastructure.HostVm), and the machine's agent carries it out.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{AuditLog, DirectorMoves, Infrastructure, TicketEvents}
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, Host, HostContents, HostVm, OperatorKey, Store}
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

  # One whose agent said that nothing but runs lives on it.
  defp host_vm!(machine, contents \\ %{"projects" => []}) do
    {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine.id)
    set!(host, %{enrolled_at: DateTime.to_iso8601(DateTime.utc_now()), last_report: %{"contents" => contents}})
  end

  defp silent!(host, recovery \\ nil) do
    ago = fn seconds -> DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601() end
    set!(host, %{last_reported_at: ago.(900), recovery: recovery && %{"step" => recovery, "at" => ago.(301), "by" => "symphony"}})
  end

  defp set!(host, changes) do
    {:ok, host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host.id, changes, DateTime.utc_now()), do: {:ok, host, []} end)
    host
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
      assert {:ok, %{host: again, user_data: other}} = Infrastructure.enrol_host_vm(machine.id)
      assert again.id == host.id
      refute other == user_data
      assert Enum.count(Infrastructure.list_hosts()) == 2
      assert HostVm.host_vm(machine.id).id == host.id
      assert "infrastructure.host_vm_added" in event_types()
    end

    # A Mac's host VM is a macOS guest of tart, with no cloud-init: its machine asks for the script
    # that provisions it, run as root in the guest, which carries the same single-use token.
    test "a Mac's host VM gets the script that provisions a macOS guest, with a token of its own" do
      machine = machine!("tony-mac")

      assert {:ok, %{host: host, user_data: script}} = Infrastructure.enrol_host_vm(machine.id, platform: "macos")
      assert %{name: "symphony-host", kind: "host", created_by: "symphony"} = host
      {:ok, public_key} = OperatorKey.public_key()
      enrolment = %{agent_url: "https://symphony.test/agent", tailnet_auth_key: nil, operator_public_key: public_key}
      assert script == Infrastructure.macos_enrolment_script(token_in(script), enrolment)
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

    test "only a machine has a host VM" do
      {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
      {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "lab", kind: "nonsense"})
      assert host.kind == "host"
      assert {:error, :not_a_machine} = Infrastructure.enrol_host_vm(host.id)
      assert {:error, {:unknown_host, "hst_none"}} = Infrastructure.enrol_host_vm("hst_none")
      assert HostVm.host_vm("hst_none") == nil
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
      {machine, host} = pair(10, 900, %{"step" => "restart", "at" => ago(301)})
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

    test "the status a person reads" do
      {machine, host} = pair(200, 900)
      assert HostVm.status(host, machine, @now) == "Machine offline"
      assert HostVm.status(machine, nil, @now) == "Machine offline"

      {machine, host} = pair(10, 900, %{"step" => "restart", "at" => ago(10)})
      assert HostVm.status(host, machine, @now) == "Restarting host"
      assert HostVm.status(machine, nil, @now) == nil

      {machine, host} = pair(10, 900, %{"step" => "recreate", "at" => ago(10)})
      assert HostVm.status(host, machine, @now) == "Recreating host"

      {machine, host} = pair(10, 900, %{"step" => "restart", "at" => ago(10), "failed" => "Start-VM failed"})
      assert HostVm.status(host, machine, @now) == "Restart failed"

      {machine, host} = pair(10, 900, %{"step" => "recreate", "at" => ago(10), "failed" => "the cloud image: offline"})
      assert HostVm.status(host, machine, @now) == "Recreate failed"
      assert HostVm.decide(machine, host, @now) == :none

      {machine, host} = pair(10, 10)
      assert HostVm.status(host, machine, @now) == nil
      assert HostVm.status(%{kind: "host", last_reported_at: ago(10)}, nil, @now) == nil

      # A desktop still held is the status of a host that says so now, with a machine or without one.
      held = %{"unclosed_passes" => [%{"pass_id" => nil, "state" => "still_running", "holds_desktop" => true, "detail" => "QA (pid 7) still running"}]}
      assert HostVm.status(Map.put(host, :last_report, held), machine, @now) == "Desktop held: QA (pid 7) still running"
      assert HostVm.status(%{kind: "host", last_reported_at: ago(10), last_report: held}, nil, @now) == "Desktop held: QA (pid 7) still running"
      assert HostVm.status(%{kind: "host", last_reported_at: ago(900), last_report: held}, nil, @now) == nil

      # A change waiting on a VM that holds no run is about to be sent.
      waiting = Map.put(machine, :vm_settings_change, %{"wanted" => %{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 60}})
      assert HostVm.status(Map.put(host, :id, "hst_vm_without_runs"), waiting, @now) == "Applying settings"
    end
  end

  describe "recovery from reports" do
    test "a machine's report while its host VM is silent restarts the VM: on the ledger, on the machine's stream" do
      machine = machine!()
      host = machine |> host_vm!() |> set!(%{last_reported_at: DateTime.utc_now() |> DateTime.add(-400) |> DateTime.to_iso8601()})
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
      set!(host, %{recovery: %{"step" => "restart", "at" => DateTime.utc_now() |> DateTime.add(-301) |> DateTime.to_iso8601(), "by" => "symphony"}})
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      assert_receive {CommandStream, :command, %{type: "vm.recreate", host_id: ^host_id}}
      assert Infrastructure.host_status(get(host)) == "Recreating host"
      recreate = Enum.find(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_recovery" and &1.payload.step == "recreate"))
      assert Enum.sort(recreate.payload.lost_run_ids) == ["run-lost", "run-lost-ticket"]

      assert [%{payload: %{outcome: "lost", ended_because: "host_recreated"}}] =
               TicketEvents.query("issue-lost", types: ["run.finished"], run_id: "run-lost-ticket", limit: :all)

      # The recreated VM's agent reports: the recovery is over.
      {:ok, _} = Infrastructure.report_host(host.id, %{"status" => "live", "services" => %{}, "agent_started_at" => DateTime.to_iso8601(DateTime.utc_now())})
      assert get(host).recovery == nil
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

    @by_hand %{
      "projects" => [
        %{"name" => "quatro-anos-app", "containers" => 5},
        %{"name" => "mayor-profile-production", "containers" => 2, "volumes" => ["mayor-profile-production_postgres_data", "mayor-profile-production_redis_data"]},
        %{"name" => "kept-volume", "containers" => 0, "volumes" => ["kept-volume"]}
      ]
    }
    @holds "symphony-host holds quatro-anos-app (5 containers), mayor-profile-production (2 containers, 2 volumes) and kept-volume (1 volume). " <>
             "A recreate erases all of it, data included."

    test "a silent host VM with more than runs on it, or whose agent never said, is kept: Symphony says so, once" do
      unknown = "symphony-host may hold an environment's data: its agent has not said what lives on it. A recreate erases all of it."

      for {contents, reason} <- [{@by_hand, @holds}, {nil, unknown}, {%{"error" => "docker ps: exit status 1"}, unknown}] do
        machine = machine!()
        host = machine |> host_vm!(contents) |> silent!("restart")
        {:ok, []} = CommandStream.connect(machine.id, nil)
        for _report <- 1..2, do: {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
        refute_receive {CommandStream, :command, _command}, 50

        host_id = host.id
        assert Infrastructure.host_status(get(host)) == "Silent after restart"
        kept = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_kept" and &1.payload.host_id == host_id))
        assert [%{payload: %{reason: ^reason}, summary: %{title: "Host silent after its restart, and not recreated"}}] = kept
        assert Infrastructure.host_vm_summary(machine.id).recreate_erases == reason

        # Its agent reports again: the recovery is over.
        {:ok, _} = Infrastructure.report_host(host.id, %{"status" => "live", "services" => %{}, "agent_started_at" => DateTime.to_iso8601(DateTime.utc_now())})
        assert Infrastructure.host_status(get(host)) == nil
      end
    end

    test "an environment Symphony has on a host VM keeps it too, whatever the agent last said" do
      machine = machine!()
      host = host_vm!(machine)
      {:ok, _saved} = Infrastructure.save_environment("mayor-profile", "production", %{host_id: host.id, services: %{"redis" => %{"on" => true}}, saved_by: "tony"})
      silent!(host, "restart")
      {:ok, []} = CommandStream.connect(machine.id, nil)
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      refute_receive {CommandStream, :command, %{type: "vm.recreate"}}, 50
      assert Infrastructure.recreate_erases(get(host)) == "symphony-host holds mayor-profile-production. A recreate erases all of it, data included."
      assert Infrastructure.recreate_erases(get(machine)) == nil
    end

    test "a host VM whose agent never enrolled holds nothing: it is recreated, whoever asks" do
      machine = machine!()
      {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine.id)
      assert Infrastructure.recreate_erases(get(host)) == nil
      {:ok, []} = CommandStream.connect(machine.id, nil)
      made = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.to_iso8601()
      host = %{silent!(host, "restart") | last_reported_at: nil, created_at: made}
      {:ok, _, []} = Store.write(fn -> with :ok <- :mnesia.write({Host.table(), host.id, host}), do: {:ok, host, []} end)
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
      assert_receive {CommandStream, :command, %{type: "vm.recreate"}}
      assert {:ok, _} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
    end

    test "a person's Recreate that erases more than runs is refused with what, until confirmed; a Restart is not" do
      machine = machine!()
      host = host_vm!(machine, @by_hand)
      {:ok, []} = CommandStream.connect(machine.id, nil)

      assert {:error, {:recreate_erases, @holds} = refusal} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
      assert Infrastructure.refusal_message(refusal) == @holds <> " Confirm it to recreate the host."
      refute_receive {CommandStream, :command, _command}, 50
      assert get(host).recovery == nil
      assert {:ok, _} = Infrastructure.recover_host_vm(host.id, :restart, "director")

      assert {:ok, %{recovery: %{"step" => "recreate", "reason" => reason}}} = Infrastructure.recover_host_vm(host.id, :recreate, "director", [], true)
      assert reason == "The Director asked to recreate the host. " <> @holds
      assert_receive {CommandStream, :command, %{type: "vm.recreate"}}
    end

    test "a recreate its machine never took is withdrawn once the VM reports again" do
      machine = machine!()
      host = host_vm!(machine)
      {:ok, _} = Infrastructure.recover_host_vm(host.id, :recreate, "director")
      started = %{"status" => "live", "services" => %{}, "agent_started_at" => DateTime.to_iso8601(DateTime.utc_now())}
      {:ok, _} = Infrastructure.report_host(host.id, started)
      assert {:ok, []} = CommandStream.connect(machine.id, nil)
    end

    test "what lives on a host is read only whole" do
      assert HostContents.read_report(%{"projects" => [%{"name" => "a", "containers" => 1, "more" => 1}]}) == %{"projects" => [%{"name" => "a", "containers" => 1}]}

      for odd <- [%{"projects" => [%{"name" => "a"}]}, %{"projects" => [%{"name" => "a", "containers" => 1, "volumes" => "v"}]}, %{"projects" => "a"}, [], nil],
          do: assert(HostContents.read_report(odd) == nil)

      assert HostContents.read_report(%{"projects" => [], "error" => "docker ps"}) == %{"error" => "docker ps"}
    end

    test "a step the machine could not carry out comes back with its next report: on the host, its ledger and its status, once" do
      machine = machine!()
      host = machine |> host_vm!() |> set!(%{last_reported_at: DateTime.utc_now() |> DateTime.add(-400) |> DateTime.to_iso8601()})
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

      # A failed restart is still followed by the recreate.
      set!(host, %{recovery: Map.put(get(host).recovery, "at", DateTime.utc_now() |> DateTime.add(-301) |> DateTime.to_iso8601())})
      {:ok, _} = Infrastructure.report_host(machine.id, machine_report())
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
      assert HostVm.read_command(%{"last_command" => %{"type" => "vm.recreate", "ok" => false, "error" => "offline"}}) ==
               %{type: "vm.recreate", ok: false, error: "offline"}

      assert HostVm.read_command(%{last_command: %{type: "vm.restart", ok: true, error: " "}}) == %{type: "vm.restart", ok: true, error: nil}
      assert HostVm.read_command(%{"last_command" => %{"type" => "run.start", "ok" => false}}) == nil
      assert HostVm.read_command(%{"last_command" => %{"type" => "vm.restart", "ok" => "no"}}) == nil
      assert HostVm.read_command(%{"last_command" => "failed"}) == nil
      assert HostVm.read_command(%{"state" => "Running"}) == nil
      assert HostVm.read_command(nil) == nil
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
               %{host_id: host.id, name: "symphony-host", last_reported_at: at, status: nil, slots_used: 2, recreate_erases: nil}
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
      assert changed.id == machine.id
      assert changed.vm_settings == @first
      assert %{"wanted" => @bigger, "by" => "mac_app"} = changed.vm_settings_change
      assert Infrastructure.host_draining?(get(host), Infrastructure.list_hosts())
      refute Infrastructure.host_draining?(get(machine), Infrastructure.list_hosts())

      machine_id = machine.id

      assert %{payload: %{action: "change_host_vm_settings", by: "mac_app", cpu_cores: 8, memory_gb: 16, disk_gb: 200}, summary: %{title: "The Director changed the host VM's settings"}} =
               Enum.find(Infrastructure.events(), &(&1.type == "person.action" and &1.payload.by == "mac_app"))

      assert %{payload: %{machine_id: ^machine_id, by: "mac_app", cpu_cores: 8}} =
               Enum.find(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_settings_changed" and &1.payload.by == "mac_app"))

      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "director_move")
      assert [%{"move" => "change_host_vm_settings", "host_id" => ^machine_id}] = Enum.to_list(stream)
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
      assert Infrastructure.host_draining?(get(host), Infrastructure.list_hosts())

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
      machine = set!(machine, %{vm_settings_change: Map.put(get(machine).vm_settings_change, "sent_at", sent_at)})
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
      refute Infrastructure.host_draining?(get(host), Infrastructure.list_hosts())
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
      assert :ok = HostVm.resend_settings("hst_none")
    end

    test "an agent that declines vm.reconfigure fails the change; the old settings stay" do
      {machine, host} = sized_machine!()
      {:ok, _} = Infrastructure.change_host_vm_settings(machine.id, @bigger, "mac_app")
      assert_receive {CommandStream, :command, %{type: "vm.reconfigure", id: id}}

      {:ok, _command} = Control.decline(machine.id, id, "This agent does not know vm.reconfigure.")
      assert %{vm_settings: @first, vm_settings_change: %{"failed" => "This agent does not know vm.reconfigure."}} = get(machine)
      assert Infrastructure.host_status(get(host)) == "Settings failed"

      # Declined twice, or for a machine with no change, nothing more.
      assert :ok = HostVm.settings_declined(machine.id, "again")
      assert :ok = HostVm.settings_declined("hst_none", "again")
      assert get(machine).vm_settings_change["failed"] == "This agent does not know vm.reconfigure."
    end

    test "a change the machine never says how it went fails at its deadline; recovery goes on" do
      {machine, host} = sent_change!(901)

      {:ok, _} = Infrastructure.report_host(machine.id, figures_report(@first))
      assert %{vm_settings: @first, vm_settings_change: %{"failed" => "The machine never said how it went."}} = get(machine)
      assert Infrastructure.host_status(get(host)) == "Settings failed"

      silent = set!(host, %{last_reported_at: DateTime.utc_now() |> DateTime.add(-400) |> DateTime.to_iso8601()})
      assert HostVm.decide(get(machine), silent, DateTime.utc_now()) == :restart
    end

    test "past its deadline, an unsettled change no longer refuses another" do
      {machine, _host} = sent_change!(901)
      other = %{@first | "disk_gb" => 200}
      assert {:ok, %{vm_settings_change: %{"wanted" => ^other}}} = Infrastructure.change_host_vm_settings(machine.id, other, "mac_app")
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
      refute Infrastructure.host_draining?(get(host), Infrastructure.list_hosts())
      machine_id = machine.id

      assert [%{payload: %{machine_id: ^machine_id, error: "Resize-VHD failed"}, summary: %{title: "Host VM settings failed"}}] =
               Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_settings_failed"))

      # Asking for the settings the VM has ends the failed change.
      assert {:ok, %{vm_settings_change: nil}} = Infrastructure.change_host_vm_settings(machine.id, @first, "mac_app")
      assert Infrastructure.host_status(get(host)) == nil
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
      refute Infrastructure.host_draining?(lone, Infrastructure.list_hosts())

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
    assert [:kind, :machine_id, :recovery, :vm_settings, :vm_settings_change] -- Host.fields() == []
    assert %{kind: nil} = Entity.new(Host, %{}, @now)
  end
end
