defmodule SymphonyElixir.Runner.BuildStoreTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.BuildStore

  @program "/usr/local/bin/symphony-build"

  # The words the shell gives the program, read back from the line.
  defp words(line) do
    {output, 0} = System.cmd("sh", ["-c", "for word in #{line}; do printf '%s\\0' \"$word\"; done"])
    output |> String.split("\0") |> Enum.drop(-1)
  end

  test "a build is asked of the store by what it leaves and what it is made from" do
    step = %{
      "run" => "make 'the app'",
      "artifact" => "build/The App.app",
      "inputs" => ["src", "Makefile"],
      "input_env" => ["NUMBER", "MODE"],
      "env" => %{"MODE" => "qa"},
      "keep" => [".build"]
    }

    stored = BuildStore.stored(step, @program)

    assert words(stored["run"]) ==
             [@program, "--artifact", "build/The App.app", "--input", "src", "--input", "Makefile"] ++
               ["--env", "MODE", "--env", "NUMBER", "--keep", ".build", "--", "sh", "-c", "make 'the app'"]

    assert stored["env"] == %{"MODE" => "qa"}
  end

  test "a step in a folder of its own runs from the root, where its paths are read, and enters it" do
    stored = BuildStore.stored(%{"run" => "pnpm build", "dir" => "apps/it's", "artifacts" => ["apps/a/dist", "apps/b/dist"]}, @program)

    refute Map.has_key?(stored, "dir")

    assert words(stored["run"]) ==
             [@program, "--artifact", "apps/a/dist", "--artifact", "apps/b/dist", "--", "sh", "-c", "cd 'apps/it'\\''s' && { pnpm build\n}"]
  end

  test "a step that names nothing it leaves, and any step where there is no store, runs as written" do
    for step <- [%{"run" => "migrate"}, %{"run" => "migrate", "artifact" => nil}, %{"run" => "migrate", "artifacts" => []}] do
      assert BuildStore.stored(step, @program) == step
    end

    build = %{"run" => "make", "artifact" => "app"}
    assert BuildStore.stored(build, nil) == build
  end

  # The program is the host agent's: the options asked here are the ones it reads.
  test "the program has each option" do
    source = File.read!("host_agent/internal/buildstore/command.go")
    for option <- ~w(artifact input env keep), do: assert(source =~ ~s(flags.Var(&) and source =~ ~s(, "#{option}", ""\)))
  end
end
