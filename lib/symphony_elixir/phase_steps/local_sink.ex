defmodule SymphonyElixir.PhaseSteps.LocalSink do
  @moduledoc """
  `SymphonyElixir.PhaseSteps.StepSink` on the Mac: events go to the ticket's ledger
  (`SymphonyElixir.TicketEvents`), output and transcripts to the artifact store
  (`SymphonyElixir.Artifacts`), and the events the walker reads come from the run store.
  """

  @behaviour SymphonyElixir.PhaseSteps.StepSink

  require Logger

  alias SymphonyElixir.{Artifacts, ChecksHold, Config, Questions, RunStore}
  alias SymphonyElixir.PhaseSteps.StepSink
  alias SymphonyElixir.{TicketEvents, TicketJourney, TransitionGuard, WaiverRequests}

  @impl true
  def record_event(context, type, payload, opts) do
    with {:error, reason} <- TicketEvents.record(context.repo_key, context.issue_id, type, payload, [run_id: Map.get(context, :run_id)] ++ opts) do
      Logger.warning("Step runner could not record #{type} for #{Map.get(context, :identifier) || "this ticket"}: #{inspect(reason)}")
    end

    :ok
  end

  @impl true
  def keep_artifact(context, bytes, meta) do
    case ingest_artifact(context, bytes, meta) do
      {:ok, ids} ->
        ids

      {:error, reason} ->
        Logger.warning("Step runner could not keep #{meta.label} for #{Map.get(context, :identifier) || "this ticket"}: #{inspect(reason)}")
        []
    end
  end

  @doc "Keeps `bytes` like `keep_artifact/3`, but answers why when it could not."
  @spec ingest_artifact(map(), binary(), StepSink.artifact_meta()) :: {:ok, [String.t()]} | {:error, term()}
  def ingest_artifact(context, bytes, %{kind: kind, label: label, extension: extension}) do
    path = Path.join(System.tmp_dir!(), "symphony-step-#{System.unique_integer([:positive])}#{extension}")
    meta = %{repo_key: context.repo_key, issue_id: context.issue_id, run_id: Map.get(context, :run_id), kind: kind, label: label}

    try do
      File.write!(path, bytes)

      case Artifacts.ingest(path, meta, Map.get(context, :artifact_opts, [])) do
        {:ok, %{id: id}} -> {:ok, [id]}
        {:error, reason} -> {:error, reason}
      end
    after
      File.rm(path)
    end
  end

  @impl true
  def step_events(context), do: with({:error, _reason} <- RunStore.list_ticket_events(context.issue_id, []), do: [])

  @impl true
  def read_ticket_events(context) do
    case RunStore.list_ticket_events(context.issue_id, []) do
      events when is_list(events) -> {:ok, events}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def unproved_checks(context), do: TicketJourney.unproved(context.issue_id)

  @impl true
  def proof_claims(context), do: TicketJourney.proof_claims(context.issue_id)

  @impl true
  def prove_searched(context, checks), do: TicketJourney.prove_searched(context.repo_key, context.issue_id, checks, run_id: Map.get(context, :run_id), head_sha: head(context))

  @impl true
  def refuse_checks(context, checks), do: ChecksHold.refused(context.repo_key, context.issue_id, checks, %{run_id: Map.get(context, :run_id)})

  @impl true
  def waiver_requests(context), do: context |> step_events() |> WaiverRequests.list(Map.get(context, :run_id))

  @impl true
  def await_waiver_answers(context, check_ids), do: WaiverRequests.await_answers(context.issue_id, context.run_id, check_ids)

  @impl true
  def find_agent_completion(context, step_id, since) do
    opts = [types: ["step.completed"], since: DateTime.add(since, -1, :microsecond), limit: 200]
    opts = if run_id = Map.get(context, :run_id), do: Keyword.put(opts, :run_id, run_id), else: opts

    events = with {:error, _reason} <- TicketEvents.query(context.issue_id, opts), do: []

    events
    |> Enum.filter(&(&1.actor.kind == :agent and &1.payload.step_id == step_id))
    |> List.last()
  end

  @impl true
  def attach_artifacts(_context, %TicketEvents.Event{} = event, artifact_ids), do: TicketEvents.attach_artifacts(event, artifact_ids)

  @impl true
  def find_interrupted_run(context, run_id) do
    with runs when is_list(runs) <- RunStore.list_issue_runs(context.repo_key, context.issue_id),
         %{} = run <- Enum.find(runs, &(Map.get(&1, :run_id) == run_id)),
         true <- RunStore.restart_interrupted?(run) and Map.get(run, :state) == context.phase do
      run
    else
      _none -> nil
    end
  end

  @impl true
  def read_artifact(_context, artifact_id) do
    with {:ok, path} <- Artifacts.path(artifact_id), do: File.read(path)
  end

  @impl true
  def ask_question(context, request, step_id) do
    asked_by = %{kind: :symphony, name: "Symphony", run_id: Map.get(context, :run_id)}

    case Questions.ask({:ticket, context.repo_key, context.issue_id}, request, asked_by: asked_by, step: step_id, asked_in: Map.get(context, :phase)) do
      {:ok, %{id: question_id}} -> {:ok, question_id}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def answered_questions(context), do: Questions.answered({:ticket, context.repo_key, context.issue_id})

  @impl true
  def handoff_state(context), do: TransitionGuard.target(:handoff, %{settings: Config.settings_for_repo!(context.repo_key)})

  defp head(%{changes: %{head: head}}) when is_binary(head), do: head
  defp head(_context), do: nil
end
