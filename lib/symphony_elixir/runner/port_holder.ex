defmodule SymphonyElixir.Runner.PortHolder do
  @moduledoc """
  Which process listens on a TCP port of the host, so an app environment
  (`SymphonyElixir.Runner.AppEnvironment`) can name what holds the port its server needs, and tell a
  leftover of its own from a process it must never stop.

  `lookup/2` answers `{:ok, holder}` (its `pid`, its process group `pgid`, its `user` and its
  `command`), `:none` when nothing listens there, or `{:error, reason}` when it could not tell.
  Its backend depends on the platform:

    * **Linux** (`proc/2`): the run image has procps and no `lsof`. `/proc/net/tcp` and `tcp6` give
      the listening socket's inode, `/proc/<pid>/fd` the process holding it, and its `status` (Uid),
      `cmdline` and `stat` (the process group, field 5) the rest. The `/proc` root is an option.
    * **macOS** (`agent/2`): Seatbelt denies the runner any look at a process outside its sandbox,
      so it asks the host agent, `GET /run/port-holder?port=N` on the sandbox's agent socket, which
      runs `lsof` and `ps` outside the sandbox and answers the holder or `{"holder": null}`.
  """

  alias SymphonyElixir.Runner.AgentSocket

  @path "/run/port-holder"
  @listen "0A"

  @typedoc "A process listening on a port."
  @type holder :: %{pid: pos_integer(), pgid: pos_integer(), user: String.t(), command: String.t()}

  @type result :: {:ok, holder()} | :none | {:error, term()}

  @doc """
  The holder of `port` (see the moduledoc). Options: `agent_socket` (the host agent's socket, for
  the macOS backend), `proc_root` (`/proc` by default) and `os` (`:os.type/0`'s answer, which
  picks the backend).
  """
  @spec lookup(:inet.port_number(), keyword()) :: result()
  def lookup(port, options) do
    case Keyword.get_lazy(options, :os, &:os.type/0) do
      {:unix, :darwin} -> agent(port, Keyword.get(options, :agent_socket))
      _linux -> proc(port, Keyword.get(options, :proc_root, "/proc"))
    end
  end

  @doc "The holder of `port` as the host agent on `socket` names it (macOS)."
  @spec agent(:inet.port_number(), Path.t() | nil) :: result()
  def agent(_port, nil), do: {:error, :no_agent_socket}

  def agent(port, socket) do
    case AgentSocket.request(socket, "GET", "#{@path}?port=#{port}", nil) do
      {:ok, 200, body} -> decode(body)
      {:ok, status, body} -> {:error, {:port_holder_refused, status, String.trim(body)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Reads the host agent's answer: a holder, or `{\"holder\": null}` for none."
  @spec decode(binary()) :: result()
  def decode(body) do
    case Jason.decode(body) do
      {:ok, %{"holder" => nil}} -> :none
      {:ok, %{"pid" => pid, "pgid" => pgid} = holder} -> {:ok, holder(pid, pgid, holder)}
      _other -> {:error, {:port_holder_unreadable, body}}
    end
  end

  defp holder(pid, pgid, named), do: %{pid: pid, pgid: pgid, user: to_string(named["user"]), command: to_string(named["command"])}

  @doc "The holder of `port` read from the `/proc` tree at `root` (Linux)."
  @spec proc(:inet.port_number(), Path.t()) :: result()
  def proc(port, root) do
    with {:ok, inodes} <- listening_inodes(port, root),
         {:ok, pid} <- socket_owner(inodes, root) do
      {:ok, describe(pid, root)}
    end
  end

  defp listening_inodes(port, root) do
    hex = port |> Integer.to_string(16) |> String.pad_leading(4, "0")

    inodes =
      for table <- ["tcp", "tcp6"],
          {:ok, contents} <- [File.read(Path.join([root, "net", table]))],
          line <- contents |> String.split("\n", trim: true) |> Enum.drop(1),
          [_sl, local, _remote, @listen | rest] <- [String.split(line)],
          String.ends_with?(local, ":" <> hex),
          do: Enum.at(rest, 5)

    if inodes == [], do: :none, else: {:ok, MapSet.new(inodes, &"socket:[#{&1}]")}
  end

  defp socket_owner(sockets, root) do
    pids = root |> File.ls!() |> Enum.filter(&(&1 =~ ~r/^\d+$/)) |> Enum.sort_by(&String.to_integer/1)

    case Enum.find(pids, &holds?(&1, sockets, root)) do
      nil -> :none
      pid -> {:ok, pid}
    end
  end

  defp holds?(pid, sockets, root) do
    fd = Path.join([root, pid, "fd"])

    case File.ls(fd) do
      {:ok, names} -> Enum.any?(names, &MapSet.member?(sockets, read_link(Path.join(fd, &1))))
      {:error, _reason} -> false
    end
  end

  defp read_link(path) do
    case File.read_link(path) do
      {:ok, link} -> link
      {:error, _reason} -> nil
    end
  end

  defp describe(pid, root) do
    directory = Path.join(root, pid)
    status = read(Path.join(directory, "status"))
    stat = read(Path.join(directory, "stat"))
    # The command's name may hold spaces and parentheses: the fields start after its last `)`.
    [_state, _ppid, pgid | _rest] = (stat |> String.split(")") |> List.last() |> String.split()) ++ ["0", "0", "0"]
    uid = Regex.run(~r/^Uid:\s+(\d+)/m, status, capture: :all_but_first) |> List.wrap() |> List.first("")
    command = directory |> Path.join("cmdline") |> read() |> String.split(<<0>>, trim: true) |> Enum.join(" ")
    %{pid: String.to_integer(pid), pgid: String.to_integer(pgid), user: uid, command: command}
  end

  defp read(path) do
    case File.read(path) do
      {:ok, contents} -> contents
      {:error, _reason} -> ""
    end
  end
end
