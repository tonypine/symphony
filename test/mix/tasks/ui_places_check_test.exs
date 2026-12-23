defmodule Mix.Tasks.UiPlaces.CheckTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.UiPlaces.Check
  alias SymphonyElixir.UiDriver.FakeAdapter
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp

  @environment ~w(UI_ADAPTER UI_ADAPTER_DIRECTORY UI_ADAPTER_FIXTURE UI_PRODUCT UI_SKIPPED_TOOLS UI_PLACES UI_BUILT)

  setup do
    root = Path.join(System.tmp_dir!(), "ui-places-check-#{System.unique_integer([:positive])}")
    folder = Path.join(root, "adapters/web-fake")
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "capabilities.json"), Jason.encode!(FakeAdapter.capabilities()))
    File.write!(Path.join(folder, "conformance.json"), Jason.encode!(%{"fixtures" => %{"main" => FixtureApp.fixture()}}))
    test = self()
    Application.put_env(:symphony_elixir, :ui_adapters_conformance_runner, &send(test, {:ran, &1}))

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :ui_adapters_conformance_runner)
      Enum.each(@environment, &System.delete_env/1)
      File.rm_rf(root)
    end)

    %{root: root, adapters: Path.join(root, "adapters")}
  end

  defp git!(directory, arguments) do
    identity = ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"]
    {output, 0} = System.cmd("git", identity ++ arguments, cd: directory, stderr_to_stdout: true)
    String.trim(output)
  end

  defp manifest(places) do
    part = %{
      "id" => "site",
      "kind" => "client",
      "platforms" => ["web"],
      "paths" => ["src/**"],
      "delivery" => "deploy",
      "source" => "src/index.html",
      "ui" => %{"web" => %{"app_id" => "http://127.0.0.1:1", "places" => places}}
    }

    Jason.encode!(%{"version" => 7, "status" => "mapped", "facts_hash" => "0123456789abcdef", "parts" => [part], "toolchain" => %{"host" => "linux"}})
  end

  defp place(url, files), do: %{"description" => url, "open" => %{"url" => url}, "proof" => %{"test_id" => url}, "files" => files}

  # A repository whose site has two places: its first commit, and the folder it is in.
  defp repository(root) do
    repository = Path.join(root, "repository")
    File.mkdir_p!(Path.join(repository, ".symphony"))
    File.mkdir_p!(Path.join(repository, "src"))
    for file <- ~w(home.html orders.html), do: File.write!(Path.join([repository, "src", file]), file)
    File.write!(Path.join(repository, ".symphony/manifest.yml"), manifest(%{"home" => place("/", ["src/home.html"]), "orders" => place("/orders", ["src/orders.html"])}))
    git!(repository, ["init", "-q"])
    git!(repository, ["add", "-A"])
    git!(repository, ["commit", "-qm", "first"])
    {repository, git!(repository, ["rev-parse", "HEAD"])}
  end

  test "checks every place of the product, or those it names, with the adapter as the conformance suite runs it", %{adapters: adapters} do
    Check.run(["web-fake", "--product", "fixture", "--adapters-directory", adapters])
    assert_receive {:ran, ["test/ui_adapters/conformance", "--include", "ui_places_check" | _order]}
    assert {System.get_env("UI_PRODUCT"), System.get_env("UI_PLACES")} == {"fixture", ""}

    Check.run(["web-fake", "--product", "fixture", "--places", "home,other", "--adapters-directory", adapters])
    assert_receive {:ran, _arguments}
    assert {System.get_env("UI_PLACES"), System.get_env("UI_BUILT")} == {"home,other", "false"}

    Check.run(["web-fake", "--product", "fixture", "--built", "--adapters-directory", adapters])
    assert_receive {:ran, _arguments}
    assert System.get_env("UI_BUILT") == "true"
    assert capture_io(fn -> Check.run(["web-fake", "--product", "fixture", "--list"]) end) =~ ~s(places=["all"])
  end

  test "lists the places the change reaches since the base: by a file of the screen, or the place's own entry", %{root: root} do
    {repository, base} = repository(root)
    list = fn -> capture_io(fn -> File.cd!(repository, fn -> Check.run(["web-playwright", "--product", "site", "--base", base, "--list"]) end) end) end
    assert list.() =~ "places=[]"
    assert capture_io(fn -> File.cd!(repository, fn -> Check.run(["web-playwright", "--product", "site", "--base", base]) end) end) =~ "The change reaches no place of site."

    File.write!(Path.join(repository, "src/orders.html"), "changed")
    git!(repository, ["commit", "-qam", "orders"])
    assert list.() =~ ~s(places=["orders"])

    File.write!(Path.join(repository, ".symphony/manifest.yml"), manifest(%{"home" => place("/home", ["src/home.html"]), "orders" => place("/orders", ["src/orders.html"])}))
    git!(repository, ["commit", "-qam", "home moved"])
    assert list.() =~ ~s(places=["home","orders"])
    refute_received {:ran, _arguments}
  end

  test "a base with no manifest has every place new; a product, a base or a manifest that is not there fails by name", %{root: root} do
    {repository, _base} = repository(root)
    run = fn arguments -> capture_io(fn -> File.cd!(repository, fn -> Check.run(["web-playwright" | arguments]) end) end) end
    File.rm!(Path.join(repository, ".symphony/manifest.yml"))
    git!(repository, ["commit", "-qam", "no manifest"])
    none = git!(repository, ["rev-parse", "HEAD"])
    assert_raise Mix.Error, ~r/the manifest at HEAD could not be read/, fn -> run.(["--product", "site", "--base", none]) end

    File.write!(Path.join(repository, ".symphony/manifest.yml"), manifest(%{"home" => place("/", ["src/home.html"])}))
    git!(repository, ["add", "-A"])
    git!(repository, ["commit", "-qm", "manifest"])
    assert run.(["--product", "site", "--base", none, "--list"]) =~ ~s(places=["home"])
    assert_raise Mix.Error, ~r/desk is no product of .symphony\/manifest.yml that web-playwright drives/, fn -> run.(["--product", "desk", "--base", none]) end
    assert_raise Mix.Error, ~r/what changed since nowhere could not be read/, fn -> run.(["--product", "site", "--base", "nowhere"]) end
    assert_raise Mix.Error, ~r/usage: mix ui_places.check <adapter> --product <product>/, fn -> Check.run(["web-playwright"]) end
    assert_raise Mix.Error, ~r/usage:/, fn -> Check.run(["Playwright", "--product", "site"]) end
  end
end
