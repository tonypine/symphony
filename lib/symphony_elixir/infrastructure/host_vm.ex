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
    and the runs whose sandboxes it held are recorded as lost on the step's event;
  - then Symphony waits: the VM's agent reporting again, started after the step, ends the recovery.
  - The machine silent: nothing can act, and the host reads "Machine offline".

  A host VM that never reported is given its first boot (cloud-init installs Docker and the agent)
  from when its row was made. Each step is the host's `recovery` field and an
  `infrastructure.host_vm_recovery` event; its end an `infrastructure.host_recovered` event. The
  Director's Restart and Recreate go through the same `recover/4`.
  """

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, Host, Store}
  alias SymphonyElixir.RemoteRuns.Placement
  alias SymphonyElixir.{RunStore, TicketEvents}

  # The VM's name on the machine and its host's name in Symphony.
  @host_vm_name "symphony-host"
  # How long a restarted VM has to boot and report before it is recreated.
  @boot_seconds 300
  # How long a VM that never reported has for its first boot: cloud-init installs Docker and the agent.
  @first_boot_seconds 900
  @host_vm_fields ~w(state heartbeat guest_reachable address)

  @type step :: :restart | :recreate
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
  offline" for a silent machine, and for a silent host VM of one; "Restarting host" or "Recreating
  host" while a recovery step waits; nil otherwise (its heartbeat says the rest).
  """
  @spec status(map(), map() | nil, DateTime.t()) :: String.t() | nil
  def status(%{kind: "machine"} = machine, _machine, now), do: if(reporting?(machine, now), do: nil, else: "Machine offline")

  def status(host, %{} = machine, now) do
    cond do
      not reporting?(machine, now) and not reporting?(host, now) -> "Machine offline"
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
  After machine `machine_id` reported at `now`: decides its host VM's recovery and, for a step,
  records it and sends it to the machine. The decision and its record are one transaction, so two
  reports at once make one step.
  """
  @spec after_machine_report(String.t(), DateTime.t()) :: :ok
  def after_machine_report(machine_id, %DateTime{} = now) when is_binary(machine_id) do
    case Store.write(fn -> decide_and_record(machine_id, now) end) do
      {:ok, {host, step, reason}, _events} -> send_step(host, step, reason)
      {:ok, :none, []} -> :ok
    end
  end

  defp decide_and_record(machine_id, now) do
    with %{} = machine <- Store.get(Host, machine_id),
         %{} = host <- child(machine_id),
         step when step != :none <- decide(machine, host, now) do
      reason = reason(step, host, now)
      record_step(host, step, "symphony", reason, now)
    else
      _nothing -> {:ok, :none, []}
    end
  end

  @doc """
  Restarts or recreates host VM `host_id` (`step`) as `by` asks (`symphony` or `director`): the step
  on the host and its ledger, then the command on its machine's stream.
  """
  @spec recover(String.t(), step(), String.t(), DateTime.t()) :: {:ok, Entity.record()} | {:error, term()}
  def recover(host_id, step, by, %DateTime{} = now) when step in [:restart, :recreate] and by in ["symphony", "director"] do
    reason = "The Director asked to #{step} the host."

    write =
      Store.write(fn ->
        case Store.get(Host, host_id) do
          nil -> {:error, {:unknown_host, host_id}}
          %{machine_id: machine_id} = host when is_binary(machine_id) -> record_step(host, step, by, reason, now)
          _host -> {:error, :no_machine}
        end
      end)

    with {:ok, {host, step, reason}, _events} <- write do
      send_step(host, step, reason)
      {:ok, host}
    end
  end

  defp record_step(host, step, by, reason, now) do
    recovery = %{"step" => Atom.to_string(step), "at" => DateTime.to_iso8601(now), "by" => by, "reason" => reason}
    {:ok, host} = Store.update(Host, host.id, %{recovery: recovery}, now)
    payload = %{host_id: host.id, machine_id: host.machine_id, step: recovery["step"], by: by, reason: reason}
    payload = if step == :recreate, do: Map.put(payload, :lost_run_ids, run_ids_on(host.id)), else: payload
    {:ok, {host, step, reason}, [event("infrastructure.host_vm_recovery", payload, now)]}
  end

  defp send_step(host, step, reason) do
    {:ok, _id} = CommandStream.send(host.machine_id, %{type: "vm.#{step}", host_id: host.id, reason: reason})
    :ok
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
