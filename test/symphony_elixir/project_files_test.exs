defmodule SymphonyElixir.ProjectFilesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ProjectFiles
  alias SymphonyElixir.StaticChecks.{MixProject, NodePackage, SwiftPackage}

  setup do
    workspace = Path.join(System.tmp_dir!(), "project-files-#{System.unique_integer([:positive])}")

    for path <- ["mix.exs", "package.json", "macos/Package.swift"] do
      File.mkdir_p!(Path.dirname(Path.join(workspace, path)))
      File.write!(Path.join(workspace, path), "")
    end

    on_exit(fn -> File.rm_rf(workspace) end)
    %{workspace: workspace}
  end

  test "a file's project is the nearest directory an adapter knows, with every adapter that knows it", %{workspace: workspace} do
    adapters = [MixProject, SwiftPackage, NodePackage]

    assert ProjectFiles.nearest("macos/Sources/Core/Shift.swift", workspace, adapters) == {"macos", [SwiftPackage]}
    assert ProjectFiles.nearest("lib/app.ex", workspace, adapters) == {".", [MixProject, NodePackage]}
    assert ProjectFiles.nearest("README.md", workspace, adapters) == {".", [MixProject, NodePackage]}
    assert ProjectFiles.nearest("lib/app.ex", workspace, [SwiftPackage]) == nil
  end

  test "a file is named from its project, and a command line quotes what the shell would read otherwise" do
    assert ProjectFiles.relative("macos/Sources/Core/Shift.swift", "macos") == "Sources/Core/Shift.swift"
    assert ProjectFiles.relative("lib/app.ex", ".") == "lib/app.ex"
    assert ProjectFiles.command_line(["mix", "format", "lib/it's here.ex"]) == "mix format 'lib/it'\\''s here.ex'"
  end
end
