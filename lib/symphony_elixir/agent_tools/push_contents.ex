defmodule SymphonyElixir.AgentTools.PushContents do
  @moduledoc """
  What Symphony lets no push carry to GitHub, and the words that refuse it: a protected path no person
  allowed the ticket to change (`SymphonyElixir.AgentTools.ProtectedPaths`), a line that looks like a
  secret (`SymphonyElixir.AgentTools.AddedSecrets`), and a repository manifest Symphony's loader does not
  take (`SymphonyElixir.AgentTools.BranchManifest`).

  One reading, used twice: by the push itself, its guard
  (`SymphonyElixir.AgentTools.GitHub.push_branch_to_origin/4`), and by a run on a host as soon as its
  agent's step ends (`SymphonyElixir.Runner.Walk`), so the agent hears of it before the checks run and
  not after them.
  """

  alias SymphonyElixir.AgentTools.{AddedSecrets, BranchManifest, ProtectedPaths}

  @typedoc "Runs git with the arguments in the checkout to read."
  @type git :: ([String.t()] -> {:ok, String.t()} | {:error, term()})

  @typedoc """
  The branch to read: its `head`, the `base` branch it left, its copy on GitHub (`pushed`, nil when it has
  none) and the protected paths a person's decision lets it change (`unlocked_paths`).
  """
  @type branch :: %{base: String.t(), head: String.t(), pushed: String.t() | nil, unlocked_paths: [String.t()]}

  @type refusal ::
          {:protected_paths_changed, [String.t()]}
          | {:secret_lines_added, [AddedSecrets.secret_line(), ...]}
          | {:manifest_invalid, [String.t()]}

  @doc "Returns `:ok` when a push may carry the branch, the first refusal when it may not, or why git could not tell."
  @spec verify(git(), branch()) :: :ok | {:error, refusal()} | {:error, term()}
  def verify(git, %{base: base, head: head, pushed: pushed, unlocked_paths: unlocked_paths}) do
    with :ok <- ProtectedPaths.verify(base, head, pushed, git, unlocked_paths),
         :ok <- verify_no_secrets(git, base, head) do
      BranchManifest.verify(git, base, head)
    end
  end

  defp verify_no_secrets(git, base, head) do
    case AddedSecrets.find(git, base, head) do
      {:ok, []} -> :ok
      {:ok, secret_lines} -> {:error, {:secret_lines_added, secret_lines}}
      {:error, _reason} = error -> error
    end
  end

  @doc "Why the push is refused, as the ticket's timeline says it."
  @spec reason(refusal()) :: String.t()
  def reason({:protected_paths_changed, [file]}), do: "#{file} is protected"
  def reason({:protected_paths_changed, files}), do: "#{Enum.join(files, ", ")} are protected"
  def reason({:secret_lines_added, secret_lines}), do: AddedSecrets.refusal(secret_lines)

  def reason({:manifest_invalid, problems}),
    do:
      "Symphony does not take its .symphony/manifest.yml, and runs of the repository would be held or fail once it merged: " <>
        Enum.join(problems, "; ")

  @doc "Why the push is refused, as the run's agent is told, with what settles it."
  @spec refusal(refusal()) :: String.t()
  def refusal({:protected_paths_changed, files}),
    do:
      "it changes protected paths (#{Enum.join(files, ", ")}). Drop those changes, or ask the Director with " <>
        "your question tool, an option whose `unlocks` names them; the Director's pick lets the push through"

  def refusal({:manifest_invalid, _problems} = refused),
    do: reason(refused) <> ". Fix each, check the file with your manifest check tool, and commit"

  def refusal({:secret_lines_added, _secret_lines} = refused), do: reason(refused)
end
