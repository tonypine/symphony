defmodule Mix.Tasks.Manifest.ReachedScenarios do
  use Mix.Task

  @shortdoc "Print the end-to-end scenarios of the architecture map a diff reaches"

  @moduledoc """
  Prints the end-to-end scenarios (`scenarios[]` of `.symphony/manifest.yml`) the change from
  `--base` to `--head` reaches, as `SymphonyElixir.RepoManifest.reached_scenarios/2` reaches them on
  the map `--head` holds: a scenario whose own test files or workflow file changed, one that covers
  a part the change reaches through code or a connection to or from one, and every one when the
  manifest itself changed. A part whose `reach` is `direct_calls` is also reached by a change to a
  file its code calls directly, read from the repository's compiled code with `mix xref`
  (`SymphonyElixir.RepoManifest.DirectCalls`) in the checkout, which holds the head in CI: when that
  graph cannot be read the task fails, never reads the part as unreached.

  The output is one line, a GitHub step output: `scenarios=` and a JSON list of the reached
  scenarios' ids, in the map's order. A scenario's workflow reads it from its `changes` job and
  skips its end-to-end job when its own id is not in the list:

      mix manifest.reached_scenarios --base HEAD^1 | tee -a "$GITHUB_OUTPUT"
      if: contains(fromJSON(needs.changes.outputs.scenarios), 'linux-host-e2e')

  Usage:

      mix manifest.reached_scenarios --base <commit> [--head HEAD] [--repo PATH]

  `--repo` is the git repository to read, the current directory by default. A commit that is not
  there, or a head with no manifest Symphony can read, fails the task, and no workflow skips on
  that: a pull request's gate fails, and the release's macOS end-to-end test runs.
  """

  alias SymphonyElixir.{GitConfigCommands, RepoManifest}
  alias SymphonyElixir.RepoManifest.DirectCalls

  @impl Mix.Task
  def run(args) do
    {opts, _argv, invalid} =
      OptionParser.parse(args, strict: [base: :string, head: :string, repo: :string, help: :boolean], aliases: [h: :help])

    cond do
      opts[:help] -> Mix.shell().info(@moduledoc)
      invalid != [] -> Mix.raise("Invalid option(s): #{inspect(invalid)}")
      is_nil(opts[:base]) -> Mix.raise("Missing required option --base")
      true -> print_reached_scenarios(opts[:base], Keyword.get(opts, :head, "HEAD"), Keyword.get(opts, :repo, "."))
    end
  end

  defp print_reached_scenarios(base, head, repo) do
    files = changed_files(base, head, repo)

    case RepoManifest.read(repo, head) do
      {:ok, manifest} ->
        ids = manifest |> RepoManifest.reached_scenarios(files, called_by: called_by(manifest, repo)) |> Enum.map(& &1.id)
        Mix.shell().info("scenarios=" <> Jason.encode!(ids))

      {:error, reason} ->
        Mix.raise("The manifest at #{head} could not be read: #{inspect(reason)}")
    end
  end

  defp called_by(manifest, repo) do
    if DirectCalls.any?(manifest) do
      case DirectCalls.read_graph(repo, mix_env: Mix.env()) do
        {:ok, graph} -> DirectCalls.called_by(manifest, graph)
        {:error, reason} -> Mix.raise("What the map's direct_calls parts call could not be read: #{reason}")
      end
    else
      %{}
    end
  end

  # Both sides of a rename: the path a change leaves reaches what it owned, as the one it takes does.
  defp changed_files(base, head, repo) do
    case System.cmd("git", GitConfigCommands.subcommand_args(["diff", "--name-only", "--no-renames", base, head]), cd: repo, stderr_to_stdout: true) do
      {output, 0} -> String.split(output, "\n", trim: true)
      {output, status} -> Mix.raise("git diff #{base} #{head} failed with #{status}: #{String.trim(output)}")
    end
  end
end
