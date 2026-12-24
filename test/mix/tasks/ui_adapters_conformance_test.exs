defmodule Mix.Tasks.UiAdapters.ConformanceTest do
  use ExUnit.Case, async: false

  alias Mix.Tasks.UiAdapters.Conformance
  alias SymphonyElixir.UiDriver.FakeAdapter
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp

  @environment ~w(UI_ADAPTER UI_ADAPTER_DIRECTORY UI_ADAPTER_FIXTURE UI_PRODUCT UI_SKIPPED_TOOLS)

  setup do
    directory = Path.join(System.tmp_dir!(), "ui-adapters-#{System.unique_integer([:positive])}")
    folder = Path.join(directory, "web-fake")
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "capabilities.json"), Jason.encode!(FakeAdapter.capabilities()))
    File.write!(Path.join(folder, "conformance.json"), Jason.encode!(%{"fixtures" => %{"main" => FixtureApp.fixture(), "data-cy" => FixtureApp.fixture()}}))
    test = self()
    Application.put_env(:symphony_elixir, :ui_adapters_conformance_runner, &send(test, {:ran, &1}))

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :ui_adapters_conformance_runner)
      Enum.each(@environment, &System.delete_env/1)
      File.rm_rf(directory)
    end)

    %{directory: directory, folder: folder}
  end

  test "runs the conformance suite against the adapter's folder", %{directory: directory, folder: folder} do
    Conformance.run(["web-fake", "--adapters-directory", directory])

    assert_receive {:ran, ["test/ui_adapters/conformance", "--include", "ui_adapter_conformance", "--seed", "0", "--max-cases", "1", "--slowest", "25"]}
    assert System.get_env("UI_ADAPTER") == "web-fake"
    assert System.get_env("UI_ADAPTER_DIRECTORY") == folder
    assert System.get_env("UI_ADAPTER_FIXTURE") == "main"
  end

  test "runs a named fixture", %{directory: directory} do
    Conformance.run(["web-fake", "--fixture", "data-cy", "--adapters-directory", directory])
    assert_receive {:ran, _args}
    assert System.get_env("UI_ADAPTER_FIXTURE") == "data-cy"
  end

  test "with a product, runs every QA tool on it instead of the protocol's cases", %{directory: directory} do
    Conformance.run(["web-fake", "--product", "mac-app", "--skip", "ui_install,ui_update_feed", "--adapters-directory", directory])
    assert_receive {:ran, ["test/ui_adapters/conformance", "--include", "ui_tools_exercise" | _order]}
    assert {System.get_env("UI_PRODUCT"), System.get_env("UI_SKIPPED_TOOLS")} == {"mac-app", "ui_install,ui_update_feed"}
  end

  test "refuses a name that is not <platform>-<tool>, or no name" do
    assert_raise Mix.Error, ~r/"Playwright" is not an adapter name/, fn -> Conformance.run(["Playwright"]) end
    assert_raise Mix.Error, ~r/usage: mix ui_adapters.conformance <adapter>/, fn -> Conformance.run([]) end
  end

  test "refuses an adapter with no folder, invalid capabilities or no such fixture", %{directory: directory, folder: folder} do
    assert_raise Mix.Error, ~r/web-none does not exist/, fn -> Conformance.run(["web-none", "--adapters-directory", directory]) end
    assert_raise Mix.Error, ~r/has no fixture other/, fn -> Conformance.run(["web-fake", "--fixture", "other", "--adapters-directory", directory]) end

    File.write!(Path.join(folder, "capabilities.json"), Jason.encode!(Map.put(FakeAdapter.capabilities(), "adapter", "web-other")))
    assert_raise Mix.Error, ~r/names the adapter web-other, not web-fake/, fn -> Conformance.run(["web-fake", "--adapters-directory", directory]) end

    File.write!(Path.join(folder, "capabilities.json"), "{}")
    assert_raise Mix.Error, ~r/capabilities.json is invalid: /, fn -> Conformance.run(["web-fake", "--adapters-directory", directory]) end
    refute_received {:ran, _args}
  end

  test "runs the test task by default, which this test run has already run", %{directory: directory} do
    Application.delete_env(:symphony_elixir, :ui_adapters_conformance_runner)
    assert Conformance.run(["web-fake", "--adapters-directory", directory]) == :noop
  end
end
