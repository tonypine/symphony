defmodule SymphonyElixir.WorkspaceFile do
  @moduledoc """
  Reads a file an agent names by a path relative to its workspace, for a tool that hands the bytes
  on (to a device, a page, evidence). Symphony may read what the agent's sandbox may not, so only
  a file the agent could have written itself passes:

  - the path is relative and has no `..`;
  - no component on the way, the workspace's own canonical path aside, is a symlink, and each
    folder is a directory;
  - the file is a regular file with no other hard link (one could name a file outside) and of at
    most the size asked;
  - the read goes through one descriptor that must be the file just checked, and the path must
    still lead to it afterwards, still with no other hard link, so a file or folder swapped or
    linked during the read is refused.

  A refusal is `{:error, code, message}`: `invalid_params` for a path or file that may not be
  read, `not_found` for one that is not there.
  """

  alias SymphonyElixir.PathSafety

  @type refusal :: {:error, String.t(), String.t()}

  @doc """
  The bytes of `relative_path` under `workspace` and the file's name, read as the moduledoc says.
  `field` names the argument in a refusal. `after_read:` is called between the read and the check
  that follows it, for a test to change the file there.
  """
  @spec read(Path.t(), term(), non_neg_integer(), String.t(), after_read: (-> any())) ::
          {:ok, %{name: String.t(), bytes: binary()}} | refusal()
  def read(workspace, relative_path, max_bytes, field, options \\ []) do
    after_read = Keyword.get(options, :after_read, fn -> :ok end)

    with {:ok, segments} <- relative_segments(relative_path, field),
         {:ok, root} <- canonical_workspace(workspace),
         {:ok, path, stat} <- walk(root, segments, relative_path),
         :ok <- single_regular_file(stat, relative_path, max_bytes),
         {:ok, bytes} <- read_checked(root, segments, path, stat, {relative_path, max_bytes, after_read}) do
      {:ok, %{name: List.last(segments), bytes: bytes}}
    end
  end

  defp relative_segments(path, field) when is_binary(path) and path != "" do
    segments = Path.split(path) -- ["."]

    if Path.type(path) == :relative and segments != [] and ".." not in segments,
      do: {:ok, segments},
      else: {:error, "invalid_params", "#{field} must be a path inside the workspace: #{path}"}
  end

  defp relative_segments(_path, field), do: {:error, "invalid_params", "#{field} must be a path inside the workspace"}

  defp canonical_workspace(workspace) do
    case PathSafety.canonicalize(workspace) do
      {:ok, root} -> {:ok, root}
      {:error, _reason} -> {:error, "not_found", "the workspace cannot be read"}
    end
  end

  # Each folder on the way must be a directory, not a link to one; the last component is the file.
  defp walk(root, segments, shown) do
    {folders, [file]} = Enum.split(segments, -1)

    folders
    |> Enum.reduce_while({:ok, root}, fn segment, {:ok, folder} ->
      path = Path.join(folder, segment)

      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory}} -> {:cont, {:ok, path}}
        {:ok, %File.Stat{type: :symlink}} -> {:halt, {:error, "invalid_params", "#{shown} goes through a symlink (#{segment}); pass a path of real folders"}}
        {:ok, %File.Stat{}} -> {:halt, {:error, "invalid_params", "#{shown}: #{segment} is not a folder"}}
        {:error, reason} -> {:halt, {:error, "not_found", "#{shown} cannot be read: #{:file.format_error(reason)}"}}
      end
    end)
    |> lstat_file(file, shown)
  end

  defp lstat_file({:ok, folder}, file, shown) do
    path = Path.join(folder, file)

    case File.lstat(path, time: :posix) do
      {:ok, stat} -> {:ok, path, stat}
      {:error, reason} -> {:error, "not_found", "#{shown} cannot be read: #{:file.format_error(reason)}"}
    end
  end

  defp lstat_file(refusal, _file, _shown), do: refusal

  defp single_regular_file(%File.Stat{type: :regular, links: 1, size: size}, _shown, max_bytes) when size <= max_bytes, do: :ok

  defp single_regular_file(%File.Stat{type: :regular, links: 1, size: size}, shown, max_bytes),
    do: {:error, "invalid_params", "#{shown} is #{size} bytes, more than the #{max_bytes} a file may be"}

  defp single_regular_file(%File.Stat{type: :regular}, shown, _max_bytes), do: {:error, "invalid_params", "#{shown} has other hard links; write a fresh copy"}
  defp single_regular_file(%File.Stat{type: type}, shown, _max_bytes), do: {:error, "invalid_params", "#{shown} is a #{type}, not a regular file"}

  defp read_checked(root, segments, path, stat, {shown, _max_bytes, _after_read} = reading) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, descriptor} ->
        try do
          read_opened(descriptor, root, segments, stat, reading)
        after
          :file.close(descriptor)
        end

      {:error, reason} ->
        {:error, "not_found", "#{shown} cannot be read: #{:file.format_error(reason)}"}
    end
  end

  defp read_opened(descriptor, root, segments, stat, {shown, max_bytes, after_read}) do
    {:ok, info} = :file.read_file_info(descriptor, time: :posix)
    opened = File.Stat.from_record(info)

    bytes =
      case :file.read(descriptor, max_bytes + 1) do
        {:ok, bytes} -> bytes
        :eof -> ""
      end

    after_read.()

    unchanged? = same_inode?(opened, stat) and opened.links == 1 and still_at?(root, segments, opened)

    if unchanged? and byte_size(bytes) <= max_bytes, do: {:ok, bytes}, else: {:error, "invalid_params", "#{shown} changed while it was read; leave it alone while the tool runs"}
  end

  defp same_inode?(a, b), do: {a.type, a.inode, a.major_device} == {b.type, b.inode, b.major_device}

  # A folder on the way swapped for a link after the walk makes the path lead elsewhere, and a hard
  # link made meanwhile can name a file outside: walk it again and require the same file at its
  # end, still with one link.
  defp still_at?(root, segments, %File.Stat{type: type, inode: inode, major_device: device}) do
    case walk(root, segments, "") do
      {:ok, _path, %File.Stat{type: ^type, inode: ^inode, major_device: ^device, links: 1}} -> true
      _moved_or_linked -> false
    end
  end
end
