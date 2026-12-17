defmodule SymphonyElixir.Runner.MemoryKills do
  @moduledoc """
  A command whose process the system killed because the sandbox used all of its memory fails with nothing that says so
  (an exit status of 137, or a tool's own words for a child it lost). `run/2` says it, at the end of the command's output,
  from the sandbox's own count of such kills (cgroup v2's `memory.events`). A sandbox without one (a macOS host's) says
  nothing.
  """

  @cgroup "/sys/fs/cgroup"

  @typedoc "How a command ended, as `SymphonyElixir.Workspace.run_step_command/5` answers it."
  @type command_result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()}

  @doc """
  Runs `command` and answers its result, a failed one saying so when the system killed a process for its memory
  meanwhile.
  """
  @spec run((-> command_result()), Path.t()) :: command_result()
  def run(command, cgroup \\ @cgroup) when is_function(command, 0) do
    before = kills(cgroup)

    case command.() do
      {:ok, {output, status}} when status != 0 ->
        if before && kills(cgroup) > before, do: {:ok, {output <> sentence(cgroup), status}}, else: {:ok, {output, status}}

      result ->
        result
    end
  end

  defp kills(cgroup) do
    with {:ok, events} <- File.read(Path.join(cgroup, "memory.events")),
         [_line, count] <- Regex.run(~r/^oom_kill (\d+)$/m, events) do
      String.to_integer(count)
    else
      _unknown -> nil
    end
  end

  defp sentence(cgroup), do: "\n\nThe system killed a process of this command: the sandbox had used all of its #{limit(cgroup)}memory.\n"

  defp limit(cgroup) do
    with {:ok, limit} <- File.read(Path.join(cgroup, "memory.max")),
         {bytes, _line_end} <- Integer.parse(limit) do
      "#{div(bytes, 1024 * 1024)} MB of "
    else
      _unlimited -> ""
    end
  end
end
