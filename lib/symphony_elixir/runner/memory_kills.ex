defmodule SymphonyElixir.Runner.MemoryKills do
  @moduledoc """
  A command whose process the system killed for memory fails with nothing that says so
  (an exit status of 137, or a tool's own words for a child it lost). `run/2` says it, as the last line of the command's
  output, from the sandbox's own count of such kills (cgroup v2's `memory.events`), never from the exit status: with what
  the run used and, when the host's agent says so (`GET /run/memory` on its socket), what is guaranteed to it and how many
  runs share the host's memory. It is what a run alone on its host reads: beside others, the one stopped ends whole, and
  its loss says it (`SymphonyElixir.RemoteRuns.RunnerLoss`). A sandbox without a count (a macOS host's) says nothing.

  `split/1` takes that line back out of an output, for who tells why the command failed.
  """

  alias SymphonyElixir.Format
  alias SymphonyElixir.Runner.AgentSocket

  @cgroup "/sys/fs/cgroup"
  @memory_path "/run/memory"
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
  The `output` of a command `run/2` ran without the line it added, and what that line says of the memory ("this host ran
  out of memory for its runs: this one, alone there, used 7,884 MB and is guaranteed 3,072 MB"); nil for a command nothing was killed of.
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

  @doc """
  What a run stopped for memory used, and what is guaranteed to it when its host says so ("used 5,210 MB and is guaranteed
  3,072 MB").
  """
  @spec describe_use(pos_integer(), pos_integer() | nil) :: String.t()
  def describe_use(used_mb, guaranteed_mb) when is_integer(guaranteed_mb) and guaranteed_mb > 0,
    do: "used #{Format.format_count(used_mb)} MB and is guaranteed #{Format.format_count(guaranteed_mb)} MB"

  def describe_use(used_mb, _not_said), do: "used #{Format.format_count(used_mb)} MB"

  defp describe_memory(cgroup, agent_socket) do
    with {:ok, limit} <- File.read(Path.join(cgroup, "memory.max")),
         {bytes, _line_end} <- Integer.parse(limit) do
      describe_limit(div(bytes, 1024 * 1024), read_sharing(agent_socket))
    else
      _unlimited -> "this run used all the memory it has"
    end
  end

  # On a host whose runs share its memory, a run's limit is all the host has for it beside the others.
  defp describe_limit(limit_mb, %{going_runs: count, guaranteed_mb: guaranteed_mb}) when is_integer(guaranteed_mb) and guaranteed_mb > 0,
    do: "this host ran out of memory for its runs: this one, #{describe_sharing(count)}, #{describe_use(limit_mb, guaranteed_mb)}"

  defp describe_limit(limit_mb, _not_shared), do: "this run may use #{Format.format_count(limit_mb)} MB"

  # An agent that shares nothing between its runs, does not say so, or does not answer: the limit is the run's own.
  defp read_sharing(agent_socket) do
    options = [timeout_ms: @agent_timeout_ms]

    with {:ok, 200, body} <- AgentSocket.request(agent_socket, "GET", @memory_path, nil, options),
         {:ok, %{"going_runs" => going_runs, "guaranteed_mb" => guaranteed_mb}} <- Jason.decode(body) do
      %{going_runs: going_runs, guaranteed_mb: guaranteed_mb}
    else
      _not_said -> nil
    end
  end

  defp describe_sharing(count) when is_integer(count) and count > 1, do: "with #{count} tickets or GitHub jobs there"
  defp describe_sharing(_alone), do: "alone there"
end
