defmodule SymphonyElixir.RemoteRuns.SessionTranscripts do
  @moduledoc """
  The agent sessions the runners on hosts sent whole (`SymphonyElixir.Runner.SessionTranscripts`), on the runs they are of.

  A runner sends each session as an artifact of an `agent.event` of kind `transcript`, which names the session and the
  runs it is of (`data`: `session_id`, `run_ids`, `part`, `parts`). `attach_to_ended_runs/1` puts those artifacts on the
  runs' `run.ended`, where a run on the Mac has its own, so both are read the same way. It runs after each of the two is
  written, whichever comes first: a stopped run ends before its runner's last reports. A run named by another's runner
  gets a session only when it reported that session itself: a sandbox is not trusted to name what it acts on.
  """

  require Logger

  alias SymphonyElixir.{RunStore, TicketEvents}
  alias SymphonyElixir.TicketEvents.Event

  @typedoc "A session and the runs of the ticket that reported it."
  @type session :: %{session_id: String.t(), run_ids: [String.t()]}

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
    ended = for %Event{type: "run.ended", payload: %{run_id: run_id}} <- events, into: MapSet.new(), do: run_id
    sent = for {run_id, session_id, _artifacts} <- sent_sessions(events), into: MapSet.new(), do: {run_id, session_id}

    unsent =
      for {run_id, session_id} = reported <- reported_sessions(events),
          run_id in ended,
          reported not in sent,
          uniq: true,
          do: {session_id, run_id}

    unsent
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {session_id, run_ids} -> %{session_id: session_id, run_ids: run_ids} end)
  end

  defp read(issue_id), do: RunStore.list_ticket_events(issue_id, types: ["agent.event", "run.ended"])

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

  defp sent_sessions(events) do
    for %Event{type: "agent.event", payload: %{kind: "transcript", data: %{"session_id" => session_id, "run_ids" => run_ids}}} = event <- events,
        is_list(run_ids),
        run_id <- run_ids,
        do: {run_id, session_id, event.artifacts}
  end
end
