defmodule SymphonyElixir.Runner.PlaywrightBrowser do
  @moduledoc """
  The headless Chromium a coding run on a web product runs the repository's own Playwright tests with.

  Playwright looks for one exact browser build per version. After `prepare`, `check/4` finds the
  versions the workspace installed:

    * the workspace's packages are the root `package.json` and every `package.json` outside
      `node_modules`; the ones whose dependencies or devDependencies name `@playwright/test`,
      `playwright`, `playwright-core` or `@vitest/browser-playwright` use Playwright;
    * each one's `playwright-core` is resolved the way Node resolves it: the declared package from
      the package's folder up (`node_modules/<name>/package.json`), through its symlink to its real
      folder (pnpm keeps it under `node_modules/.pnpm`), and `playwright-core` from there (through
      `playwright` when it is not beside it); a package with nothing installed has no verdict.

  A browser comes from one of two places:

    * the web QA adapter's own (`adapters/web-playwright`), which the host fetched into its adapter cache
      at the run's start (the spec's `browser_adapter`), read-only in the sandbox at
      `#{"/opt/symphony/adapters"}/<adapter>-<tree>`. It serves the packages of the adapter's own Playwright
      version (`:matching`), when its headless shell starts for the sandbox's user (`probe/2`);
    * a download, for every other version, when the run may reach Playwright's download site (`downloads`, from
      the spec's `egress`: `repositories[].browser_downloads`): that version's own installer
      (`playwright-core`'s `cli.js install --only-shell chromium`) puts it in a folder beside
      the clone, side by side with a link to the adapter's. The host's package cache keeps the file, so a host
      downloads each version once (`SYMPHONY_PACKAGE_CACHE`); without the cache it comes from the site.
      Such a package is `:downloaded`, or `{:not_downloaded, version, why}`.

  With no downloads allowed, a package of another version is `{:differing, version}`.

  `PLAYWRIGHT_BROWSERS_PATH` points at the browsers in the environment every command of the run gets
  (`apply/1`, `SymphonyElixir.Runner.ToolHomes.put/1`), with the download address when downloads are allowed, so
  the repository's own `playwright install` works too.

  When the agent changes the Playwright version during the run, `refresh/0` checks again before the
  tests run (`run_tests`, the test steps), so the new version's browser is there.

  The test entries of the manifest that run a package's Playwright no browser here serves are left to CI
  (`left_to_ci/1`, `playwright_entry/2`), each with why: the test steps don't have them
  (`without_left_to_ci/2`), `run_tests` refuses them (`refusal/2`), and the agent is told (`words/1`).
  """

  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.ToolHomes
  alias SymphonyElixir.TestRunner

  @adapters_root "/opt/symphony/adapters"
  @variable "PLAYWRIGHT_BROWSERS_PATH"
  @declared ~w(@playwright/test playwright playwright-core @vitest/browser-playwright)
  @probe_timeout_ms 30_000
  # The longest one version's download may take: about 110 MB, from the site when the host has none.
  @download_timeout_ms 300_000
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

  @typedoc "Whether a browser here serves a package's Playwright (see the moduledoc)."
  @type verdict :: :matching | :downloaded | {:differing, String.t()} | {:not_downloaded, String.t(), String.t()}

  @typedoc """
  How a run downloads the browsers the adapter does not carry: the folder they go to, Playwright's
  address in the host's package cache (nil without one) and what runs a command
  (`SymphonyElixir.Runner.Prepare.command_runner/3`'s).
  """
  @type downloads :: %{folder: Path.t(), cache: String.t() | nil, run: SymphonyElixir.TestRunner.command_runner()}

  @typedoc """
  What `check/4` found: the browser folder, whether the adapter's browser is available (else why not), the
  adapter's Playwright version, the workspace's packages, each Playwright package's version and verdict, the
  variables the commands get, the test entries left to CI with why, and what was asked, for `refresh/0`.
  """
  @type t :: %{
          browsers_path: Path.t(),
          available: :ok | {:error, String.t()},
          adapter_version: String.t() | nil,
          packages: [package()],
          versions: %{String.t() => String.t()},
          by_package: %{String.t() => verdict()},
          env: %{String.t() => String.t()},
          left_to_ci: [{map(), String.t()}],
          asked: {map(), RepoManifest.t() | nil, Path.t(), keyword()}
        }

  @doc """
  Checks the browser of `adapter` (the spec's `browser_adapter`: `name` and `tree`) against the
  Playwright the packages of `workspace` installed, and picks the entries of `manifest`'s tests it leaves
  to CI. Options: `:adapters_root` (`#{@adapters_root}`), `:probe` (`probe/2` by default) and `:downloads`
  (`t:downloads/0`; nil, the default, downloads nothing).
  """
  @spec check(map(), RepoManifest.t() | nil, Path.t(), keyword()) :: t()
  def check(%{"name" => name, "tree" => tree} = adapter, manifest, workspace, opts) do
    folder = Path.join(Keyword.get(opts, :adapters_root, @adapters_root), "#{name}-#{tree}")
    adapter_browsers = Path.join([folder, "node_modules", "playwright-core", ".local-browsers"])
    adapter_version = folder |> Path.join("node_modules/playwright-core/package.json") |> version()
    packages = packages(workspace)
    cores = cores(packages, workspace)
    available = if cores == %{}, do: :ok, else: available(adapter_browsers, adapter_version, Keyword.get(opts, :probe, &probe/2))
    carried = if available == :ok, do: adapter_version
    downloads = if cores == %{}, do: nil, else: opts[:downloads]
    {downloaded, download_env} = download(cores, {carried, adapter_browsers}, downloads)

    check = %{
      browsers_path: if(downloads, do: downloads.folder, else: adapter_browsers),
      available: available,
      adapter_version: adapter_version,
      packages: packages,
      versions: Map.new(cores, fn {dir, {version, _core}} -> {dir, version} end),
      by_package: Map.new(cores, fn {dir, {version, _core}} -> {dir, verdict(version, adapter_version, downloaded)} end),
      env: %{},
      left_to_ci: [],
      asked: {adapter, manifest, workspace, opts}
    }

    %{check | env: command_env(check, download_env), left_to_ci: left(check, manifest, workspace)}
  end

  defp verdict(version, adapter_version, downloaded) do
    case downloaded do
      %{^version => :ok} -> :downloaded
      %{^version => {:error, why}} -> {:not_downloaded, version, why}
      _not_asked when version == adapter_version -> :matching
      _not_asked -> {:differing, version}
    end
  end

  # With downloads, every command gets the folder and the address, so the repository's own
  # `playwright install` finds them; without, only a run the adapter's browser serves gets its folder.
  defp command_env(_check, %{} = download_env), do: download_env

  defp command_env(%{available: :ok, by_package: by_package, browsers_path: path}, nil) do
    if :matching in Map.values(by_package), do: %{@variable => path}, else: %{}
  end

  defp command_env(_check, nil), do: %{}

  # Downloads the browser of every installed version but `carried`, the adapter's own. The folder holds
  # links to the adapter's browsers beside them. Each version's answer, and the variables of the downloads.
  defp download(_cores, _adapter, nil), do: {%{}, nil}

  defp download(cores, {carried, adapter_browsers}, %{folder: folder, cache: cache} = downloads) do
    File.mkdir_p!(folder)
    if carried, do: link_browsers(adapter_browsers, folder)
    env = %{@variable => folder, "PLAYWRIGHT_SKIP_BROWSER_GC" => "1"}
    cached = if cache, do: Map.put(env, "PLAYWRIGHT_DOWNLOAD_HOST", cache), else: env
    wanted = for {_dir, {version, core}} <- cores, version != carried, uniq: true, do: {version, core}

    {answers, env} =
      Enum.reduce(wanted, {%{}, cached}, fn {version, core}, {answers, env} ->
        {answer, env} = download_version(downloads, core, env)
        {Map.put(answers, version, answer), env}
      end)

    {answers, env}
  end

  # A cache that does not serve the file leaves the site itself, for this version and the next.
  defp download_version(downloads, core, env) do
    case {install_browser(downloads, core, env), env} do
      {{:error, _why}, %{"PLAYWRIGHT_DOWNLOAD_HOST" => _cache}} ->
        env = Map.put(env, "PLAYWRIGHT_DOWNLOAD_HOST", "")
        {install_browser(downloads, core, env), env}

      {answer, _env} ->
        {answer, env}
    end
  end

  # Playwright's own installer knows its build and where it is; one that is there already is not downloaded again.
  defp install_browser(%{folder: folder, run: run}, core, env) do
    command = "node '#{String.replace(Path.join(core, "cli.js"), "'", "'\\''")}' install --only-shell chromium"

    case run.(command, folder, env, @download_timeout_ms) do
      {:ok, {_output, 0}} -> :ok
      {:ok, {output, status}} -> {:error, "its installer ended with exit status #{status}: #{output |> String.trim() |> String.slice(-300, 300)}"}
      {:timeout, _output} -> {:error, "its installer did not end in #{div(@download_timeout_ms, 60_000)} minutes"}
      {:error, reason} -> {:error, "its installer could not start: #{FailureAnswer.cause(reason)}"}
    end
  end

  defp link_browsers(adapter_browsers, folder) do
    for name <- File.ls!(adapter_browsers), not String.starts_with?(name, ".") do
      link = Path.join(folder, name)
      # A link an earlier run left to another adapter's folder is made again; a download stays.
      if symlink?(link), do: File.rm!(link)
      File.ln_s(Path.join(adapter_browsers, name), link)
    end
  end

  @doc "The host Playwright's browsers are downloaded from, which the run's `egress` names when it may download them."
  @spec download_site() :: String.t()
  def download_site, do: "cdn.playwright.dev"

  @doc "The variables the run's commands get (see the moduledoc); none when no browser here serves the workspace."
  @spec env(t()) :: %{String.t() => String.t()}
  def env(%{env: env}), do: env

  @doc """
  Puts `env/1` in the environment every command of the run gets, and keeps the check for `refresh/0`, which
  the test steps and the agent's `run_tests` ask in this runner.
  """
  @spec apply(t()) :: :ok
  def apply(check) do
    :persistent_term.put(__MODULE__, check)
    ToolHomes.put(env(check))
  end

  @doc """
  The run's check as the workspace is now: the kept one (`apply/1`) while the installed Playwright versions
  are the ones it saw, else a new one, applied, which gets the new versions' browsers. Nil in a run with none.
  """
  @spec refresh() :: t() | nil
  def refresh do
    with %{asked: {adapter, manifest, workspace, opts}, versions: versions} = check <- :persistent_term.get(__MODULE__, nil) do
      installed = workspace |> packages() |> cores(workspace) |> Map.new(fn {dir, {version, _core}} -> {dir, version} end)

      if installed == versions do
        check
      else
        check = check(adapter, manifest, workspace, opts)
        :ok = apply(check)
        check
      end
    end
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
    left = left_to_ci(refresh())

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
  Playwright; else that only headless Chromium is provided, whether a browser serves the run, and
  which packages' Playwright tests are left to CI.
  """
  @spec words(t()) :: String.t()
  def words(%{by_package: by_package}) when by_package == %{}, do: ""

  def words(check) do
    provided =
      "Only headless Chromium (Playwright's headless shell) is provided here: " <>
        "a headed run, or another browser or channel (chrome, msedge, firefox, webkit), finds no browser."

    "\n\n" <> Enum.join(["## Playwright in this run", "", provided, "", served_words(check) | unserved_lines(check)], "\n")
  end

  # With downloads, the browser follows the version the repository installs, also when it changes.
  defp served_words(%{env: %{"PLAYWRIGHT_SKIP_BROWSER_GC" => _downloads}} = check) do
    served? = &(&1 in [:matching, :downloaded])
    served = for {dir, verdict} <- check.by_package, served?.(verdict), uniq: true, do: check.versions[dir]

    if served == [],
      do: "No Chromium could be provided for the Playwright this repository installs, so its Playwright tests are left to CI.",
      else:
        "It is here for the Playwright this repository installs (#{served |> Enum.sort() |> Enum.join(", ")}): #{@variable} points at it in every command of this run, " <>
          "so run the repository's Playwright tests with {{tool:run_tests}}. When you change the Playwright version, {{tool:run_tests}} gets that version's browser by itself."
  end

  defp served_words(%{available: {:error, why}}),
    do: "That browser is unavailable here (#{why}), so this run's Playwright tests are left to CI: the test steps skip them, and {{tool:run_tests}} refuses them."

  defp served_words(check) do
    if env(check) == %{},
      do: "It is for Playwright #{check.adapter_version}, which no package installs, so #{@variable} is not set and every Playwright test is left to CI.",
      else: "It is for Playwright #{check.adapter_version}: #{@variable} points at it in every command of this run, so run the repository's Playwright tests with {{tool:run_tests}}."
  end

  defp unserved_lines(check) do
    case for {dir, verdict} <- Enum.sort(check.by_package), why = unserved_why(verdict, check), do: "- #{package_words(dir)} #{why}: its Playwright tests are left to CI." do
      [] -> []
      lines -> ["", "The test steps skip those packages' Playwright tests, and {{tool:run_tests}} refuses them:" | lines]
    end
  end

  defp unserved_why({:not_downloaded, version, why}, _check), do: "installs Playwright #{version}, whose Chromium could not be downloaded (#{why})"
  defp unserved_why({:differing, version}, %{available: :ok} = check), do: "installs Playwright #{version}, and the browser here is for Playwright #{check.adapter_version}"
  defp unserved_why(_served, _check), do: nil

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
    error in ErlangError -> {:error, "its headless shell could not start for this sandbox's user (#{FailureAnswer.cause(error.original)})"}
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

  # Each Playwright package's installed `playwright-core`, its version and folder, by the package's folder;
  # one with nothing installed has none.
  defp cores(packages, workspace) do
    for %{playwright?: true} = package <- packages,
        {version, core} <- List.wrap(installed_core(Path.join(workspace, package.dir), package.declared)),
        into: %{},
        do: {package.dir, {version, core}}
  end

  defp installed_core(dir, declared) do
    Enum.find_value(declared, fn name ->
      core = core_of(name, dir)
      version = version_at(core)
      version && {version, core}
    end)
  end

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

  defp left_why(_check, :downloaded, _dir, _entry), do: nil

  defp left_why(_check, {:not_downloaded, version, why}, dir, entry),
    do: "#{package_subject(dir)} installs Playwright #{version}, whose Chromium could not be downloaded (#{why}), so the Playwright tests of #{entry_words(entry)} are left to CI."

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
