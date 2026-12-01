defmodule SymphonyElixir.TestRunner.ExUnit do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of an Elixir project (`mix.exs`): `mix test <files>`, its
  test files under `test/` ending in `_test.exs`, and a reader of the text ExUnit prints, since it
  writes no JUnit report without an extra dependency.

  The reader (`parse/1`) takes ExUnit's text, colours removed. A failure is the numbered block
  ExUnit prints (`  1) test name (Module)`, then its `file:line`), kept to its assertion or error
  lines and the stacktrace lines of the project's own files (`lib/`, `test/`), at most
  #{20} lines. The counts are the summary line's (`1 doctest, 10 tests, 2 failures, 1 excluded`):
  a doctest or a property counts as a test, and an invalid test (its `setup_all` failed) as a
  failure.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  @failure_line_limit 20
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/
  @failure_header ~r/^ {2}\d+\) (.+)$/
  @location ~r/^\s+(\S+:\d+)\s*$/
  @summary ~r/^(?:\d+ \w+, )*\d+ failures?(?:, \d+ \w+)*$/
  @finished ~r/^Finished in (\d+(?:\.\d+)?) seconds?/

  @impl true
  def name, do: "ExUnit"

  @impl true
  def project?(dir), do: File.regular?(Path.join(dir, "mix.exs"))

  @impl true
  def test_file?(path), do: String.starts_with?(path, "test/") and String.ends_with?(path, "_test.exs")

  @impl true
  def command(files, _report_path), do: ["mix", "test" | files]

  @impl true
  def read_results(%{output: output}) do
    case parse(output) do
      {nil, _failures, _duration_ms} -> :none
      {counts, failures, duration_ms} -> {:ok, {counts, failures, duration_ms}}
    end
  end

  @doc """
  What ExUnit's `output` says: the counts of its last summary line (nil when it printed none, as
  after a compile error or a crash), every numbered failure, and the `Finished in` time in
  milliseconds (nil when it printed none).
  """
  @spec parse(String.t()) :: {SymphonyElixir.TestRunner.Adapter.counts() | nil, [SymphonyElixir.TestRunner.Adapter.failure()], non_neg_integer() | nil}
  def parse(output) when is_binary(output) do
    lines = output |> String.replace(@ansi, "") |> String.split(["\r\n", "\n"])
    {counts(lines), failures(lines), duration_ms(lines)}
  end

  # The last summary line, as ExUnit counts it: every test (`tests`, `doctests`, `properties`)
  # passed unless it failed, was invalid, skipped or excluded.
  defp counts(lines) do
    case lines |> Enum.map(&String.trim/1) |> Enum.filter(&Regex.match?(@summary, &1)) |> List.last() do
      nil -> nil
      line -> line |> summary_numbers() |> counts_from_summary()
    end
  end

  defp summary_numbers(line) do
    for [number, word] <- Regex.scan(~r/(\d+) (\w+)/, line, capture: :all_but_first), reduce: %{} do
      numbers -> Map.update(numbers, summary_word(word), String.to_integer(number), &(&1 + String.to_integer(number)))
    end
  end

  defp summary_word(word) when word in ["failure", "failures"], do: :failures
  defp summary_word("excluded"), do: :excluded
  defp summary_word("invalid"), do: :invalid
  defp summary_word("skipped"), do: :skipped
  defp summary_word(_test_kind), do: :tests

  defp counts_from_summary(numbers) do
    [tests, failures, invalid, skipped, excluded] = Enum.map([:tests, :failures, :invalid, :skipped, :excluded], &Map.get(numbers, &1, 0))
    failed = failures + invalid

    %{passed: max(tests - failed - skipped - excluded, 0), failed: failed, skipped: skipped, excluded: excluded}
  end

  defp duration_ms(lines) do
    Enum.find_value(lines, fn line ->
      case Regex.run(@finished, line, capture: :all_but_first) do
        [seconds] -> seconds |> Float.parse() |> elem(0) |> Kernel.*(1000) |> round()
        nil -> nil
      end
    end)
  end

  defp failures(lines) do
    lines
    |> Enum.chunk_while(nil, &collect_failure/2, &finish_failures/1)
    |> Enum.map(&failure/1)
  end

  # A failure's block runs from its numbered header to the next header or the first line ExUnit
  # does not indent (its progress dots, `Finished in …`).
  defp collect_failure(line, block) do
    cond do
      Regex.match?(@failure_header, line) -> emit(block, [line])
      is_list(block) and (String.trim(line) == "" or String.starts_with?(line, "   ")) -> {:cont, [line | block]}
      true -> emit(block, nil)
    end
  end

  defp emit(nil, next), do: {:cont, next}
  defp emit(block, next), do: {:cont, Enum.reverse(block), next}

  defp finish_failures(nil), do: {:cont, nil}
  defp finish_failures(block), do: {:cont, Enum.reverse(block), nil}

  defp failure([header | body]) do
    [test] = Regex.run(@failure_header, header, capture: :all_but_first)
    body = Enum.drop_while(body, &(String.trim(&1) == ""))
    {location, body} = split_location(body)

    %{test: test, location: location, lines: reason_lines(body)}
  end

  defp split_location([first | rest] = body) do
    case Regex.run(@location, first, capture: :all_but_first) do
      [location] -> {location, rest}
      nil -> {nil, body}
    end
  end

  defp split_location([]), do: {nil, []}

  defp reason_lines(body) do
    {reason, stack} = body |> Enum.map(&dedent/1) |> Enum.split_while(&(String.trim(&1) != "stacktrace:"))
    own_frames = stack |> Enum.drop(1) |> Enum.filter(&own_frame?/1)
    stack = if own_frames == [], do: [], else: ["stacktrace:" | own_frames]

    (reason ++ stack)
    |> Enum.map(&String.trim_trailing/1)
    |> trim_blank_ends()
    |> Enum.take(@failure_line_limit)
  end

  defp dedent(line), do: Regex.replace(~r/^ {1,5}/, line, "")

  defp own_frame?(line) do
    frame = String.trim_leading(line)
    String.starts_with?(frame, "lib/") or String.starts_with?(frame, "test/")
  end

  defp trim_blank_ends(lines), do: lines |> Enum.drop_while(&(&1 == "")) |> Enum.reverse() |> Enum.drop_while(&(&1 == "")) |> Enum.reverse()
end
