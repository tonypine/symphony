defmodule SymphonyElixir.CommandOutput do
  @moduledoc """
  What a command printed, made small enough for an agent's prompt, a tool's answer or an event without
  losing where it began: a test tool may say what broke first and thousands of lines later only that
  something did, or the other way around. So a cut keeps the start and the end and says how many lines
  it left out between, and the whole output stays in a file the agent can read (`write_whole/3`).

  It reads nothing of any tool's format. A cut never leaves a part of one of the run's secrets
  (`SymphonyElixir.Runner.SecretRedaction`).
  """

  require Logger

  alias SymphonyElixir.Runner.{ReportBuffer, SecretRedaction}

  @left_out_line ~r/^\s*\[\.\.\. (\d+) lines? left out \.\.\.\]$/
  # What the line that says how many were left out may take.
  @left_out_line_max_bytes 64
  # The mark of a cut line, and the least of one worth showing.
  @cut_mark "…"
  @least_shown_bytes 16

  @doc """
  The first and the last lines of `text`, about half of `max_bytes` each, with a line between them that
  says how many were left out; `text` itself when it fits. A line too long for its half is cut, marked `…`.
  `text` is valid UTF-8.
  """
  @spec keep_head_and_tail(String.t(), pos_integer()) :: String.t()
  def keep_head_and_tail(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  def keep_head_and_tail(text, max_bytes) do
    half_bytes = div(max_bytes - @left_out_line_max_bytes, 2)
    {head, rest} = text |> String.split("\n") |> take_lines(half_bytes, half_bytes, &split_at_head/2, [])
    {tail, left_out} = rest |> Enum.reverse() |> take_lines(half_bytes, half_bytes, &split_at_tail/2, [])
    Enum.join(Enum.reverse(head) ++ left_out_line(left_out) ++ tail, "\n")
  end

  @doc "The first and the last of `lines`, `max_lines` in all with the line between them that says how many were left out."
  @spec keep_head_and_tail_lines([String.t()], non_neg_integer()) :: [String.t()]
  def keep_head_and_tail_lines(lines, max_lines) when length(lines) <= max_lines, do: lines
  # No room for a start, an end and the line between.
  def keep_head_and_tail_lines(lines, max_lines) when max_lines < 3, do: Enum.take(lines, -max_lines)

  def keep_head_and_tail_lines(lines, max_lines) do
    head_lines = div(max_lines - 1, 2)
    {head, rest} = Enum.split(lines, head_lines)
    {left_out, tail} = Enum.split(rest, head_lines + 1 - max_lines)
    head ++ left_out_line(left_out) ++ tail
  end

  @doc """
  Writes the whole `output` without the run's secrets to the file `name`, over an earlier one, in the
  folder the agent of the run `context` is of reads: the run's own (`answer_dir`, `agent_tmp_dir`), else the runner's on a
  host (its `report_buffer`'s), else the system's temp folder. Returns the file's path; nil when it
  could not, which is logged and fails nothing.
  """
  @spec write_whole(map(), String.t(), String.t()) :: Path.t() | nil
  def write_whole(context, name, output) do
    path = Path.join(folder(context), name)

    with {:ok, bytes} <- SecretRedaction.redact_file(output, :text),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, bytes) do
      path
    else
      {:error, reason} ->
        Logger.warning("Could not write a command's whole output to #{path}: #{inspect(reason)}")
        nil
    end
  end

  @doc "A tool's `answer` with where the whole `output` is (`whole_output`), written for the call as `write_whole/3` does."
  @spec put_whole_output(map(), map(), String.t()) :: map()
  def put_whole_output(answer, context, output) do
    # Each call's own file: an earlier call's answer still names its own.
    case write_whole(context, "symphony-tool-output-#{System.unique_integer([:positive])}.log", output) do
      nil -> answer
      path -> Map.put(answer, "whole_output", say_where_whole_output_is(path))
    end
  end

  @doc "Where the whole output is, as an agent is told it."
  @spec say_where_whole_output_is(Path.t()) :: String.t()
  def say_where_whole_output_is(path), do: "The whole output is in #{path}."

  defp folder(%{answer_dir: folder}) when is_binary(folder), do: folder
  defp folder(%{agent_tmp_dir: folder}) when is_binary(folder), do: folder
  defp folder(%{report_buffer: buffer}) when buffer != nil, do: ReportBuffer.directory(buffer)
  defp folder(_context), do: System.tmp_dir!()

  # Takes lines while they fit in `room_bytes`, then what fits of one that would not fit in an empty half
  # either: what is left of it stays with the rest as `{:cut, text}`. The lines never run out: a text that is
  # cut is longer than both halves.
  defp take_lines([line | rest] = lines, room_bytes, half_bytes, split, kept) do
    size = byte_size(text_of(line)) + 1

    cond do
      size <= room_bytes ->
        take_lines(rest, room_bytes - size, half_bytes, split, [text_of(line) | kept])

      size > half_bytes and room_bytes > @least_shown_bytes ->
        {shown, left} = split.(text_of(line), room_bytes - byte_size(@cut_mark) - 1)
        {[shown | kept], [{:cut, left} | rest]}

      true ->
        {kept, lines}
    end
  end

  defp text_of({:cut, text}), do: text
  defp text_of(line), do: line

  defp split_at_head(line, max_bytes) do
    characters = line |> binary_part(0, max_bytes) |> drop_partial_character() |> String.length()
    shown = SecretRedaction.first_characters(line, characters)
    {shown <> @cut_mark, binary_part(line, byte_size(shown), byte_size(line) - byte_size(shown))}
  end

  defp split_at_tail(line, max_bytes) do
    shown = line |> SecretRedaction.last_bytes(max_bytes) |> drop_partial_start()
    {@cut_mark <> shown, binary_part(line, 0, byte_size(line) - byte_size(shown))}
  end

  defp drop_partial_character(bytes), do: if(String.valid?(bytes), do: bytes, else: bytes |> binary_part(0, byte_size(bytes) - 1) |> drop_partial_character())
  defp drop_partial_start(bytes), do: if(String.valid?(bytes), do: bytes, else: bytes |> binary_part(1, byte_size(bytes) - 1) |> drop_partial_start())

  defp left_out_line(left_out) do
    case left_out |> Enum.map(&count_lines/1) |> Enum.sum() do
      0 -> []
      1 -> ["[... 1 line left out ...]"]
      count -> ["[... #{count} lines left out ...]"]
    end
  end

  # A line an earlier cut left counts as the lines it stands for; a cut line says itself that it is.
  defp count_lines({:cut, _text}), do: 0

  defp count_lines(line) do
    case Regex.run(@left_out_line, line) do
      [_line, count] -> String.to_integer(count)
      nil -> 1
    end
  end
end
