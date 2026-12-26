defmodule SymphonyElixir.PhaseSteps.LocalSink do
  @moduledoc """
  `SymphonyElixir.PhaseSteps.StepSink` on the Mac: events go to the ticket's ledger
  (`SymphonyElixir.TicketEvents`), output and transcripts to the artifact store
  (`SymphonyElixir.Artifacts`), and the events the walker reads come from the run store.
  """

  @behaviour SymphonyElixir.PhaseSteps.StepSink

  require Logger

  alias SymphonyElixir.{Artifacts, ChecksHold, Config, Questions, RunStore}
  alias SymphonyElixir.Artifacts.Transcript
  alias SymphonyElixir.PhaseSteps.StepSink
  alias SymphonyElixir.{TicketEvents, TicketJourney, TicketPlan, TransitionGuard, WaiverRequests}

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

  @doc """
  Keeps the session file `bytes` as one `transcript` artifact, or in parts when Symphony keeps none that large
  (`SymphonyElixir.Artifacts.Transcript.split/2`): their ids in order, or why one could not be kept.
  """
  @spec ingest_session(map(), binary(), String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def ingest_session(context, bytes, label) do
    parts = Transcript.split(bytes, Config.artifact_max_bytes())

    parts
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {part, number}, {:ok, ids} ->
      part_label = Transcript.part_label(label, number, length(parts))

      case ingest_artifact(context, part, %{kind: "transcript", label: part_label, extension: ".jsonl"}) do
        {:ok, [id]} -> {:cont, {:ok, ids ++ [id]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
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
  def plan_version(context), do: with(%{version: version} <- TicketPlan.current(context.issue_id), do: version)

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
  # A run whose host restarted under it goes on only where its work is: its sandbox on that host (`host_id`, the
  # new run's). Its session is the last one it reported when its row kept none.
  def find_interrupted_run(context, run_id) do
    with runs when is_list(runs) <- RunStore.list_issue_runs(context.repo_key, context.issue_id),
         %{} = run <- Enum.find(runs, &(Map.get(&1, :run_id) == run_id)),
         true <- Map.get(run, :state) == context.phase,
         true <- RunStore.restart_interrupted?(run) or cut_off_on_host?(context, run_id) do
      Map.put(run, :session_id, Map.get(run, :session_id) || reported_session(context.issue_id, run_id))
    else
      _none -> nil
    end
  end

  @doc "The newest agent session run `run_id` reported (`agent.event` of kind `session`, `SymphonyElixir.Runner.Walk`), or nil."
  @spec reported_session(String.t(), String.t()) :: String.t() | nil
  def reported_session(issue_id, run_id) when is_binary(issue_id) and is_binary(run_id) do
    issue_id
    |> run_events("agent.event", run_id)
    |> Enum.filter(&(&1.payload[:kind] == "session"))
    |> Enum.map(&get_in(&1.payload, [:data, "session_id"]))
    |> Enum.filter(&is_binary/1)
    |> List.last()
  end

  # Whether `run_id` worked on the host the new run goes to, and was cut off there: that host's restart
  # ended it, that host stopped it for memory, or its runner interrupted it as Symphony stayed out of reach.
  defp cut_off_on_host?(%{issue_id: issue_id, host_id: host_id}, run_id) when is_binary(host_id) do
    Enum.any?(run_events(issue_id, "run.finished", run_id), &(&1.payload[:ended_because] in ["host_restarted", "out_of_memory", "symphony_unreachable"])) and
      Enum.any?(run_events(issue_id, "run.dispatched", run_id), &(&1.payload[:host_id] == host_id))
  end

  defp cut_off_on_host?(_context, _run_id), do: false

  defp run_events(issue_id, type, run_id) do
    with {:error, _reason} <- TicketEvents.query(issue_id, types: [type], run_id: run_id, limit: :all), do: []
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
