defmodule SymphonyElixir.UiDriver.RetirementTest do
  # An old QA tool retires only once its replacement exists and the adapter it retires with offers
  # it (priv/ui_driver/tool_mapping.json): the replacement, and the variant that carries the old
  # tool's job, are `supported` or `limited` in that adapter's capabilities.json, never a gap.
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiDriver.{Adapter, Capabilities}

  @adapters Path.expand("../../../adapters", __DIR__)
  @tool_mapping Path.expand("../../../priv/ui_driver/tool_mapping.json", __DIR__)

  test "every retired tool's replacement is supported or limited by the adapter it retires with" do
    %{"tools" => rows} = @tool_mapping |> File.read!() |> Jason.decode!()
    assert rows != []

    unoffered =
      for %{"old" => old, "new" => new, "retires_with" => adapter} = row <- rows,
          capabilities = capabilities!(adapter),
          tool <- [new | variant(row)],
          status = Capabilities.status(capabilities, tool),
          not offered?(status),
          do: "#{old} → #{tool} on #{adapter}: #{inspect(status)}"

    assert unoffered == []
  end

  test "a gap is not an offer" do
    assert offered?(:supported)
    assert offered?({:limited, "within a limit"})
    refute offered?({:unsupported, "no such verb"})
  end

  defp variant(%{"with" => "ui_" <> _ = variant}), do: [variant]
  defp variant(_row), do: []

  defp offered?(:supported), do: true
  defp offered?({:limited, _limit}), do: true
  defp offered?({:unsupported, _reason}), do: false

  defp capabilities!(adapter) do
    {:ok, capabilities} = @adapters |> Path.join(adapter) |> Adapter.capabilities_path() |> Capabilities.load()
    capabilities
  end
end
