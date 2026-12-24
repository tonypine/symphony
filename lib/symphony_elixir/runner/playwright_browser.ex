defmodule SymphonyElixir.Runner.PlaywrightBrowser do
  @moduledoc """
  The headless Chromium a coding run on a web product runs the repository's own Playwright tests
  with: the one the web QA adapter carries (`adapters/web-playwright`), which the host fetched into
  its adapter cache at the run's start (the spec's `browser_adapter`), read-only in the sandbox at
  `#{"/opt/symphony/adapters"}/<adapter>-<tree>`. No run downloads a browser.

  Playwright looks for one exact browser build per version, so the browser serves only the packages
  whose installed `playwright-core` is the adapter's version. After `prepare`, `check/4` finds them:

    * the workspace's packages are the root `package.json` and every `package.json` outside
      `node_modules`; the ones whose dependencies or devDependencies name `@playwright/test`,
      `playwright`, `playwright-core` or `@vitest/browser-playwright` use Playwright;
    * each one's `playwright-core` is resolved the way Node resolves it: the declared package from
      the package's folder up (`node_modules/<name>/package.json`), through its symlink to its real
      folder (pnpm keeps it under `node_modules/.pnpm`), and `playwright-core` from there (through
      `playwright` when it is not beside it); a package with nothing installed has no verdict;
    * a package is `:matching` when that version is the adapter's, else `{:differing, version}`.

  The browser is available when the adapter's `.local-browsers` folder is there and its headless shell
  starts for the sandbox's user and loads a page within a bound (`probe/2`): a macOS Seatbelt profile
  that refuses it, or a fetch that failed at the run's start, leaves it unavailable.

  `PLAYWRIGHT_BROWSERS_PATH` points at that folder when the browser is available and a package matches
  (`apply/1`, in the environment every command of the run gets, `SymphonyElixir.Runner.ToolHomes.put/1`).
  The agent is told at the run's start (`words/1`) that only headless Chromium is provided, and which
  packages' tests are left to CI. A manifest test entry that runs Playwright (`playwright_entry/2`)
  whose package differs, or any when the browser is unavailable, is left to CI (`left_to_ci/1`): the
  test steps run without it (`without_left_to_ci/1`) and `run_tests` refuses its files (`refusal/2`),
  with the same words. No browser build is ever renamed or linked to pass for another version.
  With no `playwright-core` installed anywhere, nothing changes and nothing is said.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.ToolHomes
  alias SymphonyElixir.TestRunner

  @adapters_root "/opt/symphony/adapters"
  @variable "PLAYWRIGHT_BROWSERS_PATH"
  @declared ~w(@playwright/test playwright playwright-core @vitest/browser-playwright)
  @probe_timeout_ms 30_000
  @max_depth 6
  @skipped_folders ~w(node_modules .git)
  @runners ~w(npm pnpm yarn)

  @typedoc "A workspace package: its folder relative to the workspace (`.` at the root) and its `package.json`."
  @type package :: %{
          dir: String.t(),
          name: String.t() | nil,
          scripts: map(),
          playwright?: boolean(),
          declared: [String.t()]
        }

  @typedoc "A package's Playwright, against the adapter's version."
  @type verdict :: :matching | {:differing, String.t()}

  @typedoc """
  What `check/4` found: the browser folder, whether it is available (else why not), the adapter's
  Playwright version, the workspace's packages, each Playwright package's verdict, and the test entries
  left to CI with why.
  """
  @type t :: %{
          browsers_path: Path.t(),
          available: :ok | {:error, String.t()},
          adapter_version: String.t() | nil,
          packages: [package()],
          by_package: %{String.t() => verdict()},
          left_to_ci: [{map(), String.t()}]
        }

  @doc """
  Checks the browser of `adapter` (the spec's `browser_adapter`: `name` and `tree`) against the
  Playwright the packages of `workspace` installed, and picks the entries of `manifest`'s tests it leaves
  to CI. Options: `:adapters_root` (`#{@adapters_root}`), `:probe` (`probe/2` by default).
  """
  @spec check(map(), RepoManifest.t() | nil, Path.t(), keyword()) :: t()
  def check(%{"name" => name, "tree" => tree}, manifest, workspace, opts) do
    folder = Path.join(Keyword.get(opts, :adapters_root, @adapters_root), "#{name}-#{tree}")
    browsers_path = Path.join([folder, "node_modules", "playwright-core", ".local-browsers"])
    adapter_version = folder |> Path.join("node_modules/playwright-core/package.json") |> version()
    packages = packages(workspace)
    by_package = by_package(packages, workspace, adapter_version)
    available = if by_package == %{}, do: :ok, else: available(browsers_path, adapter_version, Keyword.get(opts, :probe, &probe/2))

    check = %{
      browsers_path: browsers_path,
      available: available,
      adapter_version: adapter_version,
      packages: packages,
      by_package: by_package,
      left_to_ci: []
    }

    %{check | left_to_ci: left(check, manifest, workspace)}
  end

  @doc "The variables the run's commands get: `PLAYWRIGHT_BROWSERS_PATH` when the browser is available and a package matches."
  @spec env(t()) :: %{String.t() => String.t()}
  def env(%{available: :ok, by_package: by_package, browsers_path: path}) do
    if :matching in Map.values(by_package), do: %{@variable => path}, else: %{}
  end

  def env(_check), do: %{}

  @doc """
  Puts `env/1` in the environment every command of the run gets, and keeps the entries left to CI for
  `refusal/2`, which the agent's `run_tests` asks in this runner.
  """
  @spec apply(t()) :: :ok
  def apply(check) do
    :persistent_term.put(__MODULE__, check.left_to_ci)
    ToolHomes.put(env(check))
  end

  @doc "The test entries left to CI, each with why (`check/4`)."
  @spec left_to_ci(t() | nil) :: [{map(), String.t()}]
  def left_to_ci(nil), do: []
  def left_to_ci(%{left_to_ci: left}), do: left

  @doc "`manifest` without the test entries `check` left to CI: what the step list's test steps run."
  @spec without_left_to_ci(RepoManifest.t(), t() | nil) :: RepoManifest.t()
  def without_left_to_ci(manifest, check) do
    case left_to_ci(check) do
      [] ->
        manifest

      left ->
        entries = Enum.map(left, &elem(&1, 0))
        %{manifest | toolchains: Enum.map(manifest.toolchains, fn toolchain -> %{toolchain | tests: toolchain.tests -- entries} end)}
    end
  end

  @doc "Why `run_tests` refuses the first of `files` whose test entry this run left to CI (`apply/1`); nil when it runs them all."
  @spec refusal(RepoManifest.Toolchain.t(), [String.t()]) :: String.t() | nil
  def refusal(toolchain, files) do
    left = :persistent_term.get(__MODULE__, [])

    Enum.find_value(files, fn file ->
      with %{} = entry <- TestRunner.entry_of(toolchain, file),
           {_entry, why} <- List.keyfind(left, entry, 0),
           do: "#{inspect(file)} is not run here: #{why}"
    end)
  end

  @doc "The notes the run records at its start: one for each test entry left to CI."
  @spec notes(t()) :: [String.t()]
  def notes(check), do: Enum.map(check.left_to_ci, fn {_entry, why} -> "The test steps skip this entry: #{why}" end)

  @doc """
  What the agent is told at the run's start, after its prompt: nothing when no package installed
  Playwright; else that only headless Chromium is provided, whether the browser serves the run, and
  which packages' Playwright tests are left to CI.
  """
  @spec words(t()) :: String.t()
  def words(%{by_package: by_package}) when by_package == %{}, do: ""

  def words(check) do
    adapter = check.adapter_version || "unknown"

    lines =
      [
        "## Playwright in this run",
        "",
        "Only headless Chromium (Playwright's headless shell, the web QA adapter's, for Playwright #{adapter}) is provided here, and no browser is downloaded: " <>
          "a headed run, or another browser or channel (chrome, msedge, firefox, webkit), finds no browser."
      ] ++ verdict_lines(check)

    "\n\n" <> Enum.join(lines, "\n")
  end

  defp verdict_lines(%{available: {:error, why}}),
    do: ["", "That browser is unavailable here (#{why}), so this run's Playwright tests are left to CI: the test steps skip them, and {{tool:run_tests}} refuses them."]

  defp verdict_lines(check) do
    differing =
      for {dir, {:differing, version}} <- Enum.sort(check.by_package),
          do: "- #{package_words(dir)} installs Playwright #{version}, and the browser here is for Playwright #{check.adapter_version}: its Playwright tests are left to CI."

    set =
      if env(check) == %{},
        do: "No package installs Playwright #{check.adapter_version}, so #{@variable} is not set and every Playwright test is left to CI.",
        else: "#{@variable} points at that browser in every command of this run, so run the repository's Playwright tests with {{tool:run_tests}}."

    skipped = if differing == [], do: [], else: ["", "The test steps skip those packages' Playwright tests, and {{tool:run_tests}} refuses them:" | differing]
    ["", set | skipped]
  end

  defp package_words("."), do: "The repository's root package"
  defp package_words(dir), do: "The package in #{dir}"

  defp package_subject("."), do: "the repository's root package"
  defp package_subject(dir), do: "the package in #{dir}"

  # The browser folder is there, the adapter's version is known, and its headless shell starts.
  defp available(path, version, probe) do
    cond do
      not File.dir?(path) -> {:error, "the web QA adapter's browser folder #{path} is not in this sandbox: the host did not fetch it"}
      version == nil -> {:error, "the web QA adapter's Playwright version could not be read"}
      true -> probe.(path, @probe_timeout_ms)
    end
  end

  @doc """
  Starts the headless shell under `browsers_path` once, headless, on a tiny page, within `timeout_ms`:
  `:ok` when it printed the page, else why not (none there, refused, timed out).
  """
  @spec probe(Path.t(), pos_integer()) :: :ok | {:error, String.t()}
  def probe(browsers_path, timeout_ms) do
    case Path.wildcard(Path.join(browsers_path, "chromium_headless_shell-*/*/chrome-headless-shell")) do
      [] -> {:error, "no headless shell in #{browsers_path}"}
      [shell | _rest] -> run_probe(shell, timeout_ms)
    end
  end

  defp run_probe(shell, timeout_ms) do
    port = Port.open({:spawn_executable, shell}, [:binary, :exit_status, :stderr_to_stdout, args: ["--headless", "--no-sandbox", "--disable-gpu", "--dump-dom", "data:,symphony-probe"]])
    probe_result(port, "", System.monotonic_time(:millisecond) + timeout_ms)
  rescue
    error in ErlangError -> {:error, "its headless shell could not start for this sandbox's user (#{inspect(error.original)})"}
  end

  defp probe_result(port, output, deadline) do
    receive do
      {^port, {:data, data}} ->
        probe_result(port, output <> data, deadline)

      {^port, {:exit_status, 0}} ->
        if output =~ "symphony-probe", do: :ok, else: {:error, "its headless shell printed no page"}

      {^port, {:exit_status, status}} ->
        {:error, "its headless shell could not start for this sandbox's user (exit status #{status}): #{output |> String.trim() |> String.slice(-300, 300)}"}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        kill(port)
        {:error, "its headless shell did not load a page in time"}
    end
  end

  # The port is closed first, while its shell still runs (none of its messages ended it), then the shell killed.
  defp kill(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid) do
      Port.close(port)
      System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true)
    end
  end

  # The workspace's packages: the root `package.json` and every one outside `node_modules`.
  defp packages(workspace) do
    workspace
    |> package_dirs(".", 0)
    |> Enum.flat_map(fn dir ->
      case workspace |> Path.join(dir) |> Path.join("package.json") |> read_json() do
        %{} = json ->
          dependencies = Map.merge(map(json["devDependencies"]), map(json["dependencies"]))

          [
            %{
              dir: dir,
              name: json["name"],
              scripts: map(json["scripts"]),
              playwright?: Enum.any?(@declared, &Map.has_key?(dependencies, &1)),
              declared: Enum.filter(@declared, &Map.has_key?(dependencies, &1))
            }
          ]

        nil ->
          []
      end
    end)
  end

  defp package_dirs(workspace, dir, depth) do
    path = Path.join(workspace, dir)
    here = if File.regular?(Path.join(path, "package.json")), do: [dir], else: []

    below =
      case {depth < @max_depth, File.ls(path)} do
        {true, {:ok, names}} ->
          for name <- Enum.sort(names),
              name not in @skipped_folders,
              child = relative(dir, name),
              File.dir?(Path.join(workspace, child)) and not symlink?(Path.join(workspace, child)),
              found <- package_dirs(workspace, child, depth + 1),
              do: found

        _none ->
          []
      end

    here ++ below
  end

  defp relative(".", name), do: name
  defp relative(dir, name), do: Path.join(dir, name)

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  # Each Playwright package's verdict, by its folder; one with nothing installed has none.
  defp by_package(packages, workspace, adapter_version) do
    for %{playwright?: true} = package <- packages,
        version = installed_version(Path.join(workspace, package.dir), package.declared),
        version != nil,
        into: %{},
        do: {package.dir, if(version == adapter_version, do: :matching, else: {:differing, version})}
  end

  defp installed_version(dir, declared), do: Enum.find_value(declared, &(&1 |> core_of(dir) |> version_at()))

  defp core_of("playwright-core", dir), do: resolve(dir, "playwright-core")

  defp core_of(name, dir) do
    with package when is_binary(package) <- resolve(dir, name) do
      resolve(package, "playwright-core") || core_through_playwright(package)
    end
  end

  defp core_through_playwright(package) do
    with playwright when is_binary(playwright) <- resolve(package, "playwright"), do: resolve(playwright, "playwright-core")
  end

  defp version_at(nil), do: nil
  defp version_at(folder), do: folder |> Path.join("package.json") |> version()

  # The real folder of package `name` as Node finds it from `dir`: `node_modules/<name>` in `dir` or the
  # nearest folder above it that has one, through any symlink.
  defp resolve(dir, name) do
    dir
    |> Path.expand()
    |> ancestors()
    |> Enum.find_value(fn folder ->
      candidate = Path.join([folder, "node_modules", name])
      if File.regular?(Path.join(candidate, "package.json")), do: real_path(candidate)
    end)
  end

  defp ancestors("/"), do: ["/"]
  defp ancestors(dir), do: [dir | ancestors(Path.dirname(dir))]

  # A path with every symlink in it followed; the caller found a file through it, so it ends.
  defp real_path(path), do: path |> Path.split() |> Enum.reduce("/", &follow(Path.join(&2, &1))) |> Path.expand()

  defp follow(path) do
    case :file.read_link_all(String.to_charlist(path)) do
      {:ok, target} -> path |> Path.dirname() |> Path.join(to_string(target)) |> Path.expand() |> real_path()
      {:error, _not_a_link} -> path
    end
  end

  defp version(path) do
    case read_json(path) do
      %{"version" => version} when is_binary(version) -> version
      _none -> nil
    end
  end

  defp read_json(path) do
    with {:ok, text} <- File.read(path), {:ok, %{} = json} <- Jason.decode(text), do: json, else: (_none -> nil)
  end

  defp map(%{} = map), do: map
  defp map(_other), do: %{}

  # The test entries of the manifest that run Playwright for a package with a verdict that leaves them
  # to CI: one that differs, or any when the browser is unavailable.
  defp left(%{by_package: by_package}, _manifest, _workspace) when by_package == %{}, do: []
  defp left(_check, nil, _workspace), do: []

  defp left(check, %RepoManifest{toolchains: toolchains}, _workspace) do
    # Every test entry of each toolchain: the step list's test steps and run_tests run the same.
    for toolchain <- toolchains,
        entry <- toolchain.tests,
        {:ok, dir} <- [playwright_entry(entry, check.packages)],
        why = left_why(check, Map.get(check.by_package, dir), dir, entry),
        why != nil,
        uniq: true,
        do: {entry, why}
  end

  # A package with no verdict runs its entries; with the browser unavailable every other's are CI's.
  defp left_why(_check, nil, _dir, _entry), do: nil

  defp left_why(%{available: {:error, why}}, _verdict, _dir, entry),
    do: "the web QA adapter's headless Chromium is unavailable here (#{why}), so the Playwright tests of #{entry_words(entry)} are left to CI."

  defp left_why(check, {:differing, version}, dir, entry),
    do: "#{package_subject(dir)} installs Playwright #{version}, and the only browser here is for Playwright #{check.adapter_version}, so the Playwright tests of #{entry_words(entry)} are left to CI."

  defp left_why(_check, :matching, _dir, _entry), do: nil

  defp entry_words(%{"name" => name}) when is_binary(name), do: "the test entry #{inspect(name)}"
  defp entry_words(entry), do: "the test entry that runs `#{entry["run"]}`"

  @doc """
  The folder of the package (relative to the workspace, `.` at the root) whose Playwright the test
  entry `entry` runs, of the workspace `packages` (`check/4`'s): `{:ok, dir}` when its `run` line holds
  `playwright test`, or runs a package script (`npm run`, `npm test`, `pnpm run`, `pnpm --filter <f>`,
  `pnpm -C <dir>`, `yarn`) whose text in that package's `package.json` holds it; `:error` when it runs no
  Playwright. Its package is the folder `-C`/`--dir` names (from the entry's `dir`), else the package
  `--filter` names (by `name`, else by folder or folder name, when one alone matches), else the nearest
  package at or above the entry's `dir`, else the root.
  """
  @spec playwright_entry(map(), [package()]) :: {:ok, String.t()} | :error
  def playwright_entry(%{"run" => run} = entry, packages) when is_binary(run) do
    base = entry_dir(entry)
    fallback = nearest_package(base, packages)

    cond do
      run =~ "playwright test" ->
        {:ok, fallback}

      script = script_call(run) ->
        dir = script_package(script, base, packages) || fallback
        text = packages |> Enum.find(%{scripts: %{}}, &(&1.dir == dir)) |> Map.fetch!(:scripts) |> Map.get(script.name)
        if is_binary(text) and text =~ "playwright test", do: {:ok, dir}, else: :error

      true ->
        :error
    end
  end

  def playwright_entry(_entry, _packages), do: :error

  defp entry_dir(entry) do
    case Map.get(entry, "dir") do
      dir when is_binary(dir) -> normalize(dir)
      _none -> "."
    end
  end

  defp normalize(dir), do: dir |> Path.expand("/") |> Path.relative_to("/")

  # The nearest package at or above `dir`, else the root.
  defp nearest_package(dir, packages) do
    dirs = MapSet.new(packages, & &1.dir)
    dir |> folder_and_parents() |> Enum.find(".", &MapSet.member?(dirs, &1))
  end

  defp folder_and_parents("."), do: ["."]
  defp folder_and_parents(dir), do: [dir | folder_and_parents(parent(dir))]

  defp parent(dir) do
    case Path.dirname(dir) do
      "." -> "."
      parent -> parent
    end
  end

  # A package script the line runs: its runner, its script, and the folder or filter it names.
  defp script_call(run) do
    case String.split(run) do
      [runner | rest] when runner in @runners -> script_args(runner, rest, %{dir: nil, filter: nil})
      _other -> nil
    end
  end

  defp script_args(runner, [flag, value | rest], call) when flag in ["-C", "--dir", "--prefix"], do: script_args(runner, rest, %{call | dir: value})
  defp script_args(runner, [flag, value | rest], call) when flag in ["--filter", "-F"], do: script_args(runner, rest, %{call | filter: value})
  defp script_args(runner, ["-" <> _flag | rest], call), do: script_args(runner, rest, call)
  defp script_args(runner, [run, name | _rest], call) when run in ["run", "run-script"], do: script_name(runner, name, call)
  defp script_args("npm", [test | _rest], call) when test in ["test", "t"], do: Map.put(call, :name, "test")
  defp script_args("npm", _args, _call), do: nil
  defp script_args(runner, [name | _rest], call) when runner in ["pnpm", "yarn"], do: script_name(runner, name, call)
  defp script_args(_runner, [], _call), do: nil

  defp script_name(_runner, "-" <> _flag, _call), do: nil
  defp script_name(_runner, name, call), do: Map.put(call, :name, name)

  defp script_package(%{dir: dir}, base, _packages) when is_binary(dir), do: normalize(Path.join(base, dir))
  defp script_package(%{filter: filter}, _base, packages) when is_binary(filter), do: filtered(filter, packages)
  defp script_package(_call, _base, _packages), do: nil

  defp filtered(filter, packages) do
    folder = filter |> String.trim_leading("./") |> String.trim_trailing("/")

    with [] <- Enum.filter(packages, &(&1.name == filter)),
         [] <- Enum.filter(packages, &(&1.dir == folder or Path.basename(&1.dir) == folder)) do
      nil
    else
      [%{dir: dir}] -> dir
      _several -> nil
    end
  end
end
