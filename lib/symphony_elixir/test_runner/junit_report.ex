defmodule SymphonyElixir.TestRunner.JUnitReport do
  @moduledoc """
  Reads JUnit XML reports (`<testsuite>`, `<testcase>`, `<failure>`, `<error>`, `<skipped>`), the
  format most test runners write: Gradle, `swift test --xunit-output`, Vitest's `junit` reporter.

  Each `<testcase>` counts once: failed when it holds a `<failure>` or an `<error>`, skipped when it
  holds a `<skipped>`, else passed. The duration is the sum of the test cases' `time`. A failure is
  named `classname.name`; its lines are the `message`, unless the element's text says it too, and that
  text (`failure_lines/1`). Its location is the case's `file` and `line` when the report gives them, else
  the first `file:line` they name.

  The XML is read with `:xmerl_sax_parser`, which creates no atoms and fetches no external entity.
  """

  alias SymphonyElixir.{CommandOutput, TestRunner}
  alias SymphonyElixir.TestRunner.Adapter

  @failure_line_limit 20
  @failure_max_bytes 2_000
  @source_location ~r/((?:[\w.-]+\/)*[\w.-]+\.(?:kt|java|swift|ts|tsx|js|jsx|mjs|cjs|py|go)):(\d+)/
  # A stack frame of the JVM, Kotlin or a test library: never the line that says what failed.
  @library_frame ~r/^at (?:app\/\/|java\.base\/)?(?:org\.junit|org\.opentest4j|org\.gradle|org\.robolectric|androidx\.test|java\.|jdk\.|sun\.|kotlin\.|kotlinx\.|worker\.)/
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/

  @doc """
  The results of the report files at `paths`, merged; `:none` when no file holds a readable report.
  `opts`: `:class_is_file` when the runner writes each test's file as its class.
  """
  @spec read_files([Path.t()], keyword()) :: {:ok, Adapter.results()} | :none
  def read_files(paths, opts \\ []) do
    paths
    |> Enum.flat_map(fn path ->
      with {:ok, xml} <- File.read(path), {:ok, results} <- parse(xml, opts), do: [results], else: (_unreadable -> [])
    end)
    |> TestRunner.merge_results()
  end

  @doc "The names of the tests the report at `path` says ran, skipped ones aside; `[]` when it is not one."
  @spec tests_run(Path.t()) :: [String.t()]
  def tests_run(path) do
    with {:ok, xml} <- File.read(path), {:ok, cases} <- cases(xml) do
      for %{outcome: outcome, name: name} <- cases, outcome != :skipped, do: name
    else
      _unreadable -> []
    end
  end

  @doc "The names of the tests the report files at `paths` hold, skipped ones included."
  @spec tests_reported([Path.t()]) :: [String.t()]
  def tests_reported(paths) do
    for path <- paths, {:ok, xml} <- [File.read(path)], {:ok, cases} <- [cases(xml)], %{name: name} <- cases, do: name
  end

  @doc "The results of one JUnit XML report, or `:error` when it is not one. `opts` as `read_files/2`'s."
  @spec parse(String.t(), keyword()) :: {:ok, Adapter.results()} | :error
  def parse(xml, opts \\ []) when is_binary(xml), do: with({:ok, cases} <- cases(xml), do: {:ok, results(cases, opts)})

  defp cases(xml) do
    state = %{cases: [], case: nil, detail: nil}

    case :xmerl_sax_parser.stream(xml, event_fun: &event/3, event_state: state, external_entities: :none) do
      {:ok, %{cases: cases}, _rest} -> {:ok, Enum.reverse(cases)}
      _not_xml -> :error
    end
  end

  defp event({:startElement, _uri, ~c"testcase", _qname, attributes}, _location, state) do
    attributes = attribute_map(attributes)

    test_case = %{
      class: Map.get(attributes, "classname"),
      name: [Map.get(attributes, "classname"), Map.get(attributes, "name")] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("."),
      time: seconds(Map.get(attributes, "time")),
      location: attribute_location(attributes),
      outcome: :passed,
      detail: []
    }

    %{state | case: test_case}
  end

  defp event({:startElement, _uri, element, _qname, attributes}, _location, %{case: %{} = test_case} = state) when element in [~c"failure", ~c"error"] do
    message = attributes |> attribute_map() |> Map.get("message")
    %{state | case: %{test_case | outcome: :failed, detail: Enum.reject([message], &is_nil/1)}, detail: []}
  end

  defp event({:startElement, _uri, ~c"skipped", _qname, _attributes}, _location, %{case: %{outcome: :passed} = test_case} = state),
    do: %{state | case: %{test_case | outcome: :skipped}}

  defp event({:characters, text}, _location, %{detail: detail} = state) when is_list(detail), do: %{state | detail: [to_string(text) | detail]}

  defp event({:endElement, _uri, element, _qname}, _location, %{case: %{} = test_case, detail: detail} = state)
       when element in [~c"failure", ~c"error"] and is_list(detail) do
    text = detail |> Enum.reverse() |> Enum.join()
    # An attribute holds no line break, so a message of many lines is one there, and the text repeats it in lines.
    messages = Enum.reject(test_case.detail, &String.contains?(on_one_line(text), on_one_line(&1)))
    %{state | case: %{test_case | detail: messages ++ [text]}, detail: nil}
  end

  defp event({:endElement, _uri, ~c"testcase", _qname}, _location, %{case: %{} = test_case} = state), do: %{state | cases: [test_case | state.cases], case: nil}
  defp event(_event, _location, state), do: state

  defp on_one_line(text), do: text |> String.split() |> Enum.join(" ")

  defp attribute_map(attributes), do: Map.new(attributes, fn {_uri, _prefix, name, value} -> {to_string(name), to_string(value)} end)

  defp attribute_location(%{"file" => file, "line" => line}) when file != "" and line != "", do: "#{file}:#{line}"
  defp attribute_location(_attributes), do: nil

  defp seconds(nil), do: nil

  defp seconds(text) do
    case Float.parse(text) do
      {seconds, _rest} -> round(seconds * 1000)
      :error -> nil
    end
  end

  defp results(cases, opts) do
    by_outcome = Enum.frequencies_by(cases, & &1.outcome)
    counts = %{passed: Map.get(by_outcome, :passed, 0), failed: Map.get(by_outcome, :failed, 0), skipped: Map.get(by_outcome, :skipped, 0), excluded: 0}
    times = cases |> Enum.map(& &1.time) |> Enum.reject(&is_nil/1)

    {counts, for(%{outcome: :failed} = test_case <- cases, do: failure(test_case, opts)), if(times == [], do: nil, else: Enum.sum(times))}
  end

  defp failure(test_case, opts) do
    text = Enum.join(test_case.detail, "\n")
    failure = %{test: test_case.name, location: test_case.location || source_location(text), lines: failure_lines(text)}
    Adapter.in_file(failure, if(opts[:class_is_file], do: test_case.class))
  end

  @doc """
  The lines of a failure's `text` worth reading: colours removed, blank lines and the JVM's and test
  libraries' stack frames left out, at most #{@failure_line_limit} and #{@failure_max_bytes} bytes. A longer one keeps its
  start, which says what failed, and its end, which says where: a component test prints the whole page between.
  """
  @spec failure_lines(String.t()) :: [String.t()]
  def failure_lines(text) do
    text
    |> lines_worth_reading()
    |> CommandOutput.keep_head_and_tail_lines(@failure_line_limit)
    |> Enum.join("\n")
    |> CommandOutput.keep_head_and_tail(@failure_max_bytes)
    |> String.split("\n", trim: true)
  end

  defp lines_worth_reading(text) do
    text
    |> String.replace(@ansi, "")
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(String.trim(&1) == "" or Regex.match?(@library_frame, String.trim(&1))))
    |> Enum.uniq()
  end

  @doc "The first `file:line` of a source file that the lines of a failure's `text` worth reading name, or nil."
  @spec source_location(String.t()) :: String.t() | nil
  def source_location(text) do
    text
    |> lines_worth_reading()
    |> Enum.find_value(fn line ->
      case Regex.run(@source_location, line, capture: :all_but_first) do
        [file, line_number] -> "#{file}:#{line_number}"
        nil -> nil
      end
    end)
  end
end
