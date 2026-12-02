defmodule SymphonyElixir.StaticChecks.NodePackageTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.StaticChecks.NodePackage

  @prettier """
  Checking formatting...
  [warn] src/sum.ts
  [warn] README.md
  [error] src/broken.ts: SyntaxError: Unexpected token (3:5)
  [warn] Code style issues found in 2 files. Run Prettier with --write to fix.
  """

  @tsc """
  src/sum.ts(3,5): error TS2322: Type 'string' is not assignable to type 'number'.
  src/App.tsx(10,1): error TS2304: Cannot find name 'x'.
  Found 2 errors.
  """

  @eslint """

  /work/web/src/sum.ts
    3:5   error    'x' is assigned a value but never used  no-unused-vars
    9:1   warning  Unexpected console statement            no-console
   12:3   error    Parsing error: Unexpected token

  ✖ 3 problems (2 errors, 1 warning)
  """

  setup do
    workspace = Path.join(System.tmp_dir!(), "node-checks-#{System.unique_integer([:positive])}")
    web = Path.join(workspace, "web")
    File.mkdir_p!(web)
    File.write!(Path.join(workspace, "pnpm-lock.yaml"), "")
    File.write!(Path.join(web, "package.json"), ~s({"devDependencies": {"prettier": "^3.0.0", "typescript": "^5.0.0", "eslint": "^9.0.0"}}))
    File.write!(Path.join(web, "tsconfig.json"), "{}")
    on_exit(fn -> File.rm_rf(workspace) end)
    %{web: web, setup: %{workspace: workspace, project_dir: web}}
  end

  test "a package runs the tools it lists, through the lockfile's package manager", ctx do
    assert NodePackage.name() == "Node package"
    assert NodePackage.project?(ctx.web)
    refute NodePackage.project?(ctx.setup.workspace)

    files = ["src/sum.ts", "src/App.tsx", "README.md"]

    assert [%{name: "prettier", command: command, check: check}] = NodePackage.fixers(files, ctx.setup)
    assert command == ["pnpm", "exec", "prettier", "--write", "--ignore-unknown", "src/sum.ts", "src/App.tsx", "README.md"]
    assert check == ["pnpm", "exec", "prettier", "--check", "--ignore-unknown", "src/sum.ts", "src/App.tsx", "README.md"]

    assert [%{name: "tsc", command: tsc}, %{name: "eslint", command: eslint}] = NodePackage.checks(files, ctx.setup)
    assert tsc == ["pnpm", "exec", "tsc", "--noEmit", "--pretty", "false"]
    assert eslint == ["pnpm", "exec", "eslint", "src/sum.ts", "src/App.tsx"]

    # No script changed: nothing to type-check or lint.
    assert NodePackage.checks(["README.md"], ctx.setup) == []
  end

  test "a tool the package does not list never runs", ctx do
    File.rm!(Path.join(ctx.web, "tsconfig.json"))
    assert [%{name: "eslint"}] = NodePackage.checks(["src/sum.ts"], ctx.setup)

    File.write!(Path.join(ctx.web, "package.json"), ~s({"dependencies": {"react": "^18.0.0"}}))
    assert NodePackage.fixers(["src/sum.ts"], ctx.setup) == []
    assert NodePackage.checks(["src/sum.ts"], ctx.setup) == []
  end

  test "each tool's findings are read from what it prints", ctx do
    [%{parse: prettier}] = NodePackage.fixers(["src/sum.ts"], ctx.setup)
    [%{parse: tsc}, %{parse: eslint}] = NodePackage.checks(["src/sum.ts"], ctx.setup)

    assert prettier.(@prettier) == [
             %{file: "src/sum.ts", line: nil, message: "not formatted"},
             %{file: "README.md", line: nil, message: "not formatted"},
             %{file: "src/broken.ts", line: 3, message: "SyntaxError: Unexpected token"}
           ]

    assert tsc.(@tsc) == [
             %{file: "src/sum.ts", line: 3, message: "TS2322: Type 'string' is not assignable to type 'number'."},
             %{file: "src/App.tsx", line: 10, message: "TS2304: Cannot find name 'x'."}
           ]

    assert eslint.(@eslint) == [
             %{file: "/work/web/src/sum.ts", line: 3, message: "'x' is assigned a value but never used (no-unused-vars)"},
             %{file: "/work/web/src/sum.ts", line: 9, message: "Unexpected console statement (no-console)"},
             %{file: "/work/web/src/sum.ts", line: 12, message: "Parsing error: Unexpected token"}
           ]

    assert NodePackage.eslint_findings("  3:5  error  no file named before it  rule\n") == []
  end
end
