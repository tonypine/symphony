defmodule SymphonyElixir.RepoManifest.ShellOperatorsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.ShellOperators

  @manifest """
  version: 7
  status: empty
  toolchain:
    host: linux
    prepare: [{run: make a && make b, source: src}]
    lint:
      - {name: lint, check: "eslint {files} | tee out", fix: "eslint --fix {files} ; true", cost: fast, tool: other, source: src}
    generated:
      - {run: gen > api.json, paths: [api.json], source: src}
    tests:
      - name: unit
        test_files: ["**/*.test.ts"]
        before: [{run: make a && make b, source: src}]
        run: vitest run {files} && true
        related: vitest related {sources} || true
        tool: vitest
        source: src
    wider:
      - {run: "pnpm build && pnpm test", when: ["src/**"], source: src}
      - {run: "sh -c 'a && b'", when: ["src/**"], source: src}
  parts:
    - {id: app, kind: client, platforms: [macos, web], paths: [app], delivery: release}
  scenarios:
    - {id: shell-e2e, covers: [app], tool: playwright, run: a && b, test_files: [e2e/shell/**], source: src}
    - {id: desktop-e2e, covers: [app], tool: xcuitest, needs: [desktop], run: xcodebuild test && true, test_files: [e2e/desktop/**], source: src}
  """

  test "each operator that is a word of its own is found, with the program it would be passed to" do
    for operator <- ~w(&& || ; | & > >> < 2> 2>&1) do
      assert ShellOperators.find("make a #{operator} b") == {operator, "make"}
    end

    assert ShellOperators.find("CI=1 pnpm build\n  && pnpm test") == {"&&", "pnpm"}
    assert ShellOperators.find("&& make") == {"&&", "make"}
    assert ShellOperators.find("&&") == {"&&", "&&"}
  end

  test "an operator inside a longer word, in quotes, escaped or in a placeholder is that word's own text" do
    for command <- [
          "sh -c 'a && b'",
          ~S(sh -c "a \" && b"),
          "cut -d '|' -f 1 {files}",
          ~S(find . -exec grep x {} \;),
          "curl http://localhost/?a=1&b=2",
          "gradle test {test_names/|}",
          "run {test_names/ | }",
          "go test -run ^({test_names/|})$ ./...",
          "mix test {files}",
          ""
        ] do
      assert ShellOperators.find(command) == nil, command
      assert ShellOperators.explain(command, "run") == nil
    end
  end

  test "the sentence names the operator, the program and what to write, `before` only for an entry that takes it" do
    assert ShellOperators.explain("pnpm build && pnpm test", "run", takes_before?: true) ==
             "`&&` in this `run` would be passed to `pnpm` as an argument: Symphony runs it without a shell. Write one command per `run`; a command to run first goes in `before`."

    assert ShellOperators.explain("eslint . | tee out", "check") ==
             "`|` in this `check` would be passed to `eslint` as an argument: Symphony runs it without a shell. Write one command per `check`."
  end

  test "a manifest with such commands still loads, and each that runs without a shell is a finding at its place" do
    assert {:ok, %RepoManifest{raw: raw}} = RepoManifest.parse(@manifest)

    assert Enum.map(ShellOperators.list_findings(raw), fn %{problem: problem} -> problem |> String.split(":", parts: 2) |> hd() end) == [
             "#/toolchain/lint/0/check",
             "#/toolchain/lint/0/fix",
             "#/toolchain/generated/0/run",
             "#/toolchain/tests/0/run",
             "#/toolchain/tests/0/related",
             "#/toolchain/wider/0/run",
             "#/scenarios/1/run"
           ]

    assert ShellOperators.list_findings(%{"version" => 7, "status" => "empty"}) == []
  end
end
