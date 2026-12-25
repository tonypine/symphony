defmodule SymphonyElixir.Runner.SessionTranscripts do
  @moduledoc """
  The agent sessions of a run on a host, sent to Symphony whole so each is kept on the ticket for good, as a run's on
  the Mac is (`SymphonyElixir.RemoteRuns.SessionTranscripts` puts them on their runs' `run.ended`).

  `send_own/1` sends every session the run reported (`agent.event` of kind `session`), at the run's end whatever its
  kind and however it ended; `send_after_walk/2` does for a walk the runner killed or that crashed. `send_earlier/1` sends, as the ticket's next run starts, the sessions of earlier runs whose
  runner was gone before it could, when this sandbox still holds their files.

  A session goes as an artifact of kind `transcript` on an `agent.event` of kind `transcript`, so the run's secrets are
  taken out of it as out of any report (`SymphonyElixir.Runner.SecretRedaction.redact_request/1`), entry by entry. One
  larger than Symphony keeps in one artifact (`ledger.artifact_max_bytes`) goes in several, cut between entries: nothing
  of it is left out, but an entry too large for one by itself, in whose place an entry says so.
  """

  require Logger

  alias SymphonyElixir.Artifacts.Transcript
  alias SymphonyElixir.PhaseSteps.RemoteSink
  alias SymphonyElixir.RemoteRuns.TicketContext
  alias SymphonyElixir.Runner.{Mcp, Prepare, ReportBuffer, SecretRedaction}

  # Taking a secret out writes an entry's JSON anew, whose size may differ a little from the file's.
  @part_percent 90

  @doc "Sends the sessions of the run `context` walks. A session whose file is not there is named on the ticket."
  @spec send_own(map()) :: :ok
  def send_own(%{harness_id: "claude"} = context) do
    context.report_buffer
    |> ReportBuffer.journal()
    |> unsent_sessions()
    |> Enum.each(fn session_id ->
      case find_file(context, session_id) do
        {:ok, path} -> send_file(context, path, %{session_id: session_id, run_ids: [context.run_id]})
        :none -> tell_not_kept(context, session_id, "the agent left no session file")
      end
    end)
  end

  # Another harness keeps no session file Symphony reads.
  def send_own(_context), do: :ok

  @doc """
  `send_own/1` for a walk that was killed or crashed before it could, from the run's `spec` and its walk's `options`
  (`SymphonyElixir.Runner.Walk.run/2`). The run's end is reported whatever comes of it: what failed is logged and on the ticket.
  """
  @spec send_after_walk(map(), keyword()) :: :ok
  def send_after_walk(spec, options) do
    report_buffer = Keyword.get(options, :report_buffer, ReportBuffer)

    send_own(%{
      run_id: spec["run_id"],
      workspace: Keyword.get(options, :workspace) || Prepare.default_workspace(),
      harness_id: Mcp.agent_harness(spec),
      ticket_context: TicketContext.decode(spec["context"]),
      report_buffer: report_buffer,
      answer_dir: ReportBuffer.directory(report_buffer)
    })
  catch
    kind, reason ->
      Logger.error("Runner could not send the sessions of run #{spec["run_id"]}: #{Exception.format(kind, reason, __STACKTRACE__)}")
      text = "The agent's sessions of this run could not be sent: " <> SecretRedaction.first_characters(Exception.format_banner(kind, reason), 1_000)
      _seq = ReportBuffer.append("note", %{text: text}, nil, server: Keyword.get(options, :report_buffer, ReportBuffer))
      :ok
  end

  @doc "Sends the sessions of the ticket's earlier runs that Symphony was not sent (`unsent_sessions`) and this sandbox holds."
  @spec send_earlier(map()) :: :ok
  def send_earlier(context) do
    Enum.each(context.ticket_context.unsent_sessions, fn session ->
      case find_file(context, session.session_id) do
        {:ok, path} -> send_file(context, path, session)
        # The sandbox that holds it may be another host's.
        :none -> Logger.info("Runner found no file of the earlier session session_id=#{session.session_id}")
      end
    end)
  end

  # A walk killed after it sent a session (`SymphonyElixir.Runner`) has it in the journal already.
  defp unsent_sessions(journal) do
    sent = for %{"payload" => %{"kind" => "transcript", "data" => %{"part" => count, "parts" => count} = data}} <- journal, do: data["session_id"]
    journal |> Enum.flat_map(&reported_session/1) |> Enum.uniq() |> Enum.reject(&(&1 in sent))
  end

  defp reported_session(%{"type" => "agent.event", "payload" => %{"kind" => "session", "data" => data}}), do: [data["session_id"]]
  defp reported_session(_report), do: []

  # A QA pass may run its session in a folder of its own.
  defp find_file(context, session_id) do
    with :none <- Transcript.locate(:claude, context.workspace, session_id, nil), do: Transcript.find_session(:claude, session_id)
  end

  defp send_file(context, path, session) do
    part_max_bytes = div(context.ticket_context.artifact_max_bytes * @part_percent, 100)

    case File.read(path) do
      {:ok, bytes} -> bytes |> Transcript.split(part_max_bytes) |> send_parts(context, session)
      {:error, reason} -> tell_not_kept(context, session.session_id, "its file could not be read (#{:file.format_error(reason)})")
    end
  end

  defp send_parts(parts, context, session) do
    count = length(parts)

    for {part, number} <- Enum.with_index(parts, 1) do
      label = Transcript.part_label("Agent session #{session.session_id}", number, count)

      with [id] <- RemoteSink.keep_artifact(context, part, %{kind: "transcript", label: label, extension: ".jsonl"}) do
        payload = %{run_id: context.run_id, kind: "transcript", data: Map.merge(session, %{part: number, parts: count})}
        RemoteSink.record_event(context, "agent.event", payload, artifacts: [id])
      end
    end
  end

  defp tell_not_kept(context, session_id, why) do
    RemoteSink.record_event(context, "note", %{text: "The agent's session #{session_id} could not be kept: #{why}."}, [])
  end
end
