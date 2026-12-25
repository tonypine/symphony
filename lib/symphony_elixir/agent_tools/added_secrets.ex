defmodule SymphonyElixir.AgentTools.AddedSecrets do
  @moduledoc """
  The lines a branch adds that look like secrets (`SymphonyElixir.AgentTools.SecretScanner`), which no
  push of Symphony's sends to GitHub.

  One reading, used twice: by the push itself, its guard
  (`SymphonyElixir.AgentTools.GitHub.push_branch_to_origin/4`), and by a run on a host as soon as its
  agent's step ends (`SymphonyElixir.Runner.Walk`), so the agent hears of it before the checks run and
  not after them.

  The lines are the ones the branch adds, all its commits together, since it left the base branch: a
  secret a later commit takes out again is not among them. Not the ones since its copy on GitHub: a merge
  of the base would bring in every line the base gained meanwhile, which GitHub already has, and scanning
  those can take longer than a push may wait. The added lines are scanned as one text, so a key that spans
  lines is found.

  A line is named by its file and number. What it holds is in no answer of this module.
  """

  alias SymphonyElixir.AgentTools.SecretScanner

  # The most lines a refusal names.
  @lines_named_max 10

  @typedoc "Runs git with the arguments in the checkout to read."
  @type git :: ([String.t()] -> {:ok, String.t()} | {:error, term()})
  @typedoc "An added line that looks like a secret: its file, its number in the branch's file, and which kind of secret."
  @type secret_line :: %{file: String.t(), line: pos_integer(), pattern: atom()}

  @doc "The lines `head` adds since it left `base` that look like secrets, in the diff's order; `[]` when none does."
  @spec find(git(), String.t(), String.t()) :: {:ok, [secret_line()]} | {:error, term()}
  def find(git, base, head) do
    with {:ok, left_base_at} <- git.(["merge-base", base, head]),
         {:ok, diff} <- git.(["diff", "--no-color", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/", "--unified=0", String.trim(left_base_at), head]) do
      {:ok, diff |> added_lines() |> secret_lines()}
    end
  end

  @doc "Why a push that adds `secret_lines` is refused, naming them."
  @spec refusal([secret_line(), ...]) :: String.t()
  def refusal([_one] = secret_lines), do: "it adds a line that looks like a secret: " <> named(secret_lines)
  def refusal(secret_lines), do: "it adds lines that look like secrets: " <> named(secret_lines)

  defp named(secret_lines) do
    more = length(secret_lines) - @lines_named_max
    names = secret_lines |> Enum.take(@lines_named_max) |> Enum.map_join(", ", &"#{&1.file} line #{&1.line}")
    if more > 0, do: "#{names} and #{more} more", else: names
  end

  defp secret_lines(added) do
    text = Enum.map_join(added, "\n", & &1.text)

    case SecretScanner.locate(text) do
      [] ->
        []

      located ->
        {placed, _end} = Enum.map_reduce(added, 0, fn line, offset -> {Map.put(line, :offset, offset), offset + byte_size(line.text) + 1} end)

        located
        |> Enum.map(fn {pattern, offset} -> placed |> Enum.take_while(&(&1.offset <= offset)) |> List.last() |> Map.put(:pattern, pattern) end)
        |> Enum.sort_by(& &1.offset)
        |> Enum.uniq_by(& &1.offset)
        |> Enum.map(&%{file: without_secrets(&1.file), line: &1.line, pattern: &1.pattern})
    end
  end

  # The agent names its files too.
  defp without_secrets(file), do: file |> SecretScanner.redact() |> elem(0)

  # The `+` lines of a diff's hunks; a file's `+++ ` header comes before its first hunk.
  defp added_lines(diff) do
    diff
    |> String.split("\n")
    |> Enum.reduce({%{in: :header, file: nil, line: nil}, []}, fn
      "diff --git " <> _rest, {_place, added} -> {%{in: :header, file: nil, line: nil}, added}
      "+++ " <> path, {%{in: :header} = place, added} -> {%{place | file: file(path)}, added}
      "@@ " <> ranges, {place, added} -> {%{place | in: :hunk, line: first_line(ranges)}, added}
      "+" <> text, {%{in: :hunk} = place, added} -> {%{place | line: place.line + 1}, [%{file: place.file, line: place.line, text: text} | added]}
      _other, acc -> acc
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  # Git ends a name that holds a space with a tab, and quotes one with special characters.
  defp file(path), do: path |> String.trim_trailing("\t") |> String.trim("\"") |> String.replace_prefix("b/", "")

  # Of `-3,0 +4,2 @@`, 4.
  defp first_line(ranges) do
    [first] = Regex.run(~r/ \+(\d+)/, ranges, capture: :all_but_first)
    String.to_integer(first)
  end
end
