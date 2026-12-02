defmodule SymphonyElixir.AgentTools.ProtectedPaths do
  @moduledoc """
  Finds a branch's own changes to the paths the agent sandbox write-protects in a workspace
  (`.agents/skills`, `WORKFLOW.md`, ...), and to the files a symlink in one of them points at
  (`priv/skills/pull` for `.agents/skills/pull -> ../../priv/skills/pull`).

  The sandbox keeps an agent from rewriting its own instructions, but git plumbing can still
  commit such a change without writing the file. `github_sync_base` and `github_push_branch` run
  outside the sandbox, so they refuse a branch that changes a protected path itself. Changes
  merged from the base branch don't count: the diff starts at the merge-base with it. Nor do files
  identical to the branch's remote copy: a person may have pushed them. So may an agent's shell
  `git push`, which this check never sees; `mix protected_paths.check`, run in CI on the pull
  request, covers that.

  A path a person's decision unlocked for the current run (`SymphonyElixir.PathUnlock`) is left
  out, so that run can sync and push its change to it. A grant of one path in a folder whose files
  are granted one by one (`.github/workflows/backend-ci.yml`) leaves out that path alone: a change to
  any other file in `.github` is still reported.
  """

  alias SymphonyElixir.AgentSandboxConfig

  @type git_runner :: ([String.t()] -> {:ok, String.t()} | {:error, term()})

  @doc """
  Returns `:ok` when `head` changes no protected path since it forked from `base_sha`. Files
  identical to `remote_sha`, the branch's remote copy (`nil` when it has none), don't count, nor do
  the paths in `unlocked_paths`.
  """
  @spec verify(String.t(), String.t(), String.t() | nil, git_runner(), [String.t()]) ::
          :ok | {:error, {:protected_paths_changed, [String.t()]}} | {:error, term()}
  def verify(base_sha, head, remote_sha, run_git, unlocked_paths \\ []) do
    sub_paths = AgentSandboxConfig.granted_sub_paths(unlocked_paths)

    with {:ok, paths} <- protected_paths([base_sha, head], run_git, unlocked_paths),
         {:ok, changed} <- changed_files(run_git, paths, ["#{base_sha}...#{head}"]),
         {:ok, changed} <- drop_pushed(changed, paths, head, remote_sha, run_git) do
      case Enum.reject(changed, &AgentSandboxConfig.granted_sub_path?(&1, sub_paths)) do
        [] -> :ok
        files -> {:error, {:protected_paths_changed, files}}
      end
    end
  end

  @doc """
  The entries of the protected list (`WORKFLOW.md`, `.agents/skills`) that `files`, changed protected
  files as `verify/5` reports them, fall under: the entry a file is or sits in, and for a file a
  symlink in a protected path points at, the entry that holds the symlink in `revisions`' trees.
  An entry reached through an alias (`.claude/skills`) is named by its real folder
  (`AgentSandboxConfig.real_path/1`), once. A file in a folder whose files are granted one by one
  (`.github`, `AgentSandboxConfig.file_grant_folders/0`) is named by itself, so a grant covers that
  file and no other. A grant of these entries covers the files.
  """
  @spec entries([String.t()], [String.t()], git_runner()) :: {:ok, [String.t()]} | {:error, term()}
  def entries(files, revisions, run_git) do
    protected = AgentSandboxConfig.workspace_protected_paths()
    {direct, linked} = Enum.split_with(files, &under(&1, protected))

    with {:ok, linking} <- linking_entries(linked, protected, list_links(revisions, run_git)) do
      {:ok, (Enum.map(direct, &entry(&1, protected)) ++ linking) |> Enum.map(&AgentSandboxConfig.real_path/1) |> Enum.uniq()}
    end
  end

  defp entry(file, protected) do
    entry = under(file, protected)
    if entry in AgentSandboxConfig.file_grant_folders() and entry != file, do: file, else: entry
  end

  defp under(file, paths), do: Enum.find(paths, &(file == &1 or String.starts_with?(file, &1 <> "/")))

  defp linking_entries([], _protected, _list_links), do: {:ok, []}

  defp linking_entries(files, protected, list_links) do
    Enum.reduce_while(protected, {:ok, []}, fn entry, {:ok, entries} ->
      case AgentSandboxConfig.link_targets([entry], list_links) do
        {:ok, targets} -> {:cont, {:ok, if(Enum.any?(files, &under(&1, targets)), do: entries ++ [entry], else: entries)}}
        error -> {:halt, error}
      end
    end)
  end

  # The protected paths plus the targets of the symlinks in them, read from each revision's tree.
  defp protected_paths(revisions, run_git, unlocked_paths) do
    paths = AgentSandboxConfig.workspace_protected_paths(unlocked_paths)

    with {:ok, targets} <- AgentSandboxConfig.link_targets(paths, list_links(revisions, run_git)) do
      {:ok, paths ++ targets}
    end
  end

  defp list_links(revisions, run_git) do
    fn paths ->
      with {:ok, links} <- revisions |> Enum.map(&tree_links(run_git, &1, paths)) |> all_ok() do
        {:ok, Enum.concat(links)}
      end
    end
  end

  # `-z` keeps paths unquoted. A symlink is a mode 120000 blob that holds its target.
  defp tree_links(run_git, revision, paths) do
    with {:ok, output} <- run_git.(["ls-tree", "-r", "-z", revision, "--" | paths]) do
      for entry <- String.split(output, "\0", trim: true),
          ["120000", "blob", sha, path] <- [String.split(entry, [" ", "\t"], parts: 4)] do
        read_link(run_git, path, sha)
      end
      |> all_ok()
    end
  end

  defp read_link(run_git, path, sha) do
    with {:ok, target} <- run_git.(["cat-file", "blob", sha]), do: {:ok, {path, target}}
  end

  defp all_ok(results) do
    Enum.reduce_while(results, {:ok, []}, fn
      {:ok, value}, {:ok, values} -> {:cont, {:ok, values ++ [value]}}
      error, _values -> {:halt, error}
    end)
  end

  defp drop_pushed(changed, _paths, _head, nil, _run_git), do: {:ok, changed}
  defp drop_pushed([], _paths, _head, _remote_sha, _run_git), do: {:ok, []}

  defp drop_pushed(changed, paths, head, remote_sha, run_git) do
    with {:ok, unpushed} <- changed_files(run_git, paths, [remote_sha, head]) do
      {:ok, Enum.filter(changed, &(&1 in unpushed))}
    end
  end

  defp changed_files(run_git, paths, revisions) do
    with {:ok, output} <- run_git.(["diff", "--name-only", "--no-renames" | revisions] ++ ["--" | paths]) do
      {:ok, String.split(output, "\n", trim: true)}
    end
  end
end
