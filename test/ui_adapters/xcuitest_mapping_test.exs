defmodule SymphonyElixir.UiAdapters.XcuitestMappingTest do
  # The mapping of the old QA driver's XCUITest cases onto conformance cases holds every XCUITest case
  # once, each with a case the window checks run.
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiAdapterConformance, as: Cases
  alias SymphonyElixir.UiAdapterWindowChecks, as: WindowChecks

  @xcuitest_folder Path.expand("../../macos/UITests/SymphonyE2ETests", __DIR__)
  @mapping_file Path.expand("../../priv/ui_driver/xcuitest_mapping.json", __DIR__)
  @tool_mapping_file Path.expand("../../priv/ui_driver/tool_mapping.json", __DIR__)

  # The four classes of the old QA driver (QaScrollTests, QaKeyTests, QaDragTests,
  # QaAppearanceTests) are deleted: the mapping is their record, and each of their checks is a case
  # the macOS adapter (Mac2) runs on its window pads.
  @retired_classes ~w(QaScrollTests QaKeyTests QaDragTests QaAppearanceTests)
  @macos_adapter_conformance Path.expand("../../adapters/macos-appium/conformance.json", __DIR__)

  test "every check of the four deleted XCUITest classes has a named case the macOS adapter runs" do
    for class <- @retired_classes, do: refute(File.exists?(Path.join(@xcuitest_folder, class <> ".swift")), "#{class} is not deleted")

    mapping = WindowChecks.mapping()
    xcuitest_cases = Enum.map(mapping, & &1["xcuitest_case"])

    assert length(xcuitest_cases) == 18
    assert Enum.uniq(xcuitest_cases) == xcuitest_cases
    assert xcuitest_cases |> Enum.map(&(&1 |> String.split(".") |> hd())) |> Enum.uniq() |> Enum.sort() == Enum.sort(@retired_classes)
    assert mapping |> Enum.map(& &1["conformance_case"]) |> Enum.uniq() == WindowChecks.names()

    macos_pads = macos_adapter_window_pads()
    for %{"xcuitest_case" => test, "pad" => pad} <- mapping, do: assert(pad in macos_pads, "#{test}: the macOS adapter has no #{pad} pad")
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

  test "a drag is one press, one release where it was aimed and several moves, however many AppKit merged in a frame" do
    assert WindowChecks.one_drag?("Drag: down 1 moved 27 up 1 dx 120 dy 50", 120, 50)
    assert WindowChecks.one_drag?("Drag: down 1 moved 30 up 1 dx 121 dy 49", 120, 50)

    for label <- ["down 1 moved 1 up 1 dx 120 dy 50", "down 2 moved 27 up 1 dx 120 dy 50", "down 1 moved 27 up 0 dx 120 dy 50", "down 1 moved 27 up 1 dx 100 dy 50"],
        do: refute(WindowChecks.one_drag?("Drag: " <> label, 120, 50))

    refute WindowChecks.one_drag?("Drag: none", 120, 50)
  end

  defp macos_adapter_window_pads do
    %{"fixtures" => fixtures} = @macos_adapter_conformance |> File.read!() |> Jason.decode!()
    Enum.flat_map(fixtures, fn {_name, fixture} -> fixture |> Map.get("window_pads", %{}) |> Map.keys() end)
  end
end
