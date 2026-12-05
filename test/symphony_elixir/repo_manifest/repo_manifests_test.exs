defmodule SymphonyElixir.RepoManifest.RepoManifestsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Command, Toolchain}

  @symphony_manifest Path.expand("../../../.symphony/manifest.yml", __DIR__)
  @formbricks_fixture Path.expand("../../fixtures/manifests/formbricks.yml", __DIR__)

  # Every key of a manifest whose value is a command Symphony expands.
  @command_keys ~w(check fix run related build)

  # A value for every placeholder the manifest format names.
  @bindings %{
    files: ["lib/a.ex", "test/a_test.exs"],
    sources: ["lib/a.ex"],
    test_names: ["Core.ShiftTests", "UI.RowTests"],
    module: "@formbricks/web",
    module_dir: "apps/web"
  }

  defp commands(%{} = map) do
    Enum.flat_map(map, fn
      {key, command} when key in @command_keys and is_binary(command) -> [command]
      {_key, value} -> commands(value)
    end)
  end

  defp commands(list) when is_list(list), do: Enum.flat_map(list, &commands/1)
  defp commands(_scalar), do: []

  defp unexpandable(manifest) do
    for command <- commands(manifest.raw), not match?({:ok, _argv}, Command.expand(command, @bindings)) do
      {command, Command.expand(command, @bindings)}
    end
  end

  defp named(entries, name), do: Enum.find(entries, &(&1["name"] == name))

  describe "Symphony's own .symphony/manifest.yml" do
    setup do
      assert {:ok, %RepoManifest{toolchains: [toolchain]} = manifest} = RepoManifest.parse(File.read!(@symphony_manifest))
      %{manifest: manifest, toolchain: toolchain}
    end

    test "runs on linux, with its Apple checks on macos only", %{manifest: manifest, toolchain: toolchain} do
      assert %Toolchain{host: :linux} = toolchain
      assert RepoManifest.host_kind(manifest) == :macos
      assert %{"hosts" => ["macos"]} = named(toolchain.types, "swift build")
      assert %{"hosts" => ["macos"]} = named(toolchain.tests, "swift tests")
    end

    test "checks format, compile with warnings as errors, credo and specs", %{toolchain: toolchain} do
      assert %{"check" => "mix format --check-formatted", "cost" => "fast"} = named(toolchain.format, "mix format")
      assert %{"check" => "mix compile --warnings-as-errors"} = named(toolchain.types, "compile")
      assert %{"check" => "mix credo --strict {files}"} = named(toolchain.lint, "credo")
      assert %{"check" => "mix specs.check"} = named(toolchain.lint, "specs check")
    end

    test "tests with mix cover.changed and types with Dialyzer as a slow check", %{manifest: manifest, toolchain: toolchain} do
      assert %{"run" => "mix cover.changed {files}", "related" => "mix cover.changed", "coverage" => true} =
               named(toolchain.tests, "exunit")

      assert %{"cost" => "slow", "files" => ["lib/**/*.ex"]} = dialyzer = named(toolchain.types, "dialyzer")
      assert dialyzer["check"] =~ "mix dialyzer"
      refute Enum.any?(manifest.raw["unmapped"], &(&1["what"] =~ "Dialyzer"))
    end

    test "runs every Elixir test when a shared engine file changes", %{toolchain: toolchain} do
      assert [%{"run" => "scripts/test-parts.sh", "when" => shared_engine_files}] = toolchain.wider

      for path <- ~w(lib/symphony_elixir/orchestrator.ex lib/symphony_elixir/dispatch/** lib/symphony_elixir/run_store.ex
                     lib/symphony_elixir/ticket_state.ex lib/symphony_elixir/pauses/**) do
        assert path in shared_engine_files
      end
    end

    test "declares Symphony.app, the desktop app the Window tests step drives", %{manifest: manifest} do
      assert Enum.any?(manifest.raw["products"], &match?(%{"name" => "Symphony.app", "kind" => "frontend", "platform" => "macos"}, &1))
    end

    test "every command expands, with no unsupported placeholder", %{manifest: manifest} do
      assert commands(manifest.raw) != []
      assert unexpandable(manifest) == []
    end
  end

  describe "the Formbricks draft manifest" do
    setup do
      assert {:ok, %RepoManifest{toolchains: [toolchain]} = manifest} = RepoManifest.parse(File.read!(@formbricks_fixture))
      %{manifest: manifest, toolchain: toolchain}
    end

    test "runs on linux only", %{manifest: manifest, toolchain: toolchain} do
      assert %Toolchain{host: :linux} = toolchain
      assert RepoManifest.host_kind(manifest) == :linux
    end

    test "tests with vitest and leaves Playwright end-to-end tests out", %{toolchain: toolchain} do
      assert Enum.any?(toolchain.tests, &(&1["tool"] == "vitest"))
      refute Enum.any?(toolchain.tests, &(&1["tool"] == "playwright" or &1["run"] =~ "playwright"))
    end

    test "every command expands, with no unsupported placeholder", %{manifest: manifest} do
      assert commands(manifest.raw) != []
      assert unexpandable(manifest) == []
    end
  end
end
