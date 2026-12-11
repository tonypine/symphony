defmodule SymphonyElixir.Runner.BaseSuites do
  @moduledoc """
  A failing desktop end-to-end suite, run again on the commit the ticket branched from, so the
  End-to-end tests step (`SymphonyElixir.PhaseSteps.EndToEndTests`) can tell the ticket's own
  failures from a broken host's or a broken base's.

  The commit is `git merge-base HEAD origin/<base branch>`, already in the clone. It is checked out
  as a detached git worktree in `base`, beside the workspace in the sandbox's home (one a stopped run
  left there is removed first), with no hook of the repository's and the environment of the run's
  commands, which holds no run token (`SymphonyElixir.Runner.Prepare.command_runner/2`). The
  `prepare` commands of that commit's manifest run in it, with the run's runtimes and no `install`,
  then that manifest's own suite of the product, as a desktop job. The worktree is removed after,
  whatever happened.
  """

  require Logger

  alias SymphonyElixir.{ProjectFiles, RepoManifest}
  alias SymphonyElixir.RepoManifest.Product

  @folder "base"
  @manifest_path ".symphony/manifest.yml"
  @why_chars 300
  @remove_timeout_ms 60_000

  @typedoc "How the suite ended there (its exit status and all it printed), or why it did not run."
  @type result :: {:ran, non_neg_integer(), String.t()} | {:not_run, String.t()}

  @doc "Where the commit is checked out for a run in `workspace`."
  @spec directory(Path.t()) :: Path.t()
  def directory(workspace), do: workspace |> Path.expand() |> Path.dirname() |> Path.join(@folder)

  @doc """
  Runs the desktop suite of `product` on the commit `context`'s `workspace` branched from its
  `base_branch`, until `deadline` (monotonic milliseconds). `options`: `desktop_jobs`, the host's
  desktop jobs as the step runs them (context, products, deadline), and `run_command`, the run's
  commands (command, directory, env, timeout).
  """
  @spec run(map(), Product.t(), integer(), keyword()) :: result()
  def run(context, %Product{} = product, deadline, options) do
    directory = directory(context.workspace)
    run_command = Keyword.fetch!(options, :run_command)
    command = &command(run_command, &1, &2, deadline)

    try do
      with :ok <- check_out(command, context, directory),
           {:ok, manifest} <- manifest(directory),
           {:ok, suite} <- suite(manifest, product),
           :ok <- prepare(command, manifest, directory) do
        ran(Keyword.fetch!(options, :desktop_jobs).(%{context | workspace: directory}, [suite], deadline))
      end
    after
      remove(run_command, context, directory)
    end
  end

  defp check_out(command, context, directory) do
    base = ProjectFiles.command_line(["origin/" <> (Map.get(context, :base_branch) || "main")])
    add = ~s|git -c core.hooksPath=/dev/null worktree add --detach #{quoted(directory)} "$(git merge-base HEAD #{base})"|

    with {:error, why} <- command.(remove_line(directory) <> " && " <> add, context.workspace),
         do: {:not_run, "it could not be checked out: #{why}"}
  end

  defp manifest(directory) do
    with {:ok, yaml} <- File.read(Path.join(directory, @manifest_path)),
         {:ok, manifest} <- RepoManifest.parse(yaml) do
      {:ok, manifest}
    else
      _unreadable -> {:not_run, "its manifest could not be read"}
    end
  end

  defp suite(%RepoManifest{products: products}, %Product{name: name}) do
    case Enum.find(products, &(&1.name == name and match?(%Product.E2e{}, &1.e2e) and :desktop in &1.e2e.needs)) do
      nil -> {:not_run, "it has no such suite"}
      product -> {:ok, product}
    end
  end

  defp prepare(command, manifest, directory) do
    manifest
    |> RepoManifest.prepare_commands()
    |> Enum.reduce_while(:ok, fn line, :ok ->
      case command.(line, directory) do
        :ok -> {:cont, :ok}
        {:error, why} -> {:halt, {:not_run, "its `#{line}` failed: #{why}"}}
      end
    end)
  end

  defp ran({:ok, [{_product, status, printed}], _output}), do: {:ran, status, printed}
  defp ran({:timeout, _output}), do: {:not_run, "it gave no result before the step's timeout"}
  defp ran({:could_not_run, why, _output}), do: {:not_run, why}

  # The deadline may be past: the worktree is removed all the same.
  defp remove(run_command, context, directory) do
    case run_command.(remove_line(directory), context.workspace, %{}, @remove_timeout_ms) do
      {:ok, {_output, 0}} -> :ok
      other -> Logger.warning("The base worktree #{directory} of run #{Map.get(context, :run_id)} could not be removed: #{inspect(other)}")
    end
  end

  defp remove_line(directory), do: "rm -rf #{quoted(directory)} && git worktree prune"

  defp command(run_command, line, directory, deadline) do
    case run_command.(line, directory, %{}, max(deadline - System.monotonic_time(:millisecond), 1)) do
      {:ok, {_output, 0}} -> :ok
      {:ok, {output, status}} -> {:error, why("exit status #{status}: #{String.trim(output)}")}
      {:timeout, _output} -> {:error, "no result before the step's timeout"}
      {:error, reason} -> {:error, why(inspect(reason))}
    end
  end

  defp why(text), do: text |> String.replace_invalid() |> String.slice(0, @why_chars)

  defp quoted(text), do: ProjectFiles.command_line([text])
end
