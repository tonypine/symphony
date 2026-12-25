defmodule SymphonyElixir.Runner.PlaywrightBrowserTest do
  # The variable and the entries left to CI are the runner's own, process-wide.
  use ExUnit.Case, async: false

  alias SymphonyElixir.{AgentEnv, RepoManifest}
  alias SymphonyElixir.Runner.PlaywrightBrowser

  @tree "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  @adapter %{"name" => "web-playwright", "tree" => @tree}
  @ok_probe [probe: &__MODULE__.ok_probe/2]

  def ok_probe(_path, _timeout_ms), do: :ok

  setup do
    root = Path.join(System.tmp_dir!(), "playwright-browser-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = System.get_env("PLAYWRIGHT_BROWSERS_PATH")
    passed = :persistent_term.get(AgentEnv, [])

    on_exit(fn ->
      File.rm_rf!(root)
      :persistent_term.put(AgentEnv, passed)
      :persistent_term.erase(PlaywrightBrowser)
      if previous, do: System.put_env("PLAYWRIGHT_BROWSERS_PATH", previous), else: System.delete_env("PLAYWRIGHT_BROWSERS_PATH")
    end)

    adapters = Path.join(root, "adapters")
    browsers = adapter!(adapters, "1.66.1")
    %{workspace: Path.join(root, "workspace"), adapters: adapters, browsers: browsers}
  end

  defp adapter!(adapters, version) do
    folder = Path.join(adapters, "web-playwright-#{@tree}")
    json!(Path.join(folder, "node_modules/playwright-core/package.json"), %{name: "playwright-core", version: version})
    browsers = Path.join(folder, "node_modules/playwright-core/.local-browsers")
    File.mkdir_p!(browsers)
    browsers
  end

  defp json!(path, value) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(value))
  end

  defp link!(target, path) do
    File.mkdir_p!(Path.dirname(path))
    # Two packages of one version share its folders in the store.
    if File.read_link(path) != {:ok, target}, do: :ok = File.ln_s(target, path)
  end

  # A flat npm project: @playwright/test and playwright-core both under the root's node_modules.
  defp flat_npm!(workspace, version, scripts \\ %{}) do
    json!(Path.join(workspace, "package.json"), %{name: "site", devDependencies: %{"@playwright/test" => version}, scripts: scripts})
    json!(Path.join(workspace, "node_modules/@playwright/test/package.json"), %{name: "@playwright/test", version: version})
    json!(Path.join(workspace, "node_modules/playwright/package.json"), %{name: "playwright", version: version})
    json!(Path.join(workspace, "node_modules/playwright-core/package.json"), %{name: "playwright-core", version: version})
  end

  # A pnpm workspace package in `dir` named `name`: its @playwright/test is a link into node_modules/.pnpm,
  # where playwright-core is reached only through playwright, as pnpm lays them out.
  defp pnpm_package!(workspace, dir, name, version) do
    json!(Path.join(workspace, "package.json"), %{name: "root", private: true})
    File.write!(Path.join(workspace, "pnpm-workspace.yaml"), "packages:\n  - apps/*\n")
    json!(Path.join([workspace, dir, "package.json"]), %{name: name, devDependencies: %{"@playwright/test" => version}, scripts: %{"test:e2e" => "playwright test --project=chromium"}})
    store = Path.join(workspace, "node_modules/.pnpm")
    json!(Path.join(store, "@playwright+test@#{version}/node_modules/@playwright/test/package.json"), %{name: "@playwright/test", version: version})
    link!("../../playwright@#{version}/node_modules/playwright", Path.join(store, "@playwright+test@#{version}/node_modules/playwright"))
    json!(Path.join(store, "playwright@#{version}/node_modules/playwright/package.json"), %{name: "playwright", version: version})
    link!("../../playwright-core@#{version}/node_modules/playwright-core", Path.join(store, "playwright@#{version}/node_modules/playwright-core"))
    json!(Path.join(store, "playwright-core@#{version}/node_modules/playwright-core/package.json"), %{name: "playwright-core", version: version})
    depth = dir |> Path.split() |> length()
    up = String.duplicate("../", depth + 2)
    link!("#{up}node_modules/.pnpm/@playwright+test@#{version}/node_modules/@playwright/test", Path.join([workspace, dir, "node_modules/@playwright/test"]))
  end

  defp manifest(tests), do: %RepoManifest{version: 7, toolchains: [%RepoManifest.Toolchain{host: :linux, tests: tests}]}

  defp entry(name, run, extra \\ %{}), do: Map.merge(%{"name" => name, "tool" => "exit_status", "run" => run, "test_files" => ["e2e/**/*.spec.ts"]}, extra)

  describe "the version rule" do
    test "a flat npm project of the adapter's version gets the browser in every command, and the agent is told only headless Chromium is provided",
         %{workspace: workspace, adapters: adapters, browsers: browsers} do
      flat_npm!(workspace, "1.66.1")
      e2e = entry("e2e", "npx playwright test")
      check = PlaywrightBrowser.check(@adapter, manifest([e2e]), workspace, [adapters_root: adapters] ++ @ok_probe)

      assert check.by_package == %{"." => :matching}
      assert PlaywrightBrowser.env(check) == %{"PLAYWRIGHT_BROWSERS_PATH" => browsers}
      assert PlaywrightBrowser.left_to_ci(check) == []
      assert PlaywrightBrowser.notes(check) == []

      words = PlaywrightBrowser.words(check)
      assert words =~ "Only headless Chromium (Playwright's headless shell"
      assert words =~ "a headed run, or another browser or channel (chrome, msedge, firefox, webkit), finds no browser"
      assert words =~ "It is for Playwright 1.66.1: PLAYWRIGHT_BROWSERS_PATH points at it in every command of this run"

      assert :ok = PlaywrightBrowser.apply(check)
      assert System.get_env("PLAYWRIGHT_BROWSERS_PATH") == browsers
      # Every command the runner starts (the agent's shell, run_tests, run_checks, the steps) is given it.
      assert {~c"PLAYWRIGHT_BROWSERS_PATH", String.to_charlist(browsers)} in AgentEnv.build(System.get_env())
      assert PlaywrightBrowser.refusal(%RepoManifest.Toolchain{host: :linux, tests: [e2e]}, ["e2e/home.spec.ts"]) == nil
      assert PlaywrightBrowser.without_left_to_ci(manifest([e2e]), check) == manifest([e2e])
    end

    test "a pnpm workspace whose playwright-core is only under node_modules/.pnpm, reached through links, is found in its nested package",
         %{workspace: workspace, adapters: adapters, browsers: browsers} do
      pnpm_package!(workspace, "apps/site", "@scope/site", "1.66.1")
      refute File.exists?(Path.join(workspace, "node_modules/playwright-core"))
      check = PlaywrightBrowser.check(@adapter, manifest([]), workspace, [adapters_root: adapters] ++ @ok_probe)

      assert check.by_package == %{"apps/site" => :matching}
      assert PlaywrightBrowser.env(check) == %{"PLAYWRIGHT_BROWSERS_PATH" => browsers}
    end

    test "a package of another version is named to the agent with both versions, its entries are skipped with a note and refused, and no variable is set",
         %{workspace: workspace, adapters: adapters} do
      flat_npm!(workspace, "1.65.0")
      e2e = entry("e2e", "npx playwright test")
      unit = entry("unit", "npx vitest run", %{"test_files" => ["src/**/*.test.ts"]})
      check = PlaywrightBrowser.check(@adapter, manifest([e2e, unit]), workspace, [adapters_root: adapters] ++ @ok_probe)

      assert check.by_package == %{"." => {:differing, "1.65.0"}}
      assert PlaywrightBrowser.env(check) == %{}
      assert [{^e2e, why}] = PlaywrightBrowser.left_to_ci(check)
      assert why == ~s(the repository's root package installs Playwright 1.65.0, and the only browser here is for Playwright 1.66.1, so the Playwright tests of the test entry "e2e" are left to CI.)
      assert PlaywrightBrowser.notes(check) == ["The test steps skip this entry: " <> why]

      words = PlaywrightBrowser.words(check)
      assert words =~ "It is for Playwright 1.66.1, which no package installs, so PLAYWRIGHT_BROWSERS_PATH is not set"
      assert words =~ "- The repository's root package installs Playwright 1.65.0, and the browser here is for Playwright 1.66.1: its Playwright tests are left to CI."

      assert PlaywrightBrowser.without_left_to_ci(manifest([e2e, unit]), check) == manifest([unit])
      System.delete_env("PLAYWRIGHT_BROWSERS_PATH")
      assert :ok = PlaywrightBrowser.apply(check)
      assert System.get_env("PLAYWRIGHT_BROWSERS_PATH") == nil
      toolchain = %RepoManifest.Toolchain{host: :linux, tests: [e2e, unit]}
      assert PlaywrightBrowser.refusal(toolchain, ["src/a.test.ts", "e2e/home.spec.ts"]) == ~s("e2e/home.spec.ts" is not run here: ) <> why
      assert PlaywrightBrowser.refusal(toolchain, ["src/a.test.ts"]) == nil
    end

    test "of two packages of different versions, the matching one sets the variable and only the other's entries are left to CI",
         %{workspace: workspace, adapters: adapters, browsers: browsers} do
      pnpm_package!(workspace, "apps/site", "@scope/site", "1.66.1")
      pnpm_package!(workspace, "apps/admin", "@scope/admin", "1.60.0")
      site = entry("site e2e", "pnpm --filter @scope/site test:e2e")
      admin = entry("admin e2e", "pnpm -C apps/admin test:e2e")
      check = PlaywrightBrowser.check(@adapter, manifest([site, admin]), workspace, [adapters_root: adapters] ++ @ok_probe)

      assert check.by_package == %{"apps/site" => :matching, "apps/admin" => {:differing, "1.60.0"}}
      assert PlaywrightBrowser.env(check) == %{"PLAYWRIGHT_BROWSERS_PATH" => browsers}
      assert [{^admin, why}] = PlaywrightBrowser.left_to_ci(check)
      assert why =~ "the package in apps/admin installs Playwright 1.60.0, and the only browser here is for Playwright 1.66.1"
      assert PlaywrightBrowser.words(check) =~ "- The package in apps/admin installs Playwright 1.60.0"
      assert PlaywrightBrowser.without_left_to_ci(manifest([site, admin]), check) == manifest([site])
    end

    test "with no playwright-core installed anywhere nothing changes and nothing is said", %{workspace: workspace, adapters: adapters} do
      json!(Path.join(workspace, "package.json"), %{name: "site", devDependencies: %{"@playwright/test" => "1.66.1"}})
      json!(Path.join(workspace, "lib/package.json"), %{name: "lib", dependencies: %{"left-pad" => "1"}})
      e2e = entry("e2e", "npx playwright test")
      check = PlaywrightBrowser.check(@adapter, manifest([e2e]), workspace, adapters_root: adapters, probe: fn _path, _ms -> flunk("probed") end)

      assert check.by_package == %{}
      assert PlaywrightBrowser.env(check) == %{}
      assert PlaywrightBrowser.left_to_ci(check) == []
      assert PlaywrightBrowser.words(check) == ""
      assert PlaywrightBrowser.check(@adapter, nil, workspace, adapters_root: adapters).left_to_ci == []
      assert PlaywrightBrowser.left_to_ci(nil) == []
      assert PlaywrightBrowser.without_left_to_ci(manifest([e2e]), nil) == manifest([e2e])
    end

    test "a package declaring playwright-core is read directly; an unreadable package.json, one deeper than six folders and a package with nothing installed have no verdict",
         %{workspace: workspace, adapters: adapters} do
      json!(Path.join(workspace, "package.json"), %{name: "root"})
      json!(Path.join(workspace, "tools/package.json"), %{name: "tools", dependencies: %{"playwright-core" => "1.66.1"}})
      json!(Path.join(workspace, "tools/node_modules/playwright-core/package.json"), %{name: "playwright-core", version: "1.66.1"})
      File.mkdir_p!(Path.join(workspace, "broken"))
      File.write!(Path.join(workspace, "broken/package.json"), "{not json")
      deep = Path.join(workspace, "a/b/c/d/e/f/g")
      json!(Path.join(deep, "package.json"), %{name: "deep", devDependencies: %{"playwright" => "1.60.0"}})
      json!(Path.join(deep, "node_modules/playwright-core/package.json"), %{name: "playwright-core", version: "1.60.0"})
      json!(Path.join(workspace, "apps/docs/package.json"), %{name: "docs", devDependencies: %{"@playwright/test" => "1.60.0"}})
      docs = entry("docs e2e", "npx playwright test", %{"dir" => "apps/docs"})
      check = PlaywrightBrowser.check(@adapter, manifest([docs]), workspace, [adapters_root: adapters] ++ @ok_probe)

      assert check.by_package == %{"tools" => :matching}
      refute Enum.any?(check.packages, &(&1.dir in ["broken", "a/b/c/d/e/f/g"]))
      assert PlaywrightBrowser.left_to_ci(check) == []
      assert PlaywrightBrowser.check(@adapter, nil, workspace, [adapters_root: adapters] ++ @ok_probe).left_to_ci == []
    end

    test "a missing adapter folder leaves the browser unavailable: the agent is told, no variable is set, and the Playwright entries are left to CI",
         %{workspace: workspace} do
      flat_npm!(workspace, "1.66.1")
      e2e = entry("e2e", "npx playwright test")
      check = PlaywrightBrowser.check(@adapter, manifest([e2e]), workspace, [adapters_root: Path.join(workspace, "no-adapters")] ++ @ok_probe)

      assert {:error, "the web QA adapter's browser folder " <> _rest} = check.available
      assert PlaywrightBrowser.env(check) == %{}
      assert [{^e2e, why}] = PlaywrightBrowser.left_to_ci(check)
      assert why =~ "the web QA adapter's headless Chromium is unavailable here"
      words = PlaywrightBrowser.words(check)
      assert words =~ "Only headless Chromium"
      assert words =~ "That browser is unavailable here (the web QA adapter's browser folder"
      assert words =~ "Playwright tests are left to CI"
    end

    test "a headless shell that cannot start for the sandbox's user leaves the browser unavailable", %{workspace: workspace, adapters: adapters} do
      flat_npm!(workspace, "1.66.1")
      check = PlaywrightBrowser.check(@adapter, manifest([entry("e2e", "npx playwright test")]), workspace, adapters_root: adapters, probe: fn _path, _ms -> {:error, "refused by the sandbox"} end)

      assert check.available == {:error, "refused by the sandbox"}
      assert PlaywrightBrowser.env(check) == %{}
      assert [{_entry, why}] = PlaywrightBrowser.left_to_ci(check)
      assert why =~ "unavailable here (refused by the sandbox)"
    end

    test "an adapter whose Playwright version cannot be read leaves the browser unavailable", %{workspace: workspace, adapters: adapters} do
      flat_npm!(workspace, "1.66.1")
      File.rm!(Path.join(adapters, "web-playwright-#{@tree}/node_modules/playwright-core/package.json"))
      check = PlaywrightBrowser.check(@adapter, manifest([]), workspace, [adapters_root: adapters] ++ @ok_probe)
      assert check.available == {:error, "the web QA adapter's Playwright version could not be read"}
      assert check.by_package == %{"." => {:differing, "1.66.1"}}
    end
  end

  describe "downloads" do
    setup %{workspace: workspace} do
      names = ~w(PLAYWRIGHT_DOWNLOAD_HOST PLAYWRIGHT_SKIP_BROWSER_GC)
      previous = Map.new(names, &{&1, System.get_env(&1)})
      restore = fn name, value -> if value, do: System.put_env(name, value), else: System.delete_env(name) end
      on_exit(fn -> for {name, value} <- previous, do: restore.(name, value) end)
      %{folder: Path.join(Path.dirname(workspace), "browsers")}
    end

    # What runs a command here: it says what it was asked and answers from `answers`, by the version the installer is.
    defp downloads(folder, cache, answer) do
      test = self()

      run = fn command, directory, env, _timeout_ms ->
        send(test, {:installer, command, directory, env})
        answer.(command, env)
      end

      %{folder: folder, cache: cache, run: run}
    end

    test "each version the adapter does not carry is downloaded once by its own installer, side by side with the adapter's",
         %{workspace: workspace, adapters: adapters, browsers: browsers, folder: folder} do
      File.mkdir_p!(Path.join(browsers, "chromium_headless_shell-1260"))
      # A link an earlier run left to another adapter's folder.
      File.mkdir_p!(folder)
      File.ln_s!("/nowhere", Path.join(folder, "chromium_headless_shell-1260"))
      pnpm_package!(workspace, "apps/site", "@scope/site", "1.66.1")
      pnpm_package!(workspace, "apps/admin", "@scope/admin", "1.60.0")
      pnpm_package!(workspace, "apps/docs", "@scope/docs", "1.60.0")
      admin = entry("admin e2e", "pnpm -C apps/admin test:e2e")
      downloads = downloads(folder, "http://10.0.0.1:3128/packages/playwright", fn _command, _env -> {:ok, {"", 0}} end)
      check = PlaywrightBrowser.check(@adapter, manifest([admin]), workspace, [adapters_root: adapters, downloads: downloads] ++ @ok_probe)

      assert check.by_package == %{"apps/site" => :matching, "apps/admin" => :downloaded, "apps/docs" => :downloaded}
      assert PlaywrightBrowser.left_to_ci(check) == []

      env = %{"PLAYWRIGHT_BROWSERS_PATH" => folder, "PLAYWRIGHT_SKIP_BROWSER_GC" => "1", "PLAYWRIGHT_DOWNLOAD_HOST" => "http://10.0.0.1:3128/packages/playwright"}
      assert PlaywrightBrowser.env(check) == env
      assert_received {:installer, command, ^folder, ^env}
      assert command =~ "playwright-core@1.60.0/node_modules/playwright-core/cli.js' install --only-shell chromium"
      refute_received {:installer, _command, _folder, _env}
      assert File.read_link!(Path.join(folder, "chromium_headless_shell-1260")) == Path.join(browsers, "chromium_headless_shell-1260")

      words = PlaywrightBrowser.words(check)
      assert words =~ "It is here for the Playwright this repository installs (1.60.0, 1.66.1): PLAYWRIGHT_BROWSERS_PATH points at it"
      refute words =~ "left to CI"
    end

    test "a cache that does not serve a version leaves the site itself, for it and for the next commands",
         %{workspace: workspace, adapters: adapters, folder: folder} do
      flat_npm!(workspace, "1.65.0")

      answer = fn
        _command, %{"PLAYWRIGHT_DOWNLOAD_HOST" => ""} -> {:ok, {"", 0}}
        _command, _env -> {:ok, {"connect ECONNREFUSED", 1}}
      end

      opts = [adapters_root: adapters, downloads: downloads(folder, "http://10.0.0.1:3128/packages/playwright", answer)] ++ @ok_probe
      check = PlaywrightBrowser.check(@adapter, manifest([entry("e2e", "npx playwright test")]), workspace, opts)
      assert check.by_package == %{"." => :downloaded}
      assert PlaywrightBrowser.env(check)["PLAYWRIGHT_DOWNLOAD_HOST"] == ""
    end

    test "a version whose browser can't be had is left to CI, saying why; with the adapter's unavailable its own version is downloaded too",
         %{workspace: workspace, folder: folder} do
      flat_npm!(workspace, "1.66.1")
      e2e = entry("e2e", "npx playwright test")
      opts = fn answer -> [adapters_root: Path.join(workspace, "no-adapters"), downloads: downloads(folder, nil, fn _command, _env -> answer end)] end

      for {answer, why} <- [
            {{:ok, {"unknown option '--only-shell'\n", 1}}, "its installer ended with exit status 1: unknown option '--only-shell'"},
            {{:timeout, ""}, "its installer did not end in 5 minutes"},
            {{:error, :enoent}, "its installer could not start: no such file or directory"}
          ] do
        check = PlaywrightBrowser.check(@adapter, manifest([e2e]), workspace, opts.(answer))
        assert check.by_package == %{"." => {:not_downloaded, "1.66.1", why}}
        assert [{^e2e, left}] = PlaywrightBrowser.left_to_ci(check)
        assert left == "the repository's root package installs Playwright 1.66.1, whose Chromium could not be downloaded (#{why}), so the Playwright tests of the test entry \"e2e\" are left to CI."
        words = PlaywrightBrowser.words(check)
        assert words =~ "No Chromium could be provided for the Playwright this repository installs"
        assert words =~ "- The repository's root package installs Playwright 1.66.1, whose Chromium could not be downloaded (#{why}): its Playwright tests are left to CI."
        refute Map.has_key?(PlaywrightBrowser.env(check), "PLAYWRIGHT_DOWNLOAD_HOST")
      end

      check = PlaywrightBrowser.check(@adapter, manifest([e2e]), workspace, opts.({:ok, {"", 0}}))
      assert check.by_package == %{"." => :downloaded}
      assert PlaywrightBrowser.left_to_ci(check) == []
    end

    test "a version the agent installed during the run gets its browser before the tests that need it run; the same versions ask nothing",
         %{workspace: workspace, adapters: adapters, folder: folder} do
      assert PlaywrightBrowser.refresh() == nil
      flat_npm!(workspace, "1.66.1")
      e2e = entry("e2e", "npx playwright test")
      toolchain = %RepoManifest.Toolchain{host: :linux, tests: [e2e]}
      downloads = downloads(folder, nil, fn _command, _env -> {:ok, {"", 0}} end)
      check = PlaywrightBrowser.check(@adapter, manifest([e2e]), workspace, [adapters_root: adapters, downloads: downloads] ++ @ok_probe)
      :ok = PlaywrightBrowser.apply(check)

      assert PlaywrightBrowser.refusal(toolchain, ["e2e/home.spec.ts"]) == nil
      assert PlaywrightBrowser.refresh() == check
      refute_received {:installer, _command, _folder, _env}

      flat_npm!(workspace, "1.67.0")
      assert PlaywrightBrowser.refusal(toolchain, ["e2e/home.spec.ts"]) == nil
      assert_received {:installer, _command, ^folder, _env}
      assert PlaywrightBrowser.refresh().by_package == %{"." => :downloaded}
      refute_received {:installer, _command, _folder, _env}
    end
  end

  describe "recognising a Playwright entry" do
    setup %{workspace: workspace} do
      json!(Path.join(workspace, "package.json"), %{name: "root", scripts: %{"test" => "playwright test", "unit" => "vitest run"}})
      json!(Path.join(workspace, "apps/site/package.json"), %{name: "@scope/site", scripts: %{"test:e2e" => "playwright test", "lint" => "eslint ."}})
      json!(Path.join(workspace, "apps/other/site/package.json"), %{name: "@scope/other-site", scripts: %{}})
      json!(Path.join(workspace, "apps/admin/package.json"), %{name: "@scope/admin", scripts: %{"test:e2e" => "vitest"}})
      check = PlaywrightBrowser.check(@adapter, nil, workspace, adapters_root: workspace)
      %{packages: check.packages}
    end

    test "a direct playwright test line is the root's, or the package at or above its dir", %{packages: packages} do
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "npx playwright test"), packages) == {:ok, "."}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "npx playwright test", %{"dir" => "apps/site"}), packages) == {:ok, "apps/site"}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "npx playwright test", %{"dir" => "./apps/site/e2e/"}), packages) == {:ok, "apps/site"}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "npx playwright test", %{"dir" => "tools"}), packages) == {:ok, "."}
    end

    test "a package script whose text runs playwright test is the package's -C, --filter, dir or root names", %{packages: packages} do
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "pnpm --filter @scope/site test:e2e"), packages) == {:ok, "apps/site"}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "pnpm -F ./apps/site run test:e2e"), packages) == {:ok, "apps/site"}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "pnpm -C apps/site test:e2e"), packages) == {:ok, "apps/site"}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "pnpm --dir site test:e2e", %{"dir" => "apps"}), packages) == {:ok, "apps/site"}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "npm run test:e2e", %{"dir" => "apps/site"}), packages) == {:ok, "apps/site"}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "npm --silent test"), packages) == {:ok, "."}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "npm t"), packages) == {:ok, "."}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "yarn test"), packages) == {:ok, "."}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "pnpm run test"), packages) == {:ok, "."}
    end

    test "a filter that matches no package or several falls back to the entry's dir, else the root", %{packages: packages} do
      # "site" is the folder name of apps/site and apps/other/site: neither is picked.
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "pnpm --filter site test:e2e", %{"dir" => "apps/site"}), packages) == {:ok, "apps/site"}
      assert PlaywrightBrowser.playwright_entry(entry("e2e", "pnpm --filter nothing test"), packages) == {:ok, "."}
    end

    test "a line that runs no Playwright is not matched", %{packages: packages} do
      for run <- [
            "npx vitest run",
            "pnpm --filter @scope/site lint",
            "pnpm --filter @scope/admin test:e2e",
            "npm run unit",
            "npm run missing",
            "npm install",
            "npm",
            "pnpm --silent",
            "pnpm run -s",
            "make test"
          ] do
        assert PlaywrightBrowser.playwright_entry(entry("t", run), packages) == :error, run
      end

      assert PlaywrightBrowser.playwright_entry(%{"name" => "no run"}, packages) == :error
    end

    test "an entry left to CI with no name is named by its run line", %{workspace: workspace, adapters: adapters} do
      flat_npm!(workspace, "1.60.0", %{"test" => "playwright test"})
      unnamed = Map.delete(entry("e2e", "npm test"), "name")
      assert [{^unnamed, why}] = PlaywrightBrowser.check(@adapter, manifest([unnamed]), workspace, [adapters_root: adapters] ++ @ok_probe).left_to_ci
      assert why =~ "the test entry that runs `npm test` are left to CI"
    end
  end

  describe "the probe" do
    defp shell!(browsers, script) do
      path = Path.join(browsers, "chromium_headless_shell-1260/chrome-headless-shell-linux64/chrome-headless-shell")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "#!/bin/sh\n" <> script)
      File.chmod!(path, 0o755)
      path
    end

    test "starts the headless shell on a page and passes when it prints it", %{browsers: browsers} do
      shell!(browsers, ~S"""
      case "$*" in *--headless*--dump-dom*) echo "<html><body>${5#data:,}</body></html>" ;; esac
      """)

      assert PlaywrightBrowser.probe(browsers, 5_000) == :ok
    end

    test "fails when there is no headless shell, it exits non-zero, prints no page, cannot start or hangs", %{browsers: browsers} do
      assert {:error, "no headless shell in " <> _path} = PlaywrightBrowser.probe(browsers, 5_000)

      shell!(browsers, "echo 'sandbox: operation not permitted' >&2; exit 3\n")
      assert {:error, why} = PlaywrightBrowser.probe(browsers, 5_000)
      assert why =~ "could not start for this sandbox's user (exit status 3): sandbox: operation not permitted"

      shell!(browsers, "echo nothing\n")
      assert PlaywrightBrowser.probe(browsers, 5_000) == {:error, "its headless shell printed no page"}

      shell!(browsers, "exec sleep 30\n")
      assert PlaywrightBrowser.probe(browsers, 200) == {:error, "its headless shell did not load a page in time"}

      browsers |> shell!("") |> File.chmod!(0o644)
      assert {:error, "its headless shell could not start for this sandbox's user" <> _why} = PlaywrightBrowser.probe(browsers, 5_000)
    end
  end
end
