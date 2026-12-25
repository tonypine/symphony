defmodule SymphonyElixir.StaticChecks.BiomeJson do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.OutputAdapter` of Biome (`tool: biome`), run with
  `--reporter=json`. Each diagnostic is a finding: `<category>: <description>` (`message` in the
  versions of Biome that name it so), the file its location names, and its line, from the location's `start` when the report has one, else counted
  in the location's `sourceCode` up to the start of its `span`. One of the category `parse` is a file
  Biome cannot read (`unreadable`), which no formatter fixes. The diagnostics Biome counts and did not print
  (`summary.diagnosticsNotPrinted`) are one finding more, `not_printed`, with how many.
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
      {:ok, %{"diagnostics" => diagnostics} = report} when is_list(diagnostics) -> Enum.map(diagnostics, &finding/1) ++ not_printed(report)
      _no_report -> []
    end
  end

  defp not_printed(%{"summary" => %{"diagnosticsNotPrinted" => count}}) when is_integer(count) and count > 0,
    do: [%{file: nil, line: nil, message: "Biome counted #{count} more and did not print them", not_printed: count}]

  defp not_printed(_report), do: []

  defp finding(diagnostic) do
    location = Map.get(diagnostic, "location") || %{}
    message = Enum.join([diagnostic["category"], diagnostic["description"] || diagnostic["message"]], ": ")
    finding = %{file: file(location["path"]), line: line(location), message: message}
    if diagnostic["category"] == "parse", do: Map.put(finding, :unreadable, true), else: finding
  end

  defp file(%{"file" => file}), do: file
  defp file(file), do: file

  # Biome puts what it says of a whole file, such as its format, on line 0.
  defp line(%{"start" => %{"line" => 0}}), do: nil
  defp line(%{"start" => %{"line" => line}}), do: line
  defp line(%{"span" => [offset | _end], "sourceCode" => source}) when is_binary(source), do: source |> binary_part(0, min(offset, byte_size(source))) |> String.split("\n") |> length()
  defp line(_location), do: nil
end
