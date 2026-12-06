defmodule SymphonyElixir.RemoteRuns.RunQuestions do
  @moduledoc """
  A remote run's questions to the Director (`POST /api/v1/runs/:run_id/questions`,
  `SymphonyElixirWeb.RunApiController`), and the way their answers go back to it.

  A run keeps its session open while it waits: the runner posts the question and blocks on the
  answer. The question goes through the one decision path, `SymphonyElixir.Questions.ask/3`, which
  checks it against the writing standard, puts it on the ticket's record, pauses the ticket on it
  and shows it in the Inbox; the Director answers it there with Decide, like any other. It is asked
  on the run's ticket as Symphony keeps it in the run's spec (`SymphonyElixir.RunStore.get_run_spec/1`),
  never one the request names, by the run (`asked_by` names the run's id) at the step it names
  (`step`). A runner that posts the same question again, as it does when it did not hear back, gets
  the open one, or the answer once the Director gave it: never a second Inbox row.

  The body is the decision request (`SymphonyElixir.DecisionRequest.check/1`) with the step it is
  asked at: `step_id`, `title`, `question`, `why`, `if_unanswered`, `recommendation_reason` and
  `options` (2 or more, each with a `label`, an `effect`, `recommended` on exactly one, and at most
  three `tradeoffs` of a `kind` and a `text`). The sandbox runs untrusted code, so the shape is
  checked before anything reads it, and only these fields are read: an option cannot unlock a
  protected path.

  Once the Director answers a question a remote run asked at a step, `send_answer/1` (called by
  `SymphonyElixir.Questions.answer/4`) sends the answer down the command stream of the run's host
  (`SymphonyElixir.RemoteRuns.Control`). Any other question's answer sends nothing: the questions of
  a run on this Mac are answered as they always were.
  """

  require Logger

  alias SymphonyElixir.{Questions, RunStore}
  alias SymphonyElixir.RemoteRuns.{Control, RunSpec}

  @step_id_max 200
  @request_fields ~w(title question why if_unanswered recommendation_reason)
  @option_fields ~w(label effect recommended tradeoffs)
  @tradeoff_fields ~w(kind text)
  @asker_name "The run"

  @typedoc "A question as `ask/2` returns it: its id, and the Director's answer once given."
  @type asked :: %{id: String.t(), answer: Control.answer() | nil}

  @doc """
  Asks `body` (see the moduledoc) on run `run_id`'s ticket: the question's id with its answer, nil
  while it is open. A question this run already asked at this step and the Director answered is not
  asked again: its answer comes back, so a runner that missed it on its command stream gets it by
  asking again. `:unknown_run` for a run with no spec, `{:invalid, message}` for a body of the wrong
  shape or one the writing standard refuses, or the store's error.
  """
  @spec ask(String.t(), map()) :: {:ok, asked()} | {:error, :unknown_run | {:invalid, String.t()} | term()}
  def ask(run_id, body) when is_binary(run_id) and is_map(body) do
    with {:ok, step_id, request} <- request(body),
         {:ok, %{ticket: ticket}} <- RunSpec.stored(run_id) do
      answered_or_asked(ticket, run_id, step_id, request)
    end
  end

  @doc """
  Sends the answer of `question` down the command stream of the host of the remote run that asked
  it at a step. A question no remote run asked sends nothing (`:not_remote`). An answer that cannot
  be sent (the run's spec names no host, or the publish failed) is logged; the runner gets it when it
  asks the question again (`ask/2`).
  """
  @spec send_answer(map()) :: :ok | :not_remote | {:error, term()}
  def send_answer(%{id: id, step: step, asked_by: %{run_id: run_id}, answer: %{text: _text}} = question)
      when is_binary(step) and is_binary(run_id) do
    case RunStore.get_run_spec(run_id) do
      %{ticket: ticket} = spec -> publish(spec, ticket, run_id, id, question)
      _local -> :not_remote
    end
  end

  def send_answer(_question), do: :not_remote

  defp publish(spec, ticket, run_id, id, question) do
    result =
      case Map.get(spec, :host_id) do
        host_id when is_binary(host_id) -> Control.publish_answer(host_id, run_id, id, sent_answer(question))
        _none -> {:error, :no_host}
      end

    with {:error, reason} <- result do
      Logger.warning(
        "remote_runs.answer_unsent issue_id=#{Map.get(ticket, :issue_id)} issue_identifier=#{Map.get(ticket, :identifier)} " <>
          "run_id=#{run_id} question_id=#{id} reason=#{inspect(reason)}"
      )

      result
    end
  end

  defp sent_answer(%{answer: answer} = question),
    do: %{text: answer.text, option: Map.get(answer, :option), label: Questions.option_label(question)}

  defp answered_or_asked(ticket, run_id, step_id, request) do
    case answered(ticket, run_id, step_id, request) do
      nil -> with {:ok, %{id: id}} <- ask_on(ticket, run_id, step_id, request), do: {:ok, %{id: id, answer: nil}}
      question -> {:ok, %{id: question.id, answer: sent_answer(question)}}
    end
  end

  # The last answer the Director gave to the question this run asked at this step.
  defp answered(%{repo_key: repo_key, issue_id: issue_id}, run_id, step_id, request) do
    {:ticket, repo_key, issue_id}
    |> Questions.answered_asking(request)
    |> Enum.filter(&(&1.step == step_id and Map.get(&1.asked_by, :run_id) == run_id))
    |> List.last()
  end

  defp ask_on(%{repo_key: repo_key, issue_id: issue_id}, run_id, step_id, request) do
    case Questions.ask({:ticket, repo_key, issue_id}, request, asked_by: %{kind: :run, name: @asker_name, run_id: run_id}, step: step_id) do
      {:error, {:invalid_question, message}} -> {:error, {:invalid, message}}
      result -> result
    end
  end

  defp request(%{"step_id" => step_id, "options" => options} = body) when is_binary(step_id) and is_list(options) do
    cond do
      String.trim(step_id) == "" or String.length(step_id) > @step_id_max -> invalid("`step_id` must name the step the question is asked at.")
      not Enum.all?(@request_fields, &text_or_absent?(Map.get(body, &1))) -> invalid("`#{Enum.join(@request_fields, "`, `")}` must be text.")
      not Enum.all?(options, &option?/1) -> invalid("Each of `options` must be an object with a text `label` and `effect`.")
      true -> {:ok, String.trim(step_id), body |> take(@request_fields) |> Map.put(:options, Enum.map(options, &option/1))}
    end
  end

  defp request(_body), do: invalid("A question needs a `step_id` and a list of `options`.")

  defp invalid(message), do: {:error, {:invalid, message}}

  defp option?(%{"label" => label, "effect" => effect} = option) when is_binary(label) and is_binary(effect) do
    recommended = Map.get(option, "recommended")
    tradeoffs = Map.get(option, "tradeoffs")
    (is_nil(recommended) or is_boolean(recommended)) and (is_nil(tradeoffs) or (is_list(tradeoffs) and Enum.all?(tradeoffs, &tradeoff?/1)))
  end

  defp option?(_option), do: false

  defp tradeoff?(%{"kind" => kind, "text" => text}), do: is_binary(kind) and is_binary(text)
  defp tradeoff?(_tradeoff), do: false

  defp option(option) do
    case take(option, @option_fields) do
      %{tradeoffs: tradeoffs} = fields -> %{fields | tradeoffs: Enum.map(tradeoffs, &take(&1, @tradeoff_fields))}
      fields -> fields
    end
  end

  defp text_or_absent?(value), do: is_nil(value) or is_binary(value)

  # The fields of `map` named in `fields` that hold a value, keyed by their atoms.
  defp take(map, fields), do: for(field <- fields, not is_nil(map[field]), into: %{}, do: {String.to_existing_atom(field), map[field]})
end
