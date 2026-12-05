defmodule SymphonyElixir.RepoManifest.CommandTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.Command

  test "binds files as separate argv items, keeping spaces inside an item" do
    assert {:ok, ["mix", "format", "a.ex", "b ex.ex"]} =
             Command.expand("mix format {files}", %{files: ["a.ex", "b ex.ex"]})
  end

  test "binds a string placeholder as one item" do
    assert {:ok, ["go", "test", "./pkg/a"]} = Command.expand("go test {module}", %{module: "./pkg/a"})
  end

  test "binds a placeholder inside a word, joining a list with commas" do
    assert {:ok, ["tool", "--dir=apps/web"]} = Command.expand("tool --dir={module_dir}", %{module_dir: "apps/web"})
    assert {:ok, ["tool", "--only=a,b"]} = Command.expand("tool --only={files}", %{files: ["a", "b"]})
  end

  test "an empty list binding removes the word" do
    assert {:ok, ["mix", "test"]} = Command.expand("mix test {files}", %{files: []})
  end

  test "refuses an unbound placeholder, whole or inside a word" do
    assert {:error, {:unbound, :module}} = Command.expand("go test {module}", %{})
    assert {:error, {:unbound, :module_dir}} = Command.expand("tool --dir={module_dir}", %{files: []})
  end

  test "names an unbound placeholder with no known atom as a string" do
    assert {:error, {:unbound, "zz_never_an_atom_zz"}} = Command.expand("x {zz_never_an_atom_zz}", %{})
  end

  test "a template without placeholders is just split" do
    assert {:ok, ["mix", "format", "--check-formatted"]} = Command.expand("mix format --check-formatted", %{})
  end
end
