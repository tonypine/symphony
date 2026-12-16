defmodule SymphonyElixir.TestRunner.ExUnit do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of ExUnit (`tool: exunit`): a reader of the text ExUnit
  prints, since it writes no JUnit report without an extra dependency.

  The reader (`parse/1`) takes ExUnit's text, colours removed. A failure is the numbered block
  ExUnit prints (`  1) test name (Module)`, then its `file:line`), kept to its assertion or error
  lines and the stacktrace lines of the project's own files (`lib/`, `test/`), at most
  #{20} lines. The counts are the summary line's (`1 doctest, 10 tests, 2 failures, 1 excluded`):
  a doctest or a property counts as a test, and an invalid test (its `setup_all` failed) as a
  failure. Elixir 1.19 leaves the excluded out of the tests and prints them apart (`3 tests,
  0 failures, 1 skipped (2 excluded)`).

  `mix cover.changed` runs several `mix test` and prints one such text of them all, with the test files
  that ran whole when it failed (`ran_lines/1`), and names the tests that were skipped or excluded (`not_run_line/1`), which
  ExUnit's own text does not.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner.{Adapter, ElixirTests}

  @failure_line_limit 20
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/
  @failure_header ~r/^ {2}\d+\) (.+)$/
  @location ~r/^\s+(\S+:\d+)\s*$/
  @summary ~r/^(?:\d+ \w+, )*\d+ failures?(?:, \d+ \w+)*(?: \(\d+ excluded\))?$/
  @every_file "every test file"
  @finished ~r/^Finished in (\d+(?:\.\d+)?) seconds?/

  @impl true
  def name, do: "exunit"

  @impl true
  def test_commands, do: ["mix test"]

  @impl true
  def read_results(%{output: output}) do
    case parse(output) do
      {nil, _failures, _duration_ms} -> :none
      {counts, failures, duration_ms} -> {:ok, {counts, failures, duration_ms}}
    end
  end

  # `mix cover.changed` names the files that ran whole. ExUnit prints its summary once every file ran, and then
  # ends with status 2 when a test failed; a run whose tests all passed ends with another when what follows them
  # failed (a coverage check). More than one summary is more than one run, of which another may have crashed.
  # A summary that counts more failures than are printed leaves one whose file is not known.
  @impl true
  def reached(%{output: output, exit_status: status}, file) do
    lines = output |> String.replace(@ansi, "") |> String.split(["\r\n", "\n"])
    named = for "ran: " <> ran <- lines, do: ran

    cond do
      not all_printed?(lines) -> %{file?: false, tests: []}
      named != [] -> if @every_file in named, do: :all, else: %{file?: file in named, tests: []}
      ended_whole?(lines, status) -> :all
      true -> %{file?: false, tests: []}
    end
  end

  defp ended_whole?(lines, status) do
    passed? = match?(%{failed: 0}, counts(lines))

    Enum.count(lines, &Regex.match?(@summary, String.trim(&1))) == 1 and (status == 2 or (passed? and status < 128)) and
      not Enum.any?(lines, &String.contains?(&1, "--max-failures reached"))
  end

  # The tests a failed `setup_all` made invalid are printed as one failure.
  defp all_printed?(lines) do
    numbers = lines |> summary_line() |> Kernel.||("") |> summary_numbers()
    Map.get(numbers, :invalid, 0) > 0 or Map.get(numbers, :failures, 0) <= length(failures(lines))
  end

  @doc "The lines that say which test files a run that failed ran whole, as `reached/2` reads them: `:all`, or their names."
  @spec ran_lines(:all | [String.t()]) :: [String.t()]
  def ran_lines(:all), do: ran_lines([@every_file])
  def ran_lines(files), do: Enum.map(files, &"ran: #{&1}")

  @impl true
  def tests_in(file, source) do
    case ElixirTests.read(source) do
      {:ok, tests} -> {:ok, %{select: [file], tests: tests}}
      :error -> :unknown
    end
  end

  # By line, as ExUnit does. A runner's own command that is not `mix test` (a coverage wrapper such as
  # `mix cover.changed`) checks more than the picked tests: they run with ExUnit's own.
  @impl true
  def pick(%{"run" => run}, file, %{tests: tests}) do
    template = if Regex.match?(~r/^(?:\S+=\S*\s+)*mix test\b(?!.*--cover\b).*\{files\}/, run), do: run, else: "mix test {files}"
    lines = tests |> Enum.map(& &1.line) |> Enum.uniq() |> Enum.join(":")
    {:ok, %{template: template, files: ["#{file}:#{lines}"], names: :none, arguments: []}}
  end

  @impl true
  def failed_test(%{test: failed, location: location}, _file, tests) do
    line = location && location |> String.split(":") |> List.last()
    Enum.find(tests, &(Integer.to_string(&1.line) == line and not doctest?(&1))) || Enum.find(tests, &String.starts_with?(failed, "test #{&1.name} ("))
  end

  # ExUnit places each failure where its test is declared: only one with no place is told by its name.
  @impl true
  def test_of?(%{location: nil} = failure, file, %{tests: tests}), do: failed_test(failure, file, tests) != nil
  def test_of?(_failure, _file, _read), do: false

  defp doctest?(test), do: String.ends_with?(test.name, "doctest") and test[:computed] == true

  @not_run ~r/^not run: (?<file>[^\s:]+)(?::(?<line>\d+): (?<name>.+))?$/m

  @impl true
  def tests_not_run(output) do
    for found <- Regex.scan(@not_run, String.replace(output, @ansi, ""), capture: :all_but_first) do
      case found do
        [file] -> %{file: file}
        [file, line, name] -> %{file: file, line: String.to_integer(line), name: name}
      end
    end
  end

  @doc "The line that names a test that did not run, as `tests_not_run/1` reads it."
  @spec not_run_line(Adapter.test_not_run()) :: String.t()
  def not_run_line(%{file: file, line: line, name: name}), do: "not run: #{file}:#{line}: #{String.replace(name, "\n", " ")}"
  def not_run_line(%{file: file}), do: "not run: #{file}"

  @doc """
  What ExUnit's `output` says: the counts of its last summary line (nil when it printed none, as
  after a compile error or a crash), every numbered failure, and the `Finished in` time in
  milliseconds (nil when it printed none).
  """
  @spec parse(String.t()) :: {Adapter.counts() | nil, [Adapter.failure()], non_neg_integer() | nil}
  def parse(output) when is_binary(output) do
    lines = output |> String.replace(@ansi, "") |> String.split(["\r\n", "\n"])
    {counts(lines), failures(lines), duration_ms(lines)}
  end

  # The last summary line, as ExUnit counts it: every test (`tests`, `doctests`, `properties`)
  # passed unless it failed, was invalid, skipped or excluded.
  defp counts(lines) do
    case summary_line(lines) do
      nil -> if "There are no tests to run" in lines, do: %{passed: 0, failed: 0, skipped: 0, excluded: 0}
      line -> line |> summary_numbers() |> counts_from_summary(String.contains?(line, "("))
    end
  end

  defp summary_line(lines), do: lines |> Enum.map(&String.trim/1) |> Enum.filter(&Regex.match?(@summary, &1)) |> List.last()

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

  defp counts_from_summary(numbers, excluded_apart?) do
    [tests, failures, invalid, skipped, excluded] = Enum.map([:tests, :failures, :invalid, :skipped, :excluded], &Map.get(numbers, &1, 0))
    failed = failures + invalid
    counted = if excluded_apart?, do: tests, else: tests - excluded

    %{passed: max(counted - failed - skipped, 0), failed: failed, skipped: skipped, excluded: excluded}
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
    location = location || setup_all_location(test, body)

    Adapter.in_file(%{test: test, location: location, lines: reason_lines(body)}, location && location |> String.split(":") |> hd())
  end

  # A failed `setup_all` names its module alone: its place is the module's own line of the stack.
  defp setup_all_location(test, body) do
    with [module] <- Regex.run(~r/^(\S+): failure on setup_all callback/, test, capture: :all_but_first) do
      own_line = ~r/^\s+(?:\(\S+ \S+\) )?(\S+\.exs:\d+): #{Regex.escape(module)}\./
      Enum.find_value(body, &with([place] <- Regex.run(own_line, &1, capture: :all_but_first), do: place))
    end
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
