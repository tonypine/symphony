defmodule SymphonyElixir.UiDriver.AdapterTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.UiDriver.Adapter
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp

  setup do
    folder = Path.join(System.tmp_dir!(), "ui-adapter-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf(folder) end)
    %{folder: folder}
  end

  defp write_conformance(folder, contents), do: File.write!(Path.join(folder, "conformance.json"), contents)

  test "an adapter is named <platform>-<tool>" do
    assert Adapter.valid_name?("web-playwright")
    assert Adapter.valid_name?("android-appium")
    refute Adapter.valid_name?("Playwright")
    refute Adapter.valid_name?("web_playwright")
    refute Adapter.valid_name?(nil)
    assert Adapter.platform("macos-appium") == "macos"
  end

  test "names its executable and capabilities in its folder", %{folder: folder} do
    assert Adapter.executable(folder) == Path.join(folder, "bin/adapter")
    assert Adapter.capabilities_path(folder) == Path.join(folder, "capabilities.json")
    assert Adapter.default_fixture() == "main"
  end

  test "reads a fixture of conformance.json", %{folder: folder} do
    write_conformance(folder, Jason.encode!(%{"fixtures" => %{"main" => FixtureApp.fixture()}}))
    assert {:ok, %{"target" => %{"test_id_attribute" => "data-cy"}}} = Adapter.fixture(folder, "main")
  end

  test "refuses a missing, malformed or incomplete fixture", %{folder: folder} do
    assert {:error, message} = Adapter.fixture(folder, "main")
    assert message =~ "conformance.json cannot be read"

    write_conformance(folder, "{")
    assert {:error, message} = Adapter.fixture(folder, "main")
    assert message =~ "is not JSON"

    write_conformance(folder, ~s({"fixture": {}}))
    assert {:error, message} = Adapter.fixture(folder, "main")
    assert message =~ "has no fixtures object"

    write_conformance(folder, Jason.encode!(%{"fixtures" => %{"main" => %{"target" => %{}}, "data-cy" => FixtureApp.fixture()}}))
    assert {:error, message} = Adapter.fixture(folder, "other")
    assert message =~ "has no fixture other; it has: data-cy, main"
    assert {:error, message} = Adapter.fixture(folder, "main")
    assert message =~ "fixture main needs a target and the views home and other"
  end

  test "keeps only PATH, HOME, TMPDIR and the locale of Symphony's environment" do
    for name <- ~w(PATH HOME TMPDIR LANG LC_ALL), do: assert(Adapter.kept_environment?(name))
    for name <- ~w(SYMPHONY_SECRET_KEY_BASE GITHUB_TOKEN LINEAR_API_KEY UI_EVIDENCE_DIR), do: refute(Adapter.kept_environment?(name))
  end

  test "an adapter's temporary folder is Symphony's, or the one it is given", %{folder: folder} do
    File.mkdir_p!(Path.join(folder, "bin"))
    File.write!(Adapter.executable(folder), "#!/bin/sh\necho \"$TMPDIR\"\n")
    File.chmod!(Adapter.executable(folder), 0o755)

    symphonys = {Adapter.connect(folder, folder), System.tmp_dir!()}
    given = {Adapter.connect(folder, folder, "/kept"), "/kept"}

    for {connect, temporary} <- [symphonys, given] do
      {:ok, port} = connect.()
      said = temporary <> "\n"
      assert_receive {^port, {:data, ^said <> _ended}}, 5_000
      Port.close(port)
    end
  end

  test "connecting without an executable fails", %{folder: folder} do
    assert {:error, {:no_executable, path}} = Adapter.connect(folder, folder).()
    assert path == Adapter.executable(folder)
  end
end
