defmodule SymphonyElixir.ProjectFilesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ProjectFiles

  test "a manifest entry runs in its dir, the root without one; a dir with a placeholder has none here" do
    assert ProjectFiles.command_dir(%{}) == {:ok, "."}
    assert ProjectFiles.command_dir(%{"dir" => "./macos/"}) == {:ok, "macos"}
    assert ProjectFiles.command_dir(%{"dir" => "./"}) == {:ok, "."}
    assert ProjectFiles.command_dir(%{"dir" => "{module_dir}"}) == {:error, "could not expand the command: {module_dir} comes from the repository's facts pack, which Symphony does not build yet"}
  end

  test "a command expands its placeholders, or says why it cannot" do
    assert ProjectFiles.expand("mix test {files}", %{files: ["test/a_test.exs"]}) == {:ok, ["mix", "test", "test/a_test.exs"]}
    assert ProjectFiles.expand("mix test {files:}", %{}) == {:error, "could not expand the command: {files:} is not a placeholder Symphony knows"}
  end

  test "the files under a dir are named from it, and a command line quotes what the shell would read otherwise" do
    assert ProjectFiles.under_dir(["macos/Sources/Core/Shift.swift", "lib/app.ex", "macosx/a"], "macos") == ["Sources/Core/Shift.swift"]
    assert ProjectFiles.under_dir(["lib/app.ex"], ".") == ["lib/app.ex"]
    assert ProjectFiles.command_line(["mix", "format", "lib/it's here.ex"]) == "mix format 'lib/it'\\''s here.ex'"
  end

  test "a secret the manifest names is read once into the environment; one with no value is named; with no reader none is bound" do
    test_pid = self()
    read = fn name -> send(test_pid, {:read, name}) && %{"API_KEY" => "api-value", "EMPTY" => ""}[name] end

    assert ProjectFiles.secrets_env(["API_KEY", "API_KEY"], read) == {:ok, %{"API_KEY" => "api-value"}}
    assert_received {:read, "API_KEY"}
    refute_received {:read, _again}

    assert ProjectFiles.secrets_env(["EMPTY"], read) == {:error, "the secret EMPTY the manifest names has no value in this run"}
    assert ProjectFiles.secrets_env(["MISSING"], read) == {:error, "the secret MISSING the manifest names has no value in this run"}
    assert ProjectFiles.secrets_env(["API_KEY"], nil) == {:ok, %{}}
  end

  test "a placeholder the facts pack would give says so" do
    assert ProjectFiles.expand("gradle {dependents}:test", %{}) == {:error, "could not expand the command: {dependents} comes from the repository's facts pack, which Symphony does not build yet"}
  end
end
