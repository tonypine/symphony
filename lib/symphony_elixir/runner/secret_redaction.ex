defmodule SymphonyElixir.Runner.SecretRedaction do
  @moduledoc """
  Takes the values of a run's secrets out of what goes to the ticket. An app may print a secret it
  was given, and the runner's sandbox holds what it printed, so every file a QA pass keeps and every
  file the ledger tool attaches passes here, wherever it lies and whoever wrote it: the app's log, a
  copy of it and a transcript that quotes it alike.

  A value is found as it is, or as JSON writes it inside a string. One that was encoded, cut in two
  or drawn in a picture is not, nor is one inside a compressed file.
  """

  alias SymphonyElixir.Artifacts.Store

  @redacted "[redacted]"

  @doc "The values to take out: those `read_secret` holds for `names`, the longest first, so one inside another leaves no rest."
  @spec values([String.t()], (String.t() -> String.t() | nil)) :: [String.t()]
  def values(names, read_secret) do
    names
    |> Enum.map(read_secret)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.flat_map(&[&1, in_json(&1)])
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  defp in_json(value) do
    case Jason.encode(value) do
      {:ok, quoted} -> binary_part(quoted, 1, byte_size(quoted) - 2)
      {:error, _no_text} -> value
    end
  end

  @doc "`text` with each of `values` replaced."
  @spec redact(binary(), [String.t()]) :: binary()
  def redact(text, values), do: Enum.reduce(values, text, &String.replace(&2, &1, @redacted))

  @doc "A file's `bytes` with each of `values` replaced; a picture's as they are, since a change in them breaks it."
  @spec redact_file(binary(), [String.t()]) :: binary()
  def redact_file(bytes, values) do
    if String.starts_with?(Store.sniff(bytes, ""), "image/"), do: bytes, else: redact(bytes, values)
  end
end
