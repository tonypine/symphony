defmodule SymphonyElixir.RepoManifest.RepoManifestsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Command, Product, Toolchain}

  @symphony_manifest Path.expand("../../../.symphony/manifest.yml", __DIR__)
  @formbricks_fixture Path.expand("../../fixtures/manifests/formbricks.yml", __DIR__)

  # Every key of a manifest whose value is a command Symphony expands.
  @command_keys ~w(check fix run related build)

  # A value for every placeholder the manifest format names.
  @bindings %{
    files: ["lib/a.ex", "test/a_test.exs"],
    sources: ["lib/a.ex"],
    test_names: ["Core.ShiftTests", "UI.RowTests"],
    module: "@formbricks/web",
    module_dir: "apps/web"
  }

  defp commands(%{} = map) do
    Enum.flat_map(map, fn
      {key, command} when key in @command_keys and is_binary(command) -> [command]
      {_key, value} -> commands(value)
    end)
  end

  defp commands(list) when is_list(list), do: Enum.flat_map(list, &commands/1)
  defp commands(_scalar), do: []

  defp unexpandable(manifest) do
    for command <- commands(manifest.raw), not match?({:ok, _argv}, Command.expand(command, @bindings)) do
      {command, Command.expand(command, @bindings)}
    end
  end

  defp named(entries, name), do: Enum.find(entries, &(&1["name"] == name))

  describe "Symphony's own .symphony/manifest.yml" do
    setup do
      assert {:ok, %RepoManifest{toolchains: [toolchain]} = manifest} = RepoManifest.parse(File.read!(@symphony_manifest))
      %{manifest: manifest, toolchain: toolchain}
    end

    test "runs on linux, with its Apple checks on macos only", %{manifest: manifest, toolchain: toolchain} do
      assert %Toolchain{host: :linux} = toolchain
      assert RepoManifest.host_kind(manifest) == :macos
      assert %{"hosts" => ["macos"]} = named(toolchain.types, "swift build")
      assert %{"hosts" => ["macos"]} = named(toolchain.tests, "swift tests")
    end

    test "checks format, compile with warnings as errors, credo and specs", %{toolchain: toolchain} do
      assert %{"check" => "mix format --check-formatted", "cost" => "fast"} = named(toolchain.format, "mix format")
      assert %{"check" => "mix compile --warnings-as-errors"} = named(toolchain.types, "compile")
      assert %{"check" => "mix credo --strict {files}"} = named(toolchain.lint, "credo")
      assert %{"check" => "mix specs.check"} = named(toolchain.lint, "specs check")
    end

    test "tests with mix cover.changed and types with Dialyzer as a slow check", %{manifest: manifest, toolchain: toolchain} do
      assert %{"run" => "mix cover.changed {files}", "related" => "mix cover.changed", "coverage" => true} =
               named(toolchain.tests, "exunit")

      assert %{"cost" => "slow", "files" => ["lib/**/*.ex"]} = dialyzer = named(toolchain.types, "dialyzer")
      assert dialyzer["check"] =~ "mix dialyzer"
      refute Enum.any?(manifest.raw["unmapped"], &(&1["what"] =~ "Dialyzer"))
    end

    test "runs every Elixir test when a shared engine file changes", %{toolchain: toolchain} do
      assert [%{"run" => "scripts/test-parts.sh", "when" => shared_engine_files}] = toolchain.wider

      for path <- ~w(lib/symphony_elixir/orchestrator.ex lib/symphony_elixir/dispatch/** lib/symphony_elixir/run_store.ex
                     lib/symphony_elixir/ticket_state.ex lib/symphony_elixir/pauses/**) do
        assert path in shared_engine_files
      end
    end

    test "is v6: the server's app from the old qa block, and Symphony.app's app, UI, Gallery and end-to-end suite", %{manifest: manifest} do
      assert manifest.version == 6
      assert manifest.raw["version"] == 6
      refute Map.has_key?(manifest.raw, "qa")

      server = Enum.find(manifest.products, &(&1.name == "Symphony server"))
      assert %Product.App{host: :macos, foreground: true, ready: "http://127.0.0.1:8090/api/v1/state"} = server.app
      assert %{"run" => "scripts/qa-server-start.sh", "env" => %{"SYMPHONY_VERIFICATION_PORT" => "8090"}} = server.app.start

      app = Enum.find(manifest.products, &(&1.name == "Symphony.app"))
      assert %Product{kind: :frontend, platform: :macos, path: "macos"} = app
      assert app.app.needs == ["Symphony server"]
      assert %{"SYMPHONY_QA_OPENROUTER_URL" => "http://127.0.0.1:4100/api"} = app.app.env
      assert Enum.map(app.app.builds, & &1.name) == ["release pair", "update feed"]
      assert %Product.Ui{adapter: "macos-appium", target: %{bundle_id: "com.tonypine.symphony.bar"}} = app.ui
      assert %Product.Catalog{kind: :gallery, product: "SymphonyGallery"} = app.catalog

      assert %Product.E2e{tool: "xcuitest", needs: [:desktop], run: run} = app.e2e
      assert run == "xcodebuild test -project UITests/SymphonyWindowTests.xcodeproj -scheme SymphonyWindowTests -only-testing:SymphonyWindowTests/HomeDragTests"
      assert File.exists?("macos/UITests/SymphonyWindowTests/HomeDragTests.swift")
      assert {:ok, [%Product{name: "Symphony server"}, %Product{name: "Symphony.app"}]} = RepoManifest.app_order(manifest, "Symphony.app")
    end

    test "every command expands, with no unsupported placeholder", %{manifest: manifest} do
      assert commands(manifest.raw) != []
      assert unexpandable(manifest) == []
    end
  end

  describe "the Formbricks draft manifest" do
    setup do
      assert {:ok, %RepoManifest{toolchains: [toolchain]} = manifest} = RepoManifest.parse(File.read!(@formbricks_fixture))
      %{manifest: manifest, toolchain: toolchain}
    end

    test "runs on linux only", %{manifest: manifest, toolchain: toolchain} do
      assert %Toolchain{host: :linux} = toolchain
      assert RepoManifest.host_kind(manifest) == :linux
    end

    test "tests with vitest; its Playwright suite is the web app's end-to-end suite, never a test runner", %{toolchain: toolchain} do
      assert Enum.any?(toolchain.tests, &(&1["tool"] == "vitest"))
      refute Enum.any?(toolchain.tests, &(&1["tool"] == "playwright" or &1["run"] =~ "playwright"))
    end

    test "is v6: the web app runs as CI's end-to-end job runs it, driven by Playwright with data-testid", %{manifest: manifest} do
      assert manifest.version == 6
      web = Enum.find(manifest.products, &(&1.name == "@formbricks/web"))

      assert %Product.E2e{tool: "playwright", run: "pnpm -w run test:e2e", needs: []} = web.e2e
      assert %Product.Ui{adapter: "web-playwright", target: %{base_url: "http://localhost:3000", test_id_attribute: "data-testid"}} = web.ui
      assert %Product.App{foreground: true, ready: "http://localhost:3000/health"} = web.app
      assert "postgres" in web.app.services
      assert %{"boxes" => ["e2e"]} = named(manifest.raw["ci"], "Run E2E Tests")
      refute Enum.any?(manifest.raw["unmapped"], &(&1["what"] =~ "Playwright end-to-end"))
    end

    test "every command expands, with no unsupported placeholder", %{manifest: manifest} do
      assert commands(manifest.raw) != []
      assert unexpandable(manifest) == []
    end
  end
end
