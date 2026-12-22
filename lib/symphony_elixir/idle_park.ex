defmodule SymphonyElixir.IdlePark do
  @moduledoc """
  The park of an idle run: Symphony holds a ticket whose run made no new commit and no state change
  in the phase it is in, or whose run's end waited on GitHub past its hour without a decision
  (`SymphonyElixir.RunEnd`, `hold/7`). It never leaves
  the phase, so the PR and CI watcher keeps watching it (TP-1175). A Rework a person answered a
  question in is not parked when its run changes nothing: the runner hands its unchanged PR head
  back to Code Review with the answer as the reason (TP-1596), as an answered QA rework goes back to
  QA (TP-1579). The answer to this park's own question is not such an answer: a run that changes
  nothing after "Run it again" is parked again.

  A hold is a stop like a dispatch loop's (`SymphonyElixir.DispatchLoop`), so it asks its question
  through the one path (`SymphonyElixir.Questions`, `hold_question_attrs/4`): "Run it again"
  (recommended), "Start it over from main" or "Keep it paused". The answer's option is Unblock,
  Restart or nothing (`SymphonyElixir.DispatchLoop.answer_move/1`). Beside the question the ticket's
  pause holds an `:environment` reason the Director may release (`reason/1`), which says why in plain
  words and what the PR read when the hold was set: the head the park left and its CI. The silent-wait
  report lists it from that reason (`silent_bound/0`), with its age.

  The watcher lifts the hold when that changes (`settle/3`): the PR has a later head than the park
  left, or its checks reported green or red where they had not. The ticket then continues in its
  phase, and a CI Fix ticket whose head went green returns to where it came from.

  A ticket parked before TP-1175 sits in `Backlog`. Unblock moves it back to the phase it was
  parked from (`parked_from/2`), with its workspace and branch as they are, then answers its
  question, which empties the record's counted runs. The record's newest move signal, the park's own
  (`"blocked"` with `reason: "idle_park"`, `signal_reason/0`), says it was parked and the phase it
  left; one that names no phase goes back to `In Progress`. `question_attrs/2` and `ask/4` stay for
  such a ticket, whose start-up backfill (`SymphonyElixir.IdlePark.Backfill`) still asks in those
  words.
  """

  require Logger

  alias SymphonyElixir.{DispatchLoop, Pauses, Questions, TicketEvents, TicketState}
  alias SymphonyElixir.HumanActions.PlainWords

  @signal_reason "idle_park"
  @park_state "Backlog"
  @resume_state "In Progress"
  @leave_parked "Leave it parked"
  @idle_turns 2
  @silent_bound "no_progress"
  @setter %{kind: :rule, name: "No-progress pause"}
  @said_max 300
  @ended_outcomes ["skipped", "failed"]

  @typedoc "Why a run is parked: it changed nothing, or its end waited on GitHub past its hour (on what, in plain words)."
  @type cause :: :changed_nothing | :no_pull_request | {:waited, String.t()}

  @typedoc "What the idle run said on the ticket's history: its last note and its last skipped or failed step's reason."
  @type said :: %{optional(:note) => String.t(), optional(:step) => String.t()}

  @typedoc "The watcher's record of a ticket's PR, as far as a hold reads it."
  @type watch :: %{optional(:head_sha) => String.t() | nil, optional(:facts) => map(), optional(atom()) => term()}

  @doc "How many turns in a row that change nothing park a run: its last #{@idle_turns}; the backfill of an older park says it."
  @spec idle_turns() :: pos_integer()
  def idle_turns, do: @idle_turns

  @doc "The `reason` of a park's move signal."
  @spec signal_reason() :: String.t()
  def signal_reason, do: @signal_reason

  @doc "The `bound` of a held ticket's entry in the silent-wait report (`SymphonyElixir.PrWatch.silent_waits/1`)."
  @spec silent_bound() :: String.t()
  def silent_bound, do: @silent_bound

  @doc """
  The question a hold asks on the ticket `name` (its identifier), held in `phase` for `cause`
  (`t:cause/0`): a `SymphonyElixir.Questions.ask/3` request whose options are Unblock
  ("#{DispatchLoop.option_label(:unblock)}", recommended), Restart
  ("#{DispatchLoop.option_label(:restart)}") and nothing ("#{DispatchLoop.option_label(:keep)}").
  Its `why` quotes what the run said (`said/2`): its last note and the reason of its last skipped or
  failed step, so the person reads the run's own reason (MOT-104, TP-1566).
  """
  @spec hold_question_attrs(String.t(), String.t(), cause(), said()) :: map()
  def hold_question_attrs(name, phase, cause, said \\ %{}) when is_binary(name) and is_binary(phase) and is_map(said) do
    title = "#{name} is paused in #{phase}: #{hold_title_cause(cause)}"

    %{
      title: title,
      question: "#{title}. Should Symphony run it again where it stopped, start it over from main, or keep it paused?",
      why:
        hold_why_cause(name, cause) <>
          "Symphony keeps it in #{phase} with its work and goes on watching its pull request; the comment on the ticket says what it committed and pushed." <>
          said_why(said),
      if_unanswered: "#{name} stays paused in #{phase} until its pull request gets a new commit or its checks report.",
      recommendation_reason: "A new run continues from the work so far, with nothing lost.",
      options: [
        %{label: DispatchLoop.option_label(:unblock), effect: "Symphony starts a new run on #{name} where it stopped, with its commits.", recommended: true},
        %{
          label: DispatchLoop.option_label(:restart),
          effect: "Symphony closes the pull request of #{name}, drops its work and starts again from the main branch.",
          recommended: false
        },
        %{label: DispatchLoop.option_label(:keep), effect: "#{name} stays paused in #{phase} until you decide.", recommended: false}
      ]
    }
  end

  defp hold_title_cause(:changed_nothing), do: "its run changed nothing"
  defp hold_title_cause(:no_pull_request), do: "its runs open no pull request"
  defp hold_title_cause({:waited, _wait}), do: "its run's end waited on GitHub for an hour"

  defp hold_why_cause(name, :changed_nothing),
    do: "The run on #{name} made no new commit, changed no file and moved it nowhere, so another run would repeat it. "

  defp hold_why_cause(name, :no_pull_request),
    do: "Two runs in a row on #{name} pushed their work to GitHub and opened no pull request, so there is nothing to review. "

  # What the wait was on is the hold's reason and the park's note; a question says it in plain words.
  defp hold_why_cause(name, {:waited, _wait}),
    do: "The run on #{name} ended, and for an hour GitHub gave Symphony nothing to decide what comes next from. "

  @doc """
  Holds the ticket (named `name`) in `phase` for `cause` (`t:cause/0`): its pause gets the reason
  that says why and what the PR read (`watch`, the watcher's record, nil when it has none), and the
  hold's question (`hold_question_attrs/4`), which the Inbox lists. A question the store refuses is
  logged: the reason, which the Director releases with Unblock, holds the ticket on its own.

  `run_id` is the idle run's: its question quotes what that run said (`said/2`), nothing when nil.

  `left_head` is the head the park leaves on the branch, nil when it knows of none. A park can push,
  so the watcher's record may be older than the branch: the reason then keeps `left_head` as its
  `head`, the record's head as its `earlier_head` and no CI, so neither the park's own push nor a
  late read of the older head lifts the hold (`settle/3`).
  """
  @spec hold(Questions.ticket(), String.t(), String.t(), cause(), watch() | nil, String.t() | nil, String.t() | nil) :: :ok
  def hold({:ticket, _repo_key, issue_id} = ticket, name, phase, cause, watch, left_head \\ nil, run_id \\ nil)
      when is_binary(name) and is_binary(phase) do
    text = hold_text(phase, cause)
    waits_on = watch |> read_at() |> left_on(left_head) |> Map.put(:condition, @signal_reason)
    _ = Pauses.set(ticket, %{kind: :environment, waits_on: waits_on, text: String.slice(text, 0, 300), releasable: true})

    case Questions.ask(ticket, hold_question_attrs(name, phase, cause, said(issue_id, run_id))) do
      {:ok, _question} -> :ok
      {:error, reason} -> Logger.warning("Failed to ask the hold's question for #{name}: #{inspect(reason)}")
    end

    :ok
  end

  defp hold_text(phase, :changed_nothing), do: "No progress: the run in #{phase} made no new commit and no state change"
  defp hold_text(phase, :no_pull_request), do: "No pull request: two runs in a row in #{phase} pushed their work and opened none"
  defp hold_text(phase, {:waited, wait}), do: "No decision: the run's end in #{phase} waited an hour on GitHub (#{wait})"

  @doc """
  What the run `run_id` said on the ticket `issue_id`'s history: the text of its newest note and
  the reason of its newest step it ended `skipped` or `failed`, each in plain words and at most
  #{@said_max} characters. Empty with no run, or when the run recorded neither.
  """
  @spec said(String.t(), String.t() | nil) :: said()
  def said(issue_id, run_id) when is_binary(issue_id) and is_binary(run_id) do
    # A store that can't be read answers `{:error, reason}`, which says nothing.
    newest = issue_id |> TicketEvents.query(types: ["note", "step.completed"], run_id: run_id, limit: :all) |> List.wrap() |> Enum.reverse()

    %{note: Enum.find_value(newest, &note_text/1), step: Enum.find_value(newest, &step_reason/1)}
    |> Map.reject(fn {_key, text} -> is_nil(text) end)
  end

  def said(_issue_id, _run_id), do: %{}

  defp note_text(%{type: "note", actor: %{kind: :agent}, payload: payload}), do: quoted(payload_text(payload, :text))
  defp note_text(_event), do: nil

  defp step_reason(%{type: "step.completed", payload: payload}) do
    if payload_text(payload, :outcome) in @ended_outcomes, do: quoted(payload_text(payload, :reason))
  end

  defp step_reason(_event), do: nil

  defp payload_text(payload, key) when is_map(payload), do: Map.get(payload, key) || Map.get(payload, Atom.to_string(key))

  defp quoted(text) when is_binary(text) do
    case text |> PlainWords.scrub() |> String.replace(~r/\s+/u, " ") |> String.trim() do
      "" -> nil
      plain -> if String.length(plain) > @said_max, do: String.slice(plain, 0, @said_max - 1) <> "…", else: plain
    end
  end

  defp quoted(_text), do: nil

  defp said_why(said) do
    [
      said[:note] && "The run's last note said: \"#{said[:note]}\"",
      said[:step] && "It ended its step saying: \"#{said[:step]}\""
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> ""
      lines -> "\n\n" <> Enum.join(lines, ". ") <> "."
    end
  end

  # What the watcher's record reads, as the reason keeps it. No record reads as nothing, so only a
  # head that then reports lifts the hold.
  defp read_at(%{head_sha: head, facts: %{ci: ci}}) when is_binary(head) and is_atom(ci), do: %{head: head, ci: Atom.to_string(ci)}
  defp read_at(_watch), do: %{}

  # The record's CI is of the record's head, so it holds only while that is the head left behind.
  defp left_on(read, nil), do: read
  defp left_on(%{head: left_head} = read, left_head), do: read
  defp left_on(%{head: earlier_head}, left_head), do: %{head: left_head, earlier_head: earlier_head}
  defp left_on(_no_read, left_head), do: %{head: left_head}

  @doc """
  The hold's reason on the ticket's `record`, or nil when it is not held. A reason an older park set
  when its question was refused reads the same; that ticket sits in `Backlog`, which the watcher
  does not read.
  """
  @spec reason(TicketState.t() | map() | nil) :: Pauses.reason() | nil
  def reason(nil), do: nil

  def reason(record) when is_map(record) do
    record |> TicketState.pause_reasons() |> Enum.find(&reason?/1)
  end

  defp reason?(%{kind: :environment, waits_on: %{condition: @signal_reason}}), do: true
  defp reason?(_reason), do: false

  @doc """
  Lifts the ticket's hold, by the rule, when the watcher's new read (`watch`) differs from what it
  read when the hold was set (`reason/1` on the `record` the tick started from): the PR has a new
  head, or its checks reported green or red where they had not. A running check changes nothing:
  the hold stays until it reports. So does a read of the head the park pushed past (`hold/6`), whatever
  its checks say: GitHub can show it for a while after the push (TP-1422). Withdraws the question and
  clears the reason, so the ticket continues in its phase. `:lifted` or `:held`; a record with no hold
  is `:held`.
  """
  @spec settle(Questions.ticket(), TicketState.t() | map() | nil, watch()) :: :lifted | :held
  def settle({:ticket, _repo_key, _issue_id} = ticket, record, watch) when is_map(watch) do
    case reason(record) do
      %{waits_on: waits_on} -> if changed?(waits_on, watch), do: lift(ticket), else: :held
      nil -> :held
    end
  end

  defp changed?(%{earlier_head: head}, %{head_sha: head}), do: false

  defp changed?(waits_on, %{head_sha: head, facts: %{ci: ci}}) when is_binary(head) do
    new_head?(Map.get(waits_on, :head), head) or (ci in [:green, :red] and Map.get(waits_on, :ci) != Atom.to_string(ci))
  end

  defp changed?(_waits_on, _watch), do: false

  defp new_head?(held_on, head), do: is_binary(held_on) and held_on != head

  defp lift(ticket) do
    with %{id: id} <- Questions.held(ticket) do
      Questions.withdraw(ticket, id, "Its pull request changed: it has a new commit, or its checks reported, so another run can make progress.", cause: "hold_cleared")
    end

    _ = Pauses.clear_reasons(ticket, &reason?/1, by: @setter)
    :lifted
  end

  @doc """
  The question a park asks on the ticket `name` (its identifier) in `Backlog`: a `SymphonyElixir.Questions.ask/3`
  request whose options are Unblock ("#{DispatchLoop.option_label(:unblock)}", recommended), Restart
  ("#{DispatchLoop.option_label(:restart)}") and nothing ("#{@leave_parked}").
  """
  @spec question_attrs(String.t(), pos_integer()) :: map()
  def question_attrs(name, turns) when is_binary(name) and is_integer(turns) do
    title = "#{name} is parked: its last #{turns} turns changed nothing"

    %{
      title: title,
      question: "#{title}. Should Symphony run it again where it stopped, start it over from main, or leave it parked?",
      why:
        "The last #{turns} turns on #{name} made no new commit, changed no file and moved it nowhere, so another turn would repeat them. " <>
          "Symphony parked it in #{@park_state} and keeps its work; the park's comment on the ticket says what it committed and pushed.",
      if_unanswered: "#{name} stays parked in #{@park_state} and Symphony starts no run on it.",
      recommendation_reason: "A new run continues from the parked work, with nothing lost.",
      options: [
        %{
          label: DispatchLoop.option_label(:unblock),
          effect: "Symphony moves #{name} back to where it was and starts a new run on its work, with its commits.",
          recommended: true
        },
        %{
          label: DispatchLoop.option_label(:restart),
          effect: "Symphony closes the pull request of #{name}, drops its work and starts again from the main branch.",
          recommended: false
        },
        %{label: @leave_parked, effect: "#{name} stays parked in #{@park_state} until you decide.", recommended: false}
      ]
    }
  end

  @doc """
  Pauses a `ticket` parked in `Backlog` before TP-1175 (named `name`, parked from `from_state` after
  `turns` idle turns) on the park's question (`question_attrs/2`, asked through
  `SymphonyElixir.Questions.ask/3`), which the Inbox lists: `{:asked, question_id}`. One the store
  refuses is logged and pauses the ticket on a reason the Director releases with Unblock instead, as a
  dispatch loop's does: `:reason_set`. The start-up backfill of such a park
  (`SymphonyElixir.IdlePark.Backfill`) calls it.
  """
  @spec ask(Questions.ticket(), String.t(), String.t() | nil, pos_integer()) :: {:asked, String.t()} | :reason_set
  def ask({:ticket, _repo_key, _issue_id} = ticket, name, from_state, turns) when is_binary(name) and is_integer(turns) do
    case Questions.ask(ticket, question_attrs(name, turns)) do
      {:ok, %{id: question_id}} ->
        {:asked, question_id}

      {:error, reason} ->
        Logger.warning("Failed to ask the park's question for #{name}: #{inspect(reason)}")
        text = "#{turns} turns in #{from_state || @resume_state} made no new commit and no state change, so Symphony parked it in #{@park_state}"
        _ = Pauses.set(ticket, %{kind: :environment, waits_on: %{condition: @signal_reason}, text: String.slice(text, 0, 300), releasable: true})
        :reason_set
    end
  end

  @doc """
  The phase a ticket in `phase` goes back to when a person unblocks it: `{:ok, state}` when it is in
  `Backlog` because a park put it there — the newest move signal among its record's `signals`
  (newest first) is the park's — else `:none`.
  """
  @spec parked_from(String.t() | nil, [TicketState.signal()]) :: {:ok, String.t()} | :none
  def parked_from(phase, signals) when is_list(signals) do
    if same_state?(phase, @park_state), do: parked_by_signal(signals), else: :none
  end

  defp parked_by_signal(signals) do
    with %{name: "blocked"} = signal <- Enum.find(signals, &(detail(&1, :to) != nil)),
         @signal_reason <- detail(signal, :reason) do
      {:ok, detail(signal, :from) || @resume_state}
    else
      _other -> :none
    end
  end

  defp detail(%{details: details}, key) when is_map(details), do: Map.get(details, key) || Map.get(details, Atom.to_string(key))
  defp detail(_signal, _key), do: nil

  defp same_state?(left, right) when is_binary(left), do: String.downcase(String.trim(left)) == String.downcase(right)
  defp same_state?(_left, _right), do: false
end
