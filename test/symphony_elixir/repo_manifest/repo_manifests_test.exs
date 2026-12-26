defmodule SymphonyElixir.RepoManifest.RepoManifestsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RemoteRuns.QaProducts
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Command, DirectCalls, LaunchSettings, Part, Product, Reach, Scenario, Toolchain}
  alias SymphonyElixir.Runner.{AppServices, QaSteps, QaTarget, UiTools}
  alias SymphonyElixir.StepList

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

    test "is v7: a map whose parts, connections and scenarios resolve and own every file the repository tracks", %{manifest: manifest} do
      assert manifest.version == 7
      refute Map.has_key?(manifest.raw, "upgraded_from")
      refute Map.has_key?(manifest.raw, "products")

      {listed, 0} = System.cmd("git", ["ls-files"])
      assert :ok = RepoManifest.check_tree(manifest, String.split(listed, "\n", trim: true))

      for part <- manifest.parts, path <- part.paths, do: assert(File.exists?(path), "#{part.id} claims #{path}, which is not here")

      assert %Part{kind: :catalog, catalogs: ["ui-library"], build: [%{"run" => "make -C macos gallery-app"}]} = Enum.find(manifest.parts, &(&1.id == "gallery"))
      assert %Part{kind: :runtime} = Enum.find(manifest.parts, &(&1.id == "vm-sandbox"))

      workflows = for %{workflow: workflow} when is_binary(workflow) <- manifest.scenarios, do: workflow
      assert ".github/workflows/macos-e2e.yml" in workflows
      assert ".github/workflows/linux-host-e2e.yml" in workflows
    end

    # Every consumer of the manifest's products and scenarios answers from the real map, as it did
    # from the products it replaced (the SY-60 gap: nothing tested the consumers against this file).
    test "every consumer answers from the real map", %{manifest: manifest} do
      # QA: the pass drives the app, never the gallery, and opens on the app's pages.
      assert {:ok, "mac-app"} = QaSteps.pass_product(manifest, [%{part: "mac-app", platform: :macos, catalogs: ["gallery"]}])
      assert "inbox" in QaSteps.pages(manifest, "mac-app")
      app = Enum.find(manifest.products, &(&1.name == "mac-app"))
      assert %Product.Ui{adapter: "macos-appium", target: %{bundle_id: "com.tonypine.symphony.bar", build: "qa app"}} = app.ui
      assert [%Product.Catalog{kind: :gallery, product: "gallery"}] = app.catalogs
      assert LaunchSettings.values(app, "appearance") == ["dark", "light"]
      assert app.ui.window_sizes == %{"minimum" => {1440, 900}, "desktop" => {2460, 1360}}
      # A pass whose checks name no size opens Symphony's app, and draws its gallery, at its minimum alone.
      minimum = %{name: "minimum", width: 1440, height: 900}
      assert %{qa_target: %{window: ^minimum}, gallery_windows: [^minimum]} = QaTarget.read(%{}, app)
      # The gallery is an app of its own, which can be open beside Symphony.app, and draws with no app started.
      gallery = Enum.find(manifest.products, &(&1.name == "gallery"))
      assert %Product{kind: :catalog, ui: %Product.Ui{target: %{build: "gallery app", bundle_id: "com.tonypine.symphony.gallery"}}} = gallery
      assert UiTools.catalog_needs_no_app?(manifest, "mac-app")

      assert QaProducts.prompt_section(manifest) =~
               "**mac-app**, driven by `macos-appium`:\n  - `window`, the size it opens at, always named: mac-app declares `minimum` (1440x900 px), `desktop` (2460x1360 px); or"

      assert QaProducts.prompt_section(manifest) =~ "  - Launch settings, the only ones `settings` takes, with `appearance` always named:\n    - `api_fixtures`: "
      assert QaProducts.prompt_section(manifest) =~ "  - `environment` of a verdict's step walked on it: `fixture` when"
      refute QaProducts.prompt_section(manifest) =~ "**gallery**"

      # The app environment: the server's app starts before the app's, which reaches it over http.
      server = Enum.find(manifest.products, &(&1.name == "server"))
      assert %Product.App{host: :macos, foreground: true, ready: "http://127.0.0.1:8090/api/v1/state"} = server.app
      assert {:ok, [%Product{name: "server"}, %Product{name: "mac-app"}]} = RepoManifest.app_order(manifest, "mac-app")
      assert RepoManifest.macos_app_needs_server?(manifest)
      assert AppServices.needed(manifest) == []

      # Placement with no change to read (a fresh branch): the repository's, the app's desktop suite.
      assert RepoManifest.placement(manifest, :implementation) == [{:macos, %{"desktop" => true}}]
      assert RepoManifest.placement(manifest, :qa) == [{:macos, %{"desktop" => true}}]

      # What each kind of change reaches, the QA passes it gets, where its runs go and the services they start.
      mac_pass = %{part: "mac-app", platform: :macos, catalogs: []}
      cli_pass = %{part: "cli", platform: nil, catalogs: []}

      for {files, parts, passes, coding_host} <- [
            # A backend file: its clients through their connections; its coding run on Linux. The
            # runner and the host agent call remote-runs and infrastructure, not the rest of it.
            {["lib/symphony_elixir/orchestrator.ex"], ~w(server cli run-store mac-app github), [cli_pass, mac_pass], [linux: %{}]},
            # A run on a host: the server it ships in, and the runner and host agent that call it.
            {["lib/symphony_elixir/remote_runs/host_run.ex"], ~w(server remote-runs cli runner run-store host-agent mac-app github), [cli_pass, mac_pass], [linux: %{}]},
            # The UI library: the app, with the gallery as the pass's instrument; the app's suite needs a desktop.
            {["macos/Sources/SymphonyBarUI/Row.swift"], ~w(ui-library mac-app gallery), [%{mac_pass | catalogs: ["gallery"]}], [macos: %{"desktop" => true}]},
            # The gallery alone: machine checks only (it builds, its stories render), on a Mac.
            {["macos/Gallery/RowStories.swift"], ~w(gallery), [], [macos: %{}]},
            # The runner, on Linux and macOS: no client, Linux.
            {["lib/symphony_elixir/runner/walk.ex"], ~w(runner host-agent), [], [linux: %{}]},
            {["docs/configuration.md"], [], [], [linux: %{}]}
          ] do
        reach = Reach.trace(manifest, files)
        assert {reach.parts, reach.qa_passes, reach.unowned_files} == {parts, passes, []}, inspect(files)
        assert RepoManifest.placement(manifest, :implementation, files: files) == coding_host, inspect(files)
        assert reach.catalogs == Enum.filter(["gallery"], &(&1 in parts)), inspect(files)
      end

      # QA goes where its passes' clients run: the app's on a Mac's desktop, the command line's on Linux.
      assert RepoManifest.placement(manifest, :qa, qa_passes: [mac_pass]) == [{:macos, %{"desktop" => true}}]
      assert RepoManifest.placement(manifest, :qa, qa_passes: [cli_pass]) == [{:linux, %{}}]

      # Only the services of the clients a pass drives start; Symphony's app needs its server, no container.
      assert AppServices.needed(manifest, ["mac-app"]) == []
      assert AppServices.needed(manifest, ["cli"]) == []

      # The End-to-end tests step: the app's suite runs for the app and the library it uses, for its
      # own files; never for the manifest, the gallery alone, the server or the docs.
      assert [%Scenario{id: "mac-home", tool: "xcuitest", needs: [:desktop], dir: "macos"}] = StepList.e2e_scenarios(manifest)

      for files <- [["macos/Sources/SymphonyBar/App.swift"], ["macos/Sources/SymphonyBarUI/Row.swift"], ["macos/UITests/SymphonyE2ETests/HomeTests.swift"]] do
        assert [%Scenario{id: "mac-home"}] = StepList.e2e_scenarios(manifest, files), inspect(files)
      end

      for files <- [[".symphony/manifest.yml"], ["macos/Gallery/RowStories.swift"], ["lib/symphony_elixir/runner/qa_steps.ex"], ["docs/configuration.md"], ["host_agent/main.go"]] do
        assert StepList.e2e_scenarios(manifest, files) == [], inspect(files)
      end

      assert File.exists?("macos/UITests/SymphonyE2ETests/HomeTests.swift")

      # The scenarios CI runs, skipped when a change reaches none of what they cover
      # (mix manifest.reached_scenarios): the host jobs for the engine, the runner, the host agent,
      # the GitHub stand-in and their own files; never for the app, the gallery or the docs.
      host_jobs = ~w(linux-host-e2e macos-e2e)
      reached = fn files -> manifest |> RepoManifest.reached_scenarios(files) |> Enum.map(& &1.id) end

      for {files, scenarios} <- [
            {["lib/symphony_elixir/ticket_plan.ex"], []},
            {["lib/symphony_elixir/orchestrator.ex"], []},
            {["lib/symphony_elixir/remote_runs/host_run.ex"], host_jobs},
            {["lib/symphony_elixir_web/controllers/run_api_controller.ex"], host_jobs},
            {["lib/symphony_elixir/infrastructure/address.ex"], host_jobs},
            {["lib/symphony_elixir/runner/walk.ex"], host_jobs ++ ["ui-adapters-conformance"]},
            {["host_agent/main.go"], host_jobs},
            {["test/support/stubs/github.py"], host_jobs},
            # The runner runs in the run image, so a change to it reaches what the runner reaches.
            {["images/run/Dockerfile"], host_jobs ++ ["ui-adapters-conformance"]},
            {["scripts/ci/host-e2e/scripted_model.py"], ["linux-host-e2e"]},
            {["scripts/ci/host-e2e/macos-run.json"], ["macos-e2e"]},
            {["scripts/ci/host-e2e/ui_session.py"], ["macos-e2e"]},
            {["test/fixtures/remote_run_e2e/mac_repo/App/Hello/main.swift"], ["macos-e2e"]},
            {[".github/workflows/macos-e2e.yml"], ["macos-e2e"]},
            {["adapters/web-playwright/index.js"], ["linux-host-e2e", "ui-adapters-conformance"]},
            {["macos/Sources/SymphonyBarUI/Row.swift"], ["mac-home"]},
            {["macos/Gallery/RowStories.swift"], []},
            {["test/support/stubs/cloudflare.py"], ["linux-host-e2e"]},
            {["scripts/ci/host-e2e-gate.sh"], ["linux-host-e2e"]},
            {[".github/actions/reached-scenarios/action.yml"], host_jobs ++ ["ui-adapters-conformance"]},
            # The End-to-end tests step runs in the server and in the runner: it reaches both.
            {["lib/symphony_elixir/phase_steps/end_to_end_tests.ex"], host_jobs ++ ["ui-adapters-conformance"]},
            {["docs/ci.md"], []}
          ] do
        assert reached.(files) == scenarios, inspect(files)
      end
    end

    # The Mac checks open the app's places a change reaches (scripts/ci/mac-app-places.sh), so the paths that turn them on
    # (scripts/ci/mac-check-groups.sh) must hold every file the manifest makes a place of.
    test "a change to any file of the Mac app's places turns their check on", %{manifest: manifest} do
      app = manifest.products |> Enum.find(&(&1.name == "mac-app")) |> Product.get_on_platform(:macos)
      files = Enum.uniq(app.ui.places_opened_by ++ Enum.flat_map(app.ui.places, fn {_name, place} -> place.files end))
      assert files != []

      for file <- files do
        {groups, 0} = System.cmd("sh", ["-c", ~s(echo "$1" | sh scripts/ci/mac-check-groups.sh success), "sh", file])
        assert "places=true" in String.split(groups, "\n"), file
      end
    end

    # The runner is built from the server's library (`reach: direct_calls`): a change to a file its
    # code calls directly, read from this tree's compiled code, reaches the host jobs; a file it
    # reaches only through another, or never, does not.
    test "a change to what the runner calls directly reaches the host jobs, read from the compiled code", %{manifest: manifest} do
      assert {:ok, graph} = DirectCalls.read_graph(File.cwd!(), mix_env: Mix.env())
      called_by = DirectCalls.called_by(manifest, graph)
      reached = fn file -> manifest |> RepoManifest.reached_scenarios([file], called_by: called_by) |> Enum.map(& &1.id) end
      host_jobs = ~w(linux-host-e2e macos-e2e)

      assert called_by["lib/symphony_elixir/phase_steps.ex"] == ["runner"]
      assert host_jobs -- reached.("lib/symphony_elixir/phase_steps.ex") == []
      assert host_jobs -- reached.("lib/symphony_elixir/qa_agent/steps.ex") == []
      refute Map.has_key?(called_by, "lib/symphony_elixir/step_list.ex")
      assert reached.("lib/symphony_elixir/step_list.ex") == []

      # The End-to-end tests step, which both the server and the runner's walk run, reaches both.
      e2e_step = RepoManifest.Reach.trace(manifest, ["lib/symphony_elixir/phase_steps/end_to_end_tests.ex"], called_by: called_by)
      assert ["server", "runner"] -- e2e_step.code_parts == []
      assert host_jobs -- reached.("lib/symphony_elixir/phase_steps/end_to_end_tests.ex") == []
      assert reached.("lib/symphony_elixir/ticket_plan.ex") == []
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

    test "is v6, upgraded: the web app runs as CI's end-to-end job runs it, driven by Playwright with data-testid", %{manifest: manifest} do
      assert manifest.version == 7
      assert manifest.raw["upgraded_from"] == 6
      web = Enum.find(manifest.products, &(&1.name == "formbricks-web"))

      assert [%Scenario{id: "formbricks-web-e2e", covers: ["formbricks-web"], tool: "playwright", run: "pnpm -w run test:e2e", needs: []}] = StepList.e2e_scenarios(manifest)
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
