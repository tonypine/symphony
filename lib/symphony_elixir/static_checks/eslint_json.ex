defmodule SymphonyElixir.StaticChecks.EslintJson do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.OutputAdapter` of ESLint (`tool: eslint`), run with `-f json`:
  each message of each file is a finding, `<rule>: <message>`, or the message alone when no rule
  raised it (a parsing error). ESLint names each file by its absolute path.
  """

  @behaviour SymphonyElixir.StaticChecks.OutputAdapter

  alias SymphonyElixir.StaticChecks.OutputAdapter

  @impl true
  def name, do: "eslint"

  @impl true
  def report_arguments, do: ["-f", "json"]

  @impl true
  def read(output, _exit_status) do
    case OutputAdapter.json(output) do
      {:ok, files} when is_list(files) ->
        for %{"filePath" => file, "messages" => messages} <- files, message <- messages do
          %{file: file, line: message["line"], message: Enum.join(Enum.reject([message["ruleId"], message["message"]], &is_nil/1), ": ")}
        end

      _no_report ->
        []
    end
  end
end
