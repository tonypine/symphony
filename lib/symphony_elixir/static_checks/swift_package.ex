defmodule SymphonyElixir.StaticChecks.SwiftPackage do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.Adapter` of a Swift package (`Package.swift`), for its changed
  `.swift` files: its fixer is `swiftformat` when the package has a `.swiftformat` file
  (`swiftformat --lint` as its check variant), and its check is `swiftlint lint --quiet` when it
  has a `.swiftlint.yml`. It compiles nothing: the build is the step list's.
  """

  @behaviour SymphonyElixir.StaticChecks.Adapter

  alias SymphonyElixir.StaticChecks.Adapter

  @violation ~r/^(.+\.swift):(\d+)(?::\d+)?: (?:warning|error): (.+)$/

  @impl true
  def name, do: "Swift package"

  @impl true
  def project?(dir), do: File.regular?(Path.join(dir, "Package.swift"))

  @impl true
  def fixers(files, setup) do
    case declared(files, setup, ".swiftformat") do
      [] ->
        []

      sources ->
        [
          %{
            name: "swiftformat",
            command: ["swiftformat" | sources],
            check: ["swiftformat", "--lint" | sources],
            parse: &Adapter.located(&1, @violation)
          }
        ]
    end
  end

  @impl true
  def checks(files, setup) do
    case declared(files, setup, ".swiftlint.yml") do
      [] -> []
      sources -> [%{name: "swiftlint", command: ["swiftlint", "lint", "--quiet" | sources], parse: &Adapter.located(&1, @violation)}]
    end
  end

  # The changed Swift files, when the package has the tool's configuration file.
  defp declared(files, %{project_dir: project_dir}, config_file) do
    if File.regular?(Path.join(project_dir, config_file)), do: Adapter.with_extension(files, [".swift"]), else: []
  end
end
