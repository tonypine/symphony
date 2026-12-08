defmodule SymphonyElixir.UiAdapters.WindowTestMappingTest do
  # The mapping of the old QA driver's window tests onto conformance cases holds every window test
  # once, each with a case the window checks run.
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiAdapterWindowChecks, as: WindowChecks

  @window_tests Path.expand("../../macos/UITests/SymphonyWindowTests", __DIR__)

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

  test "an adapter without window pads passes every case without a session; an unknown case is refused" do
    context = %{fixture: %{}, connect: fn -> flunk("no session opens") end}
    for name <- WindowChecks.names(), do: assert(:ok = WindowChecks.run(context, name))
    assert_raise ArgumentError, fn -> WindowChecks.run(context, "no such case") end
  end
end
