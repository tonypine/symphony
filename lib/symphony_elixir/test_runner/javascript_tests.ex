defmodule SymphonyElixir.TestRunner.JavaScriptTests do
  @moduledoc """
  Lists the tests a JavaScript or TypeScript test file declares, for
  `SymphonyElixir.TestRunner.Vitest`, `SymphonyElixir.TestRunner.Jest` and
  `SymphonyElixir.TestRunner.Playwright`: the calls of `test` and `it` (`test.only`, `it.each`), outside
  comments and strings. And tells whether a file declares a test by the name its runner prints
  (`declares_test?/2`), the values of a parameterized test in place of its title's placeholders. A test a
  helper declares (`memoryTest("title", ...)`, a function of another file that calls `it`) is not listed,
  since nothing in the file says the call is one, but it is found by its name.
  """

  alias SymphonyElixir.ProjectFiles
  alias SymphonyElixir.TestRunner.{Adapter, SourceCode}

  @string ~S{"(?:\\.|[^"\\\n])*+"|'(?:\\.|[^'\\\n])*+'|`(?:\\.|[^`\\])*+`}
  # Brackets that pair; when they do not, the ones in a string do not count (`["a smile :)"]`).
  @parens ~S"(?<parens>\((?:[^()]++|(?&parens))*+\))"
  @parens_outside_strings ~S/(?<outside>\((?:[^()"'`]++|/ <> @string <> ~S/|["'`]|(?&outside))*+\))/
  # A call's type arguments (`<[string, Record<string, X>]>`).
  @type_arguments "(?<types><(?:[^<>()=]++|=>|[()=]|(?&types))*+>)"
  @token Regex.compile!(
           ~S{//[^\n]*+|/\*.*?\*/|(?<call>(?<![.\w$])(?:test|it|describe|suite)(?:\.\w+)*(?:} <>
             @type_arguments <>
             ~S{?\s*(?:} <>
             @parens <>
             "|" <>
             @parens_outside_strings <>
             ~S{|`[^`]*`))?\s*\(\s*(?<title>} <>
             @string <>
             ~S{|[^\s,()][^,()\n]*)\s*,)|} <>
             ~S{(?<helper>(?<![.\w$])[A-Za-z_$][\w$]*\s*\(\s*(?<named>} <> @string <> ~S{)\s*,)|} <> @string,
           "s"
         )

  # Playwright's calls that declare a test. `test.describe`, `test.step` and the like hold none of their own, and
  # `test.skip` with a condition in place of a title skips the test it is in.
  @playwright_test ~r/^\w+(?:\.only|\.fail\.only)?\s*\(|^\w+\.(?:skip|fixme|fail)\s*\(\s*["'`]/

  @describe_call ~r/^(?:describe|suite)\b/
  @each_call ~r/^\w+(?:\.\w+)*\.(?:each|for)\b/

  # What a title of `it.each` holds in place of a value: `%s` and its like (`%%` is a percent sign), `$name` or `$a.b`.
  @each_placeholder ~S"%[%sdifjoOp#$]|\$(?:#|[A-Za-z_]\w*(?:\.\w+)*)"
  @template_value ~S"\$\{[^}]*\}"

  # How a runner joins a describe and what is in it: Vitest prints ` > `, Jest ` › `, and the reports of both a space.
  @describe_separator ~r/\s*›\s*|\s+>\s+|\s+/u

  @doc "The tests of the test file `source`, each named by its title as the file writes it; one whose title is computed says so."
  @spec read(String.t()) :: [Adapter.test()]
  def read(source) do
    for {call, title, line} <- calls(source), not describe?(call), do: test(title, each?(call), line)
  end

  @doc "As `read/1`, for a test file of Playwright's, whose `test` has other calls that declare no test (`test.describe`, `test.step`)."
  @spec read_playwright(String.t()) :: [Adapter.test()]
  def read_playwright(source) do
    for {call, title, line} <- calls(source), not describe?(call), Regex.match?(@playwright_test, call), do: test(title, false, line)
  end

  @doc """
  Whether the test file `source` declares the test or describe a runner prints as `name`: a title, alone or after
  the describes it is in, joined with the runner's separator or with spaces, as its reports join them. Each
  placeholder in the title of a parameterized test (`it.each`, `describe.each`) or of a template string stands for any
  text, its other text must be in `name`, and a title of placeholders alone names none.
  """
  @spec declares_test?(String.t(), String.t()) :: boolean()
  def declares_test?(source, name) do
    {describes, tests} = patterns_in(source)
    titled(name, describes, describes ++ tests) != nil
  end

  @doc """
  The test of the test file `source` that a runner prints as `name` (`declares_test?/2`), named by its title as `name`
  has it, the values of a parameterized one in place, so `pick/3` runs that one test; nil when the file declares none.
  A title the file gives a helper is one too.
  """
  @spec declared_test(String.t(), String.t()) :: Adapter.test() | nil
  def declared_test(source, name) do
    {describes, tests} = patterns_in(source)
    titled(name, describes, tests)
  end

  # The title in `name` that is one of `titles`: what follows the describes it opens with, else `name` whole. A value
  # may hold a separator too, so `name` is split at each one.
  defp titled(name, describes, titles) do
    after_describes =
      Enum.find_value(Regex.scan(@describe_separator, name, return: :index), fn [{offset, length}] ->
        inner = binary_part(name, offset + length, byte_size(name) - offset - length)
        if titled_by(describes, binary_part(name, 0, offset)), do: titled(inner, describes, titles)
      end)

    after_describes || titled_by(titles, name)
  end

  defp titled_by(titles, name) do
    Enum.find_value(titles, fn {pattern, line} -> if Regex.match?(pattern, name), do: %{name: name, line: line} end)
  end

  # The titles a helper is given come last: a test the file declares itself is the one a name names first.
  defp patterns_in(source) do
    {describes, tests} = source |> calls() |> Enum.split_with(fn {call, _title, _line} -> describe?(call) end)
    {title_patterns(describes), title_patterns(tests ++ calls(source, "helper", "named"))}
  end

  defp title_patterns(calls), do: for({call, title, line} <- calls, quoted?(title), pattern = title_pattern(call, title), do: {pattern, line})

  defp title_pattern(call, title) do
    text = unquoted(title)
    template? = String.starts_with?(title, "`")
    placeholders = for {true, pattern} <- [{each?(call), @each_placeholder}, {template?, @template_value}], do: pattern

    # Fixed text and placeholders in turn, the fixed text first.
    pieces =
      if placeholders == [],
        do: [text],
        else: placeholders |> Enum.join("|") |> Regex.compile!() |> Regex.split(text, include_captures: true)

    fixed = Enum.take_every(pieces, 2)

    if length(pieces) == 1 or Enum.any?(fixed, &(&1 =~ ~r/[\p{L}\p{N}]/u)) do
      Regex.compile!("\\A" <> (pieces |> Enum.with_index() |> Enum.map_join(&piece_pattern/1)) <> "\\z", "s")
    end
  end

  defp piece_pattern({"%%", index}) when rem(index, 2) == 1, do: "%%?"
  defp piece_pattern({_placeholder, index}) when rem(index, 2) == 1, do: ".*"
  defp piece_pattern({fixed, _index}), do: Regex.escape(fixed)

  defp describe?(call), do: Regex.match?(@describe_call, call)
  defp each?(call), do: Regex.match?(@each_call, call)

  defp calls(source, call_group \\ "call", title_group \\ "title") do
    for [{offset, length}] <- Regex.scan(@token, source, return: :index, capture: :first),
        captures = Regex.named_captures(@token, binary_part(source, offset, length)),
        call = captures[call_group],
        call != "",
        do: {call, captures[title_group], SourceCode.line(source, offset)}
  end

  defp test(title, each?, line) do
    name = if quoted?(title), do: unquoted(title), else: title
    computed? = each? or not quoted?(title) or (String.starts_with?(title, "`") and String.contains?(title, "${"))
    if computed?, do: %{name: name, line: line, computed: true}, else: %{name: name, line: line}
  end

  defp quoted?(title), do: String.starts_with?(title, ["\"", "'", "`"])
  defp unquoted(title), do: title |> String.slice(1..-2//1) |> String.replace(~r/\\(["'`])/, "\\1")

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
        {:error, "the title of #{inspect(test.name)} is made as the tests run, so it is several tests: name the one you want as the runner prints it"}
    end
  end

  defp pattern(title), do: String.replace(title, ~r{[\\^$.*+?()\[\]\{\}|/]}, "\\\\\\0")

  @doc """
  The test of `tests` that `name` names: by its title, or by its title after the describes it is in, as the runner
  prints it (`totals > adds`). A title may hold the separator too, so the longest one that ends `name` is taken.
  """
  @spec named_test(String.t(), [Adapter.test()]) :: Adapter.test() | nil
  def named_test(name, tests) do
    Enum.find(tests, &(&1.name == name)) ||
      tests
      |> Enum.filter(&String.ends_with?(name, [" > " <> &1.name, " › " <> &1.name]))
      |> Enum.max_by(&byte_size(&1.name), fn -> nil end)
  end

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
