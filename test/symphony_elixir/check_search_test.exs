defmodule SymphonyElixir.CheckSearchTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.CheckSearch

  setup do
    workspace = Path.join(System.tmp_dir!(), "symphony-check-search-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(workspace, "lib"))
    on_exit(fn -> File.rm_rf(workspace) end)
    %{workspace: workspace}
  end

  defp git!(workspace, args), do: {_out, 0} = System.cmd("git", args, cd: workspace, stderr_to_stdout: true)

  defp write!(workspace, path, text) do
    File.mkdir_p!(Path.dirname(Path.join(workspace, path)))
    File.write!(Path.join(workspace, path), text)
  end

  test "the text is searched as written, in tracked and untracked files, under the check's path when it names one", %{workspace: workspace} do
    git!(workspace, ["init", "-q"])
    write!(workspace, "lib/pad.ex", "the work.pad path")
    git!(workspace, ["add", "lib/pad.ex"])
    write!(workspace, "docs/pad.md", "about the work.pad")
    write!(workspace, "lib/other.ex", "a workXpad is no match: the dot is a dot, and Work.Pad is another case")

    check = %{id: "c1", search: "work.pad"}
    assert CheckSearch.fault(workspace, check) == "the search for `work.pad` still finds it in: docs/pad.md, lib/pad.ex."
    assert CheckSearch.fault(workspace, Map.put(check, :path, "lib")) == "the search for `work.pad` still finds it in: lib/pad.ex."
    assert CheckSearch.fault(workspace, Map.put(check, :path, nil)) =~ "docs/pad.md, lib/pad.ex"

    File.rm!(Path.join(workspace, "lib/pad.ex"))
    assert CheckSearch.fault(workspace, Map.put(check, :path, "lib")) == nil
    assert CheckSearch.fault(workspace, %{check | search: "-e"}) == nil
  end

  test "ignored files are left out, and only the first files are named", %{workspace: workspace} do
    git!(workspace, ["init", "-q"])
    write!(workspace, ".gitignore", "_build/\n")
    write!(workspace, "_build/out.txt", "legacy_flag")
    assert CheckSearch.fault(workspace, %{search: "legacy_flag"}) == nil

    for n <- 1..7, do: write!(workspace, "lib/f#{n}.ex", "legacy_flag")
    assert CheckSearch.fault(workspace, %{search: "legacy_flag"}) == "the search for `legacy_flag` still finds it in: lib/f1.ex, lib/f2.ex, lib/f3.ex, lib/f4.ex, lib/f5.ex and 2 more."
  end

  test "a search that cannot run says why, and so does a check with no search text", %{workspace: workspace} do
    assert CheckSearch.fault(workspace, %{search: "workpad"}) =~ "the search could not run: "
    assert CheckSearch.fault(workspace, %{id: "c1"}) == "the check names no `search` text"
  end
end
