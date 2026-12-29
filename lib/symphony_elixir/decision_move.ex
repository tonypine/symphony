defmodule SymphonyElixir.DecisionMove do
  @moduledoc """
  The move a decision's option makes once a person picks it.

  A question Symphony asks may offer an option whose answer is a move: QA's "Send it back to
  Rework" and "Merge without a QA result", a closed pull request's "Cancel". The option carries
  that move as data (`option/2`), so a pick never asks the person to also drag the ticket by hand,
  which would change nothing anyway: a move made in Linear by hand never reaches Symphony's record. The Question keeps the move on
  its option (`SymphonyElixir.Questions`). When the person answers with the Inbox's Decide
  (`SymphonyElixir.DirectorMoves`), the picked option's move (`picked/2`) is performed through the
  guard (`perform/4`).

  A move may carry a verdict recorded before it, bound to the head the question was asked on: a
  merge without a QA result records the `qa` verdict `skip` with the reason `skipped by decision`.
  It may also carry a finding recorded before it, as the run that asked's (`finding`, the
  Conductor's "Send it to Rework" option): the rework run reads it as it reads QA's findings. And
  it may carry waivers (`waive`): checks of the ticket's plan recorded as waived before the move,
  each with its reason (`SymphonyElixir.ChecksHold`'s "Waive them and pass it on").

  An option may also waive checks and move nothing: a run's or the Conductor's question names the
  checks an option's pick waives (`waives`), validated when it is asked (`with_waivers/2`), and the
  person's pick records them as the person's (`waive_picked/3`), outcomes included.

  A move back to Code Review from Rework with the pull request as it is (`handoff`, an option's
  "back to review unchanged": the Conductor's `back_to_review` action, a run's question option with
  `back_to_review`) leaves the ticket as a finished rework leaves it: the handoff for the head is
  emitted first (the head the question was asked on, else the head the Rework started from), and once
  the move is made the stored rework base is forgotten, so the next dispatch is Code Review's on that
  head and no rework run starts.
  """

  require Logger

  alias SymphonyElixir.{Handoff, MergeConfirmation, RunStore, TicketChecks, TicketSignals, TransitionGuard}

  @canceled_spellings ["Canceled", "Cancelled"]

  @typedoc "A verdict a move records first: its kind, outcome, the head it judges and why."
  @type verdict :: %{kind: String.t(), outcome: String.t(), head_sha: String.t() | nil, reason: String.t()}

  @typedoc "A finding a move records first: what must change, and the run (its id and kind) it is recorded as."
  @type finding :: %{description: String.t(), run_id: String.t(), run_kind: String.t()}

  @typedoc "A check of the ticket's plan a move waives first, and why."
  @type waiver :: %{check_id: String.t(), reason: String.t()}

  @typedoc "A handoff a move emits first: the head the pull request returns to review on, nil for the Rework's base."
  @type handoff :: %{head: String.t() | nil}

  @typedoc "The state a picked option moves the ticket to, and the verdict, the finding, the waivers and the handoff it records first, if any."
  @type t :: %{
          required(:to) => String.t(),
          optional(:verdict) => verdict(),
          optional(:finding) => finding(),
          optional(:waive) => [waiver()],
          optional(:handoff) => handoff()
        }

  @doc """
  The move back to Code Review with the pull request as it is, from Rework: to `code_review_state`,
  with the handoff for `head` (nil for the head the Rework started from). `{:error, why}` outside
  `rework_state`, as Rework is refused from Rework.
  """
  @spec back_to_review(String.t() | nil, String.t(), String.t(), String.t() | nil) :: {:ok, t()} | {:error, String.t()}
  def back_to_review(state, rework_state, code_review_state, head) do
    if state == rework_state,
      do: {:ok, %{to: code_review_state, handoff: %{head: head}}},
      else: {:error, "sends the pull request back to review unchanged, but the ticket is in #{state}, not #{rework_state}"}
  end

  @doc """
  `options` as a Question keeps them: an option marked `back_to_review` carries the move back to Code
  Review as data (`back_to_review/4`), for a ticket in the phase `state`. `{:error, message}` names an
  option marked so outside Rework.
  """
  @spec with_back_to_review([map()], String.t() | nil, String.t()) :: {:ok, [map()]} | {:error, String.t()}
  def with_back_to_review(options, state, code_review_state) when is_list(options) do
    Enum.reduce_while(options, {:ok, []}, fn option, {:ok, kept} ->
      case returning(option, state, code_review_state) do
        {:ok, option} -> {:cont, {:ok, kept ++ [option]}}
        {:error, why} -> {:halt, {:error, "Option #{inspect(option.label)} #{why}."}}
      end
    end)
  end

  defp returning(%{back_to_review: true} = option, state, code_review_state) do
    with {:ok, move} <- back_to_review(state, "Rework", code_review_state, nil), do: {:ok, option |> Map.delete(:back_to_review) |> option(move)}
  end

  defp returning(option, _state, _code_review_state), do: {:ok, Map.delete(option, :back_to_review)}

  @doc """
  `options` as a Question keeps them: an option that names checks of the plan of the ticket
  `issue_id` its pick waives (`waives`, their ids) carries the waivers as data (`waive`, each with
  the pick as its reason), so the person's pick records them (`waive_picked/4`). Every id must be an
  open check of the current plan: `{:error, message}` names the ones that are not, and the open ones.
  """
  @spec with_waivers([map()], String.t() | nil) :: {:ok, [map()]} | {:error, String.t()}
  def with_waivers(options, issue_id) when is_list(options) do
    named = options |> Enum.flat_map(&List.wrap(Map.get(&1, :waives))) |> Enum.uniq()

    cond do
      named == [] ->
        {:ok, options}

      not Enum.all?(named, &is_binary/1) ->
        {:error, "Each option's `waives` must be a list of check ids, as strings."}

      true ->
        open = if is_binary(issue_id), do: Enum.map(TicketChecks.open(issue_id), & &1.id), else: []

        case named -- open do
          [] -> {:ok, Enum.map(options, &waiving/1)}
          unknown -> {:error, "`waives` names #{Enum.join(unknown, ", ")}, not open checks of the ticket's plan. The open checks: #{Enum.join(open, ", ")}."}
        end
    end
  end

  defp waiving(%{waives: [_id | _rest] = ids} = option) do
    reason = "The person waived it: they picked “#{Map.get(option, :label)}”."
    option |> Map.delete(:waives) |> Map.put(:waive, Enum.map(ids, &%{check_id: &1, reason: reason}))
  end

  defp waiving(option), do: Map.delete(option, :waives)

  @doc """
  Records the waivers the option the person picked carries (`question`'s answered option, by its
  number), as the person's, on `repo_key`'s ticket `issue_id`. An option that carries none, or a
  free-text answer, records nothing.
  """
  @spec waive_picked(String.t() | nil, String.t(), map()) :: :ok
  def waive_picked(repo_key, issue_id, %{answer: %{option: number}, options: options}) when is_integer(number) do
    record_waivers(repo_key, issue_id, options |> Enum.at(number - 1) |> picked_waivers())
    :ok
  end

  def waive_picked(_repo_key, _issue_id, _question), do: :ok

  defp picked_waivers(%{waive: waivers}) when is_list(waivers), do: for(%{check_id: id, reason: reason} <- waivers, do: %{check_id: id, reason: reason})
  defp picked_waivers(_option), do: nil

  @doc """
  Whether the person's answer to a question on the ticket `ticket` waives the check `check_id`: an
  answered question whose picked option carries that waiver.
  """
  @spec person_waives?([map()], String.t()) :: boolean()
  def person_waives?(answered, check_id) when is_list(answered) do
    Enum.any?(answered, fn
      %{answer: %{option: number, by: %{kind: :person}}, options: options} when is_integer(number) ->
        options |> Enum.at(number - 1) |> picked_waivers() |> List.wrap() |> Enum.any?(&(&1.check_id == check_id))

      _question ->
        false
    end)
  end

  @doc "`option` carrying `move`: picking it makes the move."
  @spec option(map(), t()) :: map()
  def option(%{} = option, %{to: to} = move) when is_binary(to), do: Map.put(option, :move, move)

  @doc """
  The move of the one option `answers` pick among the question's options (by number or label, as
  `SymphonyElixir.MergeConfirmation.picked_option/2` reads a pick), or nil when the answers pick
  none, several, or an option that moves nothing.
  """
  @spec picked(map() | nil, [String.t()]) :: t() | nil
  def picked(question, answers) when is_list(answers) do
    options = question |> options() |> List.wrap()

    case MergeConfirmation.picked_option(Enum.map(options, &label/1), answers) do
      nil -> nil
      number -> options |> Enum.at(number - 1) |> move()
    end
  end

  @doc """
  Records the move's finding, verdict and waivers, then moves the ticket `issue_id` of `repo_key` to the move's state
  through the guard (`SymphonyElixir.TransitionGuard.perform/4`, which writes the record first). A
  move to Canceled tries the team's other spelling when the first is not one of its states.
  Answers `{:ok, state}` with the state it moved to, or the guard's error. `opts[:issue_identifier]`
  names the ticket in a refusal's log, and `opts[:tracker]` overrides the tracker.
  """
  @spec perform(String.t() | nil, String.t(), t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def perform(repo_key, issue_id, %{to: to} = move, opts \\ []) do
    record_finding(repo_key, issue_id, Map.get(move, :finding))
    record_verdict(repo_key, issue_id, Map.get(move, :verdict))
    record_waivers(repo_key, issue_id, Map.get(move, :waive))
    handoff = Map.get(move, :handoff)
    emit_handoff(repo_key, issue_id, handoff)
    ctx = %{repo_key: repo_key, issue_identifier: Keyword.get(opts, :issue_identifier)}

    spellings(to)
    |> Enum.reduce_while({:error, :state_not_found}, fn state, _result ->
      case TransitionGuard.perform(issue_id, :director_move, Map.put(ctx, :target, state), Keyword.take(opts, [:tracker])) do
        :ok -> {:halt, {:ok, state}}
        {:error, :state_not_found} = error -> {:cont, error}
        error -> {:halt, error}
      end
    end)
    |> tap(&forget_rework_base(&1, repo_key, issue_id, handoff))
  end

  # The head the question was asked on, else the one the Rework started from; a handoff with no
  # head counts for any head (`Handoff.emitted?/3`), as a tool hook's that could not read one.
  defp emit_handoff(repo_key, issue_id, %{} = handoff) when is_binary(repo_key) do
    head = Map.get(handoff, :head) || rework_base(repo_key, issue_id)
    Handoff.emit(repo_key, issue_id, %{head: head, source: "decision"})
  end

  defp emit_handoff(_repo_key, _issue_id, _none), do: :ok

  defp rework_base(repo_key, issue_id) do
    case RunStore.get_rework_base(repo_key, issue_id) do
      head when is_binary(head) -> head
      _none -> nil
    end
  end

  defp forget_rework_base({:ok, _state}, repo_key, issue_id, %{}) when is_binary(repo_key), do: RunStore.delete_rework_base(repo_key, issue_id)
  defp forget_rework_base(_result, _repo_key, _issue_id, _handoff), do: :ok

  defp record_verdict(repo_key, issue_id, %{kind: kind, outcome: outcome} = verdict),
    do: TicketSignals.record_verdict(repo_key, issue_id, kind, Map.get(verdict, :head_sha), outcome, %{reason: Map.get(verdict, :reason)})

  defp record_verdict(_repo_key, _issue_id, _none), do: :ok

  # Unclassified and unrated until the findings model classifies it, and naming no step, as the
  # Conductor's route to Rework records its finding.
  defp record_finding(repo_key, issue_id, %{description: description, run_id: run_id, run_kind: run_kind}) when is_binary(repo_key) do
    payload = %{class: "unclassified", severity: "unrated", description: String.slice(description, 0, 2_000)}
    TicketSignals.record_event(repo_key, issue_id, "finding.recorded", payload, actor: {:agent, run_id, run_kind}, idempotency: "finding:#{run_id}:decision")
  end

  defp record_finding(_repo_key, _issue_id, _none), do: :ok

  # A check the plan no longer holds is skipped: the move still stands. The move is the person's
  # pick, so it may waive an outcome too.
  defp record_waivers(repo_key, issue_id, [_ | _] = waivers) do
    for %{check_id: check_id, reason: reason} <- waivers do
      with {:error, why} <- TicketChecks.waive(repo_key, issue_id, check_id, reason, by: :person),
           do: Logger.warning("Could not waive check #{check_id} on issue_id=#{issue_id} repo_key=#{repo_key}: #{inspect(why)}")
    end
  end

  defp record_waivers(_repo_key, _issue_id, _none), do: :ok

  defp spellings(to), do: if(to in @canceled_spellings, do: [to | @canceled_spellings -- [to]], else: [to])

  defp options(%{options: options}), do: options
  defp options(_question), do: nil

  defp label(%{label: label}) when is_binary(label), do: label
  defp label(_option), do: ""

  defp move(%{move: %{to: to} = move}) when is_binary(to), do: move
  defp move(_option), do: nil
end
