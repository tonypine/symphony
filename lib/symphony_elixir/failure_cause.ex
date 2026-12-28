defmodule SymphonyElixir.FailureCause do
  @moduledoc """
  Why something failed, in words that go inside a caller's own sentence ("the ticket could not be read:
  Symphony's store is not running"): no capital added, no full stop, and never an Elixir term. What a
  failed step, an agent's tool, the runner or the Conductor tells a person or an agent carries it. The
  reason itself is logged whole (`failure_cause reason=…`).

    * A command that failed says how it ended and what it printed (`SymphonyElixir.GitHub.CiRefusal` for
      `gh` and git), never the command itself; so does an agent's process that exited.
    * What an HTTP service answered keeps its status, and Symphony's own refusal its message.
    * Any other error reads as its sentence (`SymphonyElixir.ErrorSentence`), else as its tag in words
      with the short texts and the numbers it carries.
  """

  require Logger

  alias SymphonyElixir.ErrorSentence
  alias SymphonyElixir.GitHub.CiRefusal
  alias SymphonyElixir.ToolNames

  @command_errors [:gh_failed, :git_failed, :gh_unavailable, :git_unavailable, :ci_log_unavailable, :no_failed_jobs]
  @max_text 500

  @doc "Why something failed with `reason`. A text reads as it is."
  @spec describe(term()) :: String.t()
  def describe(reason) when is_binary(reason), do: String.trim_trailing(reason, ".")

  def describe(reason) do
    Logger.warning("failure_cause reason=#{inspect(reason, limit: 20, printable_limit: 500)}")
    words(reason)
  end

  defp words(reason) when is_binary(reason), do: describe(reason)
  defp words({:error, reason}), do: words(reason)

  defp words(reason) when is_tuple(reason) and elem(reason, 0) in @command_errors do
    if CiRefusal.no_pull_request?(reason) do
      sentence_or_name(reason)
    else
      reason |> CiRefusal.sentence() |> describe()
    end
  end

  defp words({:agent_unreachable, detail}) when is_binary(detail), do: detail
  defp words({:relay_unanswered, :timeout}), do: "it gave no answer in the time it had"
  defp words({:relay_unanswered, :closed}), do: "it closed the connection before it answered"
  defp words({:relay_unanswered, reason}), do: "it gave no answer (#{words(reason)})"
  defp words({:relay_refused, status, body}) when is_binary(body), do: "it answered HTTP #{status}: #{body}"
  defp words({:symphony_unreachable, last_answer}), do: "Symphony could not be reached, and the wait for it ran out (last: #{words(last_answer)})"
  defp words({:status, status}), do: "it answered HTTP #{status}"
  defp words({:status, status, %{"error" => %{"message" => message}}}) when is_binary(message), do: "it answered HTTP #{status}: #{describe(message)}"
  defp words({:status, status, _body}), do: "it answered HTTP #{status}"
  defp words({:turn_failed, said}) when is_binary(said) and said != "", do: end_of(said)
  defp words({:turn_failed, %{"error" => %{"message" => said}}}) when is_binary(said), do: end_of(said)
  defp words({:turn_failed, %{"turn" => %{"error" => %{"message" => said}}}}) when is_binary(said), do: end_of(said)

  defp words({:command_timeout, %{command: command, timeout_ms: timeout_ms}}) when is_binary(command),
    do: "its call of #{ToolNames.source_name(command)} had not ended after #{ceil(timeout_ms / 60_000)} minutes"

  defp words({:qa_tool, code, message}) when is_binary(message), do: "#{code}: #{describe(message)}"
  defp words({_ended, _status, %{stderr: printed}} = reason) when is_binary(printed), do: with_text(sentence_or_name(reason), printed)
  defp words({_tag, %{message: message}} = reason) when is_binary(message), do: with_text(sentence_or_name(reason), message)

  defp words({tag, [first | _rest] = names}) when is_atom(tag) and (is_binary(first) or is_atom(first)),
    do: "#{ErrorSentence.name(tag)}: #{names |> Enum.filter(&(is_binary(&1) or is_atom(&1))) |> Enum.join("; ")}"

  defp words({tag, status, said}) when is_atom(tag) and is_integer(status) and is_binary(said), do: "#{ErrorSentence.name(tag)} #{status}: #{describe(said)}"
  defp words(%module{} = error) when module in [Req.TransportError, Req.HTTPError], do: Exception.message(error)
  defp words(%{__exception__: true}), do: "an error in Symphony's own code"

  defp words(reason) do
    posix = if is_atom(reason), do: reason |> :file.format_error() |> to_string(), else: "unknown"
    if String.starts_with?(posix, "unknown"), do: sentence_or_name(reason), else: posix
  end

  defp sentence_or_name(reason) do
    sentence = ErrorSentence.describe(reason)
    unknown? = sentence == ErrorSentence.unknown_reason_sentence()

    case wrapped(reason) do
      nil when unknown? -> ErrorSentence.name(reason)
      nil -> sentence |> describe() |> mid_sentence()
      inner when unknown? -> "#{ErrorSentence.name(reason)}: #{words(inner)}"
      # The error's sentence is the one of the error it wraps, which has more to say.
      inner -> if ErrorSentence.describe(inner) == sentence, do: words(inner), else: mid_sentence(describe(sentence))
    end
  end

  # The error another one was made from, or the atom that says which of its cases it is.
  defp wrapped(reason) when is_tuple(reason), do: reason |> Tuple.to_list() |> Enum.drop(1) |> Enum.find(&error?/1)
  defp wrapped(_reason), do: nil

  defp error?(value) when is_atom(value), do: value not in [nil, true, false]
  defp error?(value), do: is_tuple(value) or is_exception(value)

  # A sentence as part of another: its first letter small, unless it opens with a name.
  defp mid_sentence(sentence) do
    if sentence =~ ~r/\A(?:Symphony|GitHub|Linear)/, do: sentence, else: Regex.replace(~r/\A[A-Z](?=[a-z ])/, sentence, &String.downcase/1)
  end

  defp with_text(words, text) do
    if String.trim(text) == "", do: words, else: "#{words}: #{end_of(text)}"
  end

  # A long output's end is where a program says why it failed.
  defp end_of(text), do: text |> String.replace_invalid("?") |> String.trim() |> String.slice(-@max_text..-1//1) |> String.trim_trailing(".")
end
