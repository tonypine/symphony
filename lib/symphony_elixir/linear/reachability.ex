defmodule SymphonyElixir.Linear.Reachability do
  @moduledoc """
  Whether Linear can be reached, from the outcome of Symphony's own requests to it.

  A request to an address nothing answers at waits its whole connect timeout. While Linear is out of
  reach every caller would pay that wait, a run's step or a Conductor's turn included, to learn what the
  request before it learned. So once two requests in a row got no answer, Linear requests are refused at
  once, with the last one's error, and one goes through every half minute: the first that Linear answers,
  whatever it answers, opens the way again.

  A rate limit is an answer: `SymphonyElixir.Linear.RateLimit` handles it.
  """

  @key {__MODULE__, :atomics}
  @last_error_key {__MODULE__, :last_error}
  @unanswered_index 1
  @refused_until_index 2
  @slots 2
  # One lost answer is common (a kept connection the other side closed) and says nothing about the next.
  @unanswered_to_refuse 2
  # Longer than a request that gets no answer takes, so one request at a time finds out.
  @refusal_ms 30_000

  @doc """
  `:ok` when a request may go to Linear, else the error the last unanswered one ended with. Once the
  refusal is over, one caller gets `:ok` and the others go on being refused until it knows.
  """
  @spec check(integer()) :: :ok | {:error, {:linear_api_request, Exception.t()}}
  def check(now_ms) when is_integer(now_ms) do
    ref = ref()

    case :atomics.get(ref, @refused_until_index) do
      0 -> :ok
      refused_until_ms when refused_until_ms > now_ms -> refused()
      refused_until_ms -> claim_request(ref, refused_until_ms, now_ms)
    end
  end

  @doc false
  @spec claim_request_for_test(integer(), integer()) :: :ok | {:error, {:linear_api_request, Exception.t()}}
  def claim_request_for_test(refused_until_ms, now_ms), do: claim_request(ref(), refused_until_ms, now_ms)

  @doc "Records that Linear answered. `:reachable_again` when its requests were being refused."
  @spec record_answer() :: :ok | :reachable_again
  def record_answer do
    ref = ref()
    :atomics.put(ref, @unanswered_index, 0)
    if :atomics.exchange(ref, @refused_until_index, 0) == 0, do: :ok, else: :reachable_again
  end

  @doc "Records a request that got no answer. `:unreachable` when requests are refused from now on."
  @spec record_no_answer(Exception.t(), integer()) :: :ok | :unreachable
  def record_no_answer(error, now_ms) when is_exception(error) and is_integer(now_ms) do
    ref = ref()

    if :atomics.add_get(ref, @unanswered_index, 1) >= @unanswered_to_refuse do
      :persistent_term.put(@last_error_key, error)
      refuse(ref, now_ms)
    else
      :ok
    end
  end

  @doc false
  @spec reset() :: :ok
  def reset do
    _ = :persistent_term.erase(@key)
    _ = :persistent_term.erase(@last_error_key)
    :ok
  end

  # Only the request that starts the refusal changes it: the ones after it are already refused, or are
  # the one let through, which held the others back when it left.
  defp refuse(ref, now_ms) do
    case :atomics.compare_exchange(ref, @refused_until_index, 0, now_ms + @refusal_ms) do
      :ok -> :unreachable
      _refused_until_ms -> :ok
    end
  end

  defp claim_request(ref, refused_until_ms, now_ms) do
    case :atomics.compare_exchange(ref, @refused_until_index, refused_until_ms, now_ms + @refusal_ms) do
      :ok -> :ok
      _changed -> check(now_ms)
    end
  end

  defp refused, do: {:error, {:linear_api_request, :persistent_term.get(@last_error_key)}}

  defp ref do
    case :persistent_term.get(@key, nil) do
      nil ->
        ref = :atomics.new(@slots, signed: true)
        :persistent_term.put(@key, ref)
        ref

      ref ->
        ref
    end
  end
end
