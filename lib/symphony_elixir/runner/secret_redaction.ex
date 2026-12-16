defmodule SymphonyElixir.Runner.SecretRedaction do
  @moduledoc """
  Takes the values of a run's secrets out of what goes to the ticket. An app or a check may print a
  secret it was given, and the runner's sandbox holds what it printed, so all of it passes here,
  wherever it lies and whoever wrote it: every file the run keeps (the files of a QA pass, the steps'
  outputs, the transcripts), every file the ledger tool attaches, the text of every report
  (`SymphonyElixir.Runner.ReportBuffer`) and of every call of a tool Symphony answers.

  A value is found without the blanks around it, as it is or as JSON writes it inside a string (twice
  over, for a transcript that quotes a JSON file), and each line of a value of several lines on its
  own. A value, or a line of one, under 6 bytes is not looked for: a word as short as `true` is in
  any text (`too_short/2` names those secrets, which the ticket is told). Nor is a value found that was
  encoded, cut in two or drawn in a picture, or one inside a compressed file.

  Only a text can have a value taken out: another length breaks any other file, so one that holds a
  value is refused (`redact_file/2`).
  """

  @redacted "[redacted]"
  @shortest 6
  @not_text "it holds the value of one of the run's secrets, which cannot be taken out of a file that is not text"

  @doc "The texts to take out: every form of the values `read_secret` holds for `names`."
  @spec values([String.t()], (String.t() -> String.t() | nil)) :: [String.t()]
  def values(names, read_secret) do
    for name <- names, value = trimmed(read_secret.(name)), text <- [value | String.split(value, ["\r\n", "\n"])], form <- forms(String.trim(text)), uniq: true, do: form
  end

  @doc "The secrets of `names` whose value is too short to be taken out of a text."
  @spec too_short([String.t()], (String.t() -> String.t() | nil)) :: [String.t()]
  def too_short(names, read_secret) do
    short? = fn value -> value not in [nil, ""] and byte_size(value) < @shortest end
    for name <- names, short?.(trimmed(read_secret.(name))), uniq: true, do: name
  end

  defp trimmed(nil), do: nil
  defp trimmed(value), do: String.trim(value)

  defp forms(text) when byte_size(text) < @shortest, do: []
  defp forms(text), do: [text, in_json(text), text |> in_json() |> in_json()]

  defp in_json(value) do
    case Jason.encode(value) do
      {:ok, quoted} -> binary_part(quoted, 1, byte_size(quoted) - 2)
      {:error, _no_text} -> value
    end
  end

  @doc "`text` with each of `values` replaced: all are looked for in the text as it came, and what several cover goes as one."
  @spec redact(binary(), [String.t()]) :: binary()
  def redact(text, values) do
    case found(text, values) do
      [] -> text
      spans -> spans |> Enum.sort() |> merged() |> replaced(text)
    end
  end

  defp found(text, values) do
    if holds?(text, values), do: Enum.flat_map(values, &:binary.matches(text, &1)), else: []
  end

  defp holds?(_text, []), do: false
  defp holds?(text, values), do: :binary.match(text, values) != :nomatch

  defp merged([{start, length}, {next, next_length} | rest]) when next <= start + length, do: merged([{start, max(length, next + next_length - start)} | rest])
  defp merged([span | rest]), do: [span | merged(rest)]
  defp merged([]), do: []

  defp replaced(spans, text) do
    {pieces, from} =
      Enum.map_reduce(spans, 0, fn {start, length}, from ->
        {[binary_part(text, from, start - from), @redacted], start + length}
      end)

    IO.iodata_to_binary([pieces, binary_part(text, from, byte_size(text) - from)])
  end

  @doc "`document`, as JSON decodes it, with each of `values` replaced in its texts."
  @spec redact_document(term(), [String.t()]) :: term()
  def redact_document(text, values) when is_binary(text), do: redact(text, values)
  def redact_document(list, values) when is_list(list), do: Enum.map(list, &redact_document(&1, values))
  def redact_document(%{} = map, values), do: Map.new(map, fn {key, value} -> {key, redact_document(value, values)} end)
  def redact_document(other, _values), do: other

  @doc "A file's `bytes` with each of `values` replaced, or why it cannot go: it holds one, and is not a text."
  @spec redact_file(binary(), [String.t()]) :: {:ok, binary()} | {:error, String.t()}
  def redact_file(bytes, values) do
    cond do
      not holds?(bytes, values) -> {:ok, bytes}
      text?(bytes) -> {:ok, redact(bytes, values)}
      true -> {:error, @not_text}
    end
  end

  # A PDF may be plain text throughout, with the place of each of its parts written in it.
  defp text?(bytes), do: String.valid?(bytes) and :binary.match(bytes, <<0>>) == :nomatch and not String.starts_with?(bytes, "%PDF-")
end
