defmodule SymphonyElixir.AppFailures do
  @moduledoc """
  What supervisors last said went wrong in this test run, and when the app stopped: a test that finds one of the
  app's processes gone says it (`said/0`), since the cause is often an earlier test's. Elixir's logger drops these
  reports, so they are read before its own filters.
  """

  @kept 20

  @doc "Starts keeping the reports, for as long as the run lasts."
  def keep do
    {:ok, _pid} = Agent.start(fn -> [] end, name: __MODULE__)
    %{filters: filters} = :logger.get_primary_config()
    :ok = :logger.set_primary_config(:filters, [{__MODULE__, {&read/2, nil}} | filters])
  end

  @doc "The last reports, oldest first, a line each."
  def said do
    case Agent.get(__MODULE__, &Enum.reverse/1) do
      [] -> "No supervisor reported a failure."
      lines -> "What supervisors reported before that:\n" <> Enum.join(lines, "\n")
    end
  end

  defp read(%{msg: {:report, %{label: {:supervisor, _kind}, report: report}}}, _extra) when is_list(report) do
    offender = List.wrap(report[:offender])
    keep("#{inspect(report[:supervisor])}: #{report[:errorContext]} #{inspect(offender[:id])} #{inspect(offender[:pid])}: #{inspect(report[:reason], limit: 20, printable_limit: 500)}")
  end

  defp read(%{msg: {:report, %{label: {:application_controller, :exit}, report: report}}}, _extra) do
    keep("the application #{inspect(report[:application])} ended: #{inspect(report[:exited], limit: 20)}")
  end

  defp read(_event, _extra), do: :ignore

  defp keep(line) do
    line = "#{Time.utc_now() |> Time.truncate(:millisecond)} #{line}"
    Agent.cast(__MODULE__, &Enum.take([line | &1], @kept))
    :ignore
  end
end
