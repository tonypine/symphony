defmodule SymphonyElixir.WaiverRequests do
  @moduledoc """
  A coding run's requests to waive checks of its ticket's plan, and the Conductor's answers.

  A check nothing can prove the way the plan says is the Conductor's to waive. The run asks for it
  with `ticket_record`'s `check.waiver_requested` (`check_id` and `reason`), and the plan's checks
  step (`symphony:checks`, `SymphonyElixir.PhaseSteps`) waits while every check still open has a
  request of the run nobody answered. A request is, in turn (`list/2`):

    * `:waiting` for the Conductor, whose watch (`SymphonyElixir.Conductor.Watch`) looks at it at once;
    * `:refused`, with what the run should do instead (`check.waiver_refused`);
    * `:unanswered`, when no Conductor can answer it (`check.waiver_unanswered`): its watch is off, or
      two of its turns on the request ended without an answer (a turn its provider did not take is none). The step then asks the person
      (`SymphonyElixir.ChecksHold.question/4`).

  It is gone from the list once it holds nothing any more: the check is waived, proved or not on the
  plan, a plan version since changed it, the step gave the run the refusal, or it asked the person
  about it since. An answer that comes before the step starts is so read at the step.

  All of it is read from the ticket's history, so a restart of Symphony loses none of it. The step
  waits with `await_answers/3`, which hears the ticket's events and reads the history again at each.
  """

  require Logger

  alias SymphonyElixir.{CheckType, TicketChecks, TicketEvents, TicketPlan}
  alias SymphonyElixir.Conductor.{Facts, Watch}
  alias SymphonyElixir.TicketEvents.Event
  alias SymphonyElixirWeb.ObservabilityPubSub

  @max_failed_turns 2
  # The step that waits for the answers, at which it asks the person.
  @checks_step "plan_checks"

  @typedoc """
  A run's newest request to waive an open check: its event (`id`, `repo_key`, `at`), the `check_id`, the run's
  `reason`, its `state`, the Conductor's turns on it that gave no answer (`failed_turns`) and, once
  refused, the Conductor's words (`refusal`).
  """
  @type request :: %{
          id: String.t(),
          repo_key: String.t(),
          at: DateTime.t(),
          check_id: String.t(),
          reason: String.t(),
          state: :waiting | :refused | :unanswered,
          failed_turns: non_neg_integer(),
          refusal: String.t() | nil
        }

  @typedoc "What a wait ended on: the requests the Conductor refused, with its words, and the ones it did not answer. A request in neither holds nothing any more."
  @type answers :: %{refused: [%{check_id: String.t(), reason: String.t()}], unanswered: [String.t()]}

  @doc "The requests of run `run_id` that still hold something, one per check, read from the ticket's `events` (oldest first)."
  @spec list([Event.t()], String.t() | nil) :: [request()]
  def list(events, run_id) when is_list(events) do
    asked = for %Event{type: "check.waiver_requested", run_id: ^run_id} = event <- events, is_binary(run_id), do: event

    if asked == [] do
      []
    else
      open = Map.new(TicketChecks.open(events), &{&1.id, &1})
      newest = Map.new(asked, &{&1.payload.check_id, &1})

      for {check_id, event} <- Enum.sort(newest),
          %{} = check <- [open[check_id]],
          {before, [_asked | later]} = Enum.split_while(events, &(&1.id != event.id)),
          same_check?(before, check),
          %{} = request <- [request(event, later)],
          do: request
    end
  end

  # Whether the plan asked the check when the run asked to waive it as it does now.
  defp same_check?(events_before, check) do
    case TicketPlan.current(events_before) do
      nil -> false
      plan -> Enum.any?(plan.checks, &(&1.id == check.id and String.trim(&1.statement) == String.trim(check.statement) and CheckType.of(&1) == CheckType.of(check)))
    end
  end

  defp request(%Event{id: id, payload: payload} = event, later) do
    answers = Enum.filter(later, &(Map.get(&1.payload, :request_id) == id))
    refusal = Enum.find(answers, &(&1.type == "check.waiver_refused"))
    unanswered = Enum.filter(answers, &(&1.type == "check.waiver_unanswered"))
    failed_turns = Enum.count(unanswered, &(&1.payload.cause == "turn_failed"))
    given_up? = failed_turns >= @max_failed_turns or Enum.any?(unanswered, &(&1.payload.cause == "watch_off"))
    asked = %{id: id, repo_key: event.repo_key, at: event.at, check_id: payload.check_id, reason: payload.reason}

    settled =
      cond do
        refusal -> not since?(later, refusal, &gave_back?/1) and %{state: :refused, refusal: refusal.payload.reason}
        given_up? -> not since?(later, List.last(unanswered), &asked_person?/1) and %{state: :unanswered, refusal: nil}
        true -> %{state: :waiting, refusal: nil}
      end

    if settled, do: asked |> Map.put(:failed_turns, failed_turns) |> Map.merge(settled)
  end

  defp since?(events, answer, happened?), do: events |> Enum.drop_while(&(&1.id != answer.id)) |> Enum.any?(happened?)

  # A failed plan's checks step gives the run every refusal it read.
  defp gave_back?(%Event{type: "step.completed", payload: payload}), do: Map.get(payload, :step_id) == @checks_step and Map.get(payload, :outcome) == "failed"
  defp gave_back?(_event), do: false

  defp asked_person?(%Event{type: "question.asked", payload: payload}), do: Map.get(payload, :step) == @checks_step
  defp asked_person?(_event), do: false

  @doc "The requests of run `run_id` that wait for the Conductor (`list/2`)."
  @spec waiting([Event.t()], String.t() | nil) :: [request()]
  def waiting(events, run_id), do: Enum.filter(list(events, run_id), &(&1.state == :waiting))

  @doc "Records that the Conductor refused `request`, with what the run should do instead (`reason`)."
  @spec refuse(String.t(), request(), String.t(), keyword()) :: {:ok, Event.t()} | {:error, term()}
  def refuse(issue_id, request, reason, opts \\ []) when is_binary(issue_id) do
    payload = %{check_id: request.check_id, request_id: request.id, reason: reason}
    TicketEvents.record(request.repo_key, issue_id, "check.waiver_refused", payload, [idempotency: "check.waiver_refused:#{request.id}"] ++ opts)
  end

  @doc """
  Records of each of `requests` that still waits for the Conductor that it got no answer: `cause` is
  `turn_failed` for a turn that ended without one, `watch_off` when no turn will come.
  """
  @spec record_unanswered(String.t(), String.t(), [request()], String.t()) :: :ok
  def record_unanswered(issue_id, run_id, requests, cause) when is_binary(issue_id) do
    asked = MapSet.new(requests, & &1.id)

    for request <- issue_id |> Facts.events() |> waiting(run_id), MapSet.member?(asked, request.id) do
      {recorded, _event} = TicketEvents.record(request.repo_key, issue_id, "check.waiver_unanswered", %{check_id: request.check_id, request_id: request.id, cause: cause})
      Logger.info("The Conductor gave no answer on waiving check #{request.check_id} issue_id=#{issue_id} run_id=#{run_id} cause=#{cause} recorded=#{recorded}")
    end

    :ok
  end

  @doc """
  Waits until none of run `run_id`'s requests for `check_ids` waits for the Conductor any more, and
  answers what came of them. With the Conductor's watch off they get no answer at once. Ends with
  `{:error, :run_ended}` when the run ended meanwhile, and with the store's error when the ticket's
  history cannot be read.
  """
  @spec await_answers(String.t(), String.t(), [String.t()]) :: {:ok, answers()} | {:error, term()}
  def await_answers(issue_id, run_id, check_ids) when is_binary(issue_id) and is_list(check_ids) do
    # A process of its own hears the events, so none is left in the caller's mailbox.
    task =
      Task.async(fn ->
        ObservabilityPubSub.subscribe_ticket_events()
        unless Watch.on?(), do: record_unanswered(issue_id, run_id, issue_id |> Facts.events() |> waiting(run_id), "watch_off")
        read_answers(issue_id, run_id, check_ids)
      end)

    Task.await(task, :infinity)
  end

  defp read_answers(issue_id, run_id, check_ids) do
    with {:ok, events} <- Facts.read_events(issue_id) do
      read_answers(events, issue_id, run_id, check_ids)
    end
  end

  defp read_answers(events, issue_id, run_id, check_ids) do
    requests = for request <- list(events, run_id), request.check_id in check_ids, do: request

    cond do
      Enum.any?(events, &(&1.type in ["run.ended", "run.finished"] and Map.get(&1.payload, :run_id) == run_id)) ->
        {:error, :run_ended}

      Enum.any?(requests, &(&1.state == :waiting)) ->
        :ok = hear_event(issue_id)
        read_answers(issue_id, run_id, check_ids)

      true ->
        {:ok, answers(requests)}
    end
  end

  defp hear_event(issue_id) do
    receive do
      {:ticket_event, %{issue_id: ^issue_id}} -> :ok
      {:ticket_event, _another_ticket} -> hear_event(issue_id)
    end
  end

  defp answers(requests) do
    %{
      refused: for(%{state: :refused} = request <- requests, do: refusal(request)),
      unanswered: for(%{state: :unanswered, check_id: id} <- requests, do: id)
    }
  end

  defp refusal(%{check_id: check_id, refusal: reason}), do: %{check_id: check_id, reason: reason}

  @doc "What the plan's checks step prints when the Conductor refused to waive some of `checks` (`refused`): its words, for the run's next turn."
  @spec refused_message([map()], [%{check_id: String.t(), reason: String.t()}]) :: String.t()
  def refused_message(checks, refused) do
    statements = Map.new(checks, &{&1.id, &1.statement})

    lines =
      for %{check_id: id, reason: reason} <- refused do
        "- [#{id}] #{statements[id] |> to_string() |> one_line()}\n  The Conductor's answer: #{one_line(reason)}"
      end

    "The Conductor did not waive #{length(refused)} check(s) you asked it to waive. Do what it says for each:\n" <> Enum.join(lines, "\n")
  end

  defp one_line(text), do: text |> String.replace(~r/\s+/u, " ") |> String.trim()
end
