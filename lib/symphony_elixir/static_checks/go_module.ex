defmodule SymphonyElixir.StaticChecks.GoModule do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.Adapter` of a Go module (`go.mod`): its fixer is `gofmt -w` on the
  changed `.go` files (`gofmt -l` as its check variant, which fails by listing a file), and its
  check is `go vet` on the packages those files are in.
  """

  @behaviour SymphonyElixir.StaticChecks.Adapter

  alias SymphonyElixir.StaticChecks.Adapter

  @listed ~r/^(\S+\.go)$/
  @vet ~r/^(?:\.\/)?(\S+\.go):(\d+)(?::\d+)?: (.+)$/

  @impl true
  def name, do: "Go module"

  @impl true
  def project?(dir), do: File.regular?(Path.join(dir, "go.mod"))

  @impl true
  def fixers(files, _setup) do
    case Adapter.with_extension(files, [".go"]) do
      [] ->
        []

      sources ->
        [
          %{
            name: "gofmt",
            command: ["gofmt", "-w" | sources],
            check: ["gofmt", "-l" | sources],
            check_lists: true,
            parse: &Adapter.unformatted(&1, @listed)
          }
        ]
    end
  end

  @impl true
  def checks(files, _setup) do
    case files |> Adapter.with_extension([".go"]) |> Enum.map(&package_dir/1) |> Enum.uniq() do
      [] -> []
      packages -> [%{name: "go vet", command: ["go", "vet" | packages], parse: &Adapter.located(&1, @vet)}]
    end
  end

  defp package_dir(file) do
    case Path.dirname(file) do
      "." -> "."
      dir -> "./" <> dir
    end
  end
end
