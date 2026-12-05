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
  the open one.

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

  alias SymphonyElixir.{Questions, RunStore}
  alias SymphonyElixir.RemoteRuns.{Control, RunSpec}

  @step_id_max 200
  @request_fields ~w(title question why if_unanswered recommendation_reason)
  @option_fields ~w(label effect recommended tradeoffs)
  @tradeoff_fields ~w(kind text)
  @asker_name "The run"

  @doc """
  Asks `body` (see the moduledoc) on run `run_id`'s ticket: the question's id, `:unknown_run` for a
  run with no spec, `{:invalid, message}` for a body of the wrong shape or one the writing standard
  refuses, or the store's error.
  """
  @spec ask(String.t(), map()) :: {:ok, String.t()} | {:error, :unknown_run | {:invalid, String.t()} | term()}
  def ask(run_id, body) when is_binary(run_id) and is_map(body) do
    with {:ok, step_id, request} <- request(body),
         {:ok, %{ticket: ticket}} <- RunSpec.stored(run_id),
         {:ok, %{id: id}} <- ask_on(ticket, run_id, step_id, request) do
      {:ok, id}
    end
  end

  @doc """
  Sends the answer of `question` down the command stream of the host of the remote run that asked
  it, when a remote run asked it at a step and its spec names the host; does nothing otherwise.
  """
  @spec send_answer(map()) :: :ok | :not_remote | {:error, term()}
  def send_answer(%{id: id, step: step, asked_by: %{run_id: run_id}, answer: %{text: text} = answer} = question)
      when is_binary(step) and is_binary(run_id) do
    case RunStore.get_run_spec(run_id) do
      %{host_id: host_id} when is_binary(host_id) ->
        Control.publish_answer(host_id, run_id, id, %{text: text, option: Map.get(answer, :option), label: Questions.option_label(question)})

      _local ->
        :not_remote
    end
  end

  def send_answer(_question), do: :not_remote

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
