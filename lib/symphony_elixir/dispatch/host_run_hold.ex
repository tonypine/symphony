defmodule SymphonyElixir.Dispatch.HostRunHold do
  @moduledoc """
  The one dispatch gate a ticket's run on a host closes: a ticket with a run on a host is never
  dispatched again while that run lives or waits.

    * The run lives while Symphony keeps its spec (`SymphonyElixir.RunStore.list_run_specs/0`): from
      its dispatch until its `run.finished` is applied, a Symphony restart included, so a second run
      never goes into the sandbox the first still works in (`:host_run`).
    * The run's end waits on GitHub while its newest `run.awaiting` is open
      (`SymphonyElixir.RemoteRuns.FinishedRun.awaiting_of/1`) and an outside event ends it (`ends_on`
      GitHub's report or Linear's reset): Symphony decides that run again then, or once its wait is
      over its bound, rather than starting another run of the ticket (`:host_run_awaiting`). A wait
      only the ticket's next run ends (`next_run`: CI passed or failed on its head, its pull request
      closed, review comments to answer) holds nothing: the ticket's phase dispatches that run.

  Every kind of run waits on the gate, so no run on this Mac judges a head a run on a host still
  writes. A store that cannot be read holds nothing: the dispatch reads it again next time.
  """

  alias SymphonyElixir.RemoteRuns.FinishedRun
  alias SymphonyElixir.RunStore

  @type gate :: :host_run | :host_run_awaiting

  @doc """
  Why the ticket `issue_id` waits on a run of its own on a host, as the reason line and the gate;
  nil when it has none.
  """
  @spec reason(String.t() | nil) :: {String.t(), gate()} | nil
  def reason(issue_id) when is_binary(issue_id) do
    cond do
      host_id = live_run_host(issue_id) -> {"its run works on host #{host_id}", :host_run}
      waiting = awaiting(issue_id) -> {"its run's end waits on GitHub: #{waiting.reason}", :host_run_awaiting}
      true -> nil
    end
  end

  def reason(_issue_id), do: nil

  defp live_run_host(issue_id) do
    case RunStore.list_run_specs() do
      specs when is_list(specs) ->
        Enum.find_value(specs, fn
          %{ticket: %{issue_id: ^issue_id}} = spec -> Map.get(spec, :host_id) || "unknown"
          _other -> nil
        end)

      {:error, _reason} ->
        nil
    end
  end

  defp awaiting(issue_id) do
    case FinishedRun.awaiting_of(issue_id) do
      %{ends_on: "next_run"} -> nil
      %{} = finished -> %{reason: Map.get(finished, :reason) || "it waits on its pull request"}
      nil -> nil
    end
  end
end
