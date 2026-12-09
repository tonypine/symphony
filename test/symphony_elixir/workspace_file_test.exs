defmodule SymphonyElixir.WorkspaceFileTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.WorkspaceFile

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    workspace = Path.join(tmp_dir, "workspace")
    outside = Path.join(tmp_dir, "outside")
    File.mkdir_p!(Path.join(workspace, "import"))
    File.mkdir_p!(outside)
    File.write!(Path.join(workspace, "import/rows.csv"), "a,b\n")
    File.write!(Path.join(outside, "secret.txt"), "secret")
    %{workspace: workspace, outside: outside}
  end

  defp read(workspace, path, max_bytes \\ 1024), do: WorkspaceFile.read(workspace, path, max_bytes, "from")

  test "reads a regular file inside the workspace, through ./ and an empty file too", %{workspace: workspace} do
    assert {:ok, %{name: "rows.csv", bytes: "a,b\n"}} = read(workspace, "import/rows.csv")
    assert {:ok, %{name: "rows.csv"}} = read(workspace, "./import/rows.csv")
    File.write!(Path.join(workspace, "empty.txt"), "")
    assert {:ok, %{name: "empty.txt", bytes: ""}} = read(workspace, "empty.txt")
  end

  test "reads through a workspace whose own path holds a symlink", %{workspace: workspace, tmp_dir: tmp_dir} do
    File.ln_s!(workspace, Path.join(tmp_dir, "linked-workspace"))
    assert {:ok, %{bytes: "a,b\n"}} = read(Path.join(tmp_dir, "linked-workspace"), "import/rows.csv")
  end

  test "refuses a path that is not relative or climbs out", %{workspace: workspace} do
    for path <- ["/etc/hosts", "../outside/secret.txt", "import/../../outside/secret.txt", ".", "", nil, 3] do
      assert {:error, "invalid_params", detail} = read(workspace, path), "#{inspect(path)} was read"
      assert detail =~ "from must be a path inside the workspace"
    end
  end

  test "refuses a symlinked file and a symlinked folder that lead outside", %{workspace: workspace, outside: outside} do
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(workspace, "secret.txt"))
    File.ln_s!(outside, Path.join(workspace, "linked"))

    assert {:error, "invalid_params", "secret.txt is a symlink, not a regular file"} = read(workspace, "secret.txt")
    assert {:error, "invalid_params", detail} = read(workspace, "linked/secret.txt")
    assert detail =~ "goes through a symlink (linked)"
  end

  test "refuses a symlinked folder even when it leads inside the workspace", %{workspace: workspace} do
    File.ln_s!(Path.join(workspace, "import"), Path.join(workspace, "alias"))
    assert {:error, "invalid_params", detail} = read(workspace, "alias/rows.csv")
    assert detail =~ "goes through a symlink (alias)"
  end

  test "refuses a hard link to a file outside", %{workspace: workspace, outside: outside} do
    File.ln!(Path.join(outside, "secret.txt"), Path.join(workspace, "secret.txt"))
    assert {:error, "invalid_params", "secret.txt has other hard links; write a fresh copy"} = read(workspace, "secret.txt")
  end

  test "refuses a folder, a file used as a folder, a file over the size, and answers not_found for a missing one", %{workspace: workspace} do
    assert {:error, "invalid_params", "import is a directory, not a regular file"} = read(workspace, "import")
    assert {:error, "invalid_params", "import/rows.csv/x: rows.csv is not a folder"} = read(workspace, "import/rows.csv/x")
    assert {:error, "invalid_params", "import/rows.csv is 4 bytes, more than the 3 a file may be"} = read(workspace, "import/rows.csv", 3)
    assert {:error, "not_found", "missing.csv cannot be read: " <> _reason} = read(workspace, "missing.csv")
    assert {:error, "not_found", "nowhere/rows.csv cannot be read: " <> _reason} = read(workspace, "nowhere/rows.csv")
  end

  test "answers not_found for a file it may not open and a workspace that is not there", %{workspace: workspace} do
    locked = Path.join(workspace, "locked.txt")
    File.write!(locked, "x")
    File.chmod!(locked, 0o000)
    on_exit(fn -> File.chmod(locked, 0o600) end)

    assert {:error, "not_found", "locked.txt cannot be read: " <> _reason} = read(workspace, "locked.txt")
    assert {:error, "not_found", "the workspace cannot be read"} = read(Path.join(workspace, "import/rows.csv/inner"), "rows.csv")
  end

  # The descriptor's own stat is taken before the read, so only the walk after it sees a link made
  # in between.
  test "refuses a file given another hard link between the open and the check after it", %{workspace: workspace, outside: outside} do
    file = Path.join(workspace, "import/rows.csv")
    link_made = fn -> File.ln!(file, Path.join(outside, "rows-link.csv")) end

    assert {:error, "invalid_params", detail} = WorkspaceFile.read(workspace, "import/rows.csv", 1024, "from", after_read: link_made)
    assert detail =~ "changed while it was read"
  end
end
