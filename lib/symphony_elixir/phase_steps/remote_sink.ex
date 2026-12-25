defmodule SymphonyElixir.PhaseSteps.RemoteSink do
  @moduledoc """
  `SymphonyElixir.PhaseSteps.StepSink` inside a remote runner, which has none of Symphony's stores.

  Writes become reports in the runner's buffer (`SymphonyElixir.Runner.ReportBuffer`), which
  `SymphonyElixir.Runner.RunApiClient` delivers to the Run API. Only the types a runner may report
  (`SymphonyElixir.RemoteRuns.Report.reportable_types/0`) are taken: any other raises, since the
  endpoint would refuse its batch for good.

    * `record_event/4`: one report; the output it kept rides on it (one artifact per report).
    * `keep_artifact/3`: the bytes are kept on the sandbox's disk, beside the buffer, under an id
      of the runner's, until the event that carries them is recorded.
      Bytes that hold one of the run's secrets and are not text (`SymphonyElixir.Runner.SecretRedaction`), or that Symphony would refuse (over the context's
      `artifact_max_bytes`, or not of a type their kind accepts), are set aside with a note saying
      why, and the step goes on without them.
    * `attach_artifacts/3`: each transcript is reported as a `step.transcript` naming the event
      and step it belongs to, which Symphony puts on that event.
    * `refuse_checks/2`: the refusal is reported as `checks.refused` with the checks' ids and the
      head the run met them on, which Symphony records as the Mac's refusal does
      (`SymphonyElixir.ChecksHold.refused/4`).
    * `ask_question/3`: the question is posted to the Run API (`POST <api_url>/questions`) through
      the run's client once Symphony holds the run's reports (up to 30 seconds), so it knows which
      answers the run already went on from; an answer Symphony already holds is handed to the run's answers
      (`SymphonyElixir.Runner.Answers`) at once.

  Reads come from the ticket's past the run spec carried at dispatch (`ticket_context`,
  `SymphonyElixir.RemoteRuns.TicketContext`), from what this run recorded since (the buffer's
  journal), as events numbered after the past ones, and from the events Symphony recorded for the
  run's agent through its forwarded tools (the buffer's `remembered/1`, with Symphony's ids). The
  past comes first, in its own order; then what this run recorded and what it was answered, in the
  order the runner took them, on the runner's clock alone: a remembered event's time is when the
  runner received it, never Symphony's `at`, so a sandbox whose clock drifts from Symphony's
  still finds the agent's end of a step it is waiting on. The
  plan's open checks and what a refusal of them answers are read from the Run API
  (`GET <api_url>/unproved_checks`), and from what dispatch foresaw (`TicketContext`'s
  `unproved_checks` and `refused_checks_answer`) when it cannot be reached. The same answer names
  the proofs the step judges (`proof_claims`) and the checks the run asked the Conductor to waive
  (`waiver_requests`), and the plan version they are of (`plan_version`); none are judged, waited for or named when Symphony
  cannot be reached. The wait for
  the Conductor's answers (`await_waiver_answers/2`) is a call to the Run API that lasts until they come.

  The walker's context carries `ticket_context`, `run_id` and, optionally, `report_buffer` (the
  buffer's process, `ReportBuffer` by default), `run_api` (the client's, `RunApiClient` by
  default) and `answers` (`Answers` by default).
  """

  @behaviour SymphonyElixir.PhaseSteps.StepSink

  require Logger

  alias SymphonyElixir.Artifacts
  alias SymphonyElixir.RemoteRuns.{Report, TicketContext}
  alias SymphonyElixir.Runner.{Answers, ReportBuffer, RunApiClient, SecretRedaction}
  alias SymphonyElixir.TicketEvents.Event

  @delivery_wait_ms 30_000

  @impl true
  def record_event(context, type, payload, opts) do
    artifact = opts |> Keyword.get(:artifacts, []) |> report_artifact(context)
    append(context, type, payload, artifact, Keyword.get(opts, :head_sha))
  end

  @impl true
  def keep_artifact(context, bytes, %{kind: kind, label: label, extension: extension}) do
    case store_artifact(context, bytes, {kind, label, extension}) do
      {:ok, id} ->
        [id]

      {:error, reason} ->
        tell_not_kept(context, label, reason)
        []
    end
  end

  defp tell_not_kept(context, label, reason) do
    why = refusal_text(reason)
    Logger.warning("Runner could not keep #{label}: #{why}")
    record_event(context, "note", %{text: SecretRedaction.first_characters("#{label} could not be kept: #{why}", 4_000)}, [])
  end

  # Every file the runner keeps for the ticket passes here, whoever wrote it.
  defp store_artifact(context, bytes, {kind, label, extension}) do
    id = "runner-" <> Event.ulid(DateTime.utc_now())

    kept = Jason.encode!(%{kind: kind, label: label, extension: extension, bytes: Base.encode64(bytes)})

    with :ok <- SecretRedaction.check_file(bytes),
         :ok <- Artifacts.check_bytes(kind, bytes, extension, max_bytes: context.ticket_context.artifact_max_bytes),
         :ok <- File.mkdir_p(artifacts_directory(context)),
         :ok <- File.write(artifact_path(context, id), kept),
         do: {:ok, id}
  end

  @doc """
  Keeps a QA pass's evidence, or a coding run's look at its app, titled as a coding run's and never as
  QA's (`t:SymphonyElixir.Runner.UiTools.evidence/0`): each picture, element
  tree, report file and gap list as an artifact (`screenshot` for a picture, `report` for a tree and
  the gap list, `log` for a report file) carried by one `note` naming it, and an environment fault
  or a plain note as a `note` alone. A file the runner cannot read, or whose bytes Symphony would
  refuse, is named by a note with why. Answers the ids of the artifacts it kept, in order.
  """
  @spec keep_ui_evidence(map(), [map()]) :: [String.t()]
  def keep_ui_evidence(context, evidence), do: Enum.flat_map(evidence, &keep_one_evidence(context, &1))

  @evidence_titles %{picture: {"screenshot", "picture"}, tree: {"report", "element tree"}, gaps: {"report", "gap list"}, report: {"log", "report"}}

  defp keep_one_evidence(context, %{kind: :fault, label: label}) do
    _recorded = record_event(context, "note", %{text: note_text("#{evidence_owner(context)} environment fault: ", label)}, [])
    []
  end

  defp keep_one_evidence(context, %{kind: :note, label: label}) do
    _recorded = record_event(context, "note", %{text: note_text("#{evidence_pass(context)}: ", label)}, [])
    []
  end

  defp keep_one_evidence(context, %{kind: kind, label: label} = evidence) do
    {artifact_kind, what} = Map.fetch!(@evidence_titles, kind)
    title = "#{evidence_owner(context)} #{what}"

    with {:ok, bytes} <- evidence_bytes(evidence),
         {:ok, id} <- store_artifact(context, bytes, {artifact_kind, String.slice(Path.basename(label), 0, 200), evidence_extension(label)}) do
      _recorded = record_event(context, "note", %{text: note_text("#{title}: ", label)}, artifacts: [id])
      [id]
    else
      {:error, reason} ->
        why = refusal_text(reason)
        Logger.warning("Runner could not keep #{label}: #{why}")
        _recorded = record_event(context, "note", %{text: note_text("#{evidence_pass(context)}: ", "the #{title} #{label} could not be kept: #{why}")}, [])
        []
    end
  end

  # A QA pass's evidence is QA's; a coding run's look at its app is never called so.
  defp evidence_owner(%{kind: kind}) when kind not in ["qa", nil], do: "Coding run"
  defp evidence_owner(_context), do: "QA"

  defp evidence_pass(%{kind: kind}) when kind not in ["qa", nil], do: "Coding run UI"
  defp evidence_pass(_context), do: "QA pass"

  defp refusal_text(:too_large), do: "it is larger than a ticket's file may be"
  defp refusal_text(:unsupported_mime), do: "its bytes are not of a type the ticket keeps"
  defp refusal_text(reason) when is_binary(reason), do: reason
  defp refusal_text(reason), do: to_string(:file.format_error(reason))

  defp evidence_bytes(%{bytes: bytes}), do: {:ok, bytes}
  defp evidence_bytes(%{lost: why}), do: {:error, why}
  defp evidence_bytes(%{path: path}), do: File.read(path)

  defp evidence_extension(label) do
    extension = label |> Path.extname() |> String.downcase()
    if Regex.match?(~r/\A\.[a-z0-9]{1,10}\z/, extension), do: extension, else: ".txt"
  end

  defp note_text(prefix, text), do: SecretRedaction.first_characters(prefix <> text, 4_000)

  @impl true
  def step_events(context) do
    past = context.ticket_context.events
    last_seq = past |> Enum.map(&(&1.seq || 0)) |> Enum.max(fn -> 0 end)
    own = Enum.map(ReportBuffer.journal(buffer(context)), &journal_event(&1, last_seq, context))
    agents = Enum.map(ReportBuffer.remembered(buffer(context)), &remembered_event/1)
    past ++ Enum.sort_by(own ++ agents, &DateTime.to_unix(&1.at, :microsecond))
  end

  @impl true
  def read_ticket_events(context), do: {:ok, step_events(context)}

  @impl true
  def plan_version(context), do: context |> read_checks() |> elem(4)

  @impl true
  def unproved_checks(context), do: context |> read_checks() |> elem(0)

  @impl true
  def proof_claims(context), do: context |> read_checks() |> elem(2)

  # Symphony judges the proofs again when it applies the report; only the runner sees the checkout, so
  # the report names the attached files it no longer holds and the proofs whose test it does not hold,
  # each with what is missing (`test_faults`).
  @impl true
  def prove_searched(context, checks), do: append(context, "checks.searched", %{check_ids: Enum.map(checks, & &1.id), head: head(context)}, nil, nil)

  @impl true
  def refuse_checks(context, checks) do
    missing = for %{rests_on: %{file: path}, unproved: _fault} <- checks, do: path
    found_again = for %{rests_on: %{search: _text}, unproved: _fault} = check <- checks, do: check.id
    test_faults = for %{rests_on: %{test: _file}, unproved: %{reason: "test_not_found", text: text}} = check <- checks, do: {check.id, text}

    payload = %{
      check_ids: Enum.map(checks, & &1.id),
      head: head(context),
      missing_files: missing,
      missing_tests: Enum.map(test_faults, &elem(&1, 0)),
      test_faults: Map.new(test_faults),
      found_again: found_again
    }

    :ok = append(context, "checks.refused", payload, nil, nil)
    context |> read_checks() |> elem(1)
  end

  @impl true
  def waiver_requests(context), do: for(%{"check_id" => id} = request <- context |> read_checks() |> elem(3), do: %{check_id: id, refusal: request["refusal"]})

  @impl true
  def await_waiver_answers(context, check_ids) do
    case RunApiClient.await_waiver_answers(check_ids, Map.get(context, :run_api, RunApiClient)) do
      {:ok, %{"refused" => refused, "unanswered" => unanswered}} ->
        refused = for %{"check_id" => id, "reason" => reason} <- refused, do: %{check_id: id, reason: reason}
        {:ok, %{refused: refused, unanswered: unanswered}}

      {:ok, body} ->
        {:error, {:unexpected_answer, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def ask_question(context, request, step_id) do
    run_api = Map.get(context, :run_api, RunApiClient)
    deliver_reports(run_api)

    case RunApiClient.ask_question(Map.put(request, :step_id, step_id), run_api) do
      {:ok, %{"question_id" => question_id} = asked} ->
        if answer = asked["answer"], do: Answers.deliver(question_id, answer, Map.get(context, :answers, Answers))
        {:ok, question_id}

      {:ok, body} ->
        {:error, {:unexpected_answer, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Reports Symphony does not take in time are no reason not to ask.
  defp deliver_reports(run_api) do
    RunApiClient.await_delivered(run_api, @delivery_wait_ms)
  catch
    :exit, _late -> :late
  end

  @impl true
  def answered_questions(context), do: context.ticket_context.answered_questions

  @impl true
  def handoff_state(context), do: context.ticket_context.handoff_state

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
    payload = %{event_id: event.id, step_id: Map.get(event.payload, :step_id)}
    Enum.each(artifact_ids, &append(context, "step.transcript", payload, report_artifact([&1], context), nil))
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

  # The checks and the answer a refusal gets, read now from Symphony, else as dispatch foresaw them.
  defp read_checks(context) do
    case RunApiClient.unproved_checks(Map.get(context, :run_api, RunApiClient)) do
      {:ok, %{"unproved_checks" => checks, "refused_checks_answer" => answer} = body} when is_list(checks) ->
        claims = body |> Map.get("proof_claims") |> List.wrap() |> TicketContext.decode_checks()
        {TicketContext.decode_checks(checks), if(answer == "ask", do: :ask, else: :retry), claims, List.wrap(body["waiver_requests"]), body["plan_version"]}

      other ->
        Logger.warning("Runner read the plan's open checks from its spec: the Run API could not answer (#{inspect(other)})")
        {context.ticket_context.unproved_checks, context.ticket_context.refused_checks_answer, [], [], nil}
    end
  catch
    :exit, reason ->
      Logger.warning("Runner read the plan's open checks from its spec: its Run API client is not running (#{inspect(reason)})")
      {context.ticket_context.unproved_checks, context.ticket_context.refused_checks_answer, [], [], nil}
  end

  defp head(%{changes: %{head: head}}) when is_binary(head), do: head
  defp head(_context), do: nil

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

  # An event Symphony recorded for the run's agent, as its forwarded tool answered it, at the time
  # the runner received it.
  defp remembered_event(record) do
    {received_at, record} = record |> TicketContext.with_atom_keys() |> Map.pop(:received_at)
    {:ok, at, _offset} = DateTime.from_iso8601(received_at || record.at)
    artifacts = record |> Map.get(:artifacts, []) |> Enum.map(&artifact_id/1)
    Event.normalize(Map.merge(record, %{at: at, artifacts: artifacts}))
  end

  defp artifact_id(%{id: id}), do: id
  defp artifact_id(id), do: id

  defp artifacts_directory(context), do: Path.join(ReportBuffer.directory(buffer(context)), "artifacts")
  defp artifact_path(context, id), do: Path.join(artifacts_directory(context), id <> ".json")

  defp buffer(context), do: Map.get(context, :report_buffer, ReportBuffer)
end
