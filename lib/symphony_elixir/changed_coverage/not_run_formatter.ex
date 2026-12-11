defmodule SymphonyElixir.ChangedCoverage.NotRunFormatter do
  @moduledoc """
  The ExUnit formatter that names the tests a `mix cover.changed` part did not run, skipped or
  excluded by a tag, which ExUnit itself only counts. It writes them to the file
  `SYMPHONY_NOT_RUN_FILE` names, as `SymphonyElixir.TestRunner.ExUnit.tests_not_run/1` reads
  them: a line for each, and one for each file none of whose tests ran.
  """

  use GenServer

  alias SymphonyElixir.TestRunner.ExUnit, as: ExUnitReader

  @file_env "SYMPHONY_NOT_RUN_FILE"

  @doc "The environment variable that names the file the formatter writes."
  @spec file_env() :: String.t()
  def file_env, do: @file_env

  @impl true
  def init(_opts), do: {:ok, %{not_run: [], ran: MapSet.new()}}

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{state: {state, _why}} = test}, tests) when state in [:skipped, :excluded] do
    name = test.name |> Atom.to_string() |> String.replace_prefix("test ", "")
    {:noreply, %{tests | not_run: [%{file: file(test), line: test.tags.line, name: name} | tests.not_run]}}
  end

  def handle_cast({:test_finished, test}, tests), do: {:noreply, %{tests | ran: MapSet.put(tests.ran, file(test))}}

  def handle_cast({:suite_finished, _times}, tests) do
    not_run = Enum.sort_by(tests.not_run, &{&1.file, &1.line})
    whole = for %{file: file} <- not_run, file not in tests.ran, uniq: true, do: %{file: file}
    File.write!(System.fetch_env!(@file_env), Enum.map(whole ++ not_run, &[ExUnitReader.not_run_line(&1), "\n"]))
    {:noreply, tests}
  end

  def handle_cast(_event, tests), do: {:noreply, tests}

  defp file(test), do: Path.relative_to_cwd(test.tags.file)
end
