defmodule SymphonyElixir.Infrastructure.HostCommand.Carriers do
  @moduledoc """
  The processes that carry the commands people run on Linux hosts
  (`SymphonyElixir.Infrastructure.HostCommand`), one a command, found by its session id, and the copies of sites' data
  between hosts (`SymphonyElixir.Infrastructure.DataCopy`), one a copy, found by its id. One that crashes is not started
  again: its command is not run twice.
  """

  use Supervisor

  @registry __MODULE__.Registry
  @supervisor __MODULE__.Supervisor

  @spec start_link(term()) :: Supervisor.on_start()
  def start_link(_options), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "The name the process of the session or the copy `session_id` goes by."
  @spec name(String.t()) :: {:via, Registry, {module(), String.t()}}
  def name(session_id), do: {:via, Registry, {@registry, session_id}}

  @doc "Starts the process `child` describes."
  @spec start_child({module(), term()}) :: DynamicSupervisor.on_start_child()
  def start_child(child), do: DynamicSupervisor.start_child(@supervisor, child)

  @impl true
  def init(:ok) do
    Supervisor.init([{Registry, keys: :unique, name: @registry}, {DynamicSupervisor, name: @supervisor}], strategy: :one_for_all)
  end
end
