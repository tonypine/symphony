defmodule SymphonyElixir.RemoteRuns.SessionTranscripts do
  @moduledoc """
  The agent sessions the runners on hosts sent whole (`SymphonyElixir.Runner.SessionTranscripts`), on the runs they are of.

  A runner sends each session as an artifact of an `agent.event` of kind `transcript`, which names the session and the
  runs it is of (`data`: `session_id`, `run_ids`, `part`, `parts`). `attach_to_ended_runs/1` puts those artifacts on the
  runs' `run.ended`, where a run on the Mac has its own, so both are read the same way. It runs after each of the two is
  written, whichever comes first: a stopped run ends before its runner's last reports. A run named by another's runner
  gets a session only when it reported that session itself: a sandbox is not trusted to name what it acts on.

  A run whose runner was gone before it could send its session may have saved it with the ticket's work.
  `file_saved/2` keeps that file as the run's session, in the same parts and on the same events, without the
  repository's secrets. A session that is nowhere but in a sandbox is asked for before the sandbox of an ended ticket goes
  (`unsent_on_host/2`, `SymphonyElixir.RemoteRuns.SandboxRemoval`); one a sandbox took with it is named on the ticket
  (`tell_lost/2`).
  """

  require Logger

  alias SymphonyElixir.Artifacts.Transcript
  alias SymphonyElixir.{FailureCause, Infrastructure, RunStore, TicketEvents}
  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.RemoteRuns.Placement
  alias SymphonyElixir.Runner.SecretRedaction
  alias SymphonyElixir.TicketEvents.Event

  @typedoc "A session and the runs of the ticket that reported it."
  @type session :: %{session_id: String.t(), run_ids: [String.t()]}

  @typedoc "The ticket a session is of."
  @type ticket :: %{required(:repo_key) => String.t(), required(:issue_id) => String.t(), optional(atom()) => term()}

  @typedoc "A session file saved with the ticket's work: the run that saved it, its session and where it is."
  @type saved_session :: %{run_id: String.t(), session_id: String.t(), path: Path.t()}

  @doc "Puts the sessions the ticket `issue_id` was sent on the `run.ended` of their runs that lack them."
  @spec attach_to_ended_runs(String.t()) :: :ok | {:error, term()}
  def attach_to_ended_runs(issue_id) do
    with events when is_list(events) <- read(issue_id) do
      events |> missing_on_ended_runs() |> Enum.reduce(:ok, &attach_missing/2)
    end
  end

  defp missing_on_ended_runs(events) do
    sent = sent_by_run(events)

    for %Event{type: "run.ended"} = ended <- events,
        missing = Map.get(sent, ended.payload.run_id, []) -- ended.artifacts,
        missing != [],
        do: {ended, missing}
  end

  defp attach_missing({ended, missing}, attached) do
    with :ok <- attached, do: TicketEvents.attach_artifacts(ended, missing)
  end

  @doc "`attach_to_ended_runs/1` for the writer of a `run.ended`, whose end stands whatever comes of it: a failure is logged."
  @spec attach_after_run_ended(String.t()) :: :ok
  def attach_after_run_ended(issue_id) do
    with {:error, reason} <- attach_to_ended_runs(issue_id) do
      Logger.warning("Agent sessions not put on the run.ended events of issue_id=#{inspect(issue_id)}: #{inspect(reason)}")
      :ok
    end
  end

  @doc "The sessions of the ticket's ended runs that no runner sent, each with those runs: what the next runner looks for in its sandbox."
  @spec unsent_sessions(String.t()) :: [session()]
  def unsent_sessions(issue_id) do
    case read(issue_id) do
      events when is_list(events) -> unsent_among(events)
      {:error, _unreadable} -> []
    end
  end

  defp unsent_among(events) do
    ended = ended_runs(events)
    unsent_of(events, &(&1 in ended))
  end

  # A run's `run.finished` may stand before the orchestrator recorded its `run.ended`.
  defp ended_runs(events), do: for(%Event{type: type, payload: %{run_id: run_id}} <- events, type in ["run.ended", "run.finished"], into: MapSet.new(), do: run_id)

  # The sessions not sent whole of the runs `of_run?` takes, each with those runs.
  defp unsent_of(events, of_run?) do
    sent = sent_whole(events)

    unsent =
      for {run_id, session_id} = reported <- reported_sessions(events),
          of_run?.(run_id),
          reported not in sent,
          uniq: true,
          do: {session_id, run_id}

    unsent
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {session_id, run_ids} -> %{session_id: session_id, run_ids: run_ids} end)
  end

  @doc "The sessions of the ticket's runs on host `host_id` that Symphony was not sent: its sandbox there may hold the only copy."
  @spec unsent_on_host(String.t(), String.t()) :: [session()]
  def unsent_on_host(issue_id, host_id) do
    case read(issue_id) do
      events when is_list(events) ->
        runs = Placement.runs_on(events, host_id)
        unsent_of(events, &(&1 in runs))

      {:error, _unreadable} ->
        []
    end
  end

  @doc "Says on the ticket which sessions went with its sandbox on host `host_id`, each once: none does for a run whose runner sent its own."
  @spec tell_lost(ticket(), String.t()) :: :ok
  def tell_lost(%{repo_key: repo_key, issue_id: issue_id}, host_id) do
    for %{session_id: session_id, run_ids: run_ids} <- unsent_on_host(issue_id, host_id) do
      text = "The agent's session #{session_id} (run #{Enum.join(run_ids, ", ")}) was never sent to Symphony, and its sandbox on host #{host_id} is removed."
      record(repo_key, issue_id, "note", %{text: text}, idempotency: "session_lost:#{host_id}:#{session_id}")
    end

    :ok
  end

  @doc """
  Keeps the session file a run saved with the ticket's work as the session of the ended runs that reported it, the saving
  run among them, and that Symphony was not sent: none is `:ok`. The error says why it is not on the ticket yet. A file
  that holds no session is one no copy is kept of, and the ticket says so.
  """
  @spec file_saved(ticket(), saved_session()) :: :ok | {:error, term()}
  def file_saved(%{issue_id: issue_id} = ticket, %{run_id: saved_by, session_id: session_id} = saved) do
    with events when is_list(events) <- read(issue_id) do
      case runs_without(events, saved_by, session_id) do
        [] -> :ok
        run_ids -> file_for(ticket, saved, run_ids)
      end
    end
  end

  defp runs_without(events, saved_by, session_id) do
    ended = events |> ended_runs() |> MapSet.put(saved_by)
    known? = Enum.any?(reported_sessions(events) ++ MapSet.to_list(sent_whole(events)), &(elem(&1, 1) == session_id))
    unsent = events |> unsent_of(&(&1 in ended)) |> Enum.find(%{run_ids: []}, &(&1.session_id == session_id))
    # A session no run reported is the saving run's.
    if known?, do: unsent.run_ids, else: [saved_by]
  end

  defp file_for(%{repo_key: repo_key, issue_id: issue_id}, %{run_id: saved_by, session_id: session_id, path: path}, run_ids) do
    context = %{repo_key: repo_key, issue_id: issue_id, run_id: saved_by}

    with {:ok, bytes} <- File.read(path),
         {:ok, clean} <- redact(repo_key, bytes),
         {:ok, artifacts} <- LocalSink.ingest_session(context, clean, "Agent session #{session_id}"),
         :ok <- record_parts(context, session_id, run_ids, artifacts) do
      attach_to_ended_runs(issue_id)
    else
      {:error, :unsupported_mime} ->
        text = "The agent's session #{session_id} could not be kept: the file run #{saved_by} saved of it holds no session."
        record(repo_key, issue_id, "note", %{text: text}, run_id: saved_by, idempotency: "saved_session_refused:#{saved_by}")

      {:error, _reason} = error ->
        error
    end
  end

  defp record_parts(%{repo_key: repo_key, issue_id: issue_id, run_id: saved_by}, session_id, run_ids, artifacts) do
    artifacts
    |> Enum.with_index(1)
    |> Enum.reduce(:ok, fn {id, part}, recorded ->
      data = %{"session_id" => session_id, "run_ids" => run_ids, "part" => part, "parts" => length(artifacts)}
      opts = [run_id: saved_by, artifacts: [id], idempotency: "saved_session:#{saved_by}:#{Enum.join(run_ids, ",")}:#{part}"]
      with :ok <- recorded, do: record(repo_key, issue_id, "agent.event", %{run_id: saved_by, kind: "transcript", data: data}, opts)
    end)
  end

  defp record(repo_key, issue_id, type, payload, opts) do
    case TicketEvents.record(repo_key, issue_id, type, payload, opts) do
      {:ok, _event} ->
        :ok

      {:error, reason} ->
        Logger.warning("The #{type} of an agent's session was not recorded on issue_id=#{issue_id}: #{FailureCause.describe(reason)}")
        {:error, reason}
    end
  end

  @doc """
  The session file `bytes` without the secrets of the repository `repo_key`, as a runner takes them out of what it sends:
  for a file from a run that was given none of them to look for (`save_work`). The error when they can't be read.
  """
  @spec redact(String.t(), binary()) :: {:ok, binary()} | {:error, term()}
  def redact(repo_key, bytes) do
    with {:ok, secrets} <- Infrastructure.run_secret_values(repo_key) do
      case SecretRedaction.redact_file(bytes, :transcript, SecretRedaction.values(Map.keys(secrets), &secrets[&1])) do
        {:ok, clean} -> {:ok, clean}
        {:error, why} -> {:ok, Transcript.left_out(bytes, why) <> "\n"}
      end
    end
  end

  defp read(issue_id), do: RunStore.list_ticket_events(issue_id, types: ["agent.event", "run.dispatched", "work.save_asked", "run.finished", "run.ended"])

  defp sent_by_run(events) do
    reported = events |> reported_sessions() |> MapSet.new()

    sent =
      for {run_id, session_id, artifacts} <- sent_sessions(events),
          {run_id, session_id} in reported,
          id <- artifacts,
          uniq: true,
          do: {run_id, id}

    Enum.group_by(sent, &elem(&1, 0), &elem(&1, 1))
  end

  defp reported_sessions(events) do
    for %Event{type: "agent.event", payload: %{kind: "session", data: %{"session_id" => session_id}}} = event <- events,
        do: {event.payload.run_id, session_id}
  end

  # The sessions of runs whose every part is here: a runner may be gone between two of them.
  defp sent_whole(events) do
    parts =
      for %Event{type: "agent.event", payload: %{kind: "transcript", data: %{"session_id" => session_id, "run_ids" => run_ids} = data}} = event <- events,
          is_list(run_ids),
          run_id <- run_ids,
          do: {{run_id, session_id, event.run_id, data["parts"]}, data["part"]}

    for {{run_id, session_id, _sent_by, count}, numbers} <- Enum.group_by(parts, &elem(&1, 0), &elem(&1, 1)),
        length(Enum.uniq(numbers)) == count,
        into: MapSet.new(),
        do: {run_id, session_id}
  end

  defp sent_sessions(events) do
    for %Event{type: "agent.event", payload: %{kind: "transcript", data: %{"session_id" => session_id, "run_ids" => run_ids}}} = event <- events,
        is_list(run_ids),
        run_id <- run_ids,
        do: {run_id, session_id, event.artifacts}
  end
end
