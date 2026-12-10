defmodule SymphonyElixir.UiAdapters.WindowTestMappingTest do
  # The mapping of the old QA driver's window tests onto conformance cases holds every window test
  # once, each with a case the window checks run.
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiAdapterConformance, as: Cases
  alias SymphonyElixir.UiAdapterWindowChecks, as: WindowChecks

  @window_tests Path.expand("../../macos/UITests/SymphonyWindowTests", __DIR__)
  @mapping_file Path.expand("../../priv/ui_driver/window_test_mapping.json", __DIR__)
  @tool_mapping_file Path.expand("../../priv/ui_driver/tool_mapping.json", __DIR__)

  # The four classes of the old QA driver (QaScrollTests, QaKeyTests, QaDragTests,
  # QaAppearanceTests) are deleted: the mapping is their record, and each of their checks is a case
  # the macOS adapter (Mac2) runs on its window pads.
  @retired_classes ~w(QaScrollTests QaKeyTests QaDragTests QaAppearanceTests)
  @macos_adapter_conformance Path.expand("../../adapters/macos-appium/conformance.json", __DIR__)

  test "every check of the four deleted window test classes has a named case the macOS adapter runs" do
    for class <- @retired_classes, do: refute(File.exists?(Path.join(@window_tests, class <> ".swift")), "#{class} is not deleted")

    mapping = WindowChecks.mapping()
    window_tests = Enum.map(mapping, & &1["window_test"])

    assert length(window_tests) == 18
    assert Enum.uniq(window_tests) == window_tests
    assert window_tests |> Enum.map(&(&1 |> String.split(".") |> hd())) |> Enum.uniq() |> Enum.sort() == Enum.sort(@retired_classes)
    assert Enum.map(mapping, & &1["conformance_case"]) == WindowChecks.names()

    macos_pads = macos_adapter_window_pads()
    for %{"window_test" => test, "pad" => pad} <- mapping, do: assert(pad in macos_pads, "#{test}: the macOS adapter has no #{pad} pad")
  end

  test "every conformance tool case is named once, with old QA tools tool_mapping.json maps" do
    %{"tool_cases" => tool_cases} = @mapping_file |> File.read!() |> Jason.decode!()
    %{"tools" => tools} = @tool_mapping_file |> File.read!() |> Jason.decode!()
    old_tools = MapSet.new(tools, & &1["old"])

    assert Enum.map(tool_cases, & &1["tool_case"]) == Cases.tool_cases()

    for %{"tool_case" => tool} = entry <- tool_cases do
      assert [_one | _more] = olds = entry["old_tools"], "#{tool} names no old QA tool"
      assert entry["conformance_case"] == "tool #{tool}"
      for old <- olds, do: assert(MapSet.member?(old_tools, old), "#{old} is not an old QA tool tool_mapping.json maps")
    end
  end

  test "an adapter without window pads passes every case without a session; an unknown case is refused" do
    context = %{fixture: %{}, connect: fn -> flunk("no session opens") end}
    for name <- WindowChecks.names(), do: assert(:ok = WindowChecks.run(context, name))
    assert_raise ArgumentError, fn -> WindowChecks.run(context, "no such case") end
  end

  defp macos_adapter_window_pads do
    %{"fixtures" => fixtures} = @macos_adapter_conformance |> File.read!() |> Jason.decode!()
    Enum.flat_map(fixtures, fn {_name, fixture} -> fixture |> Map.get("window_pads", %{}) |> Map.keys() end)
  end
end
