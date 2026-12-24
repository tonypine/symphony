defmodule SymphonyElixir.Infrastructure.CommandStream do
  @moduledoc """
  What Symphony sends each host's agent, by host id, kept until the agent acks it. The agent holds
  its stream open on the agent channel (`GET /agent/commands`,
  `SymphonyElixirWeb.AgentCommandStreamController`) and acks each command once its driver accepted
  it (`POST /agent/commands/:id/ack`).

  A command is a map with a `type` (`run.start`, `run.stop`, `run.remove`, `run.steer`, `answer` or `question.ended`), the
  `run_id` it is for, and the fields its type needs; or, to a machine, `vm.restart`, `vm.recreate`, `vm.stop` or
  `vm.start` or `vm.delete` with the `host_id` and `name` of the host VM it is for and the `reason`, or `vm.reconfigure` with that VM's
  new `cpu_cores`, `memory_gb` and `disk_gb`, each as `named_vm.*` for any VM but the machine's first
  (`SymphonyElixir.Infrastructure.HostVm`); or, to any host's
  agent, `agent.update` with its own `host_id`, the `arch` and the `sha256` of the build to run
  and the `waiting_runs` that wait on a person's answer (`SymphonyElixir.Infrastructure.AgentUpdate`), or `agent.address` with its own `host_id` and the
  `url` of the agent channel at Symphony's new address (`SymphonyElixir.Infrastructure.Address`), or
  `host.command`, a person's command to run on the host (`SymphonyElixir.Infrastructure.HostCommand`), or
  `session.open`, a person's live session on it, whose bytes go on connections of its own
  (`SymphonyElixir.Infrastructure.VmSession`), or
  `environments.changed`, what its manifest holds changed, or `host.read_projects` and `host.read_passwords`,
  a reading of it (`SymphonyElixir.Infrastructure.HostReading`), or `data.copy`, its side of a copy of a site's data to
  another host (`SymphonyElixir.Infrastructure.DataCopy`), or, to a Mac, `job_vm.keep` with the `repositories` whose job VM
  stays while idle (`SymphonyElixir.GitHubRunners`) and `job_vm.delete` with the `repository`, `name` and `made_at` of the
  job VM a person deletes (`SymphonyElixir.Infrastructure.MacosVms`). `send/3` gives it an id, keeps it, and hands it
  to the host's stream at once when one is connected. `connect/3` makes the calling process the
  host's stream: it returns the commands not yet acked, in order, after the `Last-Event-ID` the
  agent resumes from, and from then on the process receives `{CommandStream, :command, command}`
  for each command sent. A second connection of the same host replaces the first, which receives
  `{CommandStream, :replaced}`. A command sent again while the same one waits for its ack is kept
  once.

  Ids rise per host, and start from the clock in microseconds, so a restart's ids stay above the
  ones the agent saw before it. The commands are kept in memory: a restart loses the ones not yet
  acked. A `run.remove` the agent acked is remembered by its run (`removal/3`), with the first report that listed its sandbox
  since (`removal_listed/4`), in memory too, so a removal the host
  took is told from one that was lost with a restart. Answers and steers survive it, as the stored answers and pending steers they are
  (`SymphonyElixir.RemoteRuns.Control.connect/2`, `SymphonyElixir.RemoteRuns.Control.resend_pending_steers/0`).
  """

  use GenServer

  import Kernel, except: [send: 2]

  @run_types ~w(run.start run.stop run.remove run.steer answer question.ended)
  @vm_types for prefix <- ~w(vm named_vm), step <- ~w(create restart recreate reconfigure stop start delete), do: "#{prefix}.#{step}"
  @host_types @vm_types ++
                ~w(agent.update agent.address host.command session.open environments.changed host.read_projects host.read_passwords data.copy github_runner.start github_runner.stop job_vm.keep job_vm.delete)

  @typedoc "A command as it is kept and sent: its id with the fields it was sent with."
  @type command :: %{
          required(:id) => pos_integer(),
          required(:type) => String.t(),
          optional(:run_id) => String.t(),
          optional(:host_id) => String.t(),
          optional(atom()) => term()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options \\ []), do: GenServer.start_link(__MODULE__, :ok, name: Keyword.get(options, :name, __MODULE__))

  @doc "Keeps `command` for `host_id` until its agent acks it, and sends it now when the host's stream is connected."
  @spec send(String.t(), map(), GenServer.server()) :: {:ok, pos_integer()} | {:error, :invalid_command}
  def send(host_id, command, server \\ __MODULE__) when is_binary(host_id) do
    if valid?(command), do: GenServer.call(server, {:send, host_id, command}), else: {:error, :invalid_command}
  end

  @doc """
  Makes the calling process `host_id`'s stream: the commands not yet acked whose id is above
  `last_event_id` (all of them when nil), in order.
  """
  @spec connect(String.t(), integer() | nil, GenServer.server()) :: {:ok, [command()]}
  def connect(host_id, last_event_id, server \\ __MODULE__) when is_binary(host_id),
    do: GenServer.call(server, {:connect, host_id, last_event_id || 0})

  @doc "Ends the calling process's connection as `host_id`'s stream; another process's stays."
  @spec disconnect(String.t(), GenServer.server()) :: :ok
  def disconnect(host_id, server \\ __MODULE__) when is_binary(host_id), do: GenServer.call(server, {:disconnect, host_id})

  @doc "Whether `host_id`'s stream is connected."
  @spec connected?(String.t(), GenServer.server()) :: boolean()
  def connected?(host_id, server \\ __MODULE__) when is_binary(host_id), do: GenServer.call(server, {:connected?, host_id})

  @doc "Forgets command `command_id` of `host_id`, which its agent acked: the command, or `:not_found`."
  @spec ack(String.t(), integer(), GenServer.server()) :: {:ok, command()} | {:error, :not_found}
  def ack(host_id, command_id, server \\ __MODULE__) when is_binary(host_id) and is_integer(command_id),
    do: GenServer.call(server, {:ack, host_id, command_id})

  @doc "Forgets the commands of `type` `host_id`'s agent has not acked: they are no longer wanted."
  @spec withdraw(String.t(), String.t()) :: :ok
  def withdraw(host_id, type) when is_binary(host_id) and is_binary(type),
    do: GenServer.call(__MODULE__, {:withdraw, host_id, &(&1.type == type)})

  @doc "Forgets the commands of `type` about the host VM `vm_host_id` that machine `machine_id`'s agent has not acked; another VM's stay."
  @spec withdraw(String.t(), String.t(), String.t()) :: :ok
  def withdraw(machine_id, type, vm_host_id) when is_binary(machine_id) and is_binary(type) and is_binary(vm_host_id),
    do: GenServer.call(__MODULE__, {:withdraw, machine_id, &(&1.type == type and Map.get(&1, :host_id) == vm_host_id)})

  @doc "Whether a command of `type` for run `run_id` waits for `host_id`'s agent to ack it."
  @spec pending?(String.t(), String.t(), String.t(), GenServer.server()) :: boolean()
  def pending?(host_id, run_id, type, server \\ __MODULE__) when is_binary(host_id) and is_binary(run_id) and is_binary(type),
    do: GenServer.call(server, {:pending?, host_id, run_id, type})

  @typedoc """
  How a `run.remove` stands with its host's agent: it waits for its ack, the agent acked it (with when a report of the
  host first listed the run's sandbox since, nil while none did), or this stream holds neither.
  """
  @type removal :: :pending | {:acked, DateTime.t() | nil} | :lost

  @doc """
  How the `run.remove` of run `run_id` stands with `host_id`'s agent: `:pending` while it waits for its ack,
  `{:acked, first_listed_at}` once the agent acked it (`removal_listed/4`), `:lost` when this stream holds neither (it was
  never sent, or a restart lost it).
  """
  @spec removal(String.t(), String.t(), GenServer.server()) :: removal()
  def removal(host_id, run_id, server \\ __MODULE__) when is_binary(host_id) and is_binary(run_id),
    do: GenServer.call(server, {:removal, host_id, run_id})

  @doc """
  Notes that the report of `host_id` taken at `listed_at` lists the sandbox of run `run_id`, whose removal its agent
  acked: the first such report since the ack is kept, a later one changes nothing. The agent reads its sandboxes before it
  sends a report, so the first report after an ack may be older than the removal; only a later one says the sandbox
  is still there (`SymphonyElixir.RemoteRuns.SandboxRemoval`). Nothing for a removal that was not acked.
  """
  @spec removal_listed(String.t(), String.t(), DateTime.t(), GenServer.server()) :: :ok
  def removal_listed(host_id, run_id, %DateTime{} = listed_at, server \\ __MODULE__) when is_binary(host_id) and is_binary(run_id),
    do: GenServer.call(server, {:removal_listed, host_id, run_id, listed_at})

  defp valid?(%{type: type, run_id: run_id}) when type in @run_types and is_binary(run_id), do: run_id != ""
  defp valid?(%{type: type, host_id: host_id}) when type in @host_types and is_binary(host_id), do: host_id != ""
  defp valid?(_command), do: false

  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call({:send, host_id, command}, _from, hosts) do
    host = host(hosts, host_id)

    case Enum.find(host.pending, &(Map.delete(&1, :id) == command)) do
      %{id: id} ->
        {:reply, {:ok, id}, hosts}

      nil ->
        id = max(host.last_id + 1, System.os_time(:microsecond))
        command = Map.put(command, :id, id)
        notify(host.stream, {:command, command})
        {:reply, {:ok, id}, Map.put(hosts, host_id, %{host | last_id: id, pending: host.pending ++ [command]})}
    end
  end

  def handle_call({:connect, host_id, last_event_id}, {pid, _tag}, hosts) do
    host = host(hosts, host_id)
    host = %{drop_stream(host, pid) | stream: {pid, Process.monitor(pid)}}
    {:reply, {:ok, Enum.filter(host.pending, &(&1.id > last_event_id))}, Map.put(hosts, host_id, host)}
  end

  def handle_call({:disconnect, host_id}, {pid, _tag}, hosts) do
    case hosts do
      %{^host_id => %{stream: {^pid, ref}} = host} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, Map.put(hosts, host_id, %{host | stream: nil})}

      _other ->
        {:reply, :ok, hosts}
    end
  end

  def handle_call({:connected?, host_id}, _from, hosts), do: {:reply, host(hosts, host_id).stream != nil, hosts}

  def handle_call({:pending?, host_id, run_id, type}, _from, hosts),
    do: {:reply, Enum.any?(host(hosts, host_id).pending, &match?(%{type: ^type, run_id: ^run_id}, &1)), hosts}

  def handle_call({:removal, host_id, run_id}, _from, hosts) do
    host = host(hosts, host_id)

    standing =
      cond do
        Enum.any?(host.pending, &match?(%{type: "run.remove", run_id: ^run_id}, &1)) -> :pending
        is_map_key(host.removed, run_id) -> {:acked, host.removed[run_id]}
        true -> :lost
      end

    {:reply, standing, hosts}
  end

  def handle_call({:removal_listed, host_id, run_id, listed_at}, _from, hosts) do
    case host(hosts, host_id) do
      %{removed: %{^run_id => nil} = removed} = host -> {:reply, :ok, Map.put(hosts, host_id, %{host | removed: %{removed | run_id => listed_at}})}
      _not_acked_or_listed_before -> {:reply, :ok, hosts}
    end
  end

  def handle_call({:withdraw, host_id, withdrawn?}, _from, hosts) do
    host = host(hosts, host_id)
    {:reply, :ok, Map.put(hosts, host_id, %{host | pending: Enum.reject(host.pending, withdrawn?)})}
  end

  def handle_call({:ack, host_id, command_id}, _from, hosts) do
    host = host(hosts, host_id)

    case Enum.split_with(host.pending, &(&1.id == command_id)) do
      {[command], pending} -> {:reply, {:ok, command}, Map.put(hosts, host_id, acked(%{host | pending: pending}, command))}
      {[], _pending} -> {:reply, {:error, :not_found}, hosts}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, hosts) do
    {:noreply, Map.new(hosts, fn {host_id, host} -> {host_id, forget_stream(host, ref)} end)}
  end

  defp forget_stream(%{stream: {_pid, ref}} = host, ref), do: %{host | stream: nil}
  defp forget_stream(host, _ref), do: host

  defp drop_stream(%{stream: {pid, ref}} = host, connecting) do
    Process.demonitor(ref, [:flush])
    if pid != connecting, do: Kernel.send(pid, {__MODULE__, :replaced})
    %{host | stream: nil}
  end

  defp drop_stream(host, _connecting), do: host

  defp notify({pid, _ref}, message), do: Kernel.send(pid, Tuple.insert_at(message, 0, __MODULE__))
  defp notify(nil, _message), do: :ok

  defp acked(host, %{type: "run.remove", run_id: run_id}), do: %{host | removed: Map.put(host.removed, run_id, nil)}
  defp acked(host, _command), do: host

  defp host(hosts, host_id), do: Map.get(hosts, host_id, %{last_id: 0, pending: [], stream: nil, removed: %{}})
end
