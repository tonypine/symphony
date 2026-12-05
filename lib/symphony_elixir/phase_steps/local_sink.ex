defmodule SymphonyElixir.PhaseSteps.LocalSink do
  @moduledoc """
  `SymphonyElixir.PhaseSteps.StepSink` on the Mac: events go to the ticket's ledger
  (`SymphonyElixir.TicketEvents`), output and transcripts to the artifact store
  (`SymphonyElixir.Artifacts`), and the events the walker reads come from the run store.
  """

  @behaviour SymphonyElixir.PhaseSteps.StepSink

  require Logger

  alias SymphonyElixir.{Artifacts, RunStore, TicketEvents}

  @impl true
  def record_event(context, type, payload, opts) do
    with {:error, reason} <- TicketEvents.record(context.repo_key, context.issue_id, type, payload, [run_id: Map.get(context, :run_id)] ++ opts) do
      Logger.warning("Step runner could not record #{type} for #{Map.get(context, :identifier) || "this ticket"}: #{inspect(reason)}")
    end

    :ok
  end

  @impl true
  def keep_artifact(context, bytes, %{kind: kind, label: label, extension: extension}) do
    path = Path.join(System.tmp_dir!(), "symphony-step-#{System.unique_integer([:positive])}#{extension}")
    meta = %{repo_key: context.repo_key, issue_id: context.issue_id, run_id: Map.get(context, :run_id), kind: kind, label: label}

    try do
      File.write!(path, bytes)

      case Artifacts.ingest(path, meta, Map.get(context, :artifact_opts, [])) do
        {:ok, %{id: id}} ->
          [id]

        {:error, reason} ->
          Logger.warning("Step runner could not keep #{label} for #{Map.get(context, :identifier) || "this ticket"}: #{inspect(reason)}")
          []
      end
    after
      File.rm(path)
    end
  end

  @impl true
  def step_events(context), do: with({:error, _reason} <- RunStore.list_ticket_events(context.issue_id, []), do: [])
end
