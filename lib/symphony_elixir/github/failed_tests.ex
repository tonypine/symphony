defmodule SymphonyElixir.GitHub.FailedTests do
  @moduledoc """
  The tests a failed GitHub Actions job names as failed, each by one name that stays the same from run to
  run, so a failure seen on one pull request is known again on another (`SymphonyElixir.FailingTests`).

  Two sources, in this order:

    * **The job's check annotations** (`from_annotations/1`), what a test runner's GitHub reporter tells
      GitHub of each failed test: the test's file (`path`) and its `title`, which starts from that file
      (Vitest: `src/a.test.ts > suite > test`; Playwright: `[chromium] › e2e/a.e2e.ts:12:3 › suite › test`).
      The name is the title with the file's whole path in place of what the title gives of it, without the
      line. An annotation whose title does not name its own file is no test's (a lint, a compiler, the
      runner's exit line).
    * **The job's log** (`from_log/1`), by the test runners' own readers: ExUnit's
      (`SymphonyElixir.TestRunner.ExUnit.parse/1`), `go test -json`'s
      (`SymphonyElixir.TestRunner.GoTest.parse/1`) and `xcodebuild test`'s
      (`SymphonyElixir.TestRunner.XcodeOutput`).

  GitHub keeps at most 10 failure annotations of a step, so a job with that many may have failed more tests
  than it names: such a list is not whole, and names nothing.
  """

  alias SymphonyElixir.TestRunner.{ExUnit, GoTest, XcodeOutput}

  @annotation_cap 10

  @typedoc "A failed test: its name, and its file in the repository when the source gives it."
  @type t :: %{name: String.t(), file: String.t() | nil}

  @typedoc "One failed test, as a test runner's reader gives it from a log."
  @type from_log :: %{
          required(:test) => String.t(),
          required(:location) => String.t() | nil,
          required(:lines) => [String.t()],
          optional(:target) => String.t() | nil
        }

  @doc """
  The failed tests of a job, from its check `annotations` (as GitHub's API lists them), else from its
  `log`; `[]` when neither names one, or the annotations' list may not be whole.
  """
  @spec list([map()], String.t()) :: [t()]
  def list(annotations, log) when is_list(annotations) and is_binary(log) do
    case from_annotations(annotations) do
      {:ok, [_ | _] = tests} -> tests
      {:ok, []} -> list_from_log(log)
      :not_whole -> []
    end
  end

  @doc "The failed tests `annotations` name, once each; `:not_whole` when they name some and GitHub may have dropped others."
  @spec from_annotations([map()]) :: {:ok, [t()]} | :not_whole
  def from_annotations(annotations) do
    failures = Enum.filter(annotations, &match?(%{"annotation_level" => "failure"}, &1))
    tests = failures |> Enum.flat_map(&annotated_test/1) |> Enum.uniq()
    if tests != [] and length(failures) >= @annotation_cap, do: :not_whole, else: {:ok, tests}
  end

  defp annotated_test(%{"path" => path, "title" => title}) when is_binary(path) and is_binary(title) do
    with file when is_binary(file) <- file_in_title(path, title),
         [before, rest] <- String.split(title, file, parts: 2),
         rest = String.replace(rest, ~r/\A(:\d+)+/, ""),
         true <- rest =~ ~r/\A\s*[>›]\s*\S/u do
      [%{name: before <> path <> rest, file: path}]
    else
      _no_test -> []
    end
  end

  defp annotated_test(_annotation), do: []

  # What `title` gives of the file: its path, or the end of it from the directory the runner ran in.
  defp file_in_title(path, title) do
    path |> Path.split() |> suffixes() |> Enum.map(&Path.join/1) |> Enum.find(&String.contains?(title, &1))
  end

  defp suffixes([]), do: []
  defp suffixes([_first | rest] = parts), do: [parts | suffixes(rest)]

  defp list_from_log(log) do
    case from_log(log) do
      {_tool, _counts, tests} -> names(tests)
      nil -> []
    end
  end

  @doc "The tests a log's reader found (`from_log/1`), each by its name and file, once."
  @spec names([from_log()]) :: [t()]
  def names(tests), do: tests |> Enum.map(&%{name: &1.test, file: file(&1.location)}) |> Enum.uniq()

  # `test/a_test.exs:12` is a line of `test/a_test.exs`.
  defp file(location) when is_binary(location), do: String.replace(location, ~r/(:\d+)+\z/, "")
  defp file(nil), do: nil

  @doc """
  The failed tests of a job's `log` (plain lines), by the first reader that names one: the tool, its counts
  and the tests; nil when none does.
  """
  @spec from_log(String.t()) :: {:exunit | :go | :xcode, map(), [from_log()]} | nil
  def from_log(log) when is_binary(log), do: Enum.find_value([&exunit/1, &go/1, &xcode/1], fn read -> read.(log) end)

  defp exunit(text) do
    case ExUnit.parse(text) do
      {_counts, [], _duration} -> nil
      {counts, failures, _duration} -> {:exunit, counts, failures}
    end
  end

  defp go(text) do
    case GoTest.parse(text) do
      {counts, [_ | _] = failures, _duration} -> {:go, counts, failures}
      _none -> nil
    end
  end

  defp xcode(text) do
    case XcodeOutput.failing_tests(text) do
      nil ->
        nil

      failing ->
        messages = XcodeOutput.messages(text)
        %{passed: passed, skipped: skipped} = XcodeOutput.results(text)
        counts = %{passed: length(passed), failed: length(failing), skipped: length(skipped), excluded: 0}
        targets = XcodeOutput.failed_targets(text)
        {:xcode, counts, for(test <- failing, do: %{test: test, target: targets[test], location: nil, lines: List.wrap(messages[test])})}
    end
  end
end
