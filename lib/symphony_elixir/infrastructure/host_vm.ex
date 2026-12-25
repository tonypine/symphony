defmodule SymphonyElixir.Infrastructure.HostVm do
  @moduledoc """
  A machine and the host VMs it holds. A physical machine (a Windows PC with Hyper-V, a Mac with tart) runs
  the host agent as a **machine**: a host row with `kind` `machine`, which takes no run and runs no
  environment. Its children are the host VMs the runs go to: each a host row whose `machine_id` names the
  machine and whose `vm_name` is the VM's name on it. The machine's agent owns the VMs end to end (creates them,
  their switch and NAT, their auto start), and reports each one's state with every report
  (`SymphonyElixir.Infrastructure.HostVmReports`).

  Everything below is said and done of **one** VM: its settings, its recovery and its stop are its own row's, and
  every command names it (`host_id` and `name`). The first VM of a machine, `symphony-host`, takes `vm.*`, the
  commands every agent knows; any other takes `named_vm.*`, which an agent from before several VMs refuses as
  unknown, whatever it was told and whenever it connects. Symphony also sends that agent nothing for a VM it does
  not know (`{:one_vm_agent, machine_name}`).

  Symphony decides the VM's recovery from what both report (state is truth), and the machine's agent
  carries it out from its command stream (`vm.restart`, `vm.recreate`):

  - the VM's agent silent beyond the staleness window (`SymphonyElixir.RemoteRuns.Placement`'s)
    while the machine reports → restart, once per silence. Silence counts only while Symphony could hear
    it: from when the machine's reports came without a gap (`heard/2`), so one back from an update or from
    its Mac's sleep waits a whole window before it decides;
  - still silent a boot window after a restart that was carried out → recreate, once, and only when nothing but runs
    lives on the VM (`SymphonyElixir.Infrastructure.HostContents`);
  - something else lives there, or it is not known what does → the VM is kept, once on its ledger
    (`infrastructure.host_vm_kept`) and on the host (`recovery["kept"]`, what it holds), which reads
    "Silent after restart" until it reports or a person acts;
  - then Symphony waits: the VM's agent reporting again, started after the step, ends the recovery.
  - The machine silent: nothing can act, and the host reads "Machine offline", or "Agent not reporting" while a VM of the
    machine reports: the machine is on, and only its agent is not heard (`silence/4`).
  - A step the machine's agent could not carry out comes back with its next report
    (the VM's `last_command`, `ok` false and the error): the step's failure is recorded on the host
    (`recovery["failed"]`) and its ledger (`infrastructure.host_vm_step_failed`), and the host reads
    "Restart failed" or "Recreate failed" until a step or a report of its agent ends it. A failed
    restart or start is followed by nothing, since what stopped the VM from starting (a Mac's two-VM limit, a
    full disk) is no fault of its disk, which a recreate erases: the Director may act. After a failed recreate
    Symphony waits too (the machine prepares the VM again by itself).

  **Nothing erases a VM without Symphony's yes at that moment** (`enrol/2`). The machine's agent asks for
  the new VM's enrolment as the last step before it removes the old one, with what it is about to do
  (`making`) and, for a recreate, the step's id (`recovery["id"]`, which `vm.recreate` carries). The yes
  needs that step to be the host's current one, and the VM to hold nothing or exactly what a person
  confirmed (`recovery["confirmed"]`, the digest of what was shown). So a step replaced by a newer one, or
  ended by a report of the VM's agent, erases nothing, however far its command had come; a step
  Symphony decided ends at any report of the VM's agent. The yes is on the ledger
  (`infrastructure.host_vm_erase_allowed`) with the runs whose sandboxes go, each ended with a
  `run.finished` of outcome `lost` (`SymphonyElixir.RemoteRuns.Report.lost/2`) so its ticket goes on.

  A machine paired again finds the VM its earlier pairing made, and reports whose it is (its `host_vm`
  state `Foreign`, with the owner its notes name). When Symphony knows that host, its old machine is
  gone and both are the same hardware (`hardware_id`, as their agents report it), or a person says so
  (`attach/3`), the host is the new machine's, nothing lost (`infrastructure.host_vm_attached`); else the VM is
  kept, and a person may erase and replace it (`recover/6` with the machine's id).

  The VM's size (`SymphonyElixir.Infrastructure.HostVmSettings`: cores, memory, disk) is its row's
  `vm_size`. The first one, chosen on the machine's setup page before there is a VM, waits on the machine
  (`vm_settings`) and is its first VM's from when its row is made: the machine makes the VM with it. A later change
  (`change_size/5`, from the machine's page or the Mac app) is kept as the VM's `vm_size_change` and drains
  the VM: placement puts no new run on it (`draining?/1`) until the change is settled, no run is
  stopped, and when the last run's spec is gone (`apply_size_when_drained/1`, at the change, at
  each run's end and at each machine report) `vm.reconfigure` goes to the machine with the wanted
  settings. The machine's agent stops the VM, sets them, grows the disk and starts it, and says how
  it went with its next report: done, it becomes `vm_size`; failed, the old ones stay,
  with the reason. The change settles from what survives a restart of either side too: the VM's
  cores, memory and disk the machine reports (equal to the wanted ones: applied); the command sent
  again whenever the machine's stream connects (`resend_unsettled/1`; the agent does nothing to a VM
  that has them already); a decline (failed); and a deadline of 15 minutes after the send (failed,
  "The machine never said how it went."). The host VM reads "Applying settings · waiting for N
  runs", then "Applying settings", or "Settings failed".

  A host VM that never reported is given its first boot (cloud-init installs Docker and the agent)
  from when its row was made. Each step is the host's `recovery` field and an
  `infrastructure.host_vm_recovery` event; its end an `infrastructure.host_recovered` event. The
  Director's Restart and Recreate go through the same `recover/6`, from the Director's moves
  (`SymphonyElixir.DirectorMoves.recover_host/3`); a Recreate of a VM that holds
  something, or may, is refused with what it erases (`{:recreate_erases, erasure}`), unless the person
  confirmed that erasure.

  A change of the VM's size keeps its disk (it only grows), so it erases nothing.

  The machine keeps its first VM's size as its own `vm_settings` and `vm_settings_change` too, written with every
  change of it (`put_size/3`): where the version before this one reads and writes them, so going back one version and
  forward again loses no change (`SymphonyElixir.Infrastructure.VmRecordsMigration`).

  A person stops a VM with `stop/6`: only with no run on it, and, when something more lives there, once they
  confirmed what goes offline (`{:stop_takes_offline, outage}`). It stays stopped (`stopped_by`: who, why and when):
  placement puts no run on it, Symphony neither restarts nor recreates it, however long it is silent, and its machine's
  agent does not start it again, when the machine or the agent restarts either. `start/4` ends that. A stop is kept in
  `recovery` as a VM that is `kept` too, which the version before this one leaves alone. A stop the machine reports
  overtaken by an earlier start, the VM running, is sent again.

  A person adds a VM to a machine with `create/4`: a row with its name, size, address and how much work it takes, whose
  `recovery` is the step `create` until its agent first reports. `named_vm.create` tells the machine at once, and the
  answer to each of its reports names the VM (`views/1`), so it is made whatever becomes of the command; a making that
  fails is tried again by the machine's agent. Until the machine asked to make it there is no VM (`unmade?/1`): its
  silence is no reason to recover it, and nothing but its size can be changed, or the VM deleted.

  A person deletes a VM for good with `delete/5`: the step `delete` on its row, `vm.delete` to its machine's agent. From
  then on (`being_deleted?/1`) nothing else is done to it or put on it, whatever its machine or its own agent says. The
  row stays until the machine says the VM is gone: how the command ended, or `deleted` in what it reports of the VM. A VM
  that is only missing from a report is not taken for deleted. The row then says when (`recovery["gone_at"]`) and
  `SymphonyElixir.Infrastructure.HostVmRemoval` takes away what was only the VM's and, last, the row. What failed, on the
  machine or there, is `recovery["failed"]`, and a person may ask again. The step is one that is `kept` too, which the
  version before this one leaves alone.

  A deleted VM never comes back by itself. Any but a machine's first is made only by the step of its row, which is gone.
  The first is made by the agent when it finds none, so its machine keeps `first_vm_deleted_at` from then on: `enrol/2`
  refuses to have it made, and the agent hears it with every report's answer and keeps it too. A machine paired again
  learns it from its agent, or from the row of its earlier pairing, on the same hardware. A VM of any other name can be
  added to it.
  """

  require Logger

  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{CommandStream, Deploy, Entity, Environment, EnvironmentMove, Host, HostContents}
  alias SymphonyElixir.Infrastructure.{HostVmRemoval, HostVmReplace, HostVmReports, HostVmSettings}
  alias SymphonyElixir.Infrastructure.{Move, OperatorSession, Secret}
  alias SymphonyElixir.Infrastructure.{Store, TicketVmSettings, VmCheck, VmLimits, VmSetUp, VmUsage}
  alias SymphonyElixir.RemoteRuns.{Placement, Places, Report, SandboxRemoval, UnclosedPasses}
  alias SymphonyElixir.{RunStore, TicketEvents}

  # The first VM's name on the machine and its host's name in Symphony.
  @first_name HostVmReports.first_name()
  @mac_arch "darwin-arm64"
  # How long a restarted VM has to shut down by itself (the agent gives it 180 s), boot and report before it is
  # recreated.
  @boot_seconds 480
  # A machine's agent reports every 30 seconds: past this, reports were missed.
  @heard_gap_seconds 90
  # How long a VM that never reported has for its first boot: cloud-init installs Docker and the agent.
  @first_boot_seconds 900
  # How long the token of a new VM is valid: the VM enrols with it once it is set up, which may take over an hour.
  @token_seconds 3 * 3_600
  # How long a machine has to say how a vm.reconfigure went (stop, set, grow the disk, start) before
  # the change is recorded failed, so recovery and later changes go on.
  @settings_deadline_seconds 900
  @size_fields ~w(cpu_cores memory_gb disk_gb)
  # The steps a machine's agent takes for a VM and has not said it took: a later one takes their place.
  @steps ~w(create restart recreate stop start delete)
  # What the machine's agent takes for a VM's name: it is a folder's and the hypervisor's too.
  @vm_name ~r/\A[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?\z/
  # The fixed addresses of a Windows machine's VMs on its own switch: the first one's is .10.
  @address_prefix "192.168.231."
  @added_address_ends 11..254

  @type step :: :restart | :recreate
  @type decision :: :none | step()

  @doc "The host VMs of machine `machine_id`, the oldest first. Inside a transaction, as `decide/3`'s callers are."
  @spec children(String.t()) :: [Entity.record()]
  def children(machine_id) when is_binary(machine_id), do: Store.where(Host, :machine_id, machine_id)

  @doc "The first host VM of machine `machine_id`, the one an agent from before several VMs knows, or nil."
  @spec first_host_vm(String.t()) :: Entity.record() | nil
  def first_host_vm(machine_id) when is_binary(machine_id), do: Store.read(fn -> first_child(machine_id) end)

  defp first_child(machine_id), do: machine_id |> children() |> Enum.find(&first?/1)

  defp first?(host), do: vm_name(host) == @first_name

  # Symphony sends an agent nothing for a VM it does not know: it would do it to the one it has.
  defp known_to_agent?(machine, host), do: first?(host) or HostVmReports.tells_vms_apart?(machine)

  @doc """
  The host VM of machine `machine_id`, made the first time, with the cloud-init user-data its new
  disk boots with to enrol as that host, or for a Mac's VM (`opts`' `platform` `macos`) the script
  that provisions it (`SymphonyElixir.Infrastructure.mint_enrolment_token/2`, `opts` as there).

  It is also Symphony's yes to erase the VM the machine has now, asked by its agent right before it does,
  with `opts`' `making`:

  - `create`: the machine has no such VM and no disk of one: always yes;
  - `replace`: it has one whose making never ended: yes when nothing lives on it, or when it is what is left
    of the VM a step that was allowed (`allowed_at`) began to erase;
  - `recreate`, with the `step_id` its command carried: yes when that is the host's current step, and the
    VM holds nothing or what the person confirmed;
  - nil, an agent from before the question: yes when either of the last two would be.

  `opts`' `host_id` or `name` says which VM of the machine it is about. One that names none is about the machine's only
  VM, and is refused when there are several (`:name_the_vm`), as is one for a VM Symphony has no record of.

  Any other ask is refused with why the VM is kept (`{:keep_host_vm, sentence}`).

  The answer is in two parts: `set_up`, what any VM of the platform has (`SymphonyElixir.Infrastructure.VmSetUp`), and
  `user_data`, which makes the VM this host's. An agent that knows only the second makes the VM from it alone.

  A recreated host stays the same host, with a new token. A Mac's VM's SSH access is then the one its
  agent reports once it enrolled with this token, or any agent of the host's that started after the
  token was minted: the old VM's agent may report until it is replaced, and restarts when it is not.
  """
  @spec enrol(String.t(), keyword()) :: {:ok, %{host: Entity.record(), user_data: String.t(), set_up: String.t()}} | {:error, term()}
  def enrol(machine_id, opts) when is_binary(machine_id) do
    {making, opts} = Keyword.pop(opts, :making)
    {step_id, opts} = Keyword.pop(opts, :step_id)
    {asked_vm, opts} = Keyword.split(opts, [:host_id, :name])

    with {:ok, {host, lost_run_ids}, _events} <- Store.write(fn -> allow_making(machine_id, asked_vm, making, step_id, DateTime.utc_now()) end),
         :ok = Enum.each(lost_run_ids, &end_lost_run(&1, host)),
         {:ok, %{user_data: user_data, secret_id: token_id} = minted} <- Infrastructure.mint_enrolment_token(host.id, [{:valid_seconds, @token_seconds} | opts]),
         made = %{"token_id" => token_id, "step_id" => step_id},
         {:ok, host, _events} <- Store.write(fn -> record_making(host.id, making, made, DateTime.utc_now()) end),
         {:ok, host} <- await_operator_access(host, Keyword.get(opts, :platform), token_id) do
      {:ok, %{host: host, user_data: user_data, set_up: VmSetUp.script(opts[:platform], minted)}}
    end
  end

  defp allow_making(machine_id, asked_vm, making, step_id, now) do
    with {:ok, host, added} <- find_or_add_child(machine_id, asked_vm, now) do
      case kept_for(host, making, step_id, now) do
        nil -> allowed(host, making, added, now)
        sentence -> {:error, {:keep_host_vm, sentence}}
      end
    end
  end

  # Why the machine's VM is kept; nil when it may be erased, or there is none.
  defp kept_for(%{recovery: %{"step" => "delete"}} = host, _making, _step_id, _now), do: "#{host.name} is being deleted: it is not made again."
  defp kept_for(_host, "create", _step_id, _now), do: nil

  # What a person confirmed is judged as of then. Symphony's own step has no one who saw it: as of now.
  defp kept_for(%{recovery: %{"step" => "recreate", "id" => step_id} = recovery} = host, making, asked, now)
       when making == nil or (making == "recreate" and asked == step_id) do
    erasure = erasure_at(host, if(recovery["by"] == "symphony", do: now, else: parse(recovery["at"])), now)

    if erasure.holds != "nothing" and erasure.digest != recovery["confirmed"],
      do: "The host VM is kept: what is on it is not what the recreate was asked for. " <> HostContents.text(erasure)
  end

  defp kept_for(_host, "recreate", _step_id, _now), do: "The host VM is kept: Symphony no longer asks for this recreate."

  defp kept_for(host, _replace_or_not_said, _step_id, now) do
    erasure = erasure_at(host, now, now)
    if erasure.holds != "nothing" and not half_erased?(host, erasure), do: "The host VM is kept. " <> HostContents.text(erasure)
  end

  # The host's step was allowed to erase the VM and has not ended: what is there is what it left, unless the VM
  # has reported since with anything else than was confirmed.
  defp half_erased?(%{recovery: %{"step" => "recreate", "allowed_at" => allowed_at} = recovery} = host, erasure) do
    reported_at = Map.get(host, :last_reported_at)
    reported_at == nil or compare(reported_at, allowed_at) == :lt or erasure.digest == recovery["confirmed"]
  end

  defp half_erased?(_host, _erasure), do: false

  defp allowed(host, "create", added, _now), do: {:ok, {host, []}, added}

  defp allowed(host, _erasing, added, now) do
    lost_run_ids = run_ids_on(host.id)
    recovery = with %{"step" => "recreate"} = recovery <- Map.get(host, :recovery), do: Map.put(recovery, "allowed_at", DateTime.to_iso8601(now))
    {:ok, host} = Store.update(Host, host.id, %{recovery: recovery}, now)
    payload = %{host_id: host.id, machine_id: host.machine_id, lost_run_ids: lost_run_ids}
    {:ok, {host, lost_run_ids}, added ++ [event("infrastructure.host_vm_erase_allowed", payload, now)]}
  end

  # A recreate's old VM is there until the machine says the recreate was carried out (`record_made/3`); for
  # any other making nothing that could hold something is left now.
  defp record_making(host_id, making, made, now) do
    host = Store.get(Host, host_id)
    changes = if making in ["create", "replace"], do: made_now(host, made, now), else: %{vm_making: made}
    {:ok, host} = Store.update(Host, host_id, changes, now)
    {:ok, host, []}
  end

  # What the VM that is gone held is not what the new one does.
  defp made_now(host, %{"token_id" => token_id}, now) do
    made = %{"token_id" => token_id, "at" => DateTime.to_iso8601(now)}
    %{vm_making: nil, vm_made: made, last_report: without_contents(Map.get(host, :last_report))}
  end

  defp without_contents(last_report), do: last_report && Map.delete(last_report, "contents")

  defp find_or_add_child(machine_id, asked_vm, now) do
    case Store.get(Host, machine_id) do
      nil -> {:error, {:unknown_host, machine_id}}
      %{kind: "machine"} = machine -> asked_child(machine, children(machine_id), asked_vm[:host_id], asked_vm[:name], now)
      _host -> {:error, :not_a_machine}
    end
  end

  # Only a machine's first VM gets its record here, when its agent asks to make it.
  defp asked_child(_machine, children, host_id, _name, _now) when is_binary(host_id) do
    case Enum.find(children, &(&1.id == host_id)) do
      nil -> {:error, {:unknown_host, host_id}}
      host -> {:ok, host, []}
    end
  end

  defp asked_child(machine, children, nil, name, now) do
    case name && Enum.find(children, &(vm_name(&1) == name)) do
      nil when name in [nil, @first_name] -> asked_first(machine, children, name, now)
      nil -> {:error, :name_the_vm}
      host -> {:ok, host, []}
    end
  end

  defp asked_first(machine, children, name, now) do
    cond do
      first_vm_deleted?(machine) and first_child(machine.id) == nil -> {:error, {:keep_host_vm, first_vm_stays_deleted(machine)}}
      children == [] -> add_child(machine, now)
      name == nil and match?([_only], children) and first?(hd(children)) -> {:ok, hd(children), []}
      true -> {:error, :name_the_vm}
    end
  end

  # What the machine's own agent reads when it asks to make the first VM again, and a person who changes its size.
  defp first_vm_stays_deleted(machine), do: "The first VM of #{machine.name} was deleted, and is not made again: add a VM instead."

  @doc "Whether a person deleted the first VM of `machine`, so no one makes it again."
  @spec first_vm_deleted?(map()) :: boolean()
  def first_vm_deleted?(machine), do: Map.get(machine, :first_vm_deleted_at) != nil

  # The SSH access a Mac's old VM reported is not the one this script makes, nor is any its agent
  # still reports. Read again here: a report may have come since.
  defp await_operator_access(%{id: host_id}, "macos", token_id) do
    written =
      Store.write(fn ->
        last_report = OperatorSession.forget_access(Map.get(Store.get(Host, host_id), :last_report))
        # When it was minted, not now: of two requests at once, the older may be written last, after the
        # newer one's agent enrolled.
        %{created_at: minted_at} = Store.get(Secret, token_id)
        awaited = %{operator_access_token_id: token_id, operator_access_minted_at: minted_at, last_report: last_report}
        {:ok, host} = Store.update(Host, host_id, awaited, DateTime.utc_now())
        {:ok, host, []}
      end)

    with {:ok, host, _events} <- written, do: {:ok, host}
  end

  defp await_operator_access(host, _platform, _token_id), do: {:ok, host}

  # The machine's first VM: its size is the one chosen on the machine before there was a VM.
  defp add_child(machine, now) do
    fields = %{name: @first_name, kind: "host", machine_id: machine.id, provider_account_id: machine.provider_account_id, created_by: "symphony", ingress_mode: "tunnel"}
    host = Entity.new(Host, Map.merge(fields, first_vm_fields(machine)), now)
    :ok = Store.insert(Host, host)
    {:ok, host, [event("infrastructure.host_vm_added", %{host_id: host.id, machine_id: machine.id, name: host.name}, now)]}
  end

  @doc """
  What the row of `machine`'s first VM holds of what the machine's keeps for it: its name there, its size and a
  change of it on its way.
  """
  @spec first_vm_fields(Entity.record()) :: map()
  def first_vm_fields(machine),
    do: %{vm_name: @first_name, vm_size: Map.get(machine, :vm_settings), vm_size_change: Map.get(machine, :vm_settings_change)}

  @doc """
  What Symphony does for `host` (a host VM) of `machine` at `now`: `:restart`, `:recreate` or
  `:none` (see the moduledoc); nothing while the machine applies the VM's size, for a VM a person stopped, and
  for one its machine's agent does not know or is making.
  """
  @spec decide(map(), map(), DateTime.t()) :: decision()
  def decide(machine, host, %DateTime{} = now) do
    cond do
      left_alone?(machine, host) -> :none
      not reporting?(machine, now) or foreign(machine, host) != nil -> :none
      at_work_on?(machine, host) -> :none
      not silent?(host, machine, now) -> :none
      true -> next_step(Map.get(host, :recovery), machine, now)
    end
  end

  # Being deleted or gone, never made, stopped by a person, or one the machine's agent does not know.
  defp left_alone?(machine, host) do
    being_deleted?(host) or deleted_there?(machine, host) or unmade?(host) or Map.get(host, :stopped_by) != nil or
      not known_to_agent?(machine, host)
  end

  @doc "Whether a person asked to delete the host VM `host`: from then until its row goes, a deletion that failed too."
  @spec being_deleted?(map()) :: boolean()
  def being_deleted?(host), do: match?(%{"step" => "delete"}, Map.get(host, :recovery))

  # The machine deleted the VM and says so: it keeps that, whatever becomes of Symphony's record.
  defp deleted_there?(machine, host), do: (HostVmReports.of_host(machine, host) || %{})["deleted"] == true

  # The machine applies the VM's size, or makes the VM.
  defp at_work_on?(machine, host), do: sent_unsettled?(Map.get(host, :vm_size_change)) or being_made?(machine, host)

  defp being_made?(machine, host), do: (HostVmReports.of_host(machine, host) || %{})["making"] == true

  defp next_step(nil, _machine, _now), do: :restart
  # Made, and silent for a first boot since.
  defp next_step(%{"step" => "create"}, _machine, _now), do: :restart
  defp next_step(%{"kept" => _why}, _machine, _now), do: :none
  # What failed a start or a restart fails the recreate the same way (a Mac's two-VM limit, its disk), and the
  # recreate erases the VM's sandboxes.
  defp next_step(%{"step" => step, "failed" => _error}, _machine, _now) when step in ["restart", "start"], do: :none

  # A VM a person started has as long to boot as a restarted one.
  defp next_step(%{"step" => step, "at" => at}, machine, now) when step in ["restart", "start"],
    do: if(seconds_since(heard_from(at, machine), now) >= @boot_seconds, do: :recreate, else: :none)

  defp next_step(_recreate, _machine, _now), do: :none

  @doc """
  What `host`'s report at `now` changes of how long it has been heard, for a machine (`heard_since`): a machine
  whose last report is more than #{@heard_gap_seconds} s old was not heard meanwhile, because Symphony was away (an update, its
  Mac asleep) or the machine was. Its host VM could not be heard either, so the VM's silence counts from now.
  """
  @spec heard(map(), DateTime.t()) :: map()
  def heard(%{kind: "machine"} = machine, now) do
    last = Map.get(machine, :last_reported_at)
    heard? = Map.get(machine, :heard_since) != nil and last != nil and seconds_since(last, now) <= @heard_gap_seconds
    if heard?, do: %{}, else: %{heard_since: DateTime.to_iso8601(now)}
  end

  def heard(_host, _now), do: %{}

  # `at`, or when the machine began to be heard if that is later.
  defp heard_from(at, machine) do
    heard_since = Map.get(machine, :heard_since)
    if heard_since != nil and compare(heard_since, at) == :gt, do: heard_since, else: at
  end

  # Sent, the machine stops the VM to apply it: its silence then is no reason to recover it.
  defp sent_unsettled?(%{"sent_at" => _at} = change), do: not is_map_key(change, "failed")
  defp sent_unsettled?(_change), do: false

  @doc """
  The status a person reads for `host` (its `machine` for a host VM, nil otherwise): "Deleting VM" or "Delete failed" for
  a VM a person deletes; "Stopping host", then
  "Stopped by " and who, for a VM a person stopped; "Machine offline" for a silent machine, and for a silent host VM of one, or
  "Agent not reporting" for both while one of the machine's VMs (`reporting_vms`, their names) reports (`silence/4`); "Silent after restart" for a host VM
  kept because more than runs lives on it; "Restart failed" or "Recreate
  failed" when the machine's agent could not carry out the step; "Restarting host" or "Recreating
  host" while a recovery step waits; "Desktop held: " and what holds it, while the app of a QA pass that
  ended still runs on a host that reports; "Checking VM" or "Check failed: " and which, before a new VM takes work;
  "Takes no macOS job: " and why (`no_macos_job_prefix/0`) for a Mac that reports and can make no job VM; nil otherwise (its heartbeat says the rest).
  """
  @spec status(map(), map() | nil, DateTime.t(), [String.t()]) :: String.t() | nil
  def status(host, machine, now, reporting_vms \\ []) do
    case silence(host, machine, now, reporting_vms) do
      %{"state" => "agent_not_reporting"} -> "Agent not reporting"
      %{"state" => "machine_offline"} -> "Machine offline"
      nil -> heard_status(host, machine, now)
    end
  end

  @doc """
  What is silent of `host` (its `machine` for a host VM, nil otherwise), as its status says it in words: `state`
  `machine_offline`, or `agent_not_reporting` while VMs of the machine report (`reporting_vms`, which a machine's own names).
  Nil for a host that is heard, one whose machine is, and a VM that is stopped or being deleted: its silence is no news.
  """
  @spec silence(map(), map() | nil, DateTime.t(), [String.t()]) :: %{String.t() => String.t() | [String.t()]} | nil
  def silence(%{kind: "machine"} = machine, _machine, now, reporting_vms),
    do: if(not reporting?(machine, now), do: silence_of(reporting_vms, reporting_vms))

  def silence(%{recovery: %{"step" => "delete"}}, _machine, _now, _reporting_vms), do: nil
  def silence(%{stopped_by: %{"by" => _by}}, _machine, _now, _reporting_vms), do: nil

  def silence(host, %{} = machine, now, reporting_vms),
    do: if(not reporting?(machine, now) and not reporting?(host, now), do: silence_of(reporting_vms, []))

  def silence(_host, nil, _now, _reporting_vms), do: nil

  defp silence_of([], _named), do: %{"state" => "machine_offline", "reporting_vms" => []}
  defp silence_of(_reporting_vms, named), do: %{"state" => "agent_not_reporting", "reporting_vms" => named}

  @doc "The names of the VMs of the machine `machine_id` that report at `now`, by name. Runs inside a transaction."
  @spec reporting_vms(String.t(), DateTime.t()) :: [String.t()]
  def reporting_vms(machine_id, now) when is_binary(machine_id),
    do: Enum.sort(for(vm <- children(machine_id), reporting?(vm, now), do: vm.name))

  defp heard_status(%{kind: "machine"} = machine, _machine, _now), do: no_macos_job_status(machine)
  defp heard_status(%{recovery: %{"step" => "delete"} = recovery}, _machine, _now), do: if(is_map_key(recovery, "failed"), do: "Delete failed", else: "Deleting VM")
  defp heard_status(%{stopped_by: %{"by" => by}} = host, _machine, _now), do: stop_status(Map.get(host, :recovery)) || "Stopped by #{by}"

  defp heard_status(host, %{}, now) do
    HostVmReplace.status(host) || recovery_status(Map.get(host, :recovery)) || settings_status(Map.get(host, :vm_size_change), host) || check_status(host, now) || desktop_status(host, now)
  end

  defp heard_status(host, nil, now), do: desktop_status(host, now)

  defp stop_status(%{"step" => "stop", "failed" => _error}), do: "Stop failed"
  defp stop_status(%{"step" => "stop", "done" => _at}), do: nil
  defp stop_status(_recovery), do: "Stopping host"

  defp recovery_status(%{"kept" => _contents}), do: "Silent after restart"
  defp recovery_status(%{"step" => "create", "failed" => _error}), do: "Making failed"
  defp recovery_status(%{"step" => "create"}), do: "Making VM"
  defp recovery_status(%{"step" => "start", "failed" => _error}), do: "Start failed"
  defp recovery_status(%{"step" => "start"}), do: "Starting host"
  defp recovery_status(%{"step" => "restart", "failed" => _error}), do: "Restart failed"
  defp recovery_status(%{"step" => "recreate", "failed" => _error}), do: "Recreate failed"
  defp recovery_status(%{"step" => "restart"}), do: "Restarting host"
  defp recovery_status(%{"step" => "recreate"}), do: "Recreating host"
  defp recovery_status(_recovery), do: nil

  # What a silent host last said of its checks is not told as current either.
  defp check_status(host, now), do: if(reporting?(host, now), do: VmCheck.status(host))

  # What a silent host last said of its desktop is not told as current.
  defp desktop_status(host, now) do
    with true <- reporting?(host, now),
         held_by when is_binary(held_by) <- UnclosedPasses.held_by(Map.get(host, :last_report)) do
      "Desktop held: " <> held_by
    else
      _silent_or_free -> nil
    end
  end

  # The VM's settings change: waiting for its runs, applied, or failed.
  defp settings_status(%{"failed" => _reason}, _host), do: "Settings failed"
  defp settings_status(%{"sent_at" => _at}, _host), do: "Applying settings"

  defp settings_status(%{"wanted" => _wanted}, host) do
    case runs_and_jobs_on(host.id) do
      {:ok, 1} -> "Applying settings · waiting for 1 run"
      {:ok, runs} when runs > 1 -> "Applying settings · waiting for #{runs} runs"
      # None, or runners that can't be read: the change waits for them all the same (`mark_sent/2`).
      _none_or_unread -> "Applying settings"
    end
  end

  defp settings_status(_change, _host), do: nil

  @doc """
  The status of `host` (`status/3`), its machine read from the store. A Mac's VM with nothing else to say that takes no
  work (`no_work_status/0`) says that.
  """
  @spec status(map()) :: String.t() | nil
  def status(host) do
    now = DateTime.utc_now()
    holds_a_job_vms_place? = Map.get(host, :machine_id) != nil and Store.read(fn -> holds_a_job_vms_place?(host) end)
    {machine, reporting_vms} = read_machine(host, now)

    status(host, machine, now, reporting_vms) || if(holds_a_job_vms_place?, do: no_work_status())
  end

  @doc "What is silent of `host` (`silence/4`), its machine and that machine's VMs read from the store."
  @spec silence(map()) :: %{String.t() => String.t() | [String.t()]} | nil
  def silence(host) do
    now = DateTime.utc_now()
    {machine, reporting_vms} = read_machine(host, now)
    silence(host, machine, now, reporting_vms)
  end

  # The machine of a host VM, and the names of the VMs that report of its machine, or of `host` when it is one.
  defp read_machine(%{kind: "machine", id: id}, now), do: {nil, Store.read(fn -> reporting_vms(id, now) end)}
  defp read_machine(%{machine_id: id}, now) when is_binary(id), do: Store.read(fn -> {Store.get(Host, id), reporting_vms(id, now)} end)
  defp read_machine(_host, _now), do: {nil, []}

  @doc """
  What the row of a Mac's VM says while its limits have it take no work (`places` 0: a person's choice, or what
  `SymphonyElixir.Infrastructure.VmLimitsMigration` left a VM that took GitHub jobs alone), nothing is deployed to it, and
  another VM of its Mac runs beside it: macOS runs two macOS VMs at once, so while both run the Mac can make no job VM for
  GitHub's macOS jobs (`SymphonyElixir.Infrastructure.JobVmSettings`). The words before the colon are the status, the
  rest what a person does about it: a stopped VM holds none of the two places.
  """
  @spec no_work_status() :: String.t()
  def no_work_status, do: "Takes no work: Stop it so this Mac can make a job VM."

  # Inside a transaction. A VM a person stopped holds none of the two places once its machine stopped it: while its row
  # still says "Stopping host", or "Stop failed", it runs.
  defp holds_a_job_vms_place?(host) do
    match?(%VmLimits{places: 0}, VmLimits.read(host)) and system_of(host) == :macos and Store.where(Environment, :host_id, host.id) == [] and
      Enum.any?(siblings(host), &(not stopped?(&1)))
  end

  defp stopped?(%{stopped_by: %{}} = host), do: stop_status(Map.get(host, :recovery)) == nil
  defp stopped?(_running), do: false

  @doc """
  What the status of a Mac that takes none of GitHub's macOS jobs starts with; why follows, in the words of the Mac's own
  agent in its last report (`github_runner.problem`): "This Mac already runs two macOS VMs.", for one. Only a Mac that
  reports says it, and not while its network fence is the reason (`job_vm_fence` fetching, failed or waiting to be
  installed), which the Mac's row says by itself.
  """
  @spec no_macos_job_prefix() :: String.t()
  def no_macos_job_prefix, do: "Takes no macOS job: "

  defp no_macos_job_status(%{agent_arch: @mac_arch, last_report: %{"github_runner" => %{"ready" => false, "problem" => problem}} = report}) do
    if fence_says_why?(report["job_vm_fence"]), do: nil, else: no_macos_job_prefix() <> problem
  end

  defp no_macos_job_status(_ready_or_no_mac), do: nil

  defp fence_says_why?(%{"state" => state}), do: state in ~w(fetching failed ready_to_install)
  defp fence_says_why?(_installed_or_none), do: false

  @doc """
  What machine `machine_id` reads of its first host VM: its id and name on the machine, when it last reported, its status,
  the run slots it holds and what a recreate of it erases (`erasure/1`). Nil before the machine has a
  host VM.
  """
  @spec summary(String.t()) :: map() | nil
  def summary(machine_id) when is_binary(machine_id) do
    with %{} = host <- first_host_vm(machine_id), do: host_summary(host)
  end

  defp host_summary(host) do
    %{
      host_id: host.id,
      name: vm_name(host),
      last_reported_at: host.last_reported_at,
      status: status(host),
      slots_used: get_in(host, [:last_report, "capacity", "slots_used"]),
      recreate: erasure(host)
    }
  end

  @doc """
  What the agent of machine `machine_id` reads of every VM it holds, with each report: `summary/1`'s of each, with its
  fixed `address` (nil for the first one's and a Mac's), its `vm_settings` (`settings_view/1`) and whether it is being
  deleted (`deleting`), so that its agent neither keeps nor makes it.
  """
  @spec views(String.t()) :: [map()]
  def views(machine_id) when is_binary(machine_id) do
    for host <- Store.read(fn -> children(machine_id) end),
        do: host |> host_summary() |> Map.merge(%{address: Map.get(host, :vm_address), vm_settings: settings_view(host), deleting: being_deleted?(host)})
  end

  @doc """
  What a recreate of host VM `host` erases (`SymphonyElixir.Infrastructure.HostContents.erasure/2`), or of
  the VM a machine holds that is another pairing's; nil for any other host, which nothing recreates, and for a VM not
  made yet or being deleted.
  """
  @spec erasure(Entity.record()) :: HostContents.erasure() | nil
  def erasure(%{machine_id: machine_id} = host) when is_binary(machine_id), do: if(not unmade?(host) and not being_deleted?(host), do: Store.read(fn -> erasure_now(host) end))

  def erasure(%{kind: "machine"} = machine) do
    Store.read(fn ->
      unrecorded = %{id: nil, name: @first_name, vm_name: @first_name, machine_id: machine.id}
      if foreign(machine, unrecorded) != nil and first_child(machine.id) == nil and not first_vm_deleted?(machine), do: erasure_now(unrecorded)
    end)
  end

  def erasure(_host), do: nil

  defp erasure_now(host), do: erasure_at(host, DateTime.utc_now(), DateTime.utc_now())

  defp erasure_at(host, at, now), do: HostContents.erasure(host, contents_facts(host, at, now))

  @doc "What stopping host VM `host` takes offline (`SymphonyElixir.Infrastructure.HostContents.outage/2`); nil for any other host, and for one that is stopped, being deleted or not made yet."
  @spec outage(Entity.record()) :: HostContents.erasure() | nil
  def outage(%{machine_id: machine_id} = host) when is_binary(machine_id),
    do: if(Map.get(host, :stopped_by) == nil and not unmade?(host) and not being_deleted?(host), do: Store.read(fn -> outage_at(host, DateTime.utc_now()) end))

  def outage(_host), do: nil

  defp outage_at(host, now), do: HostContents.outage(host, contents_facts(host, now, now))

  defp contents_facts(%{machine_id: machine_id} = host, at, now) do
    machine = Store.get(Host, machine_id)

    %{
      machine_id: machine_id,
      machine: machine.name,
      new?: new?(host),
      foreign: foreign(machine, host),
      environments: Store.where(Environment, :host_id, host.id),
      sandboxes: length(run_ids_on(host.id)),
      at: at,
      now: now
    }
  end

  # No agent ever ran on the VM as it is now: its enrolment token is unused, or it never had one, and its host
  # has not reported since it was made.
  defp new?(%{vm_made: %{"token_id" => token_id, "at" => made_at}} = host) do
    reported_at = Map.get(host, :last_reported_at)
    match?(%{used_at: nil}, Store.get(Secret, token_id)) and (reported_at == nil or compare(reported_at, made_at) == :lt)
  end

  defp new?(host), do: Map.get(host, :enrolled_at) == nil and Map.get(host, :last_reported_at) == nil

  # The owner the notes of the machine's VM name, when that is neither it nor `host`; nil for its own VM.
  defp foreign(machine, host) do
    case HostVmReports.of_host(machine, host) do
      %{"state" => "Foreign"} = vm -> if Map.get(host, :id) == nil or vm["owner_host_id"] != host.id, do: {vm["owner_machine_id"], vm["owner_host_id"]}
      _own_or_none -> nil
    end
  end

  # What the size and its change are called on a VM's row, and on a machine that has no VM yet.
  defp size(%{kind: "machine"} = machine), do: Map.get(machine, :vm_settings)
  defp size(host), do: Map.get(host, :vm_size)

  defp size_change(%{kind: "machine"} = machine), do: Map.get(machine, :vm_settings_change)
  defp size_change(host), do: Map.get(host, :vm_size_change)

  # The one way a size or its change is written (`vm_size`, `vm_size_change`), in a transaction. A first VM's is
  # written on its machine too, where the version before this one keeps it.
  defp put_size(%{kind: "machine"} = machine, changes, now), do: Store.update(Host, machine.id, on_machine(changes), now)

  defp put_size(host, changes, now) do
    if first?(host), do: {:ok, _machine} = Store.update(Host, host.machine_id, on_machine(changes), now)
    Store.update(Host, host.id, changes, now)
  end

  defp on_machine(changes), do: Map.new(changes, fn {field, value} -> {%{vm_size: :vm_settings, vm_size_change: :vm_settings_change}[field], value} end)

  # The rows the size `host_id` names is kept on: a host VM's own, or for a machine its VMs', its own while it has none.
  defp sized(host_id) do
    case Store.get(Host, host_id) do
      nil -> {:error, {:unknown_host, host_id}}
      %{kind: "machine"} = machine -> {:ok, vms_or_machine(machine, children(machine.id))}
      %{machine_id: machine_id} = host when is_binary(machine_id) -> {:ok, [host]}
      _host -> {:error, :no_machine}
    end
  end

  defp vms_or_machine(machine, []), do: [machine]
  defp vms_or_machine(_machine, vms), do: vms

  # A person names a machine for its only VM: which one is meant has to be said once it has several.
  defp the_sized(host_id) do
    case sized(host_id) do
      {:ok, [one]} -> {:ok, one}
      {:ok, _several} -> {:error, :name_the_vm}
      refused -> refused
    end
  end

  defp machine_of(%{kind: "machine"} = machine), do: machine
  defp machine_of(host), do: Store.get(Host, host.machine_id)

  defp siblings(%{kind: "machine"}), do: []
  defp siblings(host), do: host.machine_id |> children() |> Enum.reject(&(&1.id == host.id))

  # What the machine of `sized` has for its VM: its own figures, the VM as it is, and what its other VMs take.
  defp size_facts(sized) do
    machine = machine_of(sized)
    # What is only asked for has no disk that can't shrink.
    made = if(unmade?(sized), do: nil, else: size(sized))
    HostVmSettings.facts(machine, made, HostVmReports.of_host(machine, vm_of(sized)), for(sibling <- siblings(sized), do: size_taken(sibling, machine)))
  end

  # What a VM takes of its machine: its size (as the machine reports it when none was ever chosen), or the larger one a
  # change on its way gives it.
  defp size_taken(host, machine) do
    wanted = if waiting?(size_change(host)), do: size_change(host)["wanted"]
    Enum.max_by([size(host) || HostVmReports.of_host(machine, host) || %{}, wanted || %{}], &(&1["memory_gb"] || 0))
  end

  defp vm_of(%{kind: "machine"}), do: %{vm_name: @first_name}
  defp vm_of(host), do: host

  @doc """
  What a person reads of the size of the VM `host` is, or of the first one a machine with none will have: the one
  it has (`current`, nil before the VM is made), the change waiting or being applied (`wanted`, nil for none), the
  change's failure (`failed`, nil for none), the values each field may take (`limits`, `min` and `max`) and what a
  new VM is offered (`suggested`). A machine that has a VM answers for its first one. Nil before the machine said
  what it has, for a host of no machine, and for a machine whose first VM was deleted.
  """
  @spec settings_view(map()) :: map() | nil
  def settings_view(host), do: Store.read(fn -> host |> sized_or_first() |> view() end)

  defp sized_or_first(%{kind: "machine"} = machine), do: first_child(machine.id) || if(first_vm_deleted?(machine), do: nil, else: machine)
  defp sized_or_first(%{machine_id: machine_id} = host) when is_binary(machine_id), do: host
  defp sized_or_first(_host), do: nil

  defp view(nil), do: nil

  defp view(sized) do
    with %{} = facts <- size_facts(sized) do
      change = size_change(sized) || %{}

      %{
        current: size(sized),
        wanted: change["wanted"],
        failed: change["failed"],
        limits: facts |> HostVmSettings.limits() |> HostVmSettings.limits_json(),
        suggested: facts |> HostVmSettings.suggest() |> HostVmSettings.to_map()
      }
    end
  end

  @doc """
  Changes the size of the host VM `host_id` names (a host VM, or a machine for its only one) to `params`, as `by`
  (`mac_app` or `machine_page`) asks, with `events` (the person's `person.action`) in the same transaction, and
  answers the row it is kept on. Before the VM is made it is its size at once, and a making that failed is asked for
  again; after, it waits as the VM's
  `vm_size_change` while the VM drains, and is sent when it has (`apply_size_when_drained/1`). A size equal to the
  VM's ends a change that waits or failed. Refused: a machine with several VMs (`:name_the_vm`), a size that does
  not fit the machine beside its other VMs (`{:invalid_settings, reasons}`), a change while another is being applied
  (`:settings_being_applied`), a VM a person stopped (`{:vm_stopped, name}`), one its machine's agent does not know
  (`{:one_vm_agent, machine_name}`), a machine that has not said what it has (`:no_machine_facts`).
  """
  @spec change_size(String.t(), map(), String.t(), DateTime.t(), [TicketEvents.Event.t()]) :: {:ok, Entity.record()} | {:error, term()}
  def change_size(host_id, params, by, %DateTime{} = now, events) when by in ["mac_app", "machine_page"] do
    with {:ok, wanted} <- read_size(params),
         {:ok, sized, _events} <- Store.write(fn -> record_change(host_id, wanted, by, now, events) end) do
      if unmade?(sized), do: carry_out(sized)
      apply_size_when_drained(sized.id)
      {:ok, Store.read(fn -> Store.get(Host, sized.id) end)}
    end
  end

  @doc """
  Changes how much work host `host_id` takes to what `params` names (`SymphonyElixir.Infrastructure.VmLimits`), the
  others as they are, with `events` in the same transaction: it holds at once. Refused: a host that takes no run, or has
  not said so yet (`:takes_no_runs`), and limits that do not fit it (`{:invalid_settings, reasons}`).
  """
  @spec change_limits(String.t(), map(), DateTime.t(), [TicketEvents.Event.t()]) :: {:ok, Entity.record()} | {:error, term()}
  def change_limits(host_id, params, %DateTime{} = now, events) when is_binary(host_id) and is_map(params) do
    with {:ok, host, _events} <- Store.write(fn -> record_limits(Store.get(Host, host_id), host_id, params, now, events) end), do: {:ok, host}
  end

  defp record_limits(nil, host_id, _params, _now, _events), do: {:error, {:unknown_host, host_id}}

  defp record_limits(host, _host_id, params, now, events) do
    with %VmLimits{} = limits <- VmLimits.of(host) || {:error, :takes_no_runs},
         {:ok, wanted} <- valid(VmLimits.change(limits, params)),
         :ok <- valid(VmLimits.check(wanted, memory_of(host), system_of(host))),
         :ok <- valid(ticket_vms_fit(host, limits, wanted)) do
      fields = VmLimits.to_map(wanted)
      {:ok, host} = Store.update(Host, host.id, %{vm_limits: fields}, now)
      {:ok, host, [event("infrastructure.host_limits_changed", Map.put(atom_keys(fields), :host_id, host.id), now) | events]}
    end
  end

  # A Mac makes a VM for each ticket: more of them at once have to leave it its memory.
  defp ticket_vms_fit(%{kind: "machine"} = machine, limits, wanted) when wanted.tickets > limits.tickets do
    case {TicketVmSettings.of(machine), TicketVmSettings.mac(machine)} do
      {%TicketVmSettings{} = settings, %{} = mac} -> TicketVmSettings.check_at_once(settings, mac, wanted.tickets)
      _not_said -> :ok
    end
  end

  defp ticket_vms_fit(_host, _limits, _wanted), do: :ok

  @doc "The memory `host` has, as a size: what it was given, else what its agent reports of it."
  @spec memory_of(map()) :: VmLimits.size()
  def memory_of(host), do: size(host) || %{"memory_gb" => get_in(host, [:last_report, "ram_gb"])}

  defp valid({:error, reasons}), do: {:error, {:invalid_settings, reasons}}
  defp valid(fits), do: fits

  defp read_size(params) do
    case HostVmSettings.new(params) do
      {:ok, size} -> {:ok, size}
      {:error, reasons} -> {:error, {:invalid_settings, reasons}}
    end
  end

  defp record_change(host_id, wanted, by, now, events) do
    with {:ok, sized} <- the_sized(host_id),
         :ok <- commandable(sized),
         %{} = facts <- size_facts(sized) || {:error, :no_machine_facts},
         current = if(unmade?(sized), do: nil, else: HostVmSettings.read(size(sized))),
         :ok <- changeable(size_change(sized), now),
         :ok <- validate(wanted, current, facts),
         :ok <- keeps_limits(sized, wanted) do
      fields = HostVmSettings.to_map(wanted)
      {:ok, sized} = put_size(sized, change(current, wanted, fields, by, now), now)
      {:ok, sized} = if unmade?(sized), do: Store.update(Host, sized.id, %{recovery: Map.delete(sized.recovery, "failed")}, now), else: {:ok, sized}
      payload = sized |> vm_payload() |> Map.put(:by, by) |> Map.merge(atom_keys(fields))
      {:ok, sized, [event("infrastructure.host_vm_settings_changed", payload, now) | events]}
    end
  end

  # What can be asked of a VM: of one nobody stopped, through an agent that knows it. A machine with no VM has nothing
  # to stop.
  defp commandable(%{kind: "machine"} = machine), do: if(first_vm_deleted?(machine), do: {:error, {:first_vm_deleted, first_vm_stays_deleted(machine)}}, else: :ok)
  defp commandable(%{recovery: %{"step" => "delete"}} = host), do: {:error, {:vm_being_deleted, host.name}}
  defp commandable(%{stopped_by: %{"by" => _by}} = host), do: {:error, {:vm_stopped, host.name}}

  defp commandable(host) do
    machine = machine_of(host)
    if known_to_agent?(machine, host), do: :ok, else: {:error, {:one_vm_agent, machine.name}}
  end

  # The machine and, once it has a record, the VM an event is about.
  defp vm_payload(%{kind: "machine"} = machine), do: %{machine_id: machine.id}
  defp vm_payload(host), do: %{machine_id: host.machine_id, host_id: host.id}

  # A change sent and not settled blocks another, until its deadline (the next report records it failed).
  defp changeable(change, now) do
    if sent_unsettled?(change) and not past_deadline?(change, now), do: {:error, :settings_being_applied}, else: :ok
  end

  defp past_deadline?(%{"sent_at" => sent_at}, now), do: seconds_since(sent_at, now) >= @settings_deadline_seconds

  defp validate(wanted, current, facts) do
    wanted |> HostVmSettings.validate(current, facts) |> valid()
  end

  # The work the VM was set to take has to fit the memory it would have.
  defp keeps_limits(sized, wanted) do
    case VmLimits.read(sized) do
      nil -> :ok
      limits -> limits |> VmLimits.check(HostVmSettings.to_map(wanted), system_of(sized)) |> valid()
    end
  end

  # The first size is the VM's at once; the VM's own size ends a change; others wait.
  defp change(nil, _wanted, fields, _by, _now), do: %{vm_size: fields, vm_size_change: nil}
  defp change(current, current, _fields, _by, _now), do: %{vm_size_change: nil}
  defp change(_current, _wanted, fields, by, now), do: %{vm_size_change: %{"wanted" => fields, "by" => by, "at" => DateTime.to_iso8601(now)}}

  @doc """
  Whether placement puts no new run on the host VM `host`: it drains for a change of its size, from the change until
  it is settled or failed, sent or not, since `vm.reconfigure` stops the VM; or a person stopped it, or deletes it.
  """
  @spec draining?(map()) :: boolean()
  def draining?(host), do: being_deleted?(host) or Map.get(host, :stopped_by) != nil or waiting?(Map.get(host, :vm_size_change)) or HostVmReplace.draining?(host)

  defp waiting?(%{"wanted" => _wanted} = change), do: not is_map_key(change, "failed")
  defp waiting?(_change), do: false

  @doc """
  Sends the change of size of the host VM `host_id` (of each VM of machine `host_id`) once it holds no run:
  `vm.reconfigure` with the wanted size on the machine's stream, the change marked sent in the same transaction, so it
  is sent once. Nothing when no change waits or a run is still on the VM.
  """
  @spec apply_size_when_drained(String.t()) :: :ok
  def apply_size_when_drained(host_id) when is_binary(host_id) do
    {:ok, sent, _events} = Store.write(fn -> {:ok, mark_sent(sized(host_id), DateTime.utc_now()), []} end)
    Enum.each(sent, &send_size/1)
  end

  defp mark_sent({:error, _no_vm}, _now), do: []

  defp mark_sent({:ok, rows}, now) do
    for sized <- rows, change = size_change(sized), waiting?(change), not is_map_key(change, "sent_at"), commandable(sized) == :ok, runs_and_jobs_on(sized.id) == {:ok, 0} do
      {:ok, sized} = put_size(sized, %{vm_size_change: Map.put(change, "sent_at", DateTime.to_iso8601(now))}, now)
      sized
    end
  end

  defp send_size(sized), do: send_command(sized, "reconfigure", atom_keys(size_change(sized)["wanted"]))

  # The one way a command goes to the machine of a VM, which it names.
  defp send_command(host, step, fields) do
    command = Map.merge(%{type: command_type(host, step), host_id: host.id, name: vm_name(host)}, fields)
    {:ok, _id} = CommandStream.send(machine_id(host), command)
    :ok
  end

  # An agent from before several VMs knows `vm.*`, and takes any as meant for the one VM it has: a command for another
  # VM has a type it refuses.
  defp command_type(%{kind: "machine"}, step), do: "vm." <> step
  defp command_type(host, step), do: if(first?(host), do: "vm." <> step, else: "named_vm." <> step)

  defp vm_name(host), do: HostVmReports.name_of(host)

  defp machine_id(%{kind: "machine", id: id}), do: id
  defp machine_id(host), do: host.machine_id

  defp atom_keys(size), do: Map.new(size, fn {field, value} -> {String.to_existing_atom(field), value} end)

  @doc """
  Sends again what machine `machine_id` was sent for its VMs and has not said it took, when its stream connects: a
  change of size, a making, a stop, a start, a deletion. The command lives in memory on both sides, so a restart of Symphony, the
  agent or the machine would lose it. The command stream keeps one of a command still waiting; the agent does nothing
  to a VM that has the size, or is stopped or runs, already. Nothing for any other host.
  """
  @spec resend_unsettled(String.t()) :: :ok
  def resend_unsettled(machine_id) when is_binary(machine_id) do
    rows =
      Store.read(fn ->
        with %{kind: "machine"} <- Store.get(Host, machine_id), {:ok, rows} <- sized(machine_id), do: rows, else: (_no_machine -> [])
      end)

    for row <- rows do
      if sent_unsettled?(size_change(row)), do: send_size(row)
      if unsettled?(row), do: carry_out(row)
    end

    :ok
  end

  defp unsettled?(%{recovery: %{"step" => "create"}} = host), do: Map.get(host, :vm_made) == nil and not is_map_key(host.recovery, "failed")
  defp unsettled?(row), do: power_unsettled?(Map.get(row, :recovery)) or awaits_machines_delete?(row)

  defp power_unsettled?(%{"step" => step} = recovery) when step in ["stop", "start"], do: not is_map_key(recovery, "failed") and not is_map_key(recovery, "done")
  defp power_unsettled?(_recovery), do: false

  # Asked, and its machine has said neither that the VM is gone nor why it could not delete it.
  defp awaits_machines_delete?(%{recovery: %{"step" => "delete"} = recovery}), do: not is_map_key(recovery, "failed") and not is_map_key(recovery, "gone_at")
  defp awaits_machines_delete?(_host), do: false

  @doc """
  Records what a machine's agent declined (an agent that does not know the command) as failed with `why`: the change
  of size of the VM it named, the old size staying, or the step it was for, when that is still the VM's. Another may
  follow.
  """
  @spec command_declined(map(), String.t()) :: :ok
  def command_declined(%{type: type, host_id: host_id} = command, why) when is_binary(why) do
    now = DateTime.utc_now()
    [_prefix, step] = String.split(type, ".")
    {:ok, _result, _events} = Store.write(fn -> {:ok, :ok, host_id |> sized() |> declined(step, command, why, now)} end)
    :ok
  end

  defp declined({:ok, [sized]}, "reconfigure", _command, why, now),
    do: if(sent_unsettled?(size_change(sized)), do: sized |> fail_size(why, now) |> elem(1), else: [])

  defp declined({:ok, [host]}, step, command, why, now),
    do: host |> record_failure(%{type: "vm." <> step, ok: false, error: why, step_id: Map.get(command, :step_id)}, now) |> elem(1)

  defp declined(_no_such_vm, _step, _command, _why, _now), do: []

  defp fail_size(sized, error, now) do
    {:ok, sized} = put_size(sized, %{vm_size_change: Map.put(size_change(sized), "failed", error)}, now)
    {sized, [event("infrastructure.host_vm_settings_failed", sized |> vm_payload() |> Map.put(:error, error), now)]}
  end

  @doc """
  After machine `machine_id` reported at `now`, with how the last command for each of its VMs ended (`entries`,
  `HostVmReports.read/2`): for each VM, records how its change of size and its step ended, then decides its recovery
  and, for a step, records it and sends it to the machine. The decisions and their records are one transaction, so two
  reports at once make one step.
  """
  @spec after_machine_report(String.t(), [HostVmReports.entry()], DateTime.t()) :: :ok
  def after_machine_report(machine_id, entries, %DateTime{} = now) when is_binary(machine_id) and is_list(entries) do
    {:ok, decided, _events} = Store.write(fn -> decide_and_record(Store.get(Host, machine_id), entries, now) end)
    Enum.each(decided, &carry_out/1)
    apply_size_when_drained(machine_id)
  end

  defp decide_and_record(machine, entries, now) do
    {_hosts, attached} = attach_known_vms(machine, now, false)
    machine = keep_first_vm_deleted(machine, now)
    :ok = take_deleted_vms(machine, now)
    {:ok, rows} = sized(machine.id)
    {decided, events} = rows |> Enum.map(&after_report_of(&1, machine, said_of(entries, vm_of(&1)), now)) |> Enum.unzip()
    {:ok, Enum.reject(decided, &is_nil/1), attached ++ Enum.concat(events)}
  end

  # A machine paired again is a new row: that its first VM was deleted is what its agent kept of it, or the row of an
  # earlier pairing on the same hardware.
  defp keep_first_vm_deleted(machine, now) do
    if not first_vm_deleted?(machine) and first_child(machine.id) == nil and (HostVmReports.first_vm_deleted?(machine) or deleted_before_pairing?(machine)) do
      {:ok, machine} = Store.update(Host, machine.id, first_vm_deleted(now), now)
      machine
    else
      machine
    end
  end

  defp deleted_before_pairing?(machine), do: Enum.any?(Store.all(Host), &(&1.id != machine.id and first_vm_deleted?(&1) and same_hardware?(&1, machine)))

  @doc """
  What a machine's row holds from when its first VM was deleted: when, and no size for it, so that an agent from before
  deletions, which hears its settings alone, has none to make it with.
  """
  @spec first_vm_deleted(DateTime.t()) :: map()
  def first_vm_deleted(now), do: %{first_vm_deleted_at: DateTime.to_iso8601(now), vm_settings: nil, vm_settings_change: nil}

  # A VM deleted while its machine was paired again: the new pairing's agent says it is gone, of a row of the old one.
  defp take_deleted_vms(machine, now) do
    for %{"deleted" => true, "host_id" => host_id} <- HostVmReports.vms(machine),
        %{machine_id: previous_id} = host when previous_id != machine.id <- [Store.get(Host, host_id)],
        being_deleted?(host),
        %{} = previous <- [Store.get(Host, previous_id)],
        same_hardware?(previous, machine),
        do: {:ok, _host} = Store.update(Host, host_id, %{machine_id: machine.id}, now)

    :ok
  end

  # A first boot is counted from the last report that said the VM was still being made.
  defp record_being_made(host, machine, now) do
    if being_made?(machine, host) do
      {:ok, host} = Store.update(Host, host.id, %{vm_making_at: DateTime.to_iso8601(now)}, now)
      host
    else
      host
    end
  end

  defp said_of(entries, host), do: {HostVmReports.earlier_failures_for(entries, host), HostVmReports.command_for(entries, host)}

  # A machine with no VM yet has a size to settle and nothing to recover. The failures a later command came after are
  # each recorded for their own change or step first; only the last command says whether a stop was taken or overtaken.
  defp after_report_of(sized, machine, {earlier_failures, command}, now) do
    {sized, failed} = Enum.reduce(earlier_failures, {sized, []}, &record_earlier_failure(&1, &2, machine, now))
    {sized, settled} = settle_size(sized, machine, command, now)
    if sized.id == machine.id, do: {nil, failed ++ settled}, else: recover_after_report(sized, machine, command, now, failed ++ settled)
  end

  defp record_earlier_failure(failure, {sized, events}, machine, now) do
    {sized, settled} = if failure.type == "vm.reconfigure", do: settle_size(sized, machine, failure, now), else: {sized, []}
    {sized, failed} = if sized.id == machine.id, do: {sized, []}, else: record_failure(sized, failure, now)
    {sized, events ++ settled ++ failed}
  end

  # Nothing but the machine's word on the deletion is taken of a VM a person deletes.
  defp recover_after_report(%{recovery: %{"step" => "delete"}} = host, machine, command, now, settled) do
    {host, events} = host |> record_gone(machine, command, now) |> record_failure(command, now)
    told? = (HostVmReports.of_host(machine, host) || %{})["deleting"] == true
    {if((awaits_machines_delete?(host) and not told?) or gone?(host), do: host), settled ++ events}
  end

  defp recover_after_report(host, machine, command, now, settled) do
    host = host |> record_being_made(machine, now) |> record_made(command, now) |> record_stopped(machine, command, now)
    {host, failed} = record_failure(host, command, now)
    {:ok, decided, events} = record_decision(host, decide(machine, host, now), now)
    {decided || stop_overtaken(host, machine, command), settled ++ failed ++ events}
  end

  # Said by how the command of this step ended, or by the machine's own record of the VM: never by a report without it.
  defp record_gone(%{recovery: %{"id" => id} = recovery} = host, machine, command, now) when not is_map_key(recovery, "gone_at") do
    if match?(%{type: "vm.delete", ok: true, step_id: ^id}, command) or deleted_there?(machine, host) do
      {:ok, host} = Store.update(Host, host.id, %{recovery: recovery |> Map.delete("failed") |> Map.put("gone_at", DateTime.to_iso8601(now))}, now)
      host
    else
      host
    end
  end

  defp record_gone(host, _machine, _command, _now), do: host

  # The machine deleted it, and what Symphony keeps of it is still to be taken away.
  defp gone?(%{recovery: %{"step" => "delete", "gone_at" => _at} = recovery}), do: not is_map_key(recovery, "failed")
  defp gone?(_host), do: false

  # A start the machine ran after the stop that took its place left the VM running: the machine's agent says how its
  # last command ended only, so the stop's own outcome is lost. The stop is sent again; a VM stopped already ignores it.
  defp stop_overtaken(%{recovery: %{"step" => "stop", "id" => id} = recovery} = host, machine, %{type: "vm.start", step_id: step_id})
       when step_id != id and not is_map_key(recovery, "done") and not is_map_key(recovery, "failed") do
    if match?(%{"state" => "Running"}, HostVmReports.of_host(machine, host)), do: host
  end

  defp stop_overtaken(_host, _machine, _command), do: nil

  # How a vm.reconfigure that was sent ended: its size is the VM's, or it failed and the old
  # one stays, with the reason. Said by the command's outcome; else by the VM's cores, memory and disk
  # the machine reports, equal to the wanted ones; else, past the deadline, failed.
  defp settle_size(sized, machine, command, now) do
    change = size_change(sized)

    cond do
      not sent_unsettled?(change) -> {sized, []}
      match?(%{type: "vm.reconfigure", ok: true}, command) -> applied_size(sized, change["wanted"], now)
      match?(%{type: "vm.reconfigure", ok: false}, command) -> fail_size(sized, command.error, now)
      reported_size(machine, sized) == change["wanted"] -> applied_size(sized, change["wanted"], now)
      past_deadline?(change, now) -> fail_size(sized, "The machine never said how it went.", now)
      true -> {sized, []}
    end
  end

  defp applied_size(sized, wanted, now) do
    {:ok, sized} = put_size(sized, %{vm_size: wanted, vm_size_change: nil}, now)
    {sized, [event("infrastructure.host_vm_settings_applied", Map.merge(vm_payload(sized), atom_keys(wanted)), now)]}
  end

  # The VM's cores, memory and disk as the machine's last report says them; nil when it said none.
  defp reported_size(machine, sized) do
    reported = Map.take(HostVmReports.of_host(machine, vm_of(sized)) || %{}, @size_fields)
    if map_size(reported) == length(@size_fields), do: reported
  end

  @doc """
  Gives machine `machine_id` the hosts of the VMs it holds, which an earlier pairing made, as a person says they
  are, and answers the first: for a machine that can't show it is the same hardware, which Symphony attaches by itself. `events` go in
  the same transaction. `:no_vm_to_attach` when the machine holds no such VM, Symphony doesn't know its
  host, its old machine still reports, or this one has a host VM that ran.
  """
  @spec attach(String.t(), DateTime.t(), [TicketEvents.Event.t()]) :: {:ok, Entity.record()} | {:error, term()}
  def attach(machine_id, %DateTime{} = now, events) when is_binary(machine_id) do
    write = fn ->
      case Store.get(Host, machine_id) do
        nil -> {:error, {:unknown_host, machine_id}}
        machine -> machine |> attach_known_vms(now, true) |> attached(events)
      end
    end

    with {:ok, host, _events} <- Store.write(write), do: {:ok, host}
  end

  defp attached({[], []}, _events), do: {:error, :no_vm_to_attach}
  defp attached({[host | _others], attached}, events), do: {:ok, host, attached ++ events}

  # The VMs of the machine's earlier pairing whose hosts Symphony knows.
  defp attach_known_vms(machine, now, said?) do
    {hosts, events} = for(%{"state" => "Foreign"} = vm <- HostVmReports.vms(machine), do: attach_known_vm(machine, vm, now, said?)) |> Enum.unzip()
    {Enum.reject(hosts, &is_nil/1), Enum.concat(events)}
  end

  # The host of `vm` is this machine's from now on, with its size, when its old machine is gone and this one has no VM
  # of that name that ever ran. The VM's notes are what the machine says: it has to be the same hardware, or a person
  # says so (`said?`).
  defp attach_known_vm(machine, vm, now, said?) do
    mine = machine.id |> children() |> Enum.find(&(vm_name(&1) == vm["name"]))

    with %{"owner_machine_id" => previous_id, "owner_host_id" => host_id} <- vm,
         %{machine_id: ^previous_id} = host <- Store.get(Host, host_id),
         true <- vm_name(host) == vm["name"],
         %{} = previous <- Store.get(Host, previous_id),
         true <- previous.provider_account_id == machine.provider_account_id and not reporting?(previous, now),
         true <- said? or same_hardware?(previous, machine),
         true <- mine == nil or new?(mine) do
      if mine, do: :ok = VmUsage.host_deleted(mine.id)
      if mine, do: :ok = Store.delete(Host, mine.id)
      # One a person stopped stays stopped, and one they delete is deleted.
      recovery = if Map.get(host, :stopped_by) || being_deleted?(host), do: host.recovery
      {:ok, host} = Store.update(Host, host.id, %{machine_id: machine.id, recovery: recovery}, now)
      {:ok, host} = put_size(host, %{vm_size: size(host) || Map.get(previous, :vm_settings), vm_size_change: nil}, now)
      attached = %{host_id: host.id, machine_id: machine.id, previous_machine_id: previous_id, name: host.name}
      {host, [event("infrastructure.host_vm_attached", attached, now)]}
    else
      _not_known -> {nil, []}
    end
  end

  defp same_hardware?(previous, machine), do: Map.get(machine, :hardware_id) != nil and Map.get(previous, :hardware_id) == machine.hardware_id

  defp record_decision(_host, :none, _now), do: {:ok, nil, []}

  # Symphony never erases by itself more than runs: it says what it kept the VM for.
  defp record_decision(host, :recreate, now) do
    case erasure_at(host, now, now) do
      %{holds: "nothing"} ->
        record_step(host, :recreate, "symphony", reason(:recreate, host, now), now)

      erasure ->
        kept = HostContents.text(erasure)
        {:ok, _host} = Store.update(Host, host.id, %{recovery: Map.put(host.recovery, "kept", kept)}, now)
        {:ok, nil, [event("infrastructure.host_vm_kept", %{host_id: host.id, machine_id: host.machine_id, reason: kept}, now)]}
    end
  end

  defp record_decision(host, :restart, now), do: record_step(host, :restart, "symphony", reason(:restart, host, now), now)

  # The machine carried out the recreate the enrolment was asked for: the VM is a new one, with nothing on it
  # until its agent enrols, and the step erases nothing more.
  defp record_made(%{vm_making: %{"step_id" => step_id} = made} = host, %{type: "vm.recreate", ok: true, step_id: step_id}, now) do
    recovery = with %{} = recovery <- Map.get(host, :recovery), do: Map.delete(recovery, "allowed_at")
    {:ok, host} = Store.update(Host, host.id, Map.put(made_now(host, made, now), :recovery, recovery), now)
    host
  end

  defp record_made(host, _command, _now), do: host

  # The VM a person stopped is off: its machine's agent took the stop, or says it keeps the VM stopped.
  defp record_stopped(%{recovery: %{"step" => "stop", "id" => id} = recovery} = host, machine, command, now) when not is_map_key(recovery, "done") do
    taken? = match?(%{type: "vm.stop", ok: true, step_id: ^id}, command)

    if taken? or match?(%{"stopped" => true}, HostVmReports.of_host(machine, host)) do
      done = recovery |> Map.delete("failed") |> Map.put("done", DateTime.to_iso8601(now))
      {:ok, host} = Store.update(Host, host.id, %{recovery: done}, now)
      host
    else
      host
    end
  end

  defp record_stopped(host, _machine, _command, _now), do: host

  # How a step that is no longer the host's ended is not how its current one did.
  defp record_failure(%{recovery: %{"id" => current}} = host, %{step_id: step_id}, _now) when is_binary(step_id) and step_id != current, do: {host, []}

  # A failed command of the step the host waits on, not yet recorded: on the host and its ledger.
  defp record_failure(%{recovery: %{"step" => step} = recovery} = host, %{type: "vm." <> step, ok: false, error: error}, now)
       when not is_map_key(recovery, "failed") and not is_map_key(recovery, "done") do
    {:ok, host} = Store.update(Host, host.id, %{recovery: Map.put(recovery, "failed", error)}, now)
    payload = %{host_id: host.id, machine_id: host.machine_id, step: step, error: error}
    {host, [event("infrastructure.host_vm_step_failed", payload, now)]}
  end

  defp record_failure(host, _command, _now), do: {host, []}

  @doc """
  Restarts or recreates host VM `host_id` (`step`) as `by` asks (`symphony` or `director`): the step
  on the host and its ledger, with `events` (the Director's `person.action`) in the same
  transaction, then the command on its machine's stream. A recreate of a VM that holds something, or may,
  needs `confirmed`, the digest of what the person was shown it erases: else it is refused with that,
  `{:recreate_erases, erasure}`. A machine's id recreates the first VM it holds that is another pairing's. Refused for
  a VM a person stopped (`{:vm_stopped, name}`), for one not made yet (`{:vm_not_made, name}`) and for one its machine's
  agent does not know (`{:one_vm_agent, machine_name}`).

  `opts`' `replace_id` marks the step as a replace's (`SymphonyElixir.Infrastructure.HostVmReplace`): the VM it
  recreates is healthy and reports until it is deleted, so its reports do not end the step as they end one Symphony
  decided for a silence; only an agent started after the step does (`end_recovery/3`).
  """
  @spec recover(String.t(), step(), String.t(), DateTime.t(), [TicketEvents.Event.t()], String.t() | nil, keyword()) ::
          {:ok, Entity.record()} | {:error, term()}
  def recover(host_id, step, by, %DateTime{} = now, events, confirmed, opts \\ []) when step in [:restart, :recreate] and by in ["symphony", "director"] do
    write =
      Store.write(fn ->
        with {:ok, host, added} <- recovered_host(Store.get(Host, host_id), host_id, step, now),
             {:ok, asked, recorded} <- record_asked(host, step, by, now, events, confirmed, opts[:replace_id]),
             do: {:ok, asked, added ++ recorded}
      end)

    with {:ok, host, _events} <- write do
      carry_out(host)
      {:ok, host}
    end
  end

  defp recovered_host(nil, host_id, _step, _now), do: {:error, {:unknown_host, host_id}}

  defp recovered_host(%{machine_id: id} = host, _host_id, _step, _now) when is_binary(id),
    do: if(unmade?(host), do: {:error, {:vm_not_made, host.name}}, else: with(:ok <- commandable(host), do: {:ok, host, []}))

  defp recovered_host(%{kind: "machine"} = machine, _host_id, :recreate, now),
    do: if(foreign(machine, %{vm_name: @first_name}), do: find_or_add_child(machine.id, [name: @first_name], now), else: {:error, :no_machine})

  defp recovered_host(_host, _host_id, _step, _now), do: {:error, :no_machine}

  defp record_asked(host, step, by, now, events, confirmed, replace_id) do
    reason = if by == "director", do: "The Director asked to #{step} the host.", else: "Symphony recreates the host to replace it."
    erasure = if step == :recreate, do: erasure_at(host, now, now)
    marks = if replace_id, do: %{"replace_id" => replace_id}, else: %{}

    cond do
      erasure == nil or erasure.holds == "nothing" -> record_step(host, step, by, reason, now, events, marks)
      erasure.digest == confirmed -> record_step(host, step, by, reason <> " " <> HostContents.text(erasure), now, events, Map.put(marks, "confirmed", confirmed))
      true -> {:error, {:recreate_erases, erasure}}
    end
  end

  defp record_step(host, step, by, reason, now, events \\ [], marks \\ %{}) do
    record_recovery(host, %{recovery: Map.merge(new_step(step, by, reason, now), marks)}, now, events)
  end

  defp new_step(step, by, reason, now) do
    asked = %{"step" => Atom.to_string(step), "by" => by, "reason" => reason}
    Map.merge(asked, %{"at" => DateTime.to_iso8601(now), "id" => Entity.new_id("vms", now)})
  end

  defp record_recovery(host, %{recovery: recovery} = changes, now, events) do
    {:ok, host} = Store.update(Host, host.id, changes, now)
    payload = %{host_id: host.id, machine_id: host.machine_id, step: recovery["step"], by: recovery["by"], reason: recovery["reason"]}
    {:ok, host, [event("infrastructure.host_vm_recovery", payload, now) | events]}
  end

  # A VM its machine deleted leaves Symphony's part to do. The machine hears a deletion again at each report that says
  # nothing of it: the command stream keeps one of a command still waiting, and the agent deletes a VM once.
  defp carry_out(%{recovery: %{"step" => "delete"}} = host) do
    if gone?(host) do
      HostVmRemoval.start(host.id)
    else
      Enum.each(@steps -- ["delete"], &withdraw(host, &1))
      withdraw(host, "reconfigure")
      send_command(host, "delete", %{step_id: host.recovery["id"], reason: host.recovery["reason"]})
    end
  end

  # Once the host's step is recorded it is sent, in place of any the machine has not taken for that VM.
  defp carry_out(%{recovery: %{"step" => step, "id" => step_id, "reason" => reason}} = host) do
    Enum.each(@steps, &withdraw(host, &1))
    send_command(host, step, Map.merge(%{step_id: step_id, reason: reason}, if(step == "create", do: what_to_make(host), else: %{})))
  end

  defp what_to_make(host), do: %{size: host.vm_size, address: Map.get(host, :vm_address) || ""}

  defp withdraw(host, step), do: :ok = CommandStream.withdraw(host.machine_id, command_type(host, step), host.id)

  # A VM a person added that its machine has not made: it never asked to, or could not.
  defp unmade?(%{recovery: %{"step" => "create"} = recovery} = host), do: Map.get(host, :vm_made) == nil or is_map_key(recovery, "failed")
  defp unmade?(_host), do: false

  @typedoc "What a person asks of a new VM: its name on the machine, its size, and how much work it takes (string keys; what is left out is `VmLimits.default/2`'s)."
  @type wanted_vm :: %{name: String.t(), size: map(), limits: map()}

  @doc """
  Adds a VM to machine `machine_id` as `wanted` says, with `events` in the same transaction, and sends `named_vm.create`
  on its stream. Its siblings and their records are left as they are. Refused: a name the machine's agent can't use
  (`:vm_name_invalid`) or that a VM there has (`{:vm_name_taken, name}`), a size that does not fit beside the other VMs
  or work that does not fit the size (`{:invalid_settings, reasons}`), a third macOS VM beside two that run
  (`:two_macos_vms`), before the machine has its first VM (`{:no_first_vm, machine_name}`), unless a person deleted it, and when the machine's agent
  can't tell VMs apart (`{:one_vm_agent, machine_name}`) or has not said what it has (`:no_machine_facts`).
  """
  @spec create(String.t(), wanted_vm(), DateTime.t(), [TicketEvents.Event.t()]) :: {:ok, Entity.record()} | {:error, term()}
  def create(machine_id, %{name: name, size: size, limits: limits}, %DateTime{} = now, events) when is_binary(machine_id) do
    with {:ok, size} <- read_size(size),
         do: carried_out(Store.write(fn -> record_added(Store.get(Host, machine_id), machine_id, %{name: name, size: size, limits: limits}, now, events) end))
  end

  defp record_added(%{kind: "machine"} = machine, _machine_id, %{name: name, size: size} = wanted, now, events) do
    added = %{id: nil, machine_id: machine.id, vm_name: name}
    fields = HostVmSettings.to_map(size)

    with :ok <- takes_another(machine),
         :ok <- free_name(machine, name),
         %{} = facts <- size_facts(added) || {:error, :no_machine_facts},
         :ok <- validate(size, nil, facts),
         {:ok, limits} <- valid(VmLimits.change(VmLimits.default(system_of(machine), fields), wanted.limits)),
         :ok <- valid(VmLimits.check(limits, fields, system_of(machine))),
         {:ok, address} <- free_address(machine) do
      row = %{name: name, kind: "host", machine_id: machine.id, provider_account_id: machine.provider_account_id, created_by: "person", ingress_mode: "tunnel"}
      given = %{vm_name: name, vm_address: address, vm_size: fields, vm_limits: VmLimits.to_map(limits)}
      host = Entity.new(Host, Map.merge(row, given), now)
      :ok = Store.insert(Host, host)
      payload = %{host_id: host.id, machine_id: machine.id, name: name}
      recovery = new_step(:create, "director", "The Director asked for #{name} on #{machine.name}.", now)
      record_recovery(host, %{recovery: recovery}, now, [event("infrastructure.host_vm_added", payload, now) | events])
    end
  end

  defp record_added(nil, machine_id, _wanted, _now, _events), do: {:error, {:unknown_host, machine_id}}
  defp record_added(_host, _machine_id, _wanted, _now, _events), do: {:error, :not_a_machine}

  # Whether the machine can hold one more VM, whatever its name and size.
  defp takes_another(machine) do
    running = for host <- children(machine.id), Map.get(host, :stopped_by) == nil, do: host

    cond do
      first_child(machine.id) == nil and not first_vm_deleted?(machine) -> {:error, {:no_first_vm, machine.name}}
      not HostVmReports.tells_vms_apart?(machine) -> {:error, {:one_vm_agent, machine.name}}
      true -> HostVmSettings.check_running(system_of(machine) == :macos, length(running))
    end
  end

  @doc """
  The system `host` runs, a machine or one of its VMs: macOS when its machine's agent runs on a Mac, or when its own agent
  says it is macOS (a host of no machine). Runs inside a transaction.
  """
  @spec system_of(map()) :: :macos | :linux
  def system_of(host) do
    mac? = Map.get(machine_of(host) || host, :agent_arch) == @mac_arch or get_in(host, [:last_report, "capacity", "host_kind"]) == "macos"
    if mac?, do: :macos, else: :linux
  end

  # A VM the machine holds that Symphony has no record of, as another pairing's, has its name too, not one it deleted.
  defp free_name(machine, name) do
    taken = Enum.map(children(machine.id), &vm_name/1) ++ for(vm <- HostVmReports.vms(machine), vm["deleted"] != true, do: vm["name"])

    cond do
      not (is_binary(name) and name =~ @vm_name) -> {:error, :vm_name_invalid}
      name == @first_name or name in taken -> {:error, {:vm_name_taken, name}}
      true -> :ok
    end
  end

  # A Mac gives its VMs their addresses itself.
  defp free_address(machine) do
    taken = Enum.map(children(machine.id), &Map.get(&1, :vm_address))

    cond do
      system_of(machine) == :macos -> {:ok, nil}
      free = Enum.find(@added_address_ends, &((@address_prefix <> "#{&1}") not in taken)) -> {:ok, @address_prefix <> "#{free}"}
      true -> {:error, {:no_free_address, machine.name}}
    end
  end

  @doc """
  What a person is offered for one more VM on `machine`: the `system` it runs, the values its size may take (`limits`),
  a `suggested` size, how much work a VM of that size takes (`vm_limits`), and why none can be added now (`refused`, the
  error `create/4` answers; nil when one can). Nil for a host that is no machine or has not said what it has.
  """
  @spec new_vm(map()) :: map() | nil
  def new_vm(%{kind: "machine"} = machine), do: Store.read(fn -> offer(machine, size_facts(%{id: nil, machine_id: machine.id, vm_name: nil})) end)
  def new_vm(_host), do: nil

  defp offer(_machine, nil), do: nil

  defp offer(machine, facts) do
    suggested = HostVmSettings.suggest(facts)
    size = HostVmSettings.to_map(suggested)

    %{
      system: Atom.to_string(system_of(machine)),
      limits: facts |> HostVmSettings.limits() |> HostVmSettings.limits_json(),
      suggested: size,
      vm_limits: VmLimits.to_map(VmLimits.default(system_of(machine), size)),
      refused: refusal(machine, suggested, facts)
    }
  end

  defp refusal(machine, size, facts) do
    with :ok <- takes_another(machine), :ok <- validate(size, nil, facts) do
      nil
    else
      {:error, reason} -> reason
    end
  end

  @doc """
  Stops host VM `host_id` as `by` (a person's name) asks, for `why` (nil for none), with `events` in the same
  transaction: `stopped_by` on its row, the stop on its ledger, then `vm.stop` on its machine's stream. It stays stopped
  until `start/4`. Refused: while a run is on it or is being placed on it (`{:runs_on_vm, sentence}`), while its size is
  applied (`:settings_being_applied`), while it is made again (`:vm_being_made`), while a replace of it saves its
  tickets' work or deletes it (`{:vm_being_replaced, name}`), while a deploy goes on there
  (`{:deploy_running, sentence}`), while a site moves to or from it (`{:move_running, sentence}`), when its machine's agent is from before stops (`{:agent_too_old, machine_name}`), and,
  for a VM that holds more than runs, or may, until `confirmed` is the digest of what the person was shown goes offline
  (`{:stop_takes_offline, outage}`).
  """
  @spec stop(String.t(), String.t(), String.t() | nil, DateTime.t(), [TicketEvents.Event.t()], String.t() | nil) :: {:ok, Entity.record()} | {:error, term()}
  def stop(host_id, by, why, %DateTime{} = now, events, confirmed) when is_binary(host_id) and is_binary(by) do
    # Placement picks under the same lock: a run is either seen here, or sees the VM stopped.
    written = Placement.exclusively(fn -> Store.write(fn -> record_stop(Store.get(Host, host_id), host_id, %{by: by, why: why}, now, events, confirmed) end) end)
    carried_out(written)
  end

  defp record_stop(host, host_id, asked, now, events, confirmed) do
    with {:ok, host, []} <- recovered_host(host, host_id, :stop, now),
         :ok <- if(HostVmReplace.past_its_work?(host), do: {:error, {:vm_being_replaced, host.name}}, else: :ok),
         :ok <- knows_stops(machine_of(host)),
         :ok <- if(sent_unsettled?(Map.get(host, :vm_size_change)), do: {:error, :settings_being_applied}, else: :ok),
         :ok <- if(match?(%{"allowed_at" => _at}, host.recovery), do: {:error, :vm_being_made}, else: :ok),
         :ok <- no_runs(host, "stop"),
         :ok <- no_github_jobs(host, "stop"),
         :ok <- no_deploy(host),
         :ok <- no_move(host),
         :ok <- confirmed_outage(outage_at(host, now), confirmed) do
      sentence = Enum.join(["Stopped by #{asked.by}." | List.wrap(asked.why)], " ")
      # `kept` too: the version before this one neither restarts nor recreates a VM that is.
      recovery = :stop |> new_step("director", sentence, now) |> Map.put("kept", sentence)
      record_recovery(host, %{stopped_by: %{"by" => asked.by, "why" => asked.why, "at" => DateTime.to_iso8601(now)}, recovery: recovery}, now, events)
    end
  end

  defp knows_stops(machine), do: if(HostVmReports.tells_vms_apart?(machine), do: :ok, else: {:error, {:agent_too_old, machine.name}})

  # What a person asks of a VM (`act`: stop, delete) waits for the work on it.
  defp no_runs(host, act) do
    case length(Enum.uniq(run_ids_on(host.id) ++ Places.reserved_on(host.id))) do
      0 -> :ok
      1 -> {:error, {:runs_on_vm, "#{host.name} has a run on it: #{act} it once the run ended."}}
      runs -> {:error, {:runs_on_vm, "#{host.name} has #{runs} runs on it: #{act} it once they ended."}}
    end
  end

  defp no_github_jobs(host, act) do
    case runs_and_jobs_on(host.id) do
      {:ok, 0} -> :ok
      {:ok, _jobs} -> {:error, {:runs_on_vm, "#{host.name} has a GitHub job on it: #{act} it once the job ended."}}
      {:error, _reason} -> {:error, {:runs_on_vm, "Symphony could not read its GitHub runners, so it can't tell whether #{host.name} has a GitHub job on it."}}
    end
  end

  defp no_deploy(host) do
    if Enum.any?(Store.where(Deploy, :host_id, host.id), &(&1.finished_at == nil)),
      do: {:error, {:deploy_running, "A deploy is going on #{host.name}: wait for it to end."}},
      else: :ok
  end

  # A move copies the site's data from one host to the other, and gives the old site its writes back when it fails.
  defp no_move(host) do
    if Enum.any?(EnvironmentMove.on_host(host.id), &EnvironmentMove.unfinished?/1),
      do: {:error, {:move_running, "A site is moving to or from #{host.name}: wait for its move to end."}},
      else: :ok
  end

  defp confirmed_outage(%{holds: "nothing"}, _confirmed), do: :ok
  defp confirmed_outage(%{digest: confirmed}, confirmed), do: :ok
  defp confirmed_outage(outage, _not_shown), do: {:error, {:stop_takes_offline, outage}}

  defp carried_out(written) do
    with {:ok, host, _events} <- written do
      carry_out(host)
      {:ok, host}
    end
  end

  @doc """
  What Delete… of `host` asks a person (`SymphonyElixir.Infrastructure.HostContents.deletion/2`), or why it can't be
  deleted now (`refused`); nil for a host that is no machine's VM.
  """
  @spec deletion(Entity.record()) :: HostContents.deletion() | nil
  def deletion(%{machine_id: machine_id} = host) when is_binary(machine_id) do
    under_way? = being_deleted?(host) and not is_map_key(host.recovery, "failed")
    refused = if under_way?, do: {:error, {:delete_refused, "It is being deleted."}}, else: :ok

    Store.read(fn ->
      with :ok <- refused, :ok <- deletable(host) do
        deletion_at(host, DateTime.utc_now())
      else
        {:error, {:delete_refused, sentence}} -> %{title: "#{host.name} can't be deleted", message: "", digest: "", refused: sentence}
      end
    end)
  end

  def deletion(_host), do: nil

  defp deletion_at(host, now), do: HostContents.deletion(host, host |> contents_facts(now, now) |> Map.put(:tickets, tickets_worked_on(host)))

  # The tickets whose sandboxes its agent last said it holds: work of theirs that was never pushed goes with it.
  defp tickets_worked_on(host) do
    for name <- get_in(host, [:last_report, "capacity", "sandboxes"]) || [] do
      case SandboxRemoval.find_ticket(name) do
        %{identifier: identifier} when is_binary(identifier) -> identifier
        _unknown -> name
      end
    end
  end

  @doc """
  Deletes host VM `host_id` for good as `by` (a person's name) asks, with `events` in the same transaction: the step on
  its row and its ledger, then `vm.delete` on its machine's stream (see the moduledoc). Asked again while it goes on it
  changes nothing; after a failure it tries again. Refused (`{:delete_refused, sentence}`): while the VM holds a site, a
  site's data, a run or a GitHub job, while a deploy goes on there or a site moves to or from it, while it is replaced or
  its size is applied, for one another pairing of its machine made, and when its machine's agent is from before
  deletions. `{:delete_changed, deletion}` unless `confirmed` is the digest of what the person was shown (`deletion/1`).
  """
  @spec delete(String.t(), String.t(), DateTime.t(), [TicketEvents.Event.t()], String.t() | nil) :: {:ok, Entity.record()} | {:error, term()}
  def delete(host_id, by, %DateTime{} = now, events, confirmed) when is_binary(host_id) and is_binary(by) do
    # Placement picks under the same lock: a run is either seen here, or sees the VM being deleted.
    written = Placement.exclusively(fn -> Store.write(fn -> record_delete(Store.get(Host, host_id), host_id, by, now, events, confirmed) end) end)

    with {:ok, {host, asked?}, _events} <- written do
      if asked? do
        withdraw(host, "delete")
        carry_out(host)
      end

      {:ok, host}
    end
  end

  defp record_delete(nil, host_id, _by, _now, _events, _confirmed), do: {:error, {:unknown_host, host_id}}

  defp record_delete(%{recovery: %{"step" => "delete"} = recovery} = host, _host_id, _by, _now, _events, _confirmed) when not is_map_key(recovery, "failed"),
    do: {:ok, {host, false}, []}

  defp record_delete(%{machine_id: machine_id} = host, _host_id, by, now, events, confirmed) when is_binary(machine_id) do
    with :ok <- deletable(host),
         :ok <- confirmed_deletion(deletion_at(host, now), confirmed) do
      sentence = "Deleted by #{by}."
      # What its machine did already is not asked of it again.
      gone = if being_deleted?(host), do: Map.take(host.recovery, ["gone_at"]), else: %{}
      # `kept` too: the version before this one neither restarts nor recreates a VM that is.
      recovery = :delete |> new_step("director", sentence, now) |> Map.merge(%{"kept" => sentence, "person" => by}) |> Map.merge(gone)
      {:ok, host, events} = record_recovery(host, %{recovery: recovery}, now, events)
      {:ok, {host, true}, events}
    end
  end

  defp record_delete(_host, _host_id, _by, _now, _events, _confirmed), do: {:error, :no_machine}

  defp confirmed_deletion(%{digest: confirmed}, confirmed), do: :ok
  defp confirmed_deletion(deletion, _not_shown), do: {:error, {:delete_changed, deletion}}

  # Whether the VM can be deleted now, else why not. Runs inside a transaction.
  defp deletable(host) do
    machine = machine_of(host)

    refusals = [
      fn -> if not HostVmReports.deletes_vms?(machine), do: "The agent on #{machine.name} is being updated: try again in a few minutes." end,
      fn -> if foreign(machine, host) != nil, do: "#{host.name} was made by another pairing of #{machine.name}: Symphony leaves it alone." end,
      fn -> if HostVmReplace.draining?(host), do: "#{host.name} is being replaced: delete it once the replace ended." end,
      fn -> if sent_unsettled?(Map.get(host, :vm_size_change)), do: "#{host.name} is applying its settings: delete it once it has." end,
      fn -> if not is_list(RunStore.list_run_specs()), do: "Symphony could not read its runs, so it can't tell whether one is on #{host.name}." end,
      fn -> sentence_of(no_runs(host, "delete")) end,
      fn -> sentence_of(no_github_jobs(host, "delete")) end,
      fn -> sentence_of(no_deploy(host)) end,
      fn -> sentence_of(no_move(host)) end,
      fn -> holds_site(host) end
    ]

    case Enum.find_value(refusals, & &1.()) do
      nil -> :ok
      sentence -> {:error, {:delete_refused, sentence}}
    end
  end

  defp sentence_of(:ok), do: nil
  defp sentence_of({:error, {_code, sentence}}), do: sentence

  # What Symphony put there, by its own records, and what the VM's agent says is there now, whoever put it there. What a
  # VM that is off last held is not known, and is what the person confirms.
  defp holds_site(host) do
    now = DateTime.utc_now()
    %{environments: environments} = facts = contents_facts(host, now, now)

    cond do
      environments != [] or HostContents.outage(host, facts).holds == "something" -> "A site or its data is on it. Move it first.\n" <> HostContents.listed(host, environments)
      Enum.any?(Store.all(Move), &copy_on?(&1, host.id)) -> "The old copy of a site's data is still on it. Remove it first."
      true -> nil
    end
  end

  defp copy_on?(move, host_id), do: move.from_host_id == host_id and move.old_copy in ["kept", "removing"]

  @doc """
  Starts host VM `host_id`, which a person stopped, as `by` asks, with `events` in the same transaction. It has as long
  to boot and report as a restarted one. Refused for a VM no one stopped (`{:vm_not_stopped, name}`) and for a third macOS
  VM beside two that run (`:two_macos_vms`).
  """
  @spec start(String.t(), String.t(), DateTime.t(), [TicketEvents.Event.t()]) :: {:ok, Entity.record()} | {:error, term()}
  def start(host_id, by, %DateTime{} = now, events) when is_binary(host_id) and is_binary(by),
    do: carried_out(Store.write(fn -> record_start(Store.get(Host, host_id), host_id, by, now, events) end))

  defp record_start(%{recovery: %{"step" => "delete"}} = host, _host_id, _by, _now, _events), do: {:error, {:vm_being_deleted, host.name}}

  defp record_start(%{stopped_by: %{"by" => _who}} = host, _host_id, by, now, events) do
    running = for sibling <- siblings(host), Map.get(sibling, :stopped_by) == nil, do: sibling

    with :ok <- HostVmSettings.check_running(Map.get(machine_of(host), :agent_arch) == @mac_arch, length(running)),
         do: record_recovery(host, %{stopped_by: nil, recovery: new_step(:start, "director", "Started by #{by}.", now)}, now, events)
  end

  defp record_start(nil, host_id, _by, _now, _events), do: {:error, {:unknown_host, host_id}}
  defp record_start(host, _host_id, _by, _now, _events), do: {:error, {:vm_not_stopped, host.name}}

  defp end_lost_run(run_id, host) do
    case Report.lost(run_id, "Host #{host.name} was recreated, and the run's sandbox with it.", ended_because: "host_recreated") do
      {:ok, _applied} -> :ok
      {:error, reason} -> Logger.warning("Lost run #{run_id} of recreated host #{host.id} was not ended as lost; the host's next report ends it: #{inspect(reason)}")
    end
  end

  # The runs whose sandboxes the host held: a recreate loses them.
  # Or why the GitHub runners could not be read (the log has it): one may be on it.
  defp runs_and_jobs_on(host_id) do
    with {:ok, runners} <- Runners.fetch_unended(), do: {:ok, length(run_ids_on(host_id)) + Enum.count(runners, &(&1.host_id == host_id))}
  end

  defp run_ids_on(host_id) do
    for %{host_id: ^host_id, run_id: run_id} <- List.wrap(RunStore.list_run_specs()), is_binary(run_id), do: run_id
  end

  @doc """
  Inside the transaction recording `host`'s report at `now`: the changes and events that end its
  recovery, and the step the machine has not taken withdrawn: when its agent started after the step (or
  does not say when it started), and at any report when the step was only for its silence: one Symphony
  decided, a recreate only until it was allowed (`enrol/2`), or a VM kept after its restart; or a making or a start, which is done.
  A VM a person stopped stays stopped whatever its agent says on its way down: only an agent that started after its
  machine said it was off ends that, since someone started the VM by hand. One a person deletes is deleted, whatever it says.
  """
  @spec end_recovery(map(), String.t() | nil, DateTime.t()) :: {map(), [TicketEvents.Event.t()]}
  def end_recovery(%{recovery: %{"step" => "delete"}}, _agent_started_at, _now), do: {%{}, []}

  def end_recovery(%{recovery: %{"step" => "stop"} = recovery} = host, agent_started_at, now) do
    if is_binary(recovery["done"]) and agent_started_at != nil and compare(agent_started_at, recovery["done"]) == :gt,
      do: recovered(host, %{recovery: nil, stopped_by: nil}, now),
      else: {%{}, []}
  end

  def end_recovery(%{recovery: %{"at" => at} = recovery} = host, agent_started_at, now) do
    if for_silence?(recovery) or agent_started_at == nil or compare(agent_started_at, at) != :lt,
      do: recovered(host, %{recovery: nil}, now),
      else: {%{}, []}
  end

  def end_recovery(_host, _agent_started_at, _now), do: {%{}, []}

  defp recovered(%{recovery: %{"step" => step}} = host, changes, now) do
    withdraw(host, step)
    {without_replace_stopped_before(host, step, changes), [event("infrastructure.host_recovered", %{host_id: host.id, step: step}, now)]}
  end

  # A replace that stopped was of the VM a recreate erased: what stopped it is gone with that VM.
  defp without_replace_stopped_before(%{vm_replace: %{"stopped" => _why}}, "recreate", changes), do: Map.put(changes, :vm_replace, nil)
  defp without_replace_stopped_before(_host, _step, changes), do: changes

  defp for_silence?(%{"step" => step}) when step in ["create", "start"], do: true
  # A replace's recreate is of a VM that reports until it is deleted.
  defp for_silence?(%{"replace_id" => _replace}), do: false
  defp for_silence?(%{"by" => "symphony"} = recovery), do: not is_map_key(recovery, "allowed_at")
  defp for_silence?(recovery), do: is_map_key(recovery, "kept")

  defp reason(:restart, host, now),
    do: "The host has not reported for #{div(seconds_since(reference(host), now), 60)} minutes while its machine does."

  defp reason(:recreate, host, now),
    do: "The host is still silent #{div(seconds_since(host.recovery["at"], now), 60)} minutes after its restart."

  defp reporting?(host, now) do
    case Map.get(host, :last_reported_at) do
      nil -> false
      at -> seconds_since(at, now) <= Placement.silent_after_seconds()
    end
  end

  defp silent?(host, machine, now) do
    window = if Map.get(host, :last_reported_at), do: Placement.silent_after_seconds(), else: @first_boot_seconds
    seconds_since(heard_from(reference(host), machine), now) > window
  end

  defp reference(host) do
    heard = Map.get(host, :last_reported_at) || Map.get(host, :enrolled_at) || (Map.get(host, :vm_made) || %{})["at"] || host.created_at
    making = Map.get(host, :vm_making_at)
    if making != nil and compare(making, heard) == :gt, do: making, else: heard
  end

  defp seconds_since(iso, now), do: DateTime.diff(now, parse(iso))

  defp compare(left, right), do: DateTime.compare(parse(left), parse(right))

  defp parse(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _offset} -> at
      _invalid -> ~U[1970-01-01 00:00:00Z]
    end
  end

  defp event(type, payload, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, payload, at: now)
    event
  end
end
