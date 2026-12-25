defmodule SymphonyElixir.Conductor.PlanTrace do
  @moduledoc """
  The loop a ticket's first plan goes through before it is written: Grooming writes a draft, a fresh
  reviewer traces it from end to end, and Grooming drafts again until a trace leaves no major gap
  (`SymphonyElixir.TraceRecord`). Then Symphony publishes the draft as the ticket's plan. Traces that
  do not converge close the loop: Grooming drafts once more with the newest trace's gaps, and that
  closing draft is published with no trace of its own, since Code Review traces the change again. The
  Director is asked only when one of those gaps needs them (`needs_director`).

  This module decides the loop and does nothing: `next_step/2` names the next step from the ticket's
  record alone, so a restart goes on where it stopped. `SymphonyElixir.Conductor` carries the
  step out, one per dispatch. The record is the ticket's events (`plan.drafted`, `plan.traced`,
  `plan.trace_read`, `plan.publish_refused`, and the notes `SymphonyElixir.Conductor.Grooming.failed/3` counts failed
  steps with) and its questions, read from `SymphonyElixir.Questions` because an answer may be
  taken back. The first that holds:

  1. The loop's question is open: `:wait`.
  2. Two steps failed since the last answer or the last step that worked (the first draft a limit cut does not
     count: the next one is shorter, `Grooming.cut_drafts/1`), or two drafts were
     refused publishing since the last answer: `{:ask, :failing}`.
  3. There is no draft, or what the draft rests on changed: an ask, a message, an answer in the
     Director's own words or, on a red main's fix ticket, another run of its workflow
     (`SymphonyElixir.MainWorkflows.RunNote`) came after the turn that wrote the newest draft began (one older than a
     "Go on with this plan" no longer counts), or the newest draft was refused: `:draft`.
  4. The Director said to go on with the newest draft: `:publish`.
  5. The newest draft is the closing one: `:publish`. It has no trace, and the traces before it did
     not converge (`converging?/1`) and left major gaps open, none of which needs the Director.
  6. The newest draft has no trace, or the Director asked for another: `:trace`. One that was read
     (`plan.trace_read`) and whose turn ended before it marked the earlier gaps is not made again: `:mark`.
  7. Its newest trace left no major gap open: `:publish`.
  8. The traces do not converge and an open major gap needs the Director: `{:ask, :not_converging}`.
  9. Otherwise: `:draft`.

  The traces that count are the ones since the plan was last given something new to rest on: an answer
  to the loop, an ask, a message or another run of the red workflow.
  """

  alias SymphonyElixir.Conductor.Grooming
  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.MainWorkflows.RunNote
  alias SymphonyElixir.{Questions, TicketPlan, TraceRecord}
  alias SymphonyElixir.TicketEvents.Event

  @go_on "Go on with this plan"
  @trace_again "Trace again"
  @try_again "Try again"
  @asker_prefix "plan-trace-"
  @gaps_title "The plan still has gaps"
  @max_failed 2
  @max_traces 5
  @listed_gaps 6

  @type step :: :wait | :draft | :trace | :mark | :publish | {:ask, :failing | :not_converging}

  @typedoc "The ticket's questions, whatever their state (`SymphonyElixir.Questions`)."
  @type questions :: [map()]

  @doc "The loop's next step for the ticket with these `events` (oldest first) and `questions` (see the moduledoc)."
  @spec next_step([Event.t()], questions()) :: step()
  def next_step(events, questions) do
    loop = read(events, questions)

    cond do
      loop.asking? -> :wait
      failing?(loop) -> {:ask, :failing}
      outdated?(loop) -> :draft
      told?(loop, :go_on, loop.draft) -> :publish
      true -> after_draft(loop)
    end
  end

  # The draft stands: what its trace says of it.
  defp after_draft(loop) do
    cond do
      closing?(loop) -> :publish
      is_nil(loop.trace) or told?(loop, :trace_again, loop.trace) -> trace_or_mark(loop)
      loop.majors == [] -> :publish
      not converging?(loop.counts) and Enum.any?(loop.majors, &needs_director?/1) -> {:ask, :not_converging}
      true -> :draft
    end
  end

  # A trace that was read is only marked, unless the Director asked for another since.
  defp trace_or_mark(%{unmarked: nil}), do: :trace
  defp trace_or_mark(%{unmarked: read} = loop), do: if(told?(loop, :trace_again, read), do: :trace, else: :mark)

  # The newest draft answers traces that did not converge, and nothing they left open is the Director's.
  defp closing?(loop) do
    is_nil(loop.trace) and loop.majors != [] and not converging?(loop.counts) and not Enum.any?(loop.majors, &needs_director?/1)
  end

  # An earlier gap holds the field only when it is true.
  defp needs_director?(gap), do: get(gap, :needs_director) == true

  @doc "Whether the newest draft is the one that closes the loop with no trace of its own (see the moduledoc)."
  @spec closing_draft?([Event.t()], questions()) :: boolean()
  def closing_draft?(events, questions), do: events |> read(questions) |> closing?()

  # What the steps are decided from: the newest draft, the newest trace of it, the open majors of the newest trace of
  # any draft, the counts of the traces since the plan last got something new to rest on, and what the
  # Director answered the loop.
  defp read(events, questions) do
    drafts = of_type(events, "plan.drafted")
    traces = of_type(events, "plan.traced")
    draft = List.last(drafts)
    answers = for %{state: :answered} = question <- questions, loop_question?(question), do: answer(question)
    answered_at = answers |> Enum.map(& &1.at) |> newest()
    runs = Enum.filter(events, &RunNote.note?/1)
    asked = for(%Event{type: type} = event <- events, type in ["ask.recorded", "message.sent"], do: event) ++ runs

    %{
      asking?: Enum.any?(questions, &(&1.state == :open and loop_question?(&1))),
      draft: draft,
      trace: draft && Enum.find(Enum.reverse(traces), &(field(&1, :draft_id) == draft.id)),
      unmarked: unmarked_trace(events),
      majors: open_majors(events),
      # Traces of a plan for what was asked and known before say nothing of the next.
      counts: traces |> since(newest(List.wrap(answered_at) ++ Enum.map(asked, & &1.at))) |> Enum.map(&major_count/1),
      answers: answers,
      refusals: of_type(events, "plan.publish_refused"),
      failed: failed(events, questions, drafts ++ traces ++ of_type(events, "plan.trace_read")),
      refused: events |> of_type("plan.publish_refused") |> since(answered_at) |> length(),
      asked: asked
    }
  end

  # The steps that failed since the last answer on the ticket or the last step that worked.
  defp failed(events, questions, worked) do
    answered = for %{state: :answered, answer: %{at: at}} <- questions, do: at
    failed = since(events, newest(answered ++ Enum.map(worked, & &1.at)))
    # The first draft a limit cut is asked for again as a shorter one, so it says nothing of whether that one works.
    first_cut = events |> Grooming.cut_drafts() |> List.first()
    max(Grooming.tries(failed) - if(first_cut in failed, do: 1, else: 0), 0)
  end

  defp failing?(loop), do: loop.failed >= @max_failed or loop.refused >= @max_failed

  defp outdated?(%{draft: nil}), do: true

  defp outdated?(%{draft: draft} = loop) do
    gone_on = for %{said: :go_on, at: at} <- loop.answers, do: at
    from = newest([began_at(draft) | gone_on])
    own_words = for %{said: :own_words} = answer <- loop.answers, do: answer

    since(loop.asked ++ own_words, from) != [] or since(loop.refusals, draft.at) != []
  end

  # The Director picked that answer after `event`.
  defp told?(loop, said, event), do: loop.answers |> Enum.filter(&(&1.said == said)) |> since(event.at) != []

  @doc """
  Whether traces that left `counts` open majors each, oldest first, still get anywhere: fewer than
  #{@max_traces} of them, and not two in a row that each left 2 or more and no fewer than the one before.
  """
  @spec converging?([non_neg_integer()]) :: boolean()
  def converging?(counts) do
    stuck? = match?([c, b, a | _older] when b >= a and c >= b and b >= 2 and c >= 2, Enum.reverse(counts))
    length(counts) < @max_traces and not stuck?
  end

  @doc "The newest draft's event, nil before the first."
  @spec draft([Event.t()]) :: Event.t() | nil
  def draft(events), do: events |> of_type("plan.drafted") |> List.last()

  @doc "The newest trace's event, whichever draft it traced; nil before the first."
  @spec trace([Event.t()]) :: Event.t() | nil
  def trace(events), do: events |> of_type("plan.traced") |> List.last()

  @doc "The newest draft's trace as it was read (`plan.trace_read`), while the earlier gaps are not marked yet; nil otherwise."
  @spec unmarked_trace([Event.t()]) :: Event.t() | nil
  def unmarked_trace(events) do
    newest = events |> Enum.filter(&(&1.type in ["plan.drafted", "plan.trace_read", "plan.traced"])) |> List.last()
    if match?(%Event{type: "plan.trace_read"}, newest), do: newest
  end

  @doc """
  The major gaps the newest trace left open, and those of a trace that was read after it and whose draft was
  changed before its earlier gaps were marked: the next trace marks both.
  """
  @spec open_majors([Event.t()]) :: [map()]
  def open_majors(events) do
    pending = unmarked_trace(events)
    since = events |> Enum.reverse() |> Enum.take_while(&(&1.type != "plan.traced"))
    unmarked = for %Event{type: "plan.trace_read"} = read <- Enum.reverse(since), read != pending, gap <- TraceRecord.majors(read.payload), do: gap

    case trace(events) do
      nil -> unmarked
      %Event{payload: payload} -> TraceRecord.open_majors(payload) ++ unmarked
    end
  end

  @doc "The major gaps the next draft answers: `open_majors/1` and what a trace of the newest draft found that is not marked yet."
  @spec found_majors([Event.t()]) :: [map()]
  def found_majors(events) do
    found = if read = unmarked_trace(events), do: TraceRecord.majors(read.payload), else: []
    open_majors(events) ++ found
  end

  @doc "The number the next gap gets: one more than any gap of the ticket's traces has."
  @spec next_gap([Event.t()]) :: pos_integer()
  def next_gap(events) do
    numbers =
      for trace <- of_type(events, "plan.traced") ++ of_type(events, "plan.trace_read"),
          gap <- field(trace, :gaps),
          {number, ""} <- [gap |> get(:id) |> String.trim_leading("g") |> Integer.parse()],
          do: number

    Enum.max(numbers, fn -> 0 end) + 1
  end

  @doc """
  The loop as the ticket's page shows it (`trace` of `GET /api/v1/:issue_identifier`), nil before the
  first draft: its `state` (`drafting`, `tracing`, `asking` or `published`), the `round`, the major
  gaps each trace left (`majors_by_round`), the newest `draft` as `SymphonyElixir.TicketPlan.draft_read/1` reads it, and the newest trace's `segments`
  and open `gaps`.
  """
  @spec view([Event.t()], questions()) :: map() | nil
  def view(events, questions) do
    case draft(events) do
      nil ->
        nil

      %Event{} = draft ->
        traced = events |> trace() |> payload()

        %{
          state: state(events, questions),
          round: round(events, questions),
          majors_by_round: events |> of_type("plan.traced") |> Enum.map(&major_count/1),
          draft: TicketPlan.draft_read(draft),
          segments: for(segment <- get(traced, :segments) || [], do: entry(segment, ~w(id name where exists owner tested_by)a)),
          gaps: for(gap <- open_gaps(traced), do: entry(gap, ~w(id segment missing severity)a))
        }
    end
  end

  # Every gap still open, the minor ones too.
  defp open_gaps(traced), do: (get(traced, :gaps) || []) ++ for(gap <- get(traced, :earlier) || [], get(gap, :state) != "closed", do: gap)

  defp entry(map, keys), do: Map.new(keys, &{&1, get(map, &1)})

  @doc "The round the loop is in, from 1: the traces made, and one more while it works towards the next."
  @spec round([Event.t()], questions()) :: pos_integer()
  def round(events, questions) do
    traces = events |> of_type("plan.traced") |> length()
    working? = state(events, questions) in ["drafting", "tracing"] and next_step(events, questions) in [:draft, :trace, :mark]
    if working?, do: traces + 1, else: max(traces, 1)
  end

  defp state(events, questions) do
    cond do
      Enum.any?(events, &(&1.type == "plan.written")) -> "published"
      Enum.any?(questions, &(&1.state == :open)) -> "asking"
      true -> step_state(next_step(events, questions))
    end
  end

  defp step_state(:draft), do: "drafting"
  # A traced draft Symphony publishes next is not the plan yet.
  defp step_state(step) when step in [:trace, :mark, :publish], do: "tracing"
  defp step_state(_ask_or_wait), do: "asking"

  @doc "Whether the loop asked `question` (`asker/0`)."
  @spec loop_question?(map()) :: boolean()
  def loop_question?(%{asked_by: %{run_id: @asker_prefix <> _id}}), do: true
  def loop_question?(_question), do: false

  @doc "Whether `question` is the loop's, asked because its traces did not converge and a gap needs the Director."
  @spec gaps_question?(map()) :: boolean()
  def gaps_question?(question), do: loop_question?(question) and Map.get(question, :title) == @gaps_title

  @doc "The run id the loop asks its next question under, which `loop_question?/1` knows it by."
  @spec asker() :: String.t()
  def asker, do: @asker_prefix <> Event.ulid(DateTime.utc_now())

  @doc "The question the loop asks for `why` on the ticket with these `events` (`SymphonyElixir.DecisionRequest`)."
  @spec question(:failing | :not_converging, [Event.t()]) :: map()
  def question(:failing, events) do
    why = events |> failures() |> List.last()

    %{
      title: "The plan could not be finished",
      question: said("Symphony tried twice and could not finish this ticket's plan: ", why, "Symphony tried twice and could not finish this ticket's plan.") <> " What now?",
      why: "No run starts on the ticket before its plan is written.",
      if_unanswered: "The ticket stays paused and nothing is built.",
      recommendation_reason: "What stopped it may have passed.",
      options:
        [%{label: @try_again, effect: "Symphony goes on with the plan where it stopped.", recommended: true, action: "continue"}] ++
          if(draft(events), do: [go_on(false)], else: [%{label: "Cancel the ticket", effect: "The ticket is cancelled.", recommended: false, action: "cancel"}])
    }
  end

  def question(:not_converging, events) do
    counts = events |> of_type("plan.traced") |> Enum.map(&major_count/1)
    {directors, others} = events |> open_majors() |> Enum.split_with(&needs_director?/1)
    listed = (directors ++ others) |> Enum.take(@listed_gaps) |> Enum.map_join("\n", &("- " <> one_line(get(&1, :missing))))

    %{
      title: @gaps_title,
      question:
        "Symphony checked this ticket's plan #{length(counts)} times and serious gaps remain (found each time: #{Enum.join(counts, ", ")}), at least one of which only you can settle. Go on with it, check it again, or say what to change?",
      why: said("The newest check says what is missing, what only you can settle first:\n", listed, "Each new version of the plan left as many gaps as the one before."),
      if_unanswered: "The ticket stays paused and nothing is built.",
      recommendation_reason: "Code review looks for the same gaps again before anything merges.",
      options: [go_on(true), %{label: @trace_again, effect: "A fresh reviewer checks the same plan once more.", recommended: false, action: "continue"}]
    }
  end

  defp go_on(recommended?), do: %{label: @go_on, effect: "The plan as it stands becomes the ticket's plan, and the work starts.", recommended: recommended?, action: "continue"}

  # What the question quotes in plain words, or `instead` when no plain words are left of it.
  defp said(_before, nil, instead), do: instead

  defp said(before, quoted, instead) do
    text = before <> PlainWords.scrub(quoted)
    if PlainWords.tokens(text) == [], do: text, else: instead
  end

  defp one_line(text), do: text |> String.replace(~r/\s+/, " ") |> String.slice(0, 200)

  # Why the loop's steps failed and its drafts were refused, oldest first.
  defp failures(events) do
    Enum.flat_map(events, fn
      %Event{type: "plan.publish_refused"} = refused -> [field(refused, :reason)]
      %Event{} = event -> if Grooming.try?(event), do: [field(event, :text)], else: []
    end)
  end

  defp answer(question) do
    said =
      case Questions.option_label(question) do
        @go_on -> :go_on
        @trace_again -> :trace_again
        nil -> :own_words
        _other -> :try_again
      end

    %{said: said, at: question.answer.at}
  end

  defp major_count(%Event{payload: payload}), do: length(TraceRecord.open_majors(payload))

  defp began_at(%Event{} = draft) do
    {:ok, at, _offset} = draft |> field(:began_at) |> DateTime.from_iso8601()
    at
  end

  # The entries that came after `at`; all of them when it is nil.
  defp since(entries, nil), do: entries
  defp since(entries, at), do: Enum.filter(entries, &DateTime.after?(&1.at, at))

  defp newest([]), do: nil
  defp newest(times), do: Enum.max(times, DateTime)

  defp of_type(events, type), do: Enum.filter(events, &(&1.type == type))

  defp payload(nil), do: %{}
  defp payload(%Event{payload: payload}), do: payload

  defp field(%Event{payload: payload}, key), do: get(payload, key)

  defp get(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
