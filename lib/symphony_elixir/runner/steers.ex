defmodule SymphonyElixir.Runner.Steers do
  @moduledoc """
  The Conductor's guidance waiting for a remote run's next agent turn.

  Symphony sends a steer to the run's host (`SymphonyElixir.RemoteRuns.Control.send_steer/2`), whose
  agent writes it down the control socket (`SymphonyElixir.Runner.ControlSocket`, a `steer` line),
  which calls `deliver/2`. The walk takes every steer waiting as an agent turn starts (`take/1`)
  and opens the turn's prompt with them (`SymphonyElixir.Runner.Walk`). A run in a machine step, or
  waiting on an answer, keeps them for its next agent turn; work that would be checked or handed off
  while one waits goes back to the code step first (`waiting?/1`).
  """

  use Agent

  @doc "Starts the steers' queue, empty; option `name`."
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(options), do: Agent.start_link(fn -> [] end, name: Keyword.get(options, :name, __MODULE__))

  @doc "Queues the Conductor's `text` for the run's next agent turn, after any steer already waiting."
  @spec deliver(String.t(), Agent.agent()) :: :ok
  def deliver(text, server \\ __MODULE__) when is_binary(text), do: Agent.update(server, &(&1 ++ [text]))

  @doc "Whether a steer waits for the run's next agent turn."
  @spec waiting?(Agent.agent()) :: boolean()
  def waiting?(server), do: Agent.get(server, &(&1 != []))

  @doc "The steers waiting, oldest first, taken off the queue."
  @spec take(Agent.agent()) :: [String.t()]
  def take(server \\ __MODULE__), do: Agent.get_and_update(server, &{&1, []})
end
