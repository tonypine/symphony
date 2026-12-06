defmodule SymphonyElixir.PhaseSteps.RemoteSink do
  @moduledoc """
  `SymphonyElixir.PhaseSteps.StepSink` inside a remote runner, which has none of Symphony's stores.

  Writes become reports in the runner's buffer (`SymphonyElixir.Runner.ReportBuffer`), which
  `SymphonyElixir.Runner.RunApiClient` delivers to the Run API. Only the types a runner may report
  (`SymphonyElixir.RemoteRuns.Report.reportable_types/0`) are taken: any other raises, since the
  endpoint would refuse its batch for good.

    * `record_event/4`: one report; the output it kept rides on it (one artifact per report).
    * `keep_artifact/3`: the bytes are kept on the sandbox's disk, beside the buffer, under an id
      of the runner's, until the event that carries them is recorded. Bytes Symphony would refuse
      (over the context's `artifact_max_bytes`, or not of a type their kind accepts) are set aside
      with a warning, as `SymphonyElixir.PhaseSteps.LocalSink` does, and the step goes on without
      them.
    * `attach_artifacts/3`: each transcript is reported as an `agent.event` of kind
      `step.transcript` naming the event and step it belongs to.
    * `refuse_checks/2`: the refusal is reported as an `agent.event` of kind `checks.refused`
      with the checks' ids.

  Reads come from the ticket's past the run spec carried at dispatch (`ticket_context`,
  `SymphonyElixir.RemoteRuns.TicketContext`) and from what this run recorded since (the buffer's
  journal), as events numbered after the past ones. `refuse_checks/2` answers what dispatch
  foresaw a refusal of this run would (`TicketContext`'s `refused_checks_answer`).

  The walker's context carries `ticket_context`, `run_id` and, optionally, `report_buffer` (the
  buffer's process, `ReportBuffer` by default).
  """

  @behaviour SymphonyElixir.PhaseSteps.StepSink

  require Logger

  alias SymphonyElixir.Artifacts
  alias SymphonyElixir.RemoteRuns.{Report, TicketContext}
  alias SymphonyElixir.Runner.ReportBuffer
  alias SymphonyElixir.TicketEvents.Event
  alias SymphonyElixir.TicketJourney

  @text_max 2_000

  @impl true
  def record_event(context, type, payload, opts) do
    artifact = opts |> Keyword.get(:artifacts, []) |> report_artifact(context)
    append(context, type, payload, artifact, Keyword.get(opts, :head_sha))
  end

  @impl true
  def keep_artifact(context, bytes, %{kind: kind, label: label, extension: extension}) do
    id = "runner-" <> Event.ulid(DateTime.utc_now())
    kept = Jason.encode!(%{kind: kind, label: label, extension: extension, bytes: Base.encode64(bytes)})

    with :ok <- Artifacts.check_bytes(kind, bytes, extension, max_bytes: context.ticket_context.artifact_max_bytes),
         :ok <- File.mkdir_p(artifacts_directory(context)),
         :ok <- File.write(artifact_path(context, id), kept) do
      [id]
    else
      {:error, reason} ->
        Logger.warning("Runner could not keep #{label}: #{inspect(reason)}")
        []
    end
  end

  @impl true
  def step_events(context) do
    past = context.ticket_context.events
    last_seq = past |> Enum.map(&(&1.seq || 0)) |> Enum.max(fn -> 0 end)
    past ++ Enum.map(ReportBuffer.journal(buffer(context)), &journal_event(&1, last_seq, context))
  end

  @impl true
  def read_ticket_events(context), do: {:ok, step_events(context)}

  @impl true
  def unproved_checks(context), do: context.ticket_context.unproved_checks

  @impl true
  def refuse_checks(context, checks) do
    text = checks |> TicketJourney.unproved_message() |> String.slice(0, @text_max)
    payload = %{run_id: context.run_id, kind: "checks.refused", text: text, data: %{check_ids: Enum.map(checks, & &1.id)}}
    :ok = append(context, "agent.event", payload, nil, nil)
    context.ticket_context.refused_checks_answer
  end

  @impl true
  def find_agent_completion(context, step_id, since) do
    context
    |> step_events()
    |> Enum.filter(fn event ->
      event.type == "step.completed" and event.actor.kind == :agent and event.run_id == context.run_id and
        Map.get(event.payload, :step_id) == step_id and DateTime.compare(event.at, since) != :lt
    end)
    |> List.last()
  end

  @impl true
  def attach_artifacts(context, %Event{} = event, artifact_ids) do
    step_id = Map.get(event.payload, :step_id)
    payload = %{run_id: context.run_id, kind: "step.transcript", text: "Transcript of step #{step_id}", data: %{event_id: event.id, step_id: step_id}}
    Enum.each(artifact_ids, &append(context, "agent.event", payload, report_artifact([&1], context), nil))
  end

  @impl true
  def find_interrupted_run(context, run_id) do
    case context.ticket_context.interrupted_run do
      %{run_id: ^run_id} = run -> run
      _other -> nil
    end
  end

  @impl true
  def read_artifact(context, artifact_id) do
    case Map.fetch(context.ticket_context.artifacts, artifact_id) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> with {:ok, kept} <- read_kept(context, artifact_id), do: {:ok, kept.bytes}
    end
  end

  defp append(context, type, payload, artifact, head_sha) do
    unless type in Report.reportable_types() do
      raise ArgumentError, "#{inspect(type)} is not a type a runner may report (#{Enum.join(Report.reportable_types(), ", ")})"
    end

    _seq = ReportBuffer.append(type, payload, artifact, server: buffer(context), head_sha: head_sha)
    :ok
  end

  defp report_artifact([], _context), do: nil

  defp report_artifact([id], context) do
    case read_kept(context, id) do
      {:ok, kept} -> Map.put(kept, :id, id)
      {:error, _reason} -> raise ArgumentError, "artifact #{id} was never kept by this runner"
    end
  end

  defp report_artifact(ids, _context), do: raise(ArgumentError, "a report carries one artifact, not #{length(ids)}")

  defp read_kept(context, id) do
    with {:ok, contents} <- File.read(artifact_path(context, id)) do
      %{"kind" => kind, "label" => label, "extension" => extension, "bytes" => bytes} = Jason.decode!(contents)
      {:ok, %{kind: kind, label: label, extension: extension, bytes: Base.decode64!(bytes)}}
    end
  end

  defp journal_event(entry, last_seq, context) do
    {:ok, at, _offset} = DateTime.from_iso8601(entry["at"])

    %Event{
      id: "runner:#{context.run_id}:#{entry["seq"]}",
      seq: last_seq + entry["seq"],
      repo_key: Map.get(context, :repo_key),
      issue_id: Map.get(context, :issue_id),
      at: at,
      type: entry["type"],
      run_id: context.run_id,
      head_sha: entry["head_sha"],
      payload: TicketContext.with_atom_keys(entry["payload"]),
      artifacts: List.wrap(entry["artifact_id"])
    }
  end

  defp artifacts_directory(context), do: Path.join(ReportBuffer.directory(buffer(context)), "artifacts")
  defp artifact_path(context, id), do: Path.join(artifacts_directory(context), id <> ".json")

  defp buffer(context), do: Map.get(context, :report_buffer, ReportBuffer)
end
