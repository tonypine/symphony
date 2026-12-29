defmodule SymphonyElixir.Runner.Steers do
  @moduledoc """
  The Conductor's guidance waiting for a remote run's next agent turn.

  Symphony sends a steer to the run's host (`SymphonyElixir.RemoteRuns.Control.send_steer/2`), whose
  agent writes it down the control socket (`SymphonyElixir.Runner.ControlSocket`, a `steer` line),
  which calls `deliver/3`. The next tool the agent calls takes every steer waiting with its answer (any tool on
  the Claude harness, `SymphonyElixir.ClaudeCode.GuidanceHook`, one of Symphony's on another,
  `SymphonyElixir.McpServer`), and so does the walk as an agent turn starts (`take/1`), which
  opens the turn's prompt with them (`SymphonyElixir.Runner.Walk`). A run in a machine step, or
  waiting on an answer, keeps them for its next agent turn; work that would be checked or handed off
  while one waits goes back to the code step first (`waiting/1`), unless it answers a failed step
  that passed since: that one waits for the next agent turn the walk comes to.
  """

  use Agent

  @typedoc "A steer waiting: its text, and the failed step it answers (nil: it answers none)."
  @type steer :: %{text: String.t(), failed_step: String.t() | nil}

  @doc "Starts the steers' queue, empty; option `name`."
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(options), do: Agent.start_link(fn -> [] end, name: Keyword.get(options, :name, __MODULE__))

  @doc "Queues the Conductor's `text`, the answer to `failed_step` when it is one, for the run's next agent turn, after any steer already waiting."
  @spec deliver(String.t(), String.t() | nil, Agent.agent()) :: :ok
  def deliver(text, failed_step, server \\ __MODULE__) when is_binary(text),
    do: Agent.update(server, &(&1 ++ [%{text: text, failed_step: failed_step}]))

  @doc "The steers waiting for the run's next agent turn, oldest first, left on the queue."
  @spec waiting(Agent.agent()) :: [steer()]
  def waiting(server), do: Agent.get(server, & &1)

  @doc "The steers waiting, oldest first, taken off the queue."
  @spec take(Agent.agent()) :: [steer()]
  def take(server \\ __MODULE__), do: Agent.get_and_update(server, &{&1, []})
end
