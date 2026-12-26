defmodule SymphonyElixir.RepoManifest.ShellOperators do
  @moduledoc """
  Finds the shell operators in a manifest's commands that Symphony runs without a shell.

  Such a command is split into words (`SymphonyElixir.RepoManifest.Command`), so a `&&` in it is no
  operator: it reaches the command's program as an argument. Those commands are the `check` and `fix`
  of a `format`, `lint` or `types` entry, the `run` of a `generated` one, the `run` and `related` of a
  test runner, the `run` of a `wider` entry, and the `run` of a scenario that needs the desktop. Every
  other command of the manifest (`install`, `prepare`, `before`, a part's `app`, any other scenario) runs
  through a shell, where the operator works, and is not looked at.

  The manifest's loader takes a manifest with such a command, so one already on a repository's base
  branch holds no run. `manifest_check`, `manifest_write_entry` and a push that adds one refuse it, and
  the step that would run it fails with the same sentence (`explain/3`).
  """

  @operators ~w(&& || ; | & > >> < 2> 2>&1)
  # A placeholder, an escaped character and a quoted text are each part of the word they are in.
  @word ~r/(?:\{[^{}]*\}|\\.|'[^']*'|"(?:\\.|[^"\\])*"|\S)+/s
  @assignment ~r/\A[A-Za-z_]\w*=/

  # The toolchain's boxes whose commands run without a shell, with the fields that hold them.
  @boxes [{"format", ~w(check fix)}, {"lint", ~w(check fix)}, {"types", ~w(check fix)}, {"generated", ~w(run)}, {"tests", ~w(run related)}, {"wider", ~w(run)}]
  @boxes_with_before ~w(tests wider)

  @typedoc "A command with a shell operator: the command as the manifest writes it, and the `problem`, `<place>: <what is wrong>`."
  @type finding :: %{command: String.t(), problem: String.t()}

  @doc """
  The first word of `command` that is a shell operator, with the program it would be passed to; nil
  when none is. An operator inside a longer word, or in quotes, is that word's own text.
  """
  @spec find(String.t()) :: {operator :: String.t(), program :: String.t()} | nil
  def find(command) when is_binary(command) do
    words = @word |> Regex.scan(command) |> Enum.map(&hd/1)

    with operator when operator != nil <- Enum.find(words, &(&1 in @operators)),
         do: {operator, Enum.find(words, operator, &(&1 not in @operators and not Regex.match?(@assignment, &1)))}
  end

  @doc """
  What is wrong with the `command` in a manifest entry's `field`, and what to write instead; nil when
  it has no shell operator. `takes_before?: true` for an entry that takes `before` steps.
  """
  @spec explain(String.t(), String.t(), takes_before?: boolean()) :: String.t() | nil
  def explain(command, field, options \\ []) do
    with {operator, program} <- find(command) do
      before = if Keyword.get(options, :takes_before?, false), do: "; a command to run first goes in `before`", else: ""
      "`#{operator}` in this `#{field}` would be passed to `#{program}` as an argument: Symphony runs it without a shell. Write one command per `#{field}`#{before}."
    end
  end

  @doc "The commands of a manifest `document` (its `raw`) that hold a shell operator and run without a shell, in the document's order of boxes."
  @spec list_findings(map()) :: [finding()]
  def list_findings(document) when is_map(document) do
    toolchain = document["toolchain"] || %{}

    checks =
      for {box, fields} <- @boxes,
          {entry, index} <- Enum.with_index(toolchain[box] || []),
          field <- fields,
          do: {entry[field], field, "#/toolchain/#{box}/#{index}", [takes_before?: box in @boxes_with_before]}

    scenarios =
      for {%{"needs" => needs} = scenario, index} <- Enum.with_index(document["scenarios"] || []),
          "desktop" in needs,
          do: {scenario["run"], "run", "#/scenarios/#{index}", []}

    for {command, field, place, options} <- checks ++ scenarios,
        is_binary(command),
        problem = explain(command, field, options),
        do: %{command: command, problem: "#{place}/#{field}: #{problem}"}
  end
end
