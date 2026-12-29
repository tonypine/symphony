defmodule SymphonyElixir.Questions do
  @moduledoc """
  A question to a person on a ticket, whoever asks it: a run, a rule, Symphony or a person. This
  module is the only writer of a question.

  A question lives on the ticket's record (`SymphonyElixir.TicketState`, field `questions`) with who
  asked it (`asked_by`), the step it was asked at, its title, question, why it is asked, what waits
  if nobody answers, its options (each with its label, what it does, what it gains, costs and risks,
  whether it is the recommended one and the protected paths it unlocks), why the recommended option
  is the one to pick, the state a confirmation moves the ticket into (`confirm`, or nil), what it
  unblocks (`unblocks`, or nil), whether a request comment shows it in Linear (`request`: nil for a
  question asked before it said, `SymphonyElixir.Pauses.Projector`), the phase it was asked in
  (`asked_in`), its state
  (`:open`, `:answered` or `:withdrawn`), its answer and when it was asked or withdrawn.

  `ask/3` checks the question against the writing standard (`SymphonyElixir.DecisionRequest.check/1`,
  which runs `SymphonyElixir.HumanActions.PlainWords.check/1`), puts it on the record and pauses
  the ticket on it (`SymphonyElixir.Pauses`, a `:question` reason naming its id). An open question
  with the same title and text is not asked twice: `ask/3` returns it. `answer/4` and `withdraw/4`
  end it and clear that reason, and only that one. `reopen/3` takes an answer back (the Director's
  Undo, `SymphonyElixir.DirectorMoves.undo/2`): the question is open again, stamped `reopened_at`
  with the answer kept in `taken_back`, and pauses the ticket on it again.

  Each change records a ledger event (`SymphonyElixir.TicketEvents`): `question.asked`,
  `question.answered`, `question.withdrawn` and `question.reopened`. The question, the change to the ticket's pause
  (`Pauses.set_change/4`, `Pauses.clear_reason_change/4`) and the events of both are written in one
  store transaction that holds the record's lock (`RunStore.update_ticket_question/4`): the ticket
  is paused on a question exactly while it is open, whatever else writes the record at the same
  time.

  Once a change to a question commits, it is announced as a change of the ticket's pause
  (`SymphonyElixirWeb.ObservabilityPubSub.broadcast_ticket_record_changed/3`), so dispatch and the PR
  watcher read it at once, and the ticket's labels and request comments are projected from the
  record (`SymphonyElixir.Pauses.Projector.project_now/2`).

  `answers/2` reads the ticket's answers the way the PR watcher reads them: each answered question
  as a decision entry, then the decisions recorded before questions carried them.

  `ask/3` with `backfilled: true` records a question the backfill from the holds and decisions
  finds (`SymphonyElixir.Pauses.Backfill`): it was asked before, so the writing standard is not
  checked again, and it keeps the `id:` the backfill gives it, an `answer:` when it was answered
  (stored answered, with no pause reason: the answer's `decision.recorded` event records it, and
  `legacy_event:` names that event) and its `question.asked` event carries `source: "backfill"`.
  A question whose id the record already holds is returned and nothing is recorded.

  `withdraw_lapsed/3` withdraws the open questions nobody needs any more once what they belonged to
  ended (`lapsed?/2`'s rule table): a Restart, a move to Backlog, a run that asked ending after the
  ticket moved on, a merge settled, a terminal state. Each keeps its reason in plain words, and the
  projections follow as `linear_withdraw_human_action` makes them: the `## Action withdrawn` reply
  goes under its request.

  `deciding/1` is the question a decision request asked that the ticket waits on (the newest open
  one asked with `request: true`): what the Director's Decide answers.

  A ticket holds one open question about its stage (`stage_question?/1`): a question the Conductor
  asked, or QA's own "could not finish its check", which offers to merge with QA skipped. Before
  either asks, the asker reads `open_stage_question/2` and asks nothing while one is open in the
  same phase. When a person answers a stage question, `answer/4` withdraws every other open stage
  question asked in the same phase (cause `superseded`), with a reason naming the answer that
  replaced it, so a record an older build left with two open never keeps the ticket paused on the
  one nobody answered.

  A question may also be asked on Symphony itself (`:symphony`) or on a repository
  (`{:repository, repo_key}`), a decision with no ticket to carry it (TP-1341): a release build of
  `main` cancelled a third time with no ticket waiting on it (`SymphonyElixir.ReleaseBuild`). It is
  the same entity, asked, answered, withdrawn and reopened the same way, with the same events and
  the same pause binding: it pauses its subject (`SymphonyElixir.Pauses`; a `:question` reason on
  Symphony's pause stops no dispatch, one on a repository's holds that repository) while it is
  open. It is kept next to its subject's pause and its events go to the subject's own stream
  (`RunStore.update_subject_question/2`, `SymphonyElixir.TicketEvents.query_subject/2`); no Linear
  comment or label shows it, and its change is announced as a change of Symphony's state.
  `open_on_subjects/0` lists them for the Inbox, and the Director's Decide answers one by its id
  alone (`SymphonyElixir.DirectorMoves.decide_subject/2`).
  """

  require Logger

  alias SymphonyElixir.{
    Conductor,
    DecisionMove,
    DecisionRequest,
    DispatchLoop,
    Orchestrator,
    Pauses,
    RunStore,
    TicketEvents,
    TicketPlan,
    TicketState,
    Tracker,
    TransitionGuard
  }

  alias SymphonyElixir.Conductor.PlanTrace
  alias SymphonyElixir.HumanActions.Request
  alias SymphonyElixir.Pauses.Projector
  alias SymphonyElixir.RemoteRuns.RunQuestions
  alias SymphonyElixir.TicketEvents.Event
  alias SymphonyElixirWeb.ObservabilityPubSub

  @asker_kinds [:run, :rule, :symphony, :person]
  @states [:open, :answered, :withdrawn]
  @scopes [:run, :ticket, :always]
  @symphony %{kind: :symphony, name: "Symphony"}
  @director %{kind: :person, name: "Director"}
  # What a field of a stored question reads as when the question was stored before it existed.
  @question_defaults %{
    asked_by: %{kind: :symphony, name: "Symphony", run_id: nil},
    step: nil,
    title: nil,
    question: nil,
    why: nil,
    if_unanswered: nil,
    options: [],
    recommendation_reason: nil,
    confirm: nil,
    unblocks: nil,
    request: nil,
    asked_in: nil,
    answer: nil,
    asked_at: nil,
    withdrawn: nil,
    legacy_event: nil,
    reopened_at: nil,
    taken_back: [],
    pause_text: nil
  }
  @option_defaults %{label: "", effect: "", good: [], cost: [], risk: [], recommended?: false, unlocks: []}
  # An answer that names an option by its number: "2" or "option 2".
  @option_number ~r/\A\s*(?:option\s*)?(\d+)\s*\z/i

  @typedoc "A ticket, as `SymphonyElixir.Pauses` names it."
  @type ticket :: {:ticket, String.t(), String.t()}

  @typedoc """
  What a question is asked on, as `SymphonyElixir.Pauses` names it: a ticket, a repository
  (`{:repository, repo_key}`) or Symphony itself (`:symphony`).
  """
  @type subject :: ticket() | {:repository, String.t()} | :symphony

  @typedoc "Who asked a question: a run (with its id), a rule, Symphony or a person, by name."
  @type asker :: %{kind: :run | :rule | :symphony | :person, name: String.t(), run_id: String.t() | nil}

  @typedoc "Who answered or withdrew a question, by kind and name."
  @type actor :: %{kind: :run | :rule | :symphony | :person, name: String.t()}

  @typedoc "An option, with the move picking it makes when it carries one (`SymphonyElixir.DecisionMove`)."
  @type option :: %{
          required(:label) => String.t(),
          required(:effect) => String.t(),
          required(:good) => [String.t()],
          required(:cost) => [String.t()],
          required(:risk) => [String.t()],
          required(:recommended?) => boolean(),
          required(:unlocks) => [String.t()],
          optional(:move) => SymphonyElixir.DecisionMove.t(),
          optional(:waive) => [SymphonyElixir.DecisionMove.waiver()],
          optional(:pause) => true
        }

  @typedoc "An answer: the text as given, the option it picked (by number, nil for free text), who, when and for how long."
  @type answer :: %{
          text: String.t(),
          option: pos_integer() | nil,
          by: actor(),
          at: DateTime.t(),
          scope: :run | :ticket | :always
        }

  @type question :: %{
          id: String.t(),
          asked_by: asker(),
          step: String.t() | nil,
          title: String.t(),
          question: String.t(),
          why: String.t() | nil,
          if_unanswered: String.t() | nil,
          options: [option()],
          recommendation_reason: String.t() | nil,
          confirm: String.t() | nil,
          unblocks: String.t() | nil,
          request: boolean() | nil,
          asked_in: String.t() | nil,
          state: :open | :answered | :withdrawn,
          answer: answer() | nil,
          asked_at: DateTime.t(),
          withdrawn: withdrawal() | nil,
          legacy_event: String.t() | nil,
          reopened_at: DateTime.t() | nil,
          taken_back: [String.t()],
          pause_text: String.t() | nil
        }

  @typedoc """
  `ask/3`'s options: `asked_by:` (`t:asker/0`, default Symphony), `step:` and `confirm:` (strings),
  `request: true` when a `## Decision needed:` comment shows the question in Linear
  (`SymphonyElixir.DecisionRequest.ask/4`), `asked_in:` (the phase it was asked in, which that comment
  names), `at:` (a `DateTime`, default now) and `pause_text:` (the line the ticket's pause reads
  while the question is open, in place of "Waiting for your answer: " and its title); for the
  backfill only, `backfilled: true` with `id:`, `answer:` and `legacy_event:` (see the module doc).
  """
  @type ask_opt ::
          {:asked_by, map()}
          | {:pause_text, String.t() | nil}
          | {:step, String.t() | nil}
          | {:confirm, String.t() | nil}
          | {:request, boolean()}
          | {:asked_in, String.t() | nil}
          | {:at, DateTime.t()}
          | {:backfilled, boolean()}
          | {:id, String.t()}
          | {:answer, answer()}
          | {:legacy_event, String.t() | nil}

  @typedoc """
  `answer/4`'s and `withdraw/4`'s options: `by:` (`t:actor/0`; default the Director for an answer,
  Symphony for a withdrawal), `scope:` (an answer's, default `:ticket`), `cause:` (a withdrawal's,
  `t:cause/0`, which its `question.withdrawn` event records) and `at:` (default now). An answer
  also takes `option:` (the option picked, by its label or number, when the answer is given in
  words with it) and `then_pause:` (the pause reason the answer leaves on the ticket, `t:then_pause/0`).
  """
  @type end_opt ::
          {:by, map()}
          | {:scope, :run | :ticket | :always}
          | {:cause, cause()}
          | {:at, DateTime.t()}
          | {:option, String.t()}
          | {:then_pause, then_pause()}

  @typedoc """
  The pause an answer leaves on its ticket, read from the answered question: a reason
  (`SymphonyElixir.Pauses` reason input), set by whoever answered in the same write that clears the
  question's own reason, or nil for none. So a question whose answer keeps the ticket held never
  frees it to dispatch in between.
  """
  @type then_pause :: (question() -> map() | nil)

  @typedoc """
  Why a question was withdrawn, as its `question.withdrawn` event records it: the ticket moved on
  (Backlog, a merge, a terminal state), it was restarted, the hold it was asked with cleared, the
  one who asked withdrew it as not needed, the run that asked ended (only a question that holds
  nothing, `withdraw_lapsed/3`), the ticket's move to another project answered it
  (`superseded_by_move`, the merge of its records in Symphony 0.0.1.792), or something else
  answered it, such as a blocking ticket that fixed the fault it stopped on (`settled`, `settle/4`).
  """
  @type cause :: String.t()

  @typedoc "Why and when a question was withdrawn, and its `t:cause/0` when one was given."
  @type withdrawal :: %{required(:reason) => String.t(), required(:at) => DateTime.t(), optional(:cause) => cause()}

  @causes ~w(ticket_moved restarted hold_cleared superseded superseded_by_move run_ended settled)
  # The causes `withdraw_lapsed/3` withdraws with.
  @lapse_causes ~w(restarted run_ended ticket_moved)

  @typedoc """
  What ended what a question belonged to (`lapsed?/2`): a Restart, a move to Backlog, a merge
  settled, the ticket entering the terminal state it names, or a run ending (its id, when it started
  and ended, and the phase the ticket is in once it ended, `nil` when the ticket stayed where the
  run started).
  """
  @type lapse :: :restart | :backlog | :merged | {:terminal, String.t()} | {:run_ended, ended_run()}

  @typedoc "A run that ended, as `lapsed?/2` reads it."
  @type ended_run :: %{
          run_id: String.t() | nil,
          started_at: DateTime.t() | nil,
          ended_at: DateTime.t(),
          moved_to: String.t() | nil
        }

  @doc """
  Asks `request` on `ticket`: the map `SymphonyElixir.DecisionRequest.check/1` takes (title,
  question, why, if_unanswered, recommendation_reason and options, each with its label, effect,
  `recommended`, `tradeoffs`, `unlocks` and `waives`, the ids of the open checks of the ticket's
  plan its pick waives as the person's). A request that misses the writing standard is refused
  with the standard's message. Records `question.asked` and pauses the ticket on the question.
  An open question with the same title and text is returned instead, and nothing is recorded,
  unless another run asked it (`asked_by`'s `run_id`): a run's question is its own.
  """
  @spec ask(subject(), map(), [ask_opt()]) :: {:ok, question()} | {:error, term()}
  def ask(subject, request, opts \\ []) do
    backfilled? = Keyword.get(opts, :backfilled) == true

    with {:ok, subject} <- subject(subject),
         :ok <- check(request, backfilled?),
         {:ok, request} <- with_waivers(subject, request),
         {:ok, asked_by} <- asker(Keyword.get(opts, :asked_by, @symphony)),
         {:ok, at} <- at(opts) do
      update(subject, at, &asked(subject, &1, &2, new_question(request, asked_by, opts, at), backfilled?))
    end
  end

  @doc """
  Answers the open question `id` on `ticket` with `answer`: `"2"`, `"option 2"` or the second
  option's label (in any case and spacing) picks the second option; any other text is a free-text
  answer, kept as given. `opts[:option]` names the option picked the same way when `answer` is the
  person's words given with it (the control API's pick with its `text`): the option is the pick,
  and the words are the answer's text. Records `question.answered` and clears the question's pause
  reason; `opts[:then_pause]` puts the reason it returns in its place, in the same write. The answer
  to a remote run's question then goes down its host's command stream
  (`SymphonyElixir.RemoteRuns.RunQuestions.send_answer/1`).
  """
  @spec answer(subject(), String.t(), String.t(), [end_opt()]) :: {:ok, question()} | {:error, term()}
  def answer(subject, id, answer, opts \\ []) do
    with {:ok, subject} <- subject(subject),
         {:ok, text} <- text(answer, :blank_answer),
         {:ok, by} <- actor(Keyword.get(opts, :by, @director)),
         {:ok, scope} <- scope(Keyword.get(opts, :scope, :ticket)),
         {:ok, at} <- at(opts) do
      given = %{text: text, option: nil, by: by, at: at, scope: scope}
      picking = {Keyword.get(opts, :option), Keyword.get(opts, :then_pause)}

      with {:ok, question} <- update(subject, at, &answered(subject, &1, &2, id, given, picking)) do
        waive_picked(subject, question)
        supersede_stage_questions(subject, question)
        send_answer(question)
        go_on_with_plan(subject, question)
        {:ok, question}
      end
    end
  end

  # The run that asked takes the answer, unless the pick paused the ticket or handed its pull request
  # back: Symphony stops that run.
  defp send_answer(question), do: if(not (paused_by_pick?(question) or returned_by_pick?(question)), do: RunQuestions.send_answer(question))

  # The loop of a ticket's plan goes on with its answer at once, also on a ticket that is not
  # dispatched yet (`SymphonyElixir.Conductor.Message.tend/2`): the answer to the loop's own question,
  # or to one Grooming asked.
  defp go_on_with_plan({:ticket, _repo_key, issue_id}, question) do
    if PlanTrace.loop_question?(question) or (Conductor.asked?(question) and not TicketPlan.groomed?(issue_id)),
      do: Orchestrator.conductor_owed(issue_id),
      else: :ok
  end

  defp go_on_with_plan(_subject, _question), do: :ok

  # The checks an option names as waived by its pick (`waives`) are checked against the ticket's
  # plan when the question is asked, and kept on the option as the waivers the pick records.
  defp with_waivers({:ticket, _repo_key, issue_id}, %{options: options} = request) when is_list(options) do
    case DecisionMove.with_waivers(options, issue_id) do
      {:ok, options} -> {:ok, %{request | options: options}}
      {:error, message} -> {:error, {:invalid_question, message}}
    end
  end

  defp with_waivers(_subject, request), do: {:ok, request}

  # A person's pick of an option that waives checks of the plan records each waiver as the person's.
  defp waive_picked({:ticket, repo_key, issue_id}, %{answer: %{by: %{kind: :person}}} = question), do: DecisionMove.waive_picked(repo_key, issue_id, question)
  defp waive_picked(_subject, _question), do: :ok

  @doc """
  Whether `question` is about the stage it was asked in: the Conductor asked it
  (`SymphonyElixir.Conductor.asked?/1`), or one of its options records QA's `skip` verdict as it
  moves the ticket on (QA's own "could not finish its check"). A ticket holds one open such question
  per phase (`open_stage_question/2`).
  """
  @spec stage_question?(map()) :: boolean()
  def stage_question?(question), do: Conductor.asked?(question) or Enum.any?(Map.get(question, :options) || [], &qa_skip?/1)

  defp qa_skip?(%{move: %{verdict: %{kind: "qa", outcome: "skip"}}}), do: true
  defp qa_skip?(_option), do: false

  @doc "The open question about the stage `phase` on `ticket` (`stage_question?/1`), the oldest, or nil."
  @spec open_stage_question(ticket(), String.t() | nil) :: question() | nil
  def open_stage_question(ticket, phase), do: ticket |> open() |> Enum.find(&(stage_question?(&1) and &1.asked_in == phase))

  # The other open questions about the same stage close once one is answered, naming the answer.
  defp supersede_stage_questions({:ticket, _repo_key, _issue_id} = ticket, answered) do
    if stage_question?(answered) do
      reason = "Replaced by your answer to \"#{answered.title}\": #{option_label(answered) || answered.answer.text}"

      for other <- open(ticket), other.id != answered.id, stage_question?(other), other.asked_in == answered.asked_in do
        # Best effort: the answer stands either way, and a question that closed meanwhile needs nothing.
        _closed = withdraw(ticket, other.id, reason, cause: "superseded")
      end
    end

    :ok
  end

  defp supersede_stage_questions(_subject, _question), do: :ok

  @doc """
  Withdraws the open question `id` on `ticket`, which nobody answers now, for `reason`. Records
  `question.withdrawn` with the reason, which history keeps, and `opts[:cause]` (`t:cause/0`) when
  given, and clears the question's pause reason. A remote run waiting on it is told it ended
  (`SymphonyElixir.RemoteRuns.RunQuestions.send_ended/1`) when the withdrawal ends it
  (`ends_run?/1`).
  """
  @spec withdraw(subject(), String.t(), String.t(), [end_opt()]) :: {:ok, question()} | {:error, term()}
  def withdraw(subject, id, reason, opts \\ []) do
    with {:ok, subject} <- subject(subject),
         {:ok, reason} <- text(reason, :blank_reason),
         {:ok, cause} <- cause(Keyword.get(opts, :cause)),
         {:ok, by} <- actor(Keyword.get(opts, :by, @symphony)),
         {:ok, at} <- at(opts) do
      with {:ok, question} <- update(subject, at, &withdrawn(subject, &1, &2, id, {reason, cause}, by, at)) do
        tell_run(question)
        {:ok, question}
      end
    end
  end

  defp tell_run(question), do: if(ends_run?(question), do: RunQuestions.send_ended(question))

  @doc """
  Whether the withdrawal of `question` is what ends the run that waits on it, so the run is told
  (`question.ended`): not when it lapsed with a Restart, a move or its run ending
  (`withdraw_lapsed/3`), where the run is stopped or over and its stop, not the withdrawal, ends it.
  """
  @spec ends_run?(question()) :: boolean()
  def ends_run?(%{withdrawn: %{cause: cause}}), do: cause not in @lapse_causes
  def ends_run?(_question), do: true

  @doc """
  Settles the open question `id` on `ticket` for `reason`: something else answered what it asked,
  such as a blocking ticket that fixed the fault it stopped on (TP-1692), so nobody needs to answer
  it. Withdraws it with the cause `settled` (`withdraw/4`), which clears its pause reason, and makes
  the projections follow as `withdraw_lapsed/3` does. `opts`: `by` (who settled it, default
  Symphony) and `replies` (`withdraw_lapsed/3`'s).
  """
  @spec settle(ticket(), String.t(), String.t(), keyword()) :: {:ok, question()} | {:error, term()}
  def settle({:ticket, _repo_key, _issue_id} = ticket, id, reason, opts \\ []) do
    with {:ok, settled} <- withdraw(ticket, id, reason, cause: "settled", by: Keyword.get(opts, :by, @symphony)) do
      project_withdrawal(ticket, settled, String.trim(reason), opts)
      {:ok, settled}
    end
  end

  @doc """
  Reopens the question `id` on `ticket` that a person answered: the answer is taken back (the
  Director's Undo), the question is open again with `reopened_at` stamped, and the ticket pauses on
  it again. Records `question.reopened`. A question not answered is refused. A remote run that
  waits on it is told its answer was taken back
  (`SymphonyElixir.RemoteRuns.RunQuestions.send_taken_back/1`); a run on this Mac reads it at its
  next turn.
  """
  @spec reopen(subject(), String.t(), [end_opt()]) :: {:ok, question()} | {:error, term()}
  def reopen(subject, id, opts \\ []) do
    with {:ok, subject} <- subject(subject),
         {:ok, by} <- actor(Keyword.get(opts, :by, @director)),
         {:ok, at} <- at(opts),
         {:ok, question} <- update(subject, at, &reopened(subject, &1, &2, id, by, at)) do
      RunQuestions.send_taken_back(question)
      {:ok, question}
    end
  end

  @doc """
  Whether the open `question` lapsed with `lapse`, so nobody needs its answer any more:

    * a Restart ends every question: the run that asked is over and the pull request is closed;
    * a move to Backlog ends the questions a run asked, as it stops the run;
    * a run ending ends the questions it asked (by its id when the question names one, else asked
      while it ran), once the ticket moved to another phase; a question Symphony, a rule or a
      person asked is about the ticket itself, such as a merge confirmation, and outlives any run;
      so does a question a request comment shows (`request: true`, the agent's
      `linear_request_human_action`: a protected-path authorization, a plan's choice): the run
      ended because it asked, and the question holds the ticket until it is answered or ends for
      another reason (TP-1321). So a question a run's step pauses on (`SymphonyElixir.PhaseSteps`)
      outlives the run: the agent's question tool asks it as a request, and a machine step's is
      asked by Symphony; its answer resumes the step, in the run or in the next one;
    * a merge settled and a terminal state end every question.

  A question no longer open lapses with nothing.
  """
  @spec lapsed?(question(), lapse()) :: boolean()
  def lapsed?(question, lapse), do: lapse_reason(question, lapse) != nil

  @doc """
  Withdraws the open questions on `ticket` that lapsed with `lapse` (`lapsed?/2`), each with its
  reason in plain words, and makes the projections follow: the `## Action withdrawn` reply goes
  under its request comment: the pause projector posts it from the Question
  (`SymphonyElixir.Pauses.Projector`), or, while it does not own the comments, this function does
  when the Inbox lists the request. A question Unblock answers (`held/1`: a run's block report, a
  dispatch loop) is decided by Unblock and Restart, so only a merge or a terminal state withdraws it
  here. It and the question a decision request asked (`deciding/1`) hold the ticket, so a run ending
  never withdraws them. Each withdrawal records its `t:cause/0`. Best-effort: a reply that fails is
  logged. Returns the questions withdrawn.

  `opts[:replies]` overrides the tracker the reply is posted with (default
  `SymphonyElixir.Tracker`). The reply goes under the request comment the ticket's record names.
  """
  @spec withdraw_lapsed(ticket(), lapse(), keyword()) :: {:ok, [question()]}
  def withdraw_lapsed(ticket, lapse, opts \\ []) do
    # The decision's question first: `held/1`'s contract narrows `ticket`, and a malformed one still withdraws nothing.
    deciding = with %{id: id} <- deciding(ticket), do: id
    blocked = with %{id: id} <- held(ticket), do: id
    holding = [deciding, blocked]

    withdrawn =
      for question <- open(ticket),
          final?(lapse) or question.id != blocked,
          not (run_ended?(lapse) and question.id in holding),
          reason <- List.wrap(lapse_reason(question, lapse)),
          {:ok, withdrawn} <- [withdraw(ticket, question.id, reason, cause: lapse_cause(lapse))] do
        project_withdrawal(ticket, withdrawn, reason, opts)
        withdrawn
      end

    {:ok, withdrawn}
  end

  defp lapse_reason(%{state: :open} = question, lapse), do: open_lapse_reason(question, lapse)
  defp lapse_reason(_question, _lapse), do: nil

  defp open_lapse_reason(question, :restart) do
    if run_asked?(question),
      do: "The run that asked was restarted.",
      else: "The ticket was restarted from main and its pull request closed."
  end

  defp open_lapse_reason(question, :backlog) do
    if run_asked?(question), do: "The ticket was moved to Backlog, which stopped the run that asked."
  end

  defp open_lapse_reason(_question, :merged), do: "The pull request merged before you answered."

  defp open_lapse_reason(_question, {:terminal, state}) do
    if String.downcase(state) in ["canceled", "cancelled"],
      do: "The ticket was cancelled.",
      else: "The ticket moved to #{state} before you answered."
  end

  defp open_lapse_reason(question, {:run_ended, %{moved_to: to} = run}) when is_binary(to) do
    if run_asked?(question) and question.request != true and asked_in?(question, run), do: "The run that asked ended and the ticket moved on to #{to}."
  end

  defp open_lapse_reason(_question, {:run_ended, _run}), do: nil

  defp run_asked?(question), do: question.asked_by.kind == :run

  # The run that asked: the one the question names, else the one running when it was asked.
  defp asked_in?(question, run) do
    case Map.get(question.asked_by, :run_id) do
      id when is_binary(id) -> id == run.run_id
      nil -> during?(question.asked_at, run)
    end
  end

  defp during?(at, %{started_at: %DateTime{} = started, ended_at: ended}),
    do: DateTime.compare(at, started) != :lt and DateTime.compare(at, ended) != :gt

  defp during?(_at, _run), do: false

  defp final?(lapse), do: lapse == :merged or match?({:terminal, _state}, lapse)

  defp run_ended?(lapse), do: match?({:run_ended, _run}, lapse)

  defp lapse_cause(:restart), do: "restarted"
  defp lapse_cause({:run_ended, _run}), do: "run_ended"
  defp lapse_cause(_moved), do: "ticket_moved"

  defp project_withdrawal({:ticket, _repo_key, issue_id}, question, reason, opts) do
    # The pause projector posts the reply from the withdrawn Question when it owns the comments.
    if not Projector.owns?(), do: reply_withdrawn(issue_id, request_comment_id(issue_id, question.id), reason, opts)
  end

  defp reply_withdrawn(_issue_id, nil, _reason, _opts), do: :ok

  defp reply_withdrawn(issue_id, comment_id, reason, opts) do
    with {:error, error} <- Keyword.get(opts, :replies, Tracker).create_reply(issue_id, comment_id, Request.render_withdrawal(reason)) do
      Logger.warning("Withdrew a question on issue_id=#{issue_id}; Linear refused its withdrawal reply: #{inspect(error)}")
    end
  end

  # The request comment the pause projector wrote or found for the question, as the ticket's record
  # keeps it: no Linear read.
  defp request_comment_id(issue_id, question_id) do
    case RunStore.get_ticket_state(issue_id) do
      %{projected: %{comments: %{^question_id => %{comment: comment_id}}}} -> comment_id
      _none -> nil
    end
  end

  @doc """
  The answers on a ticket's record as the PR watcher reads them: the legacy `decisions` in their
  order, each one an answered question in `questions` also gives (the same title and answer: a
  Decide records both) read as that question's entry, then the answered questions no decision
  records yet, in the order they were asked. An answered question reads as a decision entry: its
  title, question and answer text, keyed by its id. So an answer reads as soon as it is given, and
  once only. An answered question's entry also carries `option`, the label of the option the
  answer picked (nil for free text), so a reader acts on the pick, never on the words given with it
  (`SymphonyElixir.MergeConfirmation.picked_answer/2`). A decision recording an answer the
  Director took back (`reopen/3`) reads as nothing: the Decisions entry stays, but the answer no
  longer counts.
  """
  @spec answers([map()], [question()]) :: [map()]
  def answers(decisions, questions) when is_list(decisions) and is_list(questions) do
    answered =
      for %{state: :answered, answer: %{text: text}} = question <- questions do
        %{
          key: question.id,
          date: DateTime.to_date(question.answer.at),
          title: question.title,
          question: question.question,
          answer: text,
          option: option_label(question)
        }
      end

    taken_back = for question <- questions, text <- taken_back(question), do: %{title: question.title, answer: text}

    {read, {unrecorded, _taken_back}} = Enum.flat_map_reduce(decisions, {answered, taken_back}, &recorded_answer/2)
    read ++ unrecorded
  end

  defp recorded_answer(decision, {answered, taken_back}) do
    matching = &Enum.find_index(&1, fn entry -> same_answer?(entry, decision) end)

    case {matching.(answered), matching.(taken_back)} do
      {nil, nil} -> {[decision], {answered, taken_back}}
      {nil, index} -> {[], {answered, List.delete_at(taken_back, index)}}
      {index, _taken_back} -> {[Enum.at(answered, index)], {List.delete_at(answered, index), taken_back}}
    end
  end

  @doc """
  The label of the option an answered question's answer picked, kept beside the person's own words
  (`answer/4`'s `option:`, or an answer that names it); nil for a free-text answer or an open question.
  """
  @spec option_label(map()) :: String.t() | nil
  def option_label(%{answer: %{option: number}, options: options}) when is_integer(number) and is_list(options) do
    case Enum.at(options, number - 1) do
      %{label: label} when is_binary(label) and label != "" -> label
      _none -> nil
    end
  end

  def option_label(_question), do: nil

  # The answers taken back from a question, oldest first; none on a question stored before Undo.
  defp taken_back(question), do: Map.get(question, :taken_back, [])

  # A recorded decision keeps an answer on one line, cut to its length.
  defp same_answer?(entry, decision) do
    recorded = title_key(Map.get(decision, :answer))
    title_key(entry.title) == title_key(Map.get(decision, :title)) and recorded != "" and String.starts_with?(title_key(entry.answer), recorded)
  end

  @doc "The questions on `subject` still waiting for an answer, in the order they were asked."
  @spec open(subject()) :: [question()]
  def open(subject), do: subject |> questions() |> Enum.filter(&(&1.state == :open))

  @doc "The questions on `subject` a person answered, in the order they were asked."
  @spec answered(subject()) :: [question()]
  def answered(subject), do: subject |> questions() |> Enum.filter(&(&1.state == :answered))

  @doc "The questions on `subject` withdrawn before anyone answered them, in the order they were asked."
  @spec withdrawn(subject()) :: [question()]
  def withdrawn(subject), do: subject |> questions() |> Enum.filter(&(&1.state == :withdrawn))

  @doc """
  The open questions on a subject that is not a ticket (Symphony itself, then each repository by
  its key), each with its subject, in the order they were asked: the Inbox's rows with no ticket.
  """
  @spec open_on_subjects() :: [{:symphony | {:repository, String.t()}, question()}]
  def open_on_subjects do
    subjects = with {:error, _reason} <- RunStore.list_subject_questions(), do: []
    for {subject, questions} <- subjects, %{state: :open} = question <- normalize(questions), do: {subject, question}
  end

  @doc "The subject that is not a ticket whose open question is `id`, with that question; nil when none is."
  @spec find_open_on_subjects(String.t()) :: {:symphony | {:repository, String.t()}, question()} | nil
  def find_open_on_subjects(id) when is_binary(id), do: Enum.find(open_on_subjects(), fn {_subject, question} -> question.id == id end)

  @doc """
  The open question on `ticket` that the Director's Unblock answers: one Symphony asked when it
  paused the ticket on a dispatch loop (`SymphonyElixir.DispatchLoop`), an idle
  run's park (`SymphonyElixir.IdlePark`), a run that spent its token budget
  (`SymphonyElixir.TokenBudget`), or a
  run's block report asked (`SymphonyElixir.TransitionGuard.block_report_question/1`), known by its
  Unblock option. The newest when there are several; nil when there is none.
  """
  @spec held(ticket()) :: question() | nil
  def held(ticket), do: ticket |> open() |> Enum.filter(&held_question?/1) |> List.last()

  @doc """
  Whether the Director's Unblock answers `question`, known by its Unblock option. A question a
  step asked (`step`, `SymphonyElixir.PhaseSteps`) never is, whatever its options are called: its
  answer resumes that step (TP-1569), so the End-to-end tests step's "Run it again" is not a dispatch
  loop's.
  """
  @spec held_question?(question()) :: boolean()
  def held_question?(%{step: step}) when is_binary(step), do: false

  def held_question?(question) do
    labels = [TransitionGuard.unblock_option() | DispatchLoop.unblock_labels()]
    Enum.any?(question.options, &(&1.label in labels))
  end

  @doc """
  The open question on `ticket` a decision request asked (`SymphonyElixir.DecisionRequest.ask/4`,
  `request: true`) that the Director's Decide answers: the newest when there are several, nil when
  there is none. A question Unblock answers (`held/1`) is never one.
  """
  @spec deciding(ticket()) :: question() | nil
  def deciding(ticket), do: ticket |> open() |> Enum.filter(&(&1.request == true)) |> List.last()

  @doc "The question `id` on `subject`, whatever its state, or nil."
  @spec find(subject(), String.t()) :: question() | nil
  def find(subject, id), do: subject |> questions() |> Enum.find(&(&1.id == id))

  @doc "The open question on `ticket` with `request`'s title and question, as `ask/3` would return it, or nil."
  @spec open_asking(ticket(), map()) :: question() | nil
  def open_asking(ticket, request) when is_map(request) do
    key = {line(Map.get(request, :title)), line(Map.get(request, :question))}
    ticket |> open() |> Enum.find(&({&1.title, &1.question} == key))
  end

  @doc "The answered questions on `ticket` with `request`'s title and question, oldest first."
  @spec answered_asking(ticket(), map()) :: [question()]
  def answered_asking(ticket, request) when is_map(request) do
    key = {line(Map.get(request, :title)), line(Map.get(request, :question))}
    ticket |> answered() |> Enum.filter(&({&1.title, &1.question} == key))
  end

  @doc "Whether `ticket` has an open question with `request`'s title and question, as `ask/3` would return."
  @spec same_open?(ticket(), map()) :: boolean()
  def same_open?(ticket, request) when is_map(request), do: open_asking(ticket, request) != nil

  @doc """
  The questions as stored or given: each a map with a string `id` and a known `state`, once by id;
  anything else is dropped. Every field a question stored before it existed lacks reads as its
  default (`unblocks`, `request`, `asked_in` and `reopened_at` nil, `taken_back` empty; on each
  option, no trade-offs, not recommended and nothing unlocked), so a reader of the record never
  meets a missing key: a question the backfill wrote from an old decision comment carries only
  what that comment had.
  """
  @spec normalize(term()) :: [question()]
  def normalize(questions) when is_list(questions) do
    for(%{id: id, state: state} = question <- questions, is_binary(id) and state in @states, do: question)
    |> Enum.uniq_by(& &1.id)
    |> Enum.map(&with_defaults/1)
  end

  def normalize(_questions), do: []

  defp with_defaults(question) do
    question = Map.merge(@question_defaults, question)
    %{question | options: question.options |> List.wrap() |> Enum.filter(&is_map/1) |> Enum.map(&Map.merge(@option_defaults, &1)), taken_back: List.wrap(question.taken_back)}
  end

  # The changes, from the questions and the pause the store read under its lock: pure, as the store
  # may run them more than once.
  defp asked(ticket, questions, pause, question, backfilled?) do
    case Enum.find(questions, &same?(&1, question)) do
      nil ->
        at = question.asked_at
        event = {"question.asked", asked_payload(question, backfilled?), [at: at, idempotency: asked_key(question, backfilled?)]}
        pause_opts = [set_by: Map.take(question.asked_by, [:kind, :name]), at: at, backfilled: backfilled?]
        write(ticket, question, event, paused(ticket, pause, question, pause_opts))

      asked ->
        {:ok, asked}
    end
  end

  # The question already asked: the one with its id, or an open one with its title and text, unless
  # another run asked it (a question a run asks is that run's: its answer goes to that run only).
  defp same?(asked, question) do
    asked.id == question.id or
      (asked.state == :open and question.state == :open and {asked.title, asked.question} == {question.title, question.question} and
         not other_runs?(asked.asked_by, question.asked_by))
  end

  defp other_runs?(%{run_id: one}, %{run_id: other}) when is_binary(one) and is_binary(other), do: one != other
  defp other_runs?(_one, _other), do: false

  # An open question pauses the ticket on it; a backfilled answered one leaves the pause as it is.
  defp paused(ticket, pause, %{state: :open} = question, opts), do: Pauses.set_change(ticket, pause, reason(question), opts)
  defp paused(_ticket, pause, _answered, _opts), do: {:ok, pause, []}

  defp asked_key(question, true), do: "backfill:question.asked:#{question.id}"
  defp asked_key(_question, false), do: nil

  defp answered(ticket, questions, pause, id, given, {option, then_pause}) do
    with {:ok, question} <- open_question(questions, id) do
      number = (is_binary(option) && pick(question.options, option)) || pick(question.options, given.text)
      question = %{question | state: :answered, answer: %{given | option: number}}

      payload = %{
        question_id: id,
        title: question.title,
        answer: given.text,
        option: number && Enum.at(question.options, number - 1).label,
        option_number: number,
        scope: given.scope,
        by: given.by
      }

      event = {"question.answered", payload, [at: given.at, idempotency: answered_key(question)]}
      write(ticket, question, event, ticket |> unpaused(pause, id, given.by, given.at) |> then_paused(ticket, question, then_pause, given))
    end
  end

  # The reason the answer leaves, added to the pause the answer cleared its own reason from.
  defp then_paused({:ok, pause, events}, ticket, question, then_pause, given) when is_function(then_pause, 1) do
    case then_pause.(question) do
      nil ->
        {:ok, pause, events}

      reason ->
        with {:ok, pause, added} <- Pauses.set_change(ticket, pause, reason, set_by: given.by, at: given.at),
             do: {:ok, pause, events ++ added}
    end
  end

  defp then_paused(change, _ticket, _question, _then_pause, _given), do: change

  defp withdrawn(ticket, questions, pause, id, {reason, cause}, by, at) do
    with {:ok, question} <- open_question(questions, id) do
      question = %{question | state: :withdrawn, withdrawn: put_present(%{reason: reason, at: at}, :cause, cause)}
      payload = %{question_id: id, title: question.title, reason: reason, by: by} |> put_present(:cause, cause)
      write(ticket, question, {"question.withdrawn", payload, [at: at]}, unpaused(ticket, pause, id, by, at))
    end
  end

  defp reopened(ticket, questions, pause, id, by, at) do
    case Enum.find(questions, &(&1.id == id)) do
      %{state: :answered} = question ->
        taken_back = taken_back(question) ++ [question.answer.text]
        question = question |> Map.merge(%{state: :open, answer: nil, reopened_at: at, taken_back: taken_back})
        payload = %{question_id: id, title: question.title, by: by}
        event = {"question.reopened", payload, [at: at, idempotency: "question.reopened:#{id}:#{stamp(at)}"]}
        write(ticket, question, event, Pauses.set_change(ticket, pause, reason(question), set_by: by, at: at))

      nil ->
        {:error, :question_not_found}

      %{state: state} ->
        {:error, {:question_not_answered, state}}
    end
  end

  # An answer after a reopen is a new answer: its event's key names the reopen, so the ledger keeps both.
  defp answered_key(%{reopened_at: %DateTime{} = at, id: id}), do: "question.answered:#{id}:#{stamp(at)}"
  defp answered_key(_question), do: nil

  defp stamp(at), do: DateTime.to_unix(at, :microsecond)

  # The question with its event, and the pause as its change leaves it with that change's events,
  # for the store to write in one transaction.
  defp write(subject, question, {type, payload, event_opts}, pause_change) do
    with {:ok, event} <- build_event(subject, type, payload, event_opts),
         {:ok, pause, pause_events} <- pause_change,
         do: {:write, question, pause, [event | pause_events], question}
  end

  defp build_event({:ticket, repo_key, issue_id}, type, payload, opts), do: TicketEvents.build(repo_key, issue_id, type, payload, opts)
  defp build_event(subject, type, payload, opts), do: TicketEvents.build_subject(subject, type, payload, opts)

  defp unpaused(ticket, pause, id, by, at), do: Pauses.clear_reason_change(ticket, pause, waits_on(id), by: by, at: at)

  defp open_question(questions, id) do
    case Enum.find(questions, &(&1.id == id)) do
      nil -> {:error, :question_not_found}
      %{state: :open} = question -> {:ok, question}
      %{state: state} -> {:error, {:question_not_open, state}}
    end
  end

  # The option an answer names by its number or its label, counted from one; nil for free text.
  defp pick(options, text) do
    case Regex.run(@option_number, text, capture: :all_but_first) do
      [number] -> option_number(String.to_integer(number), length(options))
      nil -> label_number(options, fold(text))
    end
  end

  defp option_number(number, count) when number in 1..count//1, do: number
  defp option_number(_number, _count), do: nil

  defp label_number(options, folded) do
    case Enum.find_index(options, &(fold(&1.label) == folded)) do
      nil -> nil
      index -> index + 1
    end
  end

  defp fold(text), do: text |> line() |> String.downcase()

  defp title_key(title), do: String.downcase(line(title) || "")

  defp update({:ticket, repo_key, issue_id}, at, fun) do
    with {:ok, question, events} <- RunStore.update_ticket_question(repo_key, issue_id, at, fun) do
      Enum.each(events, &TicketEvents.notify/1)
      # A question changes the ticket's pause with it: dispatch and the PR watcher read it at once.
      if events != [], do: ObservabilityPubSub.broadcast_ticket_record_changed(repo_key, issue_id, [:pause])
      if events != [], do: Projector.project_now({:ticket, repo_key, issue_id})
      {:ok, question}
    end
  end

  # A subject that is not a ticket has no Linear projection and no ticket page: its change is
  # announced as a change of Symphony's state, which the Inbox and the state payload read.
  defp update(subject, _at, fun) do
    with {:ok, question, events} <- RunStore.update_subject_question(subject, fun) do
      if events != [], do: ObservabilityPubSub.broadcast_update()
      {:ok, question}
    end
  end

  # The pause's line: the asker's own (`pause_text:`), else the question's title.
  defp reason(%{pause_text: text} = question) when is_binary(text), do: Map.put(waits_on(question.id), :text, String.slice(text, 0, 300))
  defp reason(question), do: Map.put(waits_on(question.id), :text, "Waiting for your answer: #{question.title}")

  defp waits_on(id), do: %{kind: :question, waits_on: %{question_id: id}}

  defp questions(subject) do
    case subject(subject) do
      {:ok, {:ticket, _repo_key, issue_id}} -> ticket_questions(issue_id)
      {:ok, subject} -> subject_questions(subject)
      {:error, _invalid} -> []
    end
  end

  defp ticket_questions(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      record when is_map(record) -> TicketState.normalize(record).questions
      _none -> []
    end
  end

  defp subject_questions(subject), do: normalize(with({:error, _reason} <- RunStore.get_subject_questions(subject), do: []))

  defp new_question(request, asked_by, opts, at) do
    %{
      id: Event.ulid(at),
      asked_by: asked_by,
      step: line(Keyword.get(opts, :step)),
      title: line(request.title),
      question: line(request.question),
      why: String.trim(request.why),
      if_unanswered: String.trim(request.if_unanswered),
      options: Enum.map(request.options, &option/1),
      recommendation_reason: String.trim(request.recommendation_reason),
      confirm: line(Keyword.get(opts, :confirm)),
      unblocks: line(Map.get(request, :unblocks)),
      request: Keyword.get(opts, :request) == true,
      asked_in: line(Keyword.get(opts, :asked_in)),
      state: :open,
      answer: nil,
      asked_at: at,
      withdrawn: nil,
      legacy_event: nil,
      reopened_at: nil,
      taken_back: [],
      pause_text: line(Keyword.get(opts, :pause_text))
    }
    |> backfilled(opts, Keyword.get(opts, :backfilled) == true)
  end

  # A backfilled question keeps the id, the answer and the legacy event the backfill gives it.
  defp backfilled(question, opts, true) do
    # A request comment shows it when its comment was projected, as before questions carried it.
    question = %{question | id: Keyword.get(opts, :id) || question.id, legacy_event: Keyword.get(opts, :legacy_event), request: nil}

    case Keyword.get(opts, :answer) do
      %{} = answer -> %{question | state: :answered, answer: answer}
      _open -> question
    end
  end

  defp backfilled(question, _opts, false), do: question

  defp option(option) do
    tradeoffs = Map.get(option, :tradeoffs) || []

    %{
      label: line(option.label),
      effect: String.trim(option.effect),
      good: tradeoffs(tradeoffs, "good"),
      cost: tradeoffs(tradeoffs, "cost"),
      risk: tradeoffs(tradeoffs, "risk"),
      recommended?: Map.get(option, :recommended) == true,
      unlocks: Map.get(option, :unlocks) || []
    }
    |> put_present(:move, Map.get(option, :move))
    |> put_present(:waive, Map.get(option, :waive))
    |> put_present(:pause, if(Map.get(option, :pause) == true, do: true))
  end

  @doc """
  Whether `question`'s answer picked an option that pauses the ticket (`pause`): Symphony stops the
  run that asked, as the Director's Stop does, and the run is not handed the answer, nor a later
  run of the ticket resumed with it.
  """
  @spec paused_by_pick?(question()) :: boolean()
  def paused_by_pick?(%{state: :answered, answer: %{option: number}, options: options}) when is_integer(number) and is_list(options),
    do: match?(%{pause: true}, Enum.at(options, number - 1))

  def paused_by_pick?(_question), do: false

  @doc """
  Whether `question`'s answer picked an option that sends the ticket's pull request back to Code Review as it is
  (`SymphonyElixir.DecisionMove.back_to_review/4`): the run that asked has nothing left to do, so Symphony stops it
  and it is not handed the answer.
  """
  @spec returned_by_pick?(question()) :: boolean()
  def returned_by_pick?(%{state: :answered, answer: %{option: number}, options: options}) when is_integer(number) and is_list(options),
    do: match?(%{move: %{handoff: _handoff}}, Enum.at(options, number - 1))

  def returned_by_pick?(_question), do: false

  defp tradeoffs(tradeoffs, kind), do: for(%{kind: ^kind, text: text} <- tradeoffs, do: String.trim(text))

  defp asked_payload(question, backfilled?) do
    payload =
      question
      |> Map.take([:title, :question, :why, :if_unanswered, :options, :recommendation_reason, :confirm, :step, :asked_by])
      |> Map.put(:question_id, question.id)
      # A backfilled question may lack the fields the standard asks for; the ledger takes no blank.
      |> Map.reject(fn {_field, value} -> value == "" end)

    if backfilled?, do: Map.put(payload, :source, :backfill), else: payload
  end

  # A backfilled question was asked before: the standard is not checked again.
  defp check(request, true) when is_map(request), do: :ok
  defp check(request, _backfilled?), do: check(request)

  defp check(request) when is_map(request) do
    case DecisionRequest.check(request) do
      :ok -> :ok
      {:error, message} -> {:error, {:invalid_question, message}}
    end
  end

  defp check(request), do: {:error, {:invalid_question, request}}

  defp asker(asker) do
    with {:ok, actor} <- actor(asker),
         run_id when is_nil(run_id) or is_binary(run_id) <- Map.get(asker, :run_id) do
      {:ok, Map.put(actor, :run_id, run_id)}
    else
      _invalid -> {:error, {:invalid_option, :asked_by}}
    end
  end

  defp actor(%{kind: kind, name: name} = actor) when kind in @asker_kinds do
    case line(name) do
      nil -> {:error, {:invalid_actor, actor}}
      name -> {:ok, %{kind: kind, name: name}}
    end
  end

  defp actor(actor), do: {:error, {:invalid_actor, actor}}

  defp scope(scope) when scope in @scopes, do: {:ok, scope}
  defp scope(scope), do: {:error, {:invalid_option, {:scope, scope}}}

  defp cause(cause) when is_nil(cause) or cause in @causes, do: {:ok, cause}
  defp cause(cause), do: {:error, {:invalid_option, {:cause, cause}}}

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp at(opts) do
    case Keyword.get_lazy(opts, :at, &DateTime.utc_now/0) do
      %DateTime{} = at -> {:ok, at}
      _at -> {:error, {:invalid_option, :at}}
    end
  end

  defp subject({:ticket, repo_key, issue_id} = ticket) when is_binary(repo_key) and is_binary(issue_id) do
    if line(repo_key) && line(issue_id), do: {:ok, ticket}, else: {:error, {:invalid_subject, ticket}}
  end

  defp subject({:repository, repo_key} = repository) when is_binary(repo_key) do
    if line(repo_key), do: {:ok, repository}, else: {:error, {:invalid_subject, repository}}
  end

  defp subject(:symphony), do: {:ok, :symphony}
  defp subject(subject), do: {:error, {:invalid_subject, subject}}

  defp text(value, error) when is_binary(value) do
    if String.trim(value) == "", do: {:error, error}, else: {:ok, value}
  end

  defp text(_value, error), do: {:error, error}

  # One line: whitespace runs collapse to one space; blank is nil.
  defp line(value) when is_binary(value) do
    case value |> String.split() |> Enum.join(" ") do
      "" -> nil
      line -> line
    end
  end

  defp line(_value), do: nil
end
