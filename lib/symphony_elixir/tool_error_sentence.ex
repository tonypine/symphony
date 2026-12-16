defmodule SymphonyElixir.ToolErrorSentence do
  @moduledoc """
  A failed tool call of an agent, in one plain sentence a person reads: the reason the transcript's
  result line carries (`SymphonyElixir.PhaseSteps.Transcript`), beside what the tool said, which
  stays whole as the line's text.

  The sibling of `SymphonyElixir.ErrorSentence` for what an agent's tool answers, not for what
  Symphony stores. It reads the tool's name and its output alone:

    * A command (`Bash`) that exited non-zero reads as the first short line of what it printed
      ("mix not found"), or as nothing (nil) when it printed none: the agent's own command failing is
      a normal part of its work, and its exit code says nothing the failure mark does not.
    * A Symphony tool answers `{"error": {...}}`: its `message` when it has one, else the sentence
      `ErrorSentence` gives its `code`, the tag of the error it wraps.
    * A tool of the agent's harness answers `<tool_use_error>…</tool_use_error>`: the first sentence
      inside it.

  Any other output reads `unknown_sentence/0`. The sentence names the reason only, never JSON or an
  Elixir term, and is never longer than `ErrorSentence.max_length/0`.
  """

  alias SymphonyElixir.ErrorSentence
  alias SymphonyElixir.Runner.SecretRedaction

  @unknown_sentence "The tool failed."
  @no_pull_request "No pull request for this branch yet."
  @own_code "Symphony's tool hit an error in its own code."
  @commands ~w(bash shell)
  @short_line_chars 80
  # A Symphony tool's message before every error had its sentence: it says nothing.
  @empty_messages ["Dynamic tool execution failed."]

  @doc "The sentence for an output `describe/2` has no words for."
  @spec unknown_sentence() :: String.t()
  def unknown_sentence, do: @unknown_sentence

  @doc """
  The tool `tool` failed answering `output`: why, in one sentence of at most
  `ErrorSentence.max_length/0` characters (see the moduledoc).
  """
  @spec describe(String.t() | nil, String.t() | nil) :: String.t() | nil
  def describe(tool, output) do
    output = if is_binary(output), do: String.trim(output), else: ""

    case tool |> command?() |> sentence(output) do
      nil -> nil
      sentence -> bound(sentence)
    end
  end

  defp command?(tool) when is_binary(tool), do: String.downcase(tool) in @commands
  defp command?(_tool), do: false

  defp sentence(true, output) do
    cond do
      output =~ ~r/\AExit code \d+/ -> output |> String.split("\n") |> Enum.drop(1) |> short_line()
      output =~ ~r/\ACommand timed out/i -> "Took longer than its time limit."
      true -> tool_sentence(output)
    end
  end

  defp sentence(false, output), do: tool_sentence(output)

  # The first line of a command's output a person reads at a glance: words, not a brace or a dump.
  defp short_line(lines) do
    Enum.find_value(lines, fn line ->
      line = String.trim(line)
      if String.length(line) in 1..@short_line_chars and line =~ ~r/[[:alpha:]]{2,}.*\s.*[[:alpha:]]{2,}/u, do: line
    end)
  end

  defp tool_sentence("Internal MCP handler error" <> _rest), do: @own_code

  defp tool_sentence(output) do
    with nil <- harness_error(output),
         nil <- symphony_error(output) do
      @unknown_sentence
    end
  end

  # Claude's own tools: `<tool_use_error>Error: No such tool available: x</tool_use_error>`.
  defp harness_error(output) do
    case Regex.run(~r/<tool_use_error>(.*?)(?:<\/tool_use_error>|\z)/s, output) do
      [_whole, inner] ->
        case inner |> String.trim() |> String.replace_prefix("Error: ", "") do
          "No such tool available: " <> name -> "No tool named #{String.trim(name)} in this run."
          text -> first_sentence(text)
        end

      nil ->
        nil
    end
  end

  defp symphony_error(output) do
    case Jason.decode(output) do
      {:ok, %{"error" => %{} = error}} -> error_sentence(error)
      _other -> nil
    end
  end

  defp error_sentence(%{"message" => message}) when is_binary(message) and message not in @empty_messages and message != "",
    do: first_sentence(message)

  defp error_sentence(%{"code" => code} = error) when is_binary(code) do
    cond do
      Enum.any?([code, Map.get(error, "reason")], &(is_binary(&1) and &1 =~ "no pull requests found")) -> @no_pull_request
      tag = tag(code) -> known(ErrorSentence.describe(tag))
      true -> nil
    end
  end

  defp error_sentence(_error), do: nil

  # The atom a code names, as itself ("gh_failed") or as an inspected term ("{:gh_failed, …}").
  defp tag(code) do
    case Regex.run(~r/\A\{?:?([a-z_][a-zA-Z0-9_]*)/, code) do
      [_whole, name] -> existing_atom(name)
      nil -> nil
    end
  end

  defp existing_atom(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  defp known(sentence), do: if(sentence == ErrorSentence.unknown_reason_sentence(), do: nil, else: sentence)

  # The text up to its first sentence's end, on one line, its backticks dropped.
  defp first_sentence(text) do
    text = text |> String.replace("`", "") |> String.replace(~r/\s+/, " ") |> String.trim()

    case Regex.run(~r/\A.*?[.!?](?=\s|\z)/, text) do
      [first] -> first
      nil -> text
    end
  end

  defp bound(sentence) do
    max = ErrorSentence.max_length()
    if String.length(sentence) > max, do: SecretRedaction.first_characters(sentence, max - 1) <> "…", else: sentence
  end
end
