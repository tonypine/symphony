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

  test "binds a placeholder inside a word, joining a list with spaces" do
    assert {:ok, ["tool", "--dir=apps/web"]} = Command.expand("tool --dir={module_dir}", %{module_dir: "apps/web"})
    assert {:ok, ["tool", "--only=a b"]} = Command.expand("tool --only={files}", %{files: ["a", "b"]})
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

  test "{name/SEP} joins the items with SEP into one argv item" do
    assert {:ok, ["gradle", "-Dtests=A|B"]} = Command.expand("gradle -Dtests={test_names/|}", %{test_names: ["A", "B"]})
    assert {:ok, ["run", "A|B"]} = Command.expand("run {test_names/|}", %{test_names: ["A", "B"]})
  end

  test "{name:TEMPLATE} repeats the template per item, split into argv items" do
    assert {:ok, ["gradle", "test", "--tests", "A", "--tests", "B"]} =
             Command.expand("gradle test {test_names:--tests %}", %{test_names: ["A", "B"]})

    assert {:ok, ["gradle", "test"]} = Command.expand("gradle test {test_names:--tests %}", %{test_names: []})
    assert {:error, {:unbound, :test_names}} = Command.expand("x {test_names/|}", %{})
    assert {:error, {:unbound, :test_names}} = Command.expand("x {test_names:-t %}", %{})
  end

  test "a name bound to :none leaves its word out, with the option the word is the value of" do
    run = &Command.expand(&1, %{test_names: :none})

    assert run.("gradle test {test_names:--tests %} -q") == {:ok, ["gradle", "test", "-q"]}
    assert run.("go test -run ^({test_names/|})$ ./...") == {:ok, ["go", "test", "./..."]}
    assert run.("swift test --filter {test_names/|}") == {:ok, ["swift", "test"]}
    assert run.("swift test {test_names}") == {:ok, ["swift", "test"]}
    assert run.("go test -count=1 {test_names}") == {:ok, ["go", "test", "-count=1"]}
    # A word that is an option itself is no other's value.
    assert run.("go test -race -run=^({test_names/|})$ ./...") == {:ok, ["go", "test", "-race", "./..."]}
    assert run.("{test_names} -v") == {:ok, ["-v"]}
  end

  test "any other brace group is unsupported" do
    assert {:error, {:unsupported_placeholder, "{a,b}"}} = Command.expand("ls {a,b}", %{})
    assert {:error, {:unsupported_placeholder, "{Files}"}} = Command.expand("ls {Files}", %{})
  end

  test "a template without placeholders is just split" do
    assert {:ok, ["mix", "format", "--check-formatted"]} = Command.expand("mix format --check-formatted", %{})
  end
end
