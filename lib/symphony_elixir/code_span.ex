defmodule SymphonyElixir.CodeSpan do
  @moduledoc """
  Text as Markdown's inline code, whatever backticks it holds: the marks around it are one backtick
  more than its longest run of them, with a space inside where it opens or closes with one
  (CommonMark's code span), so a test's name is shown as its file writes it.
  """

  @doc "`text` as one inline code span."
  @spec of(String.t()) :: String.t()
  def of(text) when is_binary(text) do
    longest = ~r/`+/ |> Regex.scan(text) |> Enum.map(fn [run] -> byte_size(run) end) |> Enum.max(fn -> 0 end)
    marks = String.duplicate("`", longest + 1)
    space = if String.starts_with?(text, "`") or String.ends_with?(text, "`"), do: " ", else: ""
    marks <> space <> text <> space <> marks
  end
end
