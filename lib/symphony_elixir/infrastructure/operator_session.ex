defmodule SymphonyElixir.Infrastructure.OperatorSession do
  @moduledoc """
  A person's session on a host, as root (`symphony host ssh`): for an operator's hand on it, never how
  Symphony itself deploys.

  On a macOS host VM it is SSH, through `sudo`. Symphony does not carry it: the CLI runs the system's `ssh` with what `start/4` answers,
  the VM's address (its machine's last report), its SSH host key (its own agent's last report, so a
  recreated VM needs no trust on first use) and the file of Symphony's key
  (`SymphonyElixir.Infrastructure.OperatorKey`), never the key.

  A Linux host sits behind its machine's NAT and takes no connection, so a session there is one command,
  never a shell, and Symphony carries it: down the host agent's command stream, with its streams through
  `SymphonyElixir.Infrastructure.HostCommand`, for 30 minutes unless the person gives another limit (a day at
  most). Its end is recorded by that module, with why (`cause`) when the command did not end by itself.

  Each use is on the infrastructure ledger, on its host: `infrastructure.operator_session_started`
  (who, and the command as given or `interactive`) is written by the call that answers the
  connection, so there is no session without its record, and `infrastructure.operator_session_ended`
  with the exit status (`finish/3`). The end is missing when the launcher was killed or Symphony
  could not be reached: such a session has no recorded end, which does not say it is open. The command's text is kept as it is: a secret does not belong
  in one.

  A refusal is `{:operator_session_refused, sentence}`, the sentence a person reads. A Mac's VM that no
  longer reports is not refused: that is when a person needs the session. A Linux host whose agent is
  not connected, or is older than host commands, is.
  """

  alias SymphonyElixir.{HostSsh, Infrastructure, TicketEvents}
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, Host, HostCommand, HostVmReports, OperatorKey, Store}

  @user "symphony-operator"
  @interactive "interactive"
  @command_max 10_000
  @person_max 200
  @linux_architectures ~w(amd64 arm64)
  @usual_limit_seconds 1_800
  @limit_max_seconds 86_400
  @started "infrastructure.operator_session_started"
  @ended "infrastructure.operator_session_ended"
  # In place of the access of a VM being made, until its agent reports it.
  @awaited %{"awaited" => true}
  @key_pattern ~r/\A(ssh-ed25519 [A-Za-z0-9+\/]+=*)(?: |\z)/

  @typedoc "What the CLI runs `ssh` with. `key_file` is a path on the machine Symphony runs on."
  @type connection :: %{
          session_id: String.t(),
          host_id: String.t(),
          name: String.t(),
          address: String.t(),
          user: String.t(),
          host_key: String.t(),
          key_file: Path.t()
        }

  @typedoc "A command Symphony carries to a Linux host: the CLI runs its streams through Symphony."
  @type carried :: %{
          session_id: String.t(),
          host_id: String.t(),
          name: String.t(),
          carried: true,
          time_limit_seconds: pos_integer()
        }

  @doc """
  Records that `person` opens a session on the host named `wanted` (its id, its name, or its name
  with its machine's: `symphony-host (tony-mac)`) to run `command` (nil: an interactive one), and
  answers how to reach it; on a Linux host, starts the command, for `time_limit_seconds` at most.
  """
  @spec start(String.t(), String.t() | nil, String.t(), DateTime.t(), pos_integer() | nil) ::
          {:ok, connection() | carried()} | {:error, term()}
  def start(wanted, command, person, %DateTime{} = now, time_limit_seconds) when is_binary(wanted) and is_binary(person) do
    with :ok <- recordable("command", command || @interactive, @command_max),
         :ok <- recordable("person", person, @person_max) do
      if linux?(wanted),
        do: start_carried(wanted, command, person, now, time_limit_seconds),
        else: start_ssh(wanted, command, person, now, time_limit_seconds)
    end
  end

  defp linux?(wanted) do
    Store.read(fn -> match?({:ok, %{agent_arch: arch}} when arch in @linux_architectures, find(Store.all(Host), wanted)) end)
  end

  defp start_carried(wanted, command, person, now, time_limit_seconds) do
    with {:ok, time_limit_seconds} <- time_limit(time_limit_seconds),
         {:ok, carried, _events} <- Store.write(fn -> record_carried(wanted, command, person, time_limit_seconds, now) end) do
      request = carried |> Map.take([:session_id, :host_id, :time_limit_seconds]) |> Map.put(:command, command)

      case HostCommand.start(request) do
        :ok -> {:ok, carried}
        {:error, cause} -> refuse(cause)
      end
    end
  end

  defp time_limit(nil), do: {:ok, @usual_limit_seconds}
  defp time_limit(seconds) when is_integer(seconds) and seconds in 1..@limit_max_seconds, do: {:ok, seconds}
  defp time_limit(_seconds), do: refuse("The time limit is from 1 second to 24 hours.")

  defp record_carried(wanted, command, person, time_limit_seconds, now) do
    hosts = Store.all(Host)

    with {:ok, host} <- find(hosts, wanted),
         name = full_name(host, hosts),
         :ok <- takes_commands(host, name, command) do
      session_id = Entity.new_id("ssh", now)
      payload = %{host_id: host.id, session_id: session_id, person: person, command: command}
      carried = %{session_id: session_id, host_id: host.id, name: name, carried: true, time_limit_seconds: time_limit_seconds}
      {:ok, carried, [event(@started, payload, now)]}
    end
  end

  defp takes_commands(host, name, command) do
    cond do
      command == nil ->
        refuse("#{name} is a Linux host, which takes one command at a time, not a shell: symphony host ssh #{inspect(host.id)} -- <command>.")

      command == HostSsh.screenshot_command() ->
        refuse("#{name} is a Linux host with no desktop to take a picture of.")

      get_in(Map.get(host, :last_report) || %{}, ["host_commands"]) != true ->
        refuse("#{name}'s agent is older than host commands: update the agent. It updates itself once the host has no run going.")

      not CommandStream.connected?(host.id) ->
        refuse("#{name}'s agent is not connected to Symphony (it last reported at #{host.last_reported_at}): try again once it is.")

      true ->
        :ok
    end
  end

  @doc """
  Records that `person` opens a live session of `kind` (`shell` or `watch`, `SymphonyElixir.Infrastructure.VmSession`)
  on the VM named `wanted`, and answers its id, the VM's id and its name. Only a VM whose agent is connected and
  carries live sessions takes one, and only a Mac's VM a watch: a Linux VM's QA pass shows its evidence pictures.
  A Mac that gives each ticket a VM of its own takes one in the VM of a run that is on it: `run_host_id` is the host
  of the run the session is opened from, nil when it is opened from none.
  """
  @spec start_vm_session(String.t(), String.t(), String.t(), String.t() | nil, DateTime.t()) ::
          {:ok, %{session_id: String.t(), host_id: String.t(), name: String.t()}} | {:error, term()}
  def start_vm_session(wanted, kind, person, run_host_id, %DateTime{} = now) when is_binary(wanted) do
    with :ok <- recordable("person", person, @person_max),
         {:ok, opened, _events} <- Store.write(fn -> record_vm_session(wanted, kind, person, run_host_id, now) end) do
      {:ok, opened}
    end
  end

  defp record_vm_session(wanted, kind, person, run_host_id, now) do
    hosts = Store.all(Host)

    with {:ok, host} <- find(hosts, wanted),
         name = full_name(host, hosts),
         :ok <- in_a_vm(host, name, run_host_id),
         :ok <- takes_vm_sessions(host, name, kind) do
      session_id = Entity.new_id("vms", now)
      payload = %{host_id: host.id, session_id: session_id, person: person, command: kind, kind: kind}
      {:ok, %{session_id: session_id, host_id: host.id, name: name}, [event(@started, payload, now)]}
    end
  end

  defp in_a_vm(%{kind: "machine", id: id}, _name, id), do: :ok

  defp in_a_vm(%{kind: "machine"} = machine, name, _run_host_id) do
    if carries_vm_sessions?(machine),
      do: refuse("#{name} gives each ticket a VM of its own: open the session with the ticket's name, while a run of it goes on."),
      else: refuse("#{name} is a machine: a session opens on one of its VMs.")
  end

  defp in_a_vm(_host, _name, _run_host_id), do: :ok

  defp carries_vm_sessions?(host), do: get_in(Map.get(host, :last_report) || %{}, ["vm_sessions"]) == true

  defp takes_vm_sessions(host, name, kind) do
    cond do
      kind == "watch" and Map.get(host, :agent_arch) != "darwin-arm64" ->
        refuse("#{name} is not a Mac's VM: its desktop is not watched live. A Linux VM's QA pass shows its latest pictures.")

      not carries_vm_sessions?(host) ->
        refuse("#{name}'s agent is older than live sessions: update the agent. It updates itself once the VM has no run going.")

      not CommandStream.connected?(host.id) ->
        refuse("#{name}'s agent is not connected to Symphony (it last reported at #{host.last_reported_at}): try again once it is.")

      true ->
        :ok
    end
  end

  defp start_ssh(_wanted, _command, _person, _now, time_limit_seconds) when time_limit_seconds != nil,
    do: refuse("Only a command on a Linux host takes a time limit.")

  defp start_ssh(wanted, command, person, now, nil) do
    with {:ok, public_key} <- OperatorKey.public_key(),
         {:ok, connection, _events} <- Store.write(fn -> record_start(wanted, command || @interactive, person, public_key, now) end) do
      {:ok, connection}
    end
  end

  @doc "Records that session `session_id` ended with `exit_status`, once, and `cause` when its command did not end by itself."
  @spec finish(String.t(), non_neg_integer(), DateTime.t(), String.t() | nil) :: :ok | {:error, term()}
  def finish(session_id, exit_status, %DateTime{} = now, cause \\ nil) when is_binary(session_id) and is_integer(exit_status) and exit_status >= 0 do
    with {:ok, :ok, _events} <- Store.write(fn -> record_end(session_id, exit_status, cause, now) end), do: :ok
  end

  @typedoc """
  A session as its records say it. Without a recorded end (`end_recorded` false, `ended_at` and
  `exit_status` nil) it may be open, or over: the launcher was killed before it recorded the end.
  """
  @type session :: %{
          session_id: String.t(),
          host_id: String.t(),
          person: String.t(),
          command: String.t(),
          started_at: DateTime.t(),
          end_recorded: boolean(),
          ended_at: DateTime.t() | nil,
          exit_status: non_neg_integer() | nil,
          cause: String.t() | nil
        }

  @doc "Every session on the ledger, the latest first."
  @spec list() :: [session()]
  def list do
    events = Infrastructure.events()
    ends = for %{type: @ended} = event <- events, into: %{}, do: {event.payload.session_id, event}

    for(%{type: @started} = event <- events, do: session(event, ends[event.payload.session_id])) |> Enum.reverse()
  end

  defp session(started, ended) do
    started.payload
    |> Map.take([:session_id, :host_id, :person, :command])
    |> Map.merge(%{started_at: started.at, end_recorded: ended != nil, ended_at: ended && ended.at, exit_status: ended && ended.payload.exit_status, cause: ended && Map.get(ended.payload, :cause)})
  end

  @doc """
  What a host's report says of its SSH access (`operator_access`), as `last_report` keeps it: whether
  its provisioning made the user, the public key it lets in, its SSH host key and why one could not
  be read; nil for a host that says nothing of it (not a Mac, or an agent from before it).
  """
  @spec read_report(term()) :: map() | nil
  def read_report(%{} = access) do
    texts = for field <- ~w(authorized_key host_key error), value = access[field], is_binary(value), value != "", into: %{}, do: {field, value}
    Map.put(texts, "provisioned", access["provisioned"] == true)
  end

  def read_report(_access), do: nil

  @doc """
  `last_report` of a host VM that is being made again, or whose new agent just enrolled: the access its
  old VM reported is not the new one's, which its agent has yet to report.
  """
  @spec forget_access(map() | nil) :: map() | nil
  def forget_access(nil), do: nil
  def forget_access(last_report), do: Map.put(last_report, "operator_access", @awaited)

  @doc """
  The access of `host` that counts of what its agent `reported`, the agent having started at
  `agent_started_at`. While the host awaits the agent its last script enrols
  (`operator_access_token_id`), only an agent started after that script was minted counts: the old
  VM's, running since before, is about to go. It starts again when the old VM was kept (its
  recreate failed), and then its access is the host's.
  """
  @spec accept_report(map(), map() | nil, String.t() | nil) :: map() | nil
  def accept_report(host, reported, agent_started_at) do
    awaited? = Map.get(host, :operator_access_token_id) != nil
    if awaited? and not started_after?(agent_started_at, Map.get(host, :operator_access_minted_at)), do: @awaited, else: reported
  end

  defp started_after?(agent_started_at, minted_at) when is_binary(agent_started_at) and is_binary(minted_at) do
    with {:ok, started, _offset} <- DateTime.from_iso8601(agent_started_at),
         {:ok, minted, _offset} <- DateTime.from_iso8601(minted_at) do
      DateTime.compare(started, minted) == :gt
    else
      {:error, _not_a_time} -> false
    end
  end

  defp started_after?(_agent_started_at, _minted_at), do: false

  defp recordable(what, text, max) do
    cond do
      String.trim(text) == "" -> refuse("The #{what} is empty.")
      not String.valid?(text) -> refuse("The #{what} is not UTF-8 text, so it can't be recorded.")
      String.length(text) > max -> refuse("The #{what} is longer than the #{max} characters the ledger records.")
      true -> :ok
    end
  end

  defp record_start(wanted, command, person, public_key, now) do
    hosts = Store.all(Host)

    with {:ok, host} <- find(hosts, wanted),
         name = full_name(host, hosts),
         :ok <- mac_host_vm(host, name, hosts),
         {:ok, address} <- address(host, name, hosts),
         {:ok, host_key} <- host_key(host, name, public_key) do
      session_id = Entity.new_id("ssh", now)
      payload = %{host_id: host.id, session_id: session_id, person: person, command: command}

      {:ok,
       %{
         session_id: session_id,
         host_id: host.id,
         name: name,
         address: address,
         user: @user,
         host_key: host_key,
         key_file: OperatorKey.private_key_file()
       }, [event(@started, payload, now)]}
    end
  end

  defp record_end(session_id, exit_status, cause, now) do
    case Enum.find(list(), &(&1.session_id == session_id)) do
      nil -> {:error, {:not_found, session_id}}
      %{ended_at: nil, host_id: host_id} -> {:ok, :ok, [ended(host_id, session_id, exit_status, cause, now)]}
      _ended -> refuse("That session's end is already recorded.")
    end
  end

  defp ended(host_id, session_id, exit_status, cause, now) do
    payload = %{host_id: host_id, session_id: session_id, exit_status: exit_status}
    event(@ended, if(cause, do: Map.put(payload, :cause, String.slice(cause, 0, 500)), else: payload), now)
  end

  defp find(hosts, wanted) do
    case Enum.filter(hosts, &(wanted in [&1.id, Map.get(&1, :name), full_name(&1, hosts)])) do
      [host] -> {:ok, host}
      [] -> refuse("Symphony knows no host #{inspect(wanted)}. #{known(hosts)}")
      several -> refuse("More than one host is named #{inspect(wanted)}: use the id of one of #{listed(several, hosts)}.")
    end
  end

  defp known(hosts) do
    case Enum.filter(hosts, &Map.get(&1, :machine_id)) do
      [] -> "It has no host VM yet."
      host_vms -> "Its host VMs are #{listed(host_vms, hosts)}."
    end
  end

  defp listed(several, hosts), do: Enum.map_join(several, ", ", &"#{full_name(&1, hosts)} [#{&1.id}]")

  defp full_name(host, hosts) do
    case Enum.find(hosts, &(&1.id == Map.get(host, :machine_id))) do
      nil -> Map.get(host, :name) || host.id
      machine -> "#{Map.get(host, :name)} (#{Map.get(machine, :name)})"
    end
  end

  defp mac_host_vm(%{kind: "machine"} = machine, name, hosts) do
    case Enum.filter(hosts, &(Map.get(&1, :machine_id) == machine.id)) do
      [] -> refuse("#{name} is a machine with no host VM: a session opens on a host VM.")
      [host_vm] -> refuse("#{name} is a machine: a session opens on its host VM, #{listed([host_vm], hosts)}.")
      host_vms -> refuse("#{name} is a machine: a session opens on one of its host VMs, #{listed(host_vms, hosts)}.")
    end
  end

  defp mac_host_vm(%{agent_arch: arch}, name, _hosts) when is_binary(arch) and arch != "darwin-arm64",
    do: refuse("#{name} is neither a Mac's host VM nor a Linux host: Symphony opens sessions on those only.")

  defp mac_host_vm(_host, _name, _hosts), do: :ok

  defp address(%{recovery: %{"step" => "recreate"} = recovery}, name, _hosts) when not is_map_key(recovery, "failed"),
    do: refuse("#{name} is being recreated: try again once it reports.")

  defp address(host, name, hosts) do
    machine = Enum.find(hosts, &(&1.id == Map.get(host, :machine_id)))
    host_vm = HostVmReports.of_host(machine || %{}, host) || %{}
    state = host_vm["state"]
    address = host_vm["address"]

    cond do
      machine == nil -> refuse("#{name} runs on no machine Symphony knows, so Symphony has no address for it.")
      is_binary(state) and state != "Running" -> refuse("#{name} is not running: its machine says the VM is #{inspect(state)}.")
      ip_address?(address) -> {:ok, address}
      true -> refuse("#{name} has no address yet: its machine has reported none for the VM.")
    end
  end

  # The address goes on ssh's command line and in its known hosts: an IP address and nothing else.
  defp ip_address?(address), do: is_binary(address) and match?({:ok, _address}, address |> String.to_charlist() |> :inet.parse_strict_address())

  defp host_key(host, name, public_key) do
    with {:ok, access} <- reported_access(Map.get(host, :last_report), name) do
      host_key = key(access["host_key"])
      own_key = key(public_key)

      cond do
        host_key == nil -> refuse("#{name} reported no SSH host key Symphony can pin: recreate it.")
        own_key == nil or key(access["authorized_key"]) != own_key -> refuse("#{name} lets in another key than this Symphony's: recreate it.")
        true -> {:ok, host_key}
      end
    end
  end

  defp reported_access(nil, name), do: refuse("#{name} has not reported its SSH host key yet: try again once its agent reports.")
  defp reported_access(%{"operator_access" => %{"awaited" => true}}, name), do: reported_access(nil, name)
  defp reported_access(%{"operator_access" => %{"error" => why}}, name), do: refuse("#{name} could not read its own SSH access: #{why}")
  defp reported_access(%{"operator_access" => %{"provisioned" => true} = access}, _name), do: {:ok, access}

  defp reported_access(_before_it, name),
    do: refuse("#{name} was made before Symphony gave its host VMs SSH access: recreate it.")

  # The key with its type and without its comment; nil for anything that is not one ed25519 key.
  defp key(text) when is_binary(text) do
    case Regex.run(@key_pattern, text) do
      [_line, key] -> key
      nil -> nil
    end
  end

  defp key(_text), do: nil

  defp refuse(sentence), do: {:error, {:operator_session_refused, sentence}}

  defp event(type, payload, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, payload, at: now)
    event
  end
end
