defmodule SymphonyElixir.Infrastructure.HostVmsTest do
  # A machine with several host VMs: what is said, asked and done of one is of that one only
  # (SymphonyElixir.Infrastructure.HostVm), and a VM a person stopped stays stopped.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{AuditLog, DirectorMoves, Infrastructure}
  alias SymphonyElixir.Dispatch.HostHold
  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.{CommandStream, Deploy, Entity, Environment, Host, HostVm, Move}
  alias SymphonyElixir.Infrastructure.{HostVmReports, Runner, Store, VmLimits}
  alias SymphonyElixir.RemoteRuns.{Control, Placement, Places}

  # A 32 GB machine, as its agent reports it.
  @facts %{"vcpu" => 12, "ram_gb" => 31.7, "disk_free_gb" => 400}
  @size %{"cpu_cores" => 4, "memory_gb" => 11, "disk_gb" => 100}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    heard = %{last_report: @facts, last_reported_at: before_now(30), heard_since: before_now(7_200)}
    machine = insert!(Map.merge(heard, %{name: "example-pc", kind: "machine", agent_arch: "windows-amd64"}))
    first = vm!(machine, "symphony-host", "192.168.231.10")
    second = vm!(machine, "android", "192.168.231.11")
    {:ok, []} = CommandStream.connect(machine.id, nil)
    %{machine: machine, first: first, second: second}
  end

  defp before_now(seconds), do: DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601()

  defp insert!(fields) do
    host = Entity.new(Host, Map.merge(%{provider_account_id: "pac_owned", enrolled_at: before_now(7_200)}, fields), DateTime.utc_now())
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Host, host), []} end)
    host
  end

  # A VM whose agent just said that nothing but runs lives there.
  defp vm!(machine, name, address \\ nil, size \\ @size) do
    capacity = %{"host_kind" => "linux", "slots_total" => 4, "slots_used" => 0, "capabilities" => %{}}
    report = %{"capacity" => capacity, "contents" => %{"projects" => [], "read_at" => before_now(0)}}
    insert!(%{name: name, kind: "host", machine_id: machine.id, vm_name: name, vm_address: address, vm_size: size, last_reported_at: before_now(5), last_report: report})
  end

  defp set!(host, changes) do
    {:ok, host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host.id, changes, DateTime.utc_now()), do: {:ok, host, []} end)
    host
  end

  defp get(%{id: id}), do: Store.read(fn -> Store.get(Host, id) end)
  defp silent!(host), do: set!(host, %{last_reported_at: before_now(400)})

  # A report of the machine's agent: one that tells its VMs apart says each one's name and host.
  defp report!(machine, vms) do
    vms = for {host, said} <- vms, do: Map.merge(%{"host_id" => host.id, "name" => host.vm_name, "state" => "Running"}, said)
    {:ok, _} = Infrastructure.report_host(machine.id, %{"status" => "live", "machine" => @facts, "agent_arch" => "windows-amd64", "host_vm" => hd(vms), "host_vms" => vms})
  end

  # One from before several VMs says what its one VM is, and names none.
  defp report_one_vm!(machine, said \\ %{}) do
    {:ok, _} = Infrastructure.report_host(machine.id, %{"status" => "live", "machine" => @facts, "host_vm" => Map.put(said, "state", "Running")})
  end

  defp commands do
    receive do
      {CommandStream, :command, command} -> [command | commands()]
    after
      30 -> []
    end
  end

  defp both(context, first \\ %{}, second \\ %{}), do: [{context.first, first}, {context.second, second}]

  describe "a host's system" do
    test "is what its agent says of it, else what its VMs or its machine say, and nil while nothing does", %{machine: machine, first: first} do
      system = fn host -> Infrastructure.host_system(get(host), Infrastructure.list_hosts()) end
      assert {system.(machine), system.(first)} == {"windows", "linux"}

      # A Windows PC's agent that never said its build is known by the VMs it makes.
      set!(machine, %{agent_arch: nil})
      assert system.(machine) == nil
      set!(first, %{last_report: %{"vm_platform" => "hyperv"}})
      assert {system.(machine), system.(first)} == {"windows", "linux"}

      set!(first, %{last_report: %{"vm_platform" => "orbstack"}})
      assert system.(machine) == "macos"

      for {platform, named} <- [{"darwin-arm64", "macos"}, {"windows-amd64", "windows"}, {"linux-amd64", "linux"}, {"amd64", "linux"}, {"plan9", nil}] do
        alone = insert!(%{name: "alone-#{platform}", kind: "host", last_report: %{"capacity" => %{"platform" => platform}}})
        assert system.(alone) == named
      end

      # A VM that has not reported runs what its machine makes; one whose machine is unknown says nothing.
      mac = insert!(%{name: "tony-mac", kind: "machine", agent_arch: "darwin-arm64"})
      assert system.(insert!(%{name: "new-vm", kind: "host", machine_id: mac.id})) == "macos"
      assert system.(insert!(%{name: "stray", kind: "host", machine_id: "hst_gone"})) == nil
    end
  end

  describe "a host's name" do
    @tag :tmp_dir
    test "is a person's to change: the ledger and the audit log keep who did it", %{machine: machine, first: first, tmp_dir: tmp_dir} do
      first_id = first.id
      opts = [by: "Tony", audit_log: [dir: tmp_dir]]

      assert {:ok, %{name: "Studio VM", vm_name: "symphony-host"}} =
               DirectorMoves.rename_host(first_id, "  Studio VM ", opts)

      assert {:ok, %{name: "Studio PC"}} = DirectorMoves.rename_host(machine.id, "Studio PC", audit_log: [dir: tmp_dir])
      assert Infrastructure.host_name(first_id) == "Studio VM (Studio PC)"

      renamed = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_renamed"))
      assert [%{payload: %{host_id: ^first_id, name: "Studio VM", previous_name: "symphony-host", by: "Tony"}}, %{payload: %{by: "the Director"}}] = renamed
      assert Enum.count(Infrastructure.events(), &(&1.type == "person.action" and &1.payload.action == "rename_host")) == 2

      {:ok, moves} = AuditLog.query(dir: tmp_dir, event_type: "director_move")
      assert Enum.sort(Enum.map(moves, &{&1["move"], &1["host"]})) == [{"rename_host", "Studio PC"}, {"rename_host", "Studio VM"}]

      # The name it has already changes nothing, and other capitals are its own.
      ledger = length(Infrastructure.events())
      assert {:ok, %{name: "Studio VM"}} = Infrastructure.rename_host(first_id, "Studio VM", "Tony")
      assert length(Infrastructure.events()) == ledger
      assert {:ok, %{name: "studio vm"}} = Infrastructure.rename_host(first_id, "studio vm", "Tony")
    end

    test "is refused empty, too long, on two lines or in use, each in words", %{machine: machine, first: first, second: second} do
      for {name, sentence} <- [
            {" \n ", "Enter a name."},
            {String.duplicate("é", 41), "A name has 40 characters at most."},
            {"one\ntwo", "A name is one line of text."},
            {"ANDROID", "Another host is called android."},
            {"Example-PC", "Another host is called example-pc."}
          ] do
        assert {:error, {:host_name_refused, ^sentence} = reason} = Infrastructure.rename_host(first.id, name, "Tony")
        assert Infrastructure.refusal_message(reason) == sentence
      end

      assert {:error, {:unknown_host, "hst_none"}} = Infrastructure.rename_host("hst_none", "Studio", "Tony")
      assert Infrastructure.events() == []

      # Forty characters fit, and a VM that is gone leaves its name free.
      assert {:ok, _host} = Infrastructure.rename_host(machine.id, String.duplicate("é", 40), "Tony")
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.delete(Host, second.id), []} end)
      assert {:ok, %{name: "Android"}} = Infrastructure.rename_host(first.id, "Android", "Tony")
    end

    test "that a person changed is not the VM's on its machine: commands, reports and enrolment leave it as it is", %{machine: machine, first: first, second: second} = context do
      {:ok, _host} = Infrastructure.rename_host(second.id, "Phones", "Tony")

      # What the machine is told and says of its VMs is by the names it knows.
      assert ["android", "symphony-host"] = machine.id |> Infrastructure.host_vm_views() |> Enum.map(& &1.name) |> Enum.sort()
      assert %{name: "symphony-host"} = HostVm.summary(machine.id)
      silent!(second)
      report!(machine, both(context))
      assert [%{type: "named_vm.restart", name: "android"}] = commands()
      assert get(second).name == "Phones"

      # The VM's agent enrols again, naming itself as its guest is called.
      {:ok, %{token: token, user_data: script}} = Infrastructure.mint_enrolment_token(second.id, platform: "macos")
      assert script =~ "scutil --set ComputerName 'android'"
      assert {:ok, %{host: %{name: "Phones"}}} = Infrastructure.enrol_host(token, %{name: "android", agent_version: "0.5.0"})
      {:ok, _host} = Infrastructure.report_host(second.id, %{"status" => "live", "services" => %{}})
      assert %{name: "Phones", vm_name: "android"} = get(second)
      assert get(first).name == "symphony-host"
    end
  end

  describe "recovery" do
    test "a silent VM is restarted and its sibling is left alone", %{machine: machine, first: first, second: second} = context do
      silent!(second)
      report!(machine, both(context))
      second_id = second.id
      assert [%{type: "named_vm.restart", host_id: ^second_id, name: "android"}] = commands()
      assert %{"step" => "restart"} = get(second).recovery
      assert get(first) == first

      # The first one too, in its turn: its own step, the sibling's neither sent again nor withdrawn.
      silent!(first)
      report!(machine, both(context))
      first_id = first.id
      assert [%{type: "vm.restart", host_id: ^first_id, name: "symphony-host"}] = commands()
      assert {:ok, pending} = CommandStream.connect(machine.id, nil)
      assert Enum.map(pending, & &1.host_id) == [second_id, first_id]

      # One reports again: what was sent for the other stays.
      {:ok, _} = Infrastructure.report_host(first.id, %{"status" => "live", "agent_started_at" => before_now(-5)})
      assert get(first).recovery == nil
      assert {:ok, [%{host_id: ^second_id}]} = CommandStream.connect(machine.id, nil)
    end

    test "how a command ended is that VM's", %{machine: machine, first: first, second: second} = context do
      report!(machine, both(context))
      {:ok, %{recovery: %{"id" => first_step}}} = Infrastructure.recover_host_vm(first.id, :restart, "director")
      {:ok, _} = Infrastructure.recover_host_vm(second.id, :restart, "director")
      report!(machine, both(context, %{"last_command" => %{"type" => "vm.restart", "ok" => false, "error" => "Start-VM failed", "step_id" => first_step}}))
      assert Infrastructure.host_status(get(first)) == "Restart failed"
      assert Infrastructure.host_status(get(second)) == "Restarting host"
    end

    test "a machine agent that reports only host_vm is never sent a command for a second VM", %{machine: machine, first: first, second: second} do
      silent!(second)
      report_one_vm!(machine)
      assert commands() == []
      assert get(second).recovery == nil

      sentence = "The agent on example-pc is too old for a second VM: it updates itself within minutes."

      for asked <- [
            fn -> Infrastructure.recover_host_vm(second.id, :restart, "director") end,
            fn -> Infrastructure.recover_host_vm(second.id, :recreate, "director") end,
            fn -> Infrastructure.change_host_vm_settings(second.id, %{@size | "cpu_cores" => 6}, "mac_app") end
          ] do
        assert {:error, reason} = asked.()
        assert Infrastructure.refusal_message(reason) == sentence
      end

      assert {:error, {:agent_too_old, "example-pc"} = reason} = Infrastructure.stop_host_vm(first.id, "Tony", nil)
      assert Infrastructure.refusal_message(reason) =~ "too old to stop a VM"
      assert commands() == []

      # Its first VM is the one it has.
      silent!(first)
      report_one_vm!(machine)
      assert [%{type: "vm.restart"}] = commands()
    end

    # A command waits in memory for the machine's stream, so it can reach an agent that went back a version. That one
    # takes any `vm.*` as meant for its one VM: a second VM's has a type it does not know, and declines.
    test "a command for a second VM is one an earlier agent declines, whichever way it reaches it", %{machine: machine, second: second} = context do
      report!(machine, both(context))
      {:ok, _} = Infrastructure.recover_host_vm(second.id, :recreate, "director")
      assert [%{type: "named_vm.recreate", id: id}] = commands()
      {:ok, _} = Control.decline(machine.id, id, "a machine takes no named_vm.recreate")
      assert %{"failed" => "a machine takes no named_vm.recreate"} = get(second).recovery

      {:ok, _} = Infrastructure.change_host_vm_settings(second.id, %{@size | "cpu_cores" => 6}, "mac_app")
      assert [%{type: "named_vm.reconfigure", cpu_cores: 6, id: id}] = commands()
      {:ok, _} = Control.decline(machine.id, id, "a machine takes no named_vm.reconfigure")
      assert %{"failed" => "a machine takes no named_vm.reconfigure"} = get(second).vm_size_change
      # A decline of something that is no longer asked changes nothing.
      assert :ok = HostVm.command_declined(%{type: "named_vm.restart", host_id: second.id, step_id: "vms_earlier"}, "late")
      assert get(second).recovery["failed"] == "a machine takes no named_vm.recreate"
    end
  end

  describe "the yes to make a VM" do
    test "names the VM it is for", %{machine: machine, first: first, second: second} do
      assert {:error, :name_the_vm} = Infrastructure.enrol_host_vm(machine.id, making: "create")
      assert {:error, :name_the_vm} = Infrastructure.enrol_host_vm(machine.id, making: "create", name: "unknown")
      assert {:error, {:unknown_host, "hst_none"}} = Infrastructure.enrol_host_vm(machine.id, making: "create", host_id: "hst_none")
      assert Infrastructure.refusal_message(:name_the_vm) =~ "say which one"

      assert {:ok, %{host: %{id: id}}} = Infrastructure.enrol_host_vm(machine.id, making: "create", host_id: second.id)
      assert id == second.id
      assert {:ok, %{host: %{id: id}}} = Infrastructure.enrol_host_vm(machine.id, making: "create", name: "symphony-host")
      assert id == first.id
    end

    # The agent that names none has one VM, the first: a machine left with another only is not asked about that one.
    test "that names none is never of a VM the agent does not know" do
      machine = insert!(%{name: "other-pc", kind: "machine", last_report: @facts})
      vm!(machine, "android")
      assert {:error, :name_the_vm} = Infrastructure.enrol_host_vm(machine.id, making: "create")
      assert {:error, :name_the_vm} = Infrastructure.enrol_host_vm(machine.id, making: "create", name: "symphony-host")
    end
  end

  describe "sizes" do
    test "are each VM's own, and a machine with several is asked which", %{machine: machine, first: first, second: second} = context do
      report!(machine, both(context))
      bigger = %{@size | "cpu_cores" => 8}
      assert {:error, :name_the_vm} = Infrastructure.change_host_vm_settings(machine.id, bigger, "mac_app")
      {:ok, _} = Infrastructure.change_host_vm_settings(second.id, bigger, "mac_app")
      assert Infrastructure.host_status(get(second)) == "Applying settings"
      assert Infrastructure.host_draining?(get(second))
      refute Infrastructure.host_draining?(get(first))
      # Only the first one's is what the version before this one reads of the machine.
      assert get(machine).vm_settings_change == nil

      # The sibling that has those figures settles nothing; the VM's own do.
      figures = Map.new(bigger)
      report!(machine, both(context, figures, @size))
      assert %{vm_size_change: %{"sent_at" => _sent}} = get(second)
      report!(machine, both(context, @size, figures))
      assert %{vm_size: ^bigger, vm_size_change: nil} = get(second)
      assert get(first).vm_size == @size
    end

    test "keep the memory the VM's work was given", %{machine: machine, second: second} = context do
      report!(machine, both(context))
      {:ok, _} = Infrastructure.change_host_limits(second.id, VmLimits.to_map(VmLimits.default(:linux, @size)))
      sentence = "5 at once and the memory left free take 11 GB, and the VM has 8."
      assert {:error, {:invalid_settings, [^sentence]}} = Infrastructure.change_host_vm_settings(second.id, %{@size | "memory_gb" => 8}, "mac_app")
      {:ok, _} = Infrastructure.change_host_limits(second.id, %{"places" => 3, "tickets" => 2})
      assert {:ok, _} = Infrastructure.change_host_vm_settings(second.id, %{@size | "memory_gb" => 8}, "mac_app")
    end

    test "share the machine's memory, and not its cores", %{machine: machine, first: first, second: second} = context do
      report!(machine, both(context))
      # 31 GB said, 4 kept for the machine: 11 and 11 leave 5.
      third = vm!(machine, "staging", nil, nil)
      assert %{"min" => 4, "max" => 5} = Infrastructure.host_vm_settings(third.id).limits["memory_gb"]
      assert %{"max" => 10} = Infrastructure.host_vm_settings(third.id).limits["cpu_cores"]
      {:ok, _} = Infrastructure.change_host_vm_settings(third.id, %{"cpu_cores" => 10, "memory_gb" => 4, "disk_gb" => 100}, "mac_app")

      fourth = vm!(machine, "preview", nil, nil)
      assert {:error, reason} = Infrastructure.change_host_vm_settings(fourth.id, %{"cpu_cores" => 2, "memory_gb" => 4, "disk_gb" => 40}, "mac_app")
      assert Infrastructure.refusal_message(reason) =~ "1 GB is left"

      # A change on its way counts with what it will take, and a VM nobody gave a size with what it has.
      set!(third, %{vm_size: nil})
      set!(fourth, %{vm_size: %{"cpu_cores" => 1, "memory_gb" => 0, "disk_gb" => 40}, vm_size_change: %{"wanted" => %{"memory_gb" => 1}}})
      report!(machine, both(context) ++ [{third, %{"memory_gb" => 2}}])
      assert Infrastructure.host_vm_settings(second.id).limits["memory_gb"]["max"] == 27 - 11 - 2 - 1
      assert Infrastructure.host_vm_settings(first.id).limits["memory_gb"]["max"] == 27 - 11 - 2 - 1
    end
  end

  describe "a VM a person stops" do
    setup %{machine: machine} = context do
      report!(machine, both(context))
      :ok
    end

    defp stopped!(host, machine, siblings) do
      {:ok, %{recovery: %{"id" => step_id}} = host} = Infrastructure.stop_host_vm(host.id, "Tony", "quiet hours")
      report!(machine, [{host, %{"state" => "Off", "last_command" => %{"type" => "vm.stop", "ok" => true, "step_id" => step_id}}} | siblings])
      _sent = commands()
      get(host)
    end

    test "a VM a person stopped is neither restarted nor recreated after an hour of silence", %{machine: machine, first: first, second: second} do
      {:ok, _} = Infrastructure.stop_host_vm(first.id, "Tony", "quiet hours")
      first_id = first.id
      assert [%{type: "vm.stop", host_id: ^first_id, name: "symphony-host", step_id: step_id, reason: "Stopped by Tony. quiet hours"}] = commands()
      assert Infrastructure.host_status(get(first)) == "Stopping host"

      # Its agent's last word on the way down ends nothing, whatever started when.
      {:ok, _} = Infrastructure.report_host(first.id, %{"status" => "live", "agent_started_at" => before_now(7_200)})
      assert %{"by" => "Tony", "why" => "quiet hours"} = get(first).stopped_by

      report!(machine, [{first, %{"state" => "Off", "last_command" => %{"type" => "vm.stop", "ok" => true, "step_id" => step_id}}}, {second, %{}}])
      assert Infrastructure.host_status(get(first)) == "Stopped by Tony"

      later = DateTime.add(DateTime.utc_now(), 3_600)
      machine = set!(machine, %{last_reported_at: DateTime.to_iso8601(later), heard_since: before_now(7_200)})
      host = set!(first, %{last_reported_at: before_now(400)})
      assert HostVm.decide(machine, host, later) == :none
      # The version before this one knows no stopped_by: it leaves a VM that is kept alone.
      assert is_binary(host.recovery["kept"])
      report!(machine, both(%{first: first, second: second}))
      assert commands() == []
      assert get(second).recovery == nil
    end

    test "a stopped VM takes no run, and the hold says who stopped it", %{machine: machine, first: first, second: second} do
      linux = [{:linux, %{}}]
      assert {:ok, _host, :linux} = Placement.pick_in_order(%{issue_id: "issue-1"}, linux)
      stopped!(first, machine, [{second, %{}}])
      second_id = second.id
      assert {:ok, ^second_id, :linux} = Placement.pick_in_order(%{issue_id: "issue-1"}, linux)

      stopped!(second, machine, [{first, %{"state" => "Off"}}])
      assert {:error, {:stopped, "symphony-host", "Tony"}} = Placement.pick_in_order(%{issue_id: "issue-1"}, linux)
      assert HostHold.describe({:host_stopped, "symphony-host", "Tony"}) == "host symphony-host is stopped, by Tony"
      # It is not why a run that no such VM could take waits.
      assert {:error, :no_host} = Placement.pick_in_order(%{issue_id: "issue-1"}, [{:linux, %{"xcode" => true}}])
      assert {:error, :no_host} = Placement.pick_in_order(%{issue_id: "issue-1"}, [{:macos, %{}}])
    end

    test "has no GitHub job on it", %{first: first} do
      :ok = Runners.start(first.id, %{key: "web", github: "acme/web"}, ["symphony-linux"], DateTime.utc_now())
      assert {:error, {:runs_on_vm, sentence}} = Infrastructure.stop_host_vm(first.id, "Tony", nil)
      assert sentence == "#{first.name} has a GitHub job on it: stop it once the job ended."
    end

    test "is refused while its GitHub runners can't be read: one may have a job on it", %{first: first} do
      stop = fn -> Infrastructure.stop_host_vm(first.id, "Tony", nil) end
      log = capture_log(fn -> send(self(), {:stopped, run_store_table_unreadable(Runner.table(), stop)}) end)
      assert_received {:stopped, {:error, {:runs_on_vm, sentence}}}
      assert sentence == "Symphony could not read its GitHub runners, so it can't tell whether #{first.name} has a GitHub job on it."
      assert log =~ "The GitHub runners could not be read reason="
    end

    test "has no run on it, kept or being placed, no deploy, and nothing on its way", %{first: first, second: second} do
      {:ok, host_id, :linux} = Placement.pick_in_order(%{repo_key: "web", issue_id: "issue-1"}, [{:linux, %{}}], reserve_for: "run-1")
      placed = Enum.find([first, second], &(&1.id == host_id))
      assert {:error, {:runs_on_vm, sentence} = reason} = Infrastructure.stop_host_vm(host_id, "Tony", nil)
      assert sentence == "#{placed.name} has a run on it: stop it once the run ended."
      assert Infrastructure.refusal_message(reason) == sentence
      :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host_id})
      :ok = RunStore.put_run_spec("run-2", %{run_id: "run-2", host_id: host_id})
      :ok = Places.release("run-1")
      assert {:error, {:runs_on_vm, sentence}} = Infrastructure.stop_host_vm(host_id, "Tony", nil)
      assert sentence =~ "2 runs on it: stop it once they ended"

      free = Enum.find([first, second], &(&1.id != host_id))
      deploy = Entity.new(Deploy, %{host_id: free.id, environment_id: "env_1", state: "running"}, DateTime.utc_now())
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Deploy, deploy), []} end)
      assert {:error, {:deploy_running, "A deploy is going on " <> _name}} = Infrastructure.stop_host_vm(free.id, "Tony", nil)
      {:ok, _, []} = Store.write(fn -> with {:ok, deploy} <- Store.update(Deploy, deploy.id, %{finished_at: before_now(0)}, DateTime.utc_now()), do: {:ok, deploy, []} end)

      # A site's move to or from it, running or giving the old site its writes back, uses it too.
      for {side, state, stage} <- [{:from_host_id, "running", "copy"}, {:to_host_id, "running", "switch"}, {:from_host_id, "failed", "undo"}] do
        move = Entity.new(Move, %{side => free.id, :environment_id => "env_1", :state => state, :stage => stage}, DateTime.utc_now())
        {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Move, move), []} end)
        assert {:error, {:move_running, sentence} = reason} = Infrastructure.stop_host_vm(free.id, "Tony", nil)
        assert sentence == "A site is moving to or from #{free.name}: wait for its move to end."
        assert Infrastructure.refusal_message(reason) == sentence
        {:ok, _, []} = Store.write(fn -> with {:ok, move} <- Store.update(Move, move.id, %{state: "done", stage: "done"}, DateTime.utc_now()), do: {:ok, move, []} end)
      end

      set!(free, %{vm_size_change: %{"wanted" => @size, "sent_at" => before_now(10)}})
      assert {:error, :settings_being_applied} = Infrastructure.stop_host_vm(free.id, "Tony", nil)
      set!(free, %{vm_size_change: nil, recovery: %{"step" => "recreate", "allowed_at" => before_now(5)}})
      assert {:error, :vm_being_made} = Infrastructure.stop_host_vm(free.id, "Tony", nil)
      assert commands() == []
    end

    test "that holds a site asks first, saying what goes offline, and a yes to erasing it is no yes to that", %{first: first} do
      environment = Entity.new(Environment, %{repository_id: "example-site", name: "production", host_id: first.id}, DateTime.utc_now())
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Environment, environment), []} end)

      assert %{title: "Stop symphony-host on example-pc?", message: message, digest: digest} = Infrastructure.stop_outage(get(first))
      assert message == "These go offline until it starts again:\nexample-site-production"
      assert {:error, {:stop_takes_offline, %{digest: ^digest}} = reason} = DirectorMoves.stop_host(first.id, by: "Tony")
      assert Infrastructure.refusal_message(reason) =~ "example-site-production"
      assert {:error, {:stop_takes_offline, _}} = DirectorMoves.stop_host(first.id, confirmed: Infrastructure.recreate_erasure(get(first)).digest)
      assert get(first).stopped_by == nil
      assert {:ok, %{stopped_by: %{"by" => "the Director"}}} = DirectorMoves.stop_host(first.id, confirmed: digest)
      assert Infrastructure.stop_outage(get(first)) == nil
    end

    test "whose contents Symphony can't tell asks too", %{first: first} do
      set!(first, %{last_report: %{}})
      assert %{holds: "unknown", message: "Symphony can't tell what is on this VM. Everything on it goes offline until it starts again."} = Infrastructure.stop_outage(get(first))
      known = %{"error" => "docker: timeout", "last_known" => %{"projects" => [%{"name" => "by-hand", "containers" => 1}], "read_at" => before_now(900)}}
      set!(first, %{last_report: %{"contents" => known}})
      assert Infrastructure.stop_outage(get(first)).message =~ "\n\nLast known:\nby-hand: 1 container"
      assert {:error, {:stop_takes_offline, _}} = Infrastructure.stop_host_vm(first.id, "Tony", nil)
      assert Infrastructure.stop_outage(%{id: "hst_1"}) == nil
    end

    test "can't be restarted, recreated, resized or deployed to until it is started", %{machine: machine, first: first, second: second} do
      stopped!(first, machine, [{second, %{}}])

      for {:error, reason} <- [
            Infrastructure.recover_host_vm(first.id, :restart, "director"),
            Infrastructure.recover_host_vm(first.id, :recreate, "director"),
            Infrastructure.stop_host_vm(first.id, "Tony", nil),
            Infrastructure.change_host_vm_settings(first.id, %{@size | "cpu_cores" => 6}, "mac_app")
          ] do
        assert Infrastructure.refusal_message(reason) == "symphony-host is stopped: start it first."
      end

      assert commands() == []
    end

    test "is started by a person, and then boots as a restarted one does", %{machine: machine, first: first, second: second} = context do
      assert {:error, {:vm_not_stopped, "symphony-host"} = reason} = Infrastructure.start_host_vm(first.id, "Tony")
      assert Infrastructure.refusal_message(reason) == "symphony-host isn't stopped."
      assert {:error, {:unknown_host, "hst_none"}} = Infrastructure.start_host_vm("hst_none", "Tony")

      stopped!(first, machine, [{second, %{}}])
      silent!(first)
      {:ok, _} = DirectorMoves.start_host(first.id, by: "Tony")
      assert [%{type: "vm.start", reason: "Started by Tony."}] = commands()
      assert %{stopped_by: nil} = get(first)
      assert Infrastructure.host_status(get(first)) == "Starting host"
      report!(machine, both(context))
      assert commands() == []

      # The boot window over, it is recovered like any other; its first report ends the start.
      started = get(first).recovery
      set!(first, %{recovery: %{started | "at" => before_now(481)}})
      assert HostVm.decide(get(machine), get(first), DateTime.utc_now()) == :recreate
      set!(first, %{recovery: started})
      {:ok, _} = Infrastructure.report_host(first.id, %{"status" => "live", "agent_started_at" => before_now(7_200)})
      assert get(first).recovery == nil
    end

    test "or started by hand on the machine, is no longer stopped", %{machine: machine, first: first, second: second} do
      stopped!(first, machine, [{second, %{}}])
      {:ok, _} = Infrastructure.report_host(first.id, %{"status" => "live", "agent_started_at" => before_now(-30)})
      assert %{stopped_by: nil, recovery: nil} = get(first)
    end

    test "says a stop or a start that failed, and keeps what the person asked", %{machine: machine, first: first, second: second} do
      {:ok, %{recovery: %{"id" => step_id}}} = Infrastructure.stop_host_vm(first.id, "Tony", nil)
      report!(machine, [{first, %{"last_command" => %{"type" => "vm.stop", "ok" => false, "error" => "Stop-VM failed", "step_id" => step_id}}}, {second, %{}}])
      assert Infrastructure.host_status(get(first)) == "Stop failed"
      assert %{"by" => "Tony"} = get(first).stopped_by
      # Off all the same, as its machine says: stopped.
      report!(machine, [{first, %{"state" => "Off", "stopped" => true}}, {second, %{}}])
      assert Infrastructure.host_status(get(first)) == "Stopped by Tony"

      {:ok, %{recovery: %{"id" => step_id}}} = Infrastructure.start_host_vm(first.id, "Tony")
      report!(machine, [{first, %{"last_command" => %{"type" => "vm.start", "ok" => false, "error" => "Start-VM failed", "step_id" => step_id}}}, {second, %{}}])
      assert Infrastructure.host_status(get(first)) == "Start failed"

      # A start that failed is no silence to recover from: a recreate would erase its sandboxes and fail the same way.
      failed = get(first).recovery
      silent!(first)
      set!(first, %{recovery: %{failed | "at" => before_now(481)}})
      assert HostVm.decide(get(machine), get(first), DateTime.utc_now()) == :none
      _sent = commands()
      report!(machine, [{first, %{"state" => "Off"}}, {second, %{}}])
      assert commands() == []
      assert Infrastructure.host_status(get(first)) == "Start failed"
    end

    test "stopped right after a start, is asked again when the machine says the start ran last and the VM runs", %{machine: machine, first: first, second: second} do
      stopped!(first, machine, [{second, %{}}])
      {:ok, %{recovery: %{"id" => start_id}}} = Infrastructure.start_host_vm(first.id, "Tony")
      {:ok, %{recovery: %{"id" => stop_id}}} = Infrastructure.stop_host_vm(first.id, "Tony", nil)
      _sent = commands()

      # The machine ran the stop, then the start: its one last command is the start's, and the VM runs. A failure of an
      # older step beside it is no outcome of the stop.
      older = %{"type" => "vm.restart", "ok" => false, "error" => "Start-VM failed", "step_id" => "vms_older"}
      start = %{"type" => "vm.start", "ok" => true, "step_id" => start_id}
      report!(machine, [{first, %{"state" => "Running", "last_command" => start, "earlier_failures" => [older]}}, {second, %{}}])
      assert [%{type: "vm.stop", step_id: ^stop_id}] = Enum.filter(commands(), &(&1.type == "vm.stop"))
      assert Infrastructure.host_status(get(first)) == "Stopping host"

      report!(machine, [{first, %{"state" => "Off", "last_command" => %{"type" => "vm.stop", "ok" => true, "step_id" => stop_id}}}, {second, %{}}])
      assert Infrastructure.host_status(get(first)) == "Stopped by Tony"
      report!(machine, [{first, %{"state" => "Off", "stopped" => true}}, {second, %{}}])
      assert commands() == []
    end

    test "is asked again when the machine's stream connects before it said so", %{machine: machine, first: first, second: second} do
      {:ok, _} = Infrastructure.stop_host_vm(first.id, "Tony", nil)
      assert [%{type: "vm.stop", id: id, step_id: step_id}] = commands()
      {:ok, _} = CommandStream.ack(machine.id, id)
      {:ok, _} = Control.connect(machine.id, nil)
      assert [%{type: "vm.stop", step_id: ^step_id}] = commands()

      report!(machine, [{first, %{"state" => "Off", "stopped" => true}}, {second, %{}}])
      {:ok, _} = Control.connect(machine.id, nil)
      assert commands() == []
    end

    test "is in the history as the person's, with how it went", %{machine: machine, first: first, second: second} do
      stopped!(first, machine, [{second, %{}}])
      {:ok, _} = DirectorMoves.start_host(first.id, by: "Tony")
      titles = Enum.map(Infrastructure.events(), & &1.summary.title)
      assert "Host stop asked by you" in titles
      assert "The Director asked to start the host" in titles
      assert "Host start asked by you" in titles
    end

    test "on a Mac makes room for another: macOS runs two" do
      mac = insert!(%{name: "example-mac", kind: "machine", agent_arch: "darwin-arm64", last_report: @facts, last_reported_at: before_now(10)})
      [one, _two, third] = for name <- ["symphony-host", "two", "three"], do: vm!(mac, name)
      set!(third, %{stopped_by: %{"by" => "Tony"}})
      assert {:error, :two_macos_vms} = Infrastructure.start_host_vm(third.id, "Tony")
      assert Infrastructure.refusal_message(:two_macos_vms) == "macOS runs two VMs at once."
      set!(one, %{stopped_by: %{"by" => "Tony"}})
      assert {:ok, _} = Infrastructure.start_host_vm(third.id, "Tony")
    end
  end

  describe "a VM a person adds" do
    @added_size %{"cpu_cores" => 2, "memory_gb" => 5, "disk_gb" => 60}

    # The machine as an agent that tells its VMs apart reports it.
    setup context do
      report!(context.machine, both(context))
      :ok
    end

    defp add(machine, name, changes \\ %{}), do: DirectorMoves.create_vm(machine.id, Map.merge(%{name: name, size: @added_size, limits: %{}}, changes))

    defp makes!(machine, host) do
      {:ok, %{host: %{id: id}}} = Infrastructure.enrol_host_vm(machine.id, making: "create", host_id: host.id)
      assert id == host.id
    end

    test "is made by its machine, for a host of its own, its siblings left alone", %{machine: machine, first: first, second: second} = context do
      siblings = [get(first), get(second)]
      assert {:ok, %{id: id} = web} = add(machine, "web")
      assert [%{type: "named_vm.create", host_id: ^id, name: "web", address: "192.168.231.12", size: @added_size, step_id: step_id}] = commands()
      assert %{machine_id: machine_id, created_by: "person", vm_size: @added_size, vm_limits: limits} = web
      assert %{"places" => 2, "tickets" => 1, "kept_for_github" => 1} = limits
      assert machine_id == machine.id
      assert Infrastructure.host_status(web) == "Making VM"
      assert {Infrastructure.recreate_erasure(web), Infrastructure.stop_outage(web)} == {nil, nil}

      # The answer to the machine's reports names it too, so it is made whatever becomes of the command.
      assert %{host_id: ^id, address: "192.168.231.12", vm_settings: %{current: @added_size}} = Enum.find(Infrastructure.host_vm_views(machine.id), &(&1.name == "web"))

      # Asked again when the stream connects, until the machine asks to make it.
      {:ok, _} = Control.connect(machine.id, nil)
      assert [%{type: "named_vm.create", step_id: ^step_id}] = commands()
      makes!(machine, web)
      {:ok, _} = Control.connect(machine.id, nil)
      assert commands() == []

      {:ok, _} = Infrastructure.report_host(id, %{"status" => "live"})
      assert %{recovery: nil} = get(web)
      assert [get(first), get(second)] == siblings

      titles = Enum.map(Infrastructure.events(), & &1.summary.title)
      assert "VM asked by you" in titles
      assert "The Director asked for another VM" in titles
      report!(machine, both(context) ++ [{web, %{}}])
      assert commands() == []
    end

    test "that can't be made says why, and leaves its siblings and their records alone", %{machine: machine, first: first, second: second} = context do
      siblings = [get(first), get(second)]
      {:ok, web} = add(machine, "web")
      [%{step_id: step_id}] = commands()
      failed = %{"last_command" => %{"type" => "vm.create", "ok" => false, "error" => "New-VHD: the disk is full", "step_id" => step_id}}
      report!(machine, both(context) ++ [{web, failed}])
      assert %{"failed" => "New-VHD: the disk is full"} = get(web).recovery
      assert Infrastructure.host_status(get(web)) == "Making failed"
      assert "Making the VM failed" in Enum.map(Infrastructure.events(), & &1.summary.title)
      assert [get(first), get(second)] == siblings

      # It is no VM to recover or stop, however long it is silent. Another size is its own at once, and tried at once.
      set!(web, %{created_at: before_now(7_200)})
      report!(machine, both(context))
      {:ok, _} = Control.connect(machine.id, nil)
      assert commands() == []

      for asked <- [Infrastructure.recover_host_vm(web.id, :restart, "director"), Infrastructure.stop_host_vm(web.id, "Tony", nil)] do
        assert {:error, {:vm_not_made, "web"} = reason} = asked
        assert Infrastructure.refusal_message(reason) == "web isn't made yet."
      end

      smaller = %{@added_size | "disk_gb" => 40}
      assert {:ok, %{vm_size: ^smaller, vm_size_change: nil}} = Infrastructure.change_host_vm_settings(web.id, smaller, "mac_app")
      assert [%{type: "named_vm.create", size: ^smaller}] = commands()
      assert Infrastructure.host_status(get(web)) == "Making VM"
    end

    test "is recovered once it was made and a first boot passed, not before", %{machine: machine} = context do
      {:ok, web} = add(machine, "web")
      set!(web, %{created_at: before_now(7_200)})
      report!(machine, both(context) ++ [{web, %{}}])
      assert [%{type: "named_vm.create"}] = commands()

      makes!(machine, web)
      report!(machine, both(context) ++ [{web, %{}}])
      assert commands() == []

      set!(web, %{vm_made: %{get(web).vm_made | "at" => before_now(901)}})
      report!(machine, both(context) ++ [{web, %{}}])
      assert [%{type: "named_vm.restart", name: "web"}] = commands()
    end

    test "that takes no tickets or jobs still takes a site", %{machine: machine} do
      none = Map.new(~w(places tickets github_jobs kept_for_github heavy_steps), &{&1, 0})
      {:ok, web} = add(machine, "web", %{limits: none})
      capacity = %{"host_kind" => "linux", "slots_total" => 2, "slots_used" => 0, "capabilities" => %{}}
      web = set!(web, %{last_reported_at: before_now(5), recovery: nil, last_report: %{"capacity" => capacity, "carries_deploys" => true}})
      assert VmLimits.of(web).places == 0
      assert Places.free(web, :ticket) == {0, :no_free_slot}
      refute Infrastructure.host_draining?(web)
    end

    test "has a name of its own, fits beside the others, and is asked of a machine that can hold it", %{machine: machine, second: second} do
      refused = fn machine_id, wanted ->
        assert {:error, reason} = Infrastructure.create_vm(machine_id, Map.merge(%{name: "web", size: @added_size, limits: %{}}, wanted))
        Infrastructure.refusal_message(reason)
      end

      for name <- ["Web", "-web", "web_1", String.duplicate("a", 41), "web\n", nil], do: assert(refused.(machine.id, %{name: name}) =~ "lowercase letters")
      for name <- ["symphony-host", "android"], do: assert(refused.(machine.id, %{name: name}) == "This machine has a VM called #{name}.")
      assert refused.(machine.id, %{size: %{@added_size | "memory_gb" => 6}}) == "Memory (GB) must be from 4 to 5."
      assert refused.(machine.id, %{size: nil}) =~ "must name cpu_cores"
      assert refused.(machine.id, %{limits: %{"places" => 3}}) =~ "3 at once and the memory left free take 7 GB"
      assert {:error, {:unknown_host, "hst_none"}} = Infrastructure.create_vm("hst_none", %{name: "web", size: @added_size, limits: %{}})
      assert {:error, :not_a_machine} = Infrastructure.create_vm(second.id, %{name: "web", size: @added_size, limits: %{}})

      for last <- 12..254, do: insert!(%{name: "x", kind: "host", machine_id: machine.id, vm_name: "x#{last}", vm_address: "192.168.231.#{last}"})
      assert refused.(machine.id, %{}) == "example-pc has no address left for another VM."

      bare = insert!(%{name: "bare-pc", kind: "machine", last_report: Map.put(@facts, "host_vms", [])})
      assert refused.(bare.id, %{}) == "bare-pc has not made its first VM yet."
      vm!(bare, "symphony-host")
      set!(bare, %{last_report: %{"host_vms" => []}})
      assert {:error, :no_machine_facts} = Infrastructure.create_vm(bare.id, %{name: "web", size: @added_size, limits: %{}})
      assert Infrastructure.new_vm(get(bare)) == nil
      set!(bare, %{last_report: @facts})
      assert refused.(bare.id, %{}) =~ "too old for a second VM"
      assert commands() == []
    end

    test "is offered what fits, or why none does", %{machine: machine, second: second} do
      assert %{system: "linux", suggested: %{"memory_gb" => 5} = size, limits: limits, vm_limits: %{"places" => 2}, refused: nil} =
               Infrastructure.new_vm(get(machine))

      assert %{"memory_gb" => %{"min" => 4, "max" => 5}} = limits
      assert {:ok, _} = add(machine, "web", %{size: size})
      assert %{refused: {:invalid_settings, [reason]}} = Infrastructure.new_vm(get(machine))
      assert reason =~ "is left beside the machine's other VMs"
      assert Infrastructure.new_vm(second) == nil
    end

    test "on a Mac has no address, and is the second of two at most" do
      mac = insert!(%{name: "example-mac", kind: "machine", agent_arch: "darwin-arm64", last_report: Map.merge(@facts, %{"ram_gb" => 64, "host_vms" => []})})
      vm!(mac, "symphony-host")
      assert {:ok, %{vm_address: nil, vm_limits: %{"places" => 2}}} = add(mac, "mac-2")
      assert %{system: "macos", refused: :two_macos_vms} = Infrastructure.new_vm(mac)
      assert {:error, :two_macos_vms} = add(mac, "mac-3")
    end
  end

  describe "a VM a person deletes" do
    setup context do
      reports!(context.machine, both(context))
      :ok
    end

    # A report of an agent that deletes VMs; `more` is what it says of the machine itself.
    defp reports!(machine, vms, more \\ %{}) do
      vms = for {host, said} <- vms, do: Map.merge(%{"host_id" => host.id, "name" => host.vm_name, "state" => "Running"}, said)
      report = %{"status" => "live", "machine" => @facts, "agent_arch" => "windows-amd64", "host_vms" => vms, "deletes_vms" => true}
      {:ok, machine} = Infrastructure.report_host(machine.id, Map.merge(report, more))
      machine
    end

    defp delete!(host) do
      {:ok, host} = DirectorMoves.delete_host(host.id, by: "Tony", confirmed: Infrastructure.delete_offer(get(host)).digest)
      host
    end

    defp deleted_there(host, step_id), do: {host, %{"state" => "Deleted", "deleted" => true, "last_command" => %{"type" => "vm.delete", "ok" => true, "step_id" => step_id}}}

    # What Symphony keeps of it goes in a task of its own.
    defp gone!(host), do: assert(wait_until(fn -> get(host) == nil end))
    defp wait_until(met?), do: Enum.find_value(1..300, fn _ -> met?.() || (Process.sleep(10) && nil) end)

    test "goes through its machine, and its row stays until the machine says it is gone", %{machine: machine, first: first, second: second} do
      assert %{title: "Delete android on example-pc?", message: "The VM and its disk are deleted.", digest: digest, refused: nil} = Infrastructure.delete_offer(get(second))
      # A yes is to what was shown, and to a deletion.
      for confirmed <- [nil, "old", Infrastructure.recreate_erasure(get(second)).digest] do
        assert {:error, {:delete_changed, %{digest: ^digest}} = reason} = Infrastructure.delete_host_vm(second.id, "Tony", [], confirmed)
        assert Infrastructure.refusal_message(reason) == "What Delete does changed: Delete android on example-pc?\nThe VM and its disk are deleted."
      end

      assert commands() == []
      second_id = second.id
      assert %{recovery: %{"step" => "delete", "person" => "Tony", "id" => step_id, "kept" => "Deleted by Tony."}} = delete!(second)
      assert [%{type: "named_vm.delete", host_id: ^second_id, name: "android", step_id: ^step_id, reason: "Deleted by Tony."}] = commands()
      assert Infrastructure.host_status(get(second)) == "Deleting VM"
      assert Infrastructure.host_draining?(get(second))
      assert %{refused: "It is being deleted."} = Infrastructure.delete_offer(get(second))
      assert {nil, nil} = {Infrastructure.recreate_erasure(get(second)), Infrastructure.stop_outage(get(second))}
      assert %{deleting: true} = Enum.find(Infrastructure.host_vm_views(machine.id), &(&1.name == "android"))

      # Asked twice it is one deletion, and nothing else is done to it.
      assert {:ok, %{recovery: %{"id" => ^step_id}}} = Infrastructure.delete_host_vm(second.id, "Tony", [], nil)

      for {:error, reason} <- [
            Infrastructure.recover_host_vm(second.id, :restart, "director"),
            Infrastructure.recover_host_vm(second.id, :recreate, "director"),
            Infrastructure.stop_host_vm(second.id, "Tony", nil),
            Infrastructure.start_host_vm(second.id, "Tony"),
            Infrastructure.change_host_vm_settings(second.id, %{@size | "cpu_cores" => 6}, "mac_app")
          ] do
        assert Infrastructure.refusal_message(reason) == "android is being deleted."
      end

      assert {:error, {:keep_host_vm, "android is being deleted: it is not made again."}} = Infrastructure.enrol_host_vm(machine.id, making: "create", host_id: second.id)

      # Its own agent's last words, and its silence, bring nothing back. A machine that says it is at it is not asked;
      # one that says nothing of it did not hear it: a VM only missing from a report is not taken for deleted.
      {:ok, _} = Infrastructure.report_host(second.id, %{"status" => "live", "agent_started_at" => before_now(-5)})
      silent!(second)
      assert commands() == []
      reports!(machine, [{first, %{}}, {second, %{"deleting" => true}}])
      {:ok, _} = CommandStream.ack(machine.id, pending_id(machine))
      reports!(machine, [{first, %{}}, {second, %{"deleting" => true}}])
      assert commands() == []
      reports!(machine, [{first, %{}}])
      assert [%{type: "named_vm.delete", step_id: ^step_id}] = commands()
      {:ok, _} = CommandStream.ack(machine.id, pending_id(machine))
      {:ok, _} = Control.connect(machine.id, nil)
      assert [%{type: "named_vm.delete", step_id: ^step_id}] = commands()

      reports!(machine, [{first, %{}}, deleted_there(second, step_id)])
      gone!(second)
      assert get(first).recovery == nil
      assert get(machine).first_vm_deleted_at == nil
      assert [%{name: "symphony-host"}] = Infrastructure.host_vm_views(machine.id)
      # The machine says it once more, of a host Symphony has no more.
      reports!(machine, [{first, %{}}, deleted_there(second, step_id)])
      assert get(second) == nil

      titles = Enum.map(Infrastructure.events(), & &1.summary.title)
      for title <- ["The Director deleted a host VM", "Host delete asked by you", "Host VM deleted"], do: assert(title in titles)

      # Its name is free for another.
      assert {:ok, %{vm_name: "android"}} = Infrastructure.create_vm(machine.id, %{name: "android", size: %{@size | "memory_gb" => 5}, limits: %{}})
    end

    defp pending_id(machine) do
      {:ok, [%{id: id}]} = CommandStream.connect(machine.id, nil)
      id
    end

    test "says what failed in the machine's words, and is asked again", %{machine: machine, first: first, second: second} do
      %{recovery: %{"id" => step_id}} = delete!(second)
      failed = %{"last_command" => %{"type" => "vm.delete", "ok" => false, "error" => "the disk is in use by backup.exe", "step_id" => step_id}}
      reports!(machine, [{first, %{}}, {second, failed}])
      assert %{"failed" => "the disk is in use by backup.exe"} = get(second).recovery
      assert Infrastructure.host_status(get(second)) == "Delete failed"
      assert "Host delete failed" in Enum.map(Infrastructure.events(), & &1.summary.title)

      # Nothing is asked again by itself, and nothing else is done to it.
      _sent = commands()
      silent!(second)
      reports!(machine, [{first, %{}}, {second, %{}}])
      {:ok, _} = Control.connect(machine.id, nil)
      assert commands() == []
      assert {:error, {:vm_being_deleted, "android"}} = Infrastructure.start_host_vm(second.id, "Tony")

      assert %{recovery: %{"id" => again} = recovery} = delete!(second)
      assert again != step_id
      refute is_map_key(recovery, "failed")
      assert [%{type: "named_vm.delete", step_id: ^again}] = commands()
      # How the first try ended says nothing of this one; that the machine has it no more does, whatever was said.
      reports!(machine, [{first, %{}}, {second, failed}])
      refute is_map_key(get(second).recovery, "failed")
      reports!(machine, [{first, %{}}, {second, %{"deleted" => true}}])
      gone!(second)
    end

    test "is declined by an agent that can't, in its words", %{machine: machine, second: second} do
      delete!(second)
      [%{id: id}] = commands()
      {:ok, _} = Control.decline(machine.id, id, "the VM was made by hand: Symphony leaves it alone")
      assert %{"step" => "delete", "failed" => "the VM was made by hand: Symphony leaves it alone"} = get(second).recovery
    end

    test "the first one stays gone: no agent and no new pairing has it made again", %{machine: machine, first: first, second: second} do
      set!(machine, %{hardware_id: "board-1", vm_settings: @size})
      %{recovery: %{"id" => step_id}} = delete!(first)
      assert [%{type: "vm.delete", name: "symphony-host"}] = commands()
      reports!(machine, [deleted_there(first, step_id), {second, %{}}])
      gone!(first)
      assert %{first_vm_deleted_at: at, vm_settings: nil, vm_settings_change: nil} = get(machine)
      assert is_binary(at)

      # The agent asks for a VM where it finds none, whichever way, and is told no.
      sentence = "The first VM of example-pc was deleted, and is not made again: add a VM instead."
      for opts <- [[making: "create"], [making: "create", name: "symphony-host"], []], do: assert({:error, {:keep_host_vm, ^sentence}} = Infrastructure.enrol_host_vm(machine.id, opts))
      # An agent from before deletions hears no size to make one with.
      assert Infrastructure.host_vm_settings(machine.id) == nil
      assert Infrastructure.host_vm_summary(machine.id) == nil
      foreign = %{"name" => "symphony-host", "state" => "Foreign", "owner_machine_id" => "hst_old", "owner_host_id" => "hst_gone"}
      {:ok, _} = Infrastructure.report_host(machine.id, %{"status" => "live", "machine" => @facts, "host_vms" => [foreign], "deletes_vms" => true})
      assert Infrastructure.recreate_erasure(get(machine)) == nil

      # Paired again it is a new row: the row of the earlier pairing says it, or what the agent kept.
      set!(machine, %{last_reported_at: before_now(900)})

      for said <- [%{"hardware_id" => "board-1"}, %{"hardware_id" => "board-2", "first_vm_deleted" => true}] do
        paired = insert!(%{name: "example-pc", kind: "machine", last_report: @facts})
        reports!(paired, [], said)
        assert HostVm.first_vm_deleted?(get(paired))
        assert {:error, {:keep_host_vm, _sentence}} = Infrastructure.enrol_host_vm(paired.id, making: "create")
      end

      other = insert!(%{name: "other-pc", kind: "machine", last_report: @facts})
      reports!(other, [], %{"hardware_id" => "board-3"})
      refute HostVm.first_vm_deleted?(get(other))
    end

    test "after its first one is gone a machine still takes another a person adds", %{machine: machine, first: first, second: second} do
      for host <- [first, second] do
        %{recovery: %{"id" => step_id}} = delete!(host)
        reports!(machine, [deleted_there(host, step_id)])
        gone!(host)
      end

      _sent = commands()
      assert {:error, reason} = Infrastructure.change_host_vm_settings(machine.id, @size, "mac_app")
      assert Infrastructure.refusal_message(reason) == "The first VM of example-pc was deleted, and is not made again: add a VM instead."
      assert %{refused: nil} = Infrastructure.new_vm(get(machine))
      assert {:ok, %{id: id}} = Infrastructure.create_vm(machine.id, %{name: "web", size: @size, limits: %{}})
      assert [%{type: "named_vm.create", host_id: ^id, name: "web"}] = commands()
      assert {:ok, %{host: %{id: ^id}}} = Infrastructure.enrol_host_vm(machine.id, making: "create", host_id: id)
    end

    test "deleted while its machine is paired again is the new pairing's to finish", %{machine: machine, first: first, second: second} do
      set!(machine, %{hardware_id: "board-1"})
      %{recovery: recovery} = delete!(first)
      delete!(second)
      set!(machine, %{last_reported_at: before_now(900)})
      paired = insert!(%{name: "example-pc", kind: "machine", last_report: @facts})

      # One is still there, the old pairing's; the other its agent deleted before it was paired again.
      foreign = {second, %{"host_id" => nil, "state" => "Foreign", "owner_machine_id" => machine.id, "owner_host_id" => second.id}}
      reports!(paired, [foreign, {first, %{"state" => "Deleted", "deleted" => true}}], %{"hardware_id" => "board-1", "first_vm_deleted" => true})
      gone!(first)
      assert recovery["step"] == "delete"
      assert HostVm.first_vm_deleted?(get(paired))
      # Attached with its deletion, not as a VM to bring back.
      paired_id = paired.id
      assert %{machine_id: ^paired_id, recovery: %{"step" => "delete"}} = get(second)
    end

    test "is refused while it holds something, each in one sentence", %{machine: machine, first: first, second: second} do
      refused = fn host ->
        assert %{title: title, refused: sentence, digest: "", message: ""} = Infrastructure.delete_offer(get(host))
        assert title == "#{host.name} can't be deleted"
        assert {:error, {:delete_refused, ^sentence} = reason} = Infrastructure.delete_host_vm(host.id, "Tony", [], "")
        assert Infrastructure.refusal_message(reason) == sentence
        sentence
      end

      :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: first.id})
      assert refused.(first) == "symphony-host has a run on it: delete it once the run ended."
      :ok = RunStore.delete_run_spec("run-1")

      deploy = store!(Deploy, %{host_id: first.id, environment_id: "env_1", state: "running"})
      assert refused.(first) =~ "A deploy is going on"
      change!(Deploy, deploy, %{finished_at: before_now(0)})

      move = store!(Move, %{from_host_id: first.id, to_host_id: second.id, environment_id: "env_1", state: "running", stage: "copy"})
      for host <- [first, second], do: assert(refused.(host) == "A site is moving to or from #{host.name}: wait for its move to end.")
      change!(Move, move, %{state: "done", stage: "done", old_copy: "kept"})
      assert refused.(first) == "The old copy of a site's data is still on it. Remove it first."
      assert %{refused: nil} = Infrastructure.delete_offer(get(second))
      change!(Move, move, %{old_copy: "removed"})

      set!(first, %{vm_size_change: %{"wanted" => @size, "sent_at" => before_now(10)}})
      assert refused.(first) == "symphony-host is applying its settings: delete it once it has."
      set!(first, %{vm_size_change: nil, vm_replace: %{"stage" => "copy", "by" => "Tony"}})
      assert refused.(first) == "symphony-host is being replaced: delete it once the replace ended."
      set!(first, %{vm_replace: nil})

      environment = store!(Environment, %{repository_id: "example-site", name: "production", host_id: first.id})
      assert refused.(first) == "A site or its data is on it. Move it first.\nexample-site-production"
      # Off, and its agent silent for days, Symphony's own record of the site is enough.
      set!(first, %{last_report: %{}, last_reported_at: before_now(400_000), stopped_by: %{"by" => "Tony"}})
      assert refused.(first) =~ "A site or its data is on it."
      change!(Environment, environment, %{host_id: second.id})

      # What someone put there by hand is a site too.
      by_hand = %{"projects" => [%{"name" => "cycle-dev", "containers" => 2, "volumes" => ["data"]}], "read_at" => before_now(0)}
      set!(second, %{last_report: %{"contents" => by_hand}})
      assert refused.(second) =~ "cycle-dev: 2 containers, 1 volume"

      reports!(machine, [{first, %{"state" => "Foreign", "host_id" => nil, "owner_machine_id" => "hst_other", "owner_host_id" => "hst_theirs"}}, {second, %{}}])
      assert refused.(first) == "symphony-host was made by another pairing of example-pc: Symphony leaves it alone."

      # An agent from before deletions is sent none.
      report!(machine, [{first, %{}}, {second, %{}}])
      assert refused.(first) == "The agent on example-pc is being updated: try again in a few minutes."
      _started = commands()
      assert commands() == []

      assert Infrastructure.delete_offer(get(machine)) == nil
      assert {:error, :no_machine} = Infrastructure.delete_host_vm(machine.id, "Tony", [], nil)
      assert {:error, {:unknown_host, "hst_none"}} = DirectorMoves.delete_host("hst_none", by: "Tony")
    end

    defp store!(entity, fields) do
      row = Entity.new(entity, fields, DateTime.utc_now())
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(entity, row), []} end)
      row
    end

    defp change!(entity, row, changes),
      do: {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(entity, row.id, changes, DateTime.utc_now()), do: {:ok, row, []}) end)

    test "that is off may go when Symphony has no site there: the person reads what is not known, and whose work goes", %{machine: machine, first: first} = context do
      set!(first, %{last_report: %{}, stopped_by: %{"by" => "Tony"}, recovery: %{"step" => "stop", "done" => before_now(60)}})
      unknown = "Symphony can't tell what is on this VM. The VM and its disk are deleted, data included."
      assert %{refused: nil, message: ^unknown} = Infrastructure.delete_offer(get(first))

      unread = run_specs_unreadable(fn -> Infrastructure.delete_offer(get(first)) end)
      assert unread.refused == "Symphony could not read its runs, so it can't tell whether one is on #{first.name}."

      :ok = put_ticket_record("t1", "default")
      :ok = RunStore.update_ticket_state("t1", %{issue_identifier: "SY-1"})
      known = %{"error" => "docker: timeout", "last_known" => %{"projects" => [%{"name" => "by-hand", "containers" => 1}], "read_at" => "2026-12-20T10:00:00Z"}}
      set!(first, %{last_report: %{"contents" => known, "capacity" => %{"sandboxes" => ["default-t1", "unknown-t2"]}}})
      assert %{refused: nil, message: message, digest: digest} = Infrastructure.delete_offer(get(first))
      assert message =~ unknown <> "\n\nLast known, "
      assert message =~ ":\nby-hand: 1 container\n\nWhat these tickets did on it and never pushed is deleted with it: "
      assert message =~ "SY-1, unknown-t2."

      nothing = %{"error" => "docker: timeout", "last_known" => %{"projects" => [], "read_at" => "2026-12-20T10:00:00Z"}}
      set!(first, %{last_report: %{"contents" => nothing}})
      assert Infrastructure.delete_offer(get(first)).message =~ ~r/Last known, .*: nothing\.\z/
      assert {:error, {:delete_changed, _deletion}} = Infrastructure.delete_host_vm(first.id, "Tony", [], digest)

      # A VM that is off is deleted as any other; that it was stopped is not lost if the deletion fails.
      assert %{stopped_by: %{"by" => "Tony"}} = delete!(first)
      assert Infrastructure.host_status(get(first)) == "Deleting VM"
      reports!(machine, both(context, %{"state" => "Off", "stopped" => true}))
      assert %{"step" => "delete"} = get(first).recovery
    end
  end

  describe "a new pairing" do
    test "gets each of the hardware's VMs back, a stopped one still stopped", %{machine: old, first: first, second: second} do
      set!(old, %{hardware_id: "board-1", last_reported_at: before_now(900)})
      set!(second, %{stopped_by: %{"by" => "Tony"}, recovery: %{"step" => "stop", "done" => before_now(60)}})
      new = insert!(%{name: "example-pc", kind: "machine", last_report: @facts})

      vms = for host <- [first, second], do: %{"name" => host.vm_name, "state" => "Foreign", "owner_machine_id" => old.id, "owner_host_id" => host.id}
      {:ok, _} = Infrastructure.report_host(new.id, %{"status" => "live", "machine" => @facts, "hardware_id" => "board-1", "host_vm" => hd(vms), "host_vms" => vms})
      new_id = new.id
      assert %{machine_id: ^new_id, vm_size: @size} = get(first)
      assert %{machine_id: ^new_id, vm_size: @size, stopped_by: %{"by" => "Tony"}} = get(second)
      assert get(new).vm_settings == @size
    end
  end

  test "a report's entry with no name is no VM's, and what is not a list is the one VM's" do
    assert [%{vm: %{"name" => "a"}, command: nil}] = HostVmReports.read([%{"name" => "a"}, %{"state" => "Off"}, "nonsense"], nil)
    assert [%{vm: %{"name" => "symphony-host", "state" => "Off"}}] = HostVmReports.read("nonsense", %{"state" => "Off"})
    assert HostVmReports.read(nil, nil) == []
    assert HostVmReports.vms(%{}) == []
  end
end
