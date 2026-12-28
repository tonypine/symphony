defmodule SymphonyElixir.TicketFiles.ReadableCopy do
  @moduledoc """
  A page attached to a ticket, made readable as text. A prototype is written to be opened in a browser: its
  pictures and fonts are often embedded in it, hundreds of kilobytes on one line, and its styles and its
  markup run together, so a reader that prints or searches it gets the data in place of the page.

  `write_beside/1` puts a copy beside such a file, `name.readable.html` for `name.html`: each embedded file
  is named by its type and size in place of its bytes, and each style rule and tag has a line of its own.
  It is for reading and searching; the file itself is the one to open in a browser.
  """

  require Logger

  @extensions ~w(.html .htm .svg .css)
  # An embedded file shorter than this is no trouble to read past.
  @embedded ~r|data:([a-z0-9.+/-]+)(?:;[a-z0-9=._-]+)*;base64,([A-Za-z0-9+/=]{200,}+)|i
  # Data a script holds on its own, such as a page it decodes.
  @encoded ~r|[A-Za-z0-9+/]{2000,}+=*|
  @style ~r{(<style[^>]*>)(.*?)(</style>)}is
  @script_or_style ~r{(<(?:script|style)\b.*?</(?:script|style)>)}is

  @doc """
  Writes the readable copy of the file at `path` beside it, read-only, when it embeds files and no file has
  the copy's name. One that can't be written is logged: the file itself is there all the same.
  """
  @spec write_beside(Path.t()) :: :ok
  def write_beside(path) do
    copy = path(path)

    with true <- page?(path) and not File.exists?(copy),
         {:ok, text} <- File.read(path),
         true <- String.valid?(text) and (Regex.match?(@embedded, text) or Regex.match?(@encoded, text)),
         :ok <- File.write(copy, readable(text, extension(path))),
         :ok <- File.chmod(copy, 0o444) do
      :ok
    else
      {:error, reason} -> Logger.warning("No readable copy of #{inspect(path)}: #{:file.format_error(reason)}")
      false -> :ok
    end
  end

  @doc "Whether the file at `path` is of a kind that gets a readable copy when it embeds files."
  @spec page?(Path.t()) :: boolean()
  def page?(path), do: extension(path) in @extensions

  @doc "Where the readable copy of the file at `path` goes."
  @spec path(Path.t()) :: Path.t()
  def path(path), do: Path.rootname(path) <> ".readable" <> Path.extname(path)

  defp extension(path), do: path |> Path.extname() |> String.downcase()

  defp readable(text, extension) do
    text = Regex.replace(@embedded, text, fn _whole, type, data -> "data:#{type} (#{kilobytes(data)} KB left out)" end)
    text = Regex.replace(@encoded, text, &"(#{kilobytes(&1)} KB of base64 left out)")
    if extension == ".css", do: rules_on_lines(text), else: page_on_lines(text)
  end

  defp kilobytes(base64), do: base64 |> byte_size() |> Kernel.*(3) |> div(4) |> Kernel./(1024) |> ceil()

  defp page_on_lines(text) do
    @script_or_style
    |> Regex.split(text, include_captures: true)
    |> Enum.map_join(&part_on_lines/1)
  end

  defp part_on_lines(part) do
    cond do
      part =~ ~r{^<style\b}i -> Regex.replace(@style, part, &style_on_lines/4)
      part =~ ~r{^<script\b}i -> part
      true -> String.replace(part, ~r{>[ \t]*<(?!/)}, ">\n<")
    end
  end

  defp style_on_lines(_whole, open, rules, close), do: open <> "\n" <> rules_on_lines(rules) <> "\n" <> close

  defp rules_on_lines(rules), do: String.replace(rules, ~r/\}[ \t]*(?=\S)/, "}\n")
end
