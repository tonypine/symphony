defmodule SymphonyElixir.Infrastructure.HostVm do
  @moduledoc """
  A machine and the host VM it holds. A physical machine (a Windows PC with Hyper-V) runs the host
  agent as a **machine**: a host row with `kind` `machine`, which takes no run and runs no
  environment. Its child is the Linux host VM the runs go to: a host row whose `machine_id` names the
  machine. The machine's agent owns the VM end to end (creates it, its switch and NAT, its auto
  start), and reports the VM's state with every report (`last_report["host_vm"]`).

  Symphony decides the VM's recovery from what both report (state is truth), and the machine's agent
  carries it out from its command stream (`vm.restart`, `vm.recreate`):

  - the VM's agent silent beyond the staleness window (`SymphonyElixir.RemoteRuns.Placement`'s)
    while the machine reports → restart, once per silence;
  - still silent a boot window after that restart → recreate, once, and only when nothing but runs
    lives on the VM (`SymphonyElixir.Infrastructure.HostContents`), as its agent last said: the runs
    whose sandboxes it held are recorded as lost on the step's event, each ended with
    a `run.finished` of outcome `lost` (`SymphonyElixir.RemoteRuns.Report.lost/2`) so its ticket goes on;
  - something else lives there, or the agent never said what does → the VM is kept, once on its ledger
    (`infrastructure.host_vm_kept`) and on the host (`recovery["kept"]`, what it holds), which reads
    "Silent after restart" until it reports or a person acts;
  - then Symphony waits: the VM's agent reporting again, started after the step, ends the recovery.
  - The machine silent: nothing can act, and the host reads "Machine offline".
  - A step the machine's agent could not carry out comes back with its next report
    (`host_vm.last_command`, `ok` false and the error): the step's failure is recorded on the host
    (`recovery["failed"]`) and its ledger (`infrastructure.host_vm_step_failed`), and the host reads
    "Restart failed" or "Recreate failed" until a step or a report of its agent ends it. A failed
    restart is still followed by the recreate; after a failed recreate Symphony waits (the machine
    prepares the VM again by itself), and the Director may act.

  The VM's settings (`SymphonyElixir.Infrastructure.HostVmSettings`: cores, memory, disk) are the
  machine's `vm_settings`. The first ones, chosen on the machine's setup page before the VM is made,
  are taken as they are: the machine makes the VM with them. A later change (`change_settings/5`,
  from the machine's page or the Mac app) is kept as the machine's `vm_settings_change` and drains
  the VM: placement puts no new run on it (`draining?/2`) until the change is settled, no run is
  stopped, and when the last run's spec is gone (`apply_settings_when_drained/1`, at the change, at
  each run's end and at each machine report) `vm.reconfigure` goes to the machine with the wanted
  settings. The machine's agent stops the VM, sets them, grows the disk and starts it, and says how
  it went with its next report: done, the settings become `vm_settings`; failed, the old ones stay,
  with the reason. The change settles from what survives a restart of either side too: the VM's
  cores, memory and disk the machine reports (equal to the wanted ones: applied); the command sent
  again whenever the machine's stream connects (`resend_settings/1`; the agent does nothing to a VM
  that has them already); a decline (failed); and a deadline of 15 minutes after the send (failed,
  "The machine never said how it went."). The host VM reads "Applying settings · waiting for N
  runs", then "Applying settings", or "Settings failed".

  A host VM that never reported is given its first boot (cloud-init installs Docker and the agent)
  from when its row was made. Each step is the host's `recovery` field and an
  `infrastructure.host_vm_recovery` event; its end an `infrastructure.host_recovered` event. The
  Director's Restart and Recreate go through the same `recover/6`, from the Director's moves
  (`SymphonyElixir.DirectorMoves.recover_host/3`); a Recreate that erases more than runs is refused with
  the sentence that names what (`{:recreate_erases, sentence}`), unless the person confirmed it. A recreate
  the machine has not taken is withdrawn once the VM reports again: what came to live on it since stays.

  A change of the VM's settings keeps its disk (it only grows), so it erases nothing.
  """

  require Logger

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, Environment, Host, HostContents, HostVmSettings}
  alias SymphonyElixir.Infrastructure.{OperatorSession, Secret, Store}
  alias SymphonyElixir.RemoteRuns.{Placement, Report, UnclosedPasses}
  alias SymphonyElixir.{RunStore, TicketEvents}

  # The VM's name on the machine and its host's name in Symphony.
  @host_vm_name "symphony-host"
  # How long a restarted VM has to boot and report before it is recreated.
  @boot_seconds 300
  # How long a VM that never reported has for its first boot: cloud-init installs Docker and the agent.
  @first_boot_seconds 900
  # How long a machine has to say how a vm.reconfigure went (stop, set, grow the disk, start) before
  # the change is recorded failed, so recovery and later changes go on.
  @settings_deadline_seconds 900
  @host_vm_fields ~w(state heartbeat guest_reachable address cpu_cores memory_gb disk_gb image_disk_gb)
  @settings_fields ~w(cpu_cores memory_gb disk_gb)
  # The figures a report gives as whole numbers: the VM's settings now and, on a Mac, the least disk
  # a VM made now has (its image's, `image_disk_gb`).
  @whole_fields ["image_disk_gb" | @settings_fields]

  @type step :: :restart | :recreate
  @typedoc "How the last command a machine's agent was sent ended (`read_command/1`)."
  @type command :: %{type: String.t(), ok: boolean(), error: String.t() | nil}
  @type decision :: :none | step()

  @doc "The host VM of machine `machine_id`, or nil."
  @spec host_vm(String.t()) :: Entity.record() | nil
  def host_vm(machine_id) when is_binary(machine_id), do: Store.read(fn -> child(machine_id) end)

  @doc """
  The host VM of machine `machine_id`, made the first time, with the cloud-init user-data its new
  disk boots with to enrol as that host, or for a Mac's VM (`opts`' `platform` `macos`) the script
  that provisions it (`SymphonyElixir.Infrastructure.mint_enrolment_token/2`, `opts` as there).
  Asked again for a recreate: the same host, a new token. A Mac's VM's SSH access is then the one its
  agent reports once it enrolled with this token, or any agent of the host's that started after the
  token was minted: the old VM's agent may report until it is replaced, and restarts when it is not.
  """
  @spec enrol(String.t(), keyword()) :: {:ok, %{host: Entity.record(), user_data: String.t()}} | {:error, term()}
  def enrol(machine_id, opts) when is_binary(machine_id) do
    with {:ok, host, _events} <- Store.write(fn -> find_or_add_child(machine_id, DateTime.utc_now()) end),
         {:ok, %{user_data: user_data, secret_id: token_id}} <- Infrastructure.mint_enrolment_token(host.id, opts),
         {:ok, host} <- await_operator_access(host, Keyword.get(opts, :platform), token_id) do
      {:ok, %{host: host, user_data: user_data}}
    end
  end

  defp find_or_add_child(machine_id, now) do
    case Store.get(Host, machine_id) do
      nil ->
        {:error, {:unknown_host, machine_id}}

      %{kind: "machine"} = machine ->
        case child(machine_id) do
          nil -> add_child(machine, now)
          host -> {:ok, host, []}
        end

      _host ->
        {:error, :not_a_machine}
    end
  end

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

  defp add_child(machine, now) do
    fields = %{name: @host_vm_name, kind: "host", machine_id: machine.id, provider_account_id: machine.provider_account_id, created_by: "symphony", ingress_mode: "tunnel"}
    host = Entity.new(Host, fields, now)
    :ok = Store.insert(Host, host)
    {:ok, host, [event("infrastructure.host_vm_added", %{host_id: host.id, machine_id: machine.id, name: host.name}, now)]}
  end

  defp child(machine_id), do: Enum.find(Store.all(Host), &(Map.get(&1, :machine_id) == machine_id))

  @doc """
  What Symphony does for `host` (a host VM) of `machine` at `now`: `:restart`, `:recreate` or
  `:none` (see the moduledoc); nothing while the machine applies the VM's settings.
  """
  @spec decide(map(), map(), DateTime.t()) :: decision()
  def decide(machine, host, %DateTime{} = now) do
    recovery = Map.get(host, :recovery)

    cond do
      not reporting?(machine, now) -> :none
      applying_settings?(machine) -> :none
      not silent?(host, now) -> :none
      recovery == nil -> :restart
      is_map_key(recovery, "kept") -> :none
      recovery["step"] == "restart" and seconds_since(recovery["at"], now) >= @boot_seconds -> :recreate
      true -> :none
    end
  end

  # The machine stops the VM to apply settings: its silence then is no reason to recover it.
  defp applying_settings?(machine), do: sent_unsettled?(Map.get(machine, :vm_settings_change))

  defp sent_unsettled?(%{"sent_at" => _at} = change), do: not is_map_key(change, "failed")
  defp sent_unsettled?(_change), do: false

  @doc """
  The status a person reads for `host` (its `machine` for a host VM, nil otherwise): "Machine
  offline" for a silent machine, and for a silent host VM of one; "Silent after restart" for a host VM
  kept because more than runs lives on it; "Restart failed" or "Recreate
  failed" when the machine's agent could not carry out the step; "Restarting host" or "Recreating
  host" while a recovery step waits; "Desktop held: " and what holds it, while the app of a QA pass that
  ended still runs on a host that reports; nil otherwise (its heartbeat says the rest).
  """
  @spec status(map(), map() | nil, DateTime.t()) :: String.t() | nil
  def status(%{kind: "machine"} = machine, _machine, now), do: if(reporting?(machine, now), do: nil, else: "Machine offline")

  def status(host, %{} = machine, now) do
    if not reporting?(machine, now) and not reporting?(host, now),
      do: "Machine offline",
      else: recovery_status(Map.get(host, :recovery)) || settings_status(Map.get(machine, :vm_settings_change), host) || desktop_status(host, now)
  end

  def status(host, nil, now), do: desktop_status(host, now)

  defp recovery_status(%{"kept" => _contents}), do: "Silent after restart"
  defp recovery_status(%{"step" => "restart", "failed" => _error}), do: "Restart failed"
  defp recovery_status(%{"step" => "recreate", "failed" => _error}), do: "Recreate failed"
  defp recovery_status(%{"step" => "restart"}), do: "Restarting host"
  defp recovery_status(%{"step" => "recreate"}), do: "Recreating host"
  defp recovery_status(_recovery), do: nil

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
    case length(run_ids_on(host.id)) do
      0 -> "Applying settings"
      1 -> "Applying settings · waiting for 1 run"
      runs -> "Applying settings · waiting for #{runs} runs"
    end
  end

  defp settings_status(_change, _host), do: nil

  @doc "The status of `host` (`status/3`), its machine read from the store."
  @spec status(map()) :: String.t() | nil
  def status(host) do
    machine = Map.get(host, :machine_id) && Store.read(fn -> Store.get(Host, host.machine_id) end)
    status(host, machine, DateTime.utc_now())
  end

  @doc """
  What machine `machine_id` reads of its host VM: its id and name, when it last reported, its status,
  the run slots it holds and what a recreate of it would erase (`recreate_erases/1`). Nil before the machine has a
  host VM.
  """
  @spec summary(String.t()) :: map() | nil
  def summary(machine_id) when is_binary(machine_id) do
    case host_vm(machine_id) do
      nil ->
        nil

      host ->
        slots_used = get_in(host, [:last_report, "capacity", "slots_used"])

        %{
          host_id: host.id,
          name: host.name,
          last_reported_at: host.last_reported_at,
          status: status(host),
          slots_used: slots_used,
          recreate_erases: recreate_erases(host)
        }
    end
  end

  @doc """
  The sentence that says what a recreate of host VM `host` erases beside its runs; nil for nothing, and
  for a host with no machine, which nothing recreates.
  """
  @spec recreate_erases(Entity.record()) :: String.t() | nil
  def recreate_erases(%{machine_id: machine_id} = host) when is_binary(machine_id), do: Store.read(fn -> erased_with(host) end)
  def recreate_erases(_host), do: nil

  defp erased_with(host), do: HostContents.recreate_erases(host, Store.where(Environment, :host_id, host.id))

  @doc """
  What machine `machine_id`'s page reads of its host VM's settings: the ones it has (`current`, nil
  before the VM is made), the change waiting or being applied (`wanted`, nil for none), the change's
  failure (`failed`, nil for none), the values each may take (`limits`, `min` and `max`) and what a
  new VM is offered (`suggested`). Nil before the machine said what it has.
  """
  @spec settings_view(map()) :: map() | nil
  def settings_view(machine) do
    with %{} = facts <- HostVmSettings.facts(machine) do
      change = Map.get(machine, :vm_settings_change) || %{}

      %{
        current: Map.get(machine, :vm_settings),
        wanted: change["wanted"],
        failed: change["failed"],
        limits: facts |> HostVmSettings.limits() |> HostVmSettings.limits_json(),
        suggested: facts |> HostVmSettings.suggest() |> HostVmSettings.to_map()
      }
    end
  end

  @doc """
  Changes the settings of the host VM of the machine `host_id` names (the machine, or its host VM)
  to `params`, as `by` (`mac_app` or `machine_page`) asks, with `events` (the person's
  `person.action`) in the same transaction. Before the VM is made they are its settings at once;
  after, they wait as the machine's `vm_settings_change` while the VM drains, and are sent when it
  has (`apply_settings_when_drained/1`). Settings equal to the VM's end a change that waits or
  failed. Refused: settings that do not fit the machine (`{:invalid_settings, reasons}`), a change
  while another is being applied (`:settings_being_applied`), a machine that has not said what it
  has (`:no_machine_facts`).
  """
  @spec change_settings(String.t(), map(), String.t(), DateTime.t(), [TicketEvents.Event.t()]) :: {:ok, Entity.record()} | {:error, term()}
  def change_settings(host_id, params, by, %DateTime{} = now, events) when by in ["mac_app", "machine_page"] do
    with {:ok, settings} <- settings(params),
         {:ok, machine, _events} <- Store.write(fn -> record_change(host_id, settings, by, now, events) end) do
      apply_settings_when_drained(machine.id)
      {:ok, Store.read(fn -> Store.get(Host, machine.id) end)}
    end
  end

  defp settings(params) do
    case HostVmSettings.new(params) do
      {:ok, settings} -> {:ok, settings}
      {:error, reasons} -> {:error, {:invalid_settings, reasons}}
    end
  end

  defp record_change(host_id, settings, by, now, events) do
    with {:ok, machine} <- machine_of(Store.get(Host, host_id), host_id),
         %{} = facts <- HostVmSettings.facts(machine) || {:error, :no_machine_facts},
         current = HostVmSettings.read(machine.vm_settings),
         :ok <- changeable(machine.vm_settings_change, now),
         :ok <- validate(settings, current, facts) do
      wanted = HostVmSettings.to_map(settings)
      changes = change(current, settings, wanted, by, now)
      {:ok, machine} = Store.update(Host, machine.id, changes, now)
      payload = Map.merge(%{machine_id: machine.id, by: by}, Map.new(wanted, fn {field, value} -> {String.to_existing_atom(field), value} end))
      {:ok, machine, [event("infrastructure.host_vm_settings_changed", payload, now) | events]}
    end
  end

  defp machine_of(%{kind: "machine"} = machine, _host_id), do: {:ok, machine}
  defp machine_of(%{machine_id: machine_id}, _host_id) when is_binary(machine_id), do: machine_of(Store.get(Host, machine_id), machine_id)
  defp machine_of(nil, host_id), do: {:error, {:unknown_host, host_id}}
  defp machine_of(_host, _host_id), do: {:error, :no_machine}

  # A change sent and not settled blocks another, until its deadline (the next report records it failed).
  defp changeable(change, now) do
    if sent_unsettled?(change) and not past_deadline?(change, now), do: {:error, :settings_being_applied}, else: :ok
  end

  defp past_deadline?(%{"sent_at" => sent_at}, now), do: seconds_since(sent_at, now) >= @settings_deadline_seconds

  defp validate(settings, current, facts) do
    case HostVmSettings.validate(settings, current, facts) do
      :ok -> :ok
      {:error, reasons} -> {:error, {:invalid_settings, reasons}}
    end
  end

  # The first settings are the VM's at once; the VM's own settings end a change; others wait.
  defp change(nil, _settings, wanted, _by, _now), do: %{vm_settings: wanted, vm_settings_change: nil}
  defp change(current, current, _wanted, _by, _now), do: %{vm_settings_change: nil}
  defp change(_current, _settings, wanted, by, now), do: %{vm_settings_change: %{"wanted" => wanted, "by" => by, "at" => DateTime.to_iso8601(now)}}

  @doc """
  Whether the host VM `host` (a row of `hosts`, with its machine among them) drains for a settings
  change: from the change until it is settled or failed, sent or not, placement puts no new run on
  it, since `vm.reconfigure` stops the VM.
  """
  @spec draining?(map(), [map()]) :: boolean()
  def draining?(host, hosts) do
    case Map.get(host, :machine_id) && Enum.find(hosts, &(&1.id == host.machine_id)) do
      %{vm_settings_change: %{"wanted" => _wanted} = change} -> not is_map_key(change, "failed")
      _none -> false
    end
  end

  @doc """
  Sends the settings change of the machine whose host VM is `host_id` (or of machine `host_id`) once
  the VM holds no run: `vm.reconfigure` with the wanted settings on the machine's stream, the change
  marked sent in the same transaction, so it is sent once. Nothing when no change waits or a run is
  still on the VM.
  """
  @spec apply_settings_when_drained(String.t()) :: :ok
  def apply_settings_when_drained(host_id) when is_binary(host_id) do
    case Store.write(fn -> mark_sent(host_id, DateTime.utc_now()) end) do
      {:ok, {machine, host_vm_id}, _events} ->
        {:ok, _id} = CommandStream.send(machine.id, reconfigure_command(machine, host_vm_id))
        :ok

      {:ok, :none, _events} ->
        :ok
    end
  end

  defp reconfigure_command(machine, host_vm_id) do
    Map.merge(%{type: "vm.reconfigure", host_id: host_vm_id}, atom_keys(machine.vm_settings_change["wanted"]))
  end

  defp atom_keys(settings), do: Map.new(settings, fn {field, value} -> {String.to_existing_atom(field), value} end)

  @doc """
  Sends again the `vm.reconfigure` of machine `machine_id`'s change that was sent and not settled,
  when its stream connects: the command lives in memory on both sides, so a restart of Symphony,
  the agent or the machine would lose it. The command stream keeps one of a command still waiting;
  the agent does nothing to a VM that has the settings already. Nothing for any other host.
  """
  @spec resend_settings(String.t()) :: :ok
  def resend_settings(machine_id) when is_binary(machine_id) do
    with %{kind: "machine"} = machine <- Store.read(fn -> Store.get(Host, machine_id) end),
         true <- sent_unsettled?(Map.get(machine, :vm_settings_change)) do
      host_vm = host_vm(machine_id)
      {:ok, _id} = CommandStream.send(machine_id, reconfigure_command(machine, (host_vm && host_vm.id) || machine_id))
    end

    :ok
  end

  @doc """
  Records the change of machine `machine_id` failed with `why` when its agent declined the
  `vm.reconfigure` sent (an agent that does not know it): the old settings stay, and another change
  may follow.
  """
  @spec settings_declined(String.t(), String.t()) :: :ok
  def settings_declined(machine_id, why) when is_binary(machine_id) and is_binary(why) do
    now = DateTime.utc_now()

    {:ok, _result, _events} =
      Store.write(fn ->
        machine = Store.get(Host, machine_id)
        change = machine && Map.get(machine, :vm_settings_change)
        if sent_unsettled?(change), do: fail_settings(machine, change, why, now), else: {:ok, :none, []}
      end)

    :ok
  end

  defp fail_settings(machine, change, error, now) do
    {:ok, machine} = Store.update(Host, machine.id, %{vm_settings_change: Map.put(change, "failed", error)}, now)
    {:ok, machine, [event("infrastructure.host_vm_settings_failed", %{machine_id: machine.id, error: error}, now)]}
  end

  defp mark_sent(host_id, now) do
    with {:ok, machine} <- machine_of(Store.get(Host, host_id), host_id),
         %{"wanted" => _wanted} = change
         when not is_map_key(change, "sent_at") and not is_map_key(change, "failed") <- machine.vm_settings_change,
         host_vm = child(machine.id),
         host_vm_id = host_vm && host_vm.id,
         [] <- if(host_vm_id, do: run_ids_on(host_vm_id), else: []) do
      {:ok, machine} = Store.update(Host, machine.id, %{vm_settings_change: Map.put(change, "sent_at", DateTime.to_iso8601(now))}, now)
      {:ok, {machine, host_vm_id || machine.id}, []}
    else
      _nothing_to_send -> {:ok, :none, []}
    end
  end

  @doc """
  After machine `machine_id` reported at `now`, with how the last command it was sent ended
  (`command`, nil for none): records a failed step on its host VM, then decides the VM's recovery
  and, for a step, records it and sends it to the machine. The decision and its record are one
  transaction, so two reports at once make one step.
  """
  @spec after_machine_report(String.t(), command() | nil, DateTime.t()) :: :ok
  def after_machine_report(machine_id, command, %DateTime{} = now) when is_binary(machine_id) do
    case Store.write(fn -> decide_and_record(machine_id, command, now) end) do
      {:ok, {host, step, reason, lost_run_ids}, _events} -> carry_out(host, step, reason, lost_run_ids)
      {:ok, :none, _events} -> :ok
    end

    apply_settings_when_drained(machine_id)
  end

  defp decide_and_record(machine_id, command, now) do
    {settled, settings_events} = settle_settings(Store.get(Host, machine_id), command, now)

    {:ok, decided, events} = decide_recovery(settled, machine_id, command, now)
    {:ok, decided, settings_events ++ events}
  end

  # How a vm.reconfigure that was sent ended: its settings are the VM's, or it failed and the old
  # ones stay, with the reason. Said by the command's outcome; else by the VM's cores, memory and disk
  # the machine reports, equal to the wanted ones; else, past the deadline, failed.
  defp settle_settings(%{vm_settings_change: %{"sent_at" => _at, "wanted" => wanted} = change} = machine, command, now)
       when not is_map_key(change, "failed") do
    cond do
      match?(%{type: "vm.reconfigure", ok: true}, command) -> applied_settings(machine, wanted, now)
      match?(%{type: "vm.reconfigure", ok: false}, command) -> failed_settings(machine, change, command.error, now)
      reported_settings(machine) == wanted -> applied_settings(machine, wanted, now)
      past_deadline?(change, now) -> failed_settings(machine, change, "The machine never said how it went.", now)
      true -> {machine, []}
    end
  end

  defp settle_settings(machine, _command, _now), do: {machine, []}

  defp applied_settings(machine, wanted, now) do
    {:ok, machine} = Store.update(Host, machine.id, %{vm_settings: wanted, vm_settings_change: nil}, now)
    {machine, [event("infrastructure.host_vm_settings_applied", Map.put(atom_keys(wanted), :machine_id, machine.id), now)]}
  end

  defp failed_settings(machine, change, error, now) do
    {:ok, machine, events} = fail_settings(machine, change, error, now)
    {machine, events}
  end

  # The VM's cores, memory and disk as the machine's last report says them; nil when it said none.
  defp reported_settings(machine) do
    with %{"host_vm" => %{} = host_vm} <- Map.get(machine, :last_report),
         reported = Map.take(host_vm, @settings_fields),
         true <- map_size(reported) == length(@settings_fields) do
      reported
    else
      _none -> nil
    end
  end

  defp decide_recovery(machine, machine_id, command, now) do
    with %{} = machine <- machine,
         %{} = host <- child(machine_id) do
      {host, failed} = record_failure(host, command, now)

      case decide(machine, host, now) do
        :none ->
          {:ok, :none, failed}

        step ->
          {:ok, decided, events} = record_decision(host, step, step == :recreate && erased_with(host), now)
          {:ok, decided, failed ++ events}
      end
    else
      _nothing -> {:ok, :none, []}
    end
  end

  # Symphony never erases by itself more than runs: it says what it kept the VM for.
  defp record_decision(host, :recreate, erases, now) when is_binary(erases) do
    {:ok, _host} = Store.update(Host, host.id, %{recovery: Map.put(host.recovery, "kept", erases)}, now)
    {:ok, :none, [event("infrastructure.host_vm_kept", %{host_id: host.id, machine_id: host.machine_id, reason: erases}, now)]}
  end

  defp record_decision(host, step, _nothing_erased, now), do: record_step(host, step, "symphony", reason(step, host, now), now)

  # A failed command of the step the host waits on, not yet recorded: on the host and its ledger.
  defp record_failure(%{recovery: %{"step" => step} = recovery} = host, %{type: "vm." <> step, ok: false, error: error}, now)
       when not is_map_key(recovery, "failed") do
    {:ok, host} = Store.update(Host, host.id, %{recovery: Map.put(recovery, "failed", error)}, now)
    payload = %{host_id: host.id, machine_id: host.machine_id, step: step, error: error}
    {host, [event("infrastructure.host_vm_step_failed", payload, now)]}
  end

  defp record_failure(host, _command, _now), do: {host, []}

  @doc """
  Restarts or recreates host VM `host_id` (`step`) as `by` asks (`symphony` or `director`): the step
  on the host and its ledger, with `events` (the Director's `person.action`) in the same
  transaction, then the command on its machine's stream. A recreate that erases more than runs needs
  `confirmed?`: else it is refused, `{:recreate_erases, sentence}`.
  """
  @spec recover(String.t(), step(), String.t(), DateTime.t(), [TicketEvents.Event.t()], boolean()) :: {:ok, Entity.record()} | {:error, term()}
  def recover(host_id, step, by, %DateTime{} = now, events, confirmed?) when step in [:restart, :recreate] and by in ["symphony", "director"] do
    reason = "The Director asked to #{step} the host."

    write =
      Store.write(fn ->
        case Store.get(Host, host_id) do
          nil -> {:error, {:unknown_host, host_id}}
          %{machine_id: id} = host when is_binary(id) -> record_asked(host, step, by, reason, now, events, confirmed?)
          _host -> {:error, :no_machine}
        end
      end)

    with {:ok, {host, step, reason, lost_run_ids}, _events} <- write do
      carry_out(host, step, reason, lost_run_ids)
      {:ok, host}
    end
  end

  defp record_asked(host, step, by, reason, now, events, confirmed?) do
    erases = if step == :recreate, do: erased_with(host)

    if erases != nil and not confirmed?,
      do: {:error, {:recreate_erases, erases}},
      else: record_step(host, step, by, Enum.join(List.wrap(reason) ++ List.wrap(erases), " "), now, events)
  end

  defp record_step(host, step, by, reason, now, events \\ []) do
    recovery = %{"step" => Atom.to_string(step), "at" => DateTime.to_iso8601(now), "by" => by, "reason" => reason}
    {:ok, host} = Store.update(Host, host.id, %{recovery: recovery}, now)
    payload = %{host_id: host.id, machine_id: host.machine_id, step: recovery["step"], by: by, reason: reason}
    lost_run_ids = if step == :recreate, do: run_ids_on(host.id), else: []
    payload = if step == :recreate, do: Map.put(payload, :lost_run_ids, lost_run_ids), else: payload
    {:ok, {host, step, reason, lost_run_ids}, [event("infrastructure.host_vm_recovery", payload, now) | events]}
  end

  # Once the step is recorded: the runs it loses end as lost, as their runners' own ends would
  # (`SymphonyElixir.RemoteRuns.Report.lost/2`), so their tickets go on; then the step is sent.
  defp carry_out(host, step, reason, lost_run_ids) do
    Enum.each(lost_run_ids, &end_lost_run(&1, host))
    {:ok, _id} = CommandStream.send(host.machine_id, %{type: "vm.#{step}", host_id: host.id, reason: reason})
    :ok
  end

  defp end_lost_run(run_id, host) do
    case Report.lost(run_id, "Host #{host.name} was recreated, and the run's sandbox with it.", ended_because: "host_recreated") do
      {:ok, _applied} -> :ok
      {:error, reason} -> Logger.warning("Lost run #{run_id} of recreated host #{host.id} was not ended as lost; the host's next report ends it: #{inspect(reason)}")
    end
  end

  # The runs whose sandboxes the host held: a recreate loses them.
  defp run_ids_on(host_id) do
    for %{host_id: ^host_id, run_id: run_id} <- List.wrap(RunStore.list_run_specs()), is_binary(run_id), do: run_id
  end

  @doc """
  Inside the transaction recording `host`'s report at `now`: the changes and events that end its
  recovery, when its agent started after the step (or does not say when it started).
  """
  @spec end_recovery(map(), String.t() | nil, DateTime.t()) :: {map(), [TicketEvents.Event.t()]}
  def end_recovery(%{recovery: %{"step" => step, "at" => at}} = host, agent_started_at, now) do
    if agent_started_at == nil or compare(agent_started_at, at) != :lt do
      if step == "recreate", do: :ok = CommandStream.withdraw(host.machine_id, "vm.recreate")
      {%{recovery: nil}, [event("infrastructure.host_recovered", %{host_id: host.id, step: step}, now)]}
    else
      {%{}, []}
    end
  end

  def end_recovery(_host, _agent_started_at, _now), do: {%{}, []}

  @doc "The VM fields of a machine's report (`host_vm`) Symphony keeps; nil for none."
  @spec read_report(term()) :: map() | nil
  def read_report(%{} = host_vm) do
    for {field, value} <- host_vm,
        field = to_string(field),
        field in @host_vm_fields,
        kept?(field, value),
        into: %{},
        do: {field, value}
  end

  def read_report(_host_vm), do: nil

  @doc """
  How the last command a machine's agent was sent ended, from its report's `host_vm`
  (`last_command`): its type, whether it was carried out and the error that stopped it; nil for
  none or one that does not read.
  """
  @spec read_command(term()) :: command() | nil
  def read_command(%{} = host_vm) do
    case Map.get(host_vm, "last_command", Map.get(host_vm, :last_command)) do
      %{} = command -> command(field(command, :type), field(command, :ok), field(command, :error))
      _none -> nil
    end
  end

  def read_command(_host_vm), do: nil

  defp command(type, ok, error) when type in ["vm.restart", "vm.recreate", "vm.reconfigure"] and is_boolean(ok) do
    %{type: type, ok: ok, error: error_text(error, ok)}
  end

  defp command(_type, _ok, _error), do: nil

  defp error_text(error, ok) do
    cond do
      is_binary(error) and String.trim(error) != "" -> error
      ok -> nil
      true -> "The machine gave no reason."
    end
  end

  defp field(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  defp kept?("guest_reachable", value), do: is_boolean(value)
  defp kept?(field, value) when field in @whole_fields, do: is_integer(value) and value > 0
  defp kept?(_field, value), do: is_binary(value)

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

  defp silent?(host, now) do
    window = if Map.get(host, :last_reported_at), do: Placement.silent_after_seconds(), else: @first_boot_seconds
    seconds_since(reference(host), now) > window
  end

  defp reference(host), do: Map.get(host, :last_reported_at) || Map.get(host, :enrolled_at) || host.created_at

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
