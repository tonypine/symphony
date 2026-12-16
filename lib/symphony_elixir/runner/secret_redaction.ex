defmodule SymphonyElixir.Runner.SecretRedaction do
  @moduledoc """
  Takes the values of a run's secrets out of what goes to the ticket. An app may print a secret it
  was given, and the runner's sandbox holds what it printed, so every file a QA pass keeps and every
  file the ledger tool attaches passes here, wherever it lies and whoever wrote it: the app's log, a
  copy of it and a transcript that quotes it alike.

  A value is found without the blanks around it, as it is or as JSON writes it inside a string (twice
  over, for a transcript that quotes a JSON file), and each line of a value of several lines on its
  own. A value, or a line of one, under 6 bytes is not looked for: a word as short as `true` is in any text. Nor is a value found that was
  encoded, cut in two or drawn in a picture, or one inside a compressed file.
  """

  alias SymphonyElixir.Artifacts.Store

  @redacted "[redacted]"
  @shortest 6

  @doc "The texts to take out: every form of the values `read_secret` holds for `names`."
  @spec values([String.t()], (String.t() -> String.t() | nil)) :: [String.t()]
  def values(names, read_secret) do
    for name <- names, value = trimmed(read_secret.(name)), text <- [value | String.split(value, ["\r\n", "\n"])], form <- forms(String.trim(text)), uniq: true, do: form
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
    {pieces, from} = Enum.map_reduce(spans, 0, fn {start, length}, from -> {[binary_part(text, from, start - from), @redacted], start + length} end)
    IO.iodata_to_binary([pieces, binary_part(text, from, byte_size(text) - from)])
  end

  @doc "A file's `bytes` with each of `values` replaced; a picture's as they are, since a change in them breaks it."
  @spec redact_file(binary(), [String.t()]) :: binary()
  def redact_file(bytes, values) do
    if String.starts_with?(Store.sniff(bytes, ""), "image/"), do: bytes, else: redact(bytes, values)
  end
end
