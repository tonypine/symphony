defmodule SymphonyElixir.UiDriver.RegistryTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiDriver.{Adapter, Capabilities, Registry}

  @adapters_directory Path.expand("../../../adapters", __DIR__)

  test "web-playwright is the web platform's adapter, run by node from bin/adapter.mjs" do
    playwright = %{name: "web-playwright", platforms: ["web"], default_for: ["web"], runtime: "node", entry: "bin/adapter.mjs"}

    # The first read of the registry: compiling the QA prompts in this process has done one already.
    :persistent_term.erase({Registry, :entries})
    assert Registry.adapter("web-playwright") == {:ok, playwright}
    assert Registry.default_for("web") == {:ok, playwright}
    assert Registry.adapter("web-selenium") == {:error, :unknown_adapter}
    assert Registry.default_for("windows") == {:error, :unknown_adapter}
  end

  test "macos-appium is the macOS platform's adapter, run by node from bin/adapter.mjs" do
    appium = %{name: "macos-appium", platforms: ["macos"], default_for: ["macos"], runtime: "node", entry: "bin/adapter.mjs"}

    assert Registry.adapter("macos-appium") == {:ok, appium}
    assert Registry.default_for("macos") == {:ok, appium}
  end

  test "android-appium is the Android platform's adapter, run by node from bin/adapter.mjs" do
    appium = %{name: "android-appium", platforms: ["android"], default_for: ["android"], runtime: "node", entry: "bin/adapter.mjs"}

    assert Registry.adapter("android-appium") == {:ok, appium}
    assert Registry.default_for("android") == {:ok, appium}
  end

  test "every registered adapter has its folder, an executable and capabilities that name it" do
    for {name, entry} <- Registry.entries() do
      folder = Path.join(@adapters_directory, name)

      assert File.regular?(Adapter.executable(folder)), "#{name} has no bin/adapter"
      assert File.regular?(Path.join(folder, entry.entry)), "#{name} has no #{entry.entry}"
      assert {:ok, %Capabilities{adapter: ^name}} = Capabilities.load(Adapter.capabilities_path(folder))
      assert {:ok, _fixture} = Adapter.fixture(folder, Adapter.default_fixture())
    end
  end

  test "every adapter folder is registered; the template is not an adapter" do
    folders = @adapters_directory |> File.ls!() |> Enum.filter(&File.dir?(Path.join(@adapters_directory, &1)))

    assert "_template" in folders
    assert Enum.sort(folders -- ["_template"]) == Enum.sort(Map.keys(Registry.entries()))
  end

  test "an entry needs an adapter's name, its own platform, a runtime and an entry" do
    assert Registry.parse!("") == %{}
    assert Registry.parse!("# no adapter yet\n") == %{}

    assert_raise ArgumentError, ~r/not an adapter name/, fn ->
      Registry.parse!("Playwright: {platforms: [web], runtime: node, entry: bin/adapter.mjs}")
    end

    assert_raise ArgumentError, ~r/does not drive its own platform web/, fn ->
      Registry.parse!("web-playwright: {platforms: [macos], runtime: node, entry: bin/adapter.mjs}")
    end

    assert_raise ArgumentError, ~r/default for a platform it does not drive/, fn ->
      Registry.parse!("web-playwright: {platforms: [web], default_for: [macos], runtime: node, entry: bin/adapter.mjs}")
    end

    assert_raise ArgumentError, ~r/needs platforms, a runtime and an entry/, fn ->
      Registry.parse!("web-playwright: {platforms: [web]}")
    end
  end

  test "a platform has one default adapter at most; an entry with no defaults is no platform's" do
    two_defaults = """
    web-playwright: {platforms: [web], default_for: [web], runtime: node, entry: bin/adapter.mjs}
    web-selenium: {platforms: [web], default_for: [web], runtime: java, entry: bin/adapter.jar}
    """

    assert_raise ArgumentError, ~r/more than one adapter is the default for web/, fn -> Registry.parse!(two_defaults) end

    entries = Registry.parse!("web-selenium: {platforms: [web], runtime: java, entry: bin/adapter.jar}")
    assert {:ok, %{default_for: []}} = Registry.adapter(entries, "web-selenium")
    assert Registry.default_for(entries, "web") == {:error, :unknown_adapter}
  end
end
