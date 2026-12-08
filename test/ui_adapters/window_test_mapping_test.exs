defmodule SymphonyElixir.UiAdapters.WindowTestMappingTest do
  # The mapping of the old QA driver's window tests onto conformance cases holds every window test
  # once, each with a case the window checks run.
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiAdapterConformance, as: Cases
  alias SymphonyElixir.UiAdapterWindowChecks, as: WindowChecks

  @window_tests Path.expand("../../macos/UITests/SymphonyWindowTests", __DIR__)
  @mapping_file Path.expand("../../priv/ui_driver/window_test_mapping.json", __DIR__)
  @tool_mapping_file Path.expand("../../priv/ui_driver/tool_mapping.json", __DIR__)

  test "every window test of the Qa window test classes maps to one case the window checks run" do
    tests =
      for file <- Path.wildcard(Path.join(@window_tests, "Qa{Scroll,Key,Drag,Appearance}Tests.swift")),
          class = Path.basename(file, ".swift"),
          [_whole, function] <- Regex.scan(~r/func (test\w+)\(/, File.read!(file)),
          do: "#{class}.#{function}"

    mapping = WindowChecks.mapping()
    assert length(tests) == 18
    assert Enum.sort(Enum.map(mapping, & &1["window_test"])) == Enum.sort(tests)
    assert Enum.map(mapping, & &1["conformance_case"]) == WindowChecks.names()
  end

  test "every conformance tool case is named once, with old QA tools tool_mapping.json maps" do
    %{"tool_cases" => tool_cases} = @mapping_file |> File.read!() |> Jason.decode!()
    %{"tools" => tools} = @tool_mapping_file |> File.read!() |> Jason.decode!()
    old_tools = MapSet.new(tools, & &1["old"])

    assert Enum.map(tool_cases, & &1["tool_case"]) == Cases.tool_cases()

    for %{"tool_case" => tool, "old_tools" => [_one | _more] = olds, "conformance_case" => name} <- tool_cases do
      assert name == "tool #{tool}"
      for old <- olds, do: assert(MapSet.member?(old_tools, old), "#{old} is not an old QA tool tool_mapping.json maps")
    end
  end

  test "an adapter without window pads passes every case without a session; an unknown case is refused" do
    context = %{fixture: %{}, connect: fn -> flunk("no session opens") end}
    for name <- WindowChecks.names(), do: assert(:ok = WindowChecks.run(context, name))
    assert_raise ArgumentError, fn -> WindowChecks.run(context, "no such case") end
  end
end
