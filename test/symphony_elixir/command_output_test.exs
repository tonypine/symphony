defmodule SymphonyElixir.CommandOutputTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.CommandOutput

  defp numbered(range), do: Enum.map_join(range, "\n", &"line #{&1}")
  defp left_out(text), do: for([_line, count] <- Regex.scan(~r/\[\.\.\. (\d+) lines? left out \.\.\.\]/, text), do: String.to_integer(count))

  test "a long output keeps its first and last lines whole, and says how many it left out between" do
    text = numbered(1..600)
    cut = CommandOutput.keep_head_and_tail(text, 1_000)
    lines = String.split(cut, "\n")

    assert byte_size(cut) <= 1_000
    assert String.starts_with?(cut, "line 1\nline 2\n")
    assert String.ends_with?(cut, "\nline 599\nline 600")
    assert left_out(cut) == [600 - (length(lines) - 1)]
    assert Enum.all?(lines, &(&1 =~ ~r/^line \d+$/ or &1 =~ "left out"))

    assert CommandOutput.keep_head_and_tail(text, byte_size(text)) == text
  end

  test "an output cut again still counts every line that is gone" do
    once = 1..600 |> numbered() |> CommandOutput.keep_head_and_tail(4_000)
    twice = CommandOutput.keep_head_and_tail(once, 1_000)
    assert [gone] = left_out(twice)
    assert gone + length(String.split(twice, "\n")) - 1 == 600
  end

  test "a line too long for its half is cut at whole characters and marked, at either end" do
    one_line = "first " <> String.duplicate("é", 5_000) <> " last"
    cut = CommandOutput.keep_head_and_tail(one_line, 1_001)
    assert byte_size(cut) <= 1_001
    assert String.valid?(cut)
    assert [head, tail] = String.split(cut, "\n")
    assert String.starts_with?(head, "first é") and String.ends_with?(head, "é…")
    assert String.starts_with?(tail, "…é") and String.ends_with?(tail, "é last")

    between = CommandOutput.keep_head_and_tail("a\n" <> one_line <> "\nb\n" <> one_line <> "\nc", 1_000)
    assert left_out(between) == [1]
    assert String.starts_with?(between, "a\nfirst") and String.ends_with?(between, "last\nc")
  end

  test "lines are cut by their number, the last one alone when there is room for no more" do
    lines = Enum.map(1..100, &"line #{&1}")
    assert CommandOutput.keep_head_and_tail_lines(lines, 100) == lines
    assert CommandOutput.keep_head_and_tail_lines(lines, 6) == ["line 1", "line 2", "[... 95 lines left out ...]", "line 98", "line 99", "line 100"]
    assert CommandOutput.keep_head_and_tail_lines(Enum.take(lines, 4), 3) == ["line 1", "[... 2 lines left out ...]", "line 4"]
    assert CommandOutput.keep_head_and_tail_lines(lines, 1) == ["line 100"]
    assert CommandOutput.keep_head_and_tail_lines(lines, 0) == []
  end

  test "the whole output goes to a file in the run's own folder, over an earlier one; one that cannot be written is logged" do
    folder = Path.join(System.tmp_dir!(), "command-output-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(folder) end)

    path = Path.join(folder, "out.log")
    assert CommandOutput.write_whole(%{answer_dir: folder}, "out.log", "earlier") == path
    assert CommandOutput.write_whole(%{answer_dir: nil, agent_tmp_dir: folder}, "out.log", numbered(1..600)) == path
    assert File.read!(path) == numbered(1..600)
    assert CommandOutput.say_where_whole_output_is(path) == "The whole output is in #{path}."

    # The file stands where the folder would be.
    assert capture_log(fn -> assert CommandOutput.write_whole(%{answer_dir: path}, "out.log", "x") == nil end) =~ "Could not write a command's whole output"
  end
end
