defmodule SymphonyElixir.TestRunner.JavaScriptTests do
  @moduledoc """
  Lists the tests a JavaScript or TypeScript test file declares, for
  `SymphonyElixir.TestRunner.Vitest`, `SymphonyElixir.TestRunner.Jest` and
  `SymphonyElixir.TestRunner.Playwright`: the calls of `test` and `it` (`test.only`, `it.each`), outside
  comments and strings.
  """

  alias SymphonyElixir.ProjectFiles
  alias SymphonyElixir.TestRunner.{Adapter, SourceCode}

  @string ~S{"(?:\\.|[^"\\\n])*+"|'(?:\\.|[^'\\\n])*+'|`(?:\\.|[^`\\])*+`}
  @parens ~S"(?<parens>\((?:[^()]++|(?&parens))*+\))"
  @token Regex.compile!(
           ~S{//[^\n]*+|/\*.*?\*/|(?<call>(?<![.\w$])(?:test|it)(?:\.\w+)*(?:(?:<[^>]*>)?\s*(?:} <>
             @parens <> ~S{|`[^`]*`))?\s*\(\s*(?<title>} <> @string <> ~S{|[^\s,()][^,()\n]*)\s*,)|} <> @string,
           "s"
         )

  # Playwright's calls that declare a test. `test.describe`, `test.step` and the like hold none of their own, and
  # `test.skip` with a condition in place of a title skips the test it is in.
  @playwright_test ~r/^\w+(?:\.only|\.fail\.only)?\s*\(|^\w+\.(?:skip|fixme|fail)\s*\(\s*["'`]/

  @doc "The tests of the test file `source`, each named by its title as the file writes it; one whose title is computed says so."
  @spec read(String.t()) :: [Adapter.test()]
  def read(source) do
    for {call, title, line} <- calls(source), do: test(title, Regex.match?(~r/^\w+(?:\.\w+)*\.(?:each|for)\b/, call), line)
  end

  @doc "As `read/1`, for a test file of Playwright's, whose `test` has other calls that declare no test (`test.describe`, `test.step`)."
  @spec read_playwright(String.t()) :: [Adapter.test()]
  def read_playwright(source) do
    for {call, title, line} <- calls(source), Regex.match?(@playwright_test, call), do: test(title, false, line)
  end

  defp calls(source) do
    for [{offset, length}] <- Regex.scan(@token, source, return: :index, capture: :first),
        text = binary_part(source, offset, length),
        %{"call" => call, "title" => title} when call != "" <- [Regex.named_captures(@token, text)],
        do: {call, title, SourceCode.line(source, offset)}
  end

  defp test(title, each?, line) do
    quoted? = String.starts_with?(title, ["\"", "'", "`"])
    name = if quoted?, do: title |> String.slice(1..-2//1) |> String.replace(~r/\\(["'`])/, "\\1"), else: title
    computed? = each? or not quoted? or (String.starts_with?(title, "`") and String.contains?(title, "${"))
    if computed?, do: %{name: name, line: line, computed: true}, else: %{name: name, line: line}
  end

  @doc """
  How Vitest and Jest run only `tests` of `file`: `--testNamePattern`, matched against a test's
  describes and its title. A title made as the tests run has no pattern that is sure to name it.
  """
  @spec pick(map(), String.t(), [Adapter.test()]) :: {:ok, Adapter.pick()} | {:error, String.t()}
  def pick(%{"run" => run}, file, tests) do
    case Enum.find(tests, & &1[:computed]) do
      nil ->
        titles = Enum.map_join(tests, "|", &pattern(&1.name))
        files = if ProjectFiles.uses?(run, :files), do: [], else: [file]
        {:ok, %{template: run, files: [file], names: :none, arguments: files ++ ["--testNamePattern=(?:^| )(?:#{titles})$"]}}

      test ->
        {:error, "the title of #{inspect(test.name)} is made as the tests run"}
    end
  end

  defp pattern(title), do: String.replace(title, ~r{[\\^$.*+?()\[\]\{\}|/]}, "\\\\\\0")

  @doc "The one test whose title ends the failed test's full name; nil when two do, or the file computes a title, which could be it."
  @spec failed_test(Adapter.failure(), [Adapter.test()]) :: Adapter.test() | nil
  def failed_test(%{test: failed}, tests) do
    with false <- Enum.any?(tests, & &1[:computed]),
         [test] <- Enum.filter(tests, &(failed == &1.name or String.ends_with?(failed, [" " <> &1.name, "." <> &1.name]))) do
      test
    else
      _unsure -> nil
    end
  end
end
