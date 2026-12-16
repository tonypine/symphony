defmodule SymphonyElixir.TestRunner.SourceCode do
  @moduledoc """
  A source file with its comments and strings blanked (each byte but a line break made a space),
  so a pattern that looks for a declaration finds none in them. For the readers that list a test
  file's tests (`c:SymphonyElixir.TestRunner.Adapter.tests_in/2`) with no parser of the language.
  """

  # Swift's and Kotlin's block comments nest.
  @nested_comment "(?<comment>/\\*(?:[^*/]++|(?&comment)|\\*(?!/)|/(?!\\*))*+\\*/)"
  # A string and the code it interpolates, which may hold strings of its own.
  @swift_code ~S{(?<code>(?:[^()"#\n]++|\((?&code)\)|(?&raw)|(?&string)|#)*+)}
  @swift_raw_string ~S{(?<raw>#"(?:\\#\((?&code)\)|(?!"#)[^\n])*+"#)}
  @swift_string ~S{(?<string>"(?:\\\(} <> @swift_code <> ~S{\)|\\[^(\n]|[^"\\\n])*+")}
  @kotlin_string ~S/(?<string>"(?:\$\{(?<braces>(?:[^{}"\n]++|\{(?&braces)\}|(?&string))*+)\}|\\.|[^"\\\n])*+")/
  @character ~S{'(?:\\.[^'\n]*|[^'\\\n])'}
  @text_block ~S{"""(?:\\.|(?!""").)*+"""}

  @patterns %{
    swift: [~S{//[^\n]*+}, @nested_comment, ~S{(?<hashes>#++)""".*?"""\k<hashes>}, ~S{(?<more>##++)"[^\n]*?"\k<more>}, @swift_raw_string, @text_block, @swift_string],
    go: [~S{//[^\n]*+}, ~S{/\*.*?\*/}, ~S{"(?:\\.|[^"\\\n])*+"}, ~S{`[^`]*+`}, @character],
    python: [~S{#[^\n]*+}, ~S{"""(?:\\.|(?!""").)*+"""}, ~S{'''(?:\\.|(?!''').)*+'''}, ~S{"(?:\\.|[^"\\\n])*+"}, ~S{'(?:\\.|[^'\\\n])*+'}],
    jvm: [~S{//[^\n]*+}, @nested_comment, @text_block, @kotlin_string, @character]
  }

  @doc """
  `source` with its comments and strings blanked, or `:error` when what is left does not hold
  together (a quote no string closes, braces that do not pair), so the file was not read right.
  """
  @spec blank_text(String.t(), :swift | :go | :jvm | :python) :: {:ok, String.t()} | :error
  def blank_text(source, language) do
    code = Regex.replace(pattern(language), source, &blank/1)
    if String.contains?(code, ["\"", "/*"]) or not paired?(code), do: :error, else: {:ok, code}
  end

  defp pattern(language), do: @patterns |> Map.fetch!(language) |> Enum.join("|") |> Regex.compile!("us")

  defp blank(text), do: String.replace(text, ~r/[^\n]/, " ")

  defp paired?(code) do
    ~r/[{}]/
    |> Regex.scan(code)
    |> Enum.reduce_while(0, fn
      ["{"], depth -> {:cont, depth + 1}
      ["}"], 0 -> {:halt, :unpaired}
      ["}"], depth -> {:cont, depth - 1}
    end) == 0
  end

  @doc "The line (from 1) of the byte `offset` of `source`."
  @spec line(String.t(), non_neg_integer()) :: pos_integer()
  def line(source, offset), do: source |> binary_part(0, offset) |> String.split("\n") |> length()

  @doc "What a reader found in a file (`t:SymphonyElixir.TestRunner.Adapter.tests/0`): `left_out` only when something is."
  @spec listed([String.t()] | :unknown, [SymphonyElixir.TestRunner.Adapter.test()], [String.t()]) :: SymphonyElixir.TestRunner.Adapter.tests()
  def listed(select, tests, []), do: %{select: select, tests: tests}
  def listed(select, tests, left_out), do: %{select: select, tests: tests, left_out: left_out}
end
