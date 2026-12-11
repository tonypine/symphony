defmodule SymphonyElixir.TestRunner.JavaScriptTests do
  @moduledoc """
  Lists the tests a JavaScript or TypeScript test file declares, for
  `SymphonyElixir.TestRunner.Vitest` and `SymphonyElixir.TestRunner.Jest`: the calls of `test` and
  `it` (`test.only`, `it.each`), outside comments and strings.
  """

  alias SymphonyElixir.TestRunner.{Adapter, SourceCode}

  @string ~S{"(?:\\.|[^"\\\n])*+"|'(?:\\.|[^'\\\n])*+'|`(?:\\.|[^`\\])*+`}
  @parens ~S"(?<parens>\((?:[^()]++|(?&parens))*+\))"
  @token Regex.compile!(
           ~S{//[^\n]*+|/\*.*?\*/|(?<call>(?<![.\w$])(?:test|it)(?:\.\w+)*(?:(?:<[^>]*>)?\s*(?:} <>
             @parens <> ~S{|`[^`]*`))?\s*\(\s*(?<title>} <> @string <> ~S{|[^\s,()][^,()\n]*)\s*,)|} <> @string,
           "s"
         )

  @doc "The tests of the test file `source`, each named by its title as the file writes it; one whose title is computed says so."
  @spec read(String.t()) :: [Adapter.test()]
  def read(source) do
    for [{offset, length}] <- Regex.scan(@token, source, return: :index, capture: :first),
        text = binary_part(source, offset, length),
        %{"call" => call, "title" => title} when call != "" <- [Regex.named_captures(@token, text)],
        do: test(title, Regex.match?(~r/^\w+(?:\.\w+)*\.(?:each|for)\b/, call), SourceCode.line(source, offset))
  end

  defp test(title, each?, line) do
    quoted? = String.starts_with?(title, ["\"", "'", "`"])
    name = if quoted?, do: title |> String.slice(1..-2//1) |> String.replace(~r/\\(["'`])/, "\\1"), else: title
    computed? = each? or not quoted? or (String.starts_with?(title, "`") and String.contains?(title, "${"))
    if computed?, do: %{name: name, line: line, computed: true}, else: %{name: name, line: line}
  end
end
