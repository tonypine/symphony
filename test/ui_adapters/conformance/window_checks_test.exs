defmodule SymphonyElixir.UiAdapters.WindowChecksTest do
  # The old QA driver's XCUITest cases (retired from macos/UITests/SymphonyE2ETests) as conformance
  # cases, one per XCUITest case (priv/ui_driver/xcuitest_mapping.json), against the adapter
  # `mix ui_adapters.conformance <adapter>` names; an adapter with no window pads passes them.
  use ExUnit.Case, async: false

  alias SymphonyElixir.UiAdapterConformance, as: Cases
  alias SymphonyElixir.UiAdapterWindowChecks, as: WindowChecks

  @moduletag :ui_adapter_conformance
  @moduletag timeout: 600_000

  # One adapter process for the module's cases, each starting its own app session on it.
  setup_all do
    context = Cases.share_adapter(Cases.context_from_environment())
    on_exit(fn -> Cases.close_adapter(context) end)
    %{context: context}
  end

  for %{"conformance_case" => name} <- WindowChecks.mapping() do
    test("window #{name}", %{context: context}, do: WindowChecks.run(context, unquote(name)))
  end
end
