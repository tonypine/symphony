defmodule SymphonyElixir.AgentTools.ManifestCheckTest do
  # A run checks the manifest it writes with Symphony's own loader, and reads the manifest's format,
  # from any repository.
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.ManifestCheck
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.{McpServer, RepoManifest}
  alias SymphonyElixir.RepoManifest.Schema

  @manifest """
  version: 6
  status: mapped
  facts_hash: abcdef12
  products:
    - name: web
      kind: frontend
      platform: web
      path: apps/web
      source: src
      app:
        prepare:
          - run: pnpm db:migrate
            source: src
        start:
          run: pnpm dev
          source: src
        ready: "http://127.0.0.1:3000/health"
        services: [postgres]
        builds:
          - name: preview
            run: pnpm build
            artifact: apps/web/.next
            source: src
      e2e:
        tool: playwright
        run: pnpm e2e
        source: src
  services:
    - name: postgres
      version: "16"
      required_by:
        - stage: tests
      source: src
  toolchain:
    host: linux
    runtimes: {node: "22"}
    install:
      - run: pnpm install --frozen-lockfile
        source: src
    format:
      - name: biome format
        check: biome format {files}
        fix: biome format --write {files}
        files: ["**/*.ts"]
        cost: fast
        tool: biome
        source: src
    lint:
      - name: turbo lint
        check: turbo lint
        cost: slow
        tool: other
        source: src
    tests:
      - name: vitest
        test_files: ["**/*.test.ts"]
        run: vitest run {files}
        tool: vitest
        source: src
  """

  setup do
    workspace = Path.join(System.tmp_dir!(), "manifest-check-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(workspace, ".symphony"))
    on_exit(fn -> File.rm_rf(workspace) end)
    %{workspace: workspace}
  end

  defp write!(ctx, yaml), do: File.write!(Path.join(ctx.workspace, ".symphony/manifest.yml"), yaml)

  defp call(args, opts) do
    response = DynamicTool.execute("manifest_check", args, opts)
    {response["success"], Jason.decode!(response["output"])}
  end

  test "every run kind has the tool, and a remote run's runner answers it in the sandbox" do
    for scope <- [:default, :read_only, :conductor, :qa] do
      assert "manifest_check" in Enum.map(DynamicTool.tool_specs(scope), & &1["name"])
    end

    assert "manifest_check" in McpServer.local_tool_names()
    refute "manifest_check" in McpServer.forwarded_tool_names()
    assert ManifestCheck.tool_spec()["inputSchema"]["properties"]["show"]["enum"] == ~w(check format schema)
  end

  test "a manifest Symphony accepts answers what Symphony derives from it", ctx do
    write!(ctx, @manifest)

    assert {true, %{"accepted" => true, "path" => ".symphony/manifest.yml", "version" => 7, "upgraded_from" => 6, "derived" => derived, "in_use" => in_use, "next" => next}} =
             call(%{}, workspace: ctx.workspace)

    assert next =~ "The file is version 6, which cannot say who owns a file outside its products, so a change to one runs every QA playbook."
    assert next =~ "a `shared` entry (`reaches: []` for one that reaches no part"

    assert %{"by_this_run" => false, "note" => "This session started with no manifest." <> _rest} = in_use
    assert derived["toolchain"] == %{"host" => "linux", "runtimes" => %{"node" => "22"}, "requires" => [], "secrets" => [], "network" => [], "ignore" => []}

    steps = Map.new(derived["steps"], &{&1["step"], &1})
    assert Map.keys(steps) == ~w(build fast_checks prepare tests_changed tests_last_failures tests_related tests_wider types)
    assert steps["prepare"]["entries"] == [%{"run" => "pnpm install --frozen-lockfile"}]

    assert steps["fast_checks"]["entries"] == [
             %{"name" => "biome format", "check" => "biome format {files}", "fix" => "biome format --write {files}", "files" => ["**/*.ts"], "cost" => "fast", "tool" => "biome"}
           ]

    assert [%{"name" => "turbo lint", "check" => "turbo lint", "cost" => "slow"}] = steps["types"]["entries"]
    assert steps["build"] == %{"step" => "build", "title" => "Build", "empty" => "the repository's manifest has no generated check"}
    assert [%{"name" => "vitest", "run" => "vitest run {files}", "test_files" => ["**/*.test.ts"]}] = steps["tests_changed"]["entries"]
    assert steps["tests_wider"]["empty"] == "the repository's manifest has no wider test run"

    assert %{"entries" => [%{"box" => "format", "name" => "biome format", "files" => ["**/*.ts"]}], "runs" => _what} = derived["run_checks"]
    assert %{"entries" => [%{"name" => "vitest", "test_files" => ["**/*.test.ts"]}]} = derived["run_tests"]

    assert [%{"name" => "web", "kind" => "frontend", "platform" => "web", "app" => app, "ui" => %{"adapter" => nil}}] = derived["products"]
    assert [%{"id" => "web", "kind" => "client", "platforms" => ["web"], "paths" => ["apps/web"]}] = derived["parts"]
    assert %{"prepare" => [%{"run" => "pnpm db:migrate"}], "start" => %{"run" => "pnpm dev"}, "ready" => "http://127.0.0.1:3000/health", "services" => ["postgres"]} = app

    assert app["builds"] == [
             %{"name" => "preview", "run" => "pnpm build", "artifact" => "apps/web/.next", "store" => %{"artifact" => "apps/web/.next"}}
           ]

    refute Map.has_key?(app, "needs")
    assert [%{"id" => "web-e2e", "covers" => ["web"], "tool" => "playwright", "run" => "pnpm e2e", "needs" => []}] = derived["scenarios"]
    assert derived["connections"] == []
    assert [%{"name" => "postgres", "version" => "16"}] = derived["services"]
    assert derived["design_documents"] == []
  end

  test "it says whether the run's tools already use the workspace's manifest", ctx do
    write!(ctx, @manifest)
    {:ok, same} = RepoManifest.parse(@manifest)
    {:ok, other} = RepoManifest.parse(String.replace(@manifest, "vitest run {files}", "vitest {files}"))

    assert {true, %{"in_use" => %{"by_this_run" => true}}} = call(%{"show" => "check"}, workspace: ctx.workspace, manifest: same)
    assert {true, %{"in_use" => %{"by_this_run" => false, "note" => note}}} = call(%{}, workspace: ctx.workspace, manifest: other)
    assert note =~ "use the manifest the run started with"
    assert note =~ "but for the test runners it adds"
  end

  test "a manifest with no toolchain derives its map alone, each step empty", ctx do
    write!(ctx, "version: 6\nstatus: empty\n")

    assert {true, %{"accepted" => true, "derived" => derived}} = call(%{}, workspace: ctx.workspace)
    assert %{"parts" => [], "connections" => [], "scenarios" => [], "products" => [], "services" => [], "steps" => steps} = derived
    assert Map.keys(derived) == ~w(connections design_documents parts products scenarios services steps)
    assert Enum.all?(steps, &is_binary(&1["empty"]))
  end

  test "a tool that exists only on some platforms says so", ctx do
    path = Path.join(ctx.workspace, ".symphony/manifest.yml")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "version: 7\nstatus: empty\ntoolchain:\n  runtimes: {go: \"1.26\", xcodegen: {version: \"2.49.0\", platforms: [macos]}}\n")

    assert {true, %{"accepted" => true, "derived" => derived}} = call(%{}, workspace: ctx.workspace)
    assert derived["toolchain"]["runtimes"] == %{"go" => "1.26", "xcodegen" => %{"version" => "2.49.0", "platforms" => ["macos"]}}
  end

  test "a manifest Symphony refuses answers each error with its place", ctx do
    write!(ctx, String.replace(@manifest, "      test_files: [\"**/*.test.ts\"]\n", "") |> String.replace("host: linux", "host: windows"))

    assert {true, %{"accepted" => false, "errors" => errors, "next" => next}} = call(%{}, workspace: ctx.workspace)
    assert %{"at" => "#/toolchain/tests/0", "problem" => "Required property test_files was not present."} in Enum.map(errors, &Map.delete(&1, "rule"))
    assert %{"at" => "#/toolchain/host", "problem" => "must be one of linux, macos"} in Enum.map(errors, &Map.delete(&1, "rule"))
    assert next =~ "manifest_check"

    # A failed if/then rule is named, not the index of it.
    write!(ctx, "version: 6\nstatus: mapped\n")
    assert {true, %{"accepted" => false, "errors" => [%{"at" => "#", "problem" => rule}]}} = call(%{}, workspace: ctx.workspace)
    assert rule == ~s(what matches {"properties":{"status":{"const":"mapped"}}} must also match {"required":["facts_hash","products","toolchain"]})

    write!(ctx, @manifest |> String.replace("    platform: web\n", "") |> String.replace("      ready: \"http://127.0.0.1:3000/health\"\n", ""))
    assert {true, %{"accepted" => false, "errors" => errors}} = call(%{}, workspace: ctx.workspace)
    assert %{"at" => "#/products/0", "problem" => ~s(what matches {"properties":{"kind":{"const":"frontend"}}} must also match {"required":["platform"]})} in Enum.map(errors, &Map.delete(&1, "rule"))
    assert %{"at" => "#/products/0/app", "problem" => ~s(what matches {"required":["start"]} must also match {"required":["ready"]})} in Enum.map(errors, &Map.delete(&1, "rule"))

    write!(ctx, "version: [")
    assert {true, %{"accepted" => false, "errors" => [%{"at" => "yaml", "problem" => _why}]}} = call(%{}, workspace: ctx.workspace)

    write!(ctx, "version: 5\n")
    assert {true, %{"accepted" => false, "errors" => [_ | _]}} = call(%{}, workspace: ctx.workspace)
  end

  test "a shell operator in a command that runs without a shell is an error at its place, though the manifest loads", ctx do
    wider = """
      wider:
        - run: >-
            pnpm --filter core build &&
            pnpm --filter site exec vitest run test/a.test.ts
          when: ["apps/site/**"]
          source: src
    """

    yaml = String.replace(@manifest, "check: turbo lint", "check: turbo lint | tee out") <> wider
    assert {:ok, _loaded} = RepoManifest.parse(yaml)
    write!(ctx, yaml)

    assert {true, %{"accepted" => false, "errors" => [lint, wider]}} = call(%{}, workspace: ctx.workspace)

    assert %{
             "at" => "#/toolchain/lint/0/check",
             "problem" => "`|` in this `check` would be passed to `turbo` as an argument: Symphony runs it without a shell. Write one command per `check`."
           } = lint

    assert %{
             "at" => "#/toolchain/wider/0/run",
             "problem" => "`&&` in this `run` would be passed to `pnpm` as an argument: Symphony runs it without a shell. Write one command per `run`; a command to run first goes in `before`.",
             "rule" => "One command, run from the repository root without a shell" <> _rule
           } = wider
  end

  test "a wider entry takes before steps, which the answer and the format show; any other key is refused", ctx do
    wider = "  wider:\n    - {run: vitest run, before: [{run: pnpm build, dir: core, source: src}], when: [\"core/**\"], source: src}\n"
    write!(ctx, String.replace(@manifest, "version: 6", "version: 7") |> String.replace(~r/products:.*?(?=services:\n  - name)/s, "parts: []\n") |> Kernel.<>(wider))

    assert {true, %{"accepted" => true, "derived" => %{"steps" => steps}}} = call(%{}, workspace: ctx.workspace)
    assert %{"entries" => [%{"run" => "vitest run", "before" => [%{"run" => "pnpm build", "dir" => "core"}]}]} = Enum.find(steps, &(&1["step"] == "tests_wider"))

    assert {true, %{"fields" => %{"wider-fields" => %{"description" => description, "properties" => %{"before" => %{"items" => step}}}}}} = call(%{"sections" => ["wider-fields"]}, [])
    assert description =~ "Commands to run first (a build the tests import) go in before."
    assert step == Schema.document(7)["$defs"]["tests"]["properties"]["before"]["items"]

    File.write!(Path.join(ctx.workspace, ".symphony/manifest.yml"), "version: 7\nstatus: empty\ntoolchain:\n  wider: [{run: a, dir: core, when: [b], source: src}]\n")
    assert {true, %{"accepted" => false, "errors" => [%{"at" => "#/toolchain/wider/0" <> _field}]}} = call(%{}, workspace: ctx.workspace)
  end

  test "in a git workspace a map is checked against the files a push would carry, ignored ones left out", ctx do
    {_, 0} = System.cmd("git", ["init", "-q", ctx.workspace])
    File.mkdir_p!(Path.join(ctx.workspace, "apps/web"))
    File.write!(Path.join(ctx.workspace, "apps/web/page.tsx"), "x")
    File.write!(Path.join(ctx.workspace, ".gitignore"), "build/\n")
    File.mkdir_p!(Path.join(ctx.workspace, "build"))
    File.write!(Path.join(ctx.workspace, "build/out.js"), "x")

    write!(ctx, """
    version: 7
    status: empty
    parts:
      - {id: web, kind: client, platforms: [web], paths: [apps/web], delivery: deploy}
    shared:
      - {paths: [.symphony, .gitignore], reaches: []}
    """)

    assert {true, %{"accepted" => true, "upgraded_from" => nil} = current} = call(%{}, workspace: ctx.workspace)
    refute Map.has_key?(current, "next")

    File.write!(Path.join(ctx.workspace, "stray.sh"), "x")
    assert {true, %{"accepted" => false, "errors" => [%{"at" => "#/parts", "problem" => problem}]}} = call(%{}, workspace: ctx.workspace)
    assert problem =~ "owns stray.sh"
  end

  test "a workspace with no manifest, or one that cannot be read, is not accepted", ctx do
    assert {true, %{"accepted" => false, "errors" => [%{"at" => ".symphony/manifest.yml", "problem" => "the workspace has no such file" <> _rest}]}} = call(%{}, workspace: ctx.workspace)

    File.mkdir_p!(Path.join(ctx.workspace, ".symphony/manifest.yml"))
    assert {true, %{"accepted" => false, "errors" => [%{"problem" => "the file cannot be read" <> _rest}]}} = call(%{}, workspace: ctx.workspace)
  end

  test "the format names its sections, and gives only the ones asked for" do
    assert {true, %{"sections" => names, "next" => next}} = call(%{"show" => "format"}, [])
    assert Enum.uniq(names) == names
    assert "deploy" in names and "tests-fields" in names
    assert next =~ "`sections`, their names"

    assert {true, %{"format" => deploy} = only_text} = call(%{"show" => "format", "sections" => ["deploy"]}, [])
    assert String.starts_with?(deploy, "**Deploy.** An optional top-level `deploy` block")
    refute deploy =~ "**Design documents.**"
    refute Map.has_key?(only_text, "fields")

    # The fields of an entry are the schema's own definition of it.
    definition = Schema.document(7)["$defs"]["tests"]
    assert {true, %{"fields" => %{"tests-fields" => ^definition}} = only_fields} = call(%{"sections" => ["tests-fields"]}, [])
    refute Map.has_key?(only_fields, "format")

    # Every section together is the whole reference below its title.
    assert {true, %{"format" => all, "fields" => fields}} = call(%{"sections" => names}, [])
    assert map_size(fields) == map_size(Schema.document(7)["$defs"])
    squeeze = &String.replace(&1, ~r/\s+/, " ")
    assert String.ends_with?(squeeze.(String.trim(File.read!("docs/design/repo-manifest/README.md"))), squeeze.(all))
  end

  test "a refused place carries what the format says of it, the missing property's own words first" do
    errors = Enum.map(["#/toolchain/tests/0: Required property test_files was not present.", "#/toolchain/host: must be one of linux, macos"], &ManifestCheck.error_json/1)
    tests = Schema.document(7)["$defs"]["tests"]["properties"]["test_files"]["description"]
    host = Schema.document(7)["$defs"]["toolchain"]["properties"]["host"]["description"]
    assert [%{"rule" => ^tests}, %{"rule" => ^host}] = errors
    refute Map.has_key?(ManifestCheck.error_json("yaml: malformed"), "rule")
    refute Map.has_key?(ManifestCheck.error_json("#: Type mismatch."), "rule")
  end

  test "the format and the schema need no workspace; a check with none is refused, naming them" do
    assert {true, %{"format" => "## What it is" <> _overview}} = call(%{"show" => "format"}, [])
    assert {true, %{"schema" => %{"$defs" => %{}, "properties" => %{"toolchain" => _toolchain}}}} = call(%{"show" => "schema"}, tool_scope: :conductor)

    assert {false, %{"error" => %{"reason" => "no_workspace", "message" => message}}} = call(%{}, [])
    assert message =~ ~s(`show: "format"`)
    assert {false, %{"error" => %{"reason" => "unsupported_for_ssh_worker"}}} = call(%{}, workspace: "/w", command_security: %{worker_host: "w1"})
    assert {false, %{"error" => %{"reason" => "invalid_show"}}} = call(%{"show" => "all"}, [])
    assert {true, %{"fields" => %{"wider-fields" => %{"properties" => %{"when" => _when}}}}} = call(%{"sections" => ["wider"]}, [])
    assert {false, %{"error" => %{"reason" => "unknown_section", "message" => known}}} = call(%{"sections" => ["deploys"]}, [])
    assert known =~ ~s(no section "deploys") and known =~ "lists them"
    assert {false, _refused} = call(%{"path" => "x"}, [])
  end
end
