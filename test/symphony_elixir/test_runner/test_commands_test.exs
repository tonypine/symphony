defmodule SymphonyElixir.TestRunner.TestCommandsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.TestRunner.TestCommands

  defp parsed(template) do
    with {:ok, command} <- TestCommands.parse_template(template), do: Enum.join([command.program | command.arguments], " ")
  end

  test "a manifest's command is its program and the words that make it a test" do
    for {template, command} <- [
          {"swift test --disable-sandbox --build-system native {test_names:--filter %}", "swift test"},
          {"mix cover.changed {files}", "mix cover.changed"},
          {"npx playwright test {files}", "npx playwright test"},
          {"npx --yes playwright test e2e/a.spec.ts", "npx playwright test"},
          {"python3 -m unittest discover -s Tests/e2e -p 'test_*.py'", "python3 -m unittest"},
          {"python3 -I Tests/qa-scroll-test.py", "python3 Tests/qa-scroll-test.py"},
          {"sh scripts/ci/retry-test.sh", "sh scripts/ci/retry-test.sh"},
          {"bash -o pipefail scripts/ci/retry-test.sh", "bash scripts/ci/retry-test.sh"},
          {"pytest -q {files}", "pytest"},
          {"uv run coverage run -m pytest {files}", "uv run coverage run -m pytest"},
          {"yarn vitest run --no-isolate {files}", "yarn vitest"},
          {"pnpm --filter web test", "pnpm test"},
          {"node --import tsx --test {files}", "node --test"},
          {"go test ./... -run ^({test_names/|})$", "go test"},
          {"make smoke", "make smoke"},
          {"make -C macos smoke", "make smoke"},
          {"make --directory=macos -s smoke", "make smoke"},
          {"UPDATE_SNAPSHOTS=1 mix test test/a_test.exs", "mix test"},
          {"env TZ=UTC mix test", "mix test"},
          {"mise exec elixir@1.19 -- mix test", "mix test"},
          {"./gradlew :app:testDebugUnitTest --tests {files}", "./gradlew :app:testDebugUnitTest"},
          {"scripts/release/launcher_test.sh", "scripts/release/launcher_test.sh"},
          {"docker compose run web pytest -q", "docker compose run web pytest"}
        ] do
      assert {template, parsed(template)} == {template, command}
    end
  end

  test "a command whose words do not say what makes it a test is unknown, so its program is left alone" do
    for template <- [
          "./gradlew check",
          "scripts/run.sh {files}",
          "node {files}",
          "python3 {files}",
          "npx tsx {files}",
          "npm run {files}",
          "uv run --frozen pytest",
          "xcodebuild -scheme App test",
          "make",
          "mise exec mix",
          "{files}",
          "sh 'unclosed"
        ] do
      assert {template, TestCommands.parse_template(template)} == {template, :unknown}
    end
  end

  test "a toolchain's commands are its run and related ones, its tools' own, and a package script's two spellings" do
    toolchain = %Toolchain{
      host: :linux,
      tests: [
        %{"tool" => "exunit", "run" => "mix cover.changed {files}", "related" => "mix cover.changed"},
        %{"tool" => "other", "run" => "npm test -- {files}"},
        %{"tool" => "other", "run" => "yarn run test"},
        %{"tool" => "gradle", "run" => "./gradlew test"}
      ]
    }

    assert Enum.map(TestCommands.list(toolchain), &Enum.join([&1.program | &1.arguments], " ")) ==
             ["mix cover.changed", "mix test", "npm test", "npm run test", "yarn run test", "yarn test"] ++
               ["./gradlew test", "sh ./gradlew test", "bash ./gradlew test", "gradle test"]

    script = fn dir -> %{"tool" => "gradle", "run" => "./gradlew test", "dir" => dir} end

    assert [%{program: "./gradlew", dir: "android"}, _sh, _bash, %{program: "gradle"} = by_name, %{program: "./gradlew", dir: nil}] =
             TestCommands.list(%{toolchain | tests: [script.("./android/"), script.("{module_dir}")]})

    refute Map.has_key?(by_name, :dir)
  end

  test "every tool Symphony reads names its framework's own commands, all of them told" do
    for tool <- ~w(exunit swift go gradle vitest jest) do
      adapter = SymphonyElixir.TestRunner.adapter(tool)
      assert [_ | _] = commands = adapter.test_commands()
      for command <- commands, do: assert({:ok, %{program: _program}} = TestCommands.parse_template(command), command)
    end
  end

  test "this repository's own checks, builds and setup are none of its test commands" do
    {:ok, manifest} = RepoManifest.parse(File.read!(".symphony/manifest.yml"))
    toolchain = hd(manifest.toolchains)
    refused = TestCommands.list(toolchain)
    assert %{program: "swift", arguments: ["test"]} in refused
    assert %{program: "mix", arguments: ["test"]} in refused

    checks = for entry <- toolchain.format ++ toolchain.lint ++ toolchain.types, command <- [entry["check"], entry["fix"]], is_binary(command), do: command
    setup = Enum.map(toolchain.install ++ toolchain.prepare, & &1["run"])
    hook = ["mix format --check-formatted", "mix compile --warnings-as-errors", "mix credo --strict a.ex"]

    for command <- checks ++ setup ++ hook, [program | words] = OptionParser.split(command) do
      refute Enum.any?(refused, &(&1.program == program and List.starts_with?(words, &1.arguments))), command
    end
  end
end
