defmodule SymphonyElixir.RemoteRuns.TicketContext do
  @moduledoc """
  What a remote run's step walker reads of its ticket's past, carried in the run spec
  (`SymphonyElixir.RemoteRuns.RunSpec`, `context`) because the runner has none of Symphony's
  stores. `SymphonyElixir.PhaseSteps.RemoteSink` answers the walker's reads from it and from what
  the run itself recorded since.

  `gather/3` reads it at dispatch, through the same reads the walker makes on the Mac
  (`SymphonyElixir.PhaseSteps.LocalSink`):

    * `events`: the ticket's events the walker reads (`step.started`, `step.completed`, the phase
      marks `phase.entered` and `ticket.moved`, the findings, Code Review's change requests that
      stand (`SymphonyElixir.CodeReview.ChangeRequests`), the note that names what the Format and lint step's fixes wrote, the one that the base branch was merged in
      after a failure and any event that supersedes one), to
      skip a step that passed, run the failed tests first, go on where a run stopped and read QA's
      findings and what Code Review asked for;
    * `unproved_checks`: the checks of the plan no test or attachment proves yet;
    * `interrupted_run`: the ticket's last run, when a restart interrupted it in the phase the
      ticket is in now (`run_id`, `session_id`, `state`), else nil;
    * `artifacts`: the output the ticket's last step kept, by artifact id: an interrupted run's, which a
      restart carries to the step it goes on at, or a step's that paused on a Question, which an answer
      that sends it back carries to the agent;
    * `refused_checks_answer`: what a refusal of this run's open checks answers
      (`SymphonyElixir.ChecksHold.refusal_answer/3`), `:retry` or `:ask`;
    * `artifact_max_bytes`: the largest artifact Symphony keeps (`ledger.artifact_max_bytes`), never
      more than one report can carry through Cloudflare (`TransferLimits.artifact_max_bytes/1`), so
      the runner sets aside, as the Mac does, an output Symphony would refuse;
    * `answered_questions`: the ticket's answered Questions, as the findings step reads them
      (`asked_at` and the options' labels), so it does not ask again what was answered;
    * `handoff_state`: the state a handoff moves the ticket to, which the plan's checks step names
      when it asks to waive checks (`SymphonyElixir.ChecksHold.question/3`);
    * `pull_request`: the ticket's pull request as Symphony recorded it (`url`, `state`), nil when
      it has none yet, which the agent is told up front (`SymphonyElixir.Runner.KnownFacts`);
    * `pull_request_owed`: whether an earlier run pushed the ticket's work and opened no pull request
      (`SymphonyElixir.RemoteRuns.FinishedRun.pull_request_owed?/1`), so this one is told to open it;
    * `unsent_sessions`: the agent sessions of the ticket's ended runs that Symphony was never sent
      (`SymphonyElixir.RemoteRuns.SessionTranscripts.unsent_sessions/1`), which the runner sends when
      its sandbox holds them.

  `encode/1` makes it JSON (artifacts as base64) and `decode/1` reads it back as the walker reads
  its stores: events as `SymphonyElixir.TicketEvents.Event`, maps with atom keys.
  """

  alias SymphonyElixir.{ChecksHold, Config, Questions, TicketPullRequest, TransitionGuard}
  alias SymphonyElixir.CodeReview.ChangeRequests
  alias SymphonyElixir.PhaseSteps
  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.RemoteRuns.{FinishedRun, SessionTranscripts, TransferLimits}
  alias SymphonyElixir.TicketEvents.Event

  @walker_event_types ~w(step.started step.completed phase.entered ticket.moved finding.recorded finding.resolved finding.confirmed tests.ran)
  @marks ~w(step.started step.completed phase.entered ticket.moved)
  @check_states %{"open" => :open, "proved" => :proved, "waived" => :waived}
  # `ledger.artifact_max_bytes`'s default, for a context that does not say.
  @default_artifact_max_bytes 52_428_800

  @type t :: %{
          events: [Event.t()],
          unproved_checks: [map()],
          interrupted_run: %{run_id: String.t(), session_id: String.t() | nil, state: String.t()} | nil,
          artifacts: %{String.t() => binary()},
          refused_checks_answer: :retry | :ask,
          artifact_max_bytes: pos_integer(),
          answered_questions: [%{asked_at: DateTime.t(), options: [%{label: String.t()}]}],
          handoff_state: String.t() | nil,
          pull_request: %{url: String.t(), state: String.t()} | nil,
          pull_request_owed: boolean(),
          unsent_sessions: [SessionTranscripts.session()]
        }

  @doc "The context of a ticket with no past."
  @spec empty() :: t()
  def empty do
    %{
      events: [],
      unproved_checks: [],
      interrupted_run: nil,
      artifacts: %{},
      refused_checks_answer: :retry,
      artifact_max_bytes: @default_artifact_max_bytes,
      answered_questions: [],
      handoff_state: nil,
      pull_request: nil,
      pull_request_owed: false,
      unsent_sessions: []
    }
  end

  @doc """
  Reads the context of a run of `kind` on `ticket` (`repo_key`, `issue_id`) from Symphony's stores.
  Options: `run_id` (the run's), `phase` (the ticket's phase now, which an interrupted run must
  have been in) and `host_id` (the host the run goes to, which one its host's restart cut off must
  have worked on).
  """
  @spec gather(map(), atom(), keyword()) :: t()
  def gather(%{repo_key: repo_key, issue_id: issue_id}, kind, options) do
    run_id = Keyword.fetch!(options, :run_id)
    reads = %{repo_key: repo_key, issue_id: issue_id, run_id: run_id, phase: Keyword.get(options, :phase), host_id: Keyword.get(options, :host_id)}
    all = LocalSink.step_events(reads)
    newest = newest_mark(all)
    interrupted = interrupted_run(newest, reads)
    change_requests = all |> ChangeRequests.standing() |> MapSet.new(& &1.id)

    %{
      events: Enum.filter(all, &(walker_event?(&1) or &1.id in change_requests)),
      unproved_checks: LocalSink.unproved_checks(reads),
      interrupted_run: interrupted,
      artifacts: kept_output(interrupted, newest, reads),
      refused_checks_answer: ChecksHold.refusal_answer(all, run_id, Atom.to_string(kind)),
      artifact_max_bytes: TransferLimits.artifact_max_bytes(),
      answered_questions: {:ticket, repo_key, issue_id} |> Questions.answered() |> Enum.map(&answered_question/1),
      handoff_state: handoff_state(repo_key),
      pull_request: pull_request(repo_key, issue_id),
      pull_request_owed: FinishedRun.pull_request_owed?(issue_id),
      unsent_sessions: SessionTranscripts.unsent_sessions(issue_id)
    }
  end

  @doc """
  `context` cut to at most `max_bytes` of JSON, as the run spec carries it: first without the
  interrupted run's kept output (`artifacts`), so the step it goes on at runs again, then without
  its oldest events, a quarter at a time, so the walker forgets the oldest of what passed and runs
  it again. A context of no artifact and no event is answered whole.
  """
  @spec cap(t(), pos_integer()) :: t()
  def cap(context, max_bytes) when is_integer(max_bytes) and max_bytes > 0 do
    cond do
      encoded_size(context) <= max_bytes -> context
      context.artifacts != %{} -> cap(%{context | artifacts: %{}}, max_bytes)
      context.events != [] -> cap(%{context | events: Enum.drop(context.events, max(1, div(length(context.events), 4)))}, max_bytes)
      true -> context
    end
  end

  defp encoded_size(context), do: context |> encode() |> Jason.encode!() |> byte_size()

  @doc "The context as plain JSON data."
  @spec encode(t()) :: map()
  def encode(context) do
    context
    |> Map.update!(:events, fn events -> Enum.map(events, &Event.to_record/1) end)
    |> Map.update!(:artifacts, fn artifacts -> Map.new(artifacts, fn {id, bytes} -> {id, Base.encode64(bytes)} end) end)
    |> Map.update!(:unproved_checks, &encode_checks/1)
    |> Jason.encode!()
    |> Jason.decode!()
  end

  @doc "Reads back what `encode/1` made, as the runner receives it; nil is the empty context."
  @spec decode(map() | nil) :: t()
  def decode(nil), do: empty()

  def decode(%{} = encoded) do
    %{
      events: encoded |> Map.get("events", []) |> Enum.map(&decode_event/1),
      unproved_checks: encoded |> Map.get("unproved_checks", []) |> decode_checks(),
      interrupted_run: encoded |> Map.get("interrupted_run") |> with_atom_keys(),
      artifacts: encoded |> Map.get("artifacts", %{}) |> Map.new(fn {id, encoded_bytes} -> {id, Base.decode64!(encoded_bytes)} end),
      refused_checks_answer: if(Map.get(encoded, "refused_checks_answer") == "ask", do: :ask, else: :retry),
      artifact_max_bytes: Map.get(encoded, "artifact_max_bytes") || @default_artifact_max_bytes,
      answered_questions: encoded |> Map.get("answered_questions", []) |> Enum.map(&decode_answered_question/1),
      handoff_state: Map.get(encoded, "handoff_state"),
      pull_request: encoded |> Map.get("pull_request") |> with_atom_keys(),
      pull_request_owed: Map.get(encoded, "pull_request_owed") == true,
      unsent_sessions: encoded |> Map.get("unsent_sessions", []) |> with_atom_keys()
    }
  end

  @doc "Open checks of the plan (`unproved_checks`) as plain JSON data, as `decode_checks/1` reads them back."
  @spec encode_checks([map()]) :: [map()]
  def encode_checks(checks) when is_list(checks), do: checks |> Jason.encode!() |> Jason.decode!()

  @doc "Reads back what `encode_checks/1` made."
  @spec decode_checks([map()]) :: [map()]
  def decode_checks(encoded) when is_list(encoded), do: Enum.map(encoded, &decode_check/1)

  @doc """
  `value` with the keys of its maps, at any depth, as the atoms the code already knows; a key that
  names no known atom stays a string, so JSON never makes atoms.
  """
  @spec with_atom_keys(term()) :: term()
  def with_atom_keys(%{} = map), do: Map.new(map, fn {key, value} -> {atom_key(key), with_atom_keys(value)} end)
  def with_atom_keys(list) when is_list(list), do: Enum.map(list, &with_atom_keys/1)
  def with_atom_keys(value), do: value

  defp atom_key(key) when is_atom(key), do: key

  defp atom_key(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> key
  end

  defp walker_event?(%Event{type: "note", payload: %{signal: signal}}), do: signal in [PhaseSteps.base_merged_signal(), PhaseSteps.fixes_written_signal()]
  defp walker_event?(%Event{type: type, supersedes: supersedes}), do: type in @walker_event_types or not is_nil(supersedes)

  defp newest_mark(events) do
    case Enum.filter(events, &(&1.type in @marks)) do
      [] -> nil
      marks -> Enum.max_by(marks, &{DateTime.to_unix(&1.at, :microsecond), &1.seq})
    end
  end

  defp interrupted_run(%Event{run_id: run_id}, reads) when is_binary(run_id) do
    case LocalSink.find_interrupted_run(reads, run_id) do
      %{} = run -> %{run_id: run_id, session_id: Map.get(run, :session_id), state: run.state}
      nil -> nil
    end
  end

  defp interrupted_run(_newest, _reads), do: nil

  defp kept_output(nil, %Event{payload: %{outcome: "paused"}} = newest, reads), do: read_output(newest, reads)
  defp kept_output(%{}, %Event{type: "step.completed"} = newest, reads), do: read_output(newest, reads)
  defp kept_output(_interrupted, _newest, _reads), do: %{}

  defp read_output(%Event{artifacts: [id | _rest]}, reads) do
    case LocalSink.read_artifact(reads, id) do
      {:ok, bytes} -> %{id => bytes}
      {:error, _gone} -> %{}
    end
  end

  defp read_output(_kept_nothing, _reads), do: %{}

  defp decode_event(encoded) do
    record = with_atom_keys(encoded)
    at = with({:ok, at, _offset} <- DateTime.from_iso8601(record.at || ""), do: at)
    Event.normalize(%{record | at: at})
  end

  # The ticket's pull request as Symphony recorded it; nil before it opens one.
  defp pull_request(repo_key, issue_id) do
    case TicketPullRequest.get(repo_key, issue_id) do
      %{pr_url: url, state: state} when is_binary(url) -> %{url: url, state: state}
      _none -> nil
    end
  end

  # A repository Symphony cannot read the settings of names no state.
  defp handoff_state(repo_key) do
    case Config.settings_for_repo(repo_key) do
      {:ok, settings} -> TransitionGuard.target(:handoff, %{settings: settings})
      _unreadable -> nil
    end
  end

  defp answered_question(question), do: %{asked_at: question.asked_at, options: Enum.map(question.options, &%{label: &1.label})}

  defp decode_answered_question(encoded) do
    {:ok, asked_at, _offset} = DateTime.from_iso8601(encoded["asked_at"])
    %{asked_at: asked_at, options: Enum.map(encoded["options"] || [], &%{label: &1["label"]})}
  end

  defp decode_check(encoded) do
    check = with_atom_keys(encoded)
    Map.update(check, :state, :open, &Map.get(@check_states, &1, :open))
  end
end
