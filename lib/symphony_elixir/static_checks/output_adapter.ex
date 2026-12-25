defmodule SymphonyElixir.StaticChecks.OutputAdapter do
  @moduledoc """
  Reads what one static-check tool prints into findings, for `SymphonyElixir.StaticChecks`. The
  repository's manifest names the command and its `tool`; Symphony knows only how to read the
  tool's output. `SymphonyElixir.StaticChecks.adapter/1` picks the adapter whose `c:name/0` is the
  manifest's `tool`, and `SymphonyElixir.StaticChecks.PlainLines` reads any other tool.

  An adapter whose reader needs a report format the tool does not print by default (Biome's JSON,
  credo's one issue a line) names the arguments that ask for it (`c:report_arguments/0`): Symphony
  adds them to the manifest's command, as the manifest schema says it does.
  """

  alias SymphonyElixir.StaticChecks

  @doc "The tool's name as a manifest's `tool` names it (`biome`, `eslint`, `credo`)."
  @callback name() :: String.t()

  @doc """
  The findings in what the tool printed (colours removed) when it ended with `exit_status`, each
  file as the tool names it: from the command's directory, or absolute. `[]` when nothing parses.
  """
  @callback read(output :: String.t(), exit_status :: integer()) :: [StaticChecks.finding()]

  @doc "The arguments added to the manifest's command so the tool prints what `c:read/2` reads."
  @callback report_arguments() :: [String.t()]

  @optional_callbacks report_arguments: 0

  @doc "The arguments `adapter` adds to a command: its `c:report_arguments/0`, none when it has none."
  @spec report_arguments(module()) :: [String.t()]
  def report_arguments(adapter) do
    exported? = Code.ensure_loaded?(adapter) and function_exported?(adapter, :report_arguments, 0)
    if exported?, do: adapter.report_arguments(), else: []
  end

  @doc "The findings of the lines of `output` that `pattern` matches: its captures are the file, the line and the message."
  @spec located(String.t(), Regex.t()) :: [StaticChecks.finding()]
  def located(output, pattern) do
    for line <- String.split(output, ["\r\n", "\n"]), [file, number, message] <- [Regex.run(pattern, line, capture: :all_but_first)] do
      %{file: file, line: String.to_integer(number), message: String.trim(message)}
    end
  end

  @doc "A finding for each line of `output` that is one file `pattern` matches whole: a file its formatter would rewrite."
  @spec unformatted(String.t(), Regex.t()) :: [StaticChecks.finding()]
  def unformatted(output, pattern) do
    for line <- String.split(output, ["\r\n", "\n"]), [file] <- [Regex.run(pattern, line, capture: :all_but_first)] do
      %{file: file, line: nil, message: "not formatted"}
    end
  end

  @doc """
  The one finding of a command that failed with `status` and whose `lines` name nothing an adapter reads, as `lines`
  say it. They are the lines of one failure, never a finding each: it is marked `unread` with the status. None for no lines.
  """
  @spec unread([String.t()], integer()) :: [StaticChecks.finding()]
  def unread([], _status), do: []

  def unread(lines, status),
    do: [%{file: nil, line: nil, message: "ended with status #{status}, and Symphony could not read a finding in what it printed:\n    " <> Enum.join(lines, "\n    "), unread: status}]

  @doc "The first JSON value in `output` that decodes, from the first line opening with `{` or `[`: a tool may print a notice before its report, and warnings after it."
  @spec json(String.t()) :: {:ok, term()} | :none
  def json(output) do
    lines = String.split(output, ["\r\n", "\n"])

    lines
    |> Enum.with_index()
    |> Enum.filter(fn {line, _index} -> String.starts_with?(String.trim_leading(line), ["{", "["]) end)
    |> Enum.find_value(:none, fn {_line, index} ->
      lines |> Enum.drop(index) |> Enum.join("\n") |> leading_json()
    end)
  end

  # The value the text opens with, whatever follows it.
  defp leading_json(text) do
    {value, :ok, _printed_after} = :json.decode(text, :ok, %{null: nil})
    {:ok, value}
  rescue
    _not_json in ErlangError -> nil
  end
end
