defmodule SymphonyElixir.StaticChecks.BiomeJson do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.OutputAdapter` of Biome (`tool: biome`), run with
  `--reporter=json`. Each diagnostic is a finding: `<category>: <description>`, the file its
  location names, and its line, from the location's `start` when the report has one, else counted
  in the location's `sourceCode` up to the start of its `span`.
  """

  @behaviour SymphonyElixir.StaticChecks.OutputAdapter

  alias SymphonyElixir.StaticChecks.OutputAdapter

  @impl true
  def name, do: "biome"

  @impl true
  def report_arguments, do: ["--reporter=json"]

  @impl true
  def read(output, _exit_status) do
    case OutputAdapter.json(output) do
      {:ok, %{"diagnostics" => diagnostics}} when is_list(diagnostics) -> Enum.map(diagnostics, &finding/1)
      _no_report -> []
    end
  end

  defp finding(diagnostic) do
    location = Map.get(diagnostic, "location") || %{}
    message = Enum.join([diagnostic["category"], diagnostic["description"]], ": ")
    %{file: file(location["path"]), line: line(location), message: message}
  end

  defp file(%{"file" => file}), do: file
  defp file(file), do: file

  defp line(%{"start" => %{"line" => line}}), do: line
  defp line(%{"span" => [offset | _end], "sourceCode" => source}) when is_binary(source), do: source |> binary_part(0, min(offset, byte_size(source))) |> String.split("\n") |> length()
  defp line(_location), do: nil
end
