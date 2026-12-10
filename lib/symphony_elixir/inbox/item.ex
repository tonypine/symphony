defmodule SymphonyElixir.Inbox.Item do
  @moduledoc """
  One thing that waits on the Director, as the Inbox lists it (`SymphonyElixir.Inbox`).

  `kind` says what waits:

  - `:action`: an open `linear_request_human_action` request (`SymphonyElixir.HumanActions.Request`),
    whatever else the ticket is; its review is the request: why, what waits until it is answered,
    the steps or the options (each with its trade-offs), why the recommended one, what it unblocks;
  - `:clarify`: a ticket the quality gate holds for clarification or skipped, with its score, its
    round and what the gate found;
  - `:blocked`: a ticket whose pause has a reason the Director may release (`SymphonyElixir.Pauses`),
    with that reason and what clears it; the Director lifts it with `Unblock`. A ticket Symphony
    can't tell what it waits on is listed as one too (`from_not_known/1`);
  - `:waiting`: a CI Fix ticket the watcher holds waiting on CI, with what it waits on and what clears
    it. It is the one kind that asks nothing of the Director (`on_director?/1`): the checks report and
    the ticket moves on by itself.

  `from_question/2` and `from_pause/2` build the items from the ticket's record
  (`SymphonyElixir.TicketState`): an open Question (`SymphonyElixir.Questions`) and a pause with a reason the Director may release
  (`SymphonyElixir.Pauses`). `SymphonyElixir.Inbox.FromRecord` lists them; nothing here reads a
  Linear comment for an answer.
  """

  alias SymphonyElixir.{CiFix, Pauses, TicketState}
  alias SymphonyElixir.MergeConfirmation

  @type kind :: :action | :clarify | :blocked | :waiting
  @type t :: %{
          required(:issue_id) => String.t() | nil,
          required(:identifier) => String.t() | nil,
          required(:title) => String.t() | nil,
          required(:repo_key) => String.t() | nil,
          required(:kind) => kind(),
          required(:state) => String.t() | nil,
          required(:ask) => String.t(),
          required(:waiting_since) => DateTime.t() | nil,
          required(:url) => String.t() | nil,
          required(:review) => map(),
          optional(:subject) => :symphony | :repository
        }

  @doc """
  The `:action` item of `question`, an open Question on `record` (a normalized
  `SymphonyElixir.TicketState`): what it asks, as its request comment shows it. It has
  waited since the later of the move into the record's phase and when it was asked; `comment_id` is
  the request comment the pause projector wrote or found for it, nil while none.
  """
  @spec from_question(TicketState.t(), map()) :: t()
  def from_question(record, question) do
    record
    |> record_item(:action, question.title, latest([record.phase_at, question.asked_at]))
    |> Map.put(:review, Map.merge(question_review(record, question), %{requested_at: question.asked_at, confirm: MergeConfirmation.confirm_target(question)}))
  end

  @doc """
  The `:action` item of `question`, an open Question on a subject that is not a ticket
  (`SymphonyElixir.Questions.open_on_subjects/0`): Symphony itself, or a repository. It has no ticket:
  `issue_id` and `identifier` are nil, `subject` says what it is asked on (`:symphony` or
  `:repository`) and `title` names it ("Symphony", or the repository's key, which `repo_key` also
  holds). Its review is the Question's, as `from_question/2` gives it, with no request comment: the
  Director's Decide answers it by its `question_id` alone.
  """
  @spec from_subject_question(:symphony | {:repository, String.t()}, map()) :: t()
  def from_subject_question(subject, question) do
    {kind, title, repo_key} =
      case subject do
        :symphony -> {:symphony, "Symphony", nil}
        {:repository, repo_key} -> {:repository, repo_key, repo_key}
      end

    %{
      issue_id: nil,
      identifier: nil,
      title: title,
      repo_key: repo_key,
      kind: :action,
      state: nil,
      ask: question.title,
      waiting_since: latest([question.asked_at, question.reopened_at]),
      url: nil,
      review: Map.merge(question_review(nil, question), %{requested_at: question.asked_at, confirm: nil}),
      subject: kind
    }
  end

  @doc """
  The `:blocked` item of `pause`, the pause on `record` (a normalized `SymphonyElixir.TicketState`),
  from its first reason the Director may release, or nil when it has none: the reason's line and
  since when, and what clears it: a person's Unblock.
  """
  @spec from_pause(TicketState.t(), map() | nil) :: t() | nil
  def from_pause(record, %{reasons: reasons}) do
    case Enum.find(reasons, &Pauses.person_releasable?/1) do
      %{} = reason ->
        record
        |> record_item(:blocked, reason.text, reason.set_at)
        |> Map.put(:review, %{reason: reason.text, clearing_condition: "when a person unblocks it"})

      nil ->
        nil
    end
  end

  def from_pause(_record, _pause), do: nil

  @doc """
  The `:waiting` item of `record` (a normalized `SymphonyElixir.TicketState`) in CI Fix whose watcher
  decision waits on CI or reruns a check (`SymphonyElixir.CiFix.waits_on_ci?/1`), or nil otherwise:
  the decision's reason, since when it stands, what clears it and the pull request.
  """
  @spec from_ci_wait(TicketState.t()) :: t() | nil
  def from_ci_wait(%{pr_watch: %{facts: %{phase: :ci_fix}, decision: %{} = decision} = watch} = record) do
    if CiFix.waits_on_ci?(decision) do
      record
      |> record_item(:waiting, decision.reason, decision[:since] || record.phase_at)
      |> Map.put(:review, %{reason: decision.reason, clearing_condition: "when the checks report", pull_request: %{url: watch.pr_url}})
    end
  end

  def from_ci_wait(_record), do: nil

  @doc """
  The `:blocked` item of `record` (a normalized `SymphonyElixir.TicketState`) when Symphony can't
  tell what it waits on (`SymphonyElixir.Situation.not_known?/2`, which the caller checked): the
  ticket page's "Not known" words, since its phase began, and what clears it.
  """
  @spec from_not_known(TicketState.t()) :: t()
  def from_not_known(record) do
    text = "Symphony can't tell what it waits on"

    record
    |> record_item(:blocked, text, record.phase_at)
    |> Map.put(:review, %{reason: text, clearing_condition: "when Symphony can tell what it waits on, or a person moves it"})
  end

  @doc "Whether the item waits on the Director: every kind but `:waiting`, which only shows what the ticket waits on."
  @spec on_director?(t()) :: boolean()
  def on_director?(item), do: item.kind != :waiting

  defp record_item(record, kind, ask, waiting_since) do
    %{
      issue_id: record.issue_id,
      identifier: record.issue_identifier,
      title: record.title,
      repo_key: record.repo_key,
      kind: kind,
      state: record.phase,
      ask: ask,
      waiting_since: waiting_since,
      url: record.url,
      review: %{}
    }
  end

  # A Question as the Inbox shows a request: what it asks, why, what waits until it is answered,
  # the options with their trade-offs and why the recommended one.
  defp question_review(record, question) do
    %{
      comment_id: projected_comment(record, question.id),
      question_id: question.id,
      title: question.title,
      question: question.question,
      why: question.why,
      if_unanswered: question.if_unanswered,
      unblocks: question.unblocks,
      steps: [],
      options: Enum.map(question.options, &question_option/1),
      recommendation_reason: question.recommendation_reason
    }
  end

  defp question_option(option) do
    tradeoffs = for {kind, key} <- [{"good", :good}, {"cost", :cost}, {"risk", :risk}], text <- Map.get(option, key, []), do: %{kind: kind, text: text}
    %{label: option.label, effect: blank_to_nil(option.effect), recommended: option.recommended?, tradeoffs: tradeoffs}
  end

  defp projected_comment(%{projected: %{comments: %{} = comments}}, question_id), do: get_in(comments, [question_id, :comment])
  defp projected_comment(_record, _question_id), do: nil

  defp latest(times), do: times |> Enum.filter(&match?(%DateTime{}, &1)) |> Enum.max(DateTime, fn -> nil end)

  @doc "The Inbox item of a quality-gate hold (`kind: :clarification`) or skip, from the orchestrator snapshot."
  @spec from_quality_gate(map()) :: t()
  def from_quality_gate(entry) do
    held? = Map.get(entry, :kind) == :clarification

    %{
      issue_id: entry.issue_id,
      identifier: Map.get(entry, :identifier),
      title: Map.get(entry, :title),
      repo_key: Map.get(entry, :repo_key),
      kind: :clarify,
      state: Map.get(entry, :state),
      ask: clarify_ask(entry),
      waiting_since: Map.get(entry, :scored_at) || Map.get(entry, :updated_at),
      url: Map.get(entry, :url),
      review: %{
        held: held?,
        score: Map.get(entry, :score),
        pass_threshold: Map.get(entry, :pass_threshold),
        round: Map.get(entry, :rounds_asked),
        max_rounds: Map.get(entry, :max_rounds),
        found: Map.get(entry, :reason),
        questions: Map.get(entry, :questions) || []
      }
    }
  end

  defp clarify_ask(%{kind: :clarification}), do: "Answer the quality gate's questions"
  defp clarify_ask(%{kind: :error}), do: "The quality gate couldn't score the ticket"
  defp clarify_ask(_entry), do: "Rewrite the ticket: the quality gate skipped it"

  defp blank_to_nil(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
