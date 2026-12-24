defmodule SymphonyElixir.Runner.PackageCacheTest do
  # The cache's address and the home folder are read from this process's environment, which every test shares.
  use ExUnit.Case, async: false

  import Plug.Conn

  alias SymphonyElixir.Runner.{PackageCache, Prepare, ReportBuffer}

  @variables ~w(SYMPHONY_PACKAGE_CACHE HOME)

  setup do
    root = Path.join(System.tmp_dir!(), "package-cache-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(workspace)
    previous = Map.new(@variables, &{&1, System.get_env(&1)})

    on_exit(fn ->
      System.put_env(previous)
      File.rm_rf!(root)
    end)

    {_output, 0} = System.cmd("git", ["init", "-q", workspace])
    System.put_env("HOME", root)
    File.write!(Path.join(workspace, "package.json"), "{}")
    File.write!(Path.join(workspace, "mix.exs"), "")
    test = self()

    bandit =
      start_supervised!(
        {Bandit,
         plug: fn conn, _options ->
           send(test, {:asked, conn.method, conn.request_path})
           send_resp(conn, if(conn.request_path == "/packages/playwright/", do: 403, else: 200), "")
         end,
         ip: :loopback,
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    cache = "http://127.0.0.1:#{port}/packages"
    System.put_env("SYMPHONY_PACKAGE_CACHE", cache)
    npm = "NPM_CONFIG_REGISTRY='#{cache}/npm/' pnpm_config_registry='#{cache}/npm/'"
    hex = "HEX_MIRROR_URL='#{cache}/hex'"
    %{root: root, workspace: workspace, cache: cache, npm: npm, hex: hex}
  end

  test "a source's address is the cache's when it answers for the source", %{cache: cache} do
    assert PackageCache.source_address("npm") == cache <> "/npm"
    assert_received {:asked, "HEAD", "/packages/npm/"}
    assert PackageCache.source_address("playwright") == nil

    System.put_env("SYMPHONY_PACKAGE_CACHE", "http://127.0.0.1:1/packages")
    assert PackageCache.source_address("npm") == nil
    System.put_env("SYMPHONY_PACKAGE_CACHE", "")
    assert PackageCache.source_address("npm") == nil
    System.delete_env("SYMPHONY_PACKAGE_CACHE")
    assert PackageCache.source_address("npm") == nil
  end

  test "an install gets the registries the repository installs from, of the cache", %{workspace: workspace, npm: npm, hex: hex} do
    assert prefixes(workspace) == ["export #{npm} #{hex}; "]
    File.rm!(Path.join(workspace, "mix.exs"))
    assert prefixes(workspace) == ["export #{npm}; "]
    File.rm!(Path.join(workspace, "package.json"))
    assert prefixes(workspace) == [""]
  end

  test "an install runs as without a cache when there is none or it can't be reached", %{workspace: workspace} do
    System.put_env("SYMPHONY_PACKAGE_CACHE", "http://127.0.0.1:1/packages")
    assert prefixes(workspace) == [""]
    System.delete_env("SYMPHONY_PACKAGE_CACHE")
    assert prefixes(workspace) == [""]
    refute_received {:asked, _method, _path}
  end

  test "a folder that is no clone has no registry of the cache", %{root: root} do
    assert prefixes(root) == [""]
  end

  test "a registry or a credential of the repository's own keeps npm's installs away from the cache", %{root: root, workspace: workspace, npm: npm, hex: hex} do
    for {file, own} <- [
          {".npmrc", "save-exact=true\nregistry=https://npm.acme.dev/\n"},
          {".npmrc", "//registry.npmjs.org/:_authToken=${NPM_TOKEN}\n"},
          {".npmrc", "_auth=abc\n"},
          {"apps/web/.npmrc", "registry = https://npm.acme.dev/\n"},
          {".yarnrc", "registry \"https://npm.acme.dev/\"\n"},
          {"bunfig.toml", "[install]\nregistry = \"https://npm.acme.dev/\"\n"},
          {"pnpm-workspace.yaml", "packages: []\nregistries:\n  default: https://npm.acme.dev/\n"},
          {"../.npmrc", "registry=https://npm.acme.dev/\n"}
        ] do
      path = Path.join(workspace, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, own)
      assert {file, prefixes(workspace)} == {file, ["export #{hex}; "]}
      File.rm!(path)
    end

    # The repository's own is read even when git ignores it; a scope's registry is no default one.
    File.write!(Path.join(workspace, ".gitignore"), ".npmrc\n")
    File.write!(Path.join(workspace, ".npmrc"), "registry=https://npm.acme.dev/\n")
    assert prefixes(workspace) == ["export #{hex}; "]
    File.write!(Path.join(workspace, ".npmrc"), "@acme:registry=https://npm.acme.dev/\n//npm.acme.dev/:_authToken=t\n")
    File.write!(Path.join(root, ".npmrc"), "fund=false\n")
    assert prefixes(workspace) == ["export #{npm} #{hex}; "]
  end

  test "a private organization's Hex package keeps Hex's installs away from the cache", %{workspace: workspace, npm: npm, hex: hex} do
    File.write!(Path.join(workspace, "mix.lock"), ~s(%{"jason": {:hex, :jason, "1.4.4", "c5", [:mix], [], "hexpm", "b0"}}))
    assert prefixes(workspace) == ["export #{npm} #{hex}; "]
    File.write!(Path.join(workspace, "mix.lock"), ~s(%{"acme": {:hex, :acme, "1.0.0", "c5", [:mix], [], "hexpm:acme", "b0"}}))
    assert prefixes(workspace) == ["export #{npm}; "]
  end

  test "an install that fails with the cache runs again without it, from the lockfiles as they were", %{workspace: workspace} do
    lockfile = Path.join(workspace, "pnpm-lock.yaml")
    File.write!(lockfile, "before")

    install = fn
      "" ->
        assert File.read!(lockfile) == "before"
        refute File.exists?(Path.join(workspace, "apps/web/package-lock.json"))
        {:ok, {"installed", 0}}

      _with_cache ->
        File.write!(lockfile, "half")
        File.mkdir_p!(Path.join(workspace, "apps/web"))
        File.write!(Path.join(workspace, "apps/web/package-lock.json"), "new")
        {:ok, {"ERR_PNPM_FETCH_502", 1}}
    end

    assert PackageCache.run_install(workspace, install) == {:ok, {"installed", 0}}
  end

  test "an install that changes a lockfile runs again without the cache, which writes the lockfile that stays", %{workspace: workspace} do
    lockfile = Path.join(workspace, "pnpm-lock.yaml")

    install = fn prefix ->
      File.write!(lockfile, if(prefix == "", do: "as without the cache", else: "tarball: elsewhere"))
      {:ok, {prefix, 0}}
    end

    assert PackageCache.run_install(workspace, install) == {:ok, {"", 0}}
    assert File.read!(lockfile) == "as without the cache"
  end

  test "an install that times out or can't start is not run again", %{workspace: workspace} do
    for answer <- [{:timeout, "slow"}, {:error, :enoent}] do
      assert PackageCache.run_install(workspace, fn prefix -> send(self(), {:ran, prefix}) && answer end) == answer
      assert_received {:ran, "export " <> _registries}
      refute_received {:ran, _prefix}
    end
  end

  # An integration test of `Prepare` and a real shell.
  test "only the install commands of the manifest see the cache", %{root: root, workspace: workspace, cache: cache} do
    buffer = :"package_cache_buffer_#{System.unique_integer([:positive])}"
    start_supervised!({ReportBuffer, directory: Path.join(root, "buffer"), name: buffer})
    print = &%{"run" => "env > #{&1}.txt", "source" => "test"}
    toolchain = %{"host" => "linux", "install" => [print.("install")], "prepare" => [print.("prepare")]}
    manifest = %{"version" => 5, "status" => "mapped", "facts_hash" => "0000000000000000", "products" => [], "toolchain" => toolchain}

    assert Prepare.install_dependencies(%{"manifest" => manifest}, workspace, report_buffer: buffer) == :ok
    installed = File.read!(Path.join(workspace, "install.txt"))
    assert installed =~ "NPM_CONFIG_REGISTRY=#{cache}/npm/\n"
    assert installed =~ "pnpm_config_registry=#{cache}/npm/\n"
    assert installed =~ "HEX_MIRROR_URL=#{cache}/hex\n"
    refute File.read!(Path.join(workspace, "prepare.txt")) =~ cache
  end

  # The text put before the install command at each time it ran.
  defp prefixes(workspace) do
    install = fn prefix -> send(self(), {:ran, prefix}) && {:ok, {"", 0}} end
    assert PackageCache.run_install(workspace, install) == {:ok, {"", 0}}
    ran([])
  end

  defp ran(prefixes) do
    receive do
      {:ran, prefix} -> ran([prefix | prefixes])
    after
      0 -> Enum.reverse(prefixes)
    end
  end
end
