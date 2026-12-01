defmodule SymphonyElixir.TestRunner.NodePackage do
  @moduledoc """
  What the JavaScript adapters (`SymphonyElixir.TestRunner.Vitest`, `SymphonyElixir.TestRunner.Jest`)
  share: a project is a `package.json` that lists the runner in its `dependencies` or
  `devDependencies`; a test file is `*.test.*` or `*.spec.*` (`ts`, `tsx`, `js`, `jsx`, `mjs`,
  `cjs`) or any of those under a `__tests__/` directory; and the runner starts through the package
  manager the lockfile names, from the project up to the workspace (`pnpm exec`, `yarn`, `bunx`),
  else `npx`.
  """

  @test_file ~r/(?:\.(?:test|spec)\.[cm]?[jt]sx?$)|(?:(?:^|\/)__tests__\/.+\.[cm]?[jt]sx?$)/
  @lockfiles [{"pnpm-lock.yaml", ["pnpm", "exec"]}, {"yarn.lock", ["yarn"]}, {"bun.lockb", ["bunx"]}, {"bun.lock", ["bunx"]}, {"package-lock.json", ["npx"]}]

  @doc "Whether the `package.json` in `dir` lists `runner` in its `dependencies` or `devDependencies`."
  @spec lists_runner?(Path.t(), String.t()) :: boolean()
  def lists_runner?(dir, runner) do
    with {:ok, text} <- File.read(Path.join(dir, "package.json")),
         {:ok, %{} = package} <- Jason.decode(text) do
      Enum.any?(["dependencies", "devDependencies"], &is_map_key(Map.get(package, &1) || %{}, runner))
    else
      _no_package -> false
    end
  end

  @doc "Whether `path` is a JavaScript or TypeScript test file."
  @spec test_file?(String.t()) :: boolean()
  def test_file?(path), do: Regex.match?(@test_file, path)

  @doc "The argv that starts a package's binary in `project_dir` with the package manager of the nearest lockfile up to `workspace`."
  @spec exec_prefix(Path.t(), Path.t()) :: [String.t()]
  def exec_prefix(dir, workspace) do
    cond do
      prefix = lockfile_prefix(dir) -> prefix
      dir == workspace or Path.dirname(dir) == dir -> ["npx"]
      true -> exec_prefix(Path.dirname(dir), workspace)
    end
  end

  defp lockfile_prefix(dir), do: Enum.find_value(@lockfiles, fn {lockfile, prefix} -> File.regular?(Path.join(dir, lockfile)) && prefix end)
end
