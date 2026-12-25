defmodule SymphonyElixir.AgentTools.WorkspaceState do
  @moduledoc """
  What a test's result rests on, as one value: the workspace's files and the services its run
  started. Two runs of a test in the same state say the same, so `run_tests` refuses the second
  (`SymphonyElixir.AgentTools.RunTests`).

  The files are git's: committed, uncommitted and untracked ones, without those git ignores. Git itself
  hashes them, as the tree a commit of all of them would have, in an index and an object folder of
  this read's own: the workspace's index, objects and files stay as they are. A commit changes no
  file, so it is the same state.
  """

  alias SymphonyElixir.GitConfigCommands

  @doc """
  The state of the `workspace`, whose run has started `services_started` services; nil when git cannot
  read it (a folder that is no checkout of its own) or a submodule has changes of its own, and a caller cannot then tell two states apart.
  """
  @spec read(Path.t(), non_neg_integer()) :: String.t() | nil
  def read(workspace, services_started), do: workspace |> tree() |> digest_tree(services_started)

  @doc "The state `read/2` gives of a workspace whose files are the `tree/1` read before; nil when that could not be read."
  @spec digest_tree({:ok, String.t()} | {:error, String.t()}, non_neg_integer()) :: String.t() | nil
  def digest_tree({:ok, tree}, services_started), do: digest(tree, services_started)
  def digest_tree({:error, _unreadable}, _services_started), do: nil

  @doc """
  The tree a commit of every file of the `workspace` would have, committed, uncommitted and untracked
  ones, without those git ignores: `HEAD^{tree}` on a clean checkout. `{:error, why}` when git cannot
  read it (a folder that is no checkout of its own) or a submodule has changes of its own.
  """
  @spec tree(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def tree(workspace) do
    scratch = Path.join(System.tmp_dir!(), "symphony-workspace-state-#{System.pid()}-#{System.unique_integer([:positive])}")

    try do
      File.mkdir_p!(scratch)

      case tree(workspace, scratch) do
        {:ok, tree} -> {:ok, tree}
        {:error, why} -> {:error, "the workspace's tree could not be read: #{String.trim(why)}"}
      end
    after
      File.rm_rf(scratch)
    end
  end

  defp digest(tree, services_started), do: :sha256 |> :crypto.hash("#{tree} #{services_started}") |> Base.encode16(case: :lower)

  defp tree(workspace, scratch) do
    # `--show-prefix` is empty at a checkout's root alone.
    with {:ok, ""} <- root_prefix(git(workspace, ["rev-parse", "--show-prefix"])),
         {:ok, index} <- git(workspace, ["rev-parse", "--git-path", "index"]),
         {:ok, objects} <- git(workspace, ["rev-parse", "--git-path", "objects"]) do
      env = [
        {"GIT_INDEX_FILE", Path.join(scratch, "index")},
        {"GIT_OBJECT_DIRECTORY", scratch},
        {"GIT_ALTERNATE_OBJECT_DIRECTORIES", Path.expand(objects, workspace)}
      ]

      _copied = copy_index(Path.expand(index, workspace), Path.join(scratch, "index"))

      with {:ok, _none} <- git(workspace, ["add", "--all"], env),
           :ok <- submodules_clean(workspace, env),
           do: git(workspace, ["write-tree"], env)
    end
  end

  defp root_prefix({:ok, ""} = root), do: root
  defp root_prefix({:ok, _prefix}), do: {:error, "the folder is inside a checkout, not its root"}
  defp root_prefix(error), do: error

  # The index's copy spares git the files it knows are unchanged; a new checkout has none. It keeps the
  # index's own time: git reads again a file as new as its index, whose edit may have left its size and
  # its time as they were, and a newer index would say the file is known.
  defp copy_index(index, copy) do
    with {:ok, %{mtime: written_at}} <- File.stat(index, time: :posix), :ok <- File.cp(index, copy), do: File.touch(copy, written_at)
  end

  # A checkout inside the workspace is one commit of the tree: changes it has not committed are in no tree.
  defp submodules_clean(workspace, env) do
    with {:ok, entries} <- git_output(workspace, ["status", "--porcelain=2", "--untracked-files=no", "--ignore-submodules=none"], env) do
      if Regex.match?(~r/^[12u] \S+ S.(?:M.|.U) /m, entries), do: {:error, "a submodule has changes of its own"}, else: :ok
    end
  end

  defp git(workspace, args, env \\ []) do
    with {:ok, output} <- git_output(workspace, args, env), do: {:ok, output |> String.split("\n", trim: true) |> List.last() |> to_string()}
  end

  defp git_output(workspace, args, env) do
    case System.cmd("git", GitConfigCommands.subcommand_args(args), cd: workspace, env: env, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, output}
    end
  end
end
