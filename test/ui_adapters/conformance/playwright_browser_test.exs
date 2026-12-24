defmodule SymphonyElixir.UiAdapters.PlaywrightBrowserTest do
  # A repository's own Playwright tests, run with the web QA adapter's headless Chromium as a coding run
  # runs them: `mix ui_adapters.conformance web-playwright` runs it, once ui-adapters-ci installed the
  # adapter with its browser in its folder (PLAYWRIGHT_BROWSERS_PATH=0). The project downloads no browser.
  # A run that may download others gets the adapter's beside them, where the repository's own
  # `playwright install` finds it: the download address here answers nothing.
  use ExUnit.Case, async: false

  alias SymphonyElixir.Runner.{PlaywrightBrowser, Prepare}

  @moduletag :ui_adapter_conformance
  @moduletag timeout: 600_000

  # The suite runs on every adapter; only the web adapter carries a browser for Playwright.
  if System.get_env("UI_ADAPTER") != "web-playwright", do: @moduletag(skip: "only the web adapter carries Playwright's Chromium")

  @project Path.expand("../fixtures/playwright-project", __DIR__)

  @tag :tmp_dir
  test "a @playwright/test 1.66.1 project's page test passes in the adapter's Chromium, with no browser download", %{tmp_dir: tmp} do
    adapter = System.fetch_env!("UI_ADAPTER_DIRECTORY")
    workspace = Path.join(tmp, "repo")
    File.cp_r!(@project, workspace)
    no_download = %{"PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD" => "1"}

    {output, status} = System.cmd("npm", ["ci", "--no-audit", "--no-fund"], cd: workspace, env: no_download, stderr_to_stdout: true)
    assert status == 0, output

    # The host's adapter cache, as a run's sandbox sees it: <root>/web-playwright-<tree>.
    root = Path.join(tmp, "adapters")
    File.mkdir_p!(root)
    File.ln_s!(adapter, Path.join(root, "web-playwright-conformance"))
    spec_adapter = %{"name" => "web-playwright", "tree" => "conformance"}

    check = PlaywrightBrowser.check(spec_adapter, nil, workspace, adapters_root: root)
    assert check.available == :ok
    assert check.adapter_version == "1.66.1"
    assert check.by_package |> Map.values() |> Enum.all?(&(&1 == :matching)), inspect(check.by_package)
    env = PlaywrightBrowser.env(check)
    assert env["PLAYWRIGHT_BROWSERS_PATH"] == Path.join([root, "web-playwright-conformance", "node_modules", "playwright-core", ".local-browsers"])

    assert_passes(["test"], workspace, Map.merge(no_download, env), "1 passed")

    folder = Path.join(tmp, "browsers")
    downloads = %{folder: folder, cache: "http://127.0.0.1:9/playwright", run: Prepare.command_runner(nil)}
    check = PlaywrightBrowser.check(spec_adapter, nil, workspace, adapters_root: root, downloads: downloads)
    assert check.by_package |> Map.values() |> Enum.all?(&(&1 == :matching)), inspect(check.by_package)
    env = PlaywrightBrowser.env(check)
    assert env["PLAYWRIGHT_BROWSERS_PATH"] == folder
    assert_passes(["install", "--only-shell", "chromium"], workspace, env, "")
    assert_passes(["test"], workspace, env, "1 passed")
  end

  defp assert_passes(arguments, workspace, env, expected) do
    {output, status} = System.cmd("npx", ["playwright" | arguments], cd: workspace, env: env, stderr_to_stdout: true)
    assert status == 0, output
    assert output =~ expected
  end
end
