defmodule SymphonyElixir.RemoteRuns.Report do
  @moduledoc """
  Applies what a runner in a remote sandbox reports (`POST /api/v1/runs/:run_id/reports`,
  `SymphonyElixirWeb.RunApiController`): the same events and artifacts the step walker records on
  the Mac through `SymphonyElixir.PhaseSteps.LocalSink`.

  A report is `%{"seq", "type", "payload", "artifact", "artifact_meta", "head_sha"}`: the runner
  numbers its reports from 1 and resends what Symphony has not acknowledged. `apply/2` applies the
  reports in `seq` order and only the next one in line: a report at or below the last applied `seq`
  is skipped, a gap stops the batch, and the answer is the last `seq` applied, which the runner
  resends from. The last applied `seq` is kept with the run (`SymphonyElixir.RunStore`), so a restart
  applies nothing twice; the ticket event also carries the report's `seq` as its idempotency key,
  so a crash between the event and the `seq` does not record it twice.

  A report's `type` is a ticket event type of the catalog (`SymphonyElixir.TicketEvents.Types`; the
  runner's own are `run.prepared`, `agent.event` and `run.finished`), recorded as the machine's.
  Its `artifact` (base64 bytes, described by `artifact_meta`: `kind`, `label`, `extension`) is kept
  in the artifact store and put on that event. A report the catalog refuses is logged and skipped,
  never retried: one malformed report must not hold up the ones behind it.
  """

  import Kernel, except: [apply: 2]

  require Logger

  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.{RunStore, TicketEvents}

  @default_artifact_meta %{"kind" => "step_output", "extension" => ".txt"}

  @doc "Applies `reports` of run `run_id` and answers the last `seq` applied in a row."
  @spec apply(String.t(), [map()]) :: {:ok, non_neg_integer()} | {:error, :unknown_run}
  def apply(run_id, reports) when is_binary(run_id) and is_list(reports) do
    :global.trans({{__MODULE__, run_id}, self()}, fn ->
      with {:ok, progress} <- progress(run_id) do
        pending = reports |> Enum.uniq_by(& &1["seq"]) |> Enum.sort_by(& &1["seq"])
        {:ok, advance(run_id, progress, pending)}
      end
    end)
  end

  defp progress(run_id) do
    case RunStore.get_run_reports(run_id) do
      %{} = progress ->
        {:ok, progress}

      nil ->
        case RunStore.find_run(run_id) do
          %{repo_key: repo_key, issue_id: issue_id} = run -> {:ok, %{applied_through: 0, repo_key: repo_key, issue_id: issue_id, identifier: Map.get(run, :issue_identifier)}}
          _none -> {:error, :unknown_run}
        end
    end
  end

  defp advance(run_id, %{applied_through: applied} = progress, [%{"seq" => seq} | rest]) when seq <= applied, do: advance(run_id, progress, rest)

  defp advance(run_id, %{applied_through: applied} = progress, [%{"seq" => seq} = report | rest]) when seq == applied + 1 do
    keep(run_id, progress, report)
    progress = %{progress | applied_through: seq}
    :ok = RunStore.put_run_reports(run_id, progress)
    advance(run_id, progress, rest)
  end

  defp advance(_run_id, %{applied_through: applied}, _gap_or_done), do: applied

  defp keep(run_id, progress, %{"seq" => seq, "type" => type} = report) do
    context = %{repo_key: progress.repo_key, issue_id: progress.issue_id, run_id: run_id, identifier: Map.get(progress, :identifier)}
    artifacts = keep_artifact(context, report)
    opts = [run_id: run_id, idempotency: "remote:#{run_id}:#{seq}", artifacts: artifacts, head_sha: report["head_sha"]]

    with {:error, reason} <- TicketEvents.record(progress.repo_key, progress.issue_id, type, report["payload"] || %{}, opts) do
      Logger.warning("Remote run #{run_id} report #{seq} (#{inspect(type)}) was refused and skipped: #{inspect(reason)}")
    end
  end

  defp keep_artifact(context, %{"artifact" => encoded} = report) when is_binary(encoded) do
    meta = Map.merge(@default_artifact_meta, Map.merge(%{"label" => report["type"]}, report["artifact_meta"] || %{}))

    case Base.decode64(encoded) do
      {:ok, bytes} -> LocalSink.keep_artifact(context, bytes, %{kind: meta["kind"], label: meta["label"], extension: meta["extension"]})
      :error -> []
    end
  end

  defp keep_artifact(_context, _report), do: []
end
