defmodule SymphonyElixir.RemoteRuns.Control do
  @moduledoc """
  What Symphony sends down a host's command stream (`SymphonyElixir.Infrastructure.CommandStream`)
  to the runs placed on it, and what the host's agent acks.

  An answer to a run's question is an `answer` command naming the run (`run_id`), the question
  (`question_id`) and the `answer`: the Director's text, the option it picked (by number, nil for
  words of their own) and that option's label (`SymphonyElixir.RemoteRuns.RunQuestions.send_answer/1`
  sends it). The command stream keeps commands in memory, so an answer is also sent from what is
  stored: when a host's stream connects (`connect/2`), every answer to a question one of its runs
  asked that its agent never acked goes down it, whether it was given while no stream was
  connected, while the run's spec named no host, or before Symphony restarted. Once the agent acks
  it (`acknowledge/2`), it is recorded as delivered and not sent again.

  The Conductor's steer of a run on a host is a `run.steer` command naming the run, the steer
  (`steer_id`) and its `text` (`send_steer/2`); the host's agent hands it to the run's runner, which
  opens the agent's next turn with it (`SymphonyElixir.Runner.Steers`). Once acked, it is recorded on
  the ticket as delivered at the run's next turn (`SymphonyElixir.Conductor.Steer.record/3`). A
  steer for a run that ended, or that no host holds yet, is refused, saying so.
  """

  require Logger

  alias SymphonyElixir.Conductor.Steer
  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.{Questions, RunStore}

  @typedoc "An answer as a run receives it."
  @type answer :: %{text: String.t(), option: pos_integer() | nil, label: String.t() | nil}

  @doc "Sends the answer to run `run_id`'s question `question_id` down `host_id`'s command stream."
  @spec send_answer(String.t(), String.t(), String.t(), answer()) :: {:ok, pos_integer()} | {:error, :invalid_command}
  def send_answer(host_id, run_id, question_id, answer) when is_binary(host_id) and is_binary(question_id) and is_map(answer) do
    CommandStream.send(host_id, %{type: "answer", run_id: run_id, question_id: question_id, answer: answer})
  end

  @doc """
  Sends the Conductor's `steer` to run `run_id` down its host's command stream: `:ok`, or
  `{:refused, why}` when the run has ended (Symphony keeps no spec of it) or no host holds it yet.
  """
  @spec send_steer(String.t(), Steer.steer()) :: :ok | {:refused, String.t()}
  def send_steer(run_id, %{text: text} = steer) when is_binary(run_id) do
    case RunStore.get_run_spec(run_id) do
      %{host_id: host_id} when is_binary(host_id) ->
        command = %{type: "run.steer", run_id: run_id, steer_id: "steer-#{System.unique_integer([:positive])}", text: text, steer: steer}
        {:ok, _id} = CommandStream.send(host_id, command)
        :ok

      %{} ->
        {:refused, "run #{run_id} is on no host yet"}

      nil ->
        {:refused, "run #{run_id} has ended on its host"}
    end
  end

  @doc "The answer to `question` as a run receives it."
  @spec answer_of(map()) :: answer()
  def answer_of(%{answer: answer} = question), do: %{text: answer.text, option: Map.get(answer, :option), label: Questions.option_label(question)}

  @doc """
  Connects the calling process as `host_id`'s stream (`CommandStream.connect/3`): the commands not
  yet acked after `last_event_id`. The answers its runs' questions got that its agent never acked
  are then sent down it.
  """
  @spec connect(String.t(), integer() | nil) :: {:ok, [CommandStream.command()]}
  def connect(host_id, last_event_id) when is_binary(host_id) do
    {:ok, commands} = CommandStream.connect(host_id, last_event_id)
    send_undelivered_answers(host_id)
    {:ok, commands}
  end

  @doc "Takes `host_id`'s agent's ack of command `command_id`; an acked answer or steer is recorded as delivered."
  @spec acknowledge(String.t(), integer()) :: {:ok, CommandStream.command()} | {:error, :not_found}
  def acknowledge(host_id, command_id) when is_binary(host_id) and is_integer(command_id) do
    with {:ok, command} <- CommandStream.ack(host_id, command_id) do
      :ok = record_delivered(command)
      {:ok, command}
    end
  end

  defp record_delivered(%{type: "answer", run_id: run_id, question_id: question_id}), do: RunStore.put_answer_delivered(run_id, question_id)

  defp record_delivered(%{type: "run.steer", run_id: run_id, steer: steer}),
    do: Steer.record(steer, run_id, %{how: "next_turn", at: DateTime.to_iso8601(DateTime.utc_now())})

  defp record_delivered(_command), do: :ok

  defp send_undelivered_answers(host_id) do
    case RunStore.list_run_specs() do
      {:error, reason} ->
        Logger.warning("Answers to the runs on host #{host_id} were not sent on its connect: the runs on hosts could not be read reason=#{inspect(reason)}")

      specs ->
        send_undelivered_answers(host_id, specs)
    end

    :ok
  end

  defp send_undelivered_answers(host_id, specs) do
    for %{host_id: ^host_id, run_id: run_id, ticket: ticket} <- specs,
        delivered = RunStore.get_answers_delivered(run_id),
        question <- answered(ticket, run_id),
        question.id not in delivered do
      {:ok, _id} = send_answer(host_id, run_id, question.id, answer_of(question))
    end

    :ok
  end

  # The questions run `run_id` asked at a step that the Director answered.
  defp answered(%{repo_key: repo_key, issue_id: issue_id}, run_id) do
    {:ticket, repo_key, issue_id}
    |> Questions.answered()
    |> Enum.filter(&(is_binary(&1.step) and match?(%{run_id: ^run_id}, &1.asked_by)))
  end
end
