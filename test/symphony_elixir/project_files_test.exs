defmodule SymphonyElixir.ProjectFilesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ProjectFiles

  test "a manifest entry runs in its dir, the root without one; a dir with a placeholder has none here" do
    assert ProjectFiles.command_dir(%{}) == {:ok, "."}
    assert ProjectFiles.command_dir(%{"dir" => "./macos/"}) == {:ok, "macos"}
    assert ProjectFiles.command_dir(%{"dir" => "./"}) == {:ok, "."}
    assert ProjectFiles.command_dir(%{"dir" => "{module_dir}"}) == {:error, "could not expand the command: {module_dir} has no value here"}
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
end
