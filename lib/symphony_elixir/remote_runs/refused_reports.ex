defmodule SymphonyElixir.RemoteRuns.RefusedReports do
  @moduledoc """
  The runs whose reports Symphony could not store (`SymphonyElixir.RemoteRuns.Report.apply/2`
  answered `unavailable`, the Run API's `503`, or raised or exited, its `500`), each since the first refusal with no report taken
  after it. A runner resends what was refused until Symphony takes it, so a run whose reports
  Symphony keeps refusing would hold its ticket for good: `SymphonyElixir.RemoteRuns.RunnerLoss`
  ends it lost once it has been refused long enough.

  Kept in memory: after a restart, the runner's next resend is refused again and counts from then.
  """

  use Agent

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(_options \\ []), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  @doc "Records that run `run_id`'s reports were refused at `now`; a refusal since earlier is kept."
  @spec refused(String.t(), DateTime.t()) :: :ok
  def refused(run_id, %DateTime{} = now \\ DateTime.utc_now()) when is_binary(run_id),
    do: Agent.update(__MODULE__, &Map.put_new(&1, run_id, now))

  @doc "Forgets run `run_id`'s refusal: Symphony took its reports."
  @spec taken(String.t()) :: :ok
  def taken(run_id) when is_binary(run_id), do: Agent.update(__MODULE__, &Map.delete(&1, run_id))

  @doc "Each run whose reports are refused, with when the refusal began."
  @spec all() :: %{String.t() => DateTime.t()}
  def all, do: Agent.get(__MODULE__, & &1)

  @doc "Forgets every refusal."
  @spec clear() :: :ok
  def clear, do: Agent.update(__MODULE__, fn _refusals -> %{} end)
end
