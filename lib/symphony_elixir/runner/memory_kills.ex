defmodule SymphonyElixir.Runner.MemoryKills do
  @moduledoc """
  A command whose process the system killed because the sandbox used all of its memory fails with nothing that says so
  (an exit status of 137, or a tool's own words for a child it lost). `run/2` says it, as the last line of the command's
  output, from the sandbox's own count of such kills (cgroup v2's `memory.events`), never from the exit status: with the
  memory the sandbox is held to, and how many runs share the host's memory with it when the host's agent says so
  (`GET /run/memory-share` on its socket). A sandbox without a count (a macOS host's) says nothing.

  `split/1` takes that line back out of an output, for who tells why the command failed.
  """

  alias SymphonyElixir.Format
  alias SymphonyElixir.Runner.AgentSocket

  @cgroup "/sys/fs/cgroup"
  @memory_share_path "/run/memory-share"
  @agent_timeout_ms 5_000
  @line_start "The system stopped a process of this command for memory: "
  @last_line ~r/\n\nThe system stopped a process of this command for memory: ([^\n]+)\.\n\z/

  @typedoc "How a command ended, as `SymphonyElixir.Workspace.run_step_command/5` answers it."
  @type command_result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()}

  @doc """
  Runs `command` and answers its result, a failed one saying so when the system killed a process for its memory
  meanwhile. Options: `agent_socket`, the host agent's (none by default), and `cgroup`, the folder of the sandbox's own
  (`#{@cgroup}`).
  """
  @spec run((-> command_result()), keyword()) :: command_result()
  def run(command, options \\ []) when is_function(command, 0) do
    cgroup = Keyword.get(options, :cgroup, @cgroup)
    before = count_kills(cgroup)

    case command.() do
      {:ok, {output, status}} when status != 0 ->
        said = if before && count_kills(cgroup) > before, do: "\n\n#{@line_start}#{describe_memory(cgroup, options[:agent_socket])}.\n", else: ""
        {:ok, {output <> said, status}}

      result ->
        result
    end
  end

  @doc """
  The `output` of a command `run/2` ran without the line it added, and what that line says of the memory ("this run may
  use 2,918 MB while 2 tickets run on this host"); nil for a command nothing was killed of.
  """
  @spec split(String.t()) :: {String.t(), String.t() | nil}
  def split(output) do
    case Regex.run(@last_line, output) do
      [line, memory] -> {binary_part(output, 0, byte_size(output) - byte_size(line)), memory}
      nil -> {output, nil}
    end
  end

  @doc "Whether `line` is the one `run/2` adds."
  @spec memory_line?(String.t()) :: boolean()
  def memory_line?(line), do: String.starts_with?(line, @line_start)

  defp count_kills(cgroup) do
    with {:ok, events} <- File.read(Path.join(cgroup, "memory.events")),
         [_line, count] <- Regex.run(~r/^oom_kill (\d+)$/m, events) do
      String.to_integer(count)
    else
      _unknown -> nil
    end
  end

  defp describe_memory(cgroup, agent_socket) do
    with {:ok, limit} <- File.read(Path.join(cgroup, "memory.max")),
         {bytes, _line_end} <- Integer.parse(limit) do
      "this run may use #{Format.format_count(div(bytes, 1024 * 1024))} MB#{agent_socket |> read_going_runs() |> describe_sharing()}"
    else
      _unlimited -> "this run used all the memory it has"
    end
  end

  # An agent from before it said so, or one that does not answer, leaves the runs out.
  defp read_going_runs(agent_socket) do
    options = [timeout_ms: @agent_timeout_ms]

    with {:ok, 200, body} <- AgentSocket.request(agent_socket, "GET", @memory_share_path, nil, options),
         {:ok, %{"going_runs" => count}} <- Jason.decode(body) do
      count
    else
      _not_said -> nil
    end
  end

  defp describe_sharing(1), do: ", alone on this host"
  defp describe_sharing(count) when is_integer(count) and count > 1, do: " while #{count} tickets run on this host"
  defp describe_sharing(_not_said), do: ""
end
