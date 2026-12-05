defmodule SymphonyElixir.RemoteRuns.Control do
  @moduledoc """
  What Symphony sends down a host's command stream to the runs placed on it. Each command is
  published on the host's Phoenix.PubSub topic, `host_commands:<host_id>` (`topic/1`), which the
  host's command stream subscribes to and delivers to the host agent.

  An answer to a run's question is `{:answer, run_id, question_id, answer}`, with `answer` the
  Director's text, the option it picked (by number, nil for words of their own) and that option's
  label (`SymphonyElixir.RemoteRuns.RunQuestions.send_answer/1` publishes it).
  """

  @pubsub SymphonyElixir.PubSub

  @typedoc "An answer as a run receives it."
  @type answer :: %{text: String.t(), option: pos_integer() | nil, label: String.t() | nil}

  @doc "The PubSub topic of `host_id`'s command stream."
  @spec topic(String.t()) :: String.t()
  def topic(host_id) when is_binary(host_id), do: "host_commands:" <> host_id

  @doc "Publishes the answer to run `run_id`'s question `question_id` on `host_id`'s command stream."
  @spec publish_answer(String.t(), String.t(), String.t(), answer()) :: :ok | {:error, term()}
  def publish_answer(host_id, run_id, question_id, answer) when is_binary(run_id) and is_binary(question_id) and is_map(answer) do
    Phoenix.PubSub.broadcast(@pubsub, topic(host_id), {:answer, run_id, question_id, answer})
  end
end
