defmodule SymphonyElixir.StaticChecks.NodePackage do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.Adapter` of a JavaScript or TypeScript package (`package.json`).
  Each tool runs only when the package lists it in its `dependencies` or `devDependencies`, through
  the package manager the lockfile names (`SymphonyElixir.TestRunner.NodePackage`).

  Its fixer is `prettier --write` on the changed files (`--check` as its check variant; a file
  Prettier does not know is passed over, `--ignore-unknown`). Its checks, when a JavaScript or
  TypeScript file changed: `tsc --noEmit` when the package lists `typescript` and has a
  `tsconfig.json`, and `eslint` on those files.
  """

  @behaviour SymphonyElixir.StaticChecks.Adapter

  alias SymphonyElixir.StaticChecks.Adapter
  alias SymphonyElixir.TestRunner.NodePackage

  @script ~r/\.[cm]?[jt]sx?$/
  @prettier_file ~r/^\[warn\] (\S+)$/
  @prettier_error ~r/^\[error\] (\S+): (.+?) \((\d+):\d+\)$/
  @tsc_error ~r/^(.+?)\((\d+),\d+\): error (TS\d+: .+)$/
  @eslint_file ~r/^(\S.*\.[cm]?[jt]sx?)$/
  @eslint_problem ~r/^\s+(\d+):\d+\s+(?:error|warning)\s+(.+?)(?:\s{2,}(\S+))?\s*$/

  @impl true
  def name, do: "Node package"

  @impl true
  def project?(dir), do: File.regular?(Path.join(dir, "package.json"))

  @impl true
  def fixers(files, %{project_dir: project_dir, workspace: workspace}) do
    if NodePackage.lists_runner?(project_dir, "prettier") do
      prettier = NodePackage.exec_prefix(project_dir, workspace) ++ ["prettier"]

      [
        %{
          name: "prettier",
          command: prettier ++ ["--write", "--ignore-unknown" | files],
          check: prettier ++ ["--check", "--ignore-unknown" | files],
          parse: &prettier_findings/1
        }
      ]
    else
      []
    end
  end

  @impl true
  def checks(files, %{project_dir: project_dir, workspace: workspace}) do
    scripts = Enum.filter(files, &Regex.match?(@script, &1))
    prefix = NodePackage.exec_prefix(project_dir, workspace)
    typed? = NodePackage.lists_runner?(project_dir, "typescript") and File.regular?(Path.join(project_dir, "tsconfig.json"))
    tsc = %{name: "tsc", command: prefix ++ ["tsc", "--noEmit", "--pretty", "false"], parse: &Adapter.located(&1, @tsc_error)}
    eslint = %{name: "eslint", command: prefix ++ ["eslint" | scripts], parse: &eslint_findings/1}

    [{scripts != [] and typed?, tsc}, {scripts != [] and NodePackage.lists_runner?(project_dir, "eslint"), eslint}]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  @doc "What `prettier --check` says: the files it would rewrite (`[warn] <file>`) and the ones it cannot read (`[error] <file>: <why> (line:column)`)."
  @spec prettier_findings(String.t()) :: [Adapter.finding()]
  def prettier_findings(output) do
    errors =
      for line <- String.split(output, ["\r\n", "\n"]),
          [file, why, number] <- [Regex.run(@prettier_error, line, capture: :all_but_first)],
          do: %{file: file, line: String.to_integer(number), message: why}

    Adapter.unformatted(output, @prettier_file) ++ errors
  end

  @doc "ESLint's problems in its default report: a file's line, then one indented `line:column  error  message  rule` line a problem."
  @spec eslint_findings(String.t()) :: [Adapter.finding()]
  def eslint_findings(output) do
    {found, _file} = output |> String.split(["\r\n", "\n"]) |> Enum.reduce({[], nil}, &eslint_line/2)
    Enum.reverse(found)
  end

  defp eslint_line(line, {found, file}) do
    case {Regex.run(@eslint_file, line, capture: :all_but_first), file && Regex.run(@eslint_problem, line, capture: :all_but_first)} do
      {[named], _problem} -> {found, named}
      {nil, [number, message | rule]} -> {[%{file: file, line: String.to_integer(number), message: Enum.join([message | Enum.map(rule, &"(#{&1})")], " ")} | found], file}
      {nil, _other} -> {found, file}
    end
  end
end
