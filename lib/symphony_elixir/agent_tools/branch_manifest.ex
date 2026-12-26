defmodule SymphonyElixir.AgentTools.BranchManifest do
  @moduledoc """
  Whether Symphony's loader takes the repository manifest (`.symphony/manifest.yml`) as a branch leaves
  it, one of what a push may not carry (`SymphonyElixir.AgentTools.PushContents`): a refused one on the
  base branch would hold every run of the repository.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{MapRules, ShellOperators}

  @manifest_path ".symphony/manifest.yml"

  @typedoc "Runs git with the arguments in the checkout to read."
  @type git :: ([String.t()] -> {:ok, String.t()} | {:error, term()})

  @doc """
  Returns `:ok`, or `{:error, {:manifest_invalid, problems}}` with the loader's problems.

  A manifest `head` changes since it left `base` is one the loader takes (`RepoManifest.parse/2`, the
  read a run's dispatch makes of it). Its map, changed or not, is checked against the branch's files
  (`RepoManifest.tree_findings/3`: files the map owns, workflows it lists), so a file no entry owns is
  refused at the push that adds or changes it, and QA never meets it. Any other finding is refused only
  when the branch adds it: one the tree it forked from (the merge-base with the base branch) already
  had, compared file by file, is not the branch's to fix. So is a command with a shell operator that runs
  without a shell (`ShellOperators`), compared by its text. A branch that removes the manifest, or whose
  unchanged manifest Symphony does not take, is not this guard's.
  """
  @spec verify(git(), String.t(), String.t()) :: :ok | {:error, {:manifest_invalid, [String.t()]}}
  def verify(git, base, head) do
    with {:ok, listed} <- git.(["diff", "--name-only", "#{base}...#{head}"]),
         changed = String.split(listed, "\n", trim: true),
         {:ok, manifest, findings} <- branch_findings(@manifest_path in changed, read_tree(git, head)) do
      {forked_manifest, forked} = fork_findings(git, base, head)
      added = Enum.reject(findings, &(&1 in forked and not unowned_change?(&1, changed)))

      case MapRules.render(added) ++ added_shell_operators(manifest, forked_manifest) do
        [] -> :ok
        problems -> {:error, {:manifest_invalid, problems}}
      end
    else
      {:error, {:manifest_invalid, _problems}} = refused -> refused
      _removed_or_unreadable -> :ok
    end
  end

  defp added_shell_operators(manifest, forked_manifest) do
    forked = for %{command: command} <- shell_operators(forked_manifest), do: command
    for %{command: command, problem: problem} <- shell_operators(manifest), command not in forked, do: problem
  end

  defp shell_operators(nil), do: []
  defp shell_operators(%RepoManifest{raw: raw}), do: ShellOperators.list_findings(raw)

  defp unowned_change?({:unowned, file}, changed), do: file in changed
  defp unowned_change?(_finding, _changed), do: false

  # The manifest, the files and a file reader of the tree at `ref`.
  defp read_tree(git, ref) do
    with {:ok, yaml} <- git.(["show", "#{ref}:#{@manifest_path}"]),
         {:ok, listed} <- git.(["ls-tree", "-r", "--name-only", ref]) do
      {:ok, yaml, String.split(listed, "\n", trim: true), fn file -> git.(["show", "#{ref}:#{file}"]) end}
    end
  end

  # A changed manifest the loader refuses is refused whole; an unchanged one is not this guard's.
  defp branch_findings(changed?, {:ok, yaml, files, read_file}) do
    case {RepoManifest.parse(yaml), changed?} do
      {{:ok, manifest}, _changed} -> {:ok, manifest, RepoManifest.tree_findings(manifest, files, read_file)}
      {{:error, {:invalid, problems}}, true} -> {:error, {:manifest_invalid, problems}}
      {{:error, _refused}, false} -> :not_this_guards
    end
  end

  defp branch_findings(_changed, _removed), do: :removed

  # The manifest and the findings of the tree the branch forked from: none when it cannot be read or holds no map
  # Symphony takes.
  defp fork_findings(git, base, head) do
    with {:ok, output} <- git.(["merge-base", base, head]),
         {:ok, yaml, files, read_file} <- read_tree(git, String.trim(output)),
         {:ok, manifest} <- RepoManifest.parse(yaml) do
      {manifest, RepoManifest.tree_findings(manifest, files, read_file)}
    else
      _none -> {nil, []}
    end
  end
end
