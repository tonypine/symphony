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
  - still silent a boot window after that restart → recreate, once: the VM holds nothing to keep,
    and the runs whose sandboxes it held are recorded as lost on the step's event, each ended with
    a `run.finished` of outcome `lost` (`SymphonyElixir.RemoteRuns.Report.lost/2`) so its ticket goes on;
  - then Symphony waits: the VM's agent reporting again, started after the step, ends the recovery.
  - The machine silent: nothing can act, and the host reads "Machine offline".
  - A step the machine's agent could not carry out comes back with its next report
    (`host_vm.last_command`, `ok` false and the error): the step's failure is recorded on the host
    (`recovery["failed"]`) and its ledger (`infrastructure.host_vm_step_failed`), and the host reads
    "Restart failed" or "Recreate failed" until a step or a report of its agent ends it. A failed
    restart is still followed by the recreate; after a failed recreate Symphony waits (the machine
    prepares the VM again by itself), and the Director may act.

  A host VM that never reported is given its first boot (cloud-init installs Docker and the agent)
  from when its row was made. Each step is the host's `recovery` field and an
  `infrastructure.host_vm_recovery` event; its end an `infrastructure.host_recovered` event. The
  Director's Restart and Recreate go through the same `recover/5`, from the Director's moves
  (`SymphonyElixir.DirectorMoves.recover_host/3`).
  """

  require Logger

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, Host, Store}
  alias SymphonyElixir.RemoteRuns.{Placement, Report}
  alias SymphonyElixir.{RunStore, TicketEvents}

  # The VM's name on the machine and its host's name in Symphony.
  @host_vm_name "symphony-host"
  # How long a restarted VM has to boot and report before it is recreated.
  @boot_seconds 300
  # How long a VM that never reported has for its first boot: cloud-init installs Docker and the agent.
  @first_boot_seconds 900
  @host_vm_fields ~w(state heartbeat guest_reachable address)

  @type step :: :restart | :recreate
  @typedoc "How the last command a machine's agent was sent ended (`read_command/1`)."
  @type command :: %{type: String.t(), ok: boolean(), error: String.t() | nil}
  @type decision :: :none | step()

  @doc "The host VM of machine `machine_id`, or nil."
  @spec host_vm(String.t()) :: Entity.record() | nil
  def host_vm(machine_id) when is_binary(machine_id), do: Store.read(fn -> child(machine_id) end)

  @doc """
  The host VM of machine `machine_id`, made the first time, with the cloud-init user-data its new
  disk boots with to enrol as that host (`SymphonyElixir.Infrastructure.mint_enrolment_token/2`,
  `opts` as there). Asked again for a recreate: the same host, a new token.
  """
  @spec enrol(String.t(), keyword()) :: {:ok, %{host: Entity.record(), user_data: String.t()}} | {:error, term()}
  def enrol(machine_id, opts) when is_binary(machine_id) do
    with {:ok, host, _events} <- Store.write(fn -> find_or_add_child(machine_id, DateTime.utc_now()) end),
         {:ok, %{user_data: user_data}} <- Infrastructure.mint_enrolment_token(host.id, opts) do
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

  defp add_child(machine, now) do
    fields = %{name: @host_vm_name, kind: "host", machine_id: machine.id, provider_account_id: machine.provider_account_id, created_by: "symphony", ingress_mode: "tunnel"}
    host = Entity.new(Host, fields, now)
    :ok = Store.insert(Host, host)
    {:ok, host, [event("infrastructure.host_vm_added", %{host_id: host.id, machine_id: machine.id, name: host.name}, now)]}
  end

  defp child(machine_id), do: Enum.find(Store.all(Host), &(Map.get(&1, :machine_id) == machine_id))

  @doc """
  What Symphony does for `host` (a host VM) of `machine` at `now`: `:restart`, `:recreate` or
  `:none` (see the moduledoc).
  """
  @spec decide(map(), map(), DateTime.t()) :: decision()
  def decide(machine, host, %DateTime{} = now) do
    recovery = Map.get(host, :recovery)

    cond do
      not reporting?(machine, now) -> :none
      not silent?(host, now) -> :none
      recovery == nil -> :restart
      recovery["step"] == "restart" and seconds_since(recovery["at"], now) >= @boot_seconds -> :recreate
      true -> :none
    end
  end

  @doc """
  The status a person reads for `host` (its `machine` for a host VM, nil otherwise): "Machine
  offline" for a silent machine, and for a silent host VM of one; "Restart failed" or "Recreate
  failed" when the machine's agent could not carry out the step; "Restarting host" or "Recreating
  host" while a recovery step waits; nil otherwise (its heartbeat says the rest).
  """
  @spec status(map(), map() | nil, DateTime.t()) :: String.t() | nil
  def status(%{kind: "machine"} = machine, _machine, now), do: if(reporting?(machine, now), do: nil, else: "Machine offline")

  def status(host, %{} = machine, now) do
    cond do
      not reporting?(machine, now) and not reporting?(host, now) -> "Machine offline"
      match?(%{"step" => "restart", "failed" => _error}, Map.get(host, :recovery)) -> "Restart failed"
      match?(%{"step" => "recreate", "failed" => _error}, Map.get(host, :recovery)) -> "Recreate failed"
      match?(%{"step" => "restart"}, Map.get(host, :recovery)) -> "Restarting host"
      match?(%{"step" => "recreate"}, Map.get(host, :recovery)) -> "Recreating host"
      true -> nil
    end
  end

  def status(_host, nil, _now), do: nil

  @doc "The status of `host` (`status/3`), its machine read from the store."
  @spec status(map()) :: String.t() | nil
  def status(host) do
    machine = Map.get(host, :machine_id) && Store.read(fn -> Store.get(Host, host.machine_id) end)
    status(host, machine, DateTime.utc_now())
  end

  @doc """
  What machine `machine_id` reads of its host VM: its id and name, when it last reported, its status
  and the run slots it holds. Nil before the machine has a host VM.
  """
  @spec summary(String.t()) :: map() | nil
  def summary(machine_id) when is_binary(machine_id) do
    case host_vm(machine_id) do
      nil ->
        nil

      host ->
        slots_used = get_in(host, [:last_report, "capacity", "slots_used"])
        %{host_id: host.id, name: host.name, last_reported_at: host.last_reported_at, status: status(host), slots_used: slots_used}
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
  end

  defp decide_and_record(machine_id, command, now) do
    with %{} = machine <- Store.get(Host, machine_id),
         %{} = host <- child(machine_id) do
      {host, failed} = record_failure(host, command, now)

      case decide(machine, host, now) do
        :none ->
          {:ok, :none, failed}

        step ->
          {:ok, decided, events} = record_step(host, step, "symphony", reason(step, host, now), now)
          {:ok, decided, failed ++ events}
      end
    else
      _nothing -> {:ok, :none, []}
    end
  end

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
  transaction, then the command on its machine's stream.
  """
  @spec recover(String.t(), step(), String.t(), DateTime.t(), [TicketEvents.Event.t()]) :: {:ok, Entity.record()} | {:error, term()}
  def recover(host_id, step, by, %DateTime{} = now, events) when step in [:restart, :recreate] and by in ["symphony", "director"] do
    reason = "The Director asked to #{step} the host."

    write =
      Store.write(fn ->
        case Store.get(Host, host_id) do
          nil -> {:error, {:unknown_host, host_id}}
          %{machine_id: id} = host when is_binary(id) -> record_step(host, step, by, reason, now, events)
          _host -> {:error, :no_machine}
        end
      end)

    with {:ok, {host, step, reason, lost_run_ids}, _events} <- write do
      carry_out(host, step, reason, lost_run_ids)
      {:ok, host}
    end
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
    case Report.lost(run_id, "Host #{host.name} was recreated, and the run's sandbox with it.") do
      {:ok, _applied} -> :ok
      {:error, reason} -> Logger.warning("Lost run #{run_id} of recreated host #{host.id} was not ended as lost: #{inspect(reason)}")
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

  defp command(type, ok, error) when type in ["vm.restart", "vm.recreate"] and is_boolean(ok) do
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
